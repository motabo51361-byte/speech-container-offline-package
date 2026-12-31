#requires -Version 5.1

<#
.SYNOPSIS
Build or recover a disconnected Azure AI Speech container package on Windows.
.DESCRIPTION
Choose one Speech service and one recognition locale, custom model, or neural voice.
New builds prompt for missing credentials. Supply keys via SecureString parameters
or SPEECH_LICENSE_KEY and SPEECH_MODEL_KEY. Never include keys in command lines.
-RecoverLocal and -Resume only verify existing local assets. They never pull,
query the registry, or request license or model credentials.
The finished package, checksum, TXT report and log stay in archive.
.EXAMPLE
.\build-speech-offline-package.ps1 -Container speech-to-text -Locale zh-TW -Port 5000
.EXAMPLE
.\build-speech-offline-package.ps1 -Container neural-text-to-speech -Voice en-US-AriaNeural
.EXAMPLE
.\build-speech-offline-package.ps1 -RecoverLocal 20261231_150000_1a2b3c4d
#>
[CmdletBinding(DefaultParameterSetName='New')]
param(
    [string]$BuildRoot = (Get-Location).Path,
    [Parameter(ParameterSetName='Local')]
    [ValidatePattern('^\d{8}_\d{6}_[a-f0-9]{8}\z')][string]$RecoverLocal,
    [Parameter(ParameterSetName='ResumeLocal')]
    [ValidatePattern('^\d{8}_\d{6}_[a-f0-9]{8}\z')][string]$Resume,
    [Parameter(ParameterSetName='New')]
    [ValidateSet('speech-to-text','custom-speech-to-text','neural-text-to-speech')][string]$Container,
    [Parameter(ParameterSetName='New')][Alias('ImageTag')][string]$Tag,
    [Parameter(ParameterSetName='New')][string]$Image,
    [Parameter(ParameterSetName='New')][string]$Locale,
    [Parameter(ParameterSetName='New')][string]$Voice,
    [Parameter(ParameterSetName='New')][switch]$UseLocalImage,
    [Parameter(ParameterSetName='New')][string]$RuntimeContainerName,
    [Parameter(ParameterSetName='New')][string]$Memory,
    [Parameter(ParameterSetName='New')][string]$Cpus,
    [Parameter(ParameterSetName='New')][ValidateRange(1,65535)][int]$Port=5000,
    [Parameter(ParameterSetName='New')][Alias('Endpoint')][string]$LicenseEndpointUri,
    [Parameter(ParameterSetName='New')][SecureString]$LicenseKey,
    [Parameter(ParameterSetName='New')][string]$ModelEndpointUri,
    [Parameter(ParameterSetName='New')][SecureString]$ModelKey,
    [Parameter(ParameterSetName='New')][string]$ModelId,
    [Parameter(ParameterSetName='New')][switch]$SkipCustomModelDownload,
    [Parameter(ParameterSetName='New')][string]$ModelsPath,
    [Parameter(ParameterSetName='New')][ValidateRange(1,1440)][int]$LicenseDownloadTimeoutMinutes=15,
    [Parameter(ParameterSetName='New')][ValidateRange(1,1440)][int]$ModelDownloadTimeoutMinutes=60,
    [Parameter(ParameterSetName='New')][ValidateRange(1,8)][int]$MaxAttempts=3,
    [Parameter(ParameterSetName='New')][ValidateRange(1,900)][int]$RetryDelaySeconds=60,
    [ValidateRange(1,65536)][int]$MinFreeGB=10,
    [ValidateRange(30,3600)][int]$ReadyTimeoutSeconds=300,
    [switch]$KeepDockerImage,
    [switch]$Help
)

if ($Help) { Get-Help -Name $PSCommandPath -Detailed; return }
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$version = '2.0.6'
$privateNames = @('SPEECH_LICENSE_KEY','SPEECH_MODEL_KEY','SPEECH_LICENSE_ENDPOINT_URI','SPEECH_MODEL_ENDPOINT_URI','ApiKey','Billing')
$yamlName = 'run-disconnected-container-docker-compose.yaml'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$buildId = $RecoverLocal
if ($Resume) { $buildId = $Resume }
$online = $PSCmdlet.ParameterSetName -eq 'New'
if ($online) { $buildId = (Get-Date -Format 'yyyyMMdd_HHmmss_') + [guid]::NewGuid().ToString('N').Substring(0,8) }
$project = 'sp' + $buildId.ToLowerInvariant()
$logPath = $null
$lock = $null
$published = @{Package=$null; Checksum=$null; Report=$null}
$success = $false
$localOnly = !$online

# Detailed timestamped records stay in the log. Only short state changes go to the console.
$ui = @{
    Live=$false; Width=0; Step=0; Name=''; Timer=$null; Detail=''
    BuildTimer=[Diagnostics.Stopwatch]::StartNew()
    Probe=''; ValidFrom=''; Expiry=''; LicenseDays=$null; Archive=''; Sum=''; Digest=''; Report=''
}
try { $ui.Live = $Host.Name -eq 'ConsoleHost' -and ![Console]::IsOutputRedirected -and [Console]::WindowWidth -ge 72 } catch {}

function Write-Status([string]$Message) {
    if ($logPath) {
        $line = ('[{0:yyyy-MM-dd HH:mm:ss}] {1}' -f (Get-Date), $Message)
        [IO.File]::AppendAllText($logPath, $line + [Environment]::NewLine, $utf8)
    }
}

function Format-Elapsed([timespan]$Span) {
    return ('{0:00}:{1:00}:{2:00}' -f [math]::Floor($Span.TotalHours),$Span.Minutes,$Span.Seconds)
}

function Clear-ActivityLine {
    if ($ui.Width -gt 0) {
        Write-Host ("`r" + (' ' * $ui.Width) + "`r") -NoNewline
        $ui.Width = 0
    }
}

function Write-BuildBadge([string]$Label,[string]$Text,[string]$Color,[switch]$Live) {
    $badge = ' {0,-5} ' -f $Label
    if ($Live) {
        if (!$ui.Live) { return }
        # Do not wrap or clear earlier output, even when the console is resized.
        try { $limit = [Console]::WindowWidth - $badge.Length - 2 } catch { $limit = 0 }
        if ($limit -lt 40) { return }
        if ($Text.Length -gt $limit) { $Text = $Text.Substring(0,$limit - 3) + '...' }
        $padded = [math]::Min($limit,[math]::Max($ui.Width - $badge.Length - 1,$Text.Length))
        $Text = $Text.PadRight($padded)
        $ui.Width = $badge.Length + 1 + $Text.Length
        Write-Host "`r" -NoNewline
    } else { Clear-ActivityLine }
    if ($ui.Live -and !$env:NO_COLOR) {
        Write-Host $badge -BackgroundColor $Color -ForegroundColor White -NoNewline
        Write-Host " $Text" -NoNewline:$Live
    } else { Write-Host ("[{0,-5}] {1}" -f $Label,$Text) -NoNewline:$Live }
}

function Show-Activity([string]$Detail) {
    if ($PSBoundParameters.ContainsKey('Detail')) { $ui.Detail = $Detail }
    if (!$ui.Live -or !$ui.Timer) { return }
    $text = '{0}/6 {1} {2}  {3}' -f $ui.Step,$ui.Name,(Format-Elapsed $ui.Timer.Elapsed),$ui.Detail
    Write-BuildBadge 'RUN' $text DarkCyan -Live
}

function Start-BuildStep([int]$Number,[string]$Name,[string]$Detail='') {
    $ui.Step = $Number
    $ui.Name = $Name
    $ui.Timer = [Diagnostics.Stopwatch]::StartNew()
    Write-Status "STEP $Number  $Name  $Detail"
    if ($ui.Live) { Show-Activity $Detail }
    elseif ($Number -eq 3 -and $online) { Write-BuildBadge 'RUN' '3/6  Preparing Speech assets and license' DarkCyan }
}

function Complete-BuildStep([string]$Detail='', [string]$State='OK') {
    $duration = Format-Elapsed $ui.Timer.Elapsed
    $color = switch ($State) { 'FAIL' {'DarkRed'} 'CHECK' {'DarkYellow'} 'LOCAL' {'DarkBlue'} default {'DarkGreen'} }
    $text = '{0}/6  {1,-17} {2}  {3}' -f $ui.Step,$ui.Name,$duration,$Detail
    $ui.Timer = $null
    Write-BuildBadge $State $text.TrimEnd() $color
    if ($State -ne 'FAIL') { Write-Status "STEP $($ui.Step)  $State  $duration  $Detail" }
}

function Format-DownloadStatus($Meter,[int]$Files) {
    $saved = if ($Files -eq 1) { '1 file saved' } else { "$Files files saved" }
    if ($null -eq $Meter -or $null -eq $Meter.ReceivedBytes) {
        return "$saved  |  RX unavailable"
    }
    $rx = if ($Meter.ReceivedBytes -lt 1MB) {
        '{0:N0} KiB' -f ($Meter.ReceivedBytes/1KB)
    } else { '{0:N1} MiB' -f ($Meter.ReceivedBytes/1MB) }
    $rate = if ($null -eq $Meter.BytesPerSecond) { 'sampling' }
            elseif (!$Meter.BytesPerSecond) { 'idle' }
            elseif ($Meter.BytesPerSecond -lt 1MB) { '{0:N0} KiB/s' -f ($Meter.BytesPerSecond/1KB) }
            else { '{0:N2} MiB/s' -f ($Meter.BytesPerSecond/1MB) }
    return "RX $rx  $rate  $saved"
}

function Get-LicenseDays([string]$Expiry, [DateTimeOffset]$Now = [DateTimeOffset]::Now) {
    # Calendar days, evaluated once for the console, log and report. Use the
    # date at the license offset when supplied, otherwise estimate locally.
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $zone = 'local ' + $Now.ToString('zzz', $culture)
    $estimated = $true
    $display = 'Not reported'
    if ($Expiry -cmatch '^(?<date>[0-9]{4}-[0-9]{2}-[0-9]{2})(?: [0-9]{2}:[0-9]{2}:[0-9]{2})?(?: (?<zone>Z|UTC|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00)))?\z') {
        $day = $Matches.date
        $offset = $Matches.zone
        if ($offset) {
            $estimated = $false
            if ($offset -in 'Z','UTC') {
                $Now = $Now.ToUniversalTime()
                $zone = 'UTC'
            } else {
                $delta = [TimeSpan]::ParseExact($offset.Substring(1), 'hh\:mm', $culture)
                if ($offset[0] -eq '-') { $delta = $delta.Negate() }
                $Now = $Now.ToOffset($delta)
                $zone = $offset
            }
        }
        $expiryDay = [datetime]::MinValue
        if ([datetime]::TryParseExact($day, 'yyyy-MM-dd', $culture, [Globalization.DateTimeStyles]::None, [ref]$expiryDay)) {
            $days = ($expiryDay.Date - $Now.Date).Days
            $display = [string][math]::Max(0, $days)
            if ($estimated) { $display += ' (estimated)' }
            if ($days -eq 0) { $display += ' (expiry date today)' }
            if ($days -lt 0) { $display += ' (past expiry date)' }
        }
    }
    $date = $Now.ToString('yyyy-MM-dd', $culture)
    return [pscustomobject]@{ Display=$display; Date=$date; AsOf="$date ($zone)" }
}

function Show-LicenseInfo([string]$Text) {
    $ui.ValidFrom = Get-LicenseDate $Text -Start
    $ui.Expiry = Get-LicenseExpiry $Text
    if ($ui.ValidFrom) {
        Write-BuildBadge 'LIC' "Valid from $($ui.ValidFrom)" DarkBlue
        Write-Status "  License: Valid from $($ui.ValidFrom)"
    }
    if ($ui.Expiry) {
        $label = "Expires $($ui.Expiry)"
        if ($ui.Expiry.Length -eq 19) { $label += ' (time zone not reported)' }
        Write-BuildBadge 'LIC' $label DarkBlue
    } else {
        $label = 'Expiry unavailable in container log'
        Write-BuildBadge 'LIC' $label DarkYellow
    }
    Write-Status "  License: $label"
    $ui.LicenseDays = Get-LicenseDays $ui.Expiry
    $remaining = "Days remaining $($ui.LicenseDays.Display) | As of $($ui.LicenseDays.AsOf)"
    Write-BuildBadge 'LIC' $remaining DarkBlue
    Write-Status "  License: $remaining"
}

