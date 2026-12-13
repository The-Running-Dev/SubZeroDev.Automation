#requires -Version 7.6
# Checks Start-Release.ps1 against a fake gh on PATH. The repository's files, secrets, deploy keys and
# workflow runs live in a scratch folder under the temp directory; nothing reaches GitHub.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
$automation = New-Item -ItemType Directory -Path (Join-Path $scratch 'automation')
foreach ($file in 'Start-Release.ps1', 'Initialize-ReleaseKey.ps1') { Copy-Item -LiteralPath (Join-Path $root $file) -Destination $automation }
$null = New-Item -ItemType Directory -Path (Join-Path $automation 'internal')
foreach ($helper in 'Settings.ps1', 'ReleaseKeys.ps1') { Copy-Item -LiteralPath (Join-Path $root 'internal' $helper) -Destination (Join-Path $automation 'internal') }
$script = Join-Path $automation 'Start-Release.ps1'
# Runs the script and prints a failure's message on one line, where error formatting would wrap it.
$runner = Join-Path $scratch 'runner.ps1'
Set-Content -LiteralPath $runner -Value @'
try { & $env:START_RELEASE @args; exit 0 }
catch { [Console]::Out.WriteLine("ERROR: $($_.Exception.Message)"); exit 1 }
'@
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')
# A gh that reads the repository from files under STUB_LOG and appends each call to gh.txt:
# contents/<path> the files at the ref, environments/<name> the environments, secrets/<environment or
# _repository>/<name> the secrets, variables/<environment or _repository>/<name> the variables,
# deploy-keys.json, runs.json, installation.txt a GitHub App's installation as "<id> <selection>" and
# repositories.txt its repositories. A started run is added to runs.json, and its URL printed when print-url
# exists. watch-exit holds the exit code of gh run watch.
Set-Content -LiteralPath (Join-Path $stubs 'gh.ps1') -Value @'
# The stub runs in the calling script's session, which -WhatIf would otherwise reach.
$WhatIfPreference = $false
$log = $env:STUB_LOG
Add-Content -LiteralPath (Join-Path $log 'gh.txt') -Value ($args -join ' ')
$scope = ($args -contains '-e') ? $args[[array]::IndexOf($args, '-e') + 1] : '_repository'
$runs = Join-Path $log 'runs.json'
if ($args[0] -eq 'auth') { exit 0 }
if ($args[0] -eq 'api' -and $args[1] -match '/contents/([^?]+)\?ref=') {
    $file = Join-Path $log 'contents' ([uri]::UnescapeDataString($Matches[1]))
    if (-not (Test-Path -LiteralPath $file)) { exit 1 }
    Get-Content -LiteralPath $file -Raw
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -match '/environments/([^/]+)$') {
    exit ((Test-Path -LiteralPath (Join-Path $log 'environments' $Matches[1])) ? 0 : 1)
}
if ($args[0] -in 'secret', 'variable' -and $args[1] -eq 'list') {
    $folder = Join-Path $log "$($args[0])s" $scope
    if (Test-Path -LiteralPath $folder) { Get-ChildItem -LiteralPath $folder | ForEach-Object Name }
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'orgs/*/installations') {
    $file = Join-Path $log 'installation.txt'
    if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file }
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'user/installations/*/repositories') {
    $file = Join-Path $log 'repositories.txt'
    if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file }
    exit 0
}
if ($args[0] -eq 'repo' -and $args[1] -eq 'deploy-key' -and $args[2] -eq 'list') {
    $keys = Join-Path $log 'deploy-keys.json'
    if (Test-Path -LiteralPath $keys) { Get-Content -LiteralPath $keys -Raw } else { '[]' }
    exit 0
}
if ($args[0] -eq 'run' -and $args[1] -eq 'list') {
    if (Test-Path -LiteralPath $runs) { Get-Content -LiteralPath $runs -Raw } else { '[]' }
    exit 0
}
if ($args[0] -eq 'workflow' -and $args[1] -eq 'run') {
    $list = (Test-Path -LiteralPath $runs) ? @(Get-Content -LiteralPath $runs -Raw | ConvertFrom-Json) : @()
    $id = 1001 + $list.Count
    $url = "https://github.com/Octo-Org/Sample.App/actions/runs/$id"
    ConvertTo-Json -InputObject @(@([pscustomobject]@{ databaseId = $id; url = $url }) + $list) -Compress | Set-Content -LiteralPath $runs
    if (Test-Path -LiteralPath (Join-Path $log 'print-url')) { [Console]::Error.WriteLine("Created workflow_dispatch event for release.yml at main`n$url") }
    exit 0
}
if ($args[0] -eq 'run' -and $args[1] -eq 'watch') {
    $code = Join-Path $log 'watch-exit'
    exit ((Test-Path -LiteralPath $code) ? [int](Get-Content -LiteralPath $code) : 0)
}
exit 1
'@

