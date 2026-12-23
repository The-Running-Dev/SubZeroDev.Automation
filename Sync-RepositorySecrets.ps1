#requires -Version 7.6
<#
.SYNOPSIS
Checks a repository's secrets against Bitwarden Secrets Manager, the store its values live in, and copies the
ones that must be GitHub secrets from the store into the repository. Safe to re-run.
Optionally copies GitHub Actions variables from a local JSON file.

.DESCRIPTION
A repository lists the secrets it needs in .github/secrets.json (docs/repository-secrets.md): each one's name,
where it goes, whether it is required and where its value comes from. The values are kept in a Bitwarden
Secrets Manager project, under the same names after the manifest's Store.Prefix (ADVENTURES_DB_PASSWORD for
DB_PASSWORD), so several repositories can share one project. They are entered in Bitwarden, from any device.
Nothing here asks for a value except the machine account's token.

-VariablesPath loads a flat JSON object of GitHub Actions variable names and string values.
With -VariablesEnvironment it writes environment variables; otherwise it writes repository variables.
-VariablesOnly runs just that part, with no Bitwarden token or secrets manifest required.
-ImportSecretsFromEnvironment and -LocalSecretsPath upsert local values into Bitwarden for the keys
declared in the manifest. GitHub receives the values read back from Bitwarden after the import.

For each secret the script reports, by name only, whether the store holds it. Then, by Target:

    Stack        Nothing is copied. The repository's settings workflow reads it from the store at plan time
                 and passes it to the stack. The report is the check that it is there.
    Environment  Set as a secret of the manifest's environment (Store.Environment, `infrastructure`).
    Repository   Set as a repository secret.

-SetToken also stores the machine account's token itself as the environment secret Store.TokenSecret
(BWS_ACCESS_TOKEN), which is what lets the workflow read the store. That is the one value that has to come
from this machine, once per repository and again when the token is rotated.

The token is read from the BWS_ACCESS_TOKEN User environment variable, then the process one, then a masked
prompt. It reaches bws through its environment, never its command line. Each value is piped to
`gh secret set` on standard input, so none appears on screen, in a log or on a command line, and is then
checked to be listed.

-SetToken also works before the repository has a manifest: it then checks the token can sign in, stores it
as BWS_ACCESS_TOKEN on the infrastructure environment, and does nothing else. That lets the token go in
before the change that adds the manifest merges.

Everything is read and checked before the first write: the manifest, the store, and that gh can read the
repository's environments. A required secret missing from the store stops the run with nothing changed.
-WhatIf runs those checks, prints the report and lists what would change, and changes nothing.

-StartWorkflow then starts the manifest's Workflow (the settings workflow, `Settings`), so a value changed
in the store reaches the stack without a commit.

