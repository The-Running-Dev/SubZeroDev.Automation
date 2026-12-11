#requires -Version 7.6
# Checks Initialize-ReleaseKey.ps1 against a fake gh on PATH. Every key, backup, key list and public-key file
# lives in a scratch folder under the temp directory; nothing reaches GitHub or ~/.keys.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
# A copy of the script, so each check can write its own release-keys.defaults.json beside it.
$automation = New-Item -ItemType Directory -Path (Join-Path $scratch 'automation')
Copy-Item -LiteralPath (Join-Path $root 'Initialize-ReleaseKey.ps1') -Destination $automation
$null = New-Item -ItemType Directory -Path (Join-Path $automation 'internal')
foreach ($helper in 'Settings.ps1', 'ReleaseKeys.ps1') { Copy-Item -LiteralPath (Join-Path $root 'internal' $helper) -Destination (Join-Path $automation 'internal') }
$script = Join-Path $automation 'Initialize-ReleaseKey.ps1'
$defaults = Join-Path $automation 'release-keys.defaults.json'
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')
# A gh that keeps the environment, branch policies, secrets and deploy keys in files under STUB_LOG, and
# appends each call to gh.txt. A secret is the file secrets/<environment or _repository>/<name>.
Set-Content -LiteralPath (Join-Path $stubs 'gh.ps1') -Value @'
$log = $env:STUB_LOG
Add-Content -LiteralPath (Join-Path $log 'gh.txt') -Value ($args -join ' ')
$environment = Join-Path $log 'environment.json'
$policies = Join-Path $log 'policies.txt'
$deployKeys = Join-Path $log 'deploy-keys.json'
$scope = ($args -contains '-e') ? $args[[array]::IndexOf($args, '-e') + 1] : '_repository'
$secrets = Join-Path $log 'secrets' $scope
if ($args[0] -eq 'auth') { exit 0 }
if ($args[0] -eq 'api' -and $args[1] -eq '-X' -and $args[2] -eq 'PUT') {
    Set-Content -LiteralPath $environment '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -eq '-X' -and $args[2] -eq 'POST') {
    Add-Content -LiteralPath $policies (($args | Where-Object { $_ -like 'name=*' }) -replace '^name=')
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like '*/deployment-branch-policies') {
    if (Test-Path -LiteralPath $policies) { Get-Content -LiteralPath $policies }
    exit 0
}
if ($args[0] -eq 'api') {
    if (-not (Test-Path -LiteralPath $environment)) { exit 1 }
    Get-Content -LiteralPath $environment -Raw
    exit 0
}
if ($args[0] -eq 'secret' -and $args[1] -eq 'set') {
    $null = New-Item -ItemType Directory -Force $secrets
    Set-Content -LiteralPath (Join-Path $secrets $args[2]) -Value ([string]::Concat(@($input))) -NoNewline
    exit 0
}
if ($args[0] -eq 'secret' -and $args[1] -eq 'list') {
    if ($scope -ne '_repository' -and -not (Test-Path -LiteralPath $environment)) { exit 1 }
    if (Test-Path -LiteralPath $secrets) { (Get-ChildItem -LiteralPath $secrets).Name }
    exit 0
}
if ($args[0] -eq 'repo' -and $args[1] -eq 'deploy-key' -and $args[2] -eq 'list') {
    if (Test-Path -LiteralPath $deployKeys) { Get-Content -LiteralPath $deployKeys -Raw } else { '[]' }
    exit 0
}
if ($args[0] -eq 'repo' -and $args[1] -eq 'deploy-key' -and $args[2] -eq 'add') {
    $keys = (Test-Path -LiteralPath $deployKeys) ? @(Get-Content -LiteralPath $deployKeys -Raw | ConvertFrom-Json) : @()
    $fields = (Get-Content -LiteralPath $args[3] -Raw).Trim() -split '\s+'
    $title = $args[[array]::IndexOf($args, '--title') + 1]
    $keys += [pscustomobject]@{ key = "$($fields[0]) $($fields[1])"; read_only = $args -notcontains '--allow-write'; title = $title }
    ConvertTo-Json -InputObject @($keys) -Compress | Set-Content -LiteralPath $deployKeys
    exit 0
}
exit 1
'@

