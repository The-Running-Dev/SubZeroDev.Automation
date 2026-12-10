#requires -Version 7.6
<#
.SYNOPSIS
One-time maintainer setup for the private keys that release workflows use in CI. Creates (or reuses) each key outside
the repository, copies it to an offline backup, stores it as a GitHub Actions secret and, optionally,
adds its public half as a deploy key on another repository, to an allowed_signers file or to a
public-key file. Safe to re-run.

.DESCRIPTION
Run it from an app repository's folder: it reads the keys to set up from .github/release-keys.json there.
Pass -SecretName to set up one key from that list, or -ConfigPath to read another file. For a key not
listed yet, pass -Repository and -SecretName with the key's settings as parameters: once it is set up,
the key is added to the list (created when missing), so later runs need no parameters.

The backup folder comes from the key's BackupDirectory, else the list's BackupDirectory, else
release-keys.defaults.json next to this script. SKIP means the key is already backed up.

Run it on the maintainer's machine, signed in with `gh auth login` as an admin of every repository it
touches. The private key is piped to `gh secret set` on stdin, so it never appears on screen, in the
clipboard or on a command line.

An existing key file is reused unchanged. A new key is only created when KeyPath does not exist and
the secret does not exist yet either, so a mistyped KeyPath cannot replace a secret that installed
apps or past signatures depend on.

With Environment the secret is an environment secret: the environment is created when missing, and
one any branch can deploy from is restricted to Branch. Without Environment it is a repository secret.

.EXAMPLE
../SubZeroDev.Automation/Initialize-ReleaseKey.ps1

.EXAMPLE
../SubZeroDev.Automation/Initialize-ReleaseKey.ps1 -SecretName RELEASE_SIGNING_KEY

