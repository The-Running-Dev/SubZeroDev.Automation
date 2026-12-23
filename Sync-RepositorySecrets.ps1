#requires -Version 7.6
<#
.SYNOPSIS
Checks a repository's secrets against Bitwarden Secrets Manager, the store its values live in, and copies the
ones that must be GitHub secrets from the store into the repository. Safe to re-run.

.DESCRIPTION
A repository lists the secrets it needs in .github/secrets.json (docs/repository-secrets.md): each one's name,
where it goes, whether it is required and where its value comes from. The values are kept in a Bitwarden
Secrets Manager project, under the same names after the manifest's Store.Prefix (ADVENTURES_DB_PASSWORD for
DB_PASSWORD), so several repositories can share one project. They are entered in Bitwarden, from any device.
Nothing here asks for a value except the machine account's token.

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
    [switch]$StartWorkflow
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

. (Join-Path $PSScriptRoot 'internal' 'SecretStore.ps1')
. (Join-Path $PSScriptRoot 'internal' 'ReleaseKeys.ps1')

$manifestFile = [IO.Path]::GetFullPath($ManifestPath, (Get-Location).Path)
# -SetToken works before the repository has a manifest, as when the change that adds it is not merged yet:
# it stores the token under the defaults and reads nothing from the store.
$tokenOnly = $SetToken -and -not (Test-Path -LiteralPath $manifestFile -PathType Leaf)
$manifest = if ($tokenOnly) {
    Write-Host "No manifest at $manifestFile, so only the token is stored, as BWS_ACCESS_TOKEN on the infrastructure environment."
    [pscustomobject]@{ Project = $null; Prefix = ''; ServerUrl = $null; TokenSecret = 'BWS_ACCESS_TOKEN'; Environment = 'infrastructure'; Workflow = $null; Secrets = @() }
}
else { Read-SecretManifest $manifestFile }
if ($StartWorkflow -and -not $manifest.Workflow) { throw "-StartWorkflow needs a Workflow in $ManifestPath." }
if (-not (Get-Command bws -ErrorAction Ignore)) { throw 'bws is not on PATH. Install Bitwarden''s Secrets Manager CLI: https://bitwarden.com/help/secrets-manager-cli/' }

$token = [Environment]::GetEnvironmentVariable('BWS_ACCESS_TOKEN', 'User')
if (-not $token) { $token = [Environment]::GetEnvironmentVariable('BWS_ACCESS_TOKEN', 'Process') }
if (-not $token) {
    if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) { throw 'Set BWS_ACCESS_TOKEN to the machine account''s access token first.' }
    $token = Read-Host -Prompt 'Access token of the Bitwarden machine account' -MaskInput
    if (-not $token) { throw 'No access token given.' }
}

gh auth status *> $null
if ($LASTEXITCODE -ne 0) { throw 'Run gh auth login first.' }
# An admin can read a repository's environments; anything less cannot set their secrets either.
gh api "repos/$Repository/environments" --silent *> $null
if ($LASTEXITCODE -ne 0) { throw "Cannot read the environments of $Repository. Check the name, and that you are signed in to gh as an admin." }

if ($tokenOnly) {
    # Proves the token works (BWS_SERVER_URL picks a server other than bitwarden.com) before it is stored.
    $null = Invoke-Bws $token $null @('project', 'list')
    $stored = @{}
}
else { $stored = Read-StoreSecret $token $manifest }

# Names only. A required secret that is missing stops the run here, before anything is written.
if (-not $tokenOnly) {
    $width = [Math]::Max(4, ($manifest.Secrets.Name | Measure-Object -Property Length -Maximum).Maximum)
    Write-Host ("{0}  {1,-11}  {2,-8}  {3}" -f 'Name'.PadRight($width), 'Target', 'Required', 'In store')
    foreach ($secret in $manifest.Secrets) {
        $inStore = $stored.ContainsKey($secret.Name) ? 'yes' : 'no'
        Write-Host ("{0}  {1,-11}  {2,-8}  {3}" -f $secret.Name.PadRight($width), $secret.Target, ($secret.Required ? 'yes' : 'no'), $inStore)
    }
    $extra = @($stored.Keys | Where-Object { $_ -notin $manifest.Secrets.Name } | Sort-Object)
    if ($extra) { Write-Host "In the store but not in the manifest, so unused: $(($extra | ForEach-Object { "$($manifest.Prefix)$_" }) -join ', ')" }
    $missing = @($manifest.Secrets | Where-Object { $_.Required -and -not $stored.ContainsKey($_.Name) })
    if ($missing) {
        $lines = foreach ($secret in $missing) { "  $($manifest.Prefix)$($secret.Name)$(if ($secret.Origin) { ": $($secret.Origin)" })" }
        throw "Add these to the Bitwarden project '$($manifest.Project)' first:`n$($lines -join "`n")"
    }
}

$environmentScope = "$Repository ($($manifest.Environment) environment)"
$environmentArguments = @('-R', $Repository, '-e', $manifest.Environment)
$repositoryArguments = @('-R', $Repository)
$written = @{ Environment = @(); Repository = @() }

function Set-RepositorySecret([string]$Name, [string]$Value, [string]$Kind) {
    $arguments = ($Kind -eq 'Environment') ? $environmentArguments : $repositoryArguments
    # Piped on stdin: the value never appears on screen, in the clipboard or on a command line.
    $Value | gh secret set $Name @arguments | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Setting $Name on $Repository failed." }
    $written[$Kind] += $Name
}

$needsEnvironment = $SetToken -or ($manifest.Secrets | Where-Object { $_.Target -eq 'Environment' -and $stored.ContainsKey($_.Name) })
if ($needsEnvironment -and $PSCmdlet.ShouldProcess($environmentScope, 'Create the environment if missing and let main deploy to it')) {
    Initialize-DeploymentEnvironment $Repository $manifest.Environment 'main'
}
if ($SetToken -and $PSCmdlet.ShouldProcess($environmentScope, "Set secret $($manifest.TokenSecret) to the machine account's token")) {
    Set-RepositorySecret $manifest.TokenSecret $token 'Environment'
}
foreach ($secret in $manifest.Secrets | Where-Object { $_.Target -ne 'Stack' }) {
    if (-not $stored.ContainsKey($secret.Name)) { continue }
    $scope = ($secret.Target -eq 'Environment') ? $environmentScope : $Repository
    if ($PSCmdlet.ShouldProcess($scope, "Set secret $($secret.Name) from the store")) {
        Set-RepositorySecret $secret.Name $stored[$secret.Name] $secret.Target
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

if ($StartWorkflow -and $PSCmdlet.ShouldProcess($Repository, "Start the $($manifest.Workflow) workflow")) {
    gh workflow run $manifest.Workflow -R $Repository | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not start the $($manifest.Workflow) workflow on $Repository." }
    Write-Host "Started $($manifest.Workflow) on $Repository."
}
