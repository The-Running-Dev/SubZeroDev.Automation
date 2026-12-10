#requires -Version 7.6
# Checks Initialize-CiKey.ps1 against a fake gh on PATH. Every key, backup and public-key file lives in a
# scratch folder under the temp directory; nothing reaches GitHub or ~/.keys.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
$script = Join-Path $root 'Initialize-CiKey.ps1'

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')
# A gh that keeps the environment, branch policies, secret and deploy keys in files under STUB_LOG, and
# appends each call to gh.txt.
Set-Content -LiteralPath (Join-Path $stubs 'gh.ps1') -Value @'
$log = $env:STUB_LOG
Add-Content -LiteralPath (Join-Path $log 'gh.txt') -Value ($args -join ' ')
$environment = Join-Path $log 'environment.json'
$policies = Join-Path $log 'policies.txt'
$secret = Join-Path $log 'secret.txt'
$secretName = Join-Path $log 'secret-name.txt'
$secretScope = Join-Path $log 'secret-scope.txt'
$deployKeys = Join-Path $log 'deploy-keys.json'
$scope = ($args -contains '-e') ? $args[[array]::IndexOf($args, '-e') + 1] : '(repository)'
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
    Set-Content -LiteralPath $secret -Value ([string]::Concat(@($input))) -NoNewline
    Set-Content -LiteralPath $secretName $args[2]
    Set-Content -LiteralPath $secretScope $scope
    exit 0
}
if ($args[0] -eq 'secret' -and $args[1] -eq 'list') {
    if ($scope -ne '(repository)' -and -not (Test-Path -LiteralPath $environment)) { exit 1 }
    if ((Test-Path -LiteralPath $secretName) -and (Get-Content -LiteralPath $secretScope) -eq $scope) { Get-Content -LiteralPath $secretName }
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
    $keys += [pscustomobject]@{ key = "$($fields[0]) $($fields[1])"; readOnly = $args -notcontains '--allow-write'; title = $title }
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

function Invoke-Initialize([string]$Log, [string[]]$Arguments) {
    $savedPath = $env:PATH
    $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
    $env:STUB_LOG = $Log
    try {
        $output = pwsh -NoProfile -NonInteractive -File $script -Repository 'Octo-Org/Sample.Repo' @Arguments 2>&1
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

function Get-PublicKey([string]$Key) { ((ssh-keygen -y -P '' -f $Key) -split '\s+')[0..1] -join ' ' }

$checks = 0
try {
    Assert ($null -ne (Get-Command ssh-keygen -ErrorAction SilentlyContinue)) 'ssh-keygen is not on PATH.'

    # Environment secret: creates the key, backs it up, restricts the environment and stores the secret.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'; $backup = New-Folder 'backup'
    $key = Join-Path $keys 'sample.repo-release-signing'
    $signers = Join-Path $keys 'allowed_signers'
    $arguments = @('-SecretName', 'RELEASE_SIGNING_KEY', '-Environment', 'release', '-KeyPath', $key, '-BackupDirectory', $backup, '-AllowedSignersPath', $signers)
    $result = Invoke-Initialize $log $arguments
    Assert ($result.ExitCode -eq 0) "Environment setup failed: $($result.Output)"
    Assert ((Get-FileHash (Join-Path $backup 'sample.repo-release-signing')).Hash -eq (Get-FileHash $key).Hash) 'The backup does not match the key.'
    Assert ((Get-Content (Join-Path $log 'secret.txt') -Raw) -eq (Get-Content $key -Raw)) 'The secret is not the private key.'
    Assert ((Get-Content (Join-Path $log 'secret-scope.txt')) -eq 'release') 'The secret is not an environment secret.'
    Assert ((Get-Content (Join-Path $log 'policies.txt')) -eq 'main') 'The environment is not restricted to main.'
    Assert ((Get-GhCall $log) -contains 'secret set RELEASE_SIGNING_KEY -R Octo-Org/Sample.Repo -e release') 'gh secret set was not called for the environment.'
    $line = "release-workflow@Sample.Repo namespaces=`"git`" $(Get-PublicKey $key)"
    Assert ($result.Output -match [regex]::Escape($line)) 'The allowed_signers line was not printed.'
    Assert ((Get-Content $signers) -eq $line) 'The allowed_signers file does not hold the line.'
    $checks++

    # Re-running reuses the key and changes nothing already in place.
    $before = (Get-FileHash $key).Hash
    Remove-Item (Join-Path $log 'gh.txt')
    $result = Invoke-Initialize $log $arguments
    Assert ($result.ExitCode -eq 0) "Re-run failed: $($result.Output)"
    Assert ($result.Output -match 'Reusing existing key') 'The key was not reused.'
    Assert ((Get-FileHash $key).Hash -eq $before) 'The key changed on re-run.'
    Assert (-not ((Get-GhCall $log) -match '-X (PUT|POST)')) 'The re-run changed the environment.'
    Assert (@(Get-Content $signers).Count -eq 1) 'The re-run appended to allowed_signers again.'
    $checks++

    # An environment restricted to protected branches is left as it is.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'
    Set-Content (Join-Path $log 'environment.json') '{"deployment_branch_policy":{"protected_branches":true,"custom_branch_policies":false}}'
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-Environment', 'release', '-KeyPath', (Join-Path $keys 'key'), '-BackupDirectory', 'SKIP')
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
        $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', $key, '-BackupDirectory', 'SKIP')
        Assert ($result.ExitCode -eq 0) "Restricting the key failed: $($result.Output)"
        $identities = @((Get-Acl $key).Access.IdentityReference.Value)
        Assert ($identities.Count -eq 1 -and $identities[0] -eq [Security.Principal.WindowsIdentity]::GetCurrent().Name) "The key is still readable by: $($identities -join ', ')"
        Assert (Test-Path (Join-Path $log 'secret.txt')) 'The secret was not set after restricting the key.'
        $checks++
    }

    # A key with a passphrase is refused.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'
    $key = Join-Path $keys 'key'
    ssh-keygen -q -t ed25519 -N 'a passphrase' -f $key
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', $key, '-BackupDirectory', 'SKIP')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'passphrase-less') "A key with a passphrase was accepted: $($result.Output)"
    Assert (-not (Test-Path (Join-Path $log 'secret.txt'))) 'A key with a passphrase was stored.'
    $checks++

    # A backup that differs from the key is refused.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'; $backup = New-Folder 'backup'
    Set-Content (Join-Path $backup 'key') 'something else'
    $result = Invoke-Initialize $log @('-SecretName', 'RELEASE_SIGNING_KEY', '-KeyPath', (Join-Path $keys 'key'), '-BackupDirectory', $backup)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'differs from') "A differing backup was accepted: $($result.Output)"
    Assert (-not (Test-Path (Join-Path $log 'secret.txt'))) 'The secret was set despite a differing backup.'
    $checks++

    # Without -Environment the secret is a repository secret and no environment is touched; a write deploy
    # key is added, and a re-run finds it and adds nothing.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'
    $key = Join-Path $keys 'deploy'
    $arguments = @('-SecretName', 'DISTRIBUTION_DEPLOY_KEY', '-KeyPath', $key, '-BackupDirectory', 'SKIP',
        '-DeployKeyRepository', 'Octo-Org/Sample.Repo.Distribution', '-DeployKeyWrite', '-DeployKeyTitle', 'release',
        '-Principal', 'release@Sample.Repo.Distribution')
    $result = Invoke-Initialize $log $arguments
    Assert ($result.ExitCode -eq 0) "Repository-secret setup failed: $($result.Output)"
    Assert ((Get-Content (Join-Path $log 'secret-scope.txt')) -eq '(repository)') 'The secret is not a repository secret.'
    Assert ((Get-GhCall $log) -contains 'secret set DISTRIBUTION_DEPLOY_KEY -R Octo-Org/Sample.Repo') 'gh secret set was not called for the repository.'
    Assert (-not ((Get-GhCall $log) -match '^api ')) 'A repository secret touched an environment.'
    $deployed = @(Get-Content (Join-Path $log 'deploy-keys.json') -Raw | ConvertFrom-Json)
    Assert ($deployed.Count -eq 1 -and $deployed[0].key -eq (Get-PublicKey $key)) 'The deploy key is not the public half.'
    Assert ($deployed[0].readOnly -eq $false -and $deployed[0].title -eq 'release') 'The deploy key is not a write key titled release.'
    Assert (@((Get-GhCall $log) -like 'repo deploy-key add * --repo Octo-Org/Sample.Repo.Distribution --title release --allow-write').Count -eq 1) 'gh repo deploy-key add was not called with --allow-write.'
    Remove-Item (Join-Path $log 'gh.txt')
    $result = Invoke-Initialize $log $arguments
    Assert ($result.ExitCode -eq 0) "Deploy-key re-run failed: $($result.Output)"
    Assert ($result.Output -match 'already has this key') 'The existing deploy key was not reported.'
    Assert (-not ((Get-GhCall $log) -match 'deploy-key add')) 'The deploy key was added twice.'
    $checks++

    # A deploy key already present with other access is refused rather than left silently wrong.
    $arguments = $arguments | Where-Object { $_ -ne '-DeployKeyWrite' }
    $result = Invoke-Initialize $log $arguments
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'with write access, not read-only') "A deploy key with other access was accepted: $($result.Output)"
    $checks++

    # A missing key is not created when the secret already exists, and the default path names the secret.
    $log = New-Folder 'log'
    $defaultKey = Join-Path $HOME '.keys' 'sample.repo-distribution-deploy-key'
    Assert (-not (Test-Path -LiteralPath $defaultKey)) "$defaultKey exists; the default-path check would reuse it."
    Set-Content (Join-Path $log 'secret.txt') 'existing'
    Set-Content (Join-Path $log 'secret-name.txt') 'DISTRIBUTION_DEPLOY_KEY'
    Set-Content (Join-Path $log 'secret-scope.txt') '(repository)'
    $result = Invoke-Initialize $log @('-SecretName', 'DISTRIBUTION_DEPLOY_KEY', '-BackupDirectory', 'SKIP')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'already exists') "A new key replaced an existing secret: $($result.Output)"
    Assert ($result.Output -match [regex]::Escape('sample.repo-distribution-deploy-key')) 'The default key path does not name the repository and secret.'
    Assert (-not (Test-Path -LiteralPath $defaultKey)) 'A key was created although the secret exists.'
    Assert ((Get-Content (Join-Path $log 'secret.txt') -Raw).Trim() -eq 'existing') 'The existing secret was replaced.'
    $checks++

    # ECDSA P-256: creates the key, stores it, writes the public key PEM with CRLF, and reuses all of it.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'; $backup = New-Folder 'backup'
    $key = Join-Path $keys 'sample-package-signing.pem'
    $public = Join-Path $keys 'app' 'PackageSigningKey.pem'
    $arguments = @('-SecretName', 'UPDATER_PACKAGE_SIGNING_KEY', '-Environment', 'release', '-KeyType', 'ecdsa-p256',
        '-KeyPath', $key, '-BackupDirectory', $backup, '-PublicKeyPath', $public)
    $result = Invoke-Initialize $log $arguments
    Assert ($result.ExitCode -eq 0) "ECDSA setup failed: $($result.Output)"
    $pem = Get-Content -LiteralPath $key -Raw
    Assert ($pem -match '-----BEGIN PRIVATE KEY-----') 'The ECDSA key is not a PKCS#8 PEM.'
    Assert ((Get-Content (Join-Path $log 'secret.txt') -Raw) -eq $pem) 'The secret is not the ECDSA private key.'
    Assert ((Get-FileHash (Join-Path $backup 'sample-package-signing.pem')).Hash -eq (Get-FileHash $key).Hash) 'The ECDSA backup does not match.'
    $ecdsa = [Security.Cryptography.ECDsa]::Create()
    try { $ecdsa.ImportFromPem($pem); $expected = $ecdsa.ExportSubjectPublicKeyInfoPem().Trim() } finally { $ecdsa.Dispose() }
    $written = [IO.File]::ReadAllText($public)
    Assert ($written -eq (($expected -replace "`r?`n", "`r`n") + "`r`n")) 'The public key PEM is not the SPKI PEM with CRLF line endings.'
    Assert ($written -notmatch "[^`r]`n") 'The public key PEM has a bare LF.'
    Assert ($result.Output -match 'BEGIN PUBLIC KEY') 'The public key PEM was not printed.'
    $keyHash = (Get-FileHash $key).Hash; $publicHash = (Get-FileHash $public).Hash
    $result = Invoke-Initialize $log $arguments
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'Reusing existing key') "ECDSA re-run failed: $($result.Output)"
    Assert ((Get-FileHash $key).Hash -eq $keyHash -and (Get-FileHash $public).Hash -eq $publicHash) 'The ECDSA re-run changed a file.'
    Assert ($result.Output -match 'already holds this key') 'The unchanged public key file was not reported.'
    $checks++

    # A public-key file holding another key is refused before the secret changes.
    $log = New-Folder 'log'
    $other = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    try { [IO.File]::WriteAllText($public, $other.ExportSubjectPublicKeyInfoPem()) } finally { $other.Dispose() }
    $result = Invoke-Initialize $log ($arguments -replace [regex]::Escape($backup), 'SKIP')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'different public key') "A different public key file was overwritten: $($result.Output)"
    Assert (-not (Test-Path (Join-Path $log 'secret.txt'))) 'The secret was set despite a different public key file.'
    $checks++

    # A key on another curve is refused.
    $log = New-Folder 'log'; $keys = New-Folder 'keys'
    $key = Join-Path $keys 'p384.pem'
    $p384 = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP384)
    try { [IO.File]::WriteAllText($key, $p384.ExportPkcs8PrivateKeyPem()) } finally { $p384.Dispose() }
    $result = Invoke-Initialize $log @('-SecretName', 'UPDATER_PACKAGE_SIGNING_KEY', '-KeyType', 'ecdsa-p256', '-KeyPath', $key, '-BackupDirectory', 'SKIP')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'not an ECDSA P-256 key') "A P-384 key was accepted: $($result.Output)"
    Assert (-not (Test-Path (Join-Path $log 'secret.txt'))) 'A P-384 key was stored.'
    $checks++

    # SSH-only options are refused for an ECDSA key before anything happens.
    $log = New-Folder 'log'
    $result = Invoke-Initialize $log @('-SecretName', 'UPDATER_PACKAGE_SIGNING_KEY', '-KeyType', 'ecdsa-p256', '-KeyPath', (Join-Path $keys 'unused.pem'),
        '-BackupDirectory', 'SKIP', '-DeployKeyRepository', 'Octo-Org/Other')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'needs an ssh-ed25519 key') "An ECDSA deploy key was accepted: $($result.Output)"
    Assert (-not (Test-Path (Join-Path $keys 'unused.pem')) -and -not (Get-GhCall $log)) 'A refused call still created a key or called gh.'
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
Write-Host "CI key checks passed ($checks cases)."
