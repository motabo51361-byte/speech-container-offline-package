#requires -Version 5.1
# Run with powershell.exe or pwsh -NoProfile -NonInteractive -File ./tests/smoke.ps1
# Import only the functions under test. Never run the builder's entry point.
$ErrorActionPreference = 'Stop'
$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'build-speech-offline-package.ps1'
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors -join [Environment]::NewLine) }
$functions = $ast.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.FunctionDefinitionAst]
}
foreach ($name in 'Read-SpeechContainer','Get-SpeechTagTable','Select-SpeechTag','Resolve-SpeechSelection',
                  'Get-LicenseDate','Get-LicenseDays') {
    $definition = @($functions | Where-Object { $_.Name -eq $name })
    if ($definition.Count -ne 1) { throw "Expected one top-level definition of $name." }
    . ([scriptblock]::Create($definition[0].Extent.Text))
}

$stt = 'speech-to-text'
$custom = 'custom-speech-to-text'
$tts = 'neural-text-to-speech'
$base = 'mcr.microsoft.com/azure-cognitive-services/speechservices'
$script:answers = [Collections.Generic.Queue[string]]::new()
$script:queries = 0
$script:mcrMode = 'normal'

function Read-Host([string]$Prompt) {
    if (!$script:answers.Count) { throw "Unexpected prompt: $Prompt" }
    return $script:answers.Dequeue()
}

function Invoke-RestMethod($Uri, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing) {
    $script:queries++
    if ($script:mcrMode -eq 'offline') { throw 'Simulated MCR outage' }
    if ($script:mcrMode -eq 'empty') { return [pscustomobject]@{tags=@('latest','6.0.0-arm64-en-us')} }
    $root = 'https://mcr.microsoft.com/v2/azure-cognitive-services/speechservices'
    if ($Uri -ceq "$root/speech-to-text/tags/list") {
        $tags = @(
            '4.10.0-amd64-zh-tw','4.9.0-amd64-zh-tw','4.20.0-amd64-zh-tw-preview','latest',
            '5.5.0-amd64-en-us','5.5.0-amd64-de-de','5.5.0-amd64-es-es','5.5.0-amd64-fr-fr',
            '5.5.0-amd64-ko-kr','5.5.0-amd64-it-it','5.5.0-amd64-zh-hk','5.5.0-amd64-ja-jp'
        )
    } elseif ($Uri -ceq "$root/neural-text-to-speech/tags/list") {
        $tags = @(
            '4.9.3-amd64-en-us-jennyneural','4.9.3-amd64-en-us-arianeural',
            '4.9.2-amd64-en-us-arianeural','4.9.5-amd64-en-us-arianeural-ubuntu',
            '4.9.3-amd64-zh-cn-xiaoxiaoneural'
        )
    } else { throw "Unexpected request: $Uri" }
    return [pscustomobject]@{tags=$tags}
}

function Assert-Equal($Actual, [string]$Expected, [string]$Label) {
    if ($null -eq $Actual -or [string]$Actual -cne $Expected) {
        throw "$Label expected '$Expected', got '$Actual'."
    }
}

function Assert-Selection($Options, $Kind, $Tag, $Locale='', $Voice='', [string[]]$Answers=@()) {
    foreach ($answer in $Answers) { $script:answers.Enqueue($answer) }
    $result = @(Resolve-SpeechSelection @Options 6>$null)
    Assert-Equal $result.Count 1 'Selection count'
    Assert-Equal $script:answers.Count 0 'Unused answers'
    $item = $result[0]
    Assert-Equal $item.Container $Kind 'Container'
    Assert-Equal $item.Repository "$base/$Kind" 'Repository'
    Assert-Equal $item.Tag $Tag 'Image tag'
    Assert-Equal $item.Locale $Locale 'Locale'
    Assert-Equal $item.Voice $Voice 'Voice'
}

function Assert-Rejected($Options, $Reason) {
    try { $null = Resolve-SpeechSelection @Options 6>$null }
    catch {
        if ($_.Exception.Message -notlike $Reason) { throw }
        return
    }
    throw "Expected rejection matching '$Reason'."
}

# Explicit images, local builds and custom models need no tag lookup.
$image = "$base/speech-to-text:5.5.0-amd64-zh-tw"
Assert-Selection @{Container=$stt;Image=$image} $stt '5.5.0-amd64-zh-tw' 'zh-TW'
Assert-Selection @{Container=$stt;Tag='latest'} $stt 'latest' 'en-US'
Assert-Selection @{Container=$tts;UseLocalImage=$true} $tts 'latest' 'en-US' 'en-US-arianeural'
Assert-Selection @{} $custom 'latest' -Answers '2'
Assert-Selection @{Container=$custom;Locale='fr-FR'} $custom 'latest' 'fr-FR'
Assert-Rejected @{Container=$stt;Image='other.invalid/image:latest'} '*official*'
Assert-Rejected @{Container=$tts;Image=$image} '*official*'
Assert-Rejected @{Container=$stt;Image="$image/extra"} '*Invalid Speech image tag*'
Assert-Rejected @{Container=$stt;Image=$image;Tag='latest'} '*either*'
Assert-Rejected @{Container=$stt;Locale='zh-TW';UseLocalImage=$true} '*does not match*'
Assert-Rejected @{Container=$stt;Voice='en-US-AriaNeural'} '*-Voice applies*'
Assert-Rejected @{Container=$tts;Locale='zh-TW';Voice='en-US-AriaNeural'} '*does not match*'
Assert-Equal $script:queries 0 'Unexpected MCR lookups'