Run it from the repository's checkout, signed in with `gh auth login` as an admin of the repository, with
`bws` (Bitwarden's Secrets Manager CLI) on PATH.

.EXAMPLE
../SubZeroDev.Automation/Sync-RepositorySecrets.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures -WhatIf

.EXAMPLE
../SubZeroDev.Automation/Sync-RepositorySecrets.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures -SetToken -StartWorkflow
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    # The repository the manifest belongs to, as owner/name.
    [Parameter(Mandatory)][ValidatePattern('^[^/\s]+/[^/\s]+$')][string]$Repository,
    # The manifest, relative to the current folder.
    [string]$ManifestPath = '.github/secrets.json',
    # Also stores the machine account's token as the environment secret the workflow reads the store with.
    [switch]$SetToken,
    # Starts the manifest's Workflow once everything else is done.
    [switch]$StartWorkflow,
    # Local JSON object of ordinary GitHub Actions variable names and values.
    [string]$VariablesPath,
    # GitHub environment for the variables. If omitted, use repository variables.
    [ValidatePattern('^[A-Za-z0-9_.-]+$')][string]$VariablesEnvironment,
    # Sync the local variables without reading Bitwarden or the secrets manifest.
    [switch]$VariablesOnly,
    # Import the manifest's local Process or User environment values into Bitwarden first.
    [switch]$ImportSecretsFromEnvironment,
    # Import secrets from a private local JSON object into Bitwarden first.
    [string]$LocalSecretsPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

. (Join-Path $PSScriptRoot 'internal' 'SecretStore.ps1')
. (Join-Path $PSScriptRoot 'internal' 'ReleaseKeys.ps1')

if (($VariablesEnvironment -or $VariablesOnly) -and -not $VariablesPath) {
    throw '-VariablesEnvironment and -VariablesOnly require -VariablesPath.'
}
$importing = $ImportSecretsFromEnvironment -or [bool]$LocalSecretsPath
if ($VariablesOnly -and ($SetToken -or $StartWorkflow -or $importing)) {
    throw '-VariablesOnly cannot be combined with a local secrets import, -SetToken or -StartWorkflow.'
}
if ($ImportSecretsFromEnvironment -and $LocalSecretsPath) {
    throw 'Choose one local source: -ImportSecretsFromEnvironment or -LocalSecretsPath.'
}
if ($importing -and $SetToken) {
    throw 'Run -SetToken separately with a read-only Bitwarden token. A local import needs write access.'
}

$variables = [ordered]@{}
if ($VariablesPath) {
    $variablesFile = Resolve-SettingPath $VariablesPath (Get-Location).Path
    try { $data = Get-Content -LiteralPath $variablesFile -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate }
    catch { throw "Cannot read a JSON variables file at $variablesFile." }
    if ($data -isnot [Collections.IDictionary] -or $data.Count -eq 0) {
        throw "$variablesFile must contain a non-empty JSON object of variable names and string values."
    }
    foreach ($entry in $data.GetEnumerator()) {
        $name = $entry.Key.ToUpperInvariant()
        if ($name -cnotmatch '^[A-Z_][A-Z0-9_]*$' -or $name -like 'GITHUB_*') { throw "Invalid GitHub variable name '$name'." }
        if ($variables.Contains($name)) { throw "Duplicate GitHub variable name '$name'." }
        if ($entry.Value -isnot [string] -or $entry.Value -match '[\r\n]\z') {
            throw "GitHub variable '$name' must be a JSON string without a trailing line break."
        }
        $variables[$name] = $entry.Value
    }
}

$manifestFile = [IO.Path]::GetFullPath($ManifestPath, (Get-Location).Path)
# -SetToken works before the repository has a manifest, as when the change that adds it is not merged yet:
# it stores the token under the defaults and reads nothing from the store.
$tokenOnly = $SetToken -and -not (Test-Path -LiteralPath $manifestFile -PathType Leaf)
$manifest = if ($VariablesOnly) { $null }
elseif ($tokenOnly) {
    Write-Host "No manifest at $manifestFile. The token will be stored as BWS_ACCESS_TOKEN on the infrastructure environment."
    [pscustomobject]@{ Project = $null; Prefix = ''; ServerUrl = $null; TokenSecret = 'BWS_ACCESS_TOKEN'; Environment = 'infrastructure'; Workflow = $null; Secrets = @() }
}
else { Read-SecretManifest $manifestFile }
if ($StartWorkflow -and -not $manifest.Workflow) { throw "-StartWorkflow needs a Workflow in $ManifestPath." }
$secrets = @()
if ($manifest) {
    $secretNames = @($manifest.Secrets | ForEach-Object { $_.Name }) + $manifest.TokenSecret
    foreach ($name in $variables.Keys) {
        if ($name -in $secretNames) { throw "'$name' is declared as a secret. Remove it from the variables file." }
    }
    $secrets = @($manifest.Secrets)
}

$localSecrets = @{}
if ($LocalSecretsPath) {
    $localFile = Resolve-SettingPath $LocalSecretsPath (Get-Location).Path
    try { $data = Get-Content -LiteralPath $localFile -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate }
    catch { throw "Cannot read a JSON secrets file at $localFile." }
    if ($data -isnot [Collections.IDictionary] -or $data.Count -eq 0) {
        throw "$localFile must contain a non-empty JSON object of secret names and string values."
    }
    foreach ($entry in $data.GetEnumerator()) {
        if ($entry.Key -cnotin $secrets.Name) { throw "Local secret '$($entry.Key)' must be declared in the manifest." }
        $localSecrets[$entry.Key] = $entry.Value
    }
}
if ($ImportSecretsFromEnvironment) {
    foreach ($secret in $secrets) {
        $value = [Environment]::GetEnvironmentVariable($secret.Name, 'Process')
        if (-not $value) { $value = [Environment]::GetEnvironmentVariable($secret.Name, 'User') }
        if ($value) { $localSecrets[$secret.Name] = $value }
    }
    if ($localSecrets.Count -eq 0) { throw 'Set at least one local environment variable named in the secrets manifest.' }
}
foreach ($key in $localSecrets.Keys) {
    if ($localSecrets[$key] -isnot [string] -or [string]::IsNullOrWhiteSpace($localSecrets[$key]) -or $localSecrets[$key].Contains([char]0)) {
        throw "Local secret '$key' must contain a non-empty string without NUL characters."
    }
}

if ($manifest) {
    if (-not (Get-Command bws -ErrorAction Ignore)) { throw 'bws is not on PATH. Install Bitwarden''s Secrets Manager CLI: https://bitwarden.com/help/secrets-manager-cli/' }
    $preferredScope = $importing ? 'Process' : 'User'
    $fallbackScope = $importing ? 'User' : 'Process'
    $token = [Environment]::GetEnvironmentVariable('BWS_ACCESS_TOKEN', $preferredScope)
    if (-not $token) { $token = [Environment]::GetEnvironmentVariable('BWS_ACCESS_TOKEN', $fallbackScope) }
    if (-not $token) {
        if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) { throw 'Set BWS_ACCESS_TOKEN to the machine account''s access token first.' }
        $token = Read-Host -Prompt 'Access token of the Bitwarden machine account' -MaskInput
        if (-not $token) { throw 'No access token given.' }
    }
}

