#requires -Version 7.6
<#
.SYNOPSIS
Sets the shared credentials of a settings deploy (OpenTofu in CI) as secrets on the `infrastructure`
environment of one or more repositories, from this machine's User environment variables, so they are not
pasted into GitHub's settings page repository by repository. Safe to re-run.

.DESCRIPTION
A repository whose settings workflow runs OpenTofu in CI (SubZeroDev.Adventures' .github/workflows/settings.yml
is the first) reads the same credentials as every other one: the Cloudflare token, the R2 state bucket, the
state passphrase, the Portainer key, the Cloudflare Access service token and the Infra dispatch GitHub App.
This script sets those, and only those, on each repository's environment:

    Secret                    User environment variable
    CLOUDFLARE_API_TOKEN      CLOUDFLARE_API_TOKEN
    R2_ACCOUNT_ID             R2_ACCOUNT_ID
    R2_ACCESS_KEY_ID          R2_ACCESS_KEY_ID
    R2_SECRET_ACCESS_KEY      R2_SECRET_ACCESS_KEY
    STATE_PASSPHRASE          TF_VAR_state_passphrase
    PORTAINER_API_KEY         TF_VAR_portainer_api_key
    CF_ACCESS_CLIENT_ID       TF_VAR_cf_access_client_id
    CF_ACCESS_CLIENT_SECRET   TF_VAR_cf_access_client_secret
    DISPATCH_APP_CLIENT_ID    TF_VAR_dispatch_app_client_id
    DISPATCH_APP_PRIVATE_KEY  the .pem file DISPATCH_APP_KEY_PATH names

These are the variables the local fallback (deploy/tofu.ps1) already reads. A variable missing from the User
scope is read from the current process, so a value set in this session for one run also works.

STACK_SECRETS is not set here: it is the one secret that differs per application (the stack's own passwords
and keys), and the application's own setup script writes it from its private var-file.

Every application deploys through the Infra dispatch GitHub App: the workflow mints its one-hour GitHub
tokens from it with DISPATCH_APP_CLIENT_ID and DISPATCH_APP_PRIVATE_KEY, so no personal token is stored
anywhere. For that to work the App must also be installed on the repository, with the repository
permissions the application's deploy README lists; installing it is done on GitHub, not here.

The environment is created when missing and restricted to deploying from -Branch (main), as the release
environments of Initialize-ReleaseApp.ps1 are; one that deploys from protected branches only is left as it
is. Each value is piped to `gh secret set` on standard input, so it never appears on screen, in a log or on
a command line, and is then checked to be listed. Re-running overwrites each secret with the current value,
which is also how to rotate one: change the User variable, then run this with -Name for that secret.

Every value and every repository is checked before the first secret is written, so a typo or a missing
variable cannot leave the setup half done. -WhatIf runs those checks and lists what would change, and
changes nothing.

Run it signed in with `gh auth login` as an admin of each repository.

.EXAMPLE
./Initialize-SettingsDeploy.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures -WhatIf

.EXAMPLE
./Initialize-SettingsDeploy.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures, The-Running-Dev/SubZeroDev.Dashboard

.EXAMPLE
./Initialize-SettingsDeploy.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures -Name CLOUDFLARE_API_TOKEN
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    # The repositories to set up, as owner/name. A comma-separated list works too, as from pwsh -File.
    [Parameter(Mandatory)][string[]]$Repository,
    # The environment the settings workflow reads its secrets from.
    [ValidatePattern('^[A-Za-z0-9_.-]+$')][string]$Environment = 'infrastructure',
    # The branch allowed to deploy to that environment.
    [ValidateNotNullOrEmpty()][string]$Branch = 'main',
    # Sets only these secrets, to rotate one without rewriting the rest.
    [ValidateSet('CLOUDFLARE_API_TOKEN', 'R2_ACCOUNT_ID', 'R2_ACCESS_KEY_ID', 'R2_SECRET_ACCESS_KEY', 'STATE_PASSPHRASE',
        'PORTAINER_API_KEY', 'CF_ACCESS_CLIENT_ID', 'CF_ACCESS_CLIENT_SECRET', 'DISPATCH_APP_CLIENT_ID', 'DISPATCH_APP_PRIVATE_KEY')]
    [string[]]$Name
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

