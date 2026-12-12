param([string]$OutputPath, [int]$Desktop, [int]$WaitSeconds = 25)
$ErrorActionPreference = 'Stop'
$timer = [Diagnostics.Stopwatch]::StartNew()
$point = [ordered]@{ Found = $false; Background = $false; Secure = $false; Activated = @(); Invoked = $false; Stable = $false; Adjusted = $false; InputDesktop = $null; Dialog = $null; Seconds = 0; Taskbar = @() }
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
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, IntPtr process);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint from, uint to, bool attach);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr window);
    [DllImport("user32.dll")] static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);
    [DllImport("user32.dll")] static extern void SwitchToThisWindow(IntPtr window, bool altTab);
    public static string Name() {
        IntPtr desktop = OpenInputDesktop(0, false, 0x0001);
        if (desktop == IntPtr.Zero) { return "inaccessible:" + Marshal.GetLastWin32Error(); }
        try { var name = new StringBuilder(256); int needed; return GetUserObjectInformation(desktop, 2, name, 512, out needed) ? name.ToString() : "unnamed"; }
        finally { CloseDesktop(desktop); }
    }
    // Activating the placeholder window is what tells Windows to show the waiting prompt; each stage gets past more of the foreground lock.
    public static bool Activate(IntPtr window, int stage) {
        if (stage == 0) {
            uint mine = GetCurrentThreadId();
            uint front = GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero);
            bool attached = front != 0 && front != mine && AttachThreadInput(mine, front, true);
            try { BringWindowToTop(window); return SetForegroundWindow(window); }
            finally { if (attached) { AttachThreadInput(mine, front, false); } }
        }
        if (stage == 1) {
            keybd_event(0x12, 0, 0, UIntPtr.Zero);
            try { return SetForegroundWindow(window); }
            finally { keybd_event(0x12, 0, 2, UIntPtr.Zero); }
        }
        SwitchToThisWindow(window, true);
        return true;
    }
}
"@
    $root = [Windows.Automation.AutomationElement]::RootElement
    $scope = [Windows.Automation.TreeScope]
    $property = [Windows.Automation.AutomationElement]::ClassNameProperty
    $button = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::Button)
    $lastRect = $null
    $stage = 0
    $activatedAt = 0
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
            $handle = [IntPtr]$dialog.Current.NativeWindowHandle
            if ($stage -lt 3 -and $handle -ne [IntPtr]::Zero -and ($stage -eq 0 -or $timer.Elapsed.TotalSeconds - $activatedAt -ge 3)) {
                $point.Activated += "$stage=$([SzaInputDesktop]::Activate($handle, $stage))"
                $activatedAt = $timer.Elapsed.TotalSeconds
                $stage++
                Start-Sleep -Milliseconds 400
                continue
            }
            $match = $null
            $others = [Collections.Generic.List[object]]::new()
            if ($taskbar) {
                $names = foreach ($element in $taskbar.FindAll($scope::Descendants, $button)) {
                    $current = $element.Current
                    if (-not $current.IsEnabled -or $current.IsOffscreen) { continue }
                    if (-not $match -and $current.Name.StartsWith($point.Dialog)) { $match = $element; continue }
                    $others.Add($current.BoundingRectangle)
                    "$($current.Name) @$([int]$current.BoundingRectangle.X),$([int]$current.BoundingRectangle.Width)"
                }
                $point.Taskbar = @($names)
            }
            if ($match) {
                $point.Found = $true
                # A taskbar button slides into place when it is added; only a rectangle that holds still is safe to click.
                $rect = $match.Current.BoundingRectangle
                $point.Stable = $null -ne $lastRect -and $rect.Equals($lastRect)
                $lastRect = $rect
                $point.Rect = "$([int]$rect.X),$([int]$rect.Y),$([int]$rect.Width),$([int]$rect.Height)"
                # The taskbar can report a newly flashing button over the slot of the button before it.
                $x = $rect.X
                $point.Adjusted = $false
                while ($others | Where-Object { [math]::Abs($_.X - $x) -lt $rect.Width / 2 -and [math]::Abs($_.Y - $rect.Y) -lt $rect.Height / 2 }) { $x += $rect.Width; $point.Adjusted = $true }
                $point.X = [int]($x + $rect.Width / 2)
                $point.Y = [int]($rect.Y + $rect.Height / 2)
                $invoke = $null
                if (-not $point.Invoked -and $match.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$invoke)) {
                    $invoke.Invoke()
                    $point.Invoked = $true
                    $activatedAt = $timer.Elapsed.TotalSeconds
                }
                # When nothing above brought the prompt forward, report a settled position for the host to click.
                if ($point.Stable -and $stage -ge 3 -and $timer.Elapsed.TotalSeconds - $activatedAt -ge 3) { break }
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
