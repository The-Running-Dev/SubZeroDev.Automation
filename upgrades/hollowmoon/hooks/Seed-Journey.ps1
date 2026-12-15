# Guest hook for the VM upgrade scenario. Runs in Windows PowerShell 5.1 under the standard account.
param([Parameter(Mandatory)]$Context)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$install = Join-Path $env:LOCALAPPDATA 'SubZeroDev.HollowMoon'
$dll = Join-Path $install 'current\SubZeroDev.HollowMoon.App.dll'
if (-not (Test-Path -LiteralPath $dll)) { throw "Setup did not install the game under $install." }
$installed = ([Diagnostics.FileVersionInfo]::GetVersionInfo($dll).ProductVersion -split '\+')[0]
if ($installed -ne $Context.Variables.PreviousVersion) { throw "Setup installed $installed; expected $($Context.Variables.PreviousVersion)." }

# Setup starts the game after installing it. Close it so the update starts from a quiet install.
$launched = $null
$deadline = [DateTime]::UtcNow.AddSeconds(30)
while (-not $launched -and [DateTime]::UtcNow -lt $deadline) {
    $launched = @(Get-Process SubZeroDev.HollowMoon.App -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path.StartsWith($install, [StringComparison]::OrdinalIgnoreCase) }) | Select-Object -First 1
    if (-not $launched) { Start-Sleep -Milliseconds 500 }
}
if ($launched) {
    $null = Wait-AppWindow -ProcessName SubZeroDev.HollowMoon.App -TimeoutSeconds 60
    Save-DesktopScreenshot (Join-Path $Context.OutputPath 'installed.png')
    if (-not $launched.CloseMainWindow() -or -not $launched.WaitForExit(30000)) { throw 'The installed game did not close.' }
}

# The smoke-test profile is the one --smoke-test loads after the update.
$data = [IO.Directory]::CreateDirectory((Join-Path $env:LOCALAPPDATA 'SubZeroDev\HollowMoon.SmokeTest')).FullName
Copy-Item -LiteralPath $Context.PackagePath -Destination (Join-Path $data 'journey.json')
[IO.File]::WriteAllText((Join-Path $data 'settings.json'), '{"Version":1,"Muted":true,"Gore":false,"Theme":"Light"}', [Text.UTF8Encoding]::new($false))
[pscustomobject]@{ Installed = $installed; SetupStartedGame = [bool]$launched; Profile = $data }
