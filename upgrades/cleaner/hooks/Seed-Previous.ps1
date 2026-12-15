param([Parameter(Mandatory)]$Context)
$ErrorActionPreference = 'Stop'
$script:AppName = 'SubZeroDev.Cleaner.App'
$script:InstallRoot = Join-Path $env:LOCALAPPDATA 'SubZeroDev.Cleaner'
$script:DataRoot = Join-Path $env:LOCALAPPDATA 'SubZeroDev\Cleaner'
$script:CanaryPath = Join-Path $script:DataRoot 'upgrade-canary.json'
function Get-InstalledVersion {
    $path = Join-Path $script:InstallRoot 'current\sq.version'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    [xml]$nuspec = Get-Content -LiteralPath $path -Raw
    $nuspec.DocumentElement.SelectSingleNode("*[local-name()='metadata']").SelectSingleNode("*[local-name()='version']").InnerText.Trim()
}
function Wait-Installed([int]$TimeoutSeconds = 180) {
    $app = Join-Path $script:InstallRoot 'current\SubZeroDev.Cleaner.App.exe'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $app -PathType Leaf)) {
        if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw "Cleaner was not installed at '$app' within $TimeoutSeconds seconds." }
        Start-Sleep -Seconds 2
    }
}
function Wait-ControlName([IntPtr]$Handle, [string]$AutomationId, [string]$Expected, [int]$TimeoutSeconds = 30) {
    $control = Find-AppControl -WindowHandle $Handle -AutomationId $AutomationId -TimeoutSeconds $TimeoutSeconds
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($control.Current.Name -ceq $Expected) { return $control }
        Start-Sleep -Milliseconds 500
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    throw "$AutomationId shows '$($control.Current.Name)', not '$Expected'."
}
function Close-App($Process) {
    $null = $Process.CloseMainWindow()
    if ($Process.WaitForExit(30000)) { return 'Closed' }
    Stop-Process -Id $Process.Id -Force
    'Forced'
}
function Start-Cleaner {
    $stub = Join-Path $script:InstallRoot 'SubZeroDev.Cleaner.exe'
    if (-not (Test-Path -LiteralPath $stub -PathType Leaf)) { throw "Missing launcher '$stub'." }
    $null = Start-Process -FilePath $stub
}
function Get-SessionApp {
    $session = (Get-Process -Id $PID).SessionId
    @(Get-Process -Name $script:AppName -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session)
}
Wait-Installed
$version = Get-InstalledVersion
$launchedBySetup = $false
# Setup may have started the app itself; use that window, otherwise start it.
$running = @(Get-SessionApp)
if ($running.Count) { $launchedBySetup = $true } else { Start-Cleaner }
$window = Wait-AppWindow -ProcessName $script:AppName -TimeoutSeconds 150
$status = Wait-ControlName $window.MainWindowHandle 'ElevationStatus' 'Running without administrator rights'
Save-DesktopScreenshot -Path (Join-Path $Context.OutputPath 'previous.png')
$close = Close-App $window
New-Item -ItemType Directory -Force -Path $script:DataRoot | Out-Null
$canary = [pscustomobject]@{ Purpose = 'Cleaner upgrade scenario canary'; PreviousVersion = $version; Token = [guid]::NewGuid().ToString() }
[IO.File]::WriteAllText($script:CanaryPath, ($canary | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
[pscustomobject]@{
    InstalledVersion = $version; LaunchedBySetup = $launchedBySetup; Status = $status.Current.Name; Close = $close
    DataFiles = @(Get-ChildItem -LiteralPath $script:DataRoot -Recurse -File | ForEach-Object { $_.FullName.Substring($script:DataRoot.Length + 1) })
}
