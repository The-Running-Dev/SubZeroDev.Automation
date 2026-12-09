param([string]$StepData, [string]$OutputPath)

$ErrorActionPreference = 'Stop'
$pressed = [Collections.Generic.List[string]]::new()
$result = [ordered]@{ Status = 'Failed'; Pressed = $null; Error = $null }
try {
    $step = Get-Content -LiteralPath $StepData -Raw | ConvertFrom-Json
    if ((Get-Process -Id $PID).SessionId -ne $step.Desktop) { throw 'Unexpected desktop session.' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    $root = [Windows.Automation.AutomationElement]::RootElement
    $children = [Windows.Automation.TreeScope]::Children
    $descendants = [Windows.Automation.TreeScope]::Descendants
    $all = [Windows.Automation.Condition]::TrueCondition
    $timer = [Diagnostics.Stopwatch]::StartNew()
    foreach ($name in $step.WizardButtons) {
        $invoked = $false
        while ($timer.Elapsed.TotalSeconds -lt $step.TimeoutSeconds) {
            $installers = @(Get-Process -Name msiexec -ErrorAction SilentlyContinue | Where-Object SessionId -eq $step.Desktop)
            if ($installers.Count) {
                $buttons = @(foreach ($window in $root.FindAll($children,$all)) {
                    if ($window.Current.ProcessId -in $installers.Id) {
                        foreach ($element in $window.FindAll($descendants,$all)) {
                            $current = $element.Current
                            if ($current.IsEnabled -and -not $current.IsOffscreen -and
                                ($current.ClassName -eq 'Button' -or $current.ControlType -eq [Windows.Automation.ControlType]::Button) -and
                                $current.Name.Replace('&','') -eq $name) { $element }
                        }
                    }
                })
                if ($buttons.Count -gt 1) { throw "Multiple enabled MSI buttons match '$name'." }
                if ($buttons.Count -eq 1) {
                    $buttons[0].GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
                    $pressed.Add($name)
                    $invoked = $true
                    Start-Sleep -Seconds 2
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
