#requires -Version 7.6
# Checks Initialize-SettingsDeploy.ps1 against a fake gh on PATH. The values are made up here and set in the
# script's process only; the App key is generated for the run in a scratch folder under the temp directory.
# Nothing reaches GitHub.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$variables = @('CLOUDFLARE_API_TOKEN', 'R2_ACCOUNT_ID', 'R2_ACCESS_KEY_ID', 'R2_SECRET_ACCESS_KEY', 'TF_VAR_state_passphrase',
    'TF_VAR_portainer_api_key', 'TF_VAR_cf_access_client_id', 'TF_VAR_cf_access_client_secret', 'TF_VAR_dispatch_app_client_id',
    'DISPATCH_APP_KEY_PATH')
# The script reads the User scope first, so real values there would replace the made-up ones. CI has none.
if ($IsWindows) {
    $real = @($variables | Where-Object { [Environment]::GetEnvironmentVariable($_, 'User') })
    if ($real) {
        Write-Host "Settings deploy checks skipped: this machine sets $($real -join ', ') in the User scope. CI runs them."
        exit 0
    }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
$automation = New-Item -ItemType Directory -Path (Join-Path $scratch 'automation')
Copy-Item -LiteralPath (Join-Path $root 'Initialize-SettingsDeploy.ps1') -Destination $automation
$null = New-Item -ItemType Directory -Path (Join-Path $automation 'internal')
foreach ($helper in 'Settings.ps1', 'ReleaseKeys.ps1') { Copy-Item -LiteralPath (Join-Path $root 'internal' $helper) -Destination (Join-Path $automation 'internal') }
$script = Join-Path $automation 'Initialize-SettingsDeploy.ps1'
# Runs the script and prints a failure's message on one line, where error formatting would wrap it.
$runner = Join-Path $scratch 'runner.ps1'
Set-Content -LiteralPath $runner -Value @'
try { & $env:SETTINGS_SCRIPT @args; exit 0 }
catch { [Console]::Out.WriteLine("ERROR: $($_.Exception.Message)"); exit 1 }
'@
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')
# A gh that keeps GitHub's side in files under STUB_LOG and appends each call to gh.txt: missing.txt the
# repositories it cannot read; environments/<repository> an environment that exists, policies/<repository>
# its branch policies, and secrets/<repository>/<name> what is stored. A repository is owner/name with the
# slash replaced by a dot.
Set-Content -LiteralPath (Join-Path $stubs 'gh.ps1') -Value @'
# A script on PATH inherits -WhatIf from its caller, where the real gh would not.
$WhatIfPreference = $false
$log = $env:STUB_LOG
Add-Content -LiteralPath (Join-Path $log 'gh.txt') -Value ($args -join ' ')
function Get-Key([string]$Path) { ($Path -split '/')[1..2] -join '.' }
$repository = ($args -contains '-R') ? ($args[[array]::IndexOf($args, '-R') + 1] -replace '/', '.') : ''
if ($args[0] -eq 'auth') { exit 0 }
if ($args[0] -eq 'api' -and $args[1] -like 'repos/*/environments') {
    $missing = Join-Path $log 'missing.txt'
    if ((Test-Path -LiteralPath $missing) -and (Get-Content -LiteralPath $missing) -contains (Get-Key $args[1])) { exit 1 }
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -eq '-X' -and $args[2] -eq 'PUT') {
    $file = Join-Path $log 'environments' (Get-Key $args[3])
    $null = New-Item -ItemType Directory -Force (Split-Path $file)
    Set-Content -LiteralPath $file '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -eq '-X' -and $args[2] -eq 'POST') {
    $file = Join-Path $log 'policies' (Get-Key $args[3])
    $null = New-Item -ItemType Directory -Force (Split-Path $file)
    Add-Content -LiteralPath $file (($args | Where-Object { $_ -like 'name=*' }) -replace '^name=')
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like '*/deployment-branch-policies') {
    $file = Join-Path $log 'policies' (Get-Key $args[1])
    if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file }
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'repos/*/environments/*') {
    $file = Join-Path $log 'environments' (Get-Key $args[1])
    if (-not (Test-Path -LiteralPath $file)) { exit 1 }
    Get-Content -LiteralPath $file -Raw
    exit 0
}
if ($args[0] -eq 'secret' -and $args[1] -eq 'set') {
    $folder = Join-Path $log 'secrets' $repository
    $null = New-Item -ItemType Directory -Force $folder
    Set-Content -LiteralPath (Join-Path $folder $args[2]) -Value ([string]::Concat(@($input))) -NoNewline
    exit 0
}
if ($args[0] -eq 'secret' -and $args[1] -eq 'list') {
    $folder = Join-Path $log 'secrets' $repository
    if (Test-Path -LiteralPath $folder) { Get-ChildItem -LiteralPath $folder | ForEach-Object Name }
    exit 0
}
exit 1
'@

