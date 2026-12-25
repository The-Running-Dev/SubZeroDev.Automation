#requires -Version 7.6
# Checks Initialize-AppDeploy.ps1 against a fake gh on PATH and stand-ins for the two scripts it runs, which
# have their own checks. Nothing reaches GitHub.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$automation = New-Item -ItemType Directory -Force (Join-Path $scratch 'automation' 'internal')
$automation = Split-Path $automation
Copy-Item -LiteralPath (Join-Path $root 'Initialize-AppDeploy.ps1') -Destination $automation
foreach ($helper in 'Settings.ps1', 'ReleaseKeys.ps1') { Copy-Item -LiteralPath (Join-Path $root 'internal' $helper) -Destination (Join-Path $automation 'internal') }
Set-Content -LiteralPath (Join-Path $automation 'Initialize-SettingsDeploy.ps1') -Value @'
[CmdletBinding(SupportsShouldProcess)]
param([string[]]$Repository)
Add-Content -LiteralPath (Join-Path $env:STUB_LOG 'ran.txt') -Value "settings $Repository whatif=$WhatIfPreference" -WhatIf:$false
'@
Set-Content -LiteralPath (Join-Path $automation 'Initialize-ReleaseApp.ps1') -Value @'
param([string]$ConfigPath, [switch]$NoBrowser)
Add-Content -LiteralPath (Join-Path $env:STUB_LOG 'ran.txt') -Value "apps $((Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json).Repository) nobrowser=$NoBrowser"
'@

# A gh that answers from files under STUB_LOG: settings.yml and release-keys.json are the repository's files;
# installation.txt is "<id> <selection>"; put-fails makes adding a repository to the installation fail.
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')
Set-Content -LiteralPath (Join-Path $stubs 'gh.ps1') -Value @'
$WhatIfPreference = $false
$log = $env:STUB_LOG
Add-Content -LiteralPath (Join-Path $log 'gh.txt') -Value ($args -join ' ')
if ($args[0] -eq 'auth') { exit 0 }
if ($args[1] -like 'repos/*/contents/*') {
    $file = Join-Path $log (Split-Path $args[1] -Leaf)
    if (-not (Test-Path -LiteralPath $file)) { 'gh: Not Found (HTTP 404)'; exit 1 }
    [Convert]::ToBase64String([IO.File]::ReadAllBytes($file))
    exit 0
}
if ($args[1] -like 'orgs/*/installations') {
    $file = Join-Path $log 'installation.txt'
    if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file }
    exit 0
}
if ($args[1] -like 'apps/*') { exit ((Test-Path -LiteralPath (Join-Path $log 'no-app')) ? 1 : 0) }
if ($args[1] -eq '-X') { exit ((Test-Path -LiteralPath (Join-Path $log 'put-fails')) ? 1 : 0) }
if ($args[1] -like 'repos/*') { '7'; exit 0 }
exit 1
'@

$runner = Join-Path $scratch 'runner.ps1'
Set-Content -LiteralPath $runner -Value @'
try { & $env:APP_DEPLOY_SCRIPT @args; exit 0 }
catch { [Console]::Out.WriteLine("ERROR: $($_.Exception.Message)"); exit 1 }
'@

$keyList = @'
{ "SchemaVersion": 1, "Repository": "Octo-Org/Sample.App",
  "Apps": [ { "AppSlug": "sample-releases", "Repositories": [ "Octo-Org/Sample.App" ], "Environment": "release", "BackupDirectory": "SKIP" } ] }
'@

function New-Remote([hashtable]$Files) {
    $log = New-Item -ItemType Directory -Path (Join-Path $scratch "log-$([guid]::NewGuid().ToString('N').Substring(0, 8))")
    foreach ($name in $Files.Keys) { Set-Content -LiteralPath (Join-Path $log $name) -Value $Files[$name] }
    $log.FullName
}

function Invoke-Script([string]$Log, [string[]]$Arguments = @()) {
    $savedPath = $env:PATH
    $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
    $env:STUB_LOG = $Log
    $env:APP_DEPLOY_SCRIPT = Join-Path $automation 'Initialize-AppDeploy.ps1'
    try {
        $output = pwsh -NoProfile -NonInteractive -WorkingDirectory $scratch -File $runner -Repository Octo-Org/Sample.App -NoBrowser @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Env:STUB_LOG, Env:APP_DEPLOY_SCRIPT
    }
}

