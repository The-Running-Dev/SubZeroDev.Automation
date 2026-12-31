#requires -Version 7.6
# Checks New-ReleasePackage.ps1, Publish-Release.ps1 and the package signatures against a fake dotnet and gh
# on PATH. The apps, their publish output and the release repository live in a scratch folder under the temp
# directory; nothing is built or reaches GitHub.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
$automation = New-Item -ItemType Directory -Path (Join-Path $scratch 'automation')
foreach ($file in 'New-ReleasePackage.ps1', 'Publish-Release.ps1') { Copy-Item -LiteralPath (Join-Path $root $file) -Destination $automation }
$null = New-Item -ItemType Directory -Path (Join-Path $automation 'internal')
foreach ($helper in 'Settings.ps1', 'PackageSignature.ps1', 'ReleasePackage.ps1') { Copy-Item -LiteralPath (Join-Path $root 'internal' $helper) -Destination (Join-Path $automation 'internal') }
# Runs a script and prints a failure's message on one line, where error formatting would wrap it.
$runner = Join-Path $scratch 'runner.ps1'
Set-Content -LiteralPath $runner -Value @'
try { & $env:RELEASE_SCRIPT @args; exit 0 }
catch { [Console]::Out.WriteLine("ERROR: $($_.Exception.Message)"); exit 1 }
'@
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')
# A dotnet that appends each call to dotnet.txt under STUB_LOG. publish writes <project>.exe and app.pri to
# -o, or fails when publish-fail exists. tool restore records its folder in restore-folder.txt. vpk pack
# writes what vpk writes: the three unversioned installers, the full package, its feed (with the PackageId in
# feed-id, when that exists), RELEASES-<channel> and assets.<channel>.json.
Set-Content -LiteralPath (Join-Path $stubs 'dotnet.ps1') -Value @'
$log = $env:STUB_LOG
$a = @($args)
Add-Content -LiteralPath (Join-Path $log 'dotnet.txt') -Value ($a -join ' ')
function Get-Value([string]$Name) { $a[[array]::IndexOf($a, $Name) + 1] }
if ($a[0] -eq 'publish') {
    if (Test-Path -LiteralPath (Join-Path $log 'publish-fail')) { exit 1 }
    $out = Get-Value '-o'
    $null = New-Item -ItemType Directory -Force -Path $out
    Set-Content -LiteralPath (Join-Path $out ([IO.Path]::GetFileNameWithoutExtension($a[1]) + '.exe')) -Value 'exe'
    Set-Content -LiteralPath (Join-Path $out 'app.pri') -Value 'pri'
    exit 0
}
if ($a[0] -eq 'tool' -and $a[1] -eq 'restore') { Set-Content -LiteralPath (Join-Path $log 'restore-folder.txt') -Value $PWD.Path; exit 0 }
if ($a[0] -eq 'tool' -and $a[1] -eq 'run') {
    $id = Get-Value '--packId'; $version = Get-Value '--packVersion'; $channel = Get-Value '--channel'; $out = Get-Value '--outputDir'
    $null = New-Item -ItemType Directory -Force -Path $out
    $installers = @("$id-$channel-Portable.zip", "$id-$channel-Setup.exe", "$id-$channel.msi")
    foreach ($name in $installers) { Set-Content -LiteralPath (Join-Path $out $name) -Value $name }
    $package = Join-Path $out "$id-$version-full.nupkg"
    Set-Content -LiteralPath $package -Value "package $id $version"
    $feedFile = Join-Path $log 'feed-id'
    $feedId = (Test-Path -LiteralPath $feedFile) ? (Get-Content -LiteralPath $feedFile) : $id
    $asset = [ordered]@{ PackageId = $feedId; Version = $version; Type = 'Full'; FileName = (Split-Path -Leaf $package); SHA256 = (Get-FileHash -LiteralPath $package).Hash; Size = (Get-Item -LiteralPath $package).Length }
    ConvertTo-Json -Depth 5 -InputObject @{ Assets = @($asset) } | Set-Content -LiteralPath (Join-Path $out "releases.$channel.json")
    Set-Content -LiteralPath (Join-Path $out "RELEASES-$channel") -Value "0 $(Split-Path -Leaf $package) 1"
    ConvertTo-Json -InputObject @{ Files = $installers } | Set-Content -LiteralPath (Join-Path $out "assets.$channel.json")
    exit 0
}
exit 1
'@
# A gh that appends each call to gh.txt under STUB_LOG and keeps the release's uploads in uploaded\. release
# view fails with "release not found" unless release-exists (found) or view-error (another failure) exists.
# The release API reports each upload's digest; no-digest leaves them out and bad-digest corrupts them.
# The tag API answers with the commit in the tag file, through a tag object when annotated-tag exists, and
# fails without the file. Once the files are uploaded, the commit in tag-after replaces it (empty: deleted).
Set-Content -LiteralPath (Join-Path $stubs 'gh.ps1') -Value @'
$log = $env:STUB_LOG
$a = @($args)
Add-Content -LiteralPath (Join-Path $log 'gh.txt') -Value ($a -join ' ')
$uploaded = Join-Path $log 'uploaded'
if ($a[0] -eq 'release' -and $a[1] -eq 'view') {
    if ($a -contains '--json') { '77'; exit 0 }
    if (Test-Path -LiteralPath (Join-Path $log 'release-exists')) { exit 0 }
    # A script stub runs inside the caller, so its "stderr" is plain output that 2>&1 captures.
    if (Test-Path -LiteralPath (Join-Path $log 'view-error')) { 'HTTP 401: Bad credentials'; exit 1 }
    'release not found'; exit 1
}
if ($a[0] -eq 'release' -and $a[1] -in 'create', 'edit') { exit 0 }
if ($a[0] -eq 'release' -and $a[1] -eq 'upload') {
    $null = New-Item -ItemType Directory -Force -Path $uploaded
    foreach ($path in $a[5..($a.Count - 1)]) { Copy-Item -LiteralPath $path -Destination $uploaded }
    exit 0
}
if ($a[0] -eq 'api' -and $a[1] -like 'repos/*/git/*') {
    $file = Join-Path $log 'tag'
    $after = Join-Path $log 'tag-after'
    if ((Test-Path -LiteralPath $uploaded) -and (Test-Path -LiteralPath $after)) { $file = $after }
    $commit = (Test-Path -LiteralPath $file) ? "$(Get-Content -LiteralPath $file)".Trim() : ''
    if (-not $commit) { 'gh: Not Found (HTTP 404)'; exit 1 }
    $type = 'commit'
    if ($a[1] -like 'repos/*/git/ref/tags/*' -and (Test-Path -LiteralPath (Join-Path $log 'annotated-tag'))) { $type = 'tag' }
    ConvertTo-Json -InputObject @{ object = @{ type = $type; sha = $(($type -eq 'tag') ? ('f' * 40) : $commit) } }
    exit 0
}
if ($a[0] -eq 'api' -and $a[1] -like 'repos/*/releases/77') {
    $assets = foreach ($file in Get-ChildItem -LiteralPath $uploaded -File) {
        $entry = [ordered]@{ name = $file.Name; size = $file.Length }
        if (-not (Test-Path -LiteralPath (Join-Path $log 'no-digest'))) {
            $hash = (Get-FileHash -LiteralPath $file.FullName).Hash.ToLowerInvariant()
            if (Test-Path -LiteralPath (Join-Path $log 'bad-digest')) { $hash = '0' * 64 }
            $entry.digest = "sha256:$hash"
        }
        $entry
    }
    ConvertTo-Json -Depth 5 -InputObject @{ assets = @($assets) }
    exit 0
}
if ($a[0] -eq 'release' -and $a[1] -eq 'download') {
    $dir = $a[[array]::IndexOf($a, '--dir') + 1]
    $null = New-Item -ItemType Directory -Force -Path $dir
    Copy-Item -LiteralPath (Join-Path $uploaded $a[[array]::IndexOf($a, '--pattern') + 1]) -Destination $dir -Force
    exit 0
}
exit 1
'@

