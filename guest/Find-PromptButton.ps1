param([string]$OutputPath, [int]$Desktop, [int]$WaitSeconds = 25)
$ErrorActionPreference = 'Stop'
$timer = [Diagnostics.Stopwatch]::StartNew()
$point = [ordered]@{ Found = $false; Background = $false; Dialog = $null; Seconds = 0; Taskbar = @() }
try {
    if ((Get-Process -Id $PID).SessionId -ne $Desktop) { throw 'Unexpected desktop session.' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    $root = [Windows.Automation.AutomationElement]::RootElement
    $scope = [Windows.Automation.TreeScope]
    $property = [Windows.Automation.AutomationElement]::ClassNameProperty
    $button = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::Button)
    # A prompt raised behind other windows leaves this placeholder on the user's desktop and a flashing taskbar button.
    # A prompt already on the secure desktop leaves neither, so a short absence means there is nothing to bring forward.
    do {
        $dialog = $root.FindFirst($scope::Children, [Windows.Automation.PropertyCondition]::new($property,'$$$Secure UAP Dummy Window Class For Interim Dialog'))
        $taskbar = $root.FindFirst($scope::Children, [Windows.Automation.PropertyCondition]::new($property,'Shell_TrayWnd'))
        if ($dialog -and $dialog.Current.Name) {
            $point.Background = $true
            $point.Dialog = $dialog.Current.Name
            if ($taskbar) {
                $names = foreach ($element in $taskbar.FindAll($scope::Descendants, $button)) {
                    $current = $element.Current
                    if ($current.IsEnabled -and -not $current.IsOffscreen -and $current.Name.StartsWith($point.Dialog)) {
                        $rect = $current.BoundingRectangle
                        $point.Found = $true
                        $point.X = [int]($rect.X + $rect.Width / 2)
                        $point.Y = [int]($rect.Y + $rect.Height / 2)
                        break
                    }
                    $current.Name
                }
                $point.Taskbar = @($names)
            }
            if ($point.Found) { break }
        } elseif ($timer.Elapsed.TotalSeconds -ge 5) { break }
        Start-Sleep -Milliseconds 300
    } while ($timer.Elapsed.TotalSeconds -lt $WaitSeconds)
} catch {
    $point.Error = $_.Exception.Message
} finally {
    $point.Seconds = [math]::Round($timer.Elapsed.TotalSeconds, 1)
    $partial = "$OutputPath.partial"
    $point | ConvertTo-Json -Compress | Set-Content -LiteralPath $partial -Encoding UTF8
    Move-Item -LiteralPath $partial -Destination $OutputPath -Force
}
