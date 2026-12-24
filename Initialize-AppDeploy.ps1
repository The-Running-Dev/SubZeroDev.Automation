#requires -Version 7.6
<#
.SYNOPSIS
Does an app repository's one-time deployment setup in one command: the `infrastructure` environment's secrets,
the GitHub Apps its release workflow uses, and their installation on it. Safe to re-run.

.DESCRIPTION
Reads the repository's default branch on GitHub, so no checkout is needed, and runs only what it asks for:

- .github/workflows/settings.yml: Initialize-SettingsDeploy.ps1 sets the settings deploy's secrets.
- .github/release-keys.json with an "Apps" list: each App is installed on the list's repositories, then
  Initialize-ReleaseApp.ps1 stores its credentials. It also creates an App that does not exist yet and whose
  entry has "Permissions".

GitHub lets only some kinds of token add a repository to an App installation. When gh's sign-in is not one of
them, the script opens the installation's page and waits for you to add the repository there.

Signing and deploy keys ("Keys" in the list) write public files into the repository, so they are not set up
here: run Initialize-ReleaseKey.ps1 from a checkout.

Run it signed in with `gh auth login` as an admin of the repository and of its organization.

.EXAMPLE
./Initialize-AppDeploy.ps1 -Repository AbsoluteZeroDev/SubZeroDev.ProjectAir
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    # The app repository, as owner/name.
    [Parameter(Mandatory)][ValidatePattern('^[^/\s]+/[^/\s]+$')][string]$Repository,
    # Prints the pages to visit without opening them.
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

$defaultsPath = Join-Path $PSScriptRoot 'release-keys.defaults.json'
. (Join-Path $PSScriptRoot 'internal' 'Settings.ps1')
. (Join-Path $PSScriptRoot 'internal' 'ReleaseKeys.ps1')

# The file's text on the default branch, or $null when the repository does not have it.
function Read-RepositoryFile([string]$Path) {
    $answer = @(gh api "repos/$Repository/contents/$Path" --jq '.content' 2>&1)
    if ($LASTEXITCODE -ne 0) {
        if ("$answer" -match 'HTTP 404') { return $null }
        throw "Could not read $Path of ${Repository}: $answer"
    }
    [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(("$answer" -replace '\s', '')))
}

# Sends you to a GitHub page for a step only the browser can do, and waits when someone is there to do it.
function Wait-ManualStep([string]$Message, [string]$Url) {
    Write-Host "$Message`n  $Url"
    if ($NoBrowser) { return }
    try {
        Start-Process $Url
        $null = Read-Host 'Press Enter when it is done (or already was)'
    }
    catch { Write-Warning 'No browser or prompt here; do that step, then run this again.' }
}

function Add-AppInstallation($App) {
    $slug = $App.AppSlug
    if ($App.Permissions.Count) {
        gh api "apps/$slug" --silent *> $null
        # Not there yet, or private: Initialize-ReleaseApp.ps1 creates it if need be and has it installed.
        if ($LASTEXITCODE -ne 0) { return }
    }
    foreach ($target in $App.Repositories) {
        if (-not $PSCmdlet.ShouldProcess($target, "Install the GitHub App $slug")) { continue }
        $lines = @(gh api "orgs/$($App.Owner)/installations" --paginate --jq ".installations[] | select(.app_slug == `"$slug`") | `"\(.id) \(.repository_selection)`"" 2> $null)
        $found = $LASTEXITCODE -eq 0 ? (@($lines | Where-Object { "$_".Trim() }) | Select-Object -First 1) : $null
        if (-not $found) {
            Wait-ManualStep "Install $slug on $($App.Owner) and select $target." "https://github.com/apps/$slug/installations/new"
            continue
        }
        $installationId, $selection = "$found".Trim() -split '\s+'
        if ($selection -eq 'all') { Write-Host "$slug is installed on every repository of $($App.Owner)"; continue }
        $id = gh api "repos/$target" --jq '.id'
        if ($LASTEXITCODE -ne 0) { throw "Could not read $target." }
        gh api -X PUT "user/installations/$installationId/repositories/$id" --silent *> $null
        if ($LASTEXITCODE -eq 0) { Write-Host "$slug is installed on $target"; continue }
        Wait-ManualStep "Add $target under Repository access for $slug." "https://github.com/organizations/$($App.Owner)/settings/installations/$installationId"
    }
}

gh auth status *> $null
if ($LASTEXITCODE -ne 0) { throw 'Run gh auth login first.' }
gh api "repos/$Repository" --silent *> $null
if ($LASTEXITCODE -ne 0) { throw "Cannot read $Repository. Check the name and your gh sign-in." }

$settingsWorkflow = Read-RepositoryFile '.github/workflows/settings.yml'
$keyList = Read-RepositoryFile '.github/release-keys.json'
if ($null -eq $settingsWorkflow -and $null -eq $keyList) {
    throw "$Repository has neither .github/workflows/settings.yml nor .github/release-keys.json on its default branch. Merge them first."
}

if ($null -ne $settingsWorkflow) {
    Write-Host "== Settings deploy secrets"
    & (Join-Path $PSScriptRoot 'Initialize-SettingsDeploy.ps1') -Repository $Repository -WhatIf:$WhatIfPreference
}

if ($null -ne $keyList) {
    Write-Host "== Release Apps"
    $scratch = Join-Path ([IO.Path]::GetTempPath()) "app-deploy-$([guid]::NewGuid().ToString('N'))"
    $configFile = Join-Path $scratch '.github' 'release-keys.json'
    try {
        $null = New-Item -ItemType Directory -Force (Split-Path $configFile) -WhatIf:$false
        Set-Content -LiteralPath $configFile -Value $keyList -WhatIf:$false
        $defaultBackup = $null
        if (Test-Path -LiteralPath $defaultsPath) {
            $defaults = Read-JsonFile $defaultsPath @('SchemaVersion', 'BackupDirectory')
            $defaultBackup = Get-Setting $defaults 'BackupDirectory' $defaultsPath
            if ($defaultBackup -and $defaultBackup -ne 'SKIP') { $defaultBackup = Resolve-SettingPath $defaultBackup $PSScriptRoot }
        }
        $list = Read-KeyList $configFile $defaultBackup
        if ($list.Repository -ne $Repository) { throw "The key list of $Repository names $($list.Repository)." }
        if ($list.Keys) { Write-Warning "$Repository also lists signing or deploy keys. Run Initialize-ReleaseKey.ps1 from a checkout for those." }
        if ($list.Apps) {
            foreach ($app in $list.Apps) { Add-AppInstallation $app }
            if ($PSCmdlet.ShouldProcess($Repository, "Store the release Apps' credentials")) {
                & (Join-Path $PSScriptRoot 'Initialize-ReleaseApp.ps1') -ConfigPath $configFile -NoBrowser:$NoBrowser
            }
        }
    }
    finally { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue -WhatIf:$false }
}

Write-Host "Done: $Repository"