# The publisher key pair, and another key whose signatures the app would reject.
$publisher = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
$privatePem = $publisher.ExportPkcs8PrivateKeyPem()
$publicPem = $publisher.ExportSubjectPublicKeyInfoPem()
$stranger = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
$strangerPem = $stranger.ExportPkcs8PrivateKeyPem()

function New-Folder([string]$Name) {
    $path = Join-Path $scratch "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $null = New-Item -ItemType Directory -Path $path
    $path
}

function Set-StubFile([string]$Log, [string]$Name, [string]$Text = 'x') {
    Set-Content -LiteralPath (Join-Path $Log $Name) -Value $Text
}

# An app repository folder with .github/release.json; returns the folder. Settings replace fields of the
# release settings, and a $null value removes the field.
function New-App([hashtable]$Settings = @{}) {
    $app = New-Folder 'app'
    $source = New-Item -ItemType Directory -Path (Join-Path $app 'src' 'Sample.App')
    Set-Content -LiteralPath (Join-Path $source 'Sample.App.csproj') -Value '<Project />'
    Set-Content -LiteralPath (Join-Path $source 'Sample.Launcher.csproj') -Value '<Project />'
    Set-Content -LiteralPath (Join-Path $source 'app.ico') -Value 'ico'
    Set-Content -LiteralPath (Join-Path $source 'PackageSigningKey.pem') -Value $publicPem
    $null = New-Item -ItemType Directory -Path (Join-Path $app 'docs')
    Set-Content -LiteralPath (Join-Path $app 'docs' 'notes.md') -Value 'Release notes'
    $config = [ordered]@{
        SchemaVersion     = 1
        AppId             = 'Octo.Sample'
        MainExe           = 'Sample.App.exe'
        ReleaseRepository = 'Octo-Org/Sample.App.Releases'
        PublicKey         = 'src/Sample.App/PackageSigningKey.pem'
        Icon              = 'src/Sample.App/app.ico'
        Publish           = @(@{ Project = 'src/Sample.App/Sample.App.csproj' })
    }
    foreach ($name in $Settings.Keys) {
        if ($null -eq $Settings[$name]) { $config.Remove($name) } else { $config[$name] = $Settings[$name] }
    }
    $null = New-Item -ItemType Directory -Path (Join-Path $app '.github')
    ConvertTo-Json -Depth 6 -InputObject $config | Set-Content -LiteralPath (Join-Path $app '.github' 'release.json')
    $app
}