.EXAMPLE
../SubZeroDev.Automation/Initialize-ReleaseKey.ps1 -Repository owner/app -SecretName RELEASE_SIGNING_KEY -Environment release -KeyPath ~/.keys/app-release-signing
#>
[CmdletBinding(DefaultParameterSetName = 'Config')]
param(
    # The key list to read, or with -Repository to save the key to. Defaults to .github/release-keys.json in
    # the current folder.
    [Parameter(ParameterSetName = 'Config')]
    [Parameter(ParameterSetName = 'Key')][string]$ConfigPath,
    # With a key list, sets up only this key. With -Repository, the secret to set up.
    [Parameter(ParameterSetName = 'Config')]
    [Parameter(ParameterSetName = 'Key', Mandatory)]
    [ValidatePattern('^[A-Za-z_][A-Za-z0-9_]*$')][string]$SecretName,
    # A one-off key: the repository that holds the secret. The rest of the parameters describe the key.
    [Parameter(ParameterSetName = 'Key', Mandatory)][ValidatePattern('^[^/\s]+/[^/\s]+$')][string]$Repository,
    [Parameter(ParameterSetName = 'Key')][ValidateSet('ssh-ed25519', 'ecdsa-p256')][string]$KeyType,
    [Parameter(ParameterSetName = 'Key')][string]$KeyPath,
    [Parameter(ParameterSetName = 'Key')][string]$Environment,
    [Parameter(ParameterSetName = 'Key')][string]$Branch,
    [Parameter(ParameterSetName = 'Key')][string]$Principal,
    [Parameter(ParameterSetName = 'Key')][ValidatePattern('^[^/\s]+/[^/\s]+$')][string]$DeployKeyRepository,
    [Parameter(ParameterSetName = 'Key')][string]$DeployKeyTitle,
    [Parameter(ParameterSetName = 'Key')][switch]$DeployKeyWrite,
    [Parameter(ParameterSetName = 'Key')][string]$AllowedSignersPath,
    [Parameter(ParameterSetName = 'Key')][string]$PublicKeyPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

$repositoryPattern = '^[^/\s]+/[^/\s]+$'
$secretNamePattern = '^[A-Za-z_][A-Za-z0-9_]*$'
$keyFields = @('SecretName', 'KeyType', 'KeyPath', 'Environment', 'Branch', 'Principal', 'DeployKeyRepository',
    'DeployKeyTitle', 'DeployKeyWrite', 'AllowedSignersPath', 'PublicKeyPath', 'BackupDirectory')
$defaultsPath = Join-Path $PSScriptRoot 'release-keys.defaults.json'

function Read-JsonFile([string]$Path, [string[]]$Fields) {
    try { $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable }
    catch { throw "$Path is not valid JSON. $($_.Exception.Message)" }
    if ($data -isnot [Collections.IDictionary]) { throw "$Path must hold a JSON object." }
    Assert-KnownField $data $Fields $Path
    $version = $data['SchemaVersion']
    if (-not ($version -is [long] -or $version -is [int]) -or $version -ne 1) { throw "$Path needs `"SchemaVersion`": 1." }
    $data
}

# A misspelled field would otherwise be ignored silently and its default used instead.
function Assert-KnownField([Collections.IDictionary]$Data, [string[]]$Fields, [string]$Where) {
    foreach ($name in $Data.PSBase.Keys) {
        if ($name -cnotin $Fields) { throw "$Where has an unknown field '$name'. Known fields: $($Fields -join ', ')." }
    }
}

function Get-Setting([Collections.IDictionary]$Data, [string]$Name, [string]$Where) {
    if (-not $Data.Contains($Name)) { return $null }
    $value = $Data[$Name]
    if ($Name -eq 'DeployKeyWrite') {
        if ($value -isnot [bool]) { throw "${Where}: DeployKeyWrite must be true or false." }
        return $value
    }
    if ($value -isnot [string] -or -not $value.Trim()) { throw "${Where}: $Name must be a non-empty string." }
    $value
}

# Expands a leading ~ to the home folder, which PowerShell leaves alone in a string, and resolves a
# relative path from BaseDirectory.
function Resolve-SettingPath([string]$Path, [string]$BaseDirectory) {
    if ($Path -eq '~' -or $Path -match '^~[\\/]') {
        $rest = $Path.Substring(1).TrimStart('\', '/')
        $Path = $rest ? (Join-Path $HOME $rest) : $HOME
    }
    [IO.Path]::GetFullPath($Path, $BaseDirectory)
}

function Test-InsideFolder([string]$Path, [string]$Folder) {
    $relative = [IO.Path]::GetRelativePath($Folder, $Path)
    -not ($relative -eq '..' -or $relative.StartsWith("..$([IO.Path]::DirectorySeparatorChar)") -or [IO.Path]::IsPathRooted($relative))
}

# Checks one key's settings and fills in the defaults. Throws before anything is created or called.
function Resolve-KeySetting {
    param(
        [hashtable]$Setting,
        [string]$Repository,
        [string]$BaseDirectory,
        [string]$RepositoryRoot,
        [string]$DefaultBackup,
        [string]$Where
    )
    $prefix = $Where ? "${Where}: " : ''
    $name = $Setting['SecretName']
    if (-not $name) { throw "${prefix}SecretName is missing." }
    if ($name -notmatch $secretNamePattern) { throw "${prefix}SecretName '$name' is not a valid secret name." }
    $type = $Setting['KeyType'] ?? 'ssh-ed25519'
    if ($type -cnotin 'ssh-ed25519', 'ecdsa-p256') { throw "${prefix}KeyType must be ssh-ed25519 or ecdsa-p256, not '$type'." }
    $isSsh = $type -eq 'ssh-ed25519'
    $deployRepository = $Setting['DeployKeyRepository']
    if ($deployRepository -and $deployRepository -notmatch $repositoryPattern) { throw "${prefix}DeployKeyRepository must be owner/name, not '$deployRepository'." }
    if (-not $isSsh -and $deployRepository) { throw "${prefix}DeployKeyRepository needs an ssh-ed25519 key; deploy keys are SSH keys." }
    if (-not $isSsh -and $Setting['AllowedSignersPath']) { throw "${prefix}AllowedSignersPath needs an ssh-ed25519 key; allowed_signers lists SSH keys." }
    if (-not $isSsh -and $Setting['Principal']) { throw "${prefix}Principal applies to ssh-ed25519 keys only." }
    if (-not $deployRepository -and ($Setting['DeployKeyTitle'] -or $Setting['DeployKeyWrite'])) {
        throw "${prefix}DeployKeyTitle and DeployKeyWrite need DeployKeyRepository."
    }
    if (-not $Setting['Environment'] -and $Setting['Branch']) { throw "${prefix}Branch needs Environment." }

    $repositoryName = $Repository.Split('/')[1]
    $keyPath = $Setting['KeyPath'] ?? "~/.keys/$($repositoryName.ToLowerInvariant())-$($name.ToLowerInvariant().Replace('_', '-'))$($isSsh ? '' : '.pem')"
    $keyPath = Resolve-SettingPath $keyPath $BaseDirectory
    $signersPath = $Setting['AllowedSignersPath'] ? (Resolve-SettingPath $Setting['AllowedSignersPath'] $BaseDirectory) : ''
    $publicPath = $Setting['PublicKeyPath'] ? (Resolve-SettingPath $Setting['PublicKeyPath'] $BaseDirectory) : ''
    $backup = $Setting['BackupDirectory'] ?? $DefaultBackup
    if (-not $backup) { throw "${prefix}No BackupDirectory. Set it in the key list or in $defaultsPath, or set SKIP when the key is already backed up." }
    if ($backup -ne 'SKIP') { $backup = Resolve-SettingPath $backup $BaseDirectory }

    # A key list belongs to one repository: its public files stay inside it, and its private keys stay
    # out of it, where a commit could publish them.
    if ($RepositoryRoot) {
        if (Test-InsideFolder $keyPath $RepositoryRoot) { throw "${prefix}KeyPath $keyPath is inside the repository $RepositoryRoot; keep private keys out of it." }
        foreach ($path in @($signersPath, $publicPath) | Where-Object { $_ }) {
            if (-not (Test-InsideFolder $path $RepositoryRoot)) { throw "${prefix}$path is outside the repository $RepositoryRoot." }
        }
    }

    @{
        Repository          = $Repository
        SecretName          = $name
        KeyType             = $type
        KeyPath             = $keyPath
        Environment         = $Setting['Environment'] ?? ''
        Branch              = $Setting['Branch'] ?? 'main'
        Principal           = $Setting['Principal'] ?? "release-workflow@$repositoryName"
        DeployKeyRepository = $deployRepository ?? ''
        DeployKeyTitle      = $Setting['DeployKeyTitle'] ?? "$Repository $name"
        DeployKeyWrite      = [bool]$Setting['DeployKeyWrite']
        AllowedSignersPath  = $signersPath
        PublicKeyPath       = $publicPath
        BackupDirectory     = $backup
    }
}

function Get-SecretName([string[]]$ScopeArguments, [string]$Scope) {
    $names = gh secret list @ScopeArguments --json name --jq '.[].name'
    if ($LASTEXITCODE -ne 0) { throw "Could not list the secrets of $Scope." }
    @($names)
}

# Returns what identifies the key in a public-key file: the PEM body, or the key field of an SSH line.
function Get-PublicKeyIdentity([string]$Text) {
    if ($Text -match '-----BEGIN') { return ($Text -replace '\s', '') }
    $line = @($Text -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -First 1
    $fields = @("$line".Trim() -split '\s+')
    $fields.Count -ge 2 ? $fields[1] : "$line"
}

function Initialize-Key {
    param(
        [string]$Repository,
        [string]$SecretName,
        [string]$KeyType,
        [string]$KeyPath,
        [string]$Environment,
        [string]$Branch,
        [string]$Principal,
        [string]$DeployKeyRepository,
        [string]$DeployKeyTitle,
        [bool]$DeployKeyWrite,
        [string]$AllowedSignersPath,
        [string]$PublicKeyPath,
        [string]$BackupDirectory
    )
    $isSsh = $KeyType -eq 'ssh-ed25519'
    $scope = $Environment ? "$Repository ($Environment environment)" : "$Repository (repository)"
    $scopeArguments = $Environment ? @('-R', $Repository, '-e', $Environment) : @('-R', $Repository)
    Write-Host "Setting up $SecretName on $scope"

    if (Test-Path -LiteralPath $KeyPath) {
        Write-Host "Reusing existing key $KeyPath"
    }
    else {
        # A missing key with an existing secret is a mistyped KeyPath far more often than a rotation, and
        # replacing the secret would strand installed apps or past signatures on the old key.
        # An environment that does not exist yet holds no secrets, and gh cannot list them.
        $environmentExists = $true
        if ($Environment) {
            gh api "repos/$Repository/environments/$Environment" *> $null
            $environmentExists = $LASTEXITCODE -eq 0
        }
        if ($environmentExists -and (Get-SecretName $scopeArguments $scope) -contains $SecretName) {
            throw "$SecretName already exists on $scope, but $KeyPath does not. Point KeyPath at the existing key, or delete the secret first to rotate the key."
        }
        New-Item -ItemType Directory -Force (Split-Path $KeyPath) | Out-Null
        if ($isSsh) {
            ssh-keygen -q -t ed25519 -N '' -C $Principal -f $KeyPath
            if ($LASTEXITCODE -ne 0) { throw "ssh-keygen could not create $KeyPath." }
        }
        else {
            $new = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
            try {
                $stream = [IO.File]::Open($KeyPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try {
                    $writer = [IO.StreamWriter]::new($stream)
                    $writer.Write($new.ExportPkcs8PrivateKeyPem())
                    $writer.Dispose()
                }
                finally { $stream.Dispose() }
            }
            finally { $new.Dispose() }
        }
        Write-Host "Created $KeyPath"
    }

    # Windows OpenSSH ignores a private key that any other account can read, and a file under the profile
    # can inherit such an entry (a sandbox users group, say), so only the owner keeps access.
    if ($IsWindows) {
        $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        icacls $KeyPath /reset /Q | Out-Null
        icacls $KeyPath /inheritance:r /grant:r "*${owner}:F" /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not restrict $KeyPath to the current user." }
    }

    if ($isSsh) {
        # -P '' fails on a key with a passphrase, which a runner has no way to type.
        $check = @(ssh-keygen -y -P '' -f $KeyPath 2>&1)
        $publicLine = $check | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | Select-Object -First 1
        if ($LASTEXITCODE -ne 0 -or -not $publicLine) {
            $reason = ($check | Where-Object { $_ -is [Management.Automation.ErrorRecord] }) -join ' '
            throw "$KeyPath is not a passphrase-less OpenSSH private key. ssh-keygen: $reason"
        }
        $fields = "$publicLine".Trim() -split '\s+'
        if ($fields[0] -ne 'ssh-ed25519') { throw "$KeyPath is a $($fields[0]) key, not ssh-ed25519." }
        $publicKey = "$($fields[0]) $($fields[1])"
        $publicFile = "$publicKey $Principal`n"
    }
    else {
        $key = [Security.Cryptography.ECDsa]::Create()
        try {
            try {
                $key.ImportFromPem((Get-Content -LiteralPath $KeyPath -Raw))
                $null = $key.ExportParameters($true)
            }
            catch { throw "$KeyPath is not an unencrypted ECDSA private key in PEM form. $($_.Exception.Message)" }
            if ($key.ExportParameters($false).Curve.Oid.Value -ne '1.2.840.10045.3.1.7') { throw "$KeyPath is not an ECDSA P-256 key." }
            $publicKey = $key.ExportSubjectPublicKeyInfoPem().Trim()
        }
        finally { $key.Dispose() }
        $publicFile = ($publicKey -replace "`r?`n", "`r`n") + "`r`n"
    }

    # A public-key file holding another key means the app and the secret would disagree; stop before
    # anything changes rather than overwrite it.
    if ($PublicKeyPath) {
        $writePublicKey = -not (Test-Path -LiteralPath $PublicKeyPath)
        if (-not $writePublicKey -and (Get-PublicKeyIdentity (Get-Content -LiteralPath $PublicKeyPath -Raw)) -ne (Get-PublicKeyIdentity $publicFile)) {
            throw "$PublicKeyPath holds a different public key than $KeyPath. Delete it first to replace it."
        }
    }

    # Losing the key means every installed app or past signature that trusts it breaks, so the backup
    # comes before anything depends on it.
    if ($BackupDirectory -ne 'SKIP') {
        if (-not (Test-Path -LiteralPath $BackupDirectory -PathType Container)) { throw "Backup folder not found: $BackupDirectory" }
        $backup = Join-Path $BackupDirectory (Split-Path $KeyPath -Leaf)
        if (-not (Test-Path -LiteralPath $backup)) { Copy-Item -LiteralPath $KeyPath $backup }
        if ((Get-FileHash -LiteralPath $backup).Hash -ne (Get-FileHash -LiteralPath $KeyPath).Hash) { throw "$backup exists but differs from $KeyPath." }
        Write-Host "Backup verified: $backup"
    }

    if ($Environment) {
        $environmentPath = "repos/$Repository/environments/$Environment"
        $current = gh api $environmentPath 2> $null
        $policy = $null
        if ($LASTEXITCODE -eq 0) { $policy = ($current | ConvertFrom-Json).PSObject.Properties['deployment_branch_policy']?.Value }
        if (-not $policy) {
            gh api -X PUT $environmentPath -F 'deployment_branch_policy[protected_branches]=false' -F 'deployment_branch_policy[custom_branch_policies]=true' | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Could not create or restrict the $Environment environment." }
            $policy = [pscustomobject]@{ protected_branches = $false; custom_branch_policies = $true }
        }
        if ($policy.custom_branch_policies) {
            $names = @(gh api "$environmentPath/deployment-branch-policies" --jq '.branch_policies[] | select(.type != "tag") | .name')
            if ($LASTEXITCODE -ne 0) { throw "Could not read the $Environment environment's branch policies." }
            if ($names -notcontains $Branch) {
                gh api -X POST "$environmentPath/deployment-branch-policies" -f "name=$Branch" -f 'type=branch' | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "Could not allow $Branch to deploy to $Environment." }
            }
            Write-Host "Environment $Environment deploys from: $((@($names) + $Branch | Select-Object -Unique) -join ', ')"
        }
        else {
            Write-Host "Environment $Environment deploys from protected branches only; left as it is."
        }
    }

    # Piped on stdin: the private key never appears on screen, in the clipboard or on a command line.
    Get-Content -LiteralPath $KeyPath -Raw | gh secret set $SecretName @scopeArguments
    if ($LASTEXITCODE -ne 0) { throw 'gh secret set failed.' }
    if ((Get-SecretName $scopeArguments $scope) -notcontains $SecretName) { throw 'The secret is not listed after setting it.' }
    Write-Host "Secret $SecretName set on $scope"

    if ($DeployKeyRepository) {
        $access = $DeployKeyWrite ? 'write' : 'read-only'
        $listed = gh repo deploy-key list --repo $DeployKeyRepository --json key,readOnly,title
        if ($LASTEXITCODE -ne 0) { throw "Could not list the deploy keys of $DeployKeyRepository." }
        $deployKeys = "$($listed -join "`n")".Trim() ? @(($listed -join "`n") | ConvertFrom-Json) : @()
        $match = $deployKeys | Where-Object { (Get-PublicKeyIdentity $_.key) -eq $fields[1] } | Select-Object -First 1
        if ($match) {
            if ([bool]$match.readOnly -eq $DeployKeyWrite) {
                $actual = $match.readOnly ? 'read-only' : 'write'
                throw "$DeployKeyRepository already has this key as deploy key '$($match.title)' with $actual access, not $access. Delete that deploy key and re-run to change its access."
            }
            Write-Host "$DeployKeyRepository already has this key as deploy key '$($match.title)' ($access)."
        }
        else {
            # gh reads the key from a file; the public half is not secret, so a temporary file is fine.
            $folder = Join-Path ([IO.Path]::GetTempPath()) "release-key-$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory $folder | Out-Null
            try {
                $file = Join-Path $folder 'deploy-key.pub'
                [IO.File]::WriteAllText($file, $publicFile)
                $writeArguments = $DeployKeyWrite ? @('--allow-write') : @()
                gh repo deploy-key add $file --repo $DeployKeyRepository --title $DeployKeyTitle @writeArguments | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "Could not add the deploy key to $DeployKeyRepository." }
            }
            finally { Remove-Item -LiteralPath $folder -Recurse -Force }
            Write-Host "Added deploy key '$DeployKeyTitle' ($access) to $DeployKeyRepository"
        }
    }

    $signer = $isSsh ? "$Principal namespaces=`"git`" $publicKey" : $null
    if ($AllowedSignersPath) {
        $existing = (Test-Path -LiteralPath $AllowedSignersPath) ? (Get-Content -LiteralPath $AllowedSignersPath -Raw) : ''
        if ($existing -and $existing.Contains($fields[1])) {
            Write-Host "$AllowedSignersPath already lists this key."
        }
        else {
            $separator = $existing -and -not $existing.EndsWith("`n") ? "`n" : ''
            New-Item -ItemType Directory -Force (Split-Path $AllowedSignersPath) | Out-Null
            [IO.File]::AppendAllText($AllowedSignersPath, "$separator$signer`n")
            Write-Host "Added the key to $AllowedSignersPath"
        }
    }

    if ($PublicKeyPath) {
        if ($writePublicKey) {
            New-Item -ItemType Directory -Force (Split-Path $PublicKeyPath) | Out-Null
            [IO.File]::WriteAllText($PublicKeyPath, $publicFile)
            Write-Host "Public key written to $PublicKeyPath"
        }
        else {
            Write-Host "$PublicKeyPath already holds this key."
        }
    }

    # An SSH key prints its allowed_signers line; an ECDSA key prints its public key PEM.
    Write-Output ($isSsh ? $signer : $publicKey)
}

