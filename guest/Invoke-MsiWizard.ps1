param([string]$StepData, [string]$OutputPath)

$ErrorActionPreference = 'Stop'
$pressed = [Collections.Generic.List[string]]::new()
$result = [ordered]@{ Status = 'Failed'; Pressed = $null; Error = $null }
try {
    $step = Get-Content -LiteralPath $StepData -Raw | ConvertFrom-Json
    if ((Get-Process -Id $PID).SessionId -ne $step.Desktop) { throw 'Unexpected desktop session.' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class SzaWizardButton {
    [DllImport("user32.dll")] static extern IntPtr GetParent(IntPtr window);
    [DllImport("user32.dll")] static extern int GetDlgCtrlID(IntPtr window);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr window, int index);
    public static bool Click(IntPtr button) {
        IntPtr dialog = GetParent(button);
        int id = GetDlgCtrlID(button);
        return dialog != IntPtr.Zero && id != 0 && PostMessage(dialog, 0x0111, (IntPtr)(id & 0xFFFF), button);
    }
    // BS_RADIOBUTTON or BS_AUTORADIOBUTTON: an option in a group rather than a command.
    public static bool IsOption(IntPtr button) {
        int type = GetWindowLong(button, -16) & 0xF;
        return type == 4 || type == 9;
    }
    public static bool IsChecked(IntPtr button) {
        return SendMessage(button, 0x00F0, IntPtr.Zero, IntPtr.Zero) == (IntPtr)1;
    }
}
"@
    $root = [Windows.Automation.AutomationElement]::RootElement
    $children = [Windows.Automation.TreeScope]::Children
    $descendants = [Windows.Automation.TreeScope]::Descendants
    $all = [Windows.Automation.Condition]::TrueCondition
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $lastPage = $null
    foreach ($name in $step.WizardButtons) {
        $invoked = $false
        while ($timer.Elapsed.TotalSeconds -lt $step.TimeoutSeconds) {
            $installers = @(Get-Process -Name msiexec -ErrorAction SilentlyContinue | Where-Object SessionId -eq $step.Desktop)
            if ($installers.Count) {
                $buttons = @(foreach ($window in $root.FindAll($children,$all)) {
                    if ($window.Current.ProcessId -in $installers.Id) {
                        $elements = @($window.FindAll($descendants,$all) | Where-Object { -not $_.Current.IsOffscreen })
                        $page = (@("$($window.Current.NativeWindowHandle) $($window.Current.Name)") +
                            @($elements | ForEach-Object { "$($_.Current.AutomationId) $($_.Current.Name) $($_.Current.IsEnabled)" })) -join '|'
                        if ($page -eq $lastPage) { continue }
                        foreach ($element in $elements) {
                            $current = $element.Current
                            if ($current.IsEnabled -and -not $current.IsOffscreen -and
                                ($current.ClassName -eq 'Button' -or $current.ControlType -eq [Windows.Automation.ControlType]::Button) -and
                                $current.Name.Replace('&','') -eq $name) {
                                [pscustomobject]@{ Element = $element; Page = $page }
                            }
                        }
                    }
                })
                if ($buttons.Count -gt 1) { throw "Multiple enabled MSI buttons match '$name'." }
                $handle = if ($buttons.Count -eq 1) { [IntPtr]$buttons[0].Element.Current.NativeWindowHandle } else { [IntPtr]::Zero }
                if ($handle -ne [IntPtr]::Zero -and [SzaWizardButton]::IsOption($handle)) {
                    # Choosing an option leaves the dialog on its page, so the next label is looked for on the same page.
                    if (-not [SzaWizardButton]::IsChecked($handle) -and -not [SzaWizardButton]::Click($handle)) { throw "The MSI '$name' option could not be chosen." }
                    $chosen = [Diagnostics.Stopwatch]::StartNew()
                    while (-not [SzaWizardButton]::IsChecked($handle)) {
                        if ($chosen.Elapsed.TotalSeconds -ge 5) { throw "The MSI '$name' option did not become selected." }
                        Start-Sleep -Milliseconds 200
                    }
                    $pressed.Add($name)
                    $invoked = $true
                    break
                }
                if ($buttons.Count -eq 1) {
                    $invoke = $null
                    if ($buttons[0].Element.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$invoke)) { $invoke.Invoke() }
                    else {
                        # Windows Installer dialog buttons may not offer Invoke; tell the dialog the button was clicked.
                        $handle = [IntPtr]$buttons[0].Element.Current.NativeWindowHandle
                        if ($handle -eq [IntPtr]::Zero -or -not [SzaWizardButton]::Click($handle)) { throw "The MSI '$name' button could not be pressed." }
                    }
                    $lastPage = $buttons[0].Page
                    $pressed.Add($name)
                    $invoked = $true
                    break
                }
            }
            Start-Sleep -Milliseconds 500
        }
        if (-not $invoked) { throw "The MSI wizard did not expose an enabled '$name' button." }
    }
    $result.Status = 'Passed'
} catch { $result.Error = $_.Exception.Message }
finally {
    $result.Pressed = @($pressed.ToArray())
    $partial = Join-Path $OutputPath 'wizard.partial'
    $result | ConvertTo-Json | Set-Content -LiteralPath $partial -Encoding UTF8
    Move-Item -LiteralPath $partial -Destination (Join-Path $OutputPath 'wizard.json')
}
if ($result.Status -eq 'Passed') { exit 0 }
exit 1
