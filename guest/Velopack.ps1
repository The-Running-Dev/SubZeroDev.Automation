#requires -Version 5.1
# Velopack install and package reads for the ApplyUpdate action. Windows PowerShell 5.1 and PowerShell 7 both load this file.

function Read-NuspecIdentity([xml]$nuspec, [string]$source) {
    $metadata = $nuspec.DocumentElement.SelectSingleNode("*[local-name()='metadata']")
    $id = if ($metadata) { $metadata.SelectSingleNode("*[local-name()='id']") }
    $version = if ($metadata) { $metadata.SelectSingleNode("*[local-name()='version']") }
    if (-not $id -or -not $version -or -not $id.InnerText.Trim() -or -not $version.InnerText.Trim()) {
        throw "$source has no package id and version."
    }
    [pscustomobject]@{ Id = $id.InnerText.Trim(); Version = $version.InnerText.Trim() }
}

function Get-NupkgIdentity([string]$Path) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $entries = @($zip.Entries | Where-Object { $_.FullName -notmatch '[\\/]' -and $_.Name -like '*.nuspec' })
        if ($entries.Count -ne 1) { throw "Package '$Path' must hold exactly one top-level .nuspec, found $($entries.Count)." }
        $reader = [IO.StreamReader]::new($entries[0].Open())
        try { [xml]$nuspec = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $zip.Dispose() }
    Read-NuspecIdentity $nuspec "Package '$Path'"
}

function Get-VelopackInstall([string]$InstallRoot) {
    $path = Join-Path $InstallRoot 'current\sq.version'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "No Velopack install was found at '$InstallRoot'." }
    [xml]$nuspec = Get-Content -LiteralPath $path -Raw
    Read-NuspecIdentity $nuspec "'$path'"
}

function Get-PreservedFileHash([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($Path)
    try { [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
    finally { $stream.Dispose(); $sha.Dispose() }
}

function Invoke-VelopackApply([string]$InstallRoot, [string]$Package, [string]$LogPath) {
    $line = '--silent --log "{0}" apply --norestart --package "{1}"' -f $LogPath, $Package
    $process = Start-Process -FilePath (Join-Path $InstallRoot 'Update.exe') -ArgumentList $line -PassThru
    $process.WaitForExit()
    $process.ExitCode
}

# Checks the package against the install, records the pre-update state in $Observations, applies the package and returns Update.exe's exit code.
function Invoke-ApplyUpdate($Step, [string]$PackagePath, [string]$LogPath, [Collections.IDictionary]$Observations) {
    $installRoot = [Environment]::ExpandEnvironmentVariables($Step.InstallRoot)
    $before = Get-VelopackInstall $installRoot
    $package = Get-NupkgIdentity $PackagePath
    $preserved = @(foreach ($file in @($Step.PreservedFiles | Where-Object { $_ })) {
        $path = [Environment]::ExpandEnvironmentVariables($file)
        [pscustomobject]@{ Path = $path; Before = Get-PreservedFileHash $path; After = $null }
    })
    $Observations.InstallRoot = $installRoot; $Observations.Id = $before.Id
    $Observations.Before = $before.Version; $Observations.After = $null
    $Observations.Package = $package.Version; $Observations.ExpectedVersion = $Step.ExpectedVersion
    $Observations.Preserved = $preserved
    if ($package.Id -ne $before.Id) { throw "Package id '$($package.Id)' does not match the installed id '$($before.Id)'." }
    if ($package.Version -ne $Step.ExpectedVersion) { throw "Package version $($package.Version) is not the expected $($Step.ExpectedVersion)." }
    if ($before.Version -eq $Step.ExpectedVersion) { throw "Version $($before.Version) is already installed before the update." }
    $missing = @($preserved | Where-Object { -not $_.Before })
    if ($missing.Count) { throw "Preserved file '$($missing[0].Path)' is missing before the update." }
    $exitCode = Invoke-VelopackApply $installRoot $PackagePath $LogPath
    # A failed apply can leave no readable version; the caller's exit code check reports that failure first.
    $Observations.After = try { (Get-VelopackInstall $installRoot).Version } catch { $null }
    foreach ($entry in $preserved) { $entry.After = Get-PreservedFileHash $entry.Path }
    $exitCode
}

# Returns why the applied update is wrong, or nothing when the new version is current and every preserved file is unchanged.
function Get-ApplyUpdateFailure($Step, [Collections.IDictionary]$Observations) {
    if ($Observations.After -ne $Step.ExpectedVersion) {
        return "Expected version $($Step.ExpectedVersion) after the update, found '$($Observations.After)'."
    }
    $changed = @($Observations.Preserved | Where-Object { $_.After -ne $_.Before })
    if ($changed.Count) { return "Preserved file '$($changed[0].Path)' changed or disappeared during the update." }
}
