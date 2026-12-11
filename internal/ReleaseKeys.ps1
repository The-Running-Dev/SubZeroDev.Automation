# Shared helpers for the scripts that read a release key list (.github/release-keys.json): checking it,
# resolving each key's settings, and reading what GitHub already holds. Needs internal/Settings.ps1, and
# $defaultsPath set by the caller for the message about a missing backup folder.

$repositoryPattern = '^[^/\s]+/[^/\s]+$'
$secretNamePattern = '^[A-Za-z_][A-Za-z0-9_]*$'
$keyFields = @('SecretName', 'KeyType', 'KeyPath', 'Environment', 'Branch', 'Principal', 'DeployKeyRepository',
    'DeployKeyTitle', 'DeployKeyWrite', 'AllowedSignersPath', 'PublicKeyPath', 'BackupDirectory')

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

# Whether a deploy key from `gh repo deploy-key list --json key,readOnly,title` is read-only. gh 2.106
# prints the flag as read_only although it is asked for readOnly, so either name is taken.
function Test-DeployKeyReadOnly($DeployKey) {
    foreach ($name in 'readOnly', 'read_only') {
        $property = $DeployKey.PSObject.Properties[$name]
        if ($property) { return [bool]$property.Value }
    }
    throw "The deploy key list gives no read-only flag for deploy key '$($DeployKey.title)'."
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
        foreach ($name in $entry.PSBase.Keys) { $setting[$name] = Get-Setting $entry $name $where ($name -eq 'DeployKeyWrite' ? 'Bool' : 'String') }
        $key = Resolve-KeySetting -Setting $setting -Repository $repository -BaseDirectory $root `
            -RepositoryRoot $root -DefaultBackup $backup -Where $where
        if ($seen.ContainsKey($key.SecretName)) { throw "$ConfigFile lists $($key.SecretName) twice." }
        $seen[$key.SecretName] = $true
        $resolved += $key
    }
    @{ Data = $data; Repository = $repository; Root = $root; Backup = $backup; Keys = $resolved }
}