function Get-Line([string]$Log, [string]$Name) {
    $path = Join-Path $Log $Name
    (Test-Path -LiteralPath $path) ? @(Get-Content -LiteralPath $path) : @()
}

$checks = 0
try {
    # Both files: the secrets are set, the App is added to the repository, then its credentials are stored.
    $log = New-Remote @{ 'settings.yml' = 'on: push'; 'release-keys.json' = $keyList; 'installation.txt' = '42 selected' }
    $result = Invoke-Script $log
    Assert ($result.ExitCode -eq 0) "A full setup failed: $($result.Output)"
    Assert ((Get-Line $log 'ran.txt') -join '|' -eq 'settings Octo-Org/Sample.App whatif=False|apps Octo-Org/Sample.App nobrowser=True') "Unexpected runs: $(Get-Line $log 'ran.txt')"
    Assert ((Get-Line $log 'gh.txt') -contains 'api -X PUT user/installations/42/repositories/7 --silent') 'The App was not added to the repository.'
    $checks++

    # Only what the repository has is run.
    $log = New-Remote @{ 'settings.yml' = 'on: push' }
    $result = Invoke-Script $log
    Assert ($result.ExitCode -eq 0 -and (Get-Line $log 'ran.txt') -join '|' -eq 'settings Octo-Org/Sample.App whatif=False') "A settings-only setup: $($result.Output)"
    $log = New-Remote @{}
    $result = Invoke-Script $log
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'has neither') "A repository with neither file was accepted: $($result.Output)"
    $checks++

    # When gh cannot add the repository, or the App is not installed, the page to visit is printed.
    $log = New-Remote @{ 'release-keys.json' = $keyList; 'installation.txt' = '42 selected'; 'put-fails' = '' }
    $result = Invoke-Script $log
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'organizations/Octo-Org/settings/installations/42') "No installation page: $($result.Output)"
    $log = New-Remote @{ 'release-keys.json' = $keyList }
    $result = Invoke-Script $log
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'apps/sample-releases/installations/new') "No install page: $($result.Output)"
    $checks++

    # The installation of an App that gh cannot read and that has Permissions is left to
    # Initialize-ReleaseApp.ps1, which creates it first. An App that exists is installed as before.
    $newApp = $keyList.Replace('"BackupDirectory"', '"Permissions": { "contents": "write" }, "BackupDirectory"')
    $log = New-Remote @{ 'release-keys.json' = $newApp; 'no-app' = '' }
    $result = Invoke-Script $log
    Assert ($result.ExitCode -eq 0 -and $result.Output -notmatch 'installations/new') "A new App's installation was asked for before it exists: $($result.Output)"
    Assert ((Get-Line $log 'ran.txt') -join '|' -eq 'apps Octo-Org/Sample.App nobrowser=True') "Unexpected runs: $(Get-Line $log 'ran.txt')"
    $log = New-Remote @{ 'release-keys.json' = $newApp; 'installation.txt' = '42 selected' }
    $result = Invoke-Script $log
    Assert ($result.ExitCode -eq 0 -and (Get-Line $log 'gh.txt') -contains 'api -X PUT user/installations/42/repositories/7 --silent') "An existing App was not installed: $($result.Output)"
    $checks++

    # -WhatIf changes nothing.
    $log = New-Remote @{ 'settings.yml' = 'on: push'; 'release-keys.json' = $keyList; 'installation.txt' = '42 selected' }
    $result = Invoke-Script $log @('-WhatIf')
    Assert ($result.ExitCode -eq 0) "-WhatIf failed: $($result.Output)"
    Assert ((Get-Line $log 'ran.txt') -join '|' -eq 'settings Octo-Org/Sample.App whatif=True') "-WhatIf ran: $(Get-Line $log 'ran.txt')"
    Assert (-not ((Get-Line $log 'gh.txt') -match '-X PUT')) '-WhatIf changed the installation.'
    $checks++
}
finally { Remove-Item -LiteralPath $scratch -Recurse -Force }

Write-Host "App deploy checks passed: $checks"