function Get-LicenseDate([string]$Text, [switch]$Start) {
    # Use only explicit validity messages. A file date or a successful test is not
    # the license start date. Slash dates follow the container's US format.
    $range = '(?im)\blicense (?:is )?valid from ([^\r\n]{1,48}?) (?:to|through|until) '
    $Text = $Text -replace $range, ('License valid from $1' + [Environment]::NewLine + 'License valid until ')
    $prefix = if ($Start) { 'valid from|start date|effective from' }
              else { 'will expire after|expires(?: on| at| after)?|valid (?:until|till)|expiration date|expiry date' }
    $pattern = '(?im)\blicense (?:is )?(?:' + $prefix + ')[ \t]*[:=]?[ \t]+' +
        '(?<stamp>(?:[0-9]{1,2}/[0-9]{1,2}/[0-9]{4}|[0-9]{4}-[0-9]{2}-[0-9]{2})(?:[ T][0-9]{1,2}:[0-9]{2}:[0-9]{2})?)' +
        '(?:\.[0-9]{1,7})?(?<meridiem> (?:AM|PM))?' +
        '(?:[ \t]*(?<zone>Z|UTC|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00)))?\.?[ \t]*\r?$'
    $hits = [regex]::Matches($Text,$pattern)
    if (!$hits.Count) { return '' }
    $fields = $hits[$hits.Count-1].Groups
    $stamp = ($fields['stamp'].Value -replace 'T',' ') + $fields['meridiem'].Value
    $formats = [string[]]@('M/d/yyyy H:mm:ss','M/d/yyyy h:mm:ss tt','yyyy-MM-dd HH:mm:ss','M/d/yyyy','yyyy-MM-dd')
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $date = [datetime]::MinValue
    if (![datetime]::TryParseExact($stamp,$formats,$culture,[Globalization.DateTimeStyles]::None,[ref]$date)) { return '' }
    $format = if ($stamp.Contains(':')) { 'yyyy-MM-dd HH:mm:ss' } else { 'yyyy-MM-dd' }
    $result = $date.ToString($format,$culture)
    if ($fields['zone'].Success) { $result += ' ' + $fields['zone'].Value.ToUpperInvariant() }
    return $result
}

function Get-LicenseExpiry([string]$Text) {
    return Get-LicenseDate $Text
}

# Observe only the downloader's Linux RX counters, including protocol overhead.
# Do not use these bytes as the size of a model or an estimate of completion.
function New-DownloadMeter([string]$DockerExe, [string]$Project, [string]$Service) {
    if ($Project -cnotmatch '^[a-z0-9][a-z0-9_.-]*$' -or $Service -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9_.-]*$') { return }
    [pscustomobject]@{
        Exe=$DockerExe; Project=$Project; Service=$Service; ContainerId=''
        Clock=[Diagnostics.Stopwatch]::StartNew(); Next=0; Started=0; SampleAt=0
        Process=$null; Output=$null; Errors=$null; ReceivedBytes=$null; BytesPerSecond=$null
    }
}

function Stop-DownloadMeter($Meter) {
    if (!$Meter -or !$Meter.Process) { return }
    # This process is only the short-lived local ps/exec probe, never Compose.
    try { if (!$Meter.Process.HasExited) { $Meter.Process.Kill() } } catch {}
    try { $Meter.Process.Dispose() } catch {}
    $Meter.Process = $Meter.Output = $Meter.Errors = $null
}

function Update-DownloadMeter($Meter) {
    if (!$Meter) { return }
    $now = $Meter.Clock.Elapsed.TotalSeconds
    try {
        if (!$Meter.Process) {
            if ($now -lt $Meter.Next) { return }
            $info = New-Object Diagnostics.ProcessStartInfo
            $info.FileName = $Meter.Exe
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $info.RedirectStandardOutput = $info.RedirectStandardError = $true
            foreach ($name in $privateNames) { $info.EnvironmentVariables.Remove($name) }
            if ($Meter.ContainerId) {
                $info.Arguments = "exec $($Meter.ContainerId) cat /proc/net/dev"
            } else {
                $info.Arguments = "ps -q --no-trunc --filter label=com.docker.compose.project=$($Meter.Project) --filter label=com.docker.compose.service=$($Meter.Service)"
            }
            $Meter.Process = [Diagnostics.Process]::Start($info)
            $Meter.Started = $now
            $Meter.Output = $Meter.Process.StandardOutput.ReadToEndAsync()
            $Meter.Errors = $Meter.Process.StandardError.ReadToEndAsync()
            return
        }
        # Never wait on the child or either pipe inside the download watchdog.
        if (!$Meter.Process.HasExited -or !$Meter.Output.IsCompleted -or !$Meter.Errors.IsCompleted) {
            if ($now - $Meter.Started -lt 5) { return }
            throw 'Probe timeout'
        }
        if ($Meter.Process.ExitCode -ne 0) { throw 'Probe failed' }
        $data = $Meter.Output.GetAwaiter().GetResult().Trim()
        Stop-DownloadMeter $Meter
        if (!$Meter.ContainerId) {
            if (!$data) { $Meter.Next = $now + 2; return }
            if ($data -cnotmatch '^[0-9a-f]{64}$') { throw 'Expected exactly one running downloader' }
            $Meter.ContainerId = $data
            return
        }
        $rx = $null
        foreach ($row in [regex]::Matches($data,'(?m)^[ \t]*([^:\s]+):[ \t]*(\d+)(?:[ \t]+\d+){15}[ \t]*\r?$')) {
            if ($row.Groups[1].Value -ne 'lo') { $rx += [long]$row.Groups[2].Value }
        }
        if ($null -eq $rx) { throw 'No RX counters' }
        $dt = $now - $Meter.SampleAt
        $Meter.BytesPerSecond = $null
        if ($null -ne $Meter.ReceivedBytes -and $rx -ge $Meter.ReceivedBytes -and $dt -gt 0) {
            $Meter.BytesPerSecond = ($rx - $Meter.ReceivedBytes) / $dt
        }
        $Meter.ReceivedBytes = $rx
        $Meter.SampleAt = $now
        $Meter.Next = $now + 4
    } catch {
        Stop-DownloadMeter $Meter
        $Meter.ContainerId = ''
        $Meter.ReceivedBytes = $Meter.BytesPerSecond = $null
        $Meter.Next = $now + 12
    }
}

function New-Folder([string]$Path) {
    [void][IO.Directory]::CreateDirectory($Path)
    if ((Get-Item -Force -LiteralPath $Path).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Refusing linked directory: $Path"
    }
}

function Assert-Free([long]$Required) {
    $free = ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($root))).AvailableFreeSpace
    if ($free -lt $Required) {
        throw ('Disk space: {0:N1} GiB available, {1:N1} GiB requested.' -f ($free/1GB), ($Required/1GB))
    }
}

function Get-TreeBytes([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { return 0L }
    return [long](Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum).Sum
}

function Write-Record([string]$Path, $Data) {
    $temp = Join-Path ([IO.Path]::GetDirectoryName($Path)) ("record-" + [guid]::NewGuid().ToString('N') + '.tmp')
    [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Data -Depth 6), $utf8)
    [IO.File]::Move($temp, $Path)
}

function Read-Record([string]$Path) {
    return ([IO.File]::ReadAllText($Path, $utf8) | ConvertFrom-Json)
}

