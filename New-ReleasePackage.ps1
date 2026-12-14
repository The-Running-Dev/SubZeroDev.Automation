#requires -Version 7.6
<#
.SYNOPSIS
Publishes an app, packs it with Velopack and checks the release folder that Publish-Release.ps1 uploads.

.DESCRIPTION
Run from the app repository's root folder. The app's .github/release.json names its id, main executable,
the projects to publish and the package options; see docs/release-packages.md.

The script publishes each project self-contained for win-x64, packs the folder with the vpk pinned in the
app's tool manifest (Portable zip, Setup.exe, MSI and the update feed), puts the version in the installer
names, adds the release notes, signs each full package with the publisher key in UPDATER_PACKAGE_SIGNING_KEY,
writes SHA256SUMS and checks the whole folder. Authenticode signing is vpk's own and optional: set
VELOPACK_AZURE_SIGN_FILE, VELOPACK_SIGN_TEMPLATE or VELOPACK_SIGN_PARAMS. Secret values are never logged.

.EXAMPLE
pwsh -NoProfile -File ../SubZeroDev.Automation/New-ReleasePackage.ps1 -Version 1.2.0 -ReleaseNotes docs/release-notes/v1.2.0.md -OutputDirectory artifacts/release
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$ReleaseNotes,
    # A new folder: the publish goes to application\ and the release to assets\ under it.
    [Parameter(Mandatory)][string]$OutputDirectory,
    # The release settings; defaults to .github/release.json in the current folder.
    [string]$ConfigPath,
    [string]$PublishDirectory,
    # A NuGet.config for the publish's restore, such as one with a private feed's credentials.
    [string]$NuGetConfig,
    # Pack an existing -PublishDirectory without publishing.
    [switch]$SkipPublish
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'internal' 'Settings.ps1')
. (Join-Path $PSScriptRoot 'internal' 'PackageSignature.ps1')
. (Join-Path $PSScriptRoot 'internal' 'ReleasePackage.ps1')

# Every check runs before anything is written.
$configFile = $ConfigPath ? [IO.Path]::GetFullPath($ConfigPath, $PWD.Path) : (Join-Path $PWD.Path '.github' 'release.json')
$config = Read-ReleaseConfig $configFile
$channel = Get-ReleaseChannel $Version
$ReleaseNotes = [IO.Path]::GetFullPath($ReleaseNotes, $PWD.Path)
if (-not (Test-Path -LiteralPath $ReleaseNotes -PathType Leaf)) { throw "Release notes not found: $ReleaseNotes" }
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory, $PWD.Path)
if (Test-Path -LiteralPath $OutputDirectory) { throw "Use a new, empty output directory: $OutputDirectory" }
$PublishDirectory = $PublishDirectory ? [IO.Path]::GetFullPath($PublishDirectory, $PWD.Path) : (Join-Path $OutputDirectory 'application')
if ($SkipPublish -and -not (Test-Path -LiteralPath $PublishDirectory -PathType Container)) { throw "-SkipPublish needs an existing -PublishDirectory: $PublishDirectory" }
if ($NuGetConfig) {
    $NuGetConfig = [IO.Path]::GetFullPath($NuGetConfig, $PWD.Path)
    if (-not (Test-Path -LiteralPath $NuGetConfig -PathType Leaf)) { throw "NuGet config not found: $NuGetConfig" }
}
if ($config.Icon -and -not (Test-Path -LiteralPath $config.Icon -PathType Leaf)) { throw "Icon not found: $($config.Icon)" }
foreach ($entry in $config.Publish) {
    if (-not $SkipPublish -and -not (Test-Path -LiteralPath $entry.Project -PathType Leaf)) { throw "Project not found: $($entry.Project)" }
}
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null

if (-not $SkipPublish) {
    [string[]]$common = @('-c', 'Release', '-r', 'win-x64', '--self-contained', 'true', '-p:PublishSingleFile=false')
    if ($config.VersionStyle -eq 'PrefixSuffix') {
        # The app splits Version into VersionPrefix and VersionSuffix; pass both so the displayed version (the
        # prefix) and the package version stay in step.
        $prefix, $suffix = $Version -split '-', 2
        $common += @("-p:VersionPrefix=$prefix", "-p:VersionSuffix=$suffix")
    }
    else { $common += "-p:Version=$Version" }
    if ($NuGetConfig) { $common += "-p:RestoreConfigFile=$NuGetConfig" }
    # Projects publish in order, so a later one (a launcher, say) can add to an earlier one's folder.
    foreach ($entry in $config.Publish) {
        $destination = $entry.Directory ? (Join-Path $PublishDirectory $entry.Directory) : $PublishDirectory
        [string[]]$arguments = @('publish', $entry.Project) + $common
        if ($entry.Framework) { $arguments += @('-f', $entry.Framework) }
        $arguments += @($entry.Properties | ForEach-Object { "-p:$_" })
        $arguments += @('-o', $destination)
        & dotnet @arguments
        if ($LASTEXITCODE) { throw "Publish failed: $($entry.Project)" }
    }
}
# An installed app needs these to start; vpk would pack the folder without them.
foreach ($relative in @($config.MainExe) + $config.RequiredFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $PublishDirectory $relative))) { throw "The published application is missing $relative." }
}

