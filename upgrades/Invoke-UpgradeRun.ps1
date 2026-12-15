#requires -Version 7.6
<#
.SYNOPSIS
Runs one upgrade scenario on the disposable Hyper-V fixture, from its clean checkpoint.

.DESCRIPTION
Validates the scenario, prints a hash of every staged package, asks for both guest passwords, checks the
administrator password, restores the checkpoint and runs Invoke-VmScenario.ps1. The passwords are typed here and
never stored. The script stops without touching the VM while a Runner.Worker from the runner folder is running,
because that runner shares the fixture.

A summary (Scenario, Status, Evidence, Error) is written to verdict.json beside the scenario, and the console
transcript to the results folder, so a run started in a terminal can be checked afterwards.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ScenarioPath,
    [string]$VMName = 'SzaVerify01',
    [string]$Checkpoint = 'clean',
    [string]$ResultsDirectory = 'D:\VmEvidence\SzaVerify01-results',
    # Folder of the Actions runner that shares the VM. Nothing starts while one of its jobs is running.
    [string]$RunnerRoot = 'D:\actions-runner'
)
$ErrorActionPreference = 'Stop'
$automation = Split-Path -Parent $PSScriptRoot
$scenario = (Resolve-Path -LiteralPath $ScenarioPath).Path
$staging = Split-Path -Parent $scenario

$busy = @(Get-CimInstance Win32_Process -Filter "Name='Runner.Worker.exe'" |
    Where-Object { $_.ExecutablePath -like (Join-Path $RunnerRoot '*') })
if ($busy.Count) {
    Write-Host "STOPPED: the runner in $RunnerRoot has a job running (Runner.Worker $($busy.ProcessId -join ', ')). Nothing was changed."
    return
}

& (Join-Path $automation 'Invoke-VmScenario.ps1') -ScenarioPath $scenario -ValidateOnly | Out-Null
Write-Host "Valid: $scenario"
Get-ChildItem -LiteralPath $staging -Recurse -File -Include *.exe, *.nupkg, *.msi, *.json |
    ForEach-Object { Write-Host ('{0}  {1}' -f (Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant(), $_.FullName) }

$admin = Get-Credential -UserName TestAdmin -Message "Guest administrator on $VMName"
$standard = Get-Credential -UserName TestUser -Message "Guest standard account on $VMName"

# Check the administrator password first: Windows locks the account after repeated wrong passwords, and
# restoring the checkpoint resets it.
$vm = Get-VM -Name $VMName
if ($vm.State -ne 'Off') { Stop-VM -VM $vm -TurnOff -Force }
Restore-VMSnapshot -VMName $VMName -Name $Checkpoint -Confirm:$false
if ((Get-VM -Name $VMName).State -eq 'Off') { Start-VM -Name $VMName }
$timer = [Diagnostics.Stopwatch]::StartNew()
while ((Get-VMIntegrationService -VMName $VMName -Name Heartbeat).PrimaryStatusDescription -ne 'OK') {
    if ($timer.Elapsed.TotalMinutes -ge 10) { throw 'The guest heartbeat did not start within 10 minutes.' }
    Start-Sleep -Seconds 5
}
Start-Sleep -Seconds 60
$signedIn = $false
foreach ($attempt in 1..3) {
    try { Remove-PSSession (New-PSSession -VMId $vm.Id -Credential $admin -ErrorAction Stop); $signedIn = $true; break }
    catch { Write-Host "TestAdmin sign-in try ${attempt}: $($_.Exception.Message)"; Start-Sleep -Seconds 30 }
}
if (-not $signedIn) { Write-Host 'PASSWORD CHECK FAILED: TestAdmin was refused 3 times. No scenario ran.'; return }
Write-Host 'TestAdmin password accepted.'

$tag = [IO.Path]::GetFileNameWithoutExtension($scenario)
Start-Transcript -Path (Join-Path (Split-Path -Parent $ResultsDirectory) "$VMName-$tag-$(Get-Date -Format yyyyMMdd-HHmmss).log")
$before = @(Get-ChildItem -LiteralPath $ResultsDirectory -Directory | ForEach-Object FullName)
$status = 'Passed'; $message = ''
try {
    & (Join-Path $automation 'Invoke-VmScenario.ps1') -ScenarioPath $scenario -VMName $VMName -Checkpoint $Checkpoint -DisposableVm `
        -ResultsDirectory $ResultsDirectory -AdminCredential $admin -StandardCredential $standard
} catch { $status = 'Failed'; $message = $_.Exception.Message }
$new = Get-ChildItem -LiteralPath $ResultsDirectory -Directory | Where-Object FullName -notin $before |
    Sort-Object LastWriteTime | Select-Object -Last 1
Stop-Transcript
$verdict = [pscustomobject]@{ Scenario = $scenario; Status = $status; Evidence = $new.FullName; Error = $message }
Write-Host "`n===== Verdict"
$verdict | Format-List | Out-String -Width 300 | Write-Host
$verdict | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $staging 'verdict.json')
