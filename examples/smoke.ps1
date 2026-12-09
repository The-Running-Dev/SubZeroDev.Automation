param([Parameter(Mandatory)]$Context)

Save-DesktopScreenshot (Join-Path $Context.OutputPath 'desktop.png')
[pscustomobject]@{ AccountName = [Environment]::UserName; Desktop = (Get-Process -Id $PID).SessionId }
