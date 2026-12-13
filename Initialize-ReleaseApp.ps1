#requires -Version 7.6
<#
.SYNOPSIS
One-time maintainer setup for a GitHub App that a release workflow mints short-lived tokens with, in place of
a personal access token or a deploy key. Stores the App's private key as a GitHub Actions secret and its
client ID as a variable, backs the private key up, and checks that the App is installed where the
workflow needs it. Safe to re-run.

.DESCRIPTION
Run it from an app repository's folder: it reads the Apps of .github/release-keys.json there. Pass -AppSlug
to set up one of them, or -ConfigPath to read another file.

Each App entry names the App (AppSlug), the repositories its token is for (Repositories), and where the
workflow reads its credentials: the variable ClientIdVariable (RELEASE_APP_CLIENT_ID) and the secret
PrivateKeySecret (RELEASE_APP_PRIVATE_KEY), in Environment when set. The workflow then mints a token with
actions/create-github-app-token:

    - uses: actions/create-github-app-token@<sha>
      with:
        client-id: ${{ vars.RELEASE_APP_CLIENT_ID }}
        private-key: ${{ secrets.RELEASE_APP_PRIVATE_KEY }}
        owner: <owner of Repositories>
        repositories: <names of Repositories>

GitHub creates an App's private keys; nothing here can. Generate one on the App's settings page, save the
downloaded .pem to PrivateKeyPath (~/.keys/<AppSlug>.pem by default) and run this script. The file is
checked to be an unencrypted RSA private key, restricted to the current user, copied to the backup folder
and piped to `gh secret set` on stdin, so it never appears on screen or on a command line. Without the
file, an existing secret is left as it is.

The client ID is read from GitHub (gh api apps/<AppSlug>) unless -ClientId is passed. It is not a secret.

Installing the App on a repository is done on GitHub. This script reports an installation that is
missing, or one it cannot see: gh lists the repositories of an installation limited to selected
repositories only when signed in with a personal access token, so with a browser sign-in it prints the
installation's settings page to check instead.

Run it signed in with `gh auth login` as an admin of the repository, and of the App's organization for
the installation check.

.EXAMPLE
../SubZeroDev.Automation/Initialize-ReleaseApp.ps1