# Runs Script from App with the stubs first on PATH. Environment sets the signing variables for the run.
function Invoke-Script([string]$Script, [string]$Log, [string]$App, [string[]]$Arguments = @(), [hashtable]$Environment = @{}) {
    $names = 'UPDATER_PACKAGE_SIGNING_KEY', 'VELOPACK_SIGN_PARAMS', 'VELOPACK_AZURE_SIGN_FILE', 'VELOPACK_SIGN_TEMPLATE'
    $saved = @{}
    foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $Environment[$name]) }
    $savedPath = $env:PATH
    $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
    $env:STUB_LOG = $Log
    $env:RELEASE_SCRIPT = Join-Path $automation $Script
    try {
        $output = pwsh -NoProfile -NonInteractive -WorkingDirectory $App -File $runner @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Env:STUB_LOG, Env:RELEASE_SCRIPT
        foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
}

function Get-Call([string]$Log, [string]$Tool) {
    $path = Join-Path $Log "$Tool.txt"
    (Test-Path -LiteralPath $path) ? @(Get-Content -LiteralPath $path) : @()
}

$signed = @{ UPDATER_PACKAGE_SIGNING_KEY = $privatePem }
function Invoke-Pack([string]$App, [string]$Version = '1.2.0-preview.3', [hashtable]$Environment = $signed, [string[]]$Extra = @()) {
    $log = New-Folder 'log'
    $result = Invoke-Script 'New-ReleasePackage.ps1' $log $App (@('-Version', $Version, '-ReleaseNotes', 'docs/notes.md', '-OutputDirectory', 'out') + $Extra) $Environment
    $result | Add-Member -NotePropertyName Log -NotePropertyValue $log -PassThru
}