function Get-Sha([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Never send a key on the command line, write a .env file, or log raw Docker output.
# Both pipes must be drained concurrently even while a large model is downloading.

function Invoke-Docker {
    param([string[]]$Arguments, [SecureString]$Credential, [string]$Billing, [switch]$QuietFailure)
    if ($localOnly -and ($Credential -or $Arguments[0] -notin @('info','image','load','compose','exec','port','network','logs','inspect','ps'))) {
        throw 'Docker operation blocked in local mode.'
    }
    $pi = New-Object Diagnostics.ProcessStartInfo
    $pi.FileName = $dockerExe
    $pi.WorkingDirectory = $payload
    $pi.UseShellExecute = $false
    $pi.CreateNoWindow = $true
    $pi.RedirectStandardOutput = $true
    $pi.RedirectStandardError = $true
    $pi.StandardOutputEncoding = $utf8
    $pi.StandardErrorEncoding = $utf8
    $pi.Arguments = ($Arguments | ForEach-Object {
        if ($_ -match '["\r\n]' -or $_.EndsWith('\')) { throw 'Unsafe Docker argument.' }
        '"' + $_ + '"'
    }) -join ' '
    foreach ($name in @('COMPOSE_ENV_FILES','COMPOSE_FILE','COMPOSE_PROFILES') + $privateNames) {
        $pi.EnvironmentVariables.Remove($name)
    }
    $pi.EnvironmentVariables['COMPOSE_DISABLE_ENV_FILE'] = '1'
    $pi.EnvironmentVariables['COMPOSE_ANSI'] = 'never'
    $proc = New-Object Diagnostics.Process
    $proc.StartInfo = $pi
    $running = $false
    try {
        if ($Credential) {
            if ($Arguments[0] -ne 'create' -or !$Billing) { throw 'Unexpected credential scope.' }
            $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Credential)
            try { $pi.EnvironmentVariables['ApiKey'] = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
            $pi.EnvironmentVariables['Billing'] = $Billing
        }
        $running = $proc.Start()
        $pi.EnvironmentVariables.Remove('ApiKey')
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        while (!$proc.WaitForExit(1000)) { Show-Activity }
        $outText = $stdout.GetAwaiter().GetResult()
        $errText = $stderr.GetAwaiter().GetResult()
        $code = $proc.ExitCode
        if ($code -ne 0 -and !$QuietFailure) {
            throw "docker $($Arguments[0]) failed (exit $code). Check Docker Desktop, Compose and available space."
        }
        return [pscustomobject]@{ Code=$code; Out=$outText.Trim(); Text=($outText + [Environment]::NewLine + $errText) }
    } finally {
        $pi.EnvironmentVariables.Remove('ApiKey')
        if ($running -and !$proc.HasExited) { $proc.Kill() }
        $proc.Dispose()
    }
}

function Invoke-Tar([string[]]$Options) {
    & $tarExe @Options
    if ($LASTEXITCODE -ne 0) { throw "tar $($Options[0]) failed (exit $LASTEXITCODE)." }
}

function Get-Failure([string]$Text, [int]$Code) {
    # Match a status field, never a bare number from progress or timestamps.
    $http = '(?im)\b(?:HTTP(?:/\d(?:\.\d)?)?(?:\s+error)?|status(?:\s*code)?|response\s+code|server returned)\s*[:=]?\s*'
    if ($Text -match '(?i)no space left|not enough space|disk full|disk quota exceeded|ENOSPC') { return 'disk' }
    if ($Text -match ($http + '(401|403)\b') -or
        $Text -match '(?i)unauthorized|forbidden|ContainerUseUnauthorized|invalid (api[ -]?key|subscription key)|\bMismatch\b|OutOfQuota|access denied|authentication failed|denied:') { return 'authorization' }
    if ($Text -match ($http + '(408|429|500|502|503|504)\b') -or
        $Text -match '(?i)context deadline exceeded|timed out|i/o timeout|connection (reset|refused|aborted)|unexpected EOF|temporary failure|TLS handshake timeout|too many requests|BillingEndpointBusy|CouldNotConnect|service unavailable|bad gateway|gateway timeout') { return 'transient' }
    if ($Code -ne 0 -or $Text -match '(?im)\[ERROR\]|\[FATAL\]|failed to download|exited with code [1-9]') { return 'other' }
    return 'ok'
}

function Wait-Retry([string]$Reason, [string]$Text, [int]$Number) {
    if ($Reason -ne 'transient' -or $Number -ge $MaxAttempts) { return $false }
    $delay = [int]($RetryDelaySeconds * [Math]::Pow(2, $Number - 1))
    if ($Text -match '(?im)Retry-After\s*[:=]\s*([^\r\n]+)') {
        $value = $Matches[1].Trim()
        $date = [DateTimeOffset]::MinValue
        if ($value -match '^(\d{1,9})\b') { $delay = [Math]::Max($delay, [int]$Matches[1]) }
        elseif ([DateTimeOffset]::TryParse($value, [ref]$date)) {
            $delay = [Math]::Max($delay, [int][Math]::Ceiling(($date - [DateTimeOffset]::UtcNow).TotalSeconds))
        }
    }
    if ($delay -gt 3600) { throw "Requested retry interval $delay s exceeds one hour. Wait before starting a new download." }
    Show-Activity "Retry in $delay s"
    Write-Status "  Temporary failure. Retry in $delay s."
    Start-Sleep -Seconds $delay
    return $true
}

function Get-SpeechAccess([string]$Type,[string]$Endpoint,[securestring]$Key) {
    if ($localOnly) { throw 'Endpoint access disabled.' }
    $prefix = "SPEECH_$Type"
    if (!$Endpoint) { $Endpoint = [Environment]::GetEnvironmentVariable($prefix + '_ENDPOINT_URI') }
    if (!$Endpoint) { $Endpoint = (Read-Host "$($prefix)_ENDPOINT_URI (https://...)").Trim() }
    $uri = $null
    if (![uri]::TryCreate($Endpoint, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -ne 'https' -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/') {
        throw 'Supply the HTTPS Speech resource endpoint without credentials, path, query or fragment.'
    }
    $request = [Net.HttpWebRequest]::Create($uri)
    $request.Method = 'HEAD'
    $request.Timeout = 10000
    $request.AllowAutoRedirect = $false
    $response = $null
    try { $response = $request.GetResponse() }
    catch [Net.WebException] {
        $response = $_.Exception.Response
        if (!$response) { throw 'Endpoint unreachable. Check DNS, proxy and TLS.' }
    }
    try { Write-Status "  Endpoint reachable (HTTP $([int]$response.StatusCode)). Key not checked yet." }
    finally { $response.Close() }
    if (!$Key) {
        $v = [Environment]::GetEnvironmentVariable($prefix + '_KEY')
        if ($v) { $Key = ConvertTo-SecureString $v -AsPlainText -Force }
        else { $Key = Read-Host "$($prefix)_KEY" -AsSecureString }
    }
    if (!$Key.Length) { throw "Empty $Type key." }
    return @{ Endpoint=$uri.GetLeftPart([UriPartial]::Authority); Key=$Key }
}

function Get-ImageId([string]$Name) {
    $r = Invoke-Docker @('image','inspect','--format','{{.Id}}',$Name) -QuietFailure
    if ($r.Code -eq 0 -and $r.Out -cmatch '^sha256:[0-9a-f]{64}$') { return $r.Out }
    return ''
}

function Get-SourceImage([string]$Tag) {
    if ($localOnly) { throw 'Image pull disabled.' }
    $source = "$repository`:$Tag"
    if (!$UseLocalImage) {
        for ($i=1; $i -le $MaxAttempts; $i++) {
            Show-Activity "Pulling image ($i/$MaxAttempts)"
            Write-Status "  Pull $source ($i/$MaxAttempts)"
            $r = Invoke-Docker @('pull',$source) -QuietFailure
            if (!$r.Code) { break }
            $reason = Get-Failure $r.Text $r.Code
            if (!(Wait-Retry $reason $r.Text $i)) { throw "Image pull failed ($reason, exit $($r.Code))." }
        }
    }
    $id = Get-ImageId $source
    if (!$id) { throw "Cannot find local image $source." }
    return $id
}

function Get-ReportVersion($Value) {
    # Allow short version identifiers only. Never include raw labels or manifests.
    if (($Value -is [string] -or $Value -is [int] -or $Value -is [long]) -and
        [string]$Value -cmatch '^[A-Za-z0-9][A-Za-z0-9_.+-]{0,127}\z') { return [string]$Value }
    return 'Not reported'
}

function Get-ImageReportInfo([string]$Path, $Entries, [string]$Tag) {
    $info = @{ Build='Not reported'; Version='Not reported'; Platform='Not reported' }
    # Read only the config referenced by the selected image in the verified TAR.
    $matching = @($Entries | Where-Object { $Tag -cin $_.RepoTags -or "docker.io/library/$Tag" -cin $_.RepoTags })
    if ($matching.Count -ne 1) { return $info }
    $member = $matching[0].Config
    if ($member -isnot [string] -or $member -cnotmatch '^(blobs/sha256/[a-f0-9]{64}|[a-f0-9]{64}\.json)\z') {
        return $info
    }
    try {
        $config = ((Invoke-Tar @('-xOf',$Path,$member)) -join '') | ConvertFrom-Json
        $labels = $config.config.Labels
        $info.Build = Get-ReportVersion $labels.'com.visualstudio.msdata.image.build.buildnumber'
        $info.Version = Get-ReportVersion $labels.'org.opencontainers.image.version'
        if ($config.os -cmatch '^[a-z0-9]{1,20}\z' -and $config.architecture -cmatch '^[a-z0-9_]{1,20}\z') {
            $info.Platform = "$($config.os)/$($config.architecture)"
        }
    } catch {
        Write-Status '  Image version labels unavailable. The verified image ID is recorded.'
    }
    return $info
}

function Test-ImageTar([string]$Path, [string]$Tag, [switch]$ReadBuildInfo) {
    $entries = @(Invoke-Tar @('-tf',$Path))
    if ($entries -notcontains 'manifest.json') { throw 'Missing Docker image manifest.' }
    $manifest = ((Invoke-Tar @('-xOf',$Path,'manifest.json')) -join '') | ConvertFrom-Json
    $tags = @($manifest | ForEach-Object { $_.RepoTags })
    if ($tags -notcontains $Tag -and $tags -notcontains "docker.io/library/$Tag") {
        throw "Docker archive does not contain $Tag."
    }
    if ($ReadBuildInfo) { return Get-ImageReportInfo $Path $manifest $Tag }
}

function Save-NewImage {
    if (!$online -or $localOnly) { throw 'Online build not requested.' }
    $id = Get-SourceImage $ImageTag
    $image = 'speech-offline:' + $id.Substring(7,12)
    $existing = Get-ImageId $image
    if ($existing -and $existing -cne $id) { throw 'Local tag conflict.' }
    if (!$existing) { $null = Invoke-Docker @('tag',$id,$image) }
    if ((Get-ImageId $image) -cne $id) { throw 'Image ID mismatch.' }
    Show-Activity 'Saving image TAR'
    $imageTar = Join-Path $payload "archive/$tarName"
    $null = Invoke-Docker @('save','-o',"$imageTar.partial",$image)
    Test-ImageTar "$imageTar.partial" $image
    [IO.File]::Move("$imageTar.partial",$imageTar)
    Write-Record (Join-Path $sourceDir 'image.json') @{Id=$id; Sha256=(Get-Sha $imageTar); SourcePulled=(!$UseLocalImage); SettingsSha256=(Get-Sha $marker)}
}

function Read-SpeechContainer {
    Write-Host '  1  Speech to text     2  Custom speech to text     3  Neural text to speech'
    $choice = Read-Host 'Container [1]'
    switch ($choice.Trim()) {
        { $_ -in @('','1','speech-to-text') } { return 'speech-to-text' }
        { $_ -in @('2','custom-speech-to-text') } { return 'custom-speech-to-text' }
        { $_ -in @('3','neural-text-to-speech') } { return 'neural-text-to-speech' }
        default { throw 'Select one Speech container (1, 2 or 3).' }
    }
}

function Get-SpeechTagTable([string]$Container) {
    # Keep only the highest stable amd64 version for each locale or full voice name.
    $uri = "https://mcr.microsoft.com/v2/azure-cognitive-services/speechservices/$Container/tags/list"
    try { $tags = (Invoke-RestMethod -Uri $uri -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop).tags }
    catch { throw 'MCR tag lookup failed. Check network/proxy settings or supply an explicit -Tag.' }
    $suffix = if ($Container -eq 'speech-to-text') { '(?:-sichuan)?' } else { '-[a-z0-9]+neural' }
    $pattern = '^([0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5})-amd64-([a-z]{2,3}-[a-z]{2}' + $suffix + ')\z'
    $latest = @{}
    foreach ($item in $tags) {
        if ($item -cnotmatch $pattern) { continue }
        $name = $Matches[2]
        $v = [version]$Matches[1]
        if (!$latest.ContainsKey($name) -or $v -gt $latest[$name]) { $latest[$name] = $v }
    }
    if (!$latest.Count) { throw 'No stable amd64 tags returned. Supply an explicit -Tag.' }
    return $latest
}

function Select-SpeechTag([string]$Container, [string]$Locale, [string]$Voice) {
    $latest = Get-SpeechTagTable $Container
    $tts = $Container -eq 'neural-text-to-speech'
    $name = if ($tts) { $Voice } else { $Locale }
    if (!$name) {
        $preferred = if ($tts) { @('en-us-arianeural','en-us-jennyneural','zh-cn-xiaoxiaoneural') }
                     else { @('zh-tw','en-us','ja-jp','ko-kr','zh-cn','zh-hk') }
        $names = @(($preferred + @($latest.Keys | Sort-Object)) | Select-Object -Unique |
            Where-Object { $latest.ContainsKey($_) -and (!$Locale -or $_.StartsWith("$Locale-")) })
        if (!$names.Count) { throw "No stable tag for $Locale. Check the MCR tag list." }
        $label = if ($tts) { 'Voice' } else { 'Locale' }
        $limit = 8
        while ($true) {
            for ($i=0; $i -lt [Math]::Min($limit,$names.Count); $i++) {
                $key = $names[$i]
                Write-Host ('  {0,3}  {1,-36} {2}-amd64-{1}' -f ($i+1),$key,$latest[$key])
            }
            if ($limit -lt $names.Count) { Write-Host '  A    Show all available options' }
            $answer = (Read-Host "$label [1] (number or name)").Trim()
            if ($answer -eq 'a') { $limit=$names.Count; continue }
            if (!$answer) { $answer='1' }
            if ($answer -match '^[1-9][0-9]{0,4}\z' -and [int]$answer -le $names.Count) {
                $name = $names[[int]$answer - 1]
                break
            }
            if ($answer -in $names) { $name = $answer; break }
            Write-Host 'Select one listed value.' -ForegroundColor Yellow
        }
    }
    if (!$latest.ContainsKey($name)) { throw "No stable amd64 tag for $name. Check -Locale or -Voice." }
    return "$($latest[$name])-amd64-$($name.ToLowerInvariant())"
}

function Resolve-SpeechSelection([string]$Container,[string]$Tag,[string]$Image,[string]$Locale,[string]$Voice,[bool]$UseLocalImage) {
    if (!$Container) { $Container = Read-SpeechContainer }
    $Container = $Container.ToLowerInvariant()
    if ($Container -cnotin @('speech-to-text','custom-speech-to-text','neural-text-to-speech')) { throw 'Unsupported Speech container.' }
    $repository = "mcr.microsoft.com/azure-cognitive-services/speechservices/$Container"
    if ($Image) {
        if ($Tag) { throw 'Use either -Tag or -Image.' }
        if (!$Image.StartsWith($repository + ':',[StringComparison]::Ordinal)) { throw "Use the official $repository image with a tag." }
        $Tag = $Image.Substring($repository.Length + 1)
        if (!$Tag) { throw 'Missing image tag.' }
    }
    $Locale = $Locale.ToLowerInvariant()
    if ($Locale -and $Locale -cnotmatch '^[a-z]{2,3}-[a-z]{2}(?:-sichuan)?\z') { throw 'Use a Speech locale such as zh-TW or en-US.' }
    $tts = $Container -eq 'neural-text-to-speech'
    $custom = $Container -eq 'custom-speech-to-text'
    if ($Voice) {
        if (!$tts) { throw '-Voice applies to neural-text-to-speech only.' }
        if ($Voice -notmatch '^[a-z]{2,3}-[a-z]{2}-[a-z0-9]+neural\z') { throw 'Use a full voice name such as en-US-AriaNeural.' }
        if ($Locale -and !$Voice.ToLowerInvariant().StartsWith("$Locale-")) { throw 'The voice does not match -Locale.' }
    }
    if (!$Tag) {
        if ($custom -or $UseLocalImage) { $Tag = 'latest' }
        else { $Tag = Select-SpeechTag $Container $Locale $Voice }
    }
    if ($Tag -cnotmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z') { throw 'Invalid Speech image tag.' }
    if (!$custom) {
        $target = if ($Tag -ceq 'latest') {
            if ($tts) { 'en-us-arianeural' } else { 'en-us' }
        } elseif ($Tag -cmatch '^[0-9]+\.[0-9]+\.[0-9]+-amd64-(.+?)(?:-preview|-ubuntu)?\z') {
            $Matches[1]
        } else { throw 'Expected latest or a versioned amd64 Speech image tag.' }
        if ($tts) {
            if ($target -cnotmatch '^([a-z]{2,3}-[a-z]{2})-[a-z0-9]+neural\z') { throw 'Expected a voice-specific neural TTS tag.' }
            $detected = $Matches[1]
            if ($Voice -and $Voice -ne $target) { throw 'The image tag does not match -Voice.' }
            if (!$Voice) { $Voice = $target }
        } else {
            if ($target -cnotmatch '^[a-z]{2,3}-[a-z]{2}(?:-sichuan)?\z') { throw 'Expected a locale-specific STT tag.' }
            $detected = $target
        }
        if ($Locale -and $Locale -ne $detected) { throw 'The image tag does not match -Locale. Supply an explicit matching -Tag.' }
        $Locale = $detected
    }
    if ($Locale) {
        $parts = $Locale.Split('-')
        $parts[1] = $parts[1].ToUpperInvariant()
        $Locale = $parts -join '-'
        if ($Voice) { $Voice = $Locale + $Voice.Substring($Locale.Length) }
    }
    return [pscustomobject]@{Container=$Container;Repository=$repository;Tag=$Tag;Locale=$Locale;Voice=$Voice}
}

function Get-LocalEndpoint([string]$Id) {
    $binding = (Invoke-Docker @('port',$Id,'5000/tcp')).Out
    if ($binding -cnotmatch '^127\.0\.0\.1:([1-9][0-9]{0,4})\z') { throw 'Expected a single loopback port for Speech.' }
    return "http://$binding"
}

function Test-Ready([string]$Base) {
    $req = [Net.HttpWebRequest]::Create("$Base/ready")
    $req.Proxy = $null
    $req.AllowAutoRedirect = $false
    # Speech can spend over three seconds preparing a single /ready response.
    # Keep the per-request limit distinct from the overall startup deadline.
    $req.Timeout = 15000
    try { $response = $req.GetResponse() }
    catch [Net.WebException] { if ($_.Exception.Response) { $_.Exception.Response.Close() }; return $false }
    try { return ([int]$response.StatusCode -eq 200) } finally { $response.Close() }
}

function Invoke-SpeechDownload([string]$Type,$Access) {
    if ($localOnly) { throw 'Downloads disabled during local validation.' }
    $model = $Type -eq 'model'
    $timeout = if ($model) { $ModelDownloadTimeoutMinutes } else { $LicenseDownloadTimeoutMinutes }
    $directory = if ($model) { $modelsDir } else { $licenseDir }
    $name = "$project-$Type"
    # The Docker client gets credentials through its own environment. Do not
    # persist raw output. A temporary container must be removed even on error.
    $options = @('create','--pull','never','--name',$name,'-e','ApiKey','-e','Billing',
        '--memory',$Memory,'--cpus',$Cpus)
    if ($custom) { $options += @('-v',"$($modelsDir):/usr/local/models") }
    if ($model) {
        $options += @('-p','127.0.0.1::5000',$image,'Eula=accept',"ModelId=$ModelId")
    } else {
        $options += @('-v',"$($licenseDir):/license",$image,'Eula=accept','DownloadLicense=True','Mounts:License=/license')
    }
    for ($attempt=1; $attempt -le $MaxAttempts; $attempt++) {
        $id = $null
        $meter = $null
        $detail = ''
        $reason = 'other'
        $code = -1
        Write-Status "  Download $Type ($attempt/$MaxAttempts)"
        Show-Activity "Starting $Type download"
        try {
            $result = Invoke-Docker $options -Credential $Access.Key -Billing $Access.Endpoint -QuietFailure
            if ($result.Code -or $result.Out -cnotmatch '^[0-9a-f]{64}\z') {
                throw "Cannot create $name. Check mounts, Docker resources and container names."
            }
            $id = $result.Out
            if ((Invoke-Docker @('inspect','--format','{{.Image}}',$id)).Out -cne $imageId) { throw 'Downloader image mismatch.' }
            $null = Invoke-Docker @('start',$id)
            if ($model) { $base = Get-LocalEndpoint $id }
            $meter = New-DownloadMeter $dockerExe $project $Type
            $meter.ContainerId = $id
            $nextLog = 30
            $lastLength = 0L
            while ($true) {
                $state = (Invoke-Docker @('inspect','--format','{{.State.Status}}:{{.State.ExitCode}}',$id)).Out
                $running = $state -eq 'running:0'
                $code = [int]($state.Split(':')[-1])
                $files = @(Get-ChildItem -LiteralPath $directory -Recurse -File -Force | Where-Object { $_.Length })
                if ($model) {
                    if ($running -and $files.Count -and (Test-Ready $base)) {
                        Write-Status "  Model service ready. $($files.Count) files."
                        return
                    }
                } else {
                    $lic = Join-Path $directory 'license.dat'
                    if ([IO.File]::Exists($lic)) {
                        $length = (Get-Item -LiteralPath $lic).Length
                        if ($length -gt 0 -and (!$running -or $lastLength -eq $length)) {
                            if (!$running -and $code) { $ui.DownloadExit = $code }
                            Write-Status "  License file found ($state). Offline validation required."
                            return
                        }
                        $lastLength = $length
                    }
                }
                if (!$running -or $meter.Clock.Elapsed.TotalMinutes -ge $timeout) {
                    $detail = (Invoke-Docker @('logs','--tail','150',$id) -QuietFailure).Text
                    $reason = Get-Failure $detail $code
                    if ($running) { $reason='timeout' }
                    if ($reason -eq 'ok') { $reason='incomplete' }
                    break
                }
                Update-DownloadMeter $meter
                $progress = Format-DownloadStatus $meter $files.Count
                Show-Activity "$Type ($attempt/$MaxAttempts)  $progress"
                if ($meter.Clock.Elapsed.TotalSeconds -ge $nextLog) {
                    Write-Status "  $Type ($attempt/$MaxAttempts) $progress"
                    $nextLog += 30
                }
                Start-Sleep -Seconds 1
            }
        } finally {
            Stop-DownloadMeter $meter
            if ($id) {
                $removed = Invoke-Docker @('rm','-f',$id) -QuietFailure
                if ($removed.Code) { throw "Remove temporary container $name. It may still contain a credential." }
            }
        }
        Write-Status "  $Type download failed ($reason, $state)."
        if (!(Wait-Retry $reason $detail $attempt)) {
            throw "Speech $Type download failed ($reason, $state). Check the resource, tier, region and Docker."
        }
    }
}

# Send a complete one-second silent WAV to the local Speech WebSocket. A final
# recognition result tests the model pipeline, not transcription accuracy.
function Test-SpeechSocket([string]$Base, [string]$Locale) {
    if ($Base -cnotmatch '^http://127\.0\.0\.1:[1-9][0-9]{0,4}\z') { throw 'Expected a local Speech endpoint.' }
    $url = $Base.Replace('http:', 'ws:') + '/speech/recognition/conversation/cognitiveservices/v1?format=simple'
    if ($Locale) { $url += '&language=' + [Uri]::EscapeDataString($Locale) }
    $id = [guid]::NewGuid().ToString('N')
    $ws = [Net.WebSockets.ClientWebSocket]::new()
    $deadline = [Threading.CancellationTokenSource]::new(90000)
    $token = $deadline.Token
    $encoding = [Text.Encoding]::UTF8
    try {
        $ws.Options.Proxy = [Net.WebProxy]::new()
        $ws.Options.SetRequestHeader('X-ConnectionId', [guid]::NewGuid().ToString('N'))
        $null = $ws.ConnectAsync([uri]$url, $token).GetAwaiter().GetResult()
        $ts = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ',[Globalization.CultureInfo]::InvariantCulture)
        $common = "X-RequestId: $id`r`nX-Timestamp: $ts`r`n"
        $settings = @{
            'speech.config' = '{"context":{"system":{"name":"Speech offline probe","version":"1.0"}}}'
            'speech.context' = '{}'
        }
        foreach ($path in 'speech.config','speech.context') {
            $data = $encoding.GetBytes($common + "Path: $path`r`nContent-Type: application/json`r`n`r`n" + $settings[$path])
            $null = $ws.SendAsync([ArraySegment[byte]]::new($data), 'Text', $true, $token).GetAwaiter().GetResult()
        }

        # PCM 16 kHz, mono, 16-bit. Speech frames start with a big-endian header length.
        $wav = [IO.MemoryStream]::new()
        $writer = [IO.BinaryWriter]::new($wav)
        try {
            $writer.Write($encoding.GetBytes('RIFF')); $writer.Write([int]32036)
            $writer.Write($encoding.GetBytes('WAVEfmt ')); $writer.Write([int]16)
            $writer.Write([int16]1); $writer.Write([int16]1)
            $writer.Write([int]16000); $writer.Write([int]32000)
            $writer.Write([int16]2); $writer.Write([int16]16)
            $writer.Write($encoding.GetBytes('data')); $writer.Write([int]32000)
            $header = $wav.ToArray()
        } finally { $writer.Dispose() }
        $chunk = [byte[]]::new(3200)
        for ($index = 0; $index -le 11; $index++) {
            $prefix = $common + "Path: audio`r`n"
            if ($index -eq 0) { $prefix += "Content-Type: audio/x-wav`r`n" }
            $bytes = $encoding.GetBytes($prefix)
            [byte[]]$frame = @(($bytes.Length -shr 8), ($bytes.Length -band 255)) + $bytes
            if ($index -eq 0) { $frame += $header }
            elseif ($index -lt 11) { $frame += $chunk } # last frame signals end of audio
            $null = $ws.SendAsync([ArraySegment[byte]]::new($frame), 'Binary', $true, $token).GetAwaiter().GetResult()
        }
        $buffer = [byte[]]::new(65536)
        while ($ws.State -eq 'Open') {
            $count = 0
            do {
                if ($count -eq $buffer.Length) { throw 'Speech message exceeds the probe size limit.' }
                $segment = [ArraySegment[byte]]::new($buffer, $count, ($buffer.Length - $count))
                $msg = $ws.ReceiveAsync($segment, $token).GetAwaiter().GetResult()
                $count += $msg.Count
            } until ($msg.EndOfMessage)
            if ($msg.MessageType -ne 'Text') { break }
            $parts = $encoding.GetString($buffer,0,$count) -split '\r?\n\r?\n',2
            if ($parts[0] -match '(?im)^Path:\s*turn\.end\s*$') { break }
            if ($parts[0] -notmatch '(?im)^Path:\s*speech\.phrase\s*$') { continue }
            $result = $parts[1] | ConvertFrom-Json -ErrorAction Stop
            $status = [string]$result.RecognitionStatus
            if ($status -in 'Success','NoMatch','InitialSilenceTimeout','EndOfDictation') {
                return "STT WebSocket: $status (silent WAV)"
            }
            break
        }
        throw 'No valid final Speech recognition status for silent WAV.'
    } finally { $ws.Dispose(); $deadline.Dispose() }
}

function Test-SpeechApi([string]$Base,[string]$Kind,[string]$Locale,[string]$Voice) {
    $Base = $Base.TrimEnd('/')
    if ($Base -cnotmatch '^http://127\.0\.0\.1:[1-9][0-9]{0,4}\z') { throw 'Expected a local Speech endpoint.' }
    if ($Kind -in 'speech-to-text','custom-speech-to-text') { return Test-SpeechSocket $Base $Locale }
    if ($Kind -ne 'neural-text-to-speech') { throw 'Unknown Speech container type.' }

    # Use the voice's canonical spelling when the local image supports discovery.
    Add-Type -AssemblyName System.Net.Http
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(90)
    $client.MaxResponseContentBufferSize = 8MB
    $reply = $voices = $body = $null
    try {
        $voices = $client.GetAsync("$Base/cognitiveservices/voices/list").GetAwaiter().GetResult()
        if ($voices.IsSuccessStatusCode) {
            $items = $voices.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -ErrorAction Stop
            $match = $items | Where-Object {
                (!$Locale -or $_.Locale -eq $Locale) -and
                (!$Voice -or $_.ShortName -eq $Voice -or $_.ShortName -eq "$($_.Locale)-$Voice")
            } | Select-Object -First 1
            if (!$match) { throw 'The local container did not list the requested voice.' }
            $Locale = $match.Locale
            $Voice = $match.ShortName
        } elseif ([int]$voices.StatusCode -notin 404,405,501) { throw 'Voice discovery request failed.' }
        if ($Locale -notmatch '^[a-zA-Z0-9-]+$' -or $Voice -notmatch '^[a-zA-Z0-9_-]+$') {
            throw 'A valid local synthesis voice and locale are required.'
        }
        $ssml = "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='$Locale'><voice name='$Voice'>123</voice></speak>"
        $body = [Net.Http.StringContent]::new($ssml,[Text.Encoding]::UTF8,'application/ssml+xml')
        $client.DefaultRequestHeaders.Add('X-Microsoft-OutputFormat','riff-16khz-16bit-mono-pcm')
        $client.DefaultRequestHeaders.Add('User-Agent','OfflineSpeechProbe/1.0')
        $reply = $client.PostAsync("$Base/cognitiveservices/v1",$body).GetAwaiter().GetResult()
        if ([int]$reply.StatusCode -ne 200) { throw "Speech synthesis returned HTTP $([int]$reply.StatusCode)." }
        $audio = $reply.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        if ($audio.Length -lt 512 -or [Text.Encoding]::ASCII.GetString($audio,0,4) -cne 'RIFF' -or
            [Text.Encoding]::ASCII.GetString($audio,8,4) -cne 'WAVE') { throw 'Missing synthesized WAV audio.' }
        return "NTTS: $Voice ($($audio.Length) WAV bytes)"
    } finally {
        foreach ($obj in $reply,$voices,$body,$client) { if ($obj) { $obj.Dispose() } }
    }
}

function Get-ComposeArgs([string]$Name, [string]$File) {
    return @('compose','-p',$Name,'--project-directory',$payload,'-f',$File)
}

function Stop-Project([string[]]$Prefix) {
    $result = Invoke-Docker ($Prefix + @('down','--timeout','15')) -QuietFailure
    if ($result.Code) {
        throw "Cleanup failed for project $($Prefix[2]). Inspect this project before continuing."
    }
}

function Assert-Plain([string]$Path, [switch]$Folder) {
    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or ($item.PSIsContainer -ne $Folder.IsPresent)) {
        throw "Expected an ordinary file or directory: $Path"
    }
    if (!$Folder -and !$item.Length) { throw "Empty file: $Path" }
}

function Copy-Verified([string]$From,[string]$To,[string]$Digest) {
    if (!(Test-Path -LiteralPath $To)) {
        # A cancelled copy must not leave partial files in the package inventory.
        $tmp = Join-Path $runDir ([guid]::NewGuid().ToString('N') + '.partial')
        [IO.File]::Copy($From,$tmp,$false)
        if ((Get-Sha $tmp) -cne $Digest) { throw 'Staging copy verification failed.' }
        [IO.File]::Move($tmp,$To)
    } else {
        Assert-Plain $To
        if ((Get-Sha $To) -cne $Digest) { throw "Staged copy differs. Nothing overwritten: $To" }
    }
}

function Assert-SameFiles($Expected,$Actual) {
    if ((@($Expected | Sort-Object) -join "`n") -cne (@($Actual | Sort-Object) -join "`n")) {
        throw 'File inventory or SHA256 mismatch. No files will be refreshed.'
    }
}

function Get-Inventory([string]$Directory, [string[]]$Members) {
    foreach ($member in $Members) {
        $path = Join-Path $Directory $member
        $items = @(Get-Item -LiteralPath $path -Force)
        if ($items[0].PSIsContainer) { $items += @(Get-ChildItem -LiteralPath $path -Recurse -Force) }
        foreach ($item in $items) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected link in package.' }
            if (!$item.PSIsContainer) {
                $relative = $item.FullName.Substring($Directory.Length + 1).Replace('\','/')
                "$(Get-Sha $item.FullName)  $relative"
            }
        }
    }
}

function Copy-ModelTree([string]$From,[string]$To) {
    Assert-Plain $From -Folder
    New-Folder $To
    foreach ($item in Get-ChildItem -LiteralPath $From -Force) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Model tree contains a link.' }
        if ($item.Name -match '(?i)\.(?:log|stderr|stdout)$') { continue }
        if ($item.Name -match '(?i)^(?:\.env(?:\..*)?|\.git|keys?\.txt|license\.dat)$|\.(?:pem|pfx|key|partial|tmp)$') {
            throw 'Unexpected file in model source. Select a complete model-only directory.'
        }
        $output = Join-Path $To $item.Name
        if ($item.PSIsContainer) { Copy-ModelTree $item.FullName $output }
        else { Copy-Verified $item.FullName $output (Get-Sha $item.FullName) }
    }
}

function Stage-LocalFiles {
    Assert-Plain $speechDir -Folder
    Assert-Plain $licenseDir -Folder
    $file = Join-Path $licenseDir 'license.dat'
    Assert-Plain $file
    $to = Join-Path $payload 'azure-ai-speech/license'
    New-Folder $to
    Copy-Verified $file (Join-Path $to 'license.dat') (Get-Sha $file)
    if ($custom) {
        Copy-ModelTree $modelsDir (Join-Path $payload 'azure-ai-speech/models')
    }
    $files = @(Get-Inventory $payload $assetMembers)
    $sourceFiles = @(Get-Inventory $sourcePayload $assetMembers | Where-Object { $_ -notmatch '(?i)\.(?:log|stderr|stdout)$' })
    Assert-SameFiles $sourceFiles $files
    if ($custom -and $files.Count -lt 2) { throw 'No custom model files.' }
    $result = @{Files=$files; ImageSha256=$imageHash; SettingsSha256=$savedImage.SettingsSha256}
    if (Test-Path -LiteralPath $checkpointPath) {
        Assert-Plain $checkpointPath
        $old = Read-Record $checkpointPath
        if ($old.ImageSha256 -cne $imageHash -or $old.SettingsSha256 -cne $savedImage.SettingsSha256) { throw 'Checkpoint changed.' }
        Assert-SameFiles $old.Files $files
    }
    return $result
}

function Get-RuntimeYaml([switch]$TestMode) {
    $name = $RuntimeContainerName
    $mapping = "$($Port):5000"
    $restart = 'always'
    $network = 'meebot'
    $networkMode = 'external: true'
    $output = 'output'
    if ($TestMode) {
        $name = $testProject
        $mapping = '127.0.0.1::5000'
        $restart = 'no'
        $network = 'isolated'
        $networkMode = 'internal: true'
        $output = "test-output-$testProject"
    }
    $lines = @(
        'services:'
        '  speech:'
        "    image: '$image'"
        '    pull_policy: never'
        "    container_name: '$name'"
        "    restart: '$restart'"
        "    mem_limit: '$Memory'"
        "    cpus: '$Cpus'"
        '    ports:'
        "      - '$mapping'"
        '    environment:'
        "      Eula: 'accept'"
        "      'Mounts:License': '/license'"
        "      'Mounts:Output': '/output'"
        '    volumes:'
        '      - ./azure-ai-speech/license:/license:ro'
        "      - ./azure-ai-speech/$($output):/output"
        if ($custom) { '      - ./azure-ai-speech/models:/usr/local/models:ro' }
        '    networks:'
        "      - $network"
        'networks:'
        "  $($network):"
        "    $networkMode"
    )
    return ($lines -join "`n") + "`n"
}

function Read-ModelInfo([string]$Id) {
    $info = @{Name='Not reported'; Version='Not reported'; ManifestId='Not reported'; Acoustic='Not reported'}
    # Read only public model identifiers from the tested container. Do not
    # interpret a schema version or an image tag as a model version.
    $list = Invoke-Docker @('exec',$Id,'ls','-1','/usr/local/models') -QuietFailure
    if ($list.Code) { return $info }
    $names = @($list.Out -split '\r?\n')
    $manifest = @($names | Where-Object { $_ -cmatch '^model_manifest_[a-f0-9-]{36}\.yaml\z' })
    if ($manifest.Count -eq 1) {
        $info.ManifestId = $manifest[0].Substring(15,36)
        $data = Invoke-Docker @('exec',$Id,'cat',"/usr/local/models/$($manifest[0])") -QuietFailure
        if (!$data.Code) {
            foreach ($field in 'name','version') {
                if ($data.Out -cmatch ("(?m)^  " + $field + ":\s*['`"]?([A-Za-z0-9_.+-]{1,128})['`"]?\s*$")) {
                    $info[$field] = Get-ReportVersion $Matches[1]
                }
            }
        }
    }
    $acoustic = @($names | Where-Object { $_ -cmatch '^am_[a-zA-Z0-9_-]+_model_info\.json\z' })
    if ($acoustic.Count -eq 1) {
        $data = Invoke-Docker @('exec',$Id,'cat',"/usr/local/models/$($acoustic[0])") -QuietFailure
        if (!$data.Code) {
            try { $info.Acoustic = Get-ReportVersion ($data.Out | ConvertFrom-Json).ModelName } catch {}
        }
    }
    return $info
}

# Internal-only Docker networks can suppress published ports. Forward local
# test connections over docker exec instead of adding a network with egress.
function Start-SpeechTunnel([string]$DockerExe,[string]$Id) {
    if ($Id -cnotmatch '^[0-9a-f]{12,64}\z') { throw 'Invalid Speech container ID.' }
    if (!('SpeechLoopbackTunnel' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Threading.Tasks;

public sealed class SpeechLoopbackTunnel : IDisposable {
    private readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    private readonly List<TcpClient> clients = new List<TcpClient>();
    private readonly List<Task> workers = new List<Task>();
    private readonly string exe, id;
    private readonly Task accept;
    private bool stopped;
    public string Base { get; private set; }

    public SpeechLoopbackTunnel(string docker, string container) {
        exe = docker;
        id = container;
        listener.Start();
        Base = "http://127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port;
        accept = Listen();
    }

    private async Task Listen() {
        try {
            while (true) {
                var client = await listener.AcceptTcpClientAsync().ConfigureAwait(false);
                lock (clients) {
                    if (stopped) { client.Close(); return; }
                    clients.Add(client);
                    workers.RemoveAll(t => t.IsCompleted);
                    workers.Add(Forward(client));
                }
            }
        } catch (ObjectDisposedException) {
        } catch (SocketException) { }
    }

    // Process.StandardInput can buffer small HTTP requests on .NET Framework.
    private static async Task Send(Stream source, Stream input) {
        byte[] data = new byte[16384];
        int count;
        while ((count = await source.ReadAsync(data, 0, data.Length).ConfigureAwait(false)) > 0) {
            await input.WriteAsync(data, 0, count).ConfigureAwait(false);
            await input.FlushAsync().ConfigureAwait(false);
        }
    }

    private async Task Forward(TcpClient client) {
        // Preserve stdin on fd 4 before launching the two background cats.
        // End the other direction when either the client or the service closes.
        const string command = "exec 3<>/dev/tcp/127.0.0.1/5000 || exit 1; exec 4<&0; " +
            "cat <&3 & rx=$!; cat <&4 >&3 & tx=$!; wait -n; kill $rx $tx 2>/dev/null; wait";
        var info = new ProcessStartInfo(exe, "exec -i " + id + " /bin/bash -c \"" + command + "\"") {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
            RedirectStandardOutput = true, RedirectStandardError = true
        };
        foreach (string name in new[] { "SPEECH_LICENSE_KEY", "SPEECH_MODEL_KEY", "ApiKey", "Billing",
            "SPEECH_LICENSE_ENDPOINT_URI", "SPEECH_MODEL_ENDPOINT_URI" }) info.EnvironmentVariables.Remove(name);
        try {
            using (var proc = Process.Start(info)) {
                try {
                    proc.BeginErrorReadLine();
                    Stream socket = client.GetStream();
                    var send = Send(socket, proc.StandardInput.BaseStream);
                    var receive = proc.StandardOutput.BaseStream.CopyToAsync(socket);
                    await Task.WhenAny(send, receive).ConfigureAwait(false);
                } finally {
                    client.Close();
                    try { proc.StandardInput.Close(); } catch (IOException) { }
                    if (!proc.WaitForExit(1500)) proc.Kill();
                }
            }
        } catch (IOException) {
        } catch (InvalidOperationException) {
        } finally {
            client.Close();
            lock (clients) clients.Remove(client);
        }
    }

    public void Dispose() {
        Task[] active;
        lock (clients) {
            if (stopped) return;
            stopped = true;
            listener.Stop();
            foreach (var client in clients.ToArray()) client.Close();
            workers.Add(accept);
            active = workers.ToArray();
        }
        Task.WaitAll(active, 5000);
    }
}
'@
    }
    return [SpeechLoopbackTunnel]::new($DockerExe,$Id)
}

function Stop-SpeechTunnel($Tunnel) {
    if ($Tunnel) { $Tunnel.Dispose() }
}

function Test-Offline {
    $yaml = Get-RuntimeYaml
    if (Test-Path -LiteralPath $runtimeYaml) {
        Assert-Plain $runtimeYaml
        if ([IO.File]::ReadAllText($runtimeYaml) -cne $yaml) { throw 'Existing deployment YAML differs. No overwrite.' }
    } else { [IO.File]::WriteAllText($runtimeYaml,$yaml,$utf8) }
    $null = Invoke-Docker ((Get-ComposeArgs $project $runtimeYaml) + @('config','--quiet'))
    $testProject = $project + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
    New-Folder (Join-Path $payload "azure-ai-speech/test-output-$testProject")
    $testYaml = Join-Path $runDir "$testProject.yaml"
    [IO.File]::WriteAllText($testYaml,(Get-RuntimeYaml -TestMode),$utf8)
    $prefix = Get-ComposeArgs $testProject $testYaml
    $tunnel = $null
    try {
        $null = Invoke-Docker ($prefix + @('up','-d','--pull','never'))
        $id = (Invoke-Docker ($prefix + @('ps','-a','-q','speech'))).Out
        if ($id -cnotmatch '^[0-9a-f]{12,64}\z' -or (Invoke-Docker @('inspect','--format','{{.Image}}',$id)).Out -cne $imageId) {
            throw 'Test image does not match the packaged image.'
        }
        if ((Invoke-Docker @('network','inspect','--format','{{.Internal}}',"$($testProject)_isolated")).Out -ne 'true') {
            throw 'Speech validation requires an internal Docker network.'
        }
        try { $base = Get-LocalEndpoint $id }
        catch {
            Write-Status '  Internal network has no published port. Using a loopback-only Docker exec connection.'
            $tunnel = Start-SpeechTunnel $dockerExe $id
            $base = $tunnel.Base
        }
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (!(Test-Ready $base)) {
            $state = (Invoke-Docker @('inspect','--format','{{.State.Status}}:{{.State.ExitCode}}',$id)).Out
            if ($state -ne 'running:0' -or $timer.Elapsed.TotalSeconds -ge $ReadyTimeoutSeconds) {
                $log = (Invoke-Docker @('logs','--tail','150',$id) -QuietFailure).Text
                $reason = Get-Failure $log 1
                if ($log -match '(?i)license (?:has )?expired|invalid license') { $reason='license' }
                throw "Offline Speech /ready failed ($state, $reason). Check license, models, mounts and resource limits."
            }
            Show-Activity 'Waiting for offline /ready'
            Start-Sleep -Seconds 2
        }
        Write-Status '  Isolated network, pinned image and /ready verified.'
        Show-LicenseInfo (Invoke-Docker @('logs',$id)).Text
        $ui.Model = Read-ModelInfo $id
        Show-Activity 'Testing local Speech API'
        $ui.Probe = Test-SpeechApi $base $Container $Locale $Voice
        if (!$ui.Probe) { throw 'Speech API returned no test result.' }
        Write-Status "  $($ui.Probe)"
    } finally {
        try { Stop-SpeechTunnel $tunnel } finally { Stop-Project $prefix }
    }
}

function Lock-PackageFiles([string]$Package, [string]$Checksum) {
    # Allow readers, but prevent replacement between final verification and cleanup.
    Assert-Plain $Package
    Assert-Plain $Checksum
    $published.Package = [IO.File]::OpenRead($Package)
    $published.Checksum = [IO.File]::OpenRead($Checksum)
}

function Test-PackageContents([string]$Archive, [string[]]$Expected) {
    $verify = Join-Path $runDir ('verify-' + [guid]::NewGuid().ToString('N'))
    New-Folder $verify
    Show-Activity 'Extracting and comparing SHA-256'
    Write-Status '  Checking full extraction and comparing SHA256 for every file.'
    Invoke-Tar @('-xzf',$Archive,'-C',$verify)
    Assert-SameFiles $Expected @(Get-Inventory $verify @('.'))
    Assert-Plain (Join-Path $verify 'azure-ai-speech/output') -Folder
}

function Publish-Package($Checkpoint) {
    $members = @("archive/$tarName","archive/$yamlName",'azure-ai-speech/output') + $assetMembers
    $expected = @($Checkpoint.Files) + @("$imageHash  archive/$tarName", "$(Get-Sha $runtimeYaml)  archive/$yamlName")
    $packageName = "package-$slug-container-$buildId.tar.gz"
    $destination = Join-Path $archiveDir $packageName
    $sum = Join-Path $archiveDir 'SHA256SUMS.txt'
    $specificSum = Join-Path $archiveDir "SHA256SUMS-$buildId.txt"
    if (Test-Path -LiteralPath $specificSum) {
        $sum = $specificSum
    } elseif (Test-Path -LiteralPath $sum) {
        Assert-Plain $sum
        if ([IO.File]::ReadAllText($sum) -notmatch ('^[a-f0-9]{64}  ' + [regex]::Escape($packageName) + '\r?\n?$')) {
            $sum = $specificSum
        }
    }
    $ui.Archive = $destination
    $ui.Sum = $sum
    if (Test-Path -LiteralPath $destination) {
        Show-Activity 'Verifying existing package'
        Assert-Plain $destination
        $published.Package = [IO.File]::OpenRead($destination)
        $digest = Get-Sha $destination
        if (Test-Path -LiteralPath $sum) {
            Assert-Plain $sum
            $published.Checksum = [IO.File]::OpenRead($sum)
            if ([IO.File]::ReadAllText($sum).Trim() -cne "$digest  $packageName") { throw 'Existing package checksum mismatch.' }
        }
        # A matching sidecar alone cannot prove that this package contains the
        # same image, models and license as the workspace we are about to remove.
        Assert-Free ((Get-TreeBytes $payload) + 256MB)
        Test-PackageContents $destination $expected
        # Recovery after an interruption between the two publication moves.
        # Only repair a missing checksum after every extracted file matches.
        if (!$published.Checksum) {
            $tempSum = Join-Path $runDir ('checksums-' + [guid]::NewGuid().ToString('N') + '.tmp')
            [IO.File]::WriteAllText($tempSum, "$digest  $packageName" + [char]10, $utf8)
            [IO.File]::Move($tempSum,$sum)
            $published.Checksum = [IO.File]::OpenRead($sum)
            if ([IO.File]::ReadAllText($sum).Trim() -cne "$digest  $packageName") { throw 'Checksum verification failed.' }
        }
        $ui.Digest = $digest
        Write-Status "  Existing archive verified against $sum. No overwrite."
        return
    }
    if (Test-Path -LiteralPath $sum) { throw "Checksum file already exists: $sum" }
    $serial = [guid]::NewGuid().ToString('N')
    $tempFile = Join-Path $runDir "package-$serial.partial"
    Assert-Free ([long](2.05 * (Get-TreeBytes $payload)) + 256MB)
    Assert-SameFiles $expected @(Get-Inventory $payload $members)
    Show-Activity 'Compressing archive'
    Invoke-Tar (@('-czf',$tempFile,'--options','gzip:compression-level=1','-C',$payload) + $members)
    Test-PackageContents $tempFile $expected
    $digest = Get-Sha $tempFile
    $tempSum = Join-Path $runDir "checksums-$serial.tmp"
    [IO.File]::WriteAllText($tempSum, "$digest  $packageName" + [char]10, $utf8)
    [IO.File]::Move($tempFile,$destination)
    try { [IO.File]::Move($tempSum,$sum) } catch {
        [IO.File]::Move($destination,$tempFile)
        throw
    }
    Lock-PackageFiles $destination $sum
    if ([IO.File]::ReadAllText($sum).Trim() -cne "$digest  $packageName" -or (Get-Sha $destination) -cne $digest) {
        throw 'Published archive or checksum verification failed. Docker image retained.'
    }
    $ui.Digest = $digest
    Write-Status "  Package: $destination"
    Write-Status "  SHA256:  $digest"
    Write-Status "  Checksum file: $sum"
}

function Format-ReportDate([string]$Value) {
    if (!$Value) { return 'Not reported' }
    if ($Value.Length -eq 19) { return "$Value (time zone not reported)" }
    return $Value
}

function New-PackageReportText($Checkpoint, $ImageInfo) {
    $source = 'Not reported'
    if ($meta.SourceTag -is [string] -and $meta.SourceTag -cmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}\z') {
        $source = "$($repository):$($meta.SourceTag)"
    }
    $lines = @(
        'Azure AI Speech | Offline package'
        '====================================='
        "Build ID           $buildId"
        "Initial builder    v$($meta.Version)"
        "Report generator   v$version"
        "Service            $Container"
        if ($Locale) { "Locale             $Locale" }
        if ($Voice) { "Voice              $Voice" }
        "Runtime name       $RuntimeContainerName"
        "Host port          $Port"
        "Package            $([IO.Path]::GetFileName($ui.Archive))"
        "Package SHA-256    $($ui.Digest)"
        ''
        '[License]'
        "Valid from         $(Format-ReportDate $ui.ValidFrom)"
        "Expires            $(Format-ReportDate $ui.Expiry)"
        "Days remaining     $($ui.LicenseDays.Display)"
        "As of              $($ui.LicenseDays.AsOf)"
        "Offline API test   Passed | $($ui.Probe)"
        'License dates come from the container log. Days remaining is a calendar-day snapshot.'
        ''
        '[Container image]'
        "Source             $source"
        if ($meta.SourceTag -match '^([0-9]+\.[0-9]+\.[0-9]+)-') { "Container version  $($Matches[1])" }
        "Image build        $($ImageInfo.Build)"
        if ($ImageInfo.Version -ne 'Not reported') { "OCI version        $($ImageInfo.Version)" }
        "Platform           $($ImageInfo.Platform)"
        "Offline tag        $image"
        "Image ID           $imageId"
        "Image TAR SHA-256  $imageHash"
        ''
        '[Model]'
        if ($custom) {
            "Model source       Custom Speech | $($Checkpoint.Files.Count - 1) files"
            if ($ModelId) { "Model ID (input)   $ModelId" }
        } else { 'Model source       Bundled with container image' }
        "Model name         $($ui.Model.Name)"
        "Model version      $($ui.Model.Version)"
        "Manifest ID        $($ui.Model.ManifestId)"
        "Acoustic model     $($ui.Model.Acoustic)"
    )
    return ($lines -join [Environment]::NewLine) + [Environment]::NewLine
}

function Publish-PackageReport($Checkpoint, $ImageInfo) {
    if (!$published.Package.CanRead -or !$published.Checksum.CanRead -or $ui.Digest -cnotmatch '^[0-9a-f]{64}\z') {
        throw 'Report requires a verified package and checksum.'
    }
    $text = New-PackageReportText $Checkpoint $ImageInfo
    $report = Join-Path $archiveDir "package-info-$buildId.txt"
    if (Test-Path -LiteralPath $report) {
        Assert-Plain $report
        $previous = [IO.File]::ReadAllText($report, $utf8)
        # Preserve earlier snapshots across calendar days and v2.0.5 recovery.
        $snapshot = '(?m)^(?:(?:Days remaining|As of) +[^\r\n]*|Report generator +v2\.0\.[56])\r?\n'
        if ($previous -cne $text -and ($previous -creplace $snapshot,'') -ceq ($text -creplace $snapshot,'')) {
            $report = Join-Path $archiveDir "package-info-$buildId-$($ui.LicenseDays.Date).txt"
        }
    }
    if (!(Test-Path -LiteralPath $report)) {
        $temp = Join-Path $runDir ('report-' + [guid]::NewGuid().ToString('N') + '.tmp')
        [IO.File]::WriteAllText($temp, $text, $utf8)
        [IO.File]::Move($temp, $report)
    }
    Assert-Plain $report
    $published.Report = [IO.File]::OpenRead($report)
    if ([IO.File]::ReadAllText($report, $utf8) -cne $text) {
        throw "Package report conflict. Existing file retained: $report"
    }
    $ui.Report = $report
    Write-Status "  Package report: $report"
}

function Assert-CleanupDirectory([string]$Path) {
    # Also reject redirected ancestors above the build root.
    for ($dir = [IO.DirectoryInfo]::new($Path); $null -ne $dir; $dir = $dir.Parent) {
        if (!$dir.Exists -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Missing or linked cleanup directory: $($dir.FullName)"
        }
    }
}

function Get-WorkspaceRemovalPlan([string]$Path, [string[]]$AllowedLinks) {
    # Enumerate one level at a time. Never descend into a junction or symlink.
    Assert-CleanupDirectory $Path
    foreach ($entry in Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            if ($entry.PSIsContainer -or $entry.FullName -cnotin $AllowedLinks) {
                throw "Unexpected link in build workspace: $($entry.FullName)"
            }
        } elseif ($entry.PSIsContainer) {
            Get-WorkspaceRemovalPlan $entry.FullName $AllowedLinks
            continue
        }
        if ($entry.Attributes -band [IO.FileAttributes]::ReadOnly) {
            throw "Read-only workspace file: $($entry.FullName)"
        }
        $entry
    }
    # Children precede their parent. Delete only empty directories.
    Get-Item -LiteralPath $Path -Force -ErrorAction Stop
}

function Open-BuildLock {
    $path = Join-Path $workRoot 'builder.lock'
    try { return [IO.File]::Open($path,'OpenOrCreate','ReadWrite','None') }
    catch [IO.DirectoryNotFoundException] {
        # Another successful build may have removed its empty root between
        # New-Folder and Open. Never retry a sharing violation or a recovery.
        if (!$online) { throw }
        New-Folder $workRoot
        return [IO.File]::Open($path,'OpenOrCreate','ReadWrite','None')
    }
}

function Remove-IdleWorkRoot {
    $expected = [IO.Path]::GetFullPath((Join-Path $root '.speech-v2'))
    $path = Join-Path $expected 'builder.lock'
    if (!$success -or !$lock.CanWrite -or $workRoot -cne $expected -or $lock.Name -ine $path) {
        throw 'Unexpected work directory or lock.'
    }
    # Enumerate all entries, including hidden ones, while still holding the lock.
    Assert-CleanupDirectory $expected
    $entries = [IO.DirectoryInfo]::new($expected).GetFileSystemInfos()
    if ($entries.Length -ne 1 -or $entries[0].FullName -cne $path) { return $false }
    $unsafe = [IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::ReadOnly
    if (($entries[0].Attributes -band $unsafe) -or $lock.Length -ne 0) {
        throw 'Expected an ordinary, empty builder.lock. Work directory retained.'
    }

    # On Windows another builder's exclusive handle blocks deletion. Never
    # retry deletion or recursively remove a directory that became busy.
    $lock.Dispose()
    Assert-CleanupDirectory $expected
    [IO.File]::Delete($path)
    [IO.Directory]::Delete($expected,$false)
    return $true
}

function Remove-VerifiedBuildWorkspace {
    if (!$success -or !$lock.CanWrite -or !$published.Package.CanRead -or !$published.Checksum.CanRead -or !$published.Report.CanRead -or
        $ui.Digest -cnotmatch '^[0-9a-f]{64}\z' -or
        $buildId -cnotmatch '^[0-9]{8}_[0-9]{6}_[a-f0-9]{8}\z') {
        throw 'Workspace cleanup requires a locked, verified build.'
    }
    $base = [IO.Path]::GetFullPath((Join-Path $root '.speech-v2'))
    $original = Join-Path $base $buildId
    $staging = Join-Path $base "local-$buildId"
    $output = [IO.Path]::GetFullPath((Join-Path $root 'archive'))
    $name = "package-$slug-container-$buildId.tar.gz"
    if ($workRoot -cne $base -or $sourceDir -cne $original -or $runDir -cne $staging -or
        $published.Package.Name -ine $ui.Archive -or $published.Checksum.Name -ine $ui.Sum -or
        $published.Report.Name -notin @((Join-Path $output "package-info-$buildId.txt"),
            (Join-Path $output "package-info-$buildId-$($ui.LicenseDays.Date).txt")) -or
        $ui.Archive -cne (Join-Path $output $name) -or
        $ui.Sum -cnotin @((Join-Path $output 'SHA256SUMS.txt'), (Join-Path $output "SHA256SUMS-$buildId.txt"))) {
        throw 'Workspace or package path does not match this build.'
    }
    Assert-CleanupDirectory $original
    Assert-CleanupDirectory $output
    $record = Join-Path $original 'build.json'
    Assert-Plain $record
    if ((Read-Record $record).BuildId -cne $buildId) { throw 'Build marker changed before cleanup.' }

    # Validate both directory trees before deleting the first file.
    $plan = @(Get-WorkspaceRemovalPlan $staging @())
    $plan += @(Get-WorkspaceRemovalPlan $original @())

    foreach ($entry in $plan) {
        $path = $entry.FullName
        Assert-CleanupDirectory ([IO.Path]::GetDirectoryName($path))
        if ($entry.PSIsContainer) {
            [IO.Directory]::Delete($path, $false)
        } else {
            [IO.File]::Delete($path)
        }
    }
    if ((Test-Path -LiteralPath $staging) -or (Test-Path -LiteralPath $original)) {
        throw 'Workspace directories still exist.'
    }
    return Remove-IdleWorkRoot
}

function Remove-VerifiedBuildImage {
    # Called only after the offline checks and successful package publication/verification.
    if (!$success -or $ui.Digest -cnotmatch '^[0-9a-f]{64}$' -or
        $imageId -cnotmatch '^sha256:[0-9a-f]{64}$' -or
        $image -cne ('speech-offline:' + $imageId.Substring(7,12))) {
        throw 'Image cleanup requires a verified package and pinned image.'
    }

    if ($KeepDockerImage) { return @{Label='KEEP'; Message="Kept Docker image $image by request."} }
    # Docker can untag a shared image even when it is in use. Check stopped containers too.
    $users = Invoke-Docker @('ps','-a','-q','--filter',"ancestor=$imageId") -QuietFailure
    if ($users.Code) { throw 'Could not check Docker container references. Cleanup skipped.' }
    if ($users.Out) {
        return @{Label='KEEP'; Message="A container still references $image or a descendant."}
    }

    # Remove only our exact tags. Never delete by ID or force deletion. Old checkpoints
    # cannot tell whether the source was supplied by the user, so keep its MCR tag.
    $refs = @($image)
    if ($savedImage.PSObject.Properties['SourcePulled'] -and
        $savedImage.SourcePulled -is [bool] -and $savedImage.SourcePulled -and
        $meta.SourceTag -is [string] -and $meta.SourceTag -cmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}\z') {
        $refs += "$($repository):$($meta.SourceTag)"
    }
    foreach ($ref in $refs) {
        # In particular, :latest may have been updated by a different build.
        $current = Get-ImageId $ref
        if ($current -cne $imageId) {
            if ($ref -ceq $image) { throw 'Build tag changed or unavailable. Cleanup skipped.' }
            Write-Status "  Skipped source tag $ref (absent, changed or unavailable)."
            continue
        }
        $rm = Invoke-Docker @('image','rm','--no-prune',$ref) -QuietFailure
        if ($rm.Code) { throw "Docker could not remove $ref (exit $($rm.Code)). No forced removal." }
        Write-Status "  Removed Docker tag $ref."
    }

    # Do not claim deletion just because a tag disappeared or Docker became unreachable.
    $remaining = Invoke-Docker @('image','ls','--all','--quiet','--no-trunc') -QuietFailure
    if ($remaining.Code) { throw 'Could not verify the final Docker image state.' }
    if ($imageId -cin ($remaining.Out -split '\s+')) {
        return @{Label='KEEP'; Message='Build tag removed. Image remains in Docker under another reference.'}
    }
    return @{Label='CLEAN'; Message="Removed Docker image $image."}
}

try {
    $mode = if ($online) { 'New build' } else { 'Local recovery' }
    Write-Host ''
    Write-BuildBadge 'BUILD' "Speech Offline Package   v$version   |   $mode" DarkBlue
    Write-Host "        $buildId"
    Write-Host ''
    if ($online) {
        $selection = Resolve-SpeechSelection $Container $Tag $Image $Locale $Voice $UseLocalImage.IsPresent
        if (!$PSBoundParameters.ContainsKey('Port') -and !$LicenseKey -and !$env:SPEECH_LICENSE_KEY) {
            $entered = (Read-Host 'Offline host port [5000]').Trim()
            if ($entered) { $Port = [int]$entered }
        }
        $custom = $selection.Container -eq 'custom-speech-to-text'
        if (!$custom -and ($ModelId -or $ModelEndpointUri -or $ModelKey -or $ModelsPath -or $SkipCustomModelDownload)) {
            throw 'Model download arguments apply to Custom STT only.'
        }
        if ($ModelsPath -and !$SkipCustomModelDownload) { throw 'Use -ModelsPath with -SkipCustomModelDownload.' }
        if ($custom -and !$SkipCustomModelDownload -and !$ModelId) {
            $ModelId = $env:SPEECH_MODEL_ID
            if (!$ModelId) { $ModelId = (Read-Host 'SPEECH_MODEL_ID').Trim() }
            if (!$ModelId) { throw 'Custom Speech model ID required.' }
        }
        $tts = $selection.Container -eq 'neural-text-to-speech'
        if (!$Memory) { $Memory = if ($tts) { '16g' } else { '8g' } }
        if (!$Cpus) { $Cpus = if ($tts) { '8' } else { '4' } }
        if (!$RuntimeContainerName) {
            $RuntimeContainerName = switch ($selection.Container) {
                'speech-to-text' { 'azure-ai-speech-stt-' + $selection.Locale.ToLowerInvariant() }
                'custom-speech-to-text' { 'azure-ai-speech-custom-stt' }
                'neural-text-to-speech' { 'azure-ai-speech-ntts' }
            }
        }
        $meta = [ordered]@{
            Version=$version; BuildId=$buildId; Container=$selection.Container; SourceTag=$selection.Tag
            Locale=$selection.Locale; Voice=$selection.Voice; ModelId=$ModelId
            RuntimeContainerName=$RuntimeContainerName; Memory=$Memory; Cpus=$Cpus; Port=$Port
        }
    }
    Start-BuildStep 1 'Environment' 'Checking Docker and disk space'
    $root = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BuildRoot))
    if ($root -notmatch '^[a-zA-Z]:\\') { throw 'Use a local Windows drive.' }
    $workRoot = Join-Path $root '.speech-v2'
    $archiveDir = Join-Path $root 'archive'
    $sourceDir = Join-Path $workRoot $buildId
    $sourcePayload = Join-Path $sourceDir 'package'
    $marker = Join-Path $sourceDir 'build.json'
    if (!$online) {
        foreach ($dir in $root,$workRoot,$sourceDir,$sourcePayload) { Assert-Plain $dir -Folder }
    }
    foreach ($dir in $root,$workRoot,$archiveDir) { New-Folder $dir }
    $lock = Open-BuildLock
    $runDir = Join-Path $workRoot "local-$buildId"
    New-Folder $runDir
    if (Get-ChildItem -LiteralPath $runDir -Force -Recurse -Attributes ReparsePoint | Select-Object -First 1) {
        throw 'Unexpected links in local staging area.'
    }
    $logFile = Join-Path $archiveDir "log-local-$buildId.log"
    if (Test-Path -LiteralPath $logFile) { Assert-Plain $logFile }
    $logPath = $logFile
    Write-Status "Speech Offline Package Builder v$version  |  Build $buildId"
    Write-Status 'STEP 1  Environment'
    if (!$online) {
        Assert-Plain $marker
        $meta = Read-Record $marker
        if ($meta.Version -cnotin @('2.0.5',$version) -or $meta.BuildId -cne $buildId -or !$meta.Container -or !$meta.SourceTag) {
            throw 'Incompatible Speech checkpoint.'
        }
        $selection = Resolve-SpeechSelection $meta.Container $meta.SourceTag '' $meta.Locale $meta.Voice $true
        $RuntimeContainerName = $meta.RuntimeContainerName
        $Memory = $meta.Memory
        $Cpus = $meta.Cpus
        $Port = $meta.Port
        $ModelId = $meta.ModelId
    }
    if ($RuntimeContainerName -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,126}\z' -or
        $Memory -notmatch '^[1-9][0-9]{0,7}[gmk]\z' -or $Cpus -notmatch '^(?:0|[1-9][0-9]{0,3})(?:\.[0-9]{1,3})?\z' -or
        [double]$Cpus -le 0 -or $Port -lt 1 -or $Port -gt 65535) { throw 'Invalid runtime name, memory, CPU or port.' }
    if ($ModelId -and $ModelId -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z') { throw 'Invalid Custom Speech model ID.' }
    $Container = $selection.Container
    $repository = $selection.Repository
    $Locale = $selection.Locale
    $Voice = $selection.Voice
    $imageTag = $selection.Tag
    $custom = $Container -eq 'custom-speech-to-text'
    $slug = "azure-ai-$Container"
    if ($Container -eq 'speech-to-text') { $slug += '-' + $Locale.ToLowerInvariant() }
    $tarName = "oci-$slug.tar"
    $speechDir = Join-Path $sourcePayload 'azure-ai-speech'
    $licenseDir = Join-Path $speechDir 'license'
    $modelsDir = Join-Path $speechDir 'models'
    $assetMembers = @('azure-ai-speech/license/license.dat')
    if ($custom) { $assetMembers += 'azure-ai-speech/models' }
    if ($online) {
        if (Test-Path -LiteralPath $sourceDir) { throw 'New build ID already exists.' }
        foreach ($dir in $sourceDir,$sourcePayload,(Join-Path $sourcePayload 'archive'),$speechDir,$licenseDir) { New-Folder $dir }
        if ($custom) { New-Folder $modelsDir }
        if ($SkipCustomModelDownload) {
            if (!$ModelsPath) { $ModelsPath = Join-Path $root 'azure-ai-speech/models' }
            $ModelsPath = (Get-Item -LiteralPath $ModelsPath -Force).FullName
            Assert-Plain $ModelsPath -Folder
            if (($modelsDir + '\').StartsWith($ModelsPath.TrimEnd('\') + '\',[StringComparison]::OrdinalIgnoreCase)) {
                throw 'Use a dedicated model source outside the destination.'
            }
        }
        Write-Record $marker $meta
    }
    Write-BuildBadge 'IMAGE' "$Container  |  $imageTag" DarkBlue
    Write-Status "  $Container  |  $imageTag"
    Show-Activity 'Checking Docker and disk space'
    $payload = $sourcePayload
    $dockerExe = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
    $tarExe = (Get-Command tar.exe -CommandType Application | Select-Object -First 1).Source
    Assert-Free ($MinFreeGB * 1GB)
    if ((Invoke-Docker @('info','--format','{{.OSType}}')).Out -ne 'linux') { throw 'Linux containers required.' }
    $null = Invoke-Docker @('compose','version')
    if ($online) {
        Clear-ActivityLine
        $licenseAccess = Get-SpeechAccess 'LICENSE' $LicenseEndpointUri $LicenseKey
        if ($custom -and !$SkipCustomModelDownload) { $modelAccess = Get-SpeechAccess 'MODEL' $ModelEndpointUri $ModelKey }
    }
    Complete-BuildStep 'Docker, Compose, tar'
    Start-BuildStep 2 'Image & TAR' 'Checking image'
    if ($online) { Save-NewImage }
    Show-Activity 'Checking SHA-256'
    $imageRecord = Join-Path $sourceDir 'image.json'
    Assert-Plain $imageRecord
    $savedImage = Read-Record $imageRecord
    if ($savedImage.SettingsSha256 -cne (Get-Sha $marker)) { throw 'Build settings changed.' }
    $imageId = $savedImage.Id
    $imageHash = $savedImage.Sha256
    if ($imageId -cnotmatch '^sha256:[0-9a-f]{64}$' -or $imageHash -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid image checkpoint.' }
    $image = 'speech-offline:' + $imageId.Substring(7,12)
    Assert-Plain (Join-Path $sourcePayload 'archive') -Folder
    $originalTar = Join-Path $sourcePayload "archive/$tarName"
    Assert-Plain $originalTar
    if ((Get-Sha $originalTar) -cne $imageHash) { throw 'Image TAR SHA256 mismatch.' }
    $imageInfo = Test-ImageTar $originalTar $image -ReadBuildInfo
    $existing = Get-ImageId $image
    if (!$existing) {
        Write-Status '  Restoring the pinned image from the local verified TAR.'
        $null = Invoke-Docker @('load','-i',$originalTar)
    }
    if ((Get-ImageId $image) -cne $imageId) { throw 'Local image ID mismatch. No pull allowed.' }
    Write-Status "  Image and TAR verified for $image."
    Complete-BuildStep $image
    Start-BuildStep 3 'Speech assets' 'Preparing files'
    if ($online) {
        if ($custom) {
            if ($SkipCustomModelDownload) { Copy-ModelTree $ModelsPath $modelsDir }
            else { Invoke-SpeechDownload 'model' $modelAccess }
        }
        Invoke-SpeechDownload 'license' $licenseAccess
        if ($ui.DownloadExit) {
            Complete-BuildStep "License received (exit $($ui.DownloadExit)). Checking offline." 'CHECK'
        } else { Complete-BuildStep 'License received' }
    } else { Complete-BuildStep 'Using existing files' 'LOCAL' }
    $localOnly = $true
    Start-BuildStep 4 'File validation' 'Checking model and license'
    $payload = Join-Path $runDir 'package'
    $runtimeYaml = Join-Path $payload "archive/$yamlName"
    $checkpointPath = Join-Path $runDir 'models.json'
    New-Folder $payload
    foreach ($sub in 'archive','azure-ai-speech/license','azure-ai-speech/output') { New-Folder (Join-Path $payload $sub) }
    Copy-Verified $originalTar (Join-Path $payload "archive/$tarName") $imageHash
    $checkpoint = Stage-LocalFiles
    $summary = if ($custom) { "$($checkpoint.Files.Count - 1) model files" } else { 'Bundled model' }
    Complete-BuildStep "$summary and license"
    Start-BuildStep 5 'Offline service' 'Starting isolated container'
    Test-Offline
    Assert-SameFiles $checkpoint.Files @(Get-Inventory $payload $assetMembers)
    if (![IO.File]::Exists($checkpointPath)) {
        Write-Record $checkpointPath $checkpoint
        Write-Status '  Runtime verified. Local checkpoint committed.'
    }
    Complete-BuildStep "/ready OK | $($ui.Probe)"
    Start-BuildStep 6 'Package' 'Checking inputs'
    Publish-Package $checkpoint
    Show-Activity 'Writing package report'
    Publish-PackageReport $checkpoint $imageInfo
    Complete-BuildStep 'SHA-256 and report verified'
    Write-Status 'SUCCESS. Offline tests and package verification passed.'
    $success = $true
    # Cleanup is best effort: a Docker conflict cannot invalidate a verified package.
    try {
        $cleanup = Remove-VerifiedBuildImage
    } catch {
        $cleanup = @{Label='WARN'; Message="Package verified. Image cleanup incomplete: $($_.Exception.Message)"}
    }
    $color = switch ($cleanup.Label) { 'CLEAN' {'DarkGreen'} 'KEEP' {'DarkBlue'} default {'DarkYellow'} }
    Write-BuildBadge $cleanup.Label $cleanup.Message $color
    try { Write-Status "  $($cleanup.Label)  $($cleanup.Message)" } catch { Write-Warning 'Could not log the Docker cleanup result.' }
    # Docker uses the staged package as its working directory. Clean files last,
    # still holding builder.lock and only on the verified success path.
    try {
        $removedRoot = Remove-VerifiedBuildWorkspace
        $state = 'CLEAN'
        $detail = "Removed workspace for $buildId."
        if ($removedRoot) { $detail += ' Removed empty .speech-v2.' }
    } catch {
        $state = 'WARN'
        $detail = "Workspace cleanup incomplete for $buildId. $($_.Exception.Message)"
    }
    Write-BuildBadge $state $detail $(if ($state -eq 'CLEAN') { 'DarkGreen' } else { 'DarkYellow' })
    try { Write-Status "  $state  $detail" } catch { Write-Warning 'Could not log the workspace cleanup result.' }
    Write-Host ''
    Write-BuildBadge 'READY' ("Package verified in " + (Format-Elapsed $ui.BuildTimer.Elapsed)) DarkGreen
    Write-Host "  Package    $($ui.Archive)"
    Write-Host "  Checksums  $($ui.Sum)"
    Write-Host "  Report     $($ui.Report)"
    Write-Host "  SHA-256    $($ui.Digest)"
} catch {
    $message = $_.Exception.Message
    if ($ui.Timer) { Complete-BuildStep 'Stopped' 'FAIL' }
    Write-BuildBadge 'ERROR' $message DarkRed
    if ($logPath) {
        try { [IO.File]::AppendAllText($logPath, "FAILED: $message" + [Environment]::NewLine, $utf8) } catch {}
    }
    if ($licenseDir -and $imageRecord -and [IO.File]::Exists($imageRecord) -and
        [IO.File]::Exists((Join-Path $licenseDir 'license.dat'))) {
        Write-Host "Local-only recovery: -RecoverLocal $buildId with the same -BuildRoot."
    } else { Write-Host 'Local recovery requires the completed image TAR, image.json, license and applicable models.' }
} finally {
    if ($published.Report) { $published.Report.Dispose() }
    if ($published.Checksum) { $published.Checksum.Dispose() }
    if ($published.Package) { $published.Package.Dispose() }
    if ($null -ne $lock) { $lock.Dispose() }
    Clear-ActivityLine
    if ($logPath) { Write-Host "  Log        $logPath" }
    Write-Host ''
}
if (!$success) { exit 1 }
