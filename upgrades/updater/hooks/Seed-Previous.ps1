param([Parameter(Mandatory)]$Context)
$ErrorActionPreference = 'Stop'
$appId = 'SubZeroDev.UpdaterProbe.VmUpgrade'
$installRoot = Join-Path $env:LOCALAPPDATA $appId
$launcher = Join-Path $installRoot "$appId.exe"
$workRoot = Join-Path $env:LOCALAPPDATA 'SubZeroDev\UpdaterProbe.VmUpgrade'
$data = Join-Path $workRoot 'data'
$feed = Join-Path $workRoot 'feed'
$controlPath = Join-Path $workRoot 'control.json'
$previousVersion = $Context.Variables.PreviousVersion

# Setup may start the probe once itself; with no control file it fails at once. Wait for the launcher, then for quiet.
$timer = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
    if ($timer.Elapsed.TotalSeconds -ge 180) { throw "The probe was not installed at '$launcher' within 180 seconds." }
    Start-Sleep -Seconds 2
}
Start-Sleep -Seconds 5

# The feed is the 1.0.1 release assets; the probe serves it as GitHub releases through the real updater code.
foreach ($path in @($data, $feed)) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force } }
New-Item -ItemType Directory -Force -Path $data, $feed | Out-Null
foreach ($key in 'candidate', 'feed-signature', 'feed-releases', 'feed-assets', 'feed-sums') {
    $file = @(Get-ChildItem -LiteralPath (Join-Path $Context.PackagesDirectory $key) -File)
    if ($file.Count -ne 1) { throw "Package '$key' should be one file; found $($file.Count)." }
    Copy-Item -LiteralPath $file[0].FullName -Destination (Join-Path $feed $file[0].Name)
}
# ReadAllText returns a plain string; Get-Content -Raw adds note properties that ConvertTo-Json serializes as an object.
$publicKey = [IO.File]::ReadAllText((Get-ChildItem -LiteralPath (Join-Path $Context.PackagesDirectory 'signing-key') -File)[0].FullName)
if ($publicKey -notmatch 'BEGIN PUBLIC KEY') { throw 'The signing key package is not a public key.' }

[IO.File]::WriteAllText((Join-Path $data 'config.json'), '{"sentinel":"preserve-config"}', [Text.Encoding]::ASCII)
[IO.File]::WriteAllText((Join-Path $data 'diagnostics.log'), 'preserve-log', [Text.Encoding]::ASCII)
$control = [ordered]@{
    AppId = $appId; Repository = 'https://github.com/The-Running-Dev/SubZeroDev.UpdaterProbe.Releases'
    Data = $data; Target = $previousVersion; Feed = $feed; SigningKey = $publicKey
}
[IO.File]::WriteAllText($controlPath, ($control | ConvertTo-Json), [Text.Encoding]::ASCII)

# One run of the installed probe: it records itself and, being at its target version, marks completion.
# The Velopack launcher hands over to current\ and exits at once, so completion is polled, not awaited.
$env:UPDATER_PROBE_CONTROL = $controlPath
$completePath = Join-Path $data 'complete'
Start-Process -FilePath $launcher -WindowStyle Hidden | Out-Null
$timer.Restart()
while (-not (Test-Path -LiteralPath $completePath -PathType Leaf)) {
    if ($timer.Elapsed.TotalSeconds -ge 90) {
        $runsLog = Join-Path $data 'runs.log'
        $seen = if (Test-Path -LiteralPath $runsLog) { (Get-Content -LiteralPath $runsLog) -join '; ' } else { 'no runs.log' }
        $notes = @("root: $((Get-ChildItem -LiteralPath $installRoot -Force | ForEach-Object Name) -join ', ')")
        $current = Join-Path $installRoot 'current'
        if (Test-Path -LiteralPath $current) { $notes += "current: $((Get-ChildItem -LiteralPath $current -Name | Select-Object -First 12) -join ', ')" }
        $notes += "control: $((Get-Content -LiteralPath $controlPath -Raw) -replace 'BEGIN PUBLIC KEY.*END PUBLIC KEY', 'key')"
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = (Get-Date).AddMinutes(-4); Level = 1, 2 } -MaxEvents 4 -ErrorAction SilentlyContinue)
        foreach ($event in $events) { $notes += "event $($event.ProviderName): $($event.Message.Substring(0, [Math]::Min(400, $event.Message.Length)))" }
        $direct = Join-Path $current "$appId.exe"
        if (Test-Path -LiteralPath $direct) {
            $info = New-Object Diagnostics.ProcessStartInfo $direct
            $info.UseShellExecute = $false; $info.RedirectStandardError = $true; $info.RedirectStandardOutput = $true; $info.CreateNoWindow = $true
            $probe = [Diagnostics.Process]::Start($info)
            if ($probe.WaitForExit(20000)) { $notes += "direct exit $($probe.ExitCode): $($probe.StandardError.ReadToEnd()) $($probe.StandardOutput.ReadToEnd())" } else { $probe.Kill(); $notes += 'direct run still going after 20s' }
        }
        throw "The previous probe did not complete within 90 seconds ($seen). $($notes -join ' | ')"
    }
    Start-Sleep -Seconds 1
}
Start-Sleep -Seconds 2
$complete = (Get-Content -LiteralPath $completePath -Raw).Trim()
if ($complete -ne $previousVersion) { throw "The probe completed as '$complete', not '$previousVersion'." }
# Plain strings only: Get-Content adds note properties that make ConvertTo-Json of the result enormous.
$runs = @(Get-Content -LiteralPath (Join-Path $data 'runs.log') | ForEach-Object { [string]$_ })
if ($runs.Count -ne 1) { throw "Expected one recorded run before the update; found $($runs.Count)." }
$fields = $runs[0].Split('|')
if ($fields[0] -ne $previousVersion -or $fields[1] -ne $previousVersion) { throw "The first run reports package $($fields[0]) / binary $($fields[1]), not $previousVersion." }
if ($fields[3] -ne $installRoot) { throw "The first run used '$($fields[3])', not '$installRoot'." }
Remove-Item -LiteralPath $completePath
# The update step counts launches from a clean log: one for 1.0.0, one relaunch as 1.0.1.
Remove-Item -LiteralPath (Join-Path $data 'runs.log')
[pscustomobject]@{
    InstallRoot = $installRoot; Launcher = $launcher; Data = $data; Feed = $feed
    FeedFiles = @(Get-ChildItem -LiteralPath $feed -File | ForEach-Object Name); FirstRun = $runs[0]
}
