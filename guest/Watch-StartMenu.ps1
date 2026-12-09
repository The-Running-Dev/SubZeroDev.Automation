param([string]$OutputPath, [int]$Desktop, [int]$TimeoutSeconds)

$ErrorActionPreference = 'Stop'
if ((Get-Process -Id $PID).SessionId -ne $Desktop) { throw 'Unexpected desktop session.' }
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class AutomationForeground {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr handle, out uint pid);
}
'@
$timer = [Diagnostics.Stopwatch]::StartNew()
$started = $false
while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
    if (Test-Path -LiteralPath "$OutputPath\watch-start") {
        [uint32]$owner = 0
        $handle = [AutomationForeground]::GetForegroundWindow()
        if ($handle -ne [IntPtr]::Zero) {
            $null = [AutomationForeground]::GetWindowThreadProcessId($handle,[ref]$owner)
            $process = Get-Process -Id $owner -ErrorAction SilentlyContinue
            if (-not $started -and $process -and $process.ProcessName -in 'StartMenuExperienceHost','SearchHost','SearchApp') {
                $null = New-Item -ItemType File -Path "$OutputPath\start-open" -Force
                $started = $true
            }
            if ($started -and $process -and $process.ProcessName -in 'SearchHost','SearchApp') {
                $null = New-Item -ItemType File -Path "$OutputPath\search-open" -Force
                return
            }
        }
    }
    Start-Sleep -Milliseconds 200
}
throw 'The Start menu or search window did not become the foreground window.'
