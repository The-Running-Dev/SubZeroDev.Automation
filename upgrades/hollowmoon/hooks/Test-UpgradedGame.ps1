# Guest hook for the VM upgrade scenario. Runs in Windows PowerShell 5.1 under the standard account.
param([Parameter(Mandatory)]$Context)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Compares parsed JSON by value, ignoring property order.
function Test-SameJson($Left, $Right) {
    if ([object]::ReferenceEquals($Left, $null) -or [object]::ReferenceEquals($Right, $null)) {
        return [object]::ReferenceEquals($Left, $null) -and [object]::ReferenceEquals($Right, $null)
    }
    if ($Left -is [Management.Automation.PSCustomObject]) {
        if ($Right -isnot [Management.Automation.PSCustomObject]) { return $false }
        $names = @($Left.PSObject.Properties | ForEach-Object Name | Sort-Object)
        if (($names -join "`n") -cne (@($Right.PSObject.Properties | ForEach-Object Name | Sort-Object) -join "`n")) { return $false }
        foreach ($name in $names) { if (-not (Test-SameJson $Left.$name $Right.$name)) { return $false } }
        return $true
    }
    if ($Left -is [array]) {
        if ($Right -isnot [array] -or $Left.Count -ne $Right.Count) { return $false }
        for ($i = 0; $i -lt $Left.Count; $i++) { if (-not (Test-SameJson $Left[$i] $Right[$i])) { return $false } }
        return $true
    }
    if ($Left -is [string] -or $Left -is [bool]) { return $Right.GetType() -eq $Left.GetType() -and $Left -ceq $Right }
    if ($Right -is [string] -or $Right -is [bool] -or $Right -is [array] -or $Right -is [Management.Automation.PSCustomObject]) { return $false }
    return [decimal]$Left -eq [decimal]$Right
}

$install = Join-Path $env:LOCALAPPDATA 'SubZeroDev.HollowMoon'
$exe = Join-Path $install 'current\SubZeroDev.HollowMoon.App.exe'
$version = ([Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $install 'current\SubZeroDev.HollowMoon.App.dll')).ProductVersion -split '\+')[0]
if ($version -ne $Context.Variables.CandidateVersion) { throw "The update left $version; expected $($Context.Variables.CandidateVersion)." }

$data = Join-Path $env:LOCALAPPDATA 'SubZeroDev\HollowMoon.SmokeTest'
$reportPath = Join-Path $data 'smoke-test.json'
if (Test-Path -LiteralPath $reportPath) { throw 'A smoke-test report already exists in the profile.' }
Remove-Item Env:HOLLOWMOON_SMOKE_ROOT, Env:HOLLOWMOON_GAMEPLAY_TEST_SCRIPT -ErrorAction SilentlyContinue
$process = Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -ArgumentList '--smoke-test' -PassThru
try {
    $deadline = [DateTime]::UtcNow.AddMinutes(4)
    while (-not (Test-Path -LiteralPath $reportPath)) {
        if ($process.HasExited) { throw "The updated game exited before reporting ($($process.ExitCode))." }
        if ([DateTime]::UtcNow -gt $deadline) { throw 'Timed out waiting for the updated game to report.' }
        Start-Sleep -Milliseconds 250
    }
    Save-DesktopScreenshot (Join-Path $Context.OutputPath 'upgraded.png')
    Copy-Item -LiteralPath $reportPath -Destination $Context.OutputPath
    $report = [IO.File]::ReadAllText($reportPath) | ConvertFrom-Json
    if (-not $report.completed -or $report.PSObject.Properties['error']) { throw "The updated game's smoke test failed: $($report.PSObject.Properties['error'].Value)" }
    $failed = @($report.PSObject.Properties | Where-Object { $_.Value -is [bool] -and -not $_.Value } | ForEach-Object Name)
    if ($failed) { throw "The updated game failed host checks: $($failed -join ', ')." }
    $expected = ([IO.File]::ReadAllText($Context.PackagePath) | ConvertFrom-Json).Campaign
    if (-not (Test-SameJson $report.initialCampaign $expected)) { throw 'The updated game did not load the journey saved before the update.' }
    $settings = $report.initialSettings
    if (-not $settings.muted -or $settings.gore -or $settings.theme -ne 'Light') { throw 'The updated game did not load the settings saved before the update.' }

    $process.Refresh()
    if (-not $process.CloseMainWindow() -or -not $process.WaitForExit(60000)) { throw 'The updated game did not close within 60 seconds.' }
    if ($process.ExitCode -ne 0) { throw "The updated game exited with code $($process.ExitCode)." }
    [pscustomobject]@{ Version = $version; JourneyLoaded = $true; SettingsLoaded = $true; ExitCode = $process.ExitCode }
} finally {
    if (-not $process.HasExited) { $process.Kill() }
}