# The Automation-wide backup folder, used when neither the key nor its list names one.
$defaultBackup = $null
if (Test-Path -LiteralPath $defaultsPath) {
    $defaults = Read-JsonFile $defaultsPath @('SchemaVersion', 'BackupDirectory')
    $defaultBackup = Get-Setting $defaults 'BackupDirectory' $defaultsPath
    if ($defaultBackup -and $defaultBackup -ne 'SKIP') { $defaultBackup = Resolve-SettingPath $defaultBackup $PSScriptRoot }
}

# Paths in .github/release-keys.json are relative to the repository root, not to .github.
function Get-RepositoryRoot([string]$ConfigFile) {
    $folder = Split-Path $ConfigFile
    (Split-Path $folder -Leaf) -eq '.github' ? (Split-Path $folder) : $folder
}

# Reads and checks a whole key list: its data, repository, root, backup folder and resolved keys.
function Read-KeyList([string]$ConfigFile, [string]$DefaultBackup) {
    $data = Read-JsonFile $ConfigFile @('SchemaVersion', 'Repository', 'BackupDirectory', 'Keys')
    $root = Get-RepositoryRoot $ConfigFile
    $repository = Get-Setting $data 'Repository' $ConfigFile
    if (-not $repository -or $repository -notmatch $repositoryPattern) { throw "$ConfigFile needs `"Repository`": `"owner/name`"." }
    $backup = (Get-Setting $data 'BackupDirectory' $ConfigFile) ?? $DefaultBackup
    $entries = $data['Keys']
    if ($entries -isnot [Collections.IList] -or $entries.Count -eq 0) { throw "$ConfigFile needs a non-empty `"Keys`" list." }
    $resolved = @()
    $seen = @{}
    for ($index = 0; $index -lt $entries.Count; $index++) {
        $entry = $entries[$index]
        $where = "$ConfigFile Keys[$index]"
        if ($entry -isnot [Collections.IDictionary]) { throw "$where must be a JSON object." }
        Assert-KnownField $entry $keyFields $where
        $setting = @{}
        foreach ($name in $entry.PSBase.Keys) { $setting[$name] = Get-Setting $entry $name $where }
        $key = Resolve-KeySetting -Setting $setting -Repository $repository -BaseDirectory $root `
            -RepositoryRoot $root -DefaultBackup $backup -Where $where
        if ($seen.ContainsKey($key.SecretName)) { throw "$ConfigFile lists $($key.SecretName) twice." }
        $seen[$key.SecretName] = $true
        $resolved += $key
    }
    @{ Data = $data; Repository = $repository; Root = $root; Backup = $backup; Keys = $resolved }
}

# The form a one-off path is saved in: under the home folder as ~/..., inside the repository relative
# to its root, anywhere else in full. Forward slashes keep the list the same on every machine.
function ConvertTo-StoredPath([string]$Path, [string]$Root) {
    if (Test-InsideFolder $Path $Root) { return [IO.Path]::GetRelativePath($Root, $Path).Replace('\', '/') }
    if (Test-InsideFolder $Path $HOME) { return "~/$([IO.Path]::GetRelativePath($HOME, $Path).Replace('\', '/'))" }
    $Path
}

# Every key is checked before the first one is set up, so a typo cannot leave the setup half done.
$configFile = $ConfigPath ? [IO.Path]::GetFullPath($ConfigPath, $PWD.Path) : (Join-Path $PWD.Path '.github' 'release-keys.json')
$saveEntry = $null
if ($PSCmdlet.ParameterSetName -eq 'Key') {
    # A one-off key is saved to the repository's key list once it is set up, so the next run needs no
    # parameters. Without -ConfigPath that list is .github/release-keys.json of the repository root here.
    if (-not $ConfigPath -and -not (Test-Path -LiteralPath (Join-Path $PWD.Path '.git'))) {
        throw "A one-off key is saved to .github/release-keys.json of the repository it is for. Run it from that repository's root folder, or pass -ConfigPath."
    }
    $root = Get-RepositoryRoot $configFile
    if (Test-InsideFolder $PSScriptRoot $root) { throw "$configFile would be in the repository of this script, not of $Repository. Run it from the app repository's root folder, or pass -ConfigPath." }
    $list = (Test-Path -LiteralPath $configFile) ? (Read-KeyList $configFile $defaultBackup) : $null
    if ($list -and $list.Repository -ne $Repository) { throw "$configFile lists the keys of $($list.Repository), not $Repository." }

    $entry = [ordered]@{}
    foreach ($name in $keyFields) {
        if (-not $PSBoundParameters.ContainsKey($name)) { continue }
        $value = $PSBoundParameters[$name]
        if ($name -eq 'DeployKeyWrite') {
            if ($value) { $entry[$name] = $true }
        }
        elseif ("$value") {
            $entry[$name] = $name -like '*Path' ? (ConvertTo-StoredPath (Resolve-SettingPath $value $PWD.Path) $root) : $value
        }
    }
    $setting = @{}
    foreach ($name in $entry.Keys) { $setting[$name] = $entry[$name] }
    $key = Resolve-KeySetting -Setting $setting -Repository $Repository -BaseDirectory $root -RepositoryRoot $root `
        -DefaultBackup ($list ? $list.Backup : $defaultBackup)
    $listed = $list ? ($list.Keys | Where-Object { $_.SecretName -eq $SecretName } | Select-Object -First 1) : $null
    if ($listed) {
        $different = @($key.Keys | Where-Object { "$($key[$_])" -ne "$($listed[$_])" })
        if ($different) {
            throw "$configFile already lists $SecretName with another $($different -join ', '). Run without -Repository to set it up as listed, or change the list."
        }
    }
    else {
        $saveEntry = $entry
    }
    $keys = @($key)
}
else {
    if (-not (Test-Path -LiteralPath $configFile -PathType Leaf)) {
        throw "No key list at $configFile. Run from the repository's root folder, pass -ConfigPath, or pass -Repository and -SecretName for a one-off key."
    }
    $keys = @((Read-KeyList $configFile $defaultBackup).Keys)
    if ($SecretName) {
        $keys = @($keys | Where-Object { $_.SecretName -eq $SecretName })
        if (-not $keys) { throw "$configFile lists no key named $SecretName." }
    }
}

gh auth status *> $null
if ($LASTEXITCODE -ne 0) { throw 'Run gh auth login first.' }

foreach ($key in $keys) { Initialize-Key @key }

if ($saveEntry) {
    $data = $list ? $list.Data : [ordered]@{ SchemaVersion = 1; Repository = $Repository; Keys = @() }
    $data['Keys'] = @($data['Keys']) + ,$saveEntry
    New-Item -ItemType Directory -Force (Split-Path $configFile) | Out-Null
    # Written beside the list and then moved over it, so an interrupted write cannot leave half a list.
    $temporary = "$configFile.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temporary, (ConvertTo-Json -InputObject $data -Depth 5) + [Environment]::NewLine)
    Move-Item -LiteralPath $temporary -Destination $configFile -Force
    Write-Host "Saved $SecretName to $configFile"
}
