#requires -Version 7.6
[CmdletBinding()]
param(
    # VMName, Checkpoint and ResultsDirectory default to vm.defaults.json beside this script.
    [string]$VMName,
    [Parameter(Mandatory)][pscredential]$AdminCredential,
    [Parameter(Mandatory)][pscredential]$StandardCredential,
    [Parameter(Mandatory)][switch]$DisposableVm,
    [string]$Checkpoint,
    [string]$ResultsDirectory,
    [string[]]$AppScenario = @()
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (-not $DisposableVm) { throw 'Fixture qualification requires -DisposableVm.' }
. (Join-Path $PSScriptRoot 'internal/VmSettings.ps1')
$defaults = Read-VmDefault
$VMName = Get-VmSetting $PSBoundParameters $defaults 'VMName' ''
$Checkpoint = Get-VmSetting $PSBoundParameters $defaults 'Checkpoint' 'clean'
$ResultsDirectory = Resolve-SettingPath (Get-VmSetting $PSBoundParameters $defaults 'ResultsDirectory' 'vm-results') $PWD.Path
if (-not $VMName) { throw "No VM name. Pass -VMName, or set VMName in $vmDefaultsPath." }
Write-Host "Qualifying VM '$VMName' from checkpoint '$Checkpoint', evidence under $ResultsDirectory"
$runner = Join-Path $PSScriptRoot 'Invoke-VmScenario.ps1'
$smoke = Join-Path $PSScriptRoot 'examples/windows-vm.json'
$negative = Join-Path $PSScriptRoot 'examples/expected-failure.json'
$settings = @{
    VMName = $VMName; Checkpoint = $Checkpoint; AdminCredential = $AdminCredential; StandardCredential = $StandardCredential
}
$paths = $AppScenario | ForEach-Object { (Get-Item -LiteralPath $_).FullName }
foreach ($scenario in $paths) { & $runner -ScenarioPath $scenario -ValidateOnly | Out-Null }
& $runner @settings -ScenarioPath $smoke -Preflight | Out-Null
$root = Join-Path $ResultsDirectory "qualification-$([guid]::NewGuid().ToString('N'))"

function Read-Verdict([string]$folder) {
    $files = @(Get-ChildItem -LiteralPath $folder -Filter run.json -File -Recurse)
    if ($files.Count -ne 1) { throw "Expected one run manifest under '$folder'." }
    if (-not (Test-Path -LiteralPath "$($files[0].Directory.FullName).zip" -PathType Leaf)) { throw "No evidence archive under '$folder'." }
    Get-Content -LiteralPath $files[0].FullName -Raw | ConvertFrom-Json
}

$smokeOutput = Join-Path $root 'smoke'
& $runner @settings -DisposableVm -ScenarioPath $smoke -ResultsDirectory $smokeOutput
$positiveResult = Read-Verdict $smokeOutput
if ($positiveResult.Status -ne 'Passed' -or @($positiveResult.Steps).Count -ne 2) { throw 'The smoke test must pass both desktop steps.' }
foreach ($step in $positiveResult.Steps) {
    $screenshot = Join-Path $smokeOutput "$($positiveResult.RunId)/guest-evidence/$($step.Account)/$($step.Id)/desktop.png"
    if (-not (Test-Path -LiteralPath $screenshot -PathType Leaf)) { throw "Smoke test omitted '$screenshot'." }
}

$negativeOutput = Join-Path $root 'negative'
$rejected = $false
try { & $runner @settings -DisposableVm -ScenarioPath $negative -ResultsDirectory $negativeOutput }
catch { $rejected = $true }
$negativeResult = Read-Verdict $negativeOutput
if (-not $rejected -or $negativeResult.Status -ne 'Failed' -or $negativeResult.FailureKind -ne 'Execution' -or
    @($negativeResult.Steps).Count -ne 1 -or $negativeResult.Steps[0].FailureKind -ne 'Assertion' -or
    $negativeResult.Steps[0].Guest.Assertions[0].Actual -ne 'Absent') {
    throw 'The negative control must fail on the intended missing-file assertion and still collect evidence.'
}

$index = 0
foreach ($scenario in $paths) {
    $index++
    & $runner @settings -DisposableVm -ScenarioPath $scenario -ResultsDirectory (Join-Path $root "app-$index")
}
Write-Host "Fixture qualification passed. Evidence is under $root"
