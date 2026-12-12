param([string]$OutputPath, [int]$Desktop, [int]$TimeoutSeconds, [string]$StepData)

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
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$search = if ($StepData) { "$((Get-Content -LiteralPath $StepData -Raw | ConvertFrom-Json).LaunchSearch)" } else { '' }
$emptyPattern = 'No results found for*' + [Management.Automation.WildcardPattern]::Escape($search) + '*'

# English Windows shows this line when the search index has not caught up with a new shortcut yet.
function Test-SearchEmpty([int]$SearchProcess) {
    if (-not $search) { return $false }
    try {
        $root = [Windows.Automation.AutomationElement]::RootElement
        $all = [Windows.Automation.Condition]::TrueCondition
        foreach ($window in $root.FindAll([Windows.Automation.TreeScope]::Children,$all)) {
            if ($window.Current.ProcessId -ne $SearchProcess) { continue }
            foreach ($element in $window.FindAll([Windows.Automation.TreeScope]::Descendants,$all)) {
                if ($element.Current.Name -like $emptyPattern) { return $true }
            }
        }
    } catch { }
    $false
}

# The host restarts a search by deleting the marker files, so each pass starts from what is on disk.
$timer = [Diagnostics.Stopwatch]::StartNew()
$emptyCheck = [Diagnostics.Stopwatch]::StartNew()
$searchProcess = 0
while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
    if (Test-Path -LiteralPath "$OutputPath\watch-start") {
        [uint32]$owner = 0
        $handle = [AutomationForeground]::GetForegroundWindow()
        if ($handle -ne [IntPtr]::Zero) {
            $null = [AutomationForeground]::GetWindowThreadProcessId($handle,[ref]$owner)
            $process = Get-Process -Id $owner -ErrorAction SilentlyContinue
            $started = Test-Path -LiteralPath "$OutputPath\start-open"
            if (-not $started -and $process -and $process.ProcessName -in 'StartMenuExperienceHost','SearchHost','SearchApp') {
                $null = New-Item -ItemType File -Path "$OutputPath\start-open" -Force
                $started = $true
            }
            if ($started -and $process -and $process.ProcessName -in 'SearchHost','SearchApp' -and -not (Test-Path -LiteralPath "$OutputPath\search-open")) {
                $searchProcess = $process.Id
                $null = New-Item -ItemType File -Path "$OutputPath\search-open" -Force
            }
        }
        if ($searchProcess -and $emptyCheck.Elapsed.TotalSeconds -ge 1 -and (Test-Path -LiteralPath "$OutputPath\search-open") -and
            -not (Test-Path -LiteralPath "$OutputPath\search-empty")) {
            $emptyCheck.Restart()
            if (Test-SearchEmpty $searchProcess) { $null = New-Item -ItemType File -Path "$OutputPath\search-empty" -Force }
        }
    } else { $searchProcess = 0 }
    Start-Sleep -Milliseconds 200
}
throw 'The Start menu or search window did not become the foreground window.'