$checks = 0
try {
    # A signed preview: published, packed from the app's folder, renamed, signed, listed and checked.
    $app = New-App
    $result = Invoke-Pack $app
    Assert ($result.ExitCode -eq 0) "The signed pack failed: $($result.Output)"
    $assets = Join-Path $app 'out' 'assets'
    $names = @(Get-ChildItem -LiteralPath $assets -File | ForEach-Object Name)
    foreach ($name in 'Octo.Sample-1.2.0-preview.3-win-preview-Portable.zip', 'Octo.Sample-1.2.0-preview.3-win-preview-Setup.exe', 'Octo.Sample-1.2.0-preview.3-win-preview.msi',
        'Octo.Sample-1.2.0-preview.3-full.nupkg', 'Octo.Sample-1.2.0-preview.3-full.nupkg.sig', 'releases.win-preview.json', 'RELEASE-NOTES.md', 'SHA256SUMS') {
        Assert ($names -contains $name) "The release has no $name. It has: $($names -join ', ')"
    }
    Assert ((Get-Content -LiteralPath (Join-Path $assets 'assets.win-preview.json') -Raw) -match 'Octo\.Sample-1\.2\.0-preview\.3-win-preview\.msi') 'assets.win-preview.json does not name the versioned MSI.'
    Assert (@(Get-Content -LiteralPath (Join-Path $assets 'SHA256SUMS')).Count -eq $names.Count - 1) 'SHA256SUMS does not list every other file.'
    $dotnet = Get-Call $result.Log 'dotnet'
    $publish = @($dotnet | Where-Object { $_ -like 'publish *' })
    Assert ($publish.Count -eq 1 -and $publish[0] -match '-p:Version=1\.2\.0-preview\.3' -and $publish[0] -like "*-o $app\out\application") "Unexpected publish: $publish"
    $pack = @($dotnet | Where-Object { $_ -like 'tool run vpk*' })
    Assert ($pack.Count -eq 1 -and $pack[0] -like '*--channel win-preview*' -and $pack[0] -like '*--msi --instLocation PerUser*' -and $pack[0] -like "*--icon $app\src\Sample.App\app.ico*") "Unexpected vpk call: $pack"
    Assert ($pack[0] -notmatch '--packTitle|--framework|--sign') "vpk got options the settings do not ask for: $pack"
    Assert ((Get-Content -LiteralPath (Join-Path $result.Log 'restore-folder.txt')) -eq $app) 'The pinned vpk was not restored from the app folder.'
    Assert ($result.Output -match 'Validated Octo\.Sample 1\.2\.0-preview\.3 \(win-preview\)' -and $result.Output -notmatch 'BEGIN PRIVATE KEY') "Unexpected output: $($result.Output)"
    $signedRelease = $assets
    $signedApp = $app
    $checks++

    # Every option: two projects, version prefix and suffix, MSBuild properties, a required file, the install
    # location, title and Velopack framework. Without the publisher key the pack warns and stays unsigned.
    $app = New-App @{
        InstallLocation = 'Either'; PackTitle = 'Sample App'; VelopackFramework = 'webview2'; VersionStyle = 'PrefixSuffix'; RequiredFiles = @('app.pri', 'app\Sample.Launcher.exe')
        Publish = @(@{ Project = 'src/Sample.App/Sample.App.csproj'; Framework = 'net10.0-desktop'; Properties = @('Flavor=Store') }, @{ Project = 'src/Sample.App/Sample.Launcher.csproj'; Directory = 'app' })
    }
    $result = Invoke-Pack $app '2.0.0' @{}
    Assert ($result.ExitCode -eq 0) "The pack with every option failed: $($result.Output)"
    Assert ($result.Output -match 'UPDATER_PACKAGE_SIGNING_KEY is not set') 'An unsigned pack did not warn.'
    $dotnet = Get-Call $result.Log 'dotnet'
    $publish = @($dotnet | Where-Object { $_ -like 'publish *' })
    Assert ($publish.Count -eq 2) "Expected two publishes: $publish"
    Assert ($publish[0] -like '*-p:VersionPrefix=2.0.0 -p:VersionSuffix= *' -and $publish[0] -like '*-f net10.0-desktop -p:Flavor=Store -o *' -and $publish[0] -notlike '*-p:Version=*') "Unexpected first publish: $($publish[0])"
    Assert ($publish[1] -like "*Sample.Launcher.csproj*-o $app\out\application\app") "Unexpected second publish: $($publish[1])"
    $pack = @($dotnet | Where-Object { $_ -like 'tool run vpk*' })[0]
    Assert ($pack -like '*--channel win-stable*' -and $pack -like '*--packTitle Sample App*' -and $pack -like '*--framework webview2*' -and $pack -like '*--instLocation Either*') "Unexpected vpk call: $pack"
    Assert (-not (Test-Path -LiteralPath (Join-Path $app 'out' 'assets' 'Octo.Sample-2.0.0-full.nupkg.sig'))) 'An unsigned pack wrote a signature.'
    $unsignedApp = $app
    $checks++

    # VELOPACK_SIGN_PARAMS reaches vpk with a warning about the command line.
    $result = Invoke-Pack (New-App) '1.0.0' @{ UPDATER_PACKAGE_SIGNING_KEY = $privatePem; VELOPACK_SIGN_PARAMS = '/f cert.pfx' }
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'VELOPACK_SIGN_PARAMS puts signing arguments') "VELOPACK_SIGN_PARAMS did not warn: $($result.Output)"
    Assert (@(Get-Call $result.Log 'dotnet' | Where-Object { $_ -like 'tool run vpk*--signParams /f cert.pfx*' }).Count -eq 1) 'VELOPACK_SIGN_PARAMS did not reach vpk.'
    $checks++

    # Settings that would build the wrong thing are refused before anything runs.
    $cases = @(
        @{ Match = "unknown field 'AppID'"; Settings = @{ AppID = 'Octo.Sample' } }
        @{ Match = 'MainExe is required'; Settings = @{ MainExe = $null } }
        @{ Match = 'MainExe must be the file name'; Settings = @{ MainExe = 'bin\Sample.App.exe' } }
        @{ Match = 'ReleaseRepository must be owner/name'; Settings = @{ ReleaseRepository = 'Sample.App.Releases' } }
        @{ Match = 'InstallLocation must be PerUser, PerMachine or Either'; Settings = @{ InstallLocation = 'Machine' } }
        @{ Match = 'VersionStyle must be Version or PrefixSuffix'; Settings = @{ VersionStyle = 'Prefix' } }
        @{ Match = "Project must be a relative path without '..'"; Settings = @{ Publish = @(@{ Project = '../Other/Other.csproj' }) } }
        @{ Match = 'Publish must list at least one project'; Settings = @{ Publish = @() } }
        @{ Match = 'Properties must not set Version'; Settings = @{ Publish = @(@{ Project = 'src/Sample.App/Sample.App.csproj'; Properties = @('Version=9.9.9') }) } }
        @{ Match = "unknown field 'Output'"; Settings = @{ Publish = @(@{ Project = 'src/Sample.App/Sample.App.csproj'; Output = 'x' }) } }
        @{ Match = 'PublicKey file not found'; Settings = @{ PublicKey = 'src/missing.pem' } }
        @{ Match = 'Icon not found'; Settings = @{ Icon = 'src/missing.ico' } }
        @{ Match = 'Version must be X.Y.Z or X.Y.Z-preview.N'; Version = '1.2' }
    )
    foreach ($case in $cases) {
        $result = Invoke-Pack (New-App ($case['Settings'] ?? @{})) ($case['Version'] ?? '1.0.0')
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match)) "Not refused with '$($case.Match)': $($result.Output)"
        Assert (-not (Get-Call $result.Log 'dotnet')) "The pack refused with '$($case.Match)' ran dotnet."
    }
    $checks++

    # An output folder that exists already would mix two builds.
    $app = New-App
    $null = New-Item -ItemType Directory -Path (Join-Path $app 'out')
    $result = Invoke-Pack $app
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Use a new, empty output directory' -and -not (Get-Call $result.Log 'dotnet')) "An existing output folder was not refused: $($result.Output)"
    $checks++

    # Failures during the pack stop it: a failed publish, a missing required file, a feed for another app, and a
    # publisher key that is not the one the app embeds.
    $app = New-App
    $log = New-Folder 'log'
    Set-StubFile $log 'publish-fail'
    $result = Invoke-Script 'New-ReleasePackage.ps1' $log $app @('-Version', '1.0.0', '-ReleaseNotes', 'docs/notes.md', '-OutputDirectory', 'out') $signed
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Publish failed' -and -not (Get-Call $log 'dotnet' | Where-Object { $_ -like 'tool run*' })) "A failed publish did not stop the pack: $($result.Output)"
    $result = Invoke-Pack (New-App @{ RequiredFiles = @('runtimes\missing.dll') })
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'missing runtimes\\missing\.dll' -and -not (Get-Call $result.Log 'dotnet' | Where-Object { $_ -like 'tool run*' })) "A missing required file was not refused: $($result.Output)"
    $log = New-Folder 'log'
    Set-StubFile $log 'feed-id' 'Octo.Other'
    $result = Invoke-Script 'New-ReleasePackage.ps1' $log (New-App) @('-Version', '1.0.0', '-ReleaseNotes', 'docs/notes.md', '-OutputDirectory', 'out') @{}
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Feed identity/version mismatch') "A feed for another app was not refused: $($result.Output)"
    $result = Invoke-Pack (New-App) '1.0.0' @{ UPDATER_PACKAGE_SIGNING_KEY = $strangerPem }
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'does not match the trusted key') "A signature from another key was not refused: $($result.Output)"
    $checks++

    # Publishing: check the folder, refuse an existing release, upload to a draft, compare content, publish.
    $log = New-Folder 'log'
    $result = Invoke-Script 'Publish-Release.ps1' $log $signedApp @('-Version', '1.2.0-preview.3', '-AssetsDirectory', 'out/assets')
    $gh = Get-Call $log 'gh'
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'Published v1\.2\.0-preview\.3 on Octo-Org/Sample\.App\.Releases') "The publish failed: $($result.Output)"
    Assert (@($gh | Where-Object { $_ -like 'release create v1.2.0-preview.3 --repo Octo-Org/Sample.App.Releases --draft *--prerelease' }).Count -eq 1) "No draft prerelease was created: $gh"
    Assert ($gh[-1] -eq 'release edit v1.2.0-preview.3 --repo Octo-Org/Sample.App.Releases --draft=false') "The draft was not published last: $gh"
    Assert (@(Get-ChildItem -LiteralPath (Join-Path $log 'uploaded') -File).Count -eq @(Get-ChildItem -LiteralPath $signedRelease -File).Count) 'Not every file was uploaded.'
    $checks++

    # Without digests the uploads are downloaded and hashed.
    $log = New-Folder 'log'
    Set-StubFile $log 'no-digest'
    $result = Invoke-Script 'Publish-Release.ps1' $log $signedApp @('-Version', '1.2.0-preview.3', '-AssetsDirectory', 'out/assets')
    $gh = Get-Call $log 'gh'
    Assert ($result.ExitCode -eq 0 -and @($gh | Where-Object { $_ -like 'release download*' }).Count -gt 0 -and $gh[-1] -like 'release edit*--draft=false') "The download check did not publish: $($result.Output)"
    $checks++

    # Refusals: GitHub's side, then the folder. A refused publish never publishes a draft.
    $cases = @(
        @{ Match = 'content mismatch'; Stub = 'bad-digest'; Draft = $true }
        @{ Match = 'already exists'; Stub = 'release-exists' }
        @{ Match = 'Could not confirm that v1.2.0-preview.3 is absent'; Stub = 'view-error' }
        @{ Match = 'Refusing to publish Octo.Sample to Octo-Org/Other'; Arguments = @('-Repository', 'Octo-Org/Other'); NoGh = $true }
    )
    foreach ($case in $cases) {
        $log = New-Folder 'log'
        if ($case['Stub']) { Set-StubFile $log $case.Stub }
        $result = Invoke-Script 'Publish-Release.ps1' $log $signedApp (@('-Version', '1.2.0-preview.3', '-AssetsDirectory', 'out/assets') + ($case['Arguments'] ?? @()))
        $gh = Get-Call $log 'gh'
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match)) "Not refused with '$($case.Match)': $($result.Output)"
        Assert (-not ($gh | Where-Object { $_ -like 'release edit*' })) "The publish refused with '$($case.Match)' published the draft."
        if ($case['NoGh']) { Assert (-not $gh) "The publish refused with '$($case.Match)' called gh." }
        if (-not $case['Draft']) { Assert (-not ($gh | Where-Object { $_ -like 'release create*' })) "The publish refused with '$($case.Match)' created a draft." }
    }
    $checks++

    # With -ExpectedCommit the tag must be at that commit before the draft is made and again before it is
    # published, and the draft may not make it.
    $commit = 'a' * 40
    $other = 'b' * 40
    $expect = @('-Version', '1.2.0-preview.3', '-AssetsDirectory', 'out/assets', '-ExpectedCommit', $commit)
    foreach ($annotated in $false, $true) {
        $log = New-Folder 'log'
        Set-StubFile $log 'tag' $commit
        if ($annotated) { Set-StubFile $log 'annotated-tag' }
        $result = Invoke-Script 'Publish-Release.ps1' $log $signedApp $expect
        $gh = Get-Call $log 'gh'
        Assert ($result.ExitCode -eq 0 -and $gh[-1] -like 'release edit*--draft=false') "A tag at the expected commit did not publish: $($result.Output)"
        Assert (@($gh | Where-Object { $_ -like 'release create*--verify-tag*' }).Count -eq 1) "The draft was allowed to make its tag: $gh"
        Assert ($gh[-2] -like 'api repos/Octo-Org/Sample.App.Releases/git/*') "The tag was not read again just before publishing: $gh"
    }
    $checks++
    $cases = @(
        @{ Match = 'Could not read tag v1.2.0-preview.3'; Tag = $null }
        @{ Match = "is at $other, not at $commit. Nothing was created."; Tag = $other }
        @{ Match = "is at $other, not at $commit. The release remains a draft."; Tag = $commit; After = $other; Draft = $true }
        @{ Match = 'Could not read tag v1.2.0-preview.3'; Tag = $commit; After = ''; Draft = $true }
    )
    foreach ($case in $cases) {
        $log = New-Folder 'log'
        if ($case.Tag) { Set-StubFile $log 'tag' $case.Tag }
        if ($case.ContainsKey('After')) { Set-StubFile $log 'tag-after' $case.After }
        $result = Invoke-Script 'Publish-Release.ps1' $log $signedApp $expect
        $gh = Get-Call $log 'gh'
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match)) "Not refused with '$($case.Match)': $($result.Output)"
        Assert (-not ($gh | Where-Object { $_ -like 'release edit*' })) "The publish refused with '$($case.Match)' published the draft."
        if (-not $case['Draft']) { Assert (-not ($gh | Where-Object { $_ -like 'release create*' })) "The publish refused with '$($case.Match)' created a draft." }
    }
    $checks++

    # A folder that is not exactly what was packed and signed is refused before GitHub is called.
    function Copy-Release([string]$From) {
        $app = New-App
        Copy-Item -LiteralPath (Join-Path $From 'out') -Destination (Join-Path $app 'out') -Recurse
        $app
    }
    $cases = @(
        @{ Match = 'Hash mismatch: Octo.Sample-1.2.0-preview.3-win-preview.msi'; Change = { param($a) Add-Content -LiteralPath (Join-Path $a 'Octo.Sample-1.2.0-preview.3-win-preview.msi') -Value 'tampered' } }
        @{ Match = 'SHA256SUMS does not list extra.txt'; Change = { param($a) Set-Content -LiteralPath (Join-Path $a 'extra.txt') -Value 'x' } }
        @{ Match = 'Missing release asset: Octo.Sample-1.2.0-preview.3-win-preview-Setup.exe'; Change = { param($a) Remove-Item -LiteralPath (Join-Path $a 'Octo.Sample-1.2.0-preview.3-win-preview-Setup.exe') } }
        @{ Match = 'Missing package signature'; Change = { param($a) Remove-Item -LiteralPath (Join-Path $a 'Octo.Sample-1.2.0-preview.3-full.nupkg.sig'); $sums = Join-Path $a 'SHA256SUMS'; Set-Content -LiteralPath $sums -Value @(Get-Content -LiteralPath $sums | Where-Object { $_ -notlike '*.sig' }) } }
    )
    foreach ($case in $cases) {
        $app = Copy-Release $signedApp
        & $case.Change (Join-Path $app 'out' 'assets')
        $log = New-Folder 'log'
        $result = Invoke-Script 'Publish-Release.ps1' $log $app @('-Version', '1.2.0-preview.3', '-AssetsDirectory', 'out/assets')
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match) -and -not (Get-Call $log 'gh')) "Not refused with '$($case.Match)': $($result.Output)"
    }
    # The unsigned release fails the check of the key the app embeds; -ValidateOnly checks without calling gh.
    $log = New-Folder 'log'
    $result = Invoke-Script 'Publish-Release.ps1' $log $unsignedApp @('-Version', '2.0.0', '-AssetsDirectory', 'out/assets', '-ValidateOnly')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Missing package signature' -and -not (Get-Call $log 'gh')) "An unsigned release was not refused: $($result.Output)"
    $result = Invoke-Script 'Publish-Release.ps1' $log $signedApp @('-Version', '1.2.0-preview.3', '-AssetsDirectory', 'out/assets', '-ValidateOnly')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'Release assets verified' -and -not (Get-Call $log 'gh')) "-ValidateOnly did not verify alone: $($result.Output)"
    $checks++

    # Signatures match SubZeroDev.Platform.Updater: its message and verification, written here as in
    # src/SubZeroDev.Platform.Updater/Velopack/PackageSignature.cs, accept what New-PackageSignatures wrote.
    Add-Type -TypeDefinition @'
