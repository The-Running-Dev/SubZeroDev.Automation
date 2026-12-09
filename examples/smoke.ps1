param([Parameter(Mandatory)]$Context)

$name = if ($Context.Variables.PSObject.Properties['ScreenshotName']) { $Context.Variables.ScreenshotName } else { 'desktop.png' }
Save-DesktopScreenshot (Join-Path $Context.OutputPath $name)
[pscustomobject]@{ AccountName = [Environment]::UserName; Desktop = (Get-Process -Id $PID).SessionId }
