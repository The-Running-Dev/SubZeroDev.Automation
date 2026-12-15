param([Parameter(Mandatory)]$Context)
$ErrorActionPreference = 'Stop'
$script:AppName = 'SubZeroDev.Media.App'
$script:InstallRoot = Join-Path $env:LOCALAPPDATA 'SubZeroDev.Media.Desktop'
$script:DataRoot = Join-Path $env:LOCALAPPDATA 'SubZeroDev.Media'
$script:CanaryPath = Join-Path $script:DataRoot 'upgrade-canary.json'
function Get-InstalledVersion {
    $path = Join-Path $script:InstallRoot 'current\sq.version'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    [xml]$nuspec = Get-Content -LiteralPath $path -Raw
    $nuspec.DocumentElement.SelectSingleNode("*[local-name()='metadata']").SelectSingleNode("*[local-name()='version']").InnerText.Trim()
}
function Wait-Installed([int]$TimeoutSeconds = 180) {
    $app = Join-Path $script:InstallRoot 'current\SubZeroDev.Media.App.exe'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $app -PathType Leaf)) {
        if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw "Media was not installed at '$app' within $TimeoutSeconds seconds." }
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
function Close-App($Process) {
    $null = $Process.CloseMainWindow()
    $result = 'Closed'
    if (-not $Process.WaitForExit(30000)) { Stop-Process -Id $Process.Id -Force; $result = 'Forced' }
    # Helper processes (decoder worker, agent) must be gone before the files can be replaced.
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (@(Get-InstallProcesses).Count -and $timer.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 500 }
    $left = @(Get-InstallProcesses)
    if ($left.Count) { $names = ($left | ForEach-Object ProcessName) -join ', '; $left | Stop-Process -Force; $result = "$result; stopped helpers: $names" }
    $result
}
function Start-Media {
    $stub = Join-Path $script:InstallRoot 'SubZeroDev.Media.Desktop.exe'
    if (-not (Test-Path -LiteralPath $stub -PathType Leaf)) {
        $top = @(Get-ChildItem -LiteralPath $script:InstallRoot -Filter *.exe -File | Where-Object Name -ne 'Update.exe')
        if ($top.Count -ne 1) { throw "Cannot find the launcher in '$script:InstallRoot': $(($top | ForEach-Object Name) -join ', ')." }
        $stub = $top[0].FullName
    }
    $null = Start-Process -FilePath $stub
    $stub
}
function Get-SessionApp {
    $session = (Get-Process -Id $PID).SessionId
    @(Get-Process -Name $script:AppName -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session)
}
function Select-AppControl($Control) {
    $Control.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
}
function Get-AboutVersion([IntPtr]$Handle) {
    Invoke-AppControl (Find-AppControl -WindowHandle $Handle -AutomationId 'SettingsButton' -TimeoutSeconds 90)
    Select-AppControl (Find-AppControl -WindowHandle $Handle -AutomationId 'AboutTab' -TimeoutSeconds 30)
    $control = Find-AppControl -WindowHandle $Handle -AutomationId 'VersionText' -TimeoutSeconds 30
    $control.Current.Name
}
Wait-Installed
$version = Get-InstalledVersion
$launchedBySetup = $false
# Setup may have started the app itself; use that window, otherwise start it.
$running = @(Get-SessionApp)
if ($running.Count) { $launchedBySetup = $true; $launcher = $null } else { $launcher = Start-Media }
$window = Wait-AppWindow -ProcessName $script:AppName -TimeoutSeconds 150
$about = Get-AboutVersion $window.MainWindowHandle
if ($about -ne "Version $version") { throw "About shows '$about', not 'Version $version'." }
Save-DesktopScreenshot -Path (Join-Path $Context.OutputPath 'previous.png')
$close = Close-App $window
$stillInstalled = Get-InstalledVersion
if ($stillInstalled -ne $version) { throw "The app changed the installed version to '$stillInstalled' by itself." }
New-Item -ItemType Directory -Force -Path $script:DataRoot | Out-Null
$canary = [pscustomobject]@{ Purpose = 'Media upgrade scenario canary'; PreviousVersion = $version; Token = [guid]::NewGuid().ToString() }
[IO.File]::WriteAllText($script:CanaryPath, ($canary | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
[pscustomobject]@{
    InstalledVersion = $version; LaunchedBySetup = $launchedBySetup; Launcher = $launcher; About = $about; Close = $close
    DataFiles = @(Get-ChildItem -LiteralPath $script:DataRoot -Recurse -File | ForEach-Object { $_.FullName.Substring($script:DataRoot.Length + 1) })
}