gh auth status *> $null
if ($LASTEXITCODE -ne 0) { throw 'Run gh auth login first.' }
# Read the environment names so a variable-only run can create a missing target just like a secret sync.
$existingEnvironments = @(gh api "repos/$Repository/environments" --paginate --jq '.environments[].name' 2> $null)
if ($LASTEXITCODE -ne 0) { throw "Cannot read the environments of $Repository. Check the name, and that you are signed in to gh as an admin." }

$stored = @{}
if ($tokenOnly) {
    # Proves the token works (BWS_SERVER_URL picks a server other than bitwarden.com) before it is stored.
    $null = Invoke-Bws $token $null @('project', 'list')
}
elseif ($importing) {
    $project = Read-StoreProject $token $manifest
    $stored = $project.Values
}
elseif ($manifest) { $stored = Read-StoreSecret $token $manifest }

# Names only. A required secret that is missing stops the run here, before anything is written.
if ($secrets.Count) {
    $width = [Math]::Max(4, ($secrets.Name | Measure-Object -Property Length -Maximum).Maximum)
    Write-Host ("{0}  {1,-11}  {2,-8}  {3}" -f 'Name'.PadRight($width), 'Target', 'Required', 'In store')
    foreach ($secret in $secrets) {
        $inStore = $stored.ContainsKey($secret.Name) ? 'yes' : ($localSecrets.ContainsKey($secret.Name) ? 'pending import' : 'no')
        Write-Host ("{0}  {1,-11}  {2,-8}  {3}" -f $secret.Name.PadRight($width), $secret.Target, ($secret.Required ? 'yes' : 'no'), $inStore)
    }
    $extra = @($stored.Keys | Where-Object { $_ -notin $secrets.Name } | Sort-Object)
    if ($extra) { Write-Host "In the store but not in the manifest, so unused: $(($extra | ForEach-Object { "$($manifest.Prefix)$_" }) -join ', ')" }
    $missing = @($secrets | Where-Object { $_.Required -and -not $stored.ContainsKey($_.Name) -and -not $localSecrets.ContainsKey($_.Name) })
    if ($missing) {
        $lines = foreach ($secret in $missing) { "  $($manifest.Prefix)$($secret.Name)$(if ($secret.Origin) { ": $($secret.Origin)" })" }
        throw "Add these to the Bitwarden project '$($manifest.Project)' first:`n$($lines -join "`n")"
    }
}

if ($importing) {
    foreach ($key in ($localSecrets.Keys | Sort-Object)) {
        if ($stored.ContainsKey($key) -and $stored[$key] -ceq $localSecrets[$key]) { continue }
        $storeKey = "$($manifest.Prefix)$key"
        if ($PSCmdlet.ShouldProcess("Bitwarden project '$($manifest.Project)'", "Import secret $storeKey")) {
            Write-StoreSecret $token $manifest $project $key $localSecrets[$key]
        }
    }
    if (-not $WhatIfPreference) {
        # Only the read-back vault values may reach GitHub, even after a local import.
        $stored = Read-StoreSecret $token $manifest
        foreach ($key in $localSecrets.Keys) {
            if (-not $stored.ContainsKey($key) -or $stored[$key] -cne $localSecrets[$key]) {
                throw "Bitwarden did not return the expected value for '$($manifest.Prefix)$key'."
            }
        }
        Write-Host "Verified Bitwarden values: $(($localSecrets.Keys | Sort-Object) -join ', ')"
    }
}

$repositoryArguments = @('-R', $Repository)
$written = @{ Environment = @(); Repository = @() }

function Set-RepositorySecret([string]$Name, [string]$Value, [string]$Kind) {
    $arguments = ($Kind -eq 'Environment') ? $environmentArguments : $repositoryArguments
    # Piped on stdin: the value never appears on screen, in the clipboard or on a command line.
    $Value | gh secret set $Name @arguments | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Setting $Name on $Repository failed." }
    $written[$Kind] += $Name
}

$environmentsToInitialize = @()
if ($manifest) {
    $environmentScope = "$Repository ($($manifest.Environment) environment)"
    $environmentArguments = @('-R', $Repository, '-e', $manifest.Environment)
    if ($SetToken -or ($secrets | Where-Object { $_.Target -eq 'Environment' -and
                ($stored.ContainsKey($_.Name) -or ($WhatIfPreference -and $localSecrets.ContainsKey($_.Name))) })) {
        $environmentsToInitialize += $manifest.Environment
    }
}
if ($VariablesEnvironment -and $VariablesEnvironment -notin $existingEnvironments -and
    $VariablesEnvironment -notin $environmentsToInitialize) {
    $environmentsToInitialize += $VariablesEnvironment
}
foreach ($environment in $environmentsToInitialize) {
    if ($PSCmdlet.ShouldProcess("$Repository ($environment environment)", 'Create the environment if missing and let main deploy to it')) {
        Initialize-DeploymentEnvironment $Repository $environment 'main'
    }
}
if ($manifest) {
    if ($SetToken -and $PSCmdlet.ShouldProcess($environmentScope, "Set secret $($manifest.TokenSecret) to the machine account's token")) {
        Set-RepositorySecret $manifest.TokenSecret $token 'Environment'
    }
    foreach ($secret in $secrets | Where-Object { $_.Target -ne 'Stack' }) {
        if (-not $stored.ContainsKey($secret.Name) -and -not ($WhatIfPreference -and $localSecrets.ContainsKey($secret.Name))) { continue }
        $scope = ($secret.Target -eq 'Environment') ? $environmentScope : $Repository
        if ($PSCmdlet.ShouldProcess($scope, "Set secret $($secret.Name) from the store")) {
            Set-RepositorySecret $secret.Name $stored[$secret.Name] $secret.Target
        }
    }
}

foreach ($kind in 'Environment', 'Repository') {
    if (-not $written[$kind]) { continue }
    $arguments = ($kind -eq 'Environment') ? $environmentArguments : $repositoryArguments
    $scope = ($kind -eq 'Environment') ? $environmentScope : $Repository
    $listed = Get-SecretName $arguments $scope
    $absent = @($written[$kind] | Where-Object { $listed -notcontains $_ })
    if ($absent) { throw "Set but not listed on ${scope}: $($absent -join ', ')" }
    Write-Host "Secrets set on ${scope}: $($written[$kind] -join ', ')"
}

if ($variables.Count) {
    $variableScope = $Repository
    $variableArguments = $repositoryArguments
    if ($VariablesEnvironment) {
        $variableScope = "$Repository ($VariablesEnvironment environment)"
        $variableArguments += @('-e', $VariablesEnvironment)
    }
    $writtenVariables = @(foreach ($entry in $variables.GetEnumerator()) {
            if ($PSCmdlet.ShouldProcess($variableScope, "Set variable $($entry.Key) from local JSON")) {
                $entry.Value | gh variable set $entry.Key @variableArguments 2> $null | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "Setting variable $($entry.Key) on $variableScope failed." }
                $entry.Key
            }
        })
    if ($writtenVariables.Count) {
        $listed = @(gh variable list @variableArguments --json name --jq '.[].name')
        if ($LASTEXITCODE -ne 0) { throw "Could not list variables on $variableScope." }
        $absent = @($writtenVariables | Where-Object { $listed -notcontains $_ })
        if ($absent) { throw "Set but not listed on ${variableScope}: $($absent -join ', ')" }
        Write-Host "Variables set on ${variableScope}: $($writtenVariables -join ', ')"
    }
}

if ($StartWorkflow -and $PSCmdlet.ShouldProcess($Repository, "Start the $($manifest.Workflow) workflow")) {
    gh workflow run $manifest.Workflow -R $Repository | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not start the $($manifest.Workflow) workflow on $Repository." }
    Write-Host "Started $($manifest.Workflow) on $Repository."
}