function New-Folder([string]$Name) {
    $path = Join-Path $scratch "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Path $path | Out-Null
    $path
}

# An RSA private key in the PKCS#1 PEM form GitHub issues for an App.
$keyPath = Join-Path (New-Folder 'keys') 'dispatch.pem'
$rsa = [Security.Cryptography.RSA]::Create(2048)
try { Set-Content -LiteralPath $keyPath -Value $rsa.ExportRSAPrivateKeyPem() -NoNewline }
finally { $rsa.Dispose() }

# Made-up values, distinct enough that one appearing in output is unmistakable.
function New-Values {
    $values = [ordered]@{}
    foreach ($name in $variables) { $values[$name] = "made-up-$name-$([guid]::NewGuid().ToString('N'))" }
    $values['DISPATCH_APP_KEY_PATH'] = $keyPath
    $values
}

function Invoke-Script([string]$Log, $Values, [string[]]$Arguments) {
    $savedPath = $env:PATH
    $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
    $env:STUB_LOG = $Log
    $env:SETTINGS_SCRIPT = $script
    foreach ($name in $variables) { [Environment]::SetEnvironmentVariable($name, $Values[$name], 'Process') }
    try {
        $output = pwsh -NoProfile -NonInteractive -WorkingDirectory $scratch -File $runner @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Env:STUB_LOG, Env:SETTINGS_SCRIPT
        foreach ($name in $variables) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    }
}

function Get-GhCall([string]$Log) {
    $path = Join-Path $Log 'gh.txt'
    (Test-Path -LiteralPath $path) ? @(Get-Content -LiteralPath $path) : @()
}

function Get-Stored([string]$Log, [string]$Path) {
    $file = Join-Path $Log $Path
    (Test-Path -LiteralPath $file) ? (Get-Content -LiteralPath $file -Raw) : $null
}

# No made-up value may appear in the script's output or on a gh command line.
function Assert-NoValueShown($Result, [string]$Log, $Values) {
    $calls = (Get-GhCall $Log) -join "`n"
    foreach ($name in $variables | Where-Object { $_ -ne 'DISPATCH_APP_KEY_PATH' }) {
        Assert (-not $Result.Output.Contains($Values[$name])) "The value of $name was printed."
        Assert (-not $calls.Contains($Values[$name])) "The value of $name was on a gh command line."
    }
    Assert (-not $Result.Output.Contains('PRIVATE KEY')) 'The App key was printed.'
}

$secrets = [ordered]@{
    CLOUDFLARE_API_TOKEN     = 'CLOUDFLARE_API_TOKEN'
    R2_ACCOUNT_ID            = 'R2_ACCOUNT_ID'
    R2_ACCESS_KEY_ID         = 'R2_ACCESS_KEY_ID'
    R2_SECRET_ACCESS_KEY     = 'R2_SECRET_ACCESS_KEY'
    STATE_PASSPHRASE         = 'TF_VAR_state_passphrase'
    PORTAINER_API_KEY        = 'TF_VAR_portainer_api_key'
    CF_ACCESS_CLIENT_ID      = 'TF_VAR_cf_access_client_id'
    CF_ACCESS_CLIENT_SECRET  = 'TF_VAR_cf_access_client_secret'
    DISPATCH_APP_CLIENT_ID   = 'TF_VAR_dispatch_app_client_id'
    DISPATCH_APP_PRIVATE_KEY = 'DISPATCH_APP_KEY_PATH'
}
$one = 'Octo-Org/Sample.App'
$two = 'Octo-Org/Other.App'

