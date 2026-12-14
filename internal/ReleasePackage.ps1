# Shared by New-ReleasePackage.ps1 and Publish-Release.ps1: an app's release settings, read from its
# .github/release.json, and the checks a release folder must pass before it is published. Dot-source
# Settings.ps1 and PackageSignature.ps1 first.

$ReleaseVersionPattern = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-preview\.[1-9]\d*)?$'
$ReleaseFields = @('SchemaVersion', 'AppId', 'MainExe', 'Publish', 'ReleaseRepository', 'PublicKey', 'Icon', 'PackTitle',
    'InstallLocation', 'VelopackFramework', 'VersionStyle', 'RequiredFiles')
$PublishFields = @('Project', 'Directory', 'Framework', 'Properties')

# Returns the Velopack channel of a release version: win-preview for X.Y.Z-preview.N, win-stable for X.Y.Z.
function Get-ReleaseChannel([string]$Version) {
    if ($Version -notmatch $ReleaseVersionPattern) { throw "Version must be X.Y.Z or X.Y.Z-preview.N, not '$Version'." }
    $Version.Contains('-preview.') ? 'win-preview' : 'win-stable'
}

# A settings path must stay inside the folder it is relative to.
function Assert-InsidePath([string]$Value, [string]$Name, [string]$Where) {
    if ([IO.Path]::IsPathRooted($Value) -or ($Value -split '[\\/]') -contains '..') {
        throw "${Where}: $Name must be a relative path without '..', not '$Value'."
    }
}

# Returns a list setting as strings, or an empty list when it is absent.
function Get-StringList([Collections.IDictionary]$Data, [string]$Name, [string]$Where) {
    if (-not $Data.Contains($Name)) { return , @() }
    $value = $Data[$Name]
    if ($value -isnot [Collections.IList]) { throw "${Where}: $Name must be a list of strings." }
    foreach ($item in $value) {
        if ($item -isnot [string] -or -not $item.Trim()) { throw "${Where}: $Name must hold only non-empty strings." }
    }
    , [string[]]@($value)
}

