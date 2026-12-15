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
$expected = $Context.Variables.CandidateVersion
$version = Get-InstalledVersion
if ($version -ne $expected) { throw "Installed version is '$version', not '$expected'." }
if (-not (Test-Path -LiteralPath $script:CanaryPath -PathType Leaf)) { throw 'The canary file did not survive the update.' }
if (Get-SessionApp) { throw 'Cleaner is still running before the post-update launch.' }
Start-Cleaner
$window = Wait-AppWindow -ProcessName $script:AppName -TimeoutSeconds 150
$status = Wait-ControlName $window.MainWindowHandle 'ElevationStatus' 'Running without administrator rights'
$path = $window.Path
Save-DesktopScreenshot -Path (Join-Path $Context.OutputPath 'upgraded.png')
$close = Close-App $window
$expectedRoot = Join-Path $script:InstallRoot 'current\'
if (-not $path.StartsWith($expectedRoot, [StringComparison]::OrdinalIgnoreCase)) { throw "The app ran from '$path', not under '$expectedRoot'." }
[pscustomobject]@{ InstalledVersion = $version; Status = $status.Current.Name; AppPath = $path; Close = $close; CanaryPresent = $true }
