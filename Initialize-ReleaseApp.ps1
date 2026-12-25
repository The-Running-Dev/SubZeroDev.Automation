#requires -Version 7.6
<#
.SYNOPSIS
One-time maintainer setup for a GitHub App that a release workflow mints short-lived tokens with, in place of
a personal access token or a deploy key. Creates the App when it does not exist yet, stores its private key as
a GitHub Actions secret and its client ID as a variable, backs the private key up, and has the App installed
where the workflow needs it. Safe to re-run.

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

An App whose entry has Permissions, such as { "contents": "write" }, is created when gh cannot read it and
neither its private key nor its secret exists yet. GitHub lets no script do that alone: this opens the
filled-in form in the browser, you click Create GitHub App, and the private key GitHub issues is saved to
PrivateKeyPath (~/.keys/<AppSlug>.pem by default). The browser then goes to the installation page, where you
select the repositories and click Install; the script waits for both clicks.

For an App that exists already, generate a private key on its settings page and save the downloaded .pem to
PrivateKeyPath. The file is checked to be an unencrypted RSA private key, restricted to the current user,
copied to the backup folder and piped to `gh secret set` on stdin, so it never appears on screen or on a
command line. Without the file, an existing secret is left as it is.

The client ID is read from GitHub (gh api apps/<AppSlug>), or from the variable an earlier run stored when gh
cannot read the App, unless -ClientId is passed. It is not a secret.

With the private key on this machine, the installation is checked signed in as the App, and a missing one
opens the installation page and is waited for. Without the key, gh's sign-in is used, which can only report
what is missing: it lists the repositories of an installation limited to selected repositories only when
signed in with a personal access token, so with a browser sign-in the script prints the installation's
settings page to check instead.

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
    [ValidatePattern('^[A-Za-z0-9.]+$')][string]$ClientId,
    # Opens no page and waits for nothing: a missing App or installation is reported instead.
    [switch]$NoBrowser,
    # How long to wait for you to create the App, and then to install it.
    [ValidateRange(1, 3600)][int]$TimeoutSeconds = 900
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

$defaultsPath = Join-Path $PSScriptRoot 'release-keys.defaults.json'

. (Join-Path $PSScriptRoot 'internal' 'Settings.ps1')
. (Join-Path $PSScriptRoot 'internal' 'ReleaseKeys.ps1')
. (Join-Path $PSScriptRoot 'internal' 'GitHubApp.ps1')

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

# Returns the App's client ID, or '' when it cannot be told, and its settings page.
function Get-AppInfo($App, [string[]]$ScopeArguments) {
    $slug = $App.AppSlug
    $fields = @(gh api "apps/$slug" --jq '.client_id, .owner.login, .owner.type' 2> $null)
    if ($LASTEXITCODE -ne 0 -or $fields.Count -lt 3) { $fields = @('', '', '') }
    $organization = $fields[2] -eq 'Organization'
    $settings = $organization ? "https://github.com/organizations/$($fields[1])/settings/apps/$slug" : "https://github.com/settings/apps/$slug"
    $id = $ClientId ? $ClientId : "$($fields[0])".Trim()
    if (-not $id) {
        # gh cannot read every private App. An earlier run stored the client ID.
        $stored = gh variable get $App.ClientIdVariable @ScopeArguments 2> $null
        if ($LASTEXITCODE -eq 0) { $id = "$stored".Trim() }
    }
    @{ ClientId = $id; Settings = $settings }
}

function Initialize-App($App) {
    $scope = $App.Environment ? "$($App.Repository) ($($App.Environment) environment)" : "$($App.Repository) (repository)"
    $scopeArguments = $App.Environment ? @('-R', $App.Repository, '-e', $App.Environment) : @('-R', $App.Repository)
    Write-Host "Setting up GitHub App $($App.AppSlug) on $scope"
    $info = Get-AppInfo $App $scopeArguments
    $created = $false

    $hasKey = Test-Path -LiteralPath $App.PrivateKeyPath -PathType Leaf
    $hasSecret = $false
    if (-not $hasKey) {
        # An environment that does not exist yet holds no secrets, and gh cannot list them.
        $environmentExists = $true
        if ($App.Environment) {
            gh api "repos/$($App.Repository)/environments/$($App.Environment)" *> $null
            $environmentExists = $LASTEXITCODE -eq 0
        }
        $hasSecret = $environmentExists -and (Get-SecretName $scopeArguments $scope) -contains $App.PrivateKeySecret
    }
    if (-not $info.ClientId) {
        $unreadable = "Could not read the GitHub App $($App.AppSlug). Check the slug, or pass -ClientId with the client ID from its settings page."
        if ($hasKey -or $hasSecret) { throw $unreadable }
        if (-not $App.Permissions.Count) { throw "$unreadable To have it created here, add Permissions to its entry in the key list." }
        if ($NoBrowser) { throw "$unreadable To have it created, run this without -NoBrowser." }
        $info.ClientId = New-GitHubApp $App $TimeoutSeconds
        $hasKey = $created = $true
    }

    if ($hasKey) {
        Assert-AppPrivateKey $App.PrivateKeyPath
        Set-OwnerOnlyAccess $App.PrivateKeyPath
        # A lost key only means generating another, but every machine that reads the secret breaks until then.
        Backup-PrivateKey $App.PrivateKeyPath $App.BackupDirectory
    }
    else {
        if (-not $hasSecret) {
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

    if ($hasKey) { Confirm-AppInstallation $App $info.ClientId (-not $NoBrowser) $created $TimeoutSeconds }
    else { Test-AppInstallation $App }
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
