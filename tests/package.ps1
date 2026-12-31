#requires -Version 5.1
# Small synthetic packages. No Docker daemon, Azure credentials or network needed.
$ErrorActionPreference = 'Stop'
$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'build-speech-offline-package.ps1'
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$parseErrors)
if ($parseErrors.Count) { throw 'Builder did not parse.' }
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}
$tarExe = (Get-Command tar.exe -CommandType Application | Select-Object -First 1).Source
$utf8 = [Text.UTF8Encoding]::new($false)
$logPath = $null
$ui = @{Live=$false}
$localOnly = $true
foreach ($verb in 'pull','create','run','start') {
    try { $null = Invoke-Docker @($verb,'invalid'); throw "Accepted $verb" }
    catch { if ($_.Exception.Message -ne 'Docker operation blocked in local mode.') { throw } }
}
foreach ($custom in $false,$true) {
    $slug = if ($custom) { 'azure-ai-custom-speech-to-text' } else { 'azure-ai-speech-to-text-zh-tw' }
    $buildId = '20260101_010101_aabbccdd'
    $testName = 'speech-build-test-' + [guid]::NewGuid().ToString('N')
    # Keep nested verification paths below the Windows PowerShell path limit.
    $temp = [IO.Path]::GetFullPath($PSScriptRoot)
    $root = Join-Path $temp $testName
    $runDir = Join-Path $root 'local'
    $payload = Join-Path $runDir 'package'
    $archiveDir = Join-Path $root 'archive'
    $sourcePayload = Join-Path $root 'source'
    $speechDir = Join-Path $sourcePayload 'azure-ai-speech'
    $licenseDir = Join-Path $speechDir 'license'
    $modelsDir = Join-Path $speechDir 'models'
    $checkpointPath = Join-Path $runDir 'models.json'
    $yamlName = 'run-disconnected-container-docker-compose.yaml'
    $runtimeYaml = Join-Path $payload "archive/$yamlName"
    $tarName = "oci-$slug.tar"
    $assetMembers = @('azure-ai-speech/license/license.dat')
    $published = @{Package=$null; Checksum=$null}
    $image = 'speech-offline:0123456789ab'
    $Memory='8g'; $Cpus='4'; $Port=5000; $RuntimeContainerName='speech-test'
    if (Test-Path -LiteralPath $root) { throw 'Expected a new temp directory.' }
    try {
        foreach ($d in $archiveDir,$licenseDir,(Join-Path $payload 'archive'),(Join-Path $payload 'azure-ai-speech/output')) { New-Folder $d }
        [IO.File]::WriteAllText((Join-Path $licenseDir 'license.dat'),'fake')
        if ($custom) {
            $assetMembers += 'azure-ai-speech/models'
            New-Folder $modelsDir
            [IO.File]::WriteAllText((Join-Path $modelsDir 'encoder.onnx'),'sample')
            [IO.File]::WriteAllText((Join-Path $modelsDir 'debug.log'),'not a model')
        }
        $yaml = Get-RuntimeYaml
        if ($yaml -match 'ApiKey|Billing|ModelId' -or $yaml -notmatch 'pull_policy: never' -or
            ($yaml -match '/usr/local/models:ro') -ne $custom) { throw 'Unexpected deployment YAML.' }
        [IO.File]::WriteAllText($runtimeYaml,$yaml)
        $tar = Join-Path $payload "archive/$tarName"
        [IO.File]::WriteAllText($tar,'synthetic image')
        $imageHash = Get-Sha $tar
        $savedImage = @{SettingsSha256='test'}
        $checkpoint = Stage-LocalFiles
        if ($checkpoint.Files.Count -ne (1+[int]$custom)) { throw 'Unexpected asset inventory.' }
        Write-Record $checkpointPath $checkpoint
        $null = Stage-LocalFiles
        Publish-Package $checkpoint
        $published.Package.Dispose()
        $published.Checksum.Dispose()
        # Simulate a crash between publishing the archive and its checksum.
        $saved = Join-Path $root 'original-sum.txt'
        [IO.File]::Move($ui.Sum,$saved)
        $published = @{Package=$null; Checksum=$null}
        Publish-Package $checkpoint
        if ((Get-Sha $saved) -ne (Get-Sha $ui.Sum)) { throw 'Checksum repair failed.' }
        [IO.File]::WriteAllText((Join-Path $licenseDir 'license.dat'),'changed')
        try { $null = Stage-LocalFiles; throw 'Unexpected license accepted.' }
        catch { if ($_.Exception.Message -notmatch 'Staged copy differs') { throw } }
    } finally {
        foreach ($handle in $published.Values) { if ($handle) { $handle.Dispose() } }
        $full = [IO.Path]::GetFullPath($root)
        if ($full -ceq (Join-Path $temp $testName) -and (Test-Path -LiteralPath $full)) {
            Remove-Item -LiteralPath $full -Recurse -Force
        }
    }
}
Write-Host "PASS: offline mode, staging, package verification and recovery (PowerShell $($PSVersionTable.PSVersion))."