# Defaults, invalid input followed by a retry, expanded menu, voice filtering and numeric version order.
Assert-Selection @{} $stt '4.10.0-amd64-zh-tw' 'zh-TW' -Answers @('','')
Assert-Selection @{} $stt '5.5.0-amd64-en-us' 'en-US' -Answers @('1','0','2')
Assert-Selection @{Container=$stt} $stt '5.5.0-amd64-de-de' 'de-DE' -Answers @('A','de-DE')
Assert-Selection @{Container=$stt;Locale='zh-tw'} $stt '4.10.0-amd64-zh-tw' 'zh-TW'
Assert-Selection @{} $tts '4.9.3-amd64-en-us-arianeural' 'en-US' 'en-US-arianeural' -Answers @('3','1')
Assert-Selection @{Container=$tts;Locale='zh-CN'} $tts '4.9.3-amd64-zh-cn-xiaoxiaoneural' 'zh-CN' 'zh-CN-xiaoxiaoneural' -Answers '1'
Assert-Selection @{Container=$tts;Voice='en-US-AriaNeural'} $tts '4.9.3-amd64-en-us-arianeural' 'en-US' 'en-US-AriaNeural'
Assert-Rejected @{Container=$stt;Locale='xx-YY'} '*No stable amd64 tag*'
$script:mcrMode = 'empty'
Assert-Rejected @{Container=$stt} '*No stable amd64 tags*'
$script:mcrMode = 'offline'
Assert-Rejected @{Container=$tts} '*MCR tag lookup failed*'

# A readiness message or a log timestamp must never become a license date.
$range = 'License valid from 05/01/2026 00:00:00 UTC to 09/07/2027 00:00:00 UTC.'
Assert-Equal (Get-LicenseDate $range -Start) '2026-05-01 00:00:00 UTC' 'Start'
Assert-Equal (Get-LicenseDate $range) '2027-09-07 00:00:00 UTC' 'Expiry'
$expiryOnly = 'This license will expire after 09/07/2027 00:00:00.'
Assert-Equal (Get-LicenseDate $expiryOnly -Start) '' 'Unknown start'
Assert-Equal (Get-LicenseDate $expiryOnly) '2027-09-07 00:00:00' 'Unspecified zone'
Assert-Equal (Get-LicenseDate 'Running in disconnected mode. This license is valid till 09/07/2027 00:00:00.') '2027-09-07 00:00:00' 'Speech expiry'
foreach ($line in '', '2026-12-31 Valid license file found', 'License expires 2027-02-29') {
    Assert-Equal (Get-LicenseDate $line -Start) '' 'Missing start'
    Assert-Equal (Get-LicenseDate $line) '' 'Missing expiry'
}

# Fixed clocks make the date boundary independent of the test machine's time zone.
$now = [DateTimeOffset]::Parse('2026-12-31T00:15:00+08:00')
$utc = Get-LicenseDays '2027-09-07 00:00:00 UTC' $now
Assert-Equal $utc.Display '251' 'UTC days'
Assert-Equal $utc.AsOf '2026-12-30 (UTC)' 'UTC reference date'
Assert-Equal (Get-LicenseDays '2027-09-07 00:00:00 +09:30' $now).Display '250' 'Offset days'
Assert-Equal (Get-LicenseDays '2027-09-07 00:00:00' $now).Display '250 (estimated)' 'Local days'
Assert-Equal (Get-LicenseDays '2026-12-30 11:05:00 -02:00' $now).Display '0 (expiry date today)' 'Today'
Assert-Equal (Get-LicenseDays '2026-12-30 23:59:59 +08:00' $now).Display '0 (past expiry date)' 'Expired'
$leap = [DateTimeOffset]::Parse('2028-02-28T23:59:59Z')
Assert-Equal (Get-LicenseDays '2028-03-01 00:00:00 UTC' $leap).Display '2' 'Leap year'
foreach ($missing in '', 'unknown', '2027-02-29') {
    Assert-Equal (Get-LicenseDays $missing $now).Display 'Not reported' 'No usable expiry'
}
Write-Host "PASS: Speech selection and license dates (PowerShell $($PSVersionTable.PSVersion), offline)."
