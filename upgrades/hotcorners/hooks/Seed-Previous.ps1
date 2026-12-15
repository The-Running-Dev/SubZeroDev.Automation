param([Parameter(Mandatory)]$Context)
$ErrorActionPreference = 'Stop'
$script:AppName = 'SubZeroDev.HotCorners.App'
$script:InstallRoot = Join-Path $env:LOCALAPPDATA 'SubZeroDev.HotCorners'
$script:DataRoot = Join-Path $env:LOCALAPPDATA 'SubZeroDev\HotCorners'
$script:CanaryPath = Join-Path $script:DataRoot 'upgrade-canary.json'
function Get-InstalledVersion {
    $path = Join-Path $script:InstallRoot 'current\sq.version'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    [xml]$nuspec = Get-Content -LiteralPath $path -Raw
    $nuspec.DocumentElement.SelectSingleNode("*[local-name()='metadata']").SelectSingleNode("*[local-name()='version']").InnerText.Trim()
}
function Wait-Installed([int]$TimeoutSeconds = 180) {
    $app = Join-Path $script:InstallRoot 'current\SubZeroDev.HotCorners.App.exe'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $app -PathType Leaf)) {
        if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw "HotCorners was not installed at '$app' within $TimeoutSeconds seconds." }
        Start-Sleep -Seconds 2
    }
}
function Get-InstallProcesses {
    $root = $script:InstallRoot + '\'
    @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $null; try { $p = $_.Path } catch { }
        $p -and $p.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)
    })
}
function Get-SessionApp {
    $session = (Get-Process -Id $PID).SessionId
    @(Get-Process -Name $script:AppName -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session)
}
function Start-HotCorners {
    $stub = Join-Path $script:InstallRoot 'SubZeroDev.HotCorners.exe'
    if (-not (Test-Path -LiteralPath $stub -PathType Leaf)) {
        $top = @(Get-ChildItem -LiteralPath $script:InstallRoot -Filter *.exe -File | Where-Object Name -ne 'Update.exe')
        if ($top.Count -ne 1) { throw "Cannot find the launcher in '$script:InstallRoot': $(($top | ForEach-Object Name) -join ', ')." }
        $stub = $top[0].FullName
    }
    $null = Start-Process -FilePath $stub
    $stub
}
function Wait-AppRunning([int]$TimeoutSeconds = 90) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $apps = @(Get-SessionApp)
        if ($apps.Count -gt 1) { throw 'More than one HotCorners process is running.' }
        if ($apps.Count -eq 1) { return $apps[0] }
        Start-Sleep -Milliseconds 500
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    throw 'HotCorners did not start.'
}
function Get-AppWindowTitles([int]$ProcessId) {
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    $automation = [Windows.Automation.AutomationElement]
    $condition = [Windows.Automation.PropertyCondition]::new($automation::ProcessIdProperty, $ProcessId)
    @($automation::RootElement.FindAll([Windows.Automation.TreeScope]::Children, $condition) | ForEach-Object { $_.Current.Name })
}
function Open-Settings($Process) {
    # A second launch signals the running instance, which opens its settings window and exits itself.
    $launcher = Start-HotCorners
    $window = Wait-AppWindow -ProcessName $script:AppName -TimeoutSeconds 60
    if ($window.Id -ne $Process.Id) { throw 'The settings window belongs to a different process.' }
    if ($window.MainWindowTitle -ne 'Hot Corners Settings') { throw "The window is titled '$($window.MainWindowTitle)', not 'Hot Corners Settings'." }
    [pscustomobject]@{ Window = $window; Launcher = $launcher }
}
function Stop-App($Process) {
    $closed = $Process.CloseMainWindow()
    Start-Sleep -Seconds 2
    $Process.Refresh()
    $result = if ($closed) { 'SettingsClosed' } else { 'NoWindow' }
    if (-not $Process.HasExited) { Stop-Process -Id $Process.Id -Force; $result = "$result; stopped" }
    $null = $Process.WaitForExit(30000)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (@(Get-InstallProcesses).Count -and $timer.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 500 }
    $left = @(Get-InstallProcesses)
    if ($left.Count) { $names = ($left | ForEach-Object ProcessName) -join ', '; $left | Stop-Process -Force; $result = "$result; stopped helpers: $names" }
    $result
}
function Assert-NoUpdatePrompt($Process) {
    $titles = @(Get-AppWindowTitles $Process.Id)
    $bad = @($titles | Where-Object { $_ -match 'Update' })
    if ($bad.Count) { throw "The app showed an update window: $($bad -join ', ')." }
    $titles
}
Wait-Installed
$version = Get-InstalledVersion
$launchedBySetup = $false
$running = @(Get-SessionApp)
if ($running.Count) { $launchedBySetup = $true; $launcher = $null } else { $launcher = Start-HotCorners }
$app = Wait-AppRunning
Start-Sleep -Seconds 10
$app.Refresh()
if ($app.HasExited) { throw 'HotCorners exited within 10 seconds of starting.' }
$exePath = $app.Path
$fileVersion = (Get-Item -LiteralPath $exePath).VersionInfo.ProductVersion
$opened = Open-Settings $app
$titles = Assert-NoUpdatePrompt $app
Save-DesktopScreenshot -Path (Join-Path $Context.OutputPath 'previous.png')
$stop = Stop-App $opened.Window
$stillInstalled = Get-InstalledVersion
if ($stillInstalled -ne $version) { throw "The app changed the installed version to '$stillInstalled' by itself." }
New-Item -ItemType Directory -Force -Path $script:DataRoot | Out-Null
$canary = [pscustomobject]@{ Purpose = 'HotCorners upgrade scenario canary'; PreviousVersion = $version; Token = [guid]::NewGuid().ToString() }
[IO.File]::WriteAllText($script:CanaryPath, ($canary | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
[pscustomobject]@{
    InstalledVersion = $version; LaunchedBySetup = $launchedBySetup; Launcher = $launcher; ExeProductVersion = $fileVersion
    WindowTitles = $titles; Stop = $stop
    DataFiles = @(Get-ChildItem -LiteralPath $script:DataRoot -Recurse -File | ForEach-Object { $_.FullName.Substring($script:DataRoot.Length + 1) })
}
