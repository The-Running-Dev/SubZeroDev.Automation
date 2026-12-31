#requires -Version 7.6
<#
.SYNOPSIS
Publishes the release folder New-ReleasePackage.ps1 made as a GitHub release of the app's release repository.

.DESCRIPTION
Run from the app repository's root folder with GH_TOKEN allowed to write the release repository's contents.
The script checks the folder first (installers, feed, SHA256SUMS and, when .github/release.json names a
PublicKey, every package's publisher signature), refuses a release that already exists, uploads everything to
a draft, compares each uploaded asset's content with the local file and only then publishes the draft. A
failure after the draft exists leaves it a draft to inspect.

.EXAMPLE
pwsh -NoProfile -File ../SubZeroDev.Automation/Publish-Release.ps1 -Version 1.2.0 -AssetsDirectory artifacts/release/assets
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$AssetsDirectory,
    # Defaults to ReleaseRepository in the release settings, and must match it.
    [string]$Repository,
    # The release settings; defaults to .github/release.json in the current folder.
    [string]$ConfigPath,
    # Check the release folder and stop before calling GitHub.
    [switch]$ValidateOnly,
    # The commit the packages were built at. When given, the release tag must already exist there: it is
    # checked before the draft is made and again before the draft is published, and never made here.
    [ValidatePattern('^[0-9a-f]{40}$')][string]$ExpectedCommit
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'internal' 'Settings.ps1')
. (Join-Path $PSScriptRoot 'internal' 'PackageSignature.ps1')
. (Join-Path $PSScriptRoot 'internal' 'ReleasePackage.ps1')

$configFile = $ConfigPath ? [IO.Path]::GetFullPath($ConfigPath, $PWD.Path) : (Join-Path $PWD.Path '.github' 'release.json')
$config = Read-ReleaseConfig $configFile
if ($Repository -and $Repository -ne $config.ReleaseRepository) {
    throw "Refusing to publish $($config.AppId) to $Repository; its release repository is $($config.ReleaseRepository)."
}
$Repository = $config.ReleaseRepository
$channel = Get-ReleaseChannel $Version
$tag = "v$Version"
$AssetsDirectory = [IO.Path]::GetFullPath($AssetsDirectory, $PWD.Path)
if (-not $config.PublicKey) { Write-Warning "$configFile names no PublicKey; package signatures were not checked." }
Assert-ReleaseAssets $AssetsDirectory $config.AppId $Version $config.PublicKey
Write-Output "Release assets verified: $($config.AppId) $Version ($channel)."
if ($ValidateOnly) { return }

function Assert-TagAtCommit([string]$State) {
    $reference = gh api "repos/$Repository/git/ref/tags/$tag"
    if ($LASTEXITCODE) { throw "Could not read tag $tag on $Repository. $State" }
    $target = ($reference | ConvertFrom-Json).object
    # An annotated tag points at a tag object, which points at the commit.
    if ($target.type -eq 'tag') {
        $annotated = gh api "repos/$Repository/git/tags/$($target.sha)"
        if ($LASTEXITCODE) { throw "Could not read tag $tag on $Repository. $State" }
        $target = ($annotated | ConvertFrom-Json).object
    }
    if ($target.type -ne 'commit' -or $target.sha -ne $ExpectedCommit) { throw "Tag $tag is at $($target.sha), not at $ExpectedCommit. $State" }
}
if ($ExpectedCommit) { Assert-TagAtCommit 'Nothing was created.' }

# Refuse to replace an existing release, including an incomplete draft; inspect it manually.
# Only a definite "not found" allows creation; auth, network and rate-limit failures stop here.
$existing = gh release view $tag --repo $Repository 2>&1
if ($LASTEXITCODE -eq 0) { throw "Release $tag already exists on $Repository." }
if ("$existing" -notmatch 'release not found') { throw "Could not confirm that $tag is absent from ${Repository}: $existing" }
$argsList = @('release', 'create', $tag, '--repo', $Repository, '--draft', '--title', $tag, '--notes-file', (Join-Path $AssetsDirectory 'RELEASE-NOTES.md'))
if ($channel -eq 'win-preview') { $argsList += '--prerelease' }
if ($ExpectedCommit) { $argsList += '--verify-tag' }
gh @argsList
if ($LASTEXITCODE) { throw 'Could not create the draft release.' }
$files = @(Get-ChildItem -LiteralPath $AssetsDirectory -File)
gh release upload $tag --repo $Repository @($files.FullName)
if ($LASTEXITCODE) { throw 'Upload failed; the release remains a draft.' }
# Compare remote content, not just names and sizes. Drafts are only reachable by release ID.
$id = gh release view $tag --repo $Repository --json databaseId --jq .databaseId
if ($LASTEXITCODE -or -not $id) { throw 'Could not read the draft release. The release remains a draft.' }
$remote = gh api "repos/$Repository/releases/$id" | ConvertFrom-Json
if ($LASTEXITCODE) { throw 'Could not read the uploaded assets. The release remains a draft.' }
$verify = Join-Path ([IO.Path]::GetTempPath()) "release-verify-$([Guid]::NewGuid().ToString('N'))"
try {
    foreach ($file in $files) {
        $asset = @($remote.assets | Where-Object name -eq $file.Name)
        if ($asset.Count -ne 1 -or $asset[0].size -ne $file.Length) { throw "Uploaded asset mismatch: $($file.Name). The release remains a draft." }
        $expected = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $digest = $asset[0].PSObject.Properties['digest']
        if ($digest -and $digest.Value) { $actual = "$($digest.Value)" }
        else {
            # Older API responses omit digests; hash the downloaded asset instead.
            gh release download $tag --repo $Repository --pattern $file.Name --dir $verify --clobber
            if ($LASTEXITCODE) { throw "Could not download $($file.Name) for verification. The release remains a draft." }
            $actual = 'sha256:' + (Get-FileHash -LiteralPath (Join-Path $verify $file.Name) -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        if ($actual -ne "sha256:$expected") { throw "Uploaded asset content mismatch: $($file.Name). The release remains a draft." }
    }
}
finally {
    if (Test-Path -LiteralPath $verify) {
        $resolved = [IO.Path]::GetFullPath($verify)
        if (-not $resolved.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected verification path.' }
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
if ($ExpectedCommit) { Assert-TagAtCommit 'The release remains a draft.' }
gh release edit $tag --repo $Repository --draft=false
if ($LASTEXITCODE) { throw 'Publishing failed; inspect the draft.' }
Write-Output "Published $tag on $Repository."