.EXAMPLE
../SubZeroDev.Automation/Initialize-ReleaseApp.ps1 -AppSlug example-releases
#>
[CmdletBinding()]
param(
    # The key list to read. Defaults to .github/release-keys.json in the current folder.
    [string]$ConfigPath,
    # Sets up only this App of the list.
    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')][string]$AppSlug,
    # The App's client ID, when gh cannot read the App (a private App of another account, say).
    [ValidatePattern('^[A-Za-z0-9.]+$')][string]$ClientId
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

$defaultsPath = Join-Path $PSScriptRoot 'release-keys.defaults.json'

. (Join-Path $PSScriptRoot 'internal' 'Settings.ps1')
. (Join-Path $PSScriptRoot 'internal' 'ReleaseKeys.ps1')

# Throws unless the file is an unencrypted RSA private key in PEM form, which is what GitHub issues.
function Assert-AppPrivateKey([string]$Path) {
    $rsa = [Security.Cryptography.RSA]::Create()
    try {
        try {
            $rsa.ImportFromPem((Get-Content -LiteralPath $Path -Raw))
            $null = $rsa.ExportParameters($true)
        }
        catch { throw "$Path is not an unencrypted RSA private key in PEM form, as GitHub issues for an App. $($_.Exception.Message)" }
    }
    finally { $rsa.Dispose() }
}

# Returns the App's client ID and its settings page. -ClientId skips reading the App.
function Get-AppInfo([string]$Slug) {
    $fields = @(gh api "apps/$Slug" --jq '.client_id, .owner.login, .owner.type' 2> $null)
    if ($LASTEXITCODE -ne 0 -or $fields.Count -lt 3) { $fields = @('', '', '') }
    $organization = $fields[2] -eq 'Organization'
    $settings = $organization ? "https://github.com/organizations/$($fields[1])/settings/apps/$Slug" : "https://github.com/settings/apps/$Slug"
    $id = $ClientId ? $ClientId : "$($fields[0])".Trim()
    if (-not $id) { throw "Could not read the GitHub App $Slug. Check the slug, or pass -ClientId with the client ID from its settings page." }
    @{ ClientId = $id; Settings = $settings }
}

function Initialize-App($App) {
    $scope = $App.Environment ? "$($App.Repository) ($($App.Environment) environment)" : "$($App.Repository) (repository)"
    $scopeArguments = $App.Environment ? @('-R', $App.Repository, '-e', $App.Environment) : @('-R', $App.Repository)
    Write-Host "Setting up GitHub App $($App.AppSlug) on $scope"
    $info = Get-AppInfo $App.AppSlug

    $hasKey = Test-Path -LiteralPath $App.PrivateKeyPath -PathType Leaf
    if ($hasKey) {
        Assert-AppPrivateKey $App.PrivateKeyPath
        Set-OwnerOnlyAccess $App.PrivateKeyPath
        # A lost key only means generating another, but every machine that reads the secret breaks until then.
        Backup-PrivateKey $App.PrivateKeyPath $App.BackupDirectory
    }
    else {
        # An environment that does not exist yet holds no secrets, and gh cannot list them.
        $environmentExists = $true
        if ($App.Environment) {
            gh api "repos/$($App.Repository)/environments/$($App.Environment)" *> $null
            $environmentExists = $LASTEXITCODE -eq 0
        }
        if (-not $environmentExists -or (Get-SecretName $scopeArguments $scope) -notcontains $App.PrivateKeySecret) {
            throw "No private key at $($App.PrivateKeyPath) and no $($App.PrivateKeySecret) secret on $scope. Generate a private key at $($info.Settings) (Private keys), save it to $($App.PrivateKeyPath) and run this again."
        }
        Write-Host "$($App.PrivateKeyPath) is not on this machine; $($App.PrivateKeySecret) on $scope is left as it is."
    }

    if ($App.Environment) { Initialize-DeploymentEnvironment $App.Repository $App.Environment $App.Branch }

    if ($hasKey) {
        # Piped on stdin: the private key never appears on screen, in the clipboard or on a command line.
        Get-Content -LiteralPath $App.PrivateKeyPath -Raw | gh secret set $App.PrivateKeySecret @scopeArguments | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'gh secret set failed.' }
        if ((Get-SecretName $scopeArguments $scope) -notcontains $App.PrivateKeySecret) { throw "$($App.PrivateKeySecret) was set but is not listed on $scope." }
        Write-Host "Secret $($App.PrivateKeySecret) set on $scope"
    }

    gh variable set $App.ClientIdVariable --body $info.ClientId @scopeArguments | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'gh variable set failed.' }
    if ((Get-VariableName $scopeArguments $scope) -notcontains $App.ClientIdVariable) { throw "$($App.ClientIdVariable) was set but is not listed on $scope." }
    Write-Host "Variable $($App.ClientIdVariable) set on $scope"

    Test-AppInstallation $App
}

$configFile = $ConfigPath ? [IO.Path]::GetFullPath($ConfigPath, $PWD.Path) : (Join-Path $PWD.Path '.github' 'release-keys.json')
if (-not (Test-Path -LiteralPath $configFile -PathType Leaf)) {
    throw "No key list at $configFile. Run from the repository's root folder, or pass -ConfigPath."
}
$defaultBackup = $null
if (Test-Path -LiteralPath $defaultsPath) {
    $defaults = Read-JsonFile $defaultsPath @('SchemaVersion', 'BackupDirectory')
    $defaultBackup = Get-Setting $defaults 'BackupDirectory' $defaultsPath
    if ($defaultBackup -and $defaultBackup -ne 'SKIP') { $defaultBackup = Resolve-SettingPath $defaultBackup $PSScriptRoot }
}
# Every App is checked before the first one is set up, so a typo cannot leave the setup half done.
$apps = @((Read-KeyList $configFile $defaultBackup).Apps)
if ($AppSlug) { $apps = @($apps | Where-Object { $_.AppSlug -eq $AppSlug }) }
if (-not $apps) { throw "$configFile lists no GitHub App$($AppSlug ? " named $AppSlug" : '')." }

gh auth status *> $null
if ($LASTEXITCODE -ne 0) { throw 'Run gh auth login first.' }

$problems = @()
foreach ($app in $apps) { $problems += Initialize-App $app }
if ($problems) { throw "The credentials are stored, but:`n  $($problems -join "`n  ")" }