$checks = 0
try {
    # Two repositories: each gets the environment, main as its branch, and every secret with its value.
    $log = New-Folder 'log'
    $values = New-Values
    $result = Invoke-Script $log $values @('-Repository', "$one,$two")
    Assert ($result.ExitCode -eq 0) "The setup failed: $($result.Output)"
    foreach ($target in $one, $two) {
        $key = $target -replace '/', '.'
        Assert (Get-Stored $log "environments/$key") "The environment of $target was not created."
        Assert ((Get-Stored $log "policies/$key").Trim() -eq 'main') "main was not allowed to deploy on $target."
        foreach ($secret in $secrets.Keys) {
            $expected = ($secret -eq 'DISPATCH_APP_PRIVATE_KEY') ? (Get-Content -LiteralPath $keyPath -Raw) : $values[$secrets[$secret]]
            Assert ((Get-Stored $log "secrets/$key/$secret") -eq $expected) "$secret on $target does not hold its value."
        }
        Assert ($result.Output -match "Secrets set on $([regex]::Escape($target)) \(infrastructure environment\)") "$target was not reported."
    }
    Assert-NoValueShown $result $log $values
    Assert (-not ((Get-GhCall $log) | Where-Object { $_ -like 'secret set*' -and $_ -notmatch ' -e infrastructure' })) 'A secret was set outside the infrastructure environment.'
    $checks++

    # A second run overwrites the secrets and adds no second branch policy.
    $values = New-Values
    $result = Invoke-Script $log $values @('-Repository', $one)
    Assert ($result.ExitCode -eq 0) "The second run failed: $($result.Output)"
    Assert ((Get-Stored $log 'policies/Octo-Org.Sample.App').Trim() -eq 'main') 'The second run added a branch policy.'
    Assert ((Get-Stored $log 'secrets/Octo-Org.Sample.App/CLOUDFLARE_API_TOKEN') -eq $values['CLOUDFLARE_API_TOKEN']) 'The second run did not overwrite a secret.'
    $checks++

    # -WhatIf checks everything and writes nothing.
    $log = New-Folder 'log'
    $values = New-Values
    $result = Invoke-Script $log $values @('-Repository', $one, '-WhatIf')
    Assert ($result.ExitCode -eq 0) "-WhatIf failed: $($result.Output)"
    Assert ($result.Output -match 'Set secret STATE_PASSPHRASE from TF_VAR_state_passphrase') "-WhatIf did not list the secrets: $($result.Output)"
    Assert (-not ((Get-GhCall $log) | Where-Object { $_ -like 'secret set*' -or $_ -like 'api -X*' })) '-WhatIf changed something.'
    Assert-NoValueShown $result $log $values
    $checks++

    # -Name sets only the secrets named.
    $log = New-Folder 'log'
    $values = New-Values
    $result = Invoke-Script $log $values @('-Repository', $one, '-Name', 'CLOUDFLARE_API_TOKEN')
    Assert ($result.ExitCode -eq 0) "-Name failed: $($result.Output)"
    Assert (@(Get-ChildItem -LiteralPath (Join-Path $log 'secrets' 'Octo-Org.Sample.App')).Count -eq 1) '-Name set more than the one secret.'
    $checks++

    # Refusals before anything is written: a missing variable, a key file that is not one, a repository gh cannot read.
    $values = New-Values
    $values['TF_VAR_portainer_api_key'] = $null
    $log = New-Folder 'log'
    $result = Invoke-Script $log $values @('-Repository', $one)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Set these User environment variables first: TF_VAR_portainer_api_key') "A missing variable was not refused: $($result.Output)"
    Assert (-not (Get-GhCall $log)) 'gh was called with a variable missing.'

    $notKey = Join-Path (New-Folder 'keys') 'not-a-key.pem'
    Set-Content -LiteralPath $notKey -Value 'not a key'
    $values = New-Values
    $values['DISPATCH_APP_KEY_PATH'] = $notKey
    $log = New-Folder 'log'
    $result = Invoke-Script $log $values @('-Repository', $one)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'is not an unencrypted RSA private key') "A bad key file was not refused: $($result.Output)"
    Assert (-not (Get-GhCall $log)) 'gh was called with a bad key file.'

    $log = New-Folder 'log'
    Set-Content -LiteralPath (Join-Path $log 'missing.txt') -Value 'Octo-Org.Other.App'
    $result = Invoke-Script $log (New-Values) @('-Repository', "$one,$two")
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Cannot read the environments of Octo-Org/Other.App') "An unreadable repository was not refused: $($result.Output)"
    Assert (-not ((Get-GhCall $log) | Where-Object { $_ -like 'secret set*' -or $_ -like 'api -X*' })) 'Something was written before an unreadable repository was refused.'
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
Write-Host "Settings deploy checks passed ($checks cases)."
exit 0