function New-Folder([string]$Name) {
    $path = Join-Path $scratch "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Path $path | Out-Null
    $path
}

# An app repository root: a folder with .git, which is all the script looks for.
function New-App {
    $app = New-Folder 'app'
    $null = New-Item -ItemType Directory (Join-Path $app '.git')
    $app
}

# Runs the script in a child pwsh from WorkingDirectory, by default the app repository <Log>/app. Backup
# is the Automation-wide default written to release-keys.defaults.json; an empty Backup leaves no defaults
# file. Without -List the call is a one-off key for Octo-Org/Sample.Repo.
function Invoke-Initialize {
    param([string]$Log, [string[]]$Arguments = @(), [string]$Backup = 'SKIP', [string]$WorkingDirectory, [switch]$List)
    if (-not $WorkingDirectory) {
        $WorkingDirectory = Join-Path $Log 'app'
        $null = New-Item -ItemType Directory -Force (Join-Path $WorkingDirectory '.git')
    }
    if ($Backup) { ConvertTo-Json @{ SchemaVersion = 1; BackupDirectory = $Backup } | Set-Content -LiteralPath $defaults }
    elseif (Test-Path -LiteralPath $defaults) { Remove-Item -LiteralPath $defaults }
    $repository = $List ? @() : @('-Repository', 'Octo-Org/Sample.Repo')
    $savedPath = $env:PATH
    $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
    $env:STUB_LOG = $Log
    try {
        $output = pwsh -NoProfile -NonInteractive -WorkingDirectory $WorkingDirectory -File $script @repository @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Env:STUB_LOG
    }
}

function Get-GhCall([string]$Log) {
    $path = Join-Path $Log 'gh.txt'
    (Test-Path -LiteralPath $path) ? @(Get-Content -LiteralPath $path) : @()
}

function Get-Secret([string]$Log, [string]$Scope, [string]$Name) {
    $path = Join-Path $Log 'secrets' $Scope $Name
    (Test-Path -LiteralPath $path) ? (Get-Content -LiteralPath $path -Raw) : $null
}

function Set-Secret([string]$Log, [string]$Scope, [string]$Name) {
    $folder = New-Item -ItemType Directory -Force (Join-Path $Log 'secrets' $Scope)
    Set-Content -LiteralPath (Join-Path $folder $Name) 'existing' -NoNewline
}

function Test-AnySecret([string]$Log) { Test-Path -LiteralPath (Join-Path $Log 'secrets') }

# Writes .github/release-keys.json in a new repository folder and returns the folder.
function New-KeyList($List) {
    $repository = New-Folder 'repo'
    $folder = New-Item -ItemType Directory (Join-Path $repository '.github')
    ConvertTo-Json -InputObject $List -Depth 5 | Set-Content -LiteralPath (Join-Path $folder 'release-keys.json')
    $repository
}

function Get-PublicKey([string]$Key) { ((ssh-keygen -y -P '' -f $Key) -split '\s+')[0..1] -join ' ' }

function Get-KeyList([string]$App) {
    $path = Join-Path $App '.github' 'release-keys.json'
    (Test-Path -LiteralPath $path) ? (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable) : $null
}

# A saved path back in full: ~ is the home folder, anything else relative is from the repository root.
function Resolve-SavedPath([string]$Path, [string]$App) {
    if ($Path -match '^~/') { $Path = Join-Path $HOME $Path.Substring(2) }
    [IO.Path]::GetFullPath($Path, $App)
}