$defaultsPath = Join-Path $PSScriptRoot 'release-keys.defaults.json'
. (Join-Path $PSScriptRoot 'internal' 'Settings.ps1')
. (Join-Path $PSScriptRoot 'internal' 'ReleaseKeys.ps1')

# Secret name => the User environment variable its value comes from. DISPATCH_APP_PRIVATE_KEY's variable
# names a file; the others hold the value itself.
$sources = [ordered]@{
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
$fileSecret = 'DISPATCH_APP_PRIVATE_KEY'

# The User scope is where the values are kept; the process scope covers a value set for this run only.
function Read-UserVariable([string]$VariableName) {
    $value = [Environment]::GetEnvironmentVariable($VariableName, 'User')
    if (-not $value) { $value = [Environment]::GetEnvironmentVariable($VariableName, 'Process') }
    $value
}

$names = $Name ? @($sources.Keys | Where-Object { $_ -in $Name }) : @($sources.Keys)
$repositories = @($Repository | ForEach-Object { ($_ -split ',').Trim() } | Where-Object { $_ } | Select-Object -Unique)
$invalid = @($repositories | Where-Object { $_ -notmatch '^[^/\s]+/[^/\s]+$' })
if ($invalid -or -not $repositories) { throw "-Repository takes owner/name, not: $($invalid -join ', ')" }

# Every value is read before anything is written. Only variable names are ever printed.
$missing = @(foreach ($secret in $names) { if (-not (Read-UserVariable $sources[$secret])) { $sources[$secret] } })
if ($missing) { throw "Set these User environment variables first: $($missing -join ', ')" }
$values = @{}
foreach ($secret in $names) {
    $value = Read-UserVariable $sources[$secret]
    if ($secret -eq $fileSecret) {
        if (-not (Test-Path -LiteralPath $value -PathType Leaf)) { throw "$($sources[$secret]) does not name a file." }
        $pem = Get-Content -LiteralPath $value -Raw
        $rsa = [Security.Cryptography.RSA]::Create()
        try {
            try { $rsa.ImportFromPem($pem); $null = $rsa.ExportParameters($true) }
            catch { throw "The file $($sources[$secret]) names is not an unencrypted RSA private key in PEM form, as GitHub issues for an App." }
        }
        finally { $rsa.Dispose() }
        $value = $pem
    }
    $values[$secret] = $value
}

gh auth status *> $null
if ($LASTEXITCODE -ne 0) { throw 'Run gh auth login first.' }
# An admin can read a repository's environments; anything less cannot set their secrets either.
$unreachable = @(foreach ($target in $repositories) {
        gh api "repos/$target/environments" --silent *> $null
        if ($LASTEXITCODE -ne 0) { $target }
    })
if ($unreachable) { throw "Cannot read the environments of $($unreachable -join ', '). Check the name, and that you are signed in to gh as an admin." }

foreach ($target in $repositories) {
    $scope = "$target ($Environment environment)"
    $scopeArguments = @('-R', $target, '-e', $Environment)
    if ($PSCmdlet.ShouldProcess($scope, "Create the environment if missing and let $Branch deploy to it")) {
        Initialize-DeploymentEnvironment $target $Environment $Branch
    }
    $written = @()
    foreach ($secret in $names) {
        if (-not $PSCmdlet.ShouldProcess($scope, "Set secret $secret from $($sources[$secret])")) { continue }
        # Piped on stdin: the value never appears on screen, in the clipboard or on a command line.
        $values[$secret] | gh secret set $secret @scopeArguments | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Setting $secret on $scope failed." }
        $written += $secret
    }
    if ($written) {
        $listed = Get-SecretName $scopeArguments $scope
        $absent = @($written | Where-Object { $listed -notcontains $_ })
        if ($absent) { throw "Set but not listed on ${scope}: $($absent -join ', ')" }
        Write-Host "Secrets set on ${scope}: $($written -join ', ')"
    }
}
