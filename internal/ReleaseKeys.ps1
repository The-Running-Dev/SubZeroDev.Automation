# Shared helpers for the scripts that read a release key list (.github/release-keys.json): checking it,
# resolving each key's and GitHub App's settings, and reading what GitHub already holds. Needs
# internal/Settings.ps1, and $defaultsPath set by the caller for the message about a missing backup folder.

$repositoryPattern = '^[^/\s]+/[^/\s]+$'
$secretNamePattern = '^[A-Za-z_][A-Za-z0-9_]*$'
$appSlugPattern = '^[a-z0-9][a-z0-9-]*$'
$keyFields = @('SecretName', 'KeyType', 'KeyPath', 'Environment', 'Branch', 'Principal', 'DeployKeyRepository',
    'DeployKeyTitle', 'DeployKeyWrite', 'AllowedSignersPath', 'PublicKeyPath', 'BackupDirectory')
$appFields = @('AppSlug', 'Repositories', 'ClientIdVariable', 'PrivateKeySecret', 'PrivateKeyPath', 'Environment',
    'Branch', 'BackupDirectory', 'Permissions')

# Checks one GitHub App's settings and fills in the defaults. Throws before anything is created or called.
function Resolve-AppSetting {
    param(
        [hashtable]$Setting,
        [string]$Repository,
        [string]$BaseDirectory,
        [string]$RepositoryRoot,
        [string]$DefaultBackup,
        [string]$Where
    )
    $prefix = $Where ? "${Where}: " : ''
    $slug = $Setting['AppSlug']
    if (-not $slug) { throw "${prefix}AppSlug is missing." }
    if ($slug -cnotmatch $appSlugPattern) { throw "${prefix}AppSlug '$slug' is not an App slug (lowercase letters, digits and hyphens)." }
    $targets = @($Setting['Repositories'] ?? @())
    if (-not $targets) { throw "${prefix}Repositories needs at least one owner/name the workflow mints a token for." }
    foreach ($target in $targets) {
        if ($target -notmatch $repositoryPattern) { throw "${prefix}Repositories must hold owner/name, not '$target'." }
    }
    # One token comes from one installation, and an installation belongs to one account.
    $owners = @($targets | ForEach-Object { $_.Split('/')[0] } | Sort-Object -Unique)
    if ($owners.Count -gt 1) { throw "${prefix}Repositories must share one owner; a token covers one installation. Found: $($owners -join ', ')." }
    $clientIdVariable = $Setting['ClientIdVariable'] ?? 'RELEASE_APP_CLIENT_ID'
    $secret = $Setting['PrivateKeySecret'] ?? 'RELEASE_APP_PRIVATE_KEY'
    foreach ($name in $clientIdVariable, $secret) {
        if ($name -notmatch $secretNamePattern) { throw "${prefix}'$name' is not a valid secret or variable name." }
    }
    if (-not $Setting['Environment'] -and $Setting['Branch']) { throw "${prefix}Branch needs Environment." }

    $keyPath = Resolve-SettingPath ($Setting['PrivateKeyPath'] ?? "~/.keys/$slug.pem") $BaseDirectory
    # GitHub downloads a key as <slug>.<date>.private-key.pem. Without <slug>.pem, the newest of those is used.
    if (-not $Setting['PrivateKeyPath'] -and -not (Test-Path -LiteralPath $keyPath)) {
        $downloaded = @(Get-ChildItem -LiteralPath (Split-Path $keyPath) -File -ErrorAction SilentlyContinue |
                Where-Object Name -CMatch "^$slug\.\d{4}-\d{2}-\d{2}\.private-key\.pem$" | Sort-Object Name)
        if ($downloaded) { $keyPath = $downloaded[-1].FullName }
    }
    $backup = $Setting['BackupDirectory'] ?? $DefaultBackup
    if (-not $backup) { throw "${prefix}No BackupDirectory. Set it in the key list or in $defaultsPath, or set SKIP when the App's private key is already backed up." }
    if ($backup -ne 'SKIP') { $backup = Resolve-SettingPath $backup $BaseDirectory }
    if ($RepositoryRoot -and (Test-InsideFolder $keyPath $RepositoryRoot)) {
        throw "${prefix}PrivateKeyPath $keyPath is inside the repository $RepositoryRoot; keep private keys out of it."
    }

    @{
        Repository       = $Repository
        AppSlug          = $slug
        Owner            = $owners[0]
        Repositories     = [string[]]$targets
        ClientIdVariable = $clientIdVariable
        PrivateKeySecret = $secret
        PrivateKeyPath   = $keyPath
        Environment      = $Setting['Environment'] ?? ''
        Branch           = $Setting['Branch'] ?? 'main'
        BackupDirectory  = $backup
        Permissions      = $Setting['Permissions'] ?? @{}
    }
}

