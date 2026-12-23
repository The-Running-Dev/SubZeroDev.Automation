# The engine behind Sync-RepositorySecrets.ps1: reads and checks a repository's secrets manifest
# (.github/secrets.json) and reads the secrets it names from Bitwarden Secrets Manager through the `bws` CLI.
# Values are kept out of output. The machine account's token reaches bws through its environment.
# The bws create and edit commands require the new secret value as an argument.
. (Join-Path $PSScriptRoot 'Settings.ps1')

$secretManifestFields = @('SchemaVersion', 'Store', 'Workflow', 'Secrets')
$secretStoreFields = @('Project', 'Prefix', 'ServerUrl', 'TokenSecret', 'Environment')
$secretEntryFields = @('Name', 'Target', 'Required', 'Origin')
$secretTargets = @('Stack', 'Environment', 'Repository')

# Reads the manifest and fills in the defaults. Every check throws before anything is read from the store.
function Read-SecretManifest([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "No secrets manifest at $Path." }
    $data = Read-JsonFile $Path $secretManifestFields

    $store = $data['Store']
    if ($store -isnot [Collections.IDictionary]) { throw "${Path}: Store must be an object." }
    Assert-KnownField $store $secretStoreFields "$Path Store"
    $project = Get-Setting $store 'Project' "$Path Store"
    if (-not $project) { throw "${Path}: Store.Project names the Bitwarden project, and is required." }
    # Several repositories can share one project: each keeps its secrets under its own prefix there.
    $prefix = (Get-Setting $store 'Prefix' "$Path Store") ?? ''
    if ($prefix -and $prefix -cnotmatch '^[A-Z][A-Z0-9_]*_$') { throw "${Path}: Store.Prefix must be upper case letters, digits and underscores, ending in _, such as ADVENTURES_." }
    $serverUrl = Get-Setting $store 'ServerUrl' "$Path Store"
    if ($serverUrl -and $serverUrl -notmatch '^https://[^\s/]+/?$') { throw "${Path}: Store.ServerUrl must be an https:// address with no path, such as https://vault.bitwarden.eu." }
    $tokenSecret = (Get-Setting $store 'TokenSecret' "$Path Store") ?? 'BWS_ACCESS_TOKEN'
    $environment = (Get-Setting $store 'Environment' "$Path Store") ?? 'infrastructure'
    foreach ($name in $tokenSecret, $environment) {
        if ($name -notmatch '^[A-Za-z0-9_.-]+$') { throw "${Path}: '$name' is not a valid secret or environment name." }
    }

    $entries = $data['Secrets']
    if ($entries -isnot [Collections.IList] -or $entries.Count -eq 0) { throw "${Path}: Secrets must be a non-empty list." }
    $secrets = [Collections.Generic.List[object]]::new()
    $seen = @{}
    for ($i = 0; $i -lt $entries.Count; $i++) {
        $where = "$Path Secrets[$i]"
        $entry = $entries[$i]
        if ($entry -isnot [Collections.IDictionary]) { throw "${where} must be an object." }
        Assert-KnownField $entry $secretEntryFields $where
        $name = Get-Setting $entry 'Name' $where
        if (-not $name) { throw "${where}: Name is required." }
        # The name is the secret's key in Bitwarden, a GitHub secret name and an environment variable at once.
        if ($name -cnotmatch '^[A-Z][A-Z0-9_]*$') { throw "${where}: Name '$name' must be upper case letters, digits and underscores." }
        if ($name -like 'GITHUB_*') { throw "${where}: GitHub reserves names that start with GITHUB_." }
        if ($seen.ContainsKey($name)) { throw "${where}: $name is listed twice." }
        $seen[$name] = $true
        $target = (Get-Setting $entry 'Target' $where) ?? 'Stack'
        if ($target -cnotin $secretTargets) { throw "${where}: Target must be one of $($secretTargets -join ', ')." }
        if ($name -eq $tokenSecret) { throw "${where}: $name is the store's own token, which -SetToken writes." }
        $secrets.Add([pscustomobject]@{
                Name     = $name
                Target   = $target
                Required = (Get-Setting $entry 'Required' $where -Type Bool) ?? $true
                Origin   = Get-Setting $entry 'Origin' $where
            })
    }

    [pscustomobject]@{
        Project     = $project
        Prefix      = $prefix
        ServerUrl   = $serverUrl
        TokenSecret = $tokenSecret
        Environment = $environment
        Workflow    = Get-Setting $data 'Workflow' $Path
        Secrets     = $secrets.ToArray()
    }
}