$checks = 0
try {
    Assert ($null -ne (Get-Command ssh-keygen -ErrorAction SilentlyContinue)) 'ssh-keygen is not on PATH.'

    # Environment secret: creates the key, backs it up to the Automation-wide default folder, restricts
    # the environment and stores the secret.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'; $backup = New-Folder 'backup'
    $key = Join-Path $keys 'sample.repo-release-signing'
    $app = Join-Path $log 'app'
    $signers = Join-Path $app '.github' 'allowed_signers'
    $arguments = @('-SecretName', 'RELEASE_SIGNING_KEY', '-Environment', 'release', '-KeyPath', $key, '-AllowedSignersPath', '.github/allowed_signers')
    $result = Invoke-Initialize $log $arguments -Backup $backup
    Assert ($result.ExitCode -eq 0) "Environment setup failed: $($result.Output)"
    Assert ((Get-FileHash (Join-Path $backup 'sample.repo-release-signing')).Hash -eq (Get-FileHash $key).Hash) 'The backup does not match the key.'
    Assert ((Get-Secret $log 'release' 'RELEASE_SIGNING_KEY') -eq (Get-Content $key -Raw)) 'The environment secret is not the private key.'
    Assert ((Get-Content (Join-Path $log 'policies.txt')) -eq 'main') 'The environment is not restricted to main.'
    Assert ((Get-GhCall $log) -contains 'secret set RELEASE_SIGNING_KEY -R Octo-Org/Sample.Repo -e release') 'gh secret set was not called for the environment.'
    $line = "release-workflow@Sample.Repo namespaces=`"git`" $(Get-PublicKey $key)"
    Assert ($result.Output -match [regex]::Escape($line)) 'The allowed_signers line was not printed.'
    Assert ((Get-Content $signers) -eq $line) 'The allowed_signers file does not hold the line.'
    $checks++

    # The one-off key is saved to the app's key list with the parameters passed, and no backup folder:
    # the key path from the home folder or in full, the public file from the repository root.
    $list = Get-KeyList $app
    Assert ($list -and $list.SchemaVersion -eq 1 -and $list.Repository -eq 'Octo-Org/Sample.Repo' -and $list.Keys.Count -eq 1) "The one-off key was not saved to a new key list: $($result.Output)"
    $saved = $list.Keys[0]
    Assert (($saved.Keys | Sort-Object) -join ',' -eq 'AllowedSignersPath,Environment,KeyPath,SecretName') "The saved key has the fields $($saved.Keys -join ', ')."
    Assert ($saved.SecretName -eq 'RELEASE_SIGNING_KEY' -and $saved.Environment -eq 'release' -and $saved.AllowedSignersPath -eq '.github/allowed_signers') 'The saved key does not hold the parameters.'
    Assert ((Resolve-SavedPath $saved.KeyPath $app) -eq $key -and $saved.KeyPath -notmatch '\\') "The saved KeyPath $($saved.KeyPath) does not lead to $key."
    $checks++

    # Re-running the same one-off key reuses the key, changes nothing already in place and leaves the list.
    $before = (Get-FileHash $key).Hash
    $listBefore = Get-FileHash (Join-Path $app '.github' 'release-keys.json')
    Remove-Item (Join-Path $log 'gh.txt')
    $result = Invoke-Initialize $log $arguments -Backup $backup
    Assert ($result.ExitCode -eq 0) "Re-run failed: $($result.Output)"
    Assert ($result.Output -match 'Reusing existing key') 'The key was not reused.'
    Assert ((Get-FileHash $key).Hash -eq $before) 'The key changed on re-run.'
    Assert (-not ((Get-GhCall $log) -match '-X (PUT|POST)')) 'The re-run changed the environment.'
    Assert (@(Get-Content $signers).Count -eq 1) 'The re-run appended to allowed_signers again.'
    Assert ((Get-FileHash (Join-Path $app '.github' 'release-keys.json')).Hash -eq $listBefore.Hash) 'The re-run changed the key list.'
    $checks++

    # The saved list alone sets the key up again.
    Remove-Item (Join-Path $log 'gh.txt')
    $result = Invoke-Initialize $log -List -WorkingDirectory $app -Backup $backup
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'Reusing existing key') "The saved list did not set up the key: $($result.Output)"
    Assert ((Get-GhCall $log) -contains 'secret set RELEASE_SIGNING_KEY -R Octo-Org/Sample.Repo -e release') 'The saved list did not set the secret.'
    $checks++

    # A second one-off key is added to the list, after the first.
    $result = Invoke-Initialize $log @('-SecretName', 'SECOND_KEY', '-KeyPath', (Join-Path $keys 'second'))
    Assert ($result.ExitCode -eq 0) "A second one-off key failed: $($result.Output)"
    $list = Get-KeyList $app
    Assert ((@($list.Keys.SecretName) -join ',') -eq 'RELEASE_SIGNING_KEY,SECOND_KEY') "The second key was not added after the first: $(@($list.Keys.SecretName) -join ', ')"
    Assert ($list.Keys[0].Environment -eq 'release') 'Adding a key changed the first one.'
    $checks++

    # A one-off key the list already holds with other settings is refused before anything happens.
    $listBefore = Get-FileHash (Join-Path $app '.github' 'release-keys.json')
    Remove-Item (Join-Path $log 'gh.txt')
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-Environment', 'staging', '-KeyPath', $key)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'already lists RELEASE_SIGNING_KEY with another') "Other settings for a listed key were accepted: $($result.Output)"
    Assert (-not (Get-GhCall $log)) 'A refused one-off key called gh.'
    Assert ((Get-FileHash (Join-Path $app '.github' 'release-keys.json')).Hash -eq $listBefore.Hash) 'A refused one-off key changed the list.'
    $checks++

    # A one-off key needs the app repository: not a folder outside one, not the Automation repository,
    # not a list of another repository.
    $log = New-Folder 'log'
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', (Join-Path $keys 'never')) -WorkingDirectory $scratch
    Assert ($result.ExitCode -ne 0 -and $result.Output -match "is saved to \.github/release-keys\.json") "A one-off key outside a repository was accepted: $($result.Output)"
    $null = New-Item -ItemType Directory -Force (Join-Path $automation '.git')
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', (Join-Path $keys 'never')) -WorkingDirectory $automation
    Remove-Item -LiteralPath (Join-Path $automation '.git')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'would be in the repository of this script') "A key list in the Automation repository was accepted: $($result.Output)"
    Assert (-not (Test-Path (Join-Path $automation '.github'))) 'A key list was written to the Automation repository.'
    $other = New-App
    $null = New-Item -ItemType Directory (Join-Path $other '.github')
    ConvertTo-Json @{ SchemaVersion = 1; Repository = 'Octo-Org/Other.Repo'; Keys = @(@{ SecretName = 'OTHER_KEY'; KeyPath = (Join-Path $keys 'other') }) } -Depth 5 |
        Set-Content (Join-Path $other '.github' 'release-keys.json')
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', (Join-Path $keys 'never')) -WorkingDirectory $other
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'lists the keys of Octo-Org/Other.Repo') "A list of another repository was accepted: $($result.Output)"
    Assert (-not (Get-GhCall $log) -and -not (Test-Path (Join-Path $keys 'never'))) 'A refused one-off key called gh or created a key.'
    $checks++

    # An environment restricted to protected branches is left as it is.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'
    Set-Content (Join-Path $log 'environment.json') '{"deployment_branch_policy":{"protected_branches":true,"custom_branch_policies":false}}'
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-Environment', 'release', '-KeyPath', (Join-Path $keys 'key'))
    Assert ($result.ExitCode -eq 0) "Protected-branches setup failed: $($result.Output)"
    Assert ($result.Output -match 'protected branches only') 'The protected-branches policy was not reported.'
    Assert (-not ((Get-GhCall $log) -match '-X (PUT|POST)')) 'The protected-branches environment was changed.'
    $checks++

    # A key other accounts can read is restricted to its owner.
    if ($IsWindows) {
        $log = New-Folder 'log'; $keys = New-Folder 'keys'
        $key = Join-Path $keys 'key'
        ssh-keygen -q -t ed25519 -N '' -f $key
        icacls $key /grant '*S-1-1-0:R' /Q | Out-Null
        $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', $key)
        Assert ($result.ExitCode -eq 0) "Restricting the key failed: $($result.Output)"
        $identities = @((Get-Acl $key).Access.IdentityReference.Value)
        Assert ($identities.Count -eq 1 -and $identities[0] -eq [Security.Principal.WindowsIdentity]::GetCurrent().Name) "The key is still readable by: $($identities -join ', ')"
        Assert (Get-Secret $log '_repository' 'RELEASE_SIGNING_KEY') 'The secret was not set after restricting the key.'
        $checks++
    }

    # A key with a passphrase is refused.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'
    $key = Join-Path $keys 'key'
    ssh-keygen -q -t ed25519 -N 'a passphrase' -f $key
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', $key)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'passphrase-less') "A key with a passphrase was accepted: $($result.Output)"
    Assert (-not (Test-AnySecret $log)) 'A key with a passphrase was stored.'
    $checks++

    # A backup that differs from the key is refused.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'; $backup = New-Folder 'backup'
    Set-Content (Join-Path $backup 'key') 'something else'
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', (Join-Path $keys 'key')) -Backup $backup
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'differs from') "A differing backup was accepted: $($result.Output)"
    Assert (-not (Test-AnySecret $log)) 'The secret was set despite a differing backup.'
    $checks++

    # Without -Environment the secret is a repository secret and no environment is touched; a write deploy
    # key is added, and a re-run finds it and adds nothing.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'
    $key = Join-Path $keys 'deploy'
    $arguments = @('-SecretName', 'DISTRIBUTION_DEPLOY_KEY', '-KeyPath', $key,
        '-DeployKeyRepository', 'Octo-Org/Sample.Repo.Distribution', '-DeployKeyWrite', '-DeployKeyTitle', 'release',
        '-Principal', 'release@Sample.Repo.Distribution')
    $result = Invoke-Initialize $log $arguments
    Assert ($result.ExitCode -eq 0) "Repository-secret setup failed: $($result.Output)"
    Assert ((Get-Secret $log '_repository' 'DISTRIBUTION_DEPLOY_KEY') -eq (Get-Content $key -Raw)) 'The repository secret is not the private key.'
    Assert ((Get-GhCall $log) -contains 'secret set DISTRIBUTION_DEPLOY_KEY -R Octo-Org/Sample.Repo') 'gh secret set was not called for the repository.'
    Assert (-not ((Get-GhCall $log) -match '^api ')) 'A repository secret touched an environment.'
    $deployed = @(Get-Content (Join-Path $log 'deploy-keys.json') -Raw | ConvertFrom-Json)
    Assert ($deployed.Count -eq 1 -and $deployed[0].key -eq (Get-PublicKey $key)) 'The deploy key is not the public half.'
    Assert ($deployed[0].read_only -eq $false -and $deployed[0].title -eq 'release') 'The deploy key is not a write key titled release.'
    Assert (@((Get-GhCall $log) -like 'repo deploy-key add * --repo Octo-Org/Sample.Repo.Distribution --title release --allow-write').Count -eq 1) 'gh repo deploy-key add was not called with --allow-write.'
    Remove-Item (Join-Path $log 'gh.txt')
    $result = Invoke-Initialize $log $arguments
    Assert ($result.ExitCode -eq 0) "Deploy-key re-run failed: $($result.Output)"
    Assert ($result.Output -match 'already has this key') 'The existing deploy key was not reported.'
    Assert (-not ((Get-GhCall $log) -match 'deploy-key add')) 'The deploy key was added twice.'
    $checks++

    # A deploy key already present with other access is refused rather than left silently wrong. Another
    # app folder, so the list saved above does not refuse the changed settings first.
    $arguments = $arguments | Where-Object { $_ -ne '-DeployKeyWrite' }
    $result = Invoke-Initialize $log $arguments -WorkingDirectory (New-App)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'with write access, not read-only') "A deploy key with other access was accepted: $($result.Output)"
    $checks++

    # A missing key is not created when the secret already exists, and the default path names the secret.
    $log = New-Folder 'log'
    $defaultKey = Join-Path $HOME '.keys' 'sample.repo-distribution-deploy-key'
    Assert (-not (Test-Path -LiteralPath $defaultKey)) "$defaultKey exists; the default-path check would reuse it."
    Set-Secret $log '_repository' 'DISTRIBUTION_DEPLOY_KEY'
    $result = Invoke-Initialize $log @('-SecretName', 'DISTRIBUTION_DEPLOY_KEY')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'already exists') "A new key replaced an existing secret: $($result.Output)"
    Assert ($result.Output -match [regex]::Escape($defaultKey)) 'The default key path is not ~/.keys/<repository>-<secret>.'
    Assert (-not (Test-Path -LiteralPath $defaultKey)) 'A key was created although the secret exists.'
    Assert ((Get-Secret $log '_repository' 'DISTRIBUTION_DEPLOY_KEY') -eq 'existing') 'The existing secret was replaced.'
    $checks++

    # A -KeyPath starting with ~ means the home folder, not a folder named ~ under the current one.
    $log = New-Folder 'log'
    $leaf = "release-key-check-$([guid]::NewGuid().ToString('N'))"
    $homeKey = Join-Path $HOME '.keys' $leaf
    Set-Secret $log '_repository' 'RELEASE_SIGNING_KEY'
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', "~/.keys/$leaf")
    Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($homeKey)) "~ was not expanded to the home folder: $($result.Output)"
    Assert (-not (Test-Path -LiteralPath $homeKey) -and -not (Test-Path -LiteralPath (Join-Path $log 'app' '~'))) 'A key was created for the ~ path.'
    $checks++

    # ECDSA P-256: creates the key, stores it, writes the public key PEM with CRLF, and reuses all of it.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'; $backup = New-Folder 'backup'
    $key = Join-Path $keys 'sample-package-signing.pem'
    $ecdsaApp = Join-Path $log 'app'
    $public = Join-Path $ecdsaApp 'src' 'App' 'PackageSigningKey.pem'
    $arguments = @('-SecretName', 'UPDATER_PACKAGE_SIGNING_KEY', '-Environment', 'release', '-KeyType', 'ecdsa-p256',
        '-KeyPath', $key, '-PublicKeyPath', 'src/App/PackageSigningKey.pem')
    $result = Invoke-Initialize $log $arguments -Backup $backup
    Assert ($result.ExitCode -eq 0) "ECDSA setup failed: $($result.Output)"
    $pem = Get-Content -LiteralPath $key -Raw
    Assert ($pem -match '-----BEGIN PRIVATE KEY-----') 'The ECDSA key is not a PKCS#8 PEM.'
    Assert ((Get-Secret $log 'release' 'UPDATER_PACKAGE_SIGNING_KEY') -eq $pem) 'The secret is not the ECDSA private key.'
    Assert ((Get-FileHash (Join-Path $backup 'sample-package-signing.pem')).Hash -eq (Get-FileHash $key).Hash) 'The ECDSA backup does not match.'
    $ecdsa = [Security.Cryptography.ECDsa]::Create()
    try { $ecdsa.ImportFromPem($pem); $expected = $ecdsa.ExportSubjectPublicKeyInfoPem().Trim() } finally { $ecdsa.Dispose() }
    $written = [IO.File]::ReadAllText($public)
    Assert ($written -eq (($expected -replace "`r?`n", "`r`n") + "`r`n")) 'The public key PEM is not the SPKI PEM with CRLF line endings.'
    Assert ($written -notmatch "[^`r]`n") 'The public key PEM has a bare LF.'
    Assert ($result.Output -match 'BEGIN PUBLIC KEY') 'The public key PEM was not printed.'
    $keyHash = (Get-FileHash $key).Hash; $publicHash = (Get-FileHash $public).Hash
    $result = Invoke-Initialize $log $arguments -Backup $backup
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'Reusing existing key') "ECDSA re-run failed: $($result.Output)"
    Assert ((Get-FileHash $key).Hash -eq $keyHash -and (Get-FileHash $public).Hash -eq $publicHash) 'The ECDSA re-run changed a file.'
    Assert ($result.Output -match 'already holds this key') 'The unchanged public key file was not reported.'
    $checks++

    # A public-key file holding another key is refused before the secret changes.
    $log = New-Folder 'log'
    $other = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    try { [IO.File]::WriteAllText($public, $other.ExportSubjectPublicKeyInfoPem()) } finally { $other.Dispose() }
    $result = Invoke-Initialize $log $arguments -WorkingDirectory $ecdsaApp
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'different public key') "A different public key file was overwritten: $($result.Output)"
    Assert (-not (Test-AnySecret $log)) 'The secret was set despite a different public key file.'
    $checks++

    # A key on another curve is refused.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'
    $key = Join-Path $keys 'p384.pem'
    $p384 = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP384)
    try { [IO.File]::WriteAllText($key, $p384.ExportPkcs8PrivateKeyPem()) } finally { $p384.Dispose() }
    $result = Invoke-Initialize $log @('-SecretName', 'UPDATER_PACKAGE_SIGNING_KEY', '-KeyType', 'ecdsa-p256', '-KeyPath', $key)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'not an ECDSA P-256 key') "A P-384 key was accepted: $($result.Output)"
    Assert (-not (Test-AnySecret $log)) 'A P-384 key was stored.'
    $checks++

    # SSH-only options are refused for an ECDSA key before anything happens.
    $log = New-Folder 'log'
    $result = Invoke-Initialize $log @('-SecretName', 'UPDATER_PACKAGE_SIGNING_KEY', '-KeyType', 'ecdsa-p256', '-KeyPath', (Join-Path $keys 'unused.pem'),
        '-DeployKeyRepository', 'Octo-Org/Other')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'needs an ssh-ed25519 key') "An ECDSA deploy key was accepted: $($result.Output)"
    Assert (-not (Test-Path (Join-Path $keys 'unused.pem')) -and -not (Get-GhCall $log)) 'A refused call still created a key or called gh.'
    $checks++

    # A key list sets up every key it names, with paths relative to the repository root. The list's SKIP
    # overrides the Automation default (a folder that does not exist), and a key's own folder overrides both.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'; $backup = New-Folder 'backup'
    $releaseKey = Join-Path $keys 'release-signing'
    $packageKey = Join-Path $keys 'package-signing.pem'
    $repository = New-KeyList ([ordered]@{
            SchemaVersion   = 1
            Repository      = 'Octo-Org/Sample.Repo'
            BackupDirectory = 'SKIP'
            Keys            = @(
                [ordered]@{ SecretName = 'RELEASE_SIGNING_KEY'; Environment = 'release'; KeyPath = $releaseKey
                    AllowedSignersPath = '.github/allowed_signers'; BackupDirectory = $backup
                },
                [ordered]@{ SecretName = 'UPDATER_PACKAGE_SIGNING_KEY'; Environment = 'release'; KeyType = 'ecdsa-p256'; KeyPath = $packageKey
                    PublicKeyPath = 'src/App/PackageSigningKey.pem'
                }
            )
        })
    $missing = Join-Path $scratch 'no-such-backup'
    $result = Invoke-Initialize $log -List -WorkingDirectory $repository -Backup $missing
    Assert ($result.ExitCode -eq 0) "Key-list setup failed: $($result.Output)"
    Assert ((Get-Secret $log 'release' 'RELEASE_SIGNING_KEY') -eq (Get-Content $releaseKey -Raw)) 'The listed SSH key was not stored.'
    Assert ((Get-Secret $log 'release' 'UPDATER_PACKAGE_SIGNING_KEY') -eq (Get-Content $packageKey -Raw)) 'The listed ECDSA key was not stored.'
    Assert ((Get-Content (Join-Path $repository '.github' 'allowed_signers')) -eq "release-workflow@Sample.Repo namespaces=`"git`" $(Get-PublicKey $releaseKey)") 'allowed_signers was not written relative to the repository root.'
    Assert (Test-Path -LiteralPath (Join-Path $repository 'src' 'App' 'PackageSigningKey.pem')) 'The public key was not written relative to the repository root.'
    Assert (Test-Path -LiteralPath (Join-Path $backup 'release-signing')) "The key's own BackupDirectory was not used."
    Assert (-not (Test-Path -LiteralPath (Join-Path $backup 'package-signing.pem'))) "The list's SKIP was not used for the second key."
    $checks++

    # -SecretName with a key list sets up that key only.
    Remove-Item (Join-Path $log 'gh.txt')
    $result = Invoke-Initialize $log @('-SecretName', 'UPDATER_PACKAGE_SIGNING_KEY') -List -WorkingDirectory $repository
    Assert ($result.ExitCode -eq 0) "Setting up one listed key failed: $($result.Output)"
    Assert ((Get-GhCall $log) -contains 'secret set UPDATER_PACKAGE_SIGNING_KEY -R Octo-Org/Sample.Repo -e release') 'The selected key was not set.'
    Assert (-not ((Get-GhCall $log) -match 'secret set RELEASE_SIGNING_KEY')) 'A key that was not selected was set.'
    $checks++

    # A key list with any mistake is refused before any key is created or gh is called, even when the
    # mistake is in a later key.
    $valid = [ordered]@{ SecretName = 'RELEASE_SIGNING_KEY'; KeyPath = (Join-Path $keys 'never-created') }
    $cases = @(
        @{ Match = "unknown field 'keyPath'"; List = [ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.Repo'; Keys = @($valid, [ordered]@{ SecretName = 'OTHER_KEY'; keyPath = 'x' }) } },
        @{ Match = 'SchemaVersion'; List = [ordered]@{ Repository = 'Octo-Org/Sample.Repo'; Keys = @($valid) } },
        @{ Match = 'lists RELEASE_SIGNING_KEY twice'; List = [ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.Repo'; Keys = @($valid, [ordered]@{ SecretName = 'release_signing_key' }) } },
        @{ Match = 'outside the repository'; List = [ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.Repo'; Keys = @($valid, [ordered]@{ SecretName = 'OTHER_KEY'; KeyType = 'ecdsa-p256'; PublicKeyPath = '../outside.pem' }) } },
        @{ Match = 'inside the repository'; List = [ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.Repo'; Keys = @($valid, [ordered]@{ SecretName = 'OTHER_KEY'; KeyPath = 'keys/other' }) } },
        @{ Match = 'DeployKeyWrite must be true or false'; List = [ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.Repo'; Keys = @($valid, [ordered]@{ SecretName = 'OTHER_KEY'; DeployKeyRepository = 'Octo-Org/Other'; DeployKeyWrite = 'yes' }) } },
        @{ Match = 'lists no key named MISSING_KEY'; Arguments = @('-SecretName', 'MISSING_KEY'); List = [ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.Repo'; Keys = @($valid) } },
        @{ Match = 'No BackupDirectory'; Backup = ''; List = [ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.Repo'; Keys = @($valid) } }
    )
    foreach ($case in $cases) {
        $log = New-Folder 'log'
        $repository = New-KeyList $case.List
        $backupDefault = $case.ContainsKey('Backup') ? $case.Backup : 'SKIP'
        $result = Invoke-Initialize $log ($case['Arguments'] ?? @()) -List -WorkingDirectory $repository -Backup $backupDefault
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match)) "A key list was not refused with '$($case.Match)': $($result.Output)"
        Assert (-not (Get-GhCall $log) -and -not (Test-Path -LiteralPath $valid.KeyPath)) "The key list refused with '$($case.Match)' still called gh or created a key."
    }
    $checks++

    # The documented example list passes every check. Selecting a key it does not list stops the run
    # after the checks, before gh or any key.
    $log = New-Folder 'log'
    $repository = New-KeyList (Get-Content -LiteralPath (Join-Path $root 'examples' 'release-keys.json') -Raw | ConvertFrom-Json -AsHashtable)
    $result = Invoke-Initialize $log @('-SecretName', 'NOT_LISTED') -List -WorkingDirectory $repository
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'lists no key named NOT_LISTED') "The example key list was refused: $($result.Output)"
    Assert (-not (Get-GhCall $log)) 'Checking the example key list called gh.'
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
Write-Host "Release key checks passed ($checks cases)."
# The last refused run leaves a non-zero LASTEXITCODE, which a pwsh -Command host would report as failure.
exit 0
