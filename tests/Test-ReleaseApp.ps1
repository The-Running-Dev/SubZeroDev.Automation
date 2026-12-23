#requires -Version 7.6
# Checks Initialize-ReleaseApp.ps1 against a fake gh on PATH. Every private key, backup and key list lives in a
# scratch folder under the temp directory; nothing reaches GitHub or ~/.keys. The private keys are made up
# here for the run.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
$automation = New-Item -ItemType Directory -Path (Join-Path $scratch 'automation')
foreach ($file in 'Initialize-ReleaseApp.ps1', 'Initialize-ReleaseKey.ps1') { Copy-Item -LiteralPath (Join-Path $root $file) -Destination $automation }
$null = New-Item -ItemType Directory -Path (Join-Path $automation 'internal')
foreach ($helper in 'Settings.ps1', 'ReleaseKeys.ps1') { Copy-Item -LiteralPath (Join-Path $root 'internal' $helper) -Destination (Join-Path $automation 'internal') }
$script = Join-Path $automation 'Initialize-ReleaseApp.ps1'
# Runs the script and prints a failure's message on one line, where error formatting would wrap it.
$runner = Join-Path $scratch 'runner.ps1'
Set-Content -LiteralPath $runner -Value @'
try { & $env:RELEASE_SCRIPT @args; exit 0 }
catch { [Console]::Out.WriteLine("ERROR: $($_.Exception.Message)"); exit 1 }
'@
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')
# A gh that keeps GitHub's side in files under STUB_LOG and appends each call to gh.txt: app.txt the App's
# client ID, owner and owner type; installation.txt the App's installation as "<id> <selection>", or
# installations-fail when the installations cannot be read; repositories.txt the installation's
# repositories, or repositories-fail; environment.json and policies.txt the environment; secrets/<scope>/<name>
# and variables/<scope>/<name> what is stored.
Set-Content -LiteralPath (Join-Path $stubs 'gh.ps1') -Value @'
$log = $env:STUB_LOG
Add-Content -LiteralPath (Join-Path $log 'gh.txt') -Value ($args -join ' ')
$environment = Join-Path $log 'environment.json'
$policies = Join-Path $log 'policies.txt'
$scope = ($args -contains '-e') ? $args[[array]::IndexOf($args, '-e') + 1] : '_repository'
function Read-Stub([string]$Name) {
    $path = Join-Path $log $Name
    if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path }
}
if ($args[0] -eq 'auth') { exit 0 }
if ($args[0] -eq 'api' -and $args[1] -like 'apps/*') {
    if (-not (Test-Path -LiteralPath (Join-Path $log 'app.txt'))) { exit 1 }
    Read-Stub 'app.txt'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'orgs/*/installations') {
    if (Test-Path -LiteralPath (Join-Path $log 'installations-fail')) { exit 1 }
    Read-Stub 'installation.txt'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'user/installations/*/repositories') {
    if (Test-Path -LiteralPath (Join-Path $log 'repositories-fail')) { exit 1 }
    Read-Stub 'repositories.txt'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -eq '-X' -and $args[2] -eq 'PUT') {
    Set-Content -LiteralPath $environment '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -eq '-X' -and $args[2] -eq 'POST') {
    Add-Content -LiteralPath $policies (($args | Where-Object { $_ -like 'name=*' }) -replace '^name=')
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like '*/deployment-branch-policies') {
    Read-Stub 'policies.txt'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'repos/*/environments/*') {
    if (-not (Test-Path -LiteralPath $environment)) { exit 1 }
    Get-Content -LiteralPath $environment -Raw
    exit 0
}
if ($args[0] -in 'secret', 'variable' -and $args[1] -eq 'set') {
    $folder = Join-Path $log "$($args[0])s" $scope
    $null = New-Item -ItemType Directory -Force $folder
    $value = ($args -contains '--body') ? $args[[array]::IndexOf($args, '--body') + 1] : [string]::Concat(@($input))
    Set-Content -LiteralPath (Join-Path $folder $args[2]) -Value $value -NoNewline
    exit 0
}
if ($args[0] -in 'secret', 'variable' -and $args[1] -eq 'list') {
    if ($scope -ne '_repository' -and -not (Test-Path -LiteralPath $environment)) { exit 1 }
    $folder = Join-Path $log "$($args[0])s" $scope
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

function Set-StubFile([string]$Log, [string]$Path, [string]$Text) {
    $file = Join-Path $Log $Path
    New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null
    Set-Content -LiteralPath $file -Value $Text
}

# A GitHub side where the App can be read and is installed on the distribution repository only.
function New-Remote {
    $log = New-Folder 'log'
    Set-StubFile $log 'app.txt' "Iv23liExample`nOcto-Org`nOrganization"
    Set-StubFile $log 'installation.txt' '42 selected'
    Set-StubFile $log 'repositories.txt' 'Octo-Org/Sample.App.Distribution'
    $log
}

# An RSA private key in the PKCS#1 PEM form GitHub issues for an App.
function New-AppKey {
    $path = Join-Path (New-Folder 'keys') 'sample-releases.pem'
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    try { Set-Content -LiteralPath $path -Value $rsa.ExportRSAPrivateKeyPem() -NoNewline }
    finally { $rsa.Dispose() }
    $path
}

# An app repository folder with .github/release-keys.json holding one App entry; returns the folder. App
# overrides fields of the entry; a $null value removes the field. List overrides top-level fields.
function New-App([hashtable]$App = @{}, [hashtable]$List = @{}) {
    $folder = New-Folder 'app'
    $entry = [ordered]@{
        AppSlug         = 'sample-releases'
        Repositories    = @('Octo-Org/Sample.App.Distribution')
        Environment     = 'release'
        PrivateKeyPath  = Join-Path $scratch 'no-such-key.pem'
        BackupDirectory = 'SKIP'
    }
    foreach ($name in $App.Keys) {
        if ($null -eq $App[$name]) { $entry.Remove($name) } else { $entry[$name] = $App[$name] }
    }
    $data = [ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.App'; Apps = @($entry) }
    foreach ($name in $List.Keys) { $data[$name] = $List[$name] }
    $github = New-Item -ItemType Directory (Join-Path $folder '.github')
    ConvertTo-Json -Depth 5 -InputObject $data | Set-Content -LiteralPath (Join-Path $github 'release-keys.json')
    $folder
}

function Invoke-Script([string]$Log, [string]$Folder, [string[]]$Arguments = @(), [string]$Script = $script) {
    $savedPath = $env:PATH
    $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
    $env:STUB_LOG = $Log
    $env:RELEASE_SCRIPT = $Script
    try {
        $output = pwsh -NoProfile -NonInteractive -WorkingDirectory $Folder -File $runner @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Env:STUB_LOG, Env:RELEASE_SCRIPT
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

$checks = 0
try {
    # Without PrivateKeyPath or <slug>.pem, the newest key under GitHub's download name is used.
    $log = New-Remote
    $userHome = New-Folder 'home'
    $keys = New-Item -ItemType Directory (Join-Path $userHome '.keys')
    $newest = Join-Path $keys 'sample-releases.2026-12-12.private-key.pem'
    Copy-Item -LiteralPath (New-AppKey) -Destination $newest
    Copy-Item -LiteralPath (New-AppKey) -Destination (Join-Path $keys 'sample-releases.2026-01-01.private-key.pem')
    $savedHome = $env:HOME, $env:USERPROFILE
    $env:HOME = $env:USERPROFILE = $userHome
    try { $result = Invoke-Script $log (New-App @{ PrivateKeyPath = $null }) }
    finally { $env:HOME, $env:USERPROFILE = $savedHome }
    Assert ($result.ExitCode -eq 0) "A setup from the downloaded key failed: $($result.Output)"
    Assert ((Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY') -eq (Get-Content -LiteralPath $newest -Raw)) 'The newest downloaded key was not stored.'
    $checks++

    # First setup: the environment is created for main, the private key is stored as it is through stdin and
    # backed up, the client ID read from GitHub is stored as a variable, and the installation is checked.
    $log = New-Remote
    $key = New-AppKey
    $backup = New-Folder 'backup'
    $result = Invoke-Script $log (New-App @{ PrivateKeyPath = $key; BackupDirectory = $backup })
    Assert ($result.ExitCode -eq 0) "A first setup failed: $($result.Output)"
    $keyText = Get-Content -LiteralPath $key -Raw
    Assert ((Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY') -eq $keyText) 'The private key was not stored as it is.'
    Assert ((Get-Stored $log 'variables/release/RELEASE_APP_CLIENT_ID') -eq 'Iv23liExample') 'The client ID was not stored.'
    Assert ((Get-Content -LiteralPath (Join-Path $log 'policies.txt')) -contains 'main') 'main may not deploy to the environment.'
    Assert ((Get-FileHash (Join-Path $backup 'sample-releases.pem')).Hash -eq (Get-FileHash $key).Hash) 'The private key was not backed up.'
    $body = ($keyText -split "`n")[1].Trim()
    Assert (-not ((Get-GhCall $log) -join "`n").Contains($body)) 'The private key reached a gh command line.'
    Assert (-not $result.Output.Contains($body)) 'The private key was printed.'
    Assert ($result.Output -match 'sample-releases is installed on Octo-Org/Sample.App.Distribution') "The installation was not confirmed: $($result.Output)"
    $checks++

    # A re-run without the private key on this machine keeps the secret, and stores -ClientId when gh cannot
    # read the App. Without the secret either, it says where to generate a key.
    Remove-Item -LiteralPath (Join-Path $log 'app.txt')
    $folder = New-App
    $result = Invoke-Script $log $folder @('-ClientId', 'Iv23liOther')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'RELEASE_APP_PRIVATE_KEY on .* is left as it is') "A re-run without the key failed: $($result.Output)"
    Assert ((Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY') -eq $keyText) 'A re-run without the key changed the secret.'
    Assert ((Get-Stored $log 'variables/release/RELEASE_APP_CLIENT_ID') -eq 'Iv23liOther') '-ClientId was not stored.'
    $result = Invoke-Script $log $folder
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Could not read the GitHub App sample-releases') "An unreadable App without -ClientId was not refused: $($result.Output)"
    $log = New-Remote
    $result = Invoke-Script $log $folder
    Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape('Generate a private key at https://github.com/organizations/Octo-Org/settings/apps/sample-releases')) "A missing key and secret were not reported: $($result.Output)"
    Assert (-not (Get-Stored $log 'variables/release/RELEASE_APP_CLIENT_ID')) 'A refused setup stored the client ID.'
    $checks++

    # Installation problems are reported after the credentials are stored; what gh cannot read is a warning.
    $installationCases = @(
        @{ Setup = { param($l) Set-StubFile $l 'installation.txt' '' }; Exit = 1; Match = 'is not installed on Octo-Org. Install it: https://github.com/apps/sample-releases/installations/new' },
        @{ Setup = { param($l) Set-StubFile $l 'repositories.txt' 'Octo-Org/Another' }; Exit = 1; Match = 'is not installed on Octo-Org/Sample.App.Distribution. Add them: https://github.com/organizations/Octo-Org/settings/installations/42' },
        @{ Setup = { param($l) Set-StubFile $l 'installation.txt' '42 all'; Set-StubFile $l 'repositories-fail' '' }; Exit = 0; Match = 'installed on every repository of Octo-Org' },
        @{ Setup = { param($l) Set-StubFile $l 'repositories-fail' '' }; Exit = 0; Match = 'Check that https://github.com/organizations/Octo-Org/settings/installations/42 includes' },
        @{ Setup = { param($l) Set-StubFile $l 'installations-fail' '' }; Exit = 0; Match = 'Could not read the App installations of Octo-Org' }
    )
    foreach ($case in $installationCases) {
        $log = New-Remote
        & $case.Setup $log
        $result = Invoke-Script $log (New-App @{ PrivateKeyPath = (New-AppKey) })
        Assert ($result.ExitCode -eq $case.Exit -and $result.Output -match [regex]::Escape($case.Match)) "Expected exit $($case.Exit) with '$($case.Match)': $($result.Output)"
        Assert (Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY') "The credentials were not stored before '$($case.Match)'."
        if ($case.Exit -ne 0) { Assert ($result.Output -match 'The credentials are stored, but') "The stored credentials were not mentioned: $($result.Output)" }
    }
    $checks++

    # A repository-level App needs no environment, and custom names are used.
    $log = New-Remote
    $result = Invoke-Script $log (New-App @{ PrivateKeyPath = (New-AppKey); Environment = $null; ClientIdVariable = 'DOCS_APP_ID'; PrivateKeySecret = 'DOCS_APP_KEY' })
    Assert ($result.ExitCode -eq 0 -and (Get-Stored $log 'secrets/_repository/DOCS_APP_KEY') -and (Get-Stored $log 'variables/_repository/DOCS_APP_ID')) "A repository-level App failed: $($result.Output)"
    Assert (-not ((Get-GhCall $log) | Where-Object { $_ -like 'api -X PUT*' })) 'A repository-level App created an environment.'
    $checks++

    # A file that is not an unencrypted RSA private key is refused before anything is stored.
    $encrypted = Join-Path (New-Folder 'keys') 'encrypted.pem'
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    try {
        $parameters = [Security.Cryptography.PbeParameters]::new([Security.Cryptography.PbeEncryptionAlgorithm]::Aes256Cbc, [Security.Cryptography.HashAlgorithmName]::SHA256, 1000)
        Set-Content -LiteralPath $encrypted -Value $rsa.ExportEncryptedPkcs8PrivateKeyPem('made-up', $parameters)
    }
    finally { $rsa.Dispose() }
    $notKey = Join-Path (New-Folder 'keys') 'not-a-key.pem'
    Set-Content -LiteralPath $notKey -Value 'not a key'
    foreach ($path in $encrypted, $notKey) {
        $log = New-Remote
        $result = Invoke-Script $log (New-App @{ PrivateKeyPath = $path })
        Assert ($result.ExitCode -ne 0 -and $result.Output -match 'is not an unencrypted RSA private key') "$path was not refused: $($result.Output)"
        Assert (-not (Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY')) "$path was stored."
    }
    $checks++

    # Key list checks, each refused before gh is called.
    $cases = @(
        @{ Match = "AppSlug 'Sample_Releases' is not an App slug"; App = @{ AppSlug = 'Sample_Releases' } },
        @{ Match = 'Repositories needs at least one'; App = @{ Repositories = @() } },
        @{ Match = 'Repositories must hold owner/name'; App = @{ Repositories = @('Sample.App') } },
        @{ Match = 'Repositories must be a list of owner/name strings'; App = @{ Repositories = 'Octo-Org/Sample.App' } },
        @{ Match = 'must share one owner'; App = @{ Repositories = @('Octo-Org/A', 'Other-Org/B') } },
        @{ Match = 'Branch needs Environment'; App = @{ Environment = $null; Branch = 'main' } },
        @{ Match = "'bad-name' is not a valid secret or variable name"; App = @{ PrivateKeySecret = 'bad-name' } },
        @{ Match = 'is inside the repository'; App = @{ PrivateKeyPath = '.keys/app.pem' } },
        @{ Match = 'No BackupDirectory'; App = @{ BackupDirectory = $null } },
        @{ Match = 'Unknown'; App = @{ ClientSecret = 'x' } },
        @{ Match = 'needs a non-empty "Keys" or "Apps" list'; List = @{ Apps = @() } },
        @{ Match = 'for two Apps'; List = @{ Apps = @(
                    [ordered]@{ AppSlug = 'one'; Repositories = @('Octo-Org/A'); BackupDirectory = 'SKIP' },
                    [ordered]@{ AppSlug = 'two'; Repositories = @('Octo-Org/B'); BackupDirectory = 'SKIP' }) } },
        @{ Match = 'lists no GitHub App named other-releases'; Arguments = @('-AppSlug', 'other-releases') }
    )
    foreach ($case in $cases) {
        $log = New-Remote
        $result = Invoke-Script $log (New-App ($case['App'] ?? @{}) ($case['List'] ?? @{})) ($case['Arguments'] ?? @())
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match)) "Not refused with '$($case.Match)': $($result.Output)"
        Assert (-not (Get-GhCall $log)) "gh was called before refusing with '$($case.Match)'."
    }
    $checks++

    # Initialize-ReleaseKey.ps1 leaves the Apps of a list to this script.
    $log = New-Remote
    $result = Invoke-Script $log (New-App) @() (Join-Path $automation 'Initialize-ReleaseKey.ps1')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'also lists 1 GitHub App\(s\); Initialize-ReleaseApp.ps1 sets those up') "Initialize-ReleaseKey.ps1 did not point to this script: $($result.Output)"
    Assert (-not ((Get-GhCall $log) | Where-Object { $_ -like 'secret set*' -or $_ -like 'variable set*' })) 'Initialize-ReleaseKey.ps1 stored App credentials.'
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
Write-Host "Release App checks passed ($checks cases)."
exit 0