# Runs bws with the token (and server) in its environment only for the call, and returns its parsed JSON.
# Its error output is dropped: it can quote the request, and only the exit code matters here.
function Invoke-Bws([string]$Token, [string]$ServerUrl, [string[]]$Arguments, [switch]$WriteOnly) {
    $saved = @{ BWS_ACCESS_TOKEN = $env:BWS_ACCESS_TOKEN; BWS_SERVER_URL = $env:BWS_SERVER_URL }
    $env:BWS_ACCESS_TOKEN = $Token
    if ($ServerUrl) { $env:BWS_SERVER_URL = $ServerUrl.TrimEnd('/') }
    # bws refuses an empty BWS_SERVER_URL as an invalid address, so an empty one means the default server.
    elseif (-not $env:BWS_SERVER_URL) { [Environment]::SetEnvironmentVariable('BWS_SERVER_URL', [NullString]::Value, 'Process') }
    try {
        $output = if ($WriteOnly) { & bws @Arguments 2> $null | Out-Null }
        else { & bws @Arguments --output json --color no 2> $null }
        $code = $LASTEXITCODE
    }
    finally {
        # [NullString] removes a variable that was unset. A plain $null reaches .NET as '', which would leave
        # an empty variable behind in the caller's shell, and bws refuses an empty BWS_SERVER_URL.
        foreach ($name in $saved.Keys) {
            $value = if ($null -eq $saved[$name]) { [NullString]::Value } else { $saved[$name] }
            [Environment]::SetEnvironmentVariable($name, $value, 'Process')
        }
    }
    if ($code -ne 0) {
        $permission = $WriteOnly ? 'write to' : 'read'
        throw "bws $($Arguments[0..1] -join ' ') failed (exit $code). Check that its machine account can $permission the project."
    }
    if ($WriteOnly) { return }
    try { ($output -join "`n") | ConvertFrom-Json -AsHashtable -NoEnumerate }
    catch { throw "bws $($Arguments[0..1] -join ' ') did not answer with JSON." }
}

# Returns the project's secrets as key => value, with the manifest's Prefix taken off and every key without it
# left out, so another repository's secrets in a shared project are never read into this run. The project is
# found by name among those the token can read.
function Read-StoreProject([string]$Token, $Manifest) {
    $projects = @(Invoke-Bws $Token $Manifest.ServerUrl @('project', 'list') | ForEach-Object { $_ })
    $matching = @($projects | Where-Object { $_['name'] -ceq $Manifest.Project })
    if ($matching.Count -eq 0) {
        $visible = @($projects | ForEach-Object { $_['name'] } | Sort-Object)
        throw "The token cannot see a Bitwarden project named '$($Manifest.Project)'. It sees: $(if ($visible) { $visible -join ', ' } else { 'none' })."
    }
    if ($matching.Count -gt 1) { throw "The token sees $($matching.Count) Bitwarden projects named '$($Manifest.Project)'. Rename all but one." }

    $values = @{}
    $ids = @{}
    foreach ($secret in @(Invoke-Bws $Token $Manifest.ServerUrl @('secret', 'list', [string]$matching[0]['id']) | ForEach-Object { $_ })) {
        $key = [string]$secret['key']
        if ($Manifest.Prefix) {
            if (-not $key.StartsWith($Manifest.Prefix, [StringComparison]::Ordinal)) { continue }
            $key = $key.Substring($Manifest.Prefix.Length)
        }
        if ($values.ContainsKey($key)) { throw "The Bitwarden project '$($Manifest.Project)' holds $($Manifest.Prefix)$key twice. Delete one." }
        $values[$key] = [string]$secret['value']
        $ids[$key] = [string]$secret['id']
    }
    [pscustomobject]@{ Id = [string]$matching[0]['id']; Values = $values; SecretIds = $ids }
}

function Read-StoreSecret([string]$Token, $Manifest) {
    (Read-StoreProject $Token $Manifest).Values
}

function Write-StoreSecret([string]$Token, $Manifest, $Project, [string]$Name, [string]$Value) {
    $key = "$($Manifest.Prefix)$Name"
    $arguments = if ($Project.Values.ContainsKey($Name)) {
        $id = $Project.SecretIds[$Name]
        if (-not $id) { throw "Bitwarden did not return an ID for '$key'." }
        @('secret', 'edit', '--output', 'none', '--color', 'no', "--value=$Value", $id)
    }
    else { @('secret', 'create', '--output', 'none', '--color', 'no', '--', $key, $Value, $Project.Id) }

    Invoke-Bws $Token $Manifest.ServerUrl $arguments -WriteOnly
}