$assets = Join-Path $OutputDirectory 'assets'
$arguments = @('tool', 'run', 'vpk', '--', 'pack', '--packId', $config.AppId, '--packVersion', $Version,
    '--packDir', $PublishDirectory, '--mainExe', $config.MainExe, '--runtime', 'win-x64', '--channel', $channel,
    '--outputDir', $assets, '--releaseNotes', $ReleaseNotes, '--packAuthors', 'SubZeroDev')
if ($config.PackTitle) { $arguments += @('--packTitle', $config.PackTitle) }
if ($config.VelopackFramework) { $arguments += @('--framework', $config.VelopackFramework) }
# A quiet MSI install goes per user unless ALLUSERS=1 asks for Program Files; with Either, the full UI asks.
$arguments += @('--msi', '--instLocation', $config.InstallLocation)
if ($config.Icon) { $arguments += @('--icon', $config.Icon) }
# Optional Authenticode signing is performed by vpk for binaries and installers. It is separate from the
# updater's publisher signatures below. Prefer a mechanism that keeps secrets off the command line: Azure
# Trusted Signing reads a metadata file and authenticates through the environment, and a custom command
# receives only a template.
if ($env:VELOPACK_AZURE_SIGN_FILE) { $arguments += @('--azureTrustedSignFile', [IO.Path]::GetFullPath($env:VELOPACK_AZURE_SIGN_FILE, $PWD.Path)) }
elseif ($env:VELOPACK_SIGN_TEMPLATE) { $arguments += @('--signTemplate', $env:VELOPACK_SIGN_TEMPLATE) }
elseif ($env:VELOPACK_SIGN_PARAMS) {
    Write-Warning 'VELOPACK_SIGN_PARAMS puts signing arguments, possibly including a certificate password, on the signtool command line where other local processes can read them. Prefer VELOPACK_AZURE_SIGN_FILE or VELOPACK_SIGN_TEMPLATE.'
    $arguments += @('--signParams', $env:VELOPACK_SIGN_PARAMS)
}
# The pinned vpk lives in the app repository's tool manifest, which dotnet finds from the current folder.
Push-Location $config.Root
try {
    dotnet tool restore
    if ($LASTEXITCODE) { throw 'Pinned vpk restore failed.' }
    & dotnet @arguments
    if ($LASTEXITCODE) { throw 'Velopack packaging failed.' }
}
finally { Pop-Location }

# vpk names the nupkg with the version but the three installers without it, so a downloaded file does not say
# which build it is. Insert the version, and keep vpk's own manifest of the file names in step. The feed
# (releases.<channel>.json, RELEASES-<channel>) only references the nupkg, which is not renamed.
$assetsManifest = Join-Path $assets "assets.$channel.json"
foreach ($file in @(Get-ChildItem -LiteralPath $assets -File | Where-Object Name -match "^$([regex]::Escape($config.AppId))-$channel(-Portable\.zip|-Setup\.exe|\.msi)$")) {
    $versioned = $file.Name.Replace("$($config.AppId)-$channel", "$($config.AppId)-$Version-$channel")
    Rename-Item -LiteralPath $file.FullName -NewName $versioned
    if (Test-Path -LiteralPath $assetsManifest) {
        [IO.File]::WriteAllText($assetsManifest, [IO.File]::ReadAllText($assetsManifest).Replace($file.Name, $versioned))
    }
}
Copy-Item -LiteralPath $ReleaseNotes -Destination (Join-Path $assets 'RELEASE-NOTES.md')

# Publisher signatures let clients with a pinned PackageSigningKey reject packages from anyone else who can
# write releases. The private key is PEM text and is never logged.
$signed = $false
if ($env:UPDATER_PACKAGE_SIGNING_KEY) {
    New-PackageSignatures $assets $config.AppId $channel $env:UPDATER_PACKAGE_SIGNING_KEY
    $signed = $true
}
else { Write-Warning 'UPDATER_PACKAGE_SIGNING_KEY is not set; clients that pin a package signing key will reject this release.' }
$hashes = Get-ChildItem -LiteralPath $assets -File | Where-Object Name -ne 'SHA256SUMS' | Sort-Object Name |
    ForEach-Object { '{0}  {1}' -f (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant(), $_.Name }
[IO.File]::WriteAllLines((Join-Path $assets 'SHA256SUMS'), [string[]]@($hashes))
# A signature from a key other than the one the app embeds would be rejected by every installed client.
Assert-ReleaseAssets $assets $config.AppId $Version ($signed ? $config.PublicKey : $null)
Write-Output "Validated $($config.AppId) $Version ($channel): $assets"
