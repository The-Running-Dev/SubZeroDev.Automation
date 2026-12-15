param([Parameter(Mandatory)]$Context)
$ErrorActionPreference = 'Stop'
$appId = 'SubZeroDev.UpdaterProbe.VmUpgrade'
$installRoot = Join-Path $env:LOCALAPPDATA $appId
$launcher = Join-Path $installRoot "$appId.exe"
$workRoot = Join-Path $env:LOCALAPPDATA 'SubZeroDev\UpdaterProbe.VmUpgrade'
$data = Join-Path $workRoot 'data'
$controlPath = Join-Path $workRoot 'control.json'
$previousVersion = $Context.Variables.PreviousVersion
$candidateVersion = $Context.Variables.CandidateVersion
function Get-InstallProcesses {
    $root = $installRoot + '\'
    @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $null; try { $p = $_.Path } catch { }
        $p -and $p.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)
    })
}
if (-not (Test-Path -LiteralPath $controlPath -PathType Leaf)) { throw 'The seed step did not leave a control file.' }
if (@(Get-InstallProcesses).Count) { throw 'The probe is still running before the update.' }

# Move the target to the candidate and start the installed 1.0.0 probe: it checks the feed, verifies the package
# signature, installs 1.0.1 and relaunches into it, which then records itself and completes.
$control = Get-Content -LiteralPath $controlPath -Raw | ConvertFrom-Json
$control.Target = $candidateVersion
[IO.File]::WriteAllText($controlPath, ($control | ConvertTo-Json), [Text.Encoding]::ASCII)
$completePath = Join-Path $data 'complete'
if (Test-Path -LiteralPath $completePath) { Remove-Item -LiteralPath $completePath }
$env:UPDATER_PROBE_CONTROL = $controlPath
Start-Process -FilePath $launcher -WindowStyle Hidden | Out-Null
$timer = [Diagnostics.Stopwatch]::StartNew()
$completed = ''
do {
    Start-Sleep -Milliseconds 500
    $completed = if (Test-Path -LiteralPath $completePath) { (Get-Content -LiteralPath $completePath -Raw).Trim() } else { '' }
} while ($completed -ne $candidateVersion -and $timer.Elapsed.TotalSeconds -lt 180)
$diagnostics = @{}
foreach ($name in 'states.log', 'diagnostics.log', 'runs.log') {
    $path = Join-Path $data $name
    $diagnostics[$name] = if (Test-Path -LiteralPath $path) { @(Get-Content -LiteralPath $path -Tail 30 | ForEach-Object { [string]$_ }) } else { @() }
}
if ($completed -ne $candidateVersion) { throw "The probe did not relaunch as $candidateVersion within 180 seconds. $($diagnostics | ConvertTo-Json -Compress)" }

# Plain strings only: Get-Content adds note properties that make ConvertTo-Json of the result enormous.
$runs = @(Get-Content -LiteralPath (Join-Path $data 'runs.log') | ForEach-Object { [string]$_ })
if ($runs.Count -ne 2) { throw "Expected one launch and one relaunch; found $($runs.Count): $($runs -join ' ; ')." }
$expected = @($previousVersion, $candidateVersion)
foreach ($i in 0, 1) {
    $fields = $runs[$i].Split('|')
    if ($fields[0] -ne $expected[$i] -or $fields[1] -ne $expected[$i]) { throw "Run $($i + 1) reports package $($fields[0]) / binary $($fields[1]), expected $($expected[$i])." }
    if ($fields[3] -ne $installRoot) { throw "Run $($i + 1) used '$($fields[3])', not '$installRoot'." }
}
if ((Get-Content -LiteralPath (Join-Path $data 'config.json') -Raw) -notmatch 'preserve-config') { throw 'The update replaced config.json.' }
if ((Get-Content -LiteralPath (Join-Path $data 'diagnostics.log') -Raw) -notmatch 'preserve-log') { throw 'The update replaced diagnostics.log.' }
$prefs = Get-Content -LiteralPath (Join-Path $data 'updater.json') -Raw | ConvertFrom-Json
if ($prefs.consentMode -ne 'installAutomatically') { throw "The updater consent mode is '$($prefs.consentMode)', not installAutomatically." }
if ($null -ne $prefs.pendingInstallVersion) { throw "The updater still has pending version '$($prefs.pendingInstallVersion)'." }

$timer = [Diagnostics.Stopwatch]::StartNew()
while (@(Get-InstallProcesses).Count -and $timer.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 500 }
$left = @(Get-InstallProcesses)
$stopped = ($left | ForEach-Object ProcessName) -join ', '
if ($left.Count) { $left | Stop-Process -Force }
[pscustomobject]@{
    InstallRoot = $installRoot; Runs = $runs; ConsentMode = $prefs.consentMode; PendingInstallVersion = $prefs.pendingInstallVersion
    ConfigPreserved = $true; LogPreserved = $true; StoppedAfterwards = $stopped; States = $diagnostics['states.log']
}
