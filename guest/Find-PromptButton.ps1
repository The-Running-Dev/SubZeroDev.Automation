param([string]$OutputPath, [int]$Desktop, [int]$WaitSeconds = 25)
$ErrorActionPreference = 'Stop'
$timer = [Diagnostics.Stopwatch]::StartNew()
$point = [ordered]@{ Found = $false; Background = $false; Secure = $false; Invoked = $false; Stable = $false; InputDesktop = $null; Dialog = $null; Seconds = 0; Taskbar = @() }
try {
    if ((Get-Process -Id $PID).SessionId -ne $Desktop) { throw 'Unexpected desktop session.' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class SzaInputDesktop {
    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr desktop);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetUserObjectInformation(IntPtr handle, int index, StringBuilder buffer, int length, out int needed);
    public static string Name() {
        IntPtr desktop = OpenInputDesktop(0, false, 0x0001);
        if (desktop == IntPtr.Zero) { return "inaccessible:" + Marshal.GetLastWin32Error(); }
        try { var name = new StringBuilder(256); int needed; return GetUserObjectInformation(desktop, 2, name, 512, out needed) ? name.ToString() : "unnamed"; }
        finally { CloseDesktop(desktop); }
    }
}
"@
    $root = [Windows.Automation.AutomationElement]::RootElement
    $scope = [Windows.Automation.TreeScope]
    $property = [Windows.Automation.AutomationElement]::ClassNameProperty
    $button = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::Button)
    $lastRect = $null
    $invokedAt = $null
    # A prompt raised behind other windows leaves this placeholder on the user's desktop and a flashing taskbar button.
    # Only a switch of the input desktop away from Default shows that the prompt is now in front.
    do {
        $point.InputDesktop = [SzaInputDesktop]::Name()
        if ($point.InputDesktop -ne 'Default') { $point.Secure = $true; break }
        $dialog = $root.FindFirst($scope::Children, [Windows.Automation.PropertyCondition]::new($property,'$$$Secure UAP Dummy Window Class For Interim Dialog'))
        $taskbar = $root.FindFirst($scope::Children, [Windows.Automation.PropertyCondition]::new($property,'Shell_TrayWnd'))
        if ($dialog -and $dialog.Current.Name) {
            $point.Background = $true
            $point.Dialog = $dialog.Current.Name
            $match = $null
            if ($taskbar) {
                $names = foreach ($element in $taskbar.FindAll($scope::Descendants, $button)) {
                    $current = $element.Current
                    if ($current.IsEnabled -and -not $current.IsOffscreen -and $current.Name.StartsWith($point.Dialog)) { $match = $element; break }
                    $current.Name
                }
                $point.Taskbar = @($names)
            }
            if ($match) {
                $point.Found = $true
                # A taskbar button slides into place when it is added; only a rectangle that holds still is safe to click.
                $rect = $match.Current.BoundingRectangle
                $point.Stable = $null -ne $lastRect -and $rect.Equals($lastRect)
                $lastRect = $rect
                $point.X = [int]($rect.X + $rect.Width / 2)
                $point.Y = [int]($rect.Y + $rect.Height / 2)
                $invoke = $null
                if (-not $point.Invoked -and $match.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$invoke)) {
                    $invoke.Invoke()
                    $point.Invoked = $true
                    $invokedAt = $timer.Elapsed.TotalSeconds
                }
                # When invoking does not bring the prompt forward, report a settled position for the host to click.
                if ($point.Stable -and (-not $point.Invoked -or $timer.Elapsed.TotalSeconds - $invokedAt -ge 6)) { break }
            }
        } elseif ($timer.Elapsed.TotalSeconds -ge 5) { break }
        Start-Sleep -Milliseconds 400
    } while ($timer.Elapsed.TotalSeconds -lt $WaitSeconds)
} catch {
    $point.Error = $_.Exception.Message
} finally {
    $point.Seconds = [math]::Round($timer.Elapsed.TotalSeconds, 1)
    $partial = "$OutputPath.partial"
    $point | ConvertTo-Json -Compress | Set-Content -LiteralPath $partial -Encoding UTF8
    Move-Item -LiteralPath $partial -Destination $OutputPath -Force
}
