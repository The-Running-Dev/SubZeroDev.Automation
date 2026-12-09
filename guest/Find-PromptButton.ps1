param([string]$OutputPath, [int]$Desktop)
$ErrorActionPreference = 'Stop'
$point = @{ Found = $false }
try {
    if ((Get-Process -Id $PID).SessionId -ne $Desktop) { throw 'Unexpected desktop session.' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    $root = [Windows.Automation.AutomationElement]::RootElement
    $scope = [Windows.Automation.TreeScope]
    $property = [Windows.Automation.AutomationElement]::ClassNameProperty
    $dialog = $root.FindFirst($scope::Children, [Windows.Automation.PropertyCondition]::new($property,'$$$Secure UAP Dummy Window Class For Interim Dialog'))
    $taskbar = $root.FindFirst($scope::Children, [Windows.Automation.PropertyCondition]::new($property,'Shell_TrayWnd'))
    if ($dialog -and $taskbar -and $dialog.Current.Name) {
        foreach ($element in $taskbar.FindAll($scope::Descendants, [Windows.Automation.Condition]::TrueCondition)) {
            $current = $element.Current
            if ($current.ControlType -eq [Windows.Automation.ControlType]::Button -and
                $current.IsEnabled -and -not $current.IsOffscreen -and $current.Name.StartsWith($dialog.Current.Name)) {
                $rect = $current.BoundingRectangle
                $point = @{ Found = $true; X = [int]($rect.X + $rect.Width / 2); Y = [int]($rect.Y + $rect.Height / 2) }
                break
            }
        }
    }
} finally {
    $partial = "$OutputPath.partial"
    $point | ConvertTo-Json -Compress | Set-Content -LiteralPath $partial -Encoding UTF8
    Move-Item -LiteralPath $partial -Destination $OutputPath -Force
}