# Checks the permissions a new App asks for, such as { "contents": "write" }.
function Get-PermissionSetting($Value, [string]$Where) {
    if ($Value -isnot [Collections.IDictionary] -or -not $Value.PSBase.Count) { throw "${Where}: Permissions must be an object such as { `"contents`": `"write`" }." }
    foreach ($name in $Value.PSBase.Keys) {
        if ($name -cnotmatch '^[a-z][a-z_]*$') { throw "${Where}: Permissions '$name' is not a permission name such as pull_requests." }
        if ($Value[$name] -cnotin 'read', 'write', 'admin') { throw "${Where}: Permissions $name must be read, write or admin." }
    }
    $Value
}

function Get-VariableName([string[]]$ScopeArguments, [string]$Scope) {
    $names = gh variable list @ScopeArguments --json name --jq '.[].name'
    if ($LASTEXITCODE -ne 0) { throw "Could not list the variables of $Scope." }
    @($names)
}

# Creates the environment when missing and lets Branch deploy to it, unless it already deploys from
# protected branches only.
function Initialize-DeploymentEnvironment([string]$Repository, [string]$Environment, [string]$Branch) {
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

# Checks that the App is installed where the workflow mints its token. Returns the problems as messages.
# gh lists an organization's installations for an organization admin; it lists the repositories of an
# installation limited to selected repositories only when signed in with a personal access token. What
# cannot be read is a warning, since the workflow itself fails when it asks for a token the App lacks.
function Test-AppInstallation($App) {
    $problems = @()
    $lines = @(gh api "orgs/$($App.Owner)/installations" --paginate --jq ".installations[] | select(.app_slug == `"$($App.AppSlug)`") | `"\(.id) \(.repository_selection)`"" 2> $null)
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Could not read the App installations of $($App.Owner): it is not an organization, or this sign-in is not its admin. Check that $($App.AppSlug) is installed on $($App.Repositories -join ', ')."
        return , $problems
    }
    $found = @($lines | Where-Object { "$_".Trim() }) | Select-Object -First 1
    if (-not $found) {
        $problems += "$($App.AppSlug) is not installed on $($App.Owner). Install it: https://github.com/apps/$($App.AppSlug)/installations/new"
        return , $problems
    }
    $installationId, $selection = "$found".Trim() -split '\s+'
    if ($selection -eq 'all') {
        Write-Host "$($App.AppSlug) is installed on every repository of $($App.Owner)"
        return , $problems
    }
    $settings = "https://github.com/organizations/$($App.Owner)/settings/installations/$installationId"
    $names = @(gh api "user/installations/$installationId/repositories" --paginate --jq '.repositories[].full_name' 2> $null)
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "$($App.AppSlug) is installed on selected repositories of $($App.Owner), which this sign-in cannot list. Check that $settings includes $($App.Repositories -join ', ')."
        return , $problems
    }
    $missing = @($App.Repositories | Where-Object { $names -notcontains $_ })
    if ($missing) { $problems += "$($App.AppSlug) is not installed on $($missing -join ', '). Add them: $settings" }
    else { Write-Host "$($App.AppSlug) is installed on $($App.Repositories -join ', ')" }
    , $problems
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

# Whether a deploy key from `gh repo deploy-key list --json key,readOnly,title` is read-only. gh 2.106
# prints the flag as read_only although it is asked for readOnly, so either name is taken.
function Test-DeployKeyReadOnly($DeployKey) {
    foreach ($name in 'readOnly', 'read_only') {
        $property = $DeployKey.PSObject.Properties[$name]
        if ($property) { return [bool]$property.Value }
    }
    throw "The deploy key list gives no read-only flag for deploy key '$($DeployKey.title)'."
}

# Windows OpenSSH ignores a private key that any other account can read, and a file under the profile
# can inherit such an entry (a sandbox users group, say), so only the owner keeps access.
function Set-OwnerOnlyAccess([string]$Path) {
    if (-not $IsWindows) { return }
    $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    icacls $Path /reset /Q | Out-Null
    icacls $Path /inheritance:r /grant:r "*${owner}:F" /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not restrict $Path to the current user." }
}

# Copies a private key to the backup folder unless SKIP, and checks the copy matches.
function Backup-PrivateKey([string]$Path, [string]$BackupDirectory) {
    if ($BackupDirectory -eq 'SKIP') { return }
    if (-not (Test-Path -LiteralPath $BackupDirectory -PathType Container)) { throw "Backup folder not found: $BackupDirectory" }
    $backup = Join-Path $BackupDirectory (Split-Path $Path -Leaf)
    if (-not (Test-Path -LiteralPath $backup)) { Copy-Item -LiteralPath $Path $backup }
    if ((Get-FileHash -LiteralPath $backup).Hash -ne (Get-FileHash -LiteralPath $Path).Hash) { throw "$backup exists but differs from $Path." }
    Write-Host "Backup verified: $backup"
}

# Warns when the workflow reads an environment's secret or variable (Reference, e.g. secrets.NAME) but no
# job names that environment: such a job sees an empty value.
function Test-WorkflowEnvironment([string]$WorkflowName, [string]$WorkflowText, [string]$Environment, [string]$Reference, [string]$Description) {
    if (-not $Environment -or -not $WorkflowText -or $WorkflowText -notmatch "$([regex]::Escape($Reference))\b") { return }
    $named = "(?m)^\s*environment:\s*(\r?\n\s+name:\s*)?['`"]?$([regex]::Escape($Environment))['`"]?\s*$"
    if ($WorkflowText -notmatch $named) {
        Write-Warning "$WorkflowName reads $Description of $Environment, but no job names environment: $Environment. Such a job sees an empty value."
    }
}

# Paths in .github/release-keys.json are relative to the repository root, not to .github.
function Get-RepositoryRoot([string]$ConfigFile) {
    $folder = Split-Path $ConfigFile
    (Split-Path $folder -Leaf) -eq '.github' ? (Split-Path $folder) : $folder
}

# Reads and checks a whole key list: its data, repository, root, backup folder, resolved keys and resolved
# GitHub Apps. Either list may be missing or empty, not both.
function Read-KeyList([string]$ConfigFile, [string]$DefaultBackup) {
    $data = Read-JsonFile $ConfigFile @('SchemaVersion', 'Repository', 'BackupDirectory', 'Keys', 'Apps')
    $root = Get-RepositoryRoot $ConfigFile
    $repository = Get-Setting $data 'Repository' $ConfigFile
    if (-not $repository -or $repository -notmatch $repositoryPattern) { throw "$ConfigFile needs `"Repository`": `"owner/name`"." }
    $backup = (Get-Setting $data 'BackupDirectory' $ConfigFile) ?? $DefaultBackup
    $entries = $data.Contains('Keys') ? $data['Keys'] : @()
    $appEntries = $data.Contains('Apps') ? $data['Apps'] : @()
    foreach ($list in @(@('Keys', $entries), @('Apps', $appEntries))) {
        if ($list[1] -isnot [Collections.IList] -and $list[1] -isnot [array]) { throw "$ConfigFile `"$($list[0])`" must be a list." }
    }
    if ($entries.Count -eq 0 -and $appEntries.Count -eq 0) { throw "$ConfigFile needs a non-empty `"Keys`" or `"Apps`" list." }
    $apps = @()
    $seenApps = @{}
    for ($index = 0; $index -lt $appEntries.Count; $index++) {
        $entry = $appEntries[$index]
        $where = "$ConfigFile Apps[$index]"
        if ($entry -isnot [Collections.IDictionary]) { throw "$where must be a JSON object." }
        Assert-KnownField $entry $appFields $where
        $setting = @{}
        foreach ($name in $entry.PSBase.Keys) {
            if ($name -eq 'Repositories') {
                $value = $entry[$name]
                if (($value -isnot [Collections.IList] -and $value -isnot [array]) -or @($value | Where-Object { $_ -isnot [string] })) {
                    throw "$where Repositories must be a list of owner/name strings."
                }
                $setting[$name] = [string[]]@($value)
            }
            elseif ($name -eq 'Permissions') { $setting[$name] = Get-PermissionSetting $entry[$name] $where }
            else { $setting[$name] = Get-Setting $entry $name $where 'String' }
        }
        $app = Resolve-AppSetting -Setting $setting -Repository $repository -BaseDirectory $root `
            -RepositoryRoot $root -DefaultBackup $backup -Where $where
        $scope = "$($app.Environment)/$($app.PrivateKeySecret)"
        if ($seenApps.ContainsKey($scope)) { throw "$ConfigFile lists the secret $($app.PrivateKeySecret)$($app.Environment ? " of $($app.Environment)" : '') for two Apps." }
        $seenApps[$scope] = $true
        $apps += $app
    }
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
    @{ Data = $data; Repository = $repository; Root = $root; Backup = $backup; Keys = $resolved; Apps = $apps }
}
