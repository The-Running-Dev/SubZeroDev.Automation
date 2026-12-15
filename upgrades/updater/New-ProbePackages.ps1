#requires -Version 7.6
# Builds the Platform.Updater probe at 1.0.0 and 1.0.1 for the updater scenario and stages the files beside upgrade.json.
# The probe is signed with a key made for this run: the private key lives only in this process's environment and is
# never written to disk; the public key is staged for the probe to verify with. Run it against a scratch clone of
# SubZeroDev.Platform.Updater, because the probe build writes into the clone (automation, artifacts, bin and obj).
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$UpdaterRepository,
    [string]$NuGetConfig,
    [string]$AppId = 'SubZeroDev.UpdaterProbe.VmUpgrade',
    [string]$PreviousVersion = '1.0.0',
    [string]$CandidateVersion = '1.0.1',
    [string]$WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) "updater-probe-$([Guid]::NewGuid().ToString('N').Substring(0, 8))")
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$here = $PSScriptRoot
$script = Join-Path $UpdaterRepository 'scripts/New-ProbeRelease.ps1'
if (-not (Test-Path -LiteralPath $script -PathType Leaf)) { throw "'$UpdaterRepository' is not a SubZeroDev.Platform.Updater checkout (scripts/New-ProbeRelease.ps1 is missing)." }
foreach ($folder in 'previous', 'feed', 'key') {
    $path = Join-Path $here $folder
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
    New-Item -ItemType Directory -Path $path | Out-Null
}
$signer = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
$previousKey = $env:UPDATER_PACKAGE_SIGNING_KEY
try {
    $env:UPDATER_PACKAGE_SIGNING_KEY = $signer.ExportPkcs8PrivateKeyPem()
    $publicKey = $signer.ExportSubjectPublicKeyInfoPem()
    $extra = @{}
    if ($NuGetConfig) { $extra.NuGetConfig = $NuGetConfig }
    Push-Location $UpdaterRepository
    try {
        foreach ($version in $PreviousVersion, $CandidateVersion) {
            & $script -AppId $AppId -Version $version -OutputDirectory (Join-Path $WorkDirectory $version) -PublicKey $publicKey @extra
        }
    } finally { Pop-Location }
} finally {
    $env:UPDATER_PACKAGE_SIGNING_KEY = $previousKey
    $signer.Dispose()
}
$previousAssets = Join-Path $WorkDirectory "$PreviousVersion/assets"
$candidateAssets = Join-Path $WorkDirectory "$CandidateVersion/assets"
$setup = Get-ChildItem -LiteralPath $previousAssets -Filter "$AppId-$PreviousVersion-*-Setup.exe" -File
if ($setup.Count -ne 1) { throw "Expected one $PreviousVersion Setup.exe in '$previousAssets'; found $($setup.Count)." }
Copy-Item -LiteralPath $setup.FullName -Destination (Join-Path $here 'previous')
foreach ($pattern in "$AppId-$CandidateVersion-*-full.nupkg", "$AppId-$CandidateVersion-*-full.nupkg.sig", 'releases.*.json', 'assets.*.json', 'SHA256SUMS') {
    $files = @(Get-ChildItem -LiteralPath $candidateAssets -Filter $pattern -File)
    if ($files.Count -ne 1) { throw "Expected one '$pattern' in '$candidateAssets'; found $($files.Count)." }
    Copy-Item -LiteralPath $files[0].FullName -Destination (Join-Path $here 'feed')
}
[IO.File]::WriteAllText((Join-Path $here 'key/public.pem'), $publicKey, [Text.Encoding]::ASCII)
Get-ChildItem -LiteralPath $here -Directory | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -File -Recurse } |
    ForEach-Object { '{0,12} {1}' -f $_.Length, $_.FullName.Substring($here.Length + 1) }
"Probe packages staged. Build output kept in $WorkDirectory; delete it when done."
