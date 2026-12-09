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
                if ($buttons.Count -eq 1) {
                    $buttons[0].Element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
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