$props = @'
<Project>
  <PropertyGroup>
    <Version>0.1.2</Version>
    <SampleReleaseVersion>1.0.0</SampleReleaseVersion>
  </PropertyGroup>
</Project>
'@
$workflow = @'
name: Release
on:
  workflow_dispatch:
    inputs:
      version:
        required: true
        type: string
jobs:
  release:
    runs-on: ubuntu-latest
    steps:
      - run: echo push
        env:
          DISTRIBUTION_DEPLOY_KEY: ${{ secrets.DISTRIBUTION_DEPLOY_KEY }}
'@

function New-Folder([string]$Name) {
    $path = Join-Path $scratch "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Path $path | Out-Null
    $path
}

function Set-StubFile([string]$Log, [string]$Path, [string]$Text) {
    $file = Join-Path $Log $Path
    New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null
    Set-Content -LiteralPath $file -Value $Text
}

# A GitHub side where the release can start: the workflow and props at main, the deploy-key secret on the
# repository, a write deploy key titled 'release' on the distribution repository, and one earlier run.
function New-Remote {
    $log = New-Folder 'log'
    Set-StubFile $log 'contents/.github/workflows/release.yml' $workflow
    Set-StubFile $log 'contents/Directory.Build.props' $props
    Set-StubFile $log 'secrets/_repository/DISTRIBUTION_DEPLOY_KEY' 'x'
    Set-StubFile $log 'deploy-keys.json' '[{"key":"ssh-ed25519 AAAAother","read_only":false,"title":"release"}]'
    Set-StubFile $log 'runs.json' '[{"databaseId":5,"url":"https://github.com/Octo-Org/Sample.App/actions/runs/5"}]'
    $log
}