using System.Security.Cryptography;
using System.Text;
public static class UpdaterPackageSignature {
    public static byte[] Message(string appId, string version, string fileName, string sha256, long size) => Encoding.UTF8.GetBytes(
        $"SubZeroDev.Platform.Updater package signature v1\n{appId}\n{version}\n{fileName}\n{sha256?.ToUpperInvariant()}\n{size}\n");
    public static bool Verify(byte[] publicKey, byte[] message, byte[] signature) {
        using var key = ECDsa.Create();
        key.ImportSubjectPublicKeyInfo(publicKey, out _);
        return key.VerifyData(message, signature, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation);
    }
}
'@
    $feed = Get-Content -LiteralPath (Join-Path $signedRelease 'releases.win-preview.json') -Raw | ConvertFrom-Json
    $asset = $feed.Assets[0]
    $signature = [Convert]::FromBase64String((Get-Content -LiteralPath (Join-Path $signedRelease "$($asset.FileName).sig") -Raw).Trim())
    $message = [UpdaterPackageSignature]::Message('Octo.Sample', $asset.Version, $asset.FileName, $asset.SHA256.ToLowerInvariant(), $asset.Size)
    Assert ([UpdaterPackageSignature]::Verify($publisher.ExportSubjectPublicKeyInfo(), $message, $signature)) "The updater's verification rejects New-PackageSignatures' signature."
    Assert (-not [UpdaterPackageSignature]::Verify($publisher.ExportSubjectPublicKeyInfo(), [UpdaterPackageSignature]::Message('Octo.Other', $asset.Version, $asset.FileName, $asset.SHA256, $asset.Size), $signature)) 'A signature verified for another app.'
    $checks++

    # A pinned signature from a fixed key still verifies, so the message format cannot drift unnoticed.
    . (Join-Path $automation 'internal' 'PackageSignature.ps1')
    $vector = New-Folder 'vector'
    $vectorAsset = [ordered]@{ PackageId = 'Octo.Sample'; Version = '1.0.0'; Type = 'Full'; FileName = 'Octo.Sample-1.0.0-full.nupkg'; SHA256 = 'ab' * 32; Size = 1234 }
    ConvertTo-Json -Depth 5 -InputObject @{ Assets = @($vectorAsset) } | Set-Content -LiteralPath (Join-Path $vector 'releases.win-stable.json')
    Set-Content -LiteralPath (Join-Path $vector 'Octo.Sample-1.0.0-full.nupkg.sig') -Value 'JTQ+Ta5UDSJuQMbBBj/4+7tLIGIa5ARHiM164a/iBYvWlYBnT8FwzWW/LUZndOv3WD1UW59yR+t4hhKbAajROA=='
    $vectorKey = 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEO4v2gB1f6YXQ+npjCZ/WvtK3SaELeYbQiJzczmoS3Br+jnh+XTzSY+G1Wj4suhNPzwaE97oJ5IJf3N+BhQcw0A=='
    Assert-PackageSignatures $vector 'Octo.Sample' 'win-stable' $vectorKey
    $vectorAsset.Size = 1235
    ConvertTo-Json -Depth 5 -InputObject @{ Assets = @($vectorAsset) } | Set-Content -LiteralPath (Join-Path $vector 'releases.win-stable.json')
    $refused = $null
    try { Assert-PackageSignatures $vector 'Octo.Sample' 'win-stable' $vectorKey } catch { $refused = $_.Exception.Message }
    Assert ($refused -match 'does not match the trusted key') "A changed package size still verified: $refused"
    $refused = $null
    try { Assert-PackageSignatures $vector 'Octo.Sample' 'win-stable' $privatePem } catch { $refused = $_.Exception.Message }
    Assert ($refused -match 'Only PUBLIC KEY PEM is accepted') "A private key was accepted as the trusted key: $refused"
    $checks++
}
finally {
    $publisher.Dispose()
    $stranger.Dispose()
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $resolved = (Resolve-Path -LiteralPath $scratch).Path
    if ([IO.Path]::GetDirectoryName($resolved).TrimEnd('\', '/') -eq $temp.TrimEnd('\', '/') -and
        [IO.Path]::GetFileName($resolved) -match '^automation-check-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
Write-Host "Release package checks passed ($checks cases)."
# The last refused run leaves a non-zero LASTEXITCODE, which a pwsh -Command host would report as failure.
exit 0