# Reads the release settings. Paths in them are relative to the repository root, the folder that holds
# .github, and come back absolute. Throws on anything missing, misspelled or out of range.
function Read-ReleaseConfig([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "No release settings at $Path. Run from the app repository's root folder, or pass -ConfigPath."
    }
    $data = Read-JsonFile $Path $ReleaseFields
    $root = Split-Path -Parent (Split-Path -Parent $Path)
    $where = $Path

    $appId = Get-Setting $data 'AppId' $where
    if (-not $appId) { throw "${where}: AppId is required." }
    if ($appId -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "${where}: AppId may hold only letters, digits, '.', '_' and '-'." }
    $mainExe = Get-Setting $data 'MainExe' $where
    if (-not $mainExe) { throw "${where}: MainExe is required." }
    if ($mainExe -notmatch '^[^\\/:*?"<>|]+\.exe$') { throw "${where}: MainExe must be the file name of an .exe at the package root." }
    $repository = Get-Setting $data 'ReleaseRepository' $where
    if (-not $repository) { throw "${where}: ReleaseRepository is required." }
    if ($repository -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$') { throw "${where}: ReleaseRepository must be owner/name." }

    $paths = @{}
    foreach ($name in 'PublicKey', 'Icon') {
        $value = Get-Setting $data $name $where
        if ($value) { Assert-InsidePath $value $name $where; $paths[$name] = [IO.Path]::GetFullPath($value, $root) }
        else { $paths[$name] = $null }
    }
    if ($paths.PublicKey -and -not (Test-Path -LiteralPath $paths.PublicKey -PathType Leaf)) { throw "${where}: PublicKey file not found: $($paths.PublicKey)" }

    $installLocation = (Get-Setting $data 'InstallLocation' $where) ?? 'PerUser'
    if ($installLocation -cnotin 'PerUser', 'PerMachine', 'Either') { throw "${where}: InstallLocation must be PerUser, PerMachine or Either." }
    $versionStyle = (Get-Setting $data 'VersionStyle' $where) ?? 'Version'
    if ($versionStyle -cnotin 'Version', 'PrefixSuffix') { throw "${where}: VersionStyle must be Version or PrefixSuffix." }
    $framework = Get-Setting $data 'VelopackFramework' $where
    if ($framework -and $framework -notmatch '^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$') { throw "${where}: VelopackFramework must be a comma-separated list of Velopack framework names." }
    $requiredFiles = Get-StringList $data 'RequiredFiles' $where
    foreach ($file in $requiredFiles) { Assert-InsidePath $file 'RequiredFiles' $where }

    if (-not $data.Contains('Publish') -or $data['Publish'] -isnot [Collections.IList] -or $data['Publish'].Count -eq 0) {
        throw "${where}: Publish must list at least one project to publish."
    }
    $publish = foreach ($entry in $data['Publish']) {
        $at = "$where Publish entry"
        if ($entry -isnot [Collections.IDictionary]) { throw "${at}: each entry must be an object." }
        Assert-KnownField $entry $PublishFields $at
        $project = Get-Setting $entry 'Project' $at
        if (-not $project) { throw "${at}: Project is required." }
        Assert-InsidePath $project 'Project' $at
        $directory = Get-Setting $entry 'Directory' $at
        if ($directory) { Assert-InsidePath $directory 'Directory' $at }
        $properties = Get-StringList $entry 'Properties' $at
        foreach ($property in $properties) {
            if ($property -notmatch '^([A-Za-z_][A-Za-z0-9_.-]*)=') { throw "${at}: each of Properties must be Name=Value, not '$property'." }
            # The release version is set from -Version, so a property cannot pin another one.
            if ($Matches[1] -in 'Version', 'VersionPrefix', 'VersionSuffix', 'PackageVersion') { throw "${at}: Properties must not set $($Matches[1]); it comes from -Version." }
        }
        [pscustomobject]@{
            Project    = [IO.Path]::GetFullPath($project, $root)
            Directory  = $directory
            Framework  = Get-Setting $entry 'Framework' $at
            Properties = $properties
        }
    }

    [pscustomobject]@{
        Root              = $root
        AppId             = $appId
        MainExe           = $mainExe
        ReleaseRepository = $repository
        PublicKey         = $paths.PublicKey
        Icon              = $paths.Icon
        PackTitle         = Get-Setting $data 'PackTitle' $where
        InstallLocation   = $installLocation
        VelopackFramework = $framework
        VersionStyle      = $versionStyle
        RequiredFiles     = $requiredFiles
        Publish           = @($publish)
    }
}

# Throws unless AssetsDirectory holds one complete release of AppId at Version: the three installers, the
# feed and its one full package, the notes, and a SHA256SUMS that lists every other file with its hash. With
# PublicKeyPath, each full package must also carry a publisher signature from that key.
function Assert-ReleaseAssets([string]$AssetsDirectory, [string]$AppId, [string]$Version, [string]$PublicKeyPath) {
    $channel = Get-ReleaseChannel $Version
    if (-not (Test-Path -LiteralPath $AssetsDirectory -PathType Container)) { throw "No release folder at $AssetsDirectory." }
    $files = @(Get-ChildItem -LiteralPath $AssetsDirectory -File)
    $names = @($files | ForEach-Object Name)
    foreach ($name in "$AppId-$Version-$channel-Portable.zip", "$AppId-$Version-$channel-Setup.exe", "$AppId-$Version-$channel.msi",
        "releases.$channel.json", 'SHA256SUMS', 'RELEASE-NOTES.md') {
        if ($names -notcontains $name) { throw "Missing release asset: $name" }
    }
    $listed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in Get-Content -LiteralPath (Join-Path $AssetsDirectory 'SHA256SUMS')) {
        if ($line -notmatch '^([a-fA-F0-9]{64})  ([^/\\]+)$') { throw "Invalid SHA256SUMS line: $line" }
        $hash = $Matches[1]; $name = $Matches[2]
        if ($name -in '.', '..', 'SHA256SUMS' -or -not $listed.Add($name)) { throw "Duplicate or invalid SHA256SUMS entry: $name" }
        $path = Join-Path $AssetsDirectory $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "SHA256SUMS lists a missing file: $name" }
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $hash) { throw "Hash mismatch: $name" }
    }
    $unlisted = @($names | Where-Object { $_ -ne 'SHA256SUMS' -and -not $listed.Contains($_) })
    if ($unlisted) { throw "SHA256SUMS does not list $($unlisted -join ', ')." }
    $feed = Get-Content -LiteralPath (Join-Path $AssetsDirectory "releases.$channel.json") -Raw | ConvertFrom-Json
    $assets = @($feed.Assets)
    if (@($assets | Where-Object Type -eq 'Full').Count -ne 1) { throw "releases.$channel.json must list exactly one full package." }
    foreach ($asset in $assets) {
        if ($asset.PackageId -ne $AppId -or $asset.Version -ne $Version) { throw "Feed identity/version mismatch: $($asset.PackageId) $($asset.Version)." }
        if ("$($asset.FileName)" -match '[/\\]' -or -not $listed.Contains("$($asset.FileName)")) { throw "Feed names a file that is not in the release: $($asset.FileName)" }
        $file = Get-Item -LiteralPath (Join-Path $AssetsDirectory $asset.FileName)
        if ($file.Length -ne $asset.Size -or (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ne $asset.SHA256) { throw "Feed package content mismatch: $($asset.FileName)" }
    }
    if ($PublicKeyPath) { Assert-PackageSignatures $AssetsDirectory $AppId $channel ([IO.File]::ReadAllText($PublicKeyPath)) }
}