# An app repository folder with .github/release-keys.json; returns the folder. Key overrides fields of the
# deploy key entry.
function New-App([hashtable]$Key = @{}) {
    $app = New-Folder 'app'
    $entry = [ordered]@{
        SecretName          = 'DISTRIBUTION_DEPLOY_KEY'
        KeyPath             = Join-Path $scratch 'no-such-key'
        DeployKeyRepository = 'Octo-Org/Sample.App.Distribution'
        DeployKeyTitle      = 'release'
        DeployKeyWrite      = $true
    }
    foreach ($name in $Key.Keys) { $entry[$name] = $Key[$name] }
    $folder = New-Item -ItemType Directory (Join-Path $app '.github')
    ConvertTo-Json -Depth 5 -InputObject ([ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.App'; Keys = @($entry) }) |
        Set-Content -LiteralPath (Join-Path $folder 'release-keys.json')
    $app
}

# An app repository folder whose key list holds only a GitHub App in the release environment.
function New-AppWithApp {
    $app = New-Folder 'app'
    $entry = [ordered]@{ AppSlug = 'sample-releases'; Repositories = @('Octo-Org/Sample.App.Distribution'); Environment = 'release' }
    $folder = New-Item -ItemType Directory (Join-Path $app '.github')
    ConvertTo-Json -Depth 5 -InputObject ([ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.App'; Apps = @($entry) }) |
        Set-Content -LiteralPath (Join-Path $folder 'release-keys.json')
    $app
}

$appWorkflow = @'
name: Release
on:
  workflow_dispatch:
    inputs:
      version:
        required: true
        type: string
jobs:
  release:
    runs-on: ubuntu-latest
    environment: release
    steps:
      - uses: actions/create-github-app-token@0000000000000000000000000000000000000000
        with:
          client-id: ${{ vars.RELEASE_APP_CLIENT_ID }}
          private-key: ${{ secrets.RELEASE_APP_PRIVATE_KEY }}
'@

# A GitHub side where a release with the App can start.
function New-AppRemote {
    $log = New-Remote
    Set-StubFile $log 'contents/.github/workflows/release.yml' $appWorkflow
    Set-StubFile $log 'environments/release' ''
    Set-StubFile $log 'secrets/release/RELEASE_APP_PRIVATE_KEY' 'x'
    Set-StubFile $log 'variables/release/RELEASE_APP_CLIENT_ID' 'x'
    Set-StubFile $log 'installation.txt' '42 selected'
    Set-StubFile $log 'repositories.txt' 'Octo-Org/Sample.App.Distribution'
    $log
}

function Invoke-Release([string]$Log, [string]$App, [string[]]$Arguments = @()) {
    $savedPath = $env:PATH
    $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
    $env:STUB_LOG = $Log
    $env:START_RELEASE = $script
    try {
        $output = pwsh -NoProfile -NonInteractive -WorkingDirectory $App -File $runner @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Env:STUB_LOG, Env:START_RELEASE
    }
}

function Get-GhCall([string]$Log) {
    $path = Join-Path $Log 'gh.txt'
    (Test-Path -LiteralPath $path) ? @(Get-Content -LiteralPath $path) : @()
}

function Test-Started([string]$Log) { [bool](Get-GhCall $Log | Where-Object { $_ -like 'workflow run*' }) }

$checks = 0
try {
    # The version comes from the one *ReleaseVersion property at main, not <Version>. The new run is found
    # among the listed runs and watched; the earlier run is not.
    $log = New-Remote
    $result = Invoke-Release $log (New-App)
    Assert ($result.ExitCode -eq 0) "A release with its keys in place failed: $($result.Output)"
    $calls = Get-GhCall $log
    Assert ($calls -contains 'workflow run release.yml -R Octo-Org/Sample.App --ref main -f version=1.0.0') "The workflow was not started with version=1.0.0: $($calls -join '; ')"
    Assert ($calls -contains 'run watch 1002 -R Octo-Org/Sample.App --exit-status') "The new run was not watched: $($calls -join '; ')"
    Assert ($result.Output.TrimEnd().EndsWith('/actions/runs/1002')) "The run URL was not the result: $($result.Output)"
    $checks++

    # A run URL printed by gh workflow run is used as it is. -NoWatch returns without watching.
    $log = New-Remote
    Set-StubFile $log 'print-url' ''
    Set-StubFile $log 'runs.json' '[]'
    $result = Invoke-Release $log (New-App) @('-NoWatch', '-Version', '1.0.0')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'Started https://\S+/runs/1001') "A printed run URL was not used: $($result.Output)"
    Assert (-not (Get-GhCall $log | Where-Object { $_ -like 'run watch*' })) '-NoWatch still watched the run.'
    $checks++

    # A failed run fails the script with the run's URL.
    $log = New-Remote
    Set-StubFile $log 'watch-exit' '1'
    $result = Invoke-Release $log (New-App)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'release run failed: https://\S+/runs/1002') "A failed run was not reported: $($result.Output)"
    $checks++

    # A missing secret and a read-only deploy key are both reported, and nothing starts.
    $log = New-Remote
    Remove-Item -LiteralPath (Join-Path $log 'secrets') -Recurse
    Set-StubFile $log 'deploy-keys.json' '[{"key":"ssh-ed25519 AAAAother","readOnly":true,"title":"release"}]'
    $result = Invoke-Release $log (New-App)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'no such secret' -and $result.Output -match 'is not write' -and $result.Output -match 'Initialize-ReleaseKey') "Missing keys were not reported: $($result.Output)"
    Assert (-not (Test-Started $log)) 'A release without its keys was started.'
    $checks++

    # With the private key on this machine the deploy key is matched by key, whatever its title. -WhatIf
    # runs the checks and starts nothing.
    $log = New-Remote
    $keyPath = Join-Path (New-Folder 'keys') 'deploy'
    ssh-keygen -q -t ed25519 -N '' -C test -f $keyPath
    $public = ((Get-Content -LiteralPath "$keyPath.pub" -Raw).Trim() -split '\s+')[0..1] -join ' '
    Set-StubFile $log 'deploy-keys.json' (ConvertTo-Json -Compress -InputObject @([ordered]@{ key = $public; readOnly = $false; title = 'another title' }))
    $result = Invoke-Release $log (New-App @{ KeyPath = $keyPath }) @('-WhatIf')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match "Deploy key 'another title'") "The deploy key was not matched by key: $($result.Output)"
    Assert (-not (Test-Started $log)) '-WhatIf started the workflow.'
    Set-StubFile $log 'deploy-keys.json' '[{"key":"ssh-ed25519 AAAAother","readOnly":false,"title":"release"}]'
    $result = Invoke-Release $log (New-App @{ KeyPath = $keyPath }) @('-WhatIf')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'no deploy key with the key at') "A deploy key with the right title but another key was accepted: $($result.Output)"
    $checks++

    # An environment secret that the workflow reads from a job without that environment is a warning.
    $log = New-Remote
    Set-StubFile $log 'environments/release' ''
    Set-StubFile $log 'secrets/release/DISTRIBUTION_DEPLOY_KEY' 'x'
    $app = New-App @{ Environment = 'release' }
    $result = Invoke-Release $log $app @('-WhatIf')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'no job names environment: release') "The missing environment: was not warned about: $($result.Output)"
    Set-StubFile $log 'contents/.github/workflows/release.yml' ($workflow -replace '(?m)^(    runs-on: .*)$', "`$1`n    environment: release")
    $result = Invoke-Release $log $app @('-WhatIf')
    Assert ($result.ExitCode -eq 0 -and $result.Output -notmatch 'no job names environment') "A job naming the environment was warned about: $($result.Output)"
    Remove-Item -LiteralPath (Join-Path $log 'environments') -Recurse
    $result = Invoke-Release $log $app @('-WhatIf')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'release environment does not exist') "A missing environment was not reported: $($result.Output)"
    $checks++

    # A GitHub App's secret, variable and installation are checked, and the release starts when all are in place.
    $log = New-AppRemote
    $result = Invoke-Release $log (New-AppWithApp) @('-NoWatch')
    Assert ($result.ExitCode -eq 0 -and (Test-Started $log)) "A release with its App in place failed: $($result.Output)"
    Assert ($result.Output -match 'Variable RELEASE_APP_CLIENT_ID found' -and $result.Output -match 'sample-releases is installed on Octo-Org/Sample.App.Distribution') "The App was not checked: $($result.Output)"
    Assert ($result.Output -notmatch 'no job names environment') "A job naming the environment was warned about: $($result.Output)"
    $checks++

    # A missing variable, secret and installation are all reported, and nothing starts.
    $log = New-AppRemote
    Remove-Item -LiteralPath (Join-Path $log 'secrets/release/RELEASE_APP_PRIVATE_KEY'), (Join-Path $log 'variables/release/RELEASE_APP_CLIENT_ID')
    Set-StubFile $log 'repositories.txt' 'Octo-Org/Another'
    $result = Invoke-Release $log (New-AppWithApp)
    foreach ($match in 'no secret RELEASE_APP_PRIVATE_KEY', 'no variable RELEASE_APP_CLIENT_ID', 'is not installed on Octo-Org/Sample.App.Distribution', 'Run Initialize-ReleaseApp.ps1, or') {
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($match)) "'$match' was not reported: $($result.Output)"
    }
    Assert (-not (Test-Started $log)) 'A release without its App credentials was started.'
    $checks++

    # A workflow that reads the App's credentials from a job without the environment is warned about.
    $log = New-AppRemote
    Set-StubFile $log 'contents/.github/workflows/release.yml' ($appWorkflow -replace '(?m)^    environment: release\r?\n', '')
    $result = Invoke-Release $log (New-AppWithApp) @('-WhatIf')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'RELEASE_APP_PRIVATE_KEY, an environment secret' -and $result.Output -match 'RELEASE_APP_CLIENT_ID, an environment variable') "The missing environment: was not warned about: $($result.Output)"
    $checks++

    # Version checks, each refused before anything starts.
    $twoVersions = $props -replace '(<Version>)', "<OtherReleaseVersion>3.0.0</OtherReleaseVersion>`n    `$1"
    $cases = @(
        @{ Match = 'does not match <SampleReleaseVersion>1.0.0'; Arguments = @('-Version', '2.0.0') },
        @{ Match = 'several release versions'; Props = $twoVersions },
        @{ Match = 'not a literal version'; Props = ($props -replace '1\.0\.0', '$(Version)') },
        @{ Match = 'has no <MissingVersion>'; Arguments = @('-VersionProperty', 'MissingVersion') },
        @{ Match = 'no release version'; Props = '<Project><PropertyGroup><Other>1</Other></PropertyGroup></Project>' },
        @{ Match = "has no 'release_version' input"; Arguments = @('-VersionInput', 'release_version') },
        @{ Match = 'has no .github/workflows/publish.yml'; Arguments = @('-Workflow', 'publish.yml') },
        @{ Match = 'lists the keys of Octo-Org/Sample.App, not Octo-Org/Other'; Arguments = @('-Repository', 'Octo-Org/Other') }
    )
    foreach ($case in $cases) {
        $log = New-Remote
        if ($case.ContainsKey('Props')) { Set-StubFile $log 'contents/Directory.Build.props' $case.Props }
        $result = Invoke-Release $log (New-App) ($case['Arguments'] ?? @())
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match)) "Not refused with '$($case.Match)': $($result.Output)"
        Assert (-not (Test-Started $log)) "The release refused with '$($case.Match)' was started."
    }
    $checks++

    # -VersionProperty picks one of several release versions.
    $log = New-Remote
    Set-StubFile $log 'contents/Directory.Build.props' $twoVersions
    $result = Invoke-Release $log (New-App) @('-VersionProperty', 'OtherReleaseVersion', '-NoWatch')
    Assert ($result.ExitCode -eq 0 -and (Get-GhCall $log) -contains 'workflow run release.yml -R Octo-Org/Sample.App --ref main -f version=3.0.0') "-VersionProperty was not used: $($result.Output)"
    $checks++

    # Without a key list, -Repository names the repository and no key is checked.
    $log = New-Remote
    $result = Invoke-Release $log (New-Folder 'empty') @('-Repository', 'Octo-Org/Sample.App', '-Ref', 'release/1.0', '-NoWatch')
    $calls = Get-GhCall $log
    Assert ($result.ExitCode -eq 0 -and $calls -contains 'workflow run release.yml -R Octo-Org/Sample.App --ref release/1.0 -f version=1.0.0') "A release without a key list failed: $($result.Output)"
    Assert (-not ($calls | Where-Object { $_ -like 'secret*' -or $_ -like 'repo deploy-key*' })) 'A release without a key list checked keys.'
    Assert ($calls | Where-Object { $_ -like '*Directory.Build.props?ref=release%2F1.0*' }) 'The version was not read at -Ref.'
    $result = Invoke-Release $log (New-Folder 'empty')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'pass -Repository or -ConfigPath') "A run with no key list and no -Repository was not refused: $($result.Output)"
    $checks++
}
finally {
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $resolved = (Resolve-Path -LiteralPath $scratch).Path
    if ([IO.Path]::GetDirectoryName($resolved).TrimEnd('\', '/') -eq $temp.TrimEnd('\', '/') -and
        [IO.Path]::GetFileName($resolved) -match '^automation-check-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
Write-Host "Start release checks passed ($checks cases)."
# The last refused run leaves a non-zero LASTEXITCODE, which a pwsh -Command host would report as failure.
exit 0
