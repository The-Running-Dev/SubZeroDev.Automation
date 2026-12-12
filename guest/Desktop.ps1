function Wait-AppWindow([string]$ProcessName, [int]$TimeoutSeconds = 30, [int[]]$ExcludeProcessIds = @()) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $desktop = (Get-Process -Id $PID).SessionId
    do {
        $windows = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Where-Object {
            $_.ProcessName -eq $ProcessName -and $_.SessionId -eq $desktop -and $_.MainWindowHandle -ne 0 -and $_.Id -notin $ExcludeProcessIds
        })
        if ($windows.Count -gt 1) { throw "Multiple windows match '$ProcessName'." }
        if ($windows.Count -eq 1) { return $windows[0] }
        Start-Sleep -Milliseconds 250
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    throw "No matching '$ProcessName' window appeared."
}

function Find-AppControl([IntPtr]$WindowHandle, [string]$AutomationId, [string]$Name, [int]$TimeoutSeconds = 15) {
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    $automation = [Windows.Automation.AutomationElement]
    $root = $automation::FromHandle($WindowHandle)
    if (-not $AutomationId -and -not $Name) { throw 'Specify an AutomationId or exact Name.' }
    $selectors = @(
        if ($AutomationId) { [Windows.Automation.PropertyCondition]::new($automation::AutomationIdProperty,$AutomationId) }
        if ($Name) { [Windows.Automation.PropertyCondition]::new($automation::NameProperty,$Name) }
    )
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        foreach ($selector in $selectors) {
            $matches = $root.FindAll([Windows.Automation.TreeScope]::Descendants,$selector)
            if ($matches.Count -gt 1) { throw 'The selector is ambiguous within the app window.' }
            if ($matches.Count -eq 1) { return $matches[0] }
        }
        Start-Sleep -Milliseconds 250
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    throw "Control was not found (AutomationId '$AutomationId', Name '$Name')."
}

function Invoke-AppControl($Control) {
    if (-not $Control.Current.IsEnabled) { throw 'The selected control is disabled.' }
    $pattern = $Control.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern)
    try { $pattern.Invoke() }
    catch {
        # A button that raises a UAC prompt keeps its window busy while Windows switches to the secure
        # desktop, and UI Automation then reports E_UNEXPECTED although the click was delivered.
        # The caller must still check the click's effect, such as the prompt or a new window.
        $cause = $_.Exception
        while ($cause -and $cause.HResult -ne -2147418113) { $cause = $cause.InnerException }
        if (-not $cause) { throw }
        Write-Warning 'UI Automation reported E_UNEXPECTED after the click; check its effect.'
    }
}

function Copy-DesktopImage([string]$Path) {
    Add-Type -AssemblyName System.Drawing,System.Windows.Forms
    $screen = [Windows.Forms.SystemInformation]::VirtualScreen
    $image = [Drawing.Bitmap]::new($screen.Width,$screen.Height)
    try {
        $graphics = [Drawing.Graphics]::FromImage($image)
        try { $graphics.CopyFromScreen($screen.Left,$screen.Top,0,0,$image.Size) }
        finally { $graphics.Dispose() }
        $image.Save($Path,[Drawing.Imaging.ImageFormat]::Png)
    } finally { $image.Dispose() }
}

function Save-DesktopScreenshot([string]$Path, [int]$TimeoutSeconds = 30) {
    # While a UAC prompt or the lock screen holds the input desktop, and for a moment after it closes,
    # the screen cannot be copied and Windows reports an invalid handle. Wait for the desktop to return.
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { Copy-DesktopImage $Path; return }
        catch {
            $cause = $_.Exception
            while ($cause -and -not ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -eq 6)) { $cause = $cause.InnerException }
            if (-not $cause) { throw }
        }
        Start-Sleep -Milliseconds 500
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    throw "The desktop could not be captured for $TimeoutSeconds seconds. Another desktop, such as a UAC prompt or the lock screen, may still be active."
}
