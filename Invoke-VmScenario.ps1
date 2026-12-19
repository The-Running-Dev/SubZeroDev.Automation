#requires -Version 7.6
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [string]$ScenarioPath = (Join-Path $PWD 'windows-vm.json'),
    [Parameter(Mandatory, ParameterSetName = 'Validate')][switch]$ValidateOnly,
    [Parameter(Mandatory, ParameterSetName = 'Preflight')][switch]$Preflight,
    # VMName, Checkpoint and ResultsDirectory default to vm.defaults.json beside this script.
    [Parameter(ParameterSetName = 'Run')][Parameter(ParameterSetName = 'Preflight')][string]$VMName,
    [Parameter(ParameterSetName = 'Run')][Parameter(ParameterSetName = 'Preflight')][string]$Checkpoint,
    [Parameter(Mandatory, ParameterSetName = 'Run')][Parameter(Mandatory, ParameterSetName = 'Preflight')][pscredential]$AdminCredential,
    [Parameter(ParameterSetName = 'Run')][Parameter(ParameterSetName = 'Preflight')][pscredential]$StandardCredential,
    [Parameter(Mandatory, ParameterSetName = 'Run')][switch]$DisposableVm,
    [Parameter(ParameterSetName = 'Run')][string]$ResultsDirectory
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'internal/Scenario.ps1')

$scenario = Read-Scenario $ScenarioPath
if ($ValidateOnly) {
    $scenario | Select-Object Name, @{n='StepIds';e={ @($_.Steps.Id) }}, @{n='Packages';e={ @($_.Packages.Keys) }}
    return
}

. (Join-Path $PSScriptRoot 'internal/VmSettings.ps1')
$defaults = Read-VmDefault
$VMName = Get-VmSetting $PSBoundParameters $defaults 'VMName' ''
$Checkpoint = Get-VmSetting $PSBoundParameters $defaults 'Checkpoint' 'clean'
$ResultsDirectory = Resolve-SettingPath (Get-VmSetting $PSBoundParameters $defaults 'ResultsDirectory' 'vm-results') $PWD.Path
if (-not $VMName) { throw "No VM name. Pass -VMName, or set VMName in $vmDefaultsPath." }
if (-not $Checkpoint) { throw 'Checkpoint must name a checkpoint.' }
Write-Host "VM '$VMName', checkpoint '$Checkpoint'$($Preflight ? '' : ", results under $ResultsDirectory")"
if (-not $IsWindows -or (-not $Preflight -and -not $DisposableVm)) { throw 'Run on the Windows Hyper-V host. Use -DisposableVm for a run.' }
if (-not ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'The host PowerShell process must be elevated.'
}
if ($scenario.Steps.Account -contains 'Standard' -and -not $StandardCredential) {
    throw 'This scenario needs a separate local standard-user credential.'
}
foreach ($credential in @($AdminCredential, $StandardCredential) | Where-Object { $_ }) {
    if ($credential.UserName -notmatch '^[A-Za-z0-9_.-]{1,20}$' -or -not $credential.Password.Length) {
        throw 'Use an unqualified local guest account name and a nonempty password.'
    }
}
if ($StandardCredential -and $AdminCredential.UserName -eq $StandardCredential.UserName) { throw 'The fixture needs two distinct accounts.' }

. (Join-Path $PSScriptRoot 'internal/HyperV.ps1')
. (Join-Path $PSScriptRoot 'internal/Fixture.ps1')
$target = Get-ScenarioTarget $VMName $Checkpoint
$vm = $target.VM
$snapshot = $target.Snapshot
$standardName = if ($StandardCredential) { $StandardCredential.UserName } else { '' }
if ($Preflight) {
    if ($vm.State -ne 'Running') { throw 'Start the fixture VM, then retry the read-only preflight.' }
    $virtual = Get-VirtualComputer $vm.Id
    foreach ($device in 'Msvm_Keyboard','Msvm_VideoHead','Msvm_SyntheticMouse') {
        if (-not (Get-CimAssociatedInstance -InputObject $virtual -ResultClassName $device)) {
            throw "Hyper-V did not expose fixture device '$device'."
        }
    }
    $session = New-PSSession -VMId $vm.Id -Credential $AdminCredential
    try {
        $guest = Get-GuestFixture $session $AdminCredential.UserName $standardName
        if ($StandardCredential) { Confirm-GuestLogon $session $StandardCredential }
        [pscustomobject]@{ Status = 'Passed'; VM = $vm.Name; Checkpoint = $snapshot.Name; Scenario = $scenario.Name; Guest = $guest }
    } finally { Remove-PSSession -Session $session }
    return
}
$runId = [guid]::NewGuid().ToString('N')
$directory = Join-Path $ResultsDirectory $runId
$guestRoot = "C:\ProgramData\SubZeroDev.Automation\$runId"
$mutex = [Threading.Mutex]::new($false, "Global\SubZeroDev.Automation.$($vm.Id)")
$locked = $false
$session = $null
$workspace = $false
$results = [Collections.Generic.List[object]]::new()
$errors = [Collections.Generic.List[string]]::new()
$started = Get-Date
$runner = Get-RunnerSource $PSScriptRoot
$sources = [ordered]@{}
$phase = 'Staging'
$failureKind = $null

try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] {
        $locked = $true
        throw 'A prior runner stopped mid-run. Inspect the VM and its evidence before retrying.'
    }
    if (-not $locked) { throw "Another runner owns VM '$VMName'." }
    $null = New-Item -ItemType Directory -Path $directory -Force
    $sourceDirectory = New-Item -ItemType Directory -Path (Join-Path $directory 'inputs')
    $guestDirectory = New-Item -ItemType Directory -Path (Join-Path $sourceDirectory 'guest')
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'guest') -Filter '*.ps1' -File) {
        Copy-Item -LiteralPath $file.FullName -Destination $guestDirectory.FullName
    }
    $scenarioFile = 'scenario' + [IO.Path]::GetExtension($scenario.Path).ToLowerInvariant()
    Copy-Item -LiteralPath $scenario.Path -Destination (Join-Path $sourceDirectory $scenarioFile)
    foreach ($step in $scenario.Steps) {
        if ($step.Script) { Copy-Item -LiteralPath $step.Script -Destination (Join-Path $guestDirectory.FullName "$($step.Id).hook.ps1") }
    }
    $packageDirectory = New-Item -ItemType Directory -Path (Join-Path $sourceDirectory 'packages')
    foreach ($key in $scenario.Packages.Keys) {
        $package = $scenario.Packages[$key]
        $folder = New-Item -ItemType Directory -Path (Join-Path $packageDirectory.FullName $key)
        Copy-Item -LiteralPath $package -Destination $folder.FullName
    }
    foreach ($file in Get-ChildItem -LiteralPath $sourceDirectory.FullName -File -Recurse) {
        $relative = [IO.Path]::GetRelativePath($sourceDirectory.FullName, $file.FullName).Replace('\', '/')
        $sources[$relative] = (Get-FileHash -LiteralPath $file.FullName).Hash
    }
    # Keep hashes of the host implementation with the per-run payload hashes.
    $hostHashes = [ordered]@{}
    foreach ($name in 'Invoke-VmScenario.ps1','internal/Scenario.ps1','internal/HyperV.ps1','internal/SessionTransition.ps1','internal/Fixture.ps1','internal/Settings.ps1','internal/VmSettings.ps1') {
        $hostHashes[$name] = (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot $name)).Hash
    }
    $hostHashes | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $directory 'host-scripts.json')

    $phase = 'Fixture'
    Restore-VMSnapshot -VMSnapshot $snapshot -Confirm:$false
    if ((Get-VM -Id $vm.Id).State -ne 'Running') { Start-VM -VM $vm | Out-Null }
    $session = Open-GuestSession $vm.Id $AdminCredential
    $guestInfo = Get-GuestFixture $session $AdminCredential.UserName $standardName
    if ($StandardCredential) { Confirm-GuestLogon $session $StandardCredential }
    $accounts = $guestInfo.Accounts
    $phase = 'Staging'
    Initialize-GuestRun $session $guestRoot $accounts
    $workspace = $true
    foreach ($file in Get-ChildItem -LiteralPath $sourceDirectory.FullName) {
        Copy-Item -LiteralPath $file.FullName -Destination "$guestRoot\input" -ToSession $session -Recurse
    }
    Confirm-GuestInputs $session $guestRoot $sources
    foreach ($step in $scenario.Steps) {
        Write-Host "[$($step.Id)] $($step.Account) / $($step.Integrity)"
        $account = $accounts.($step.Account)
        $phase = 'Fixture'
        $desktop = if (-not $step.FreshSignIn) { Get-GuestDesktop $session $account.Sid $step.ShellProcess }
        if (-not $desktop) {
            $credential = if ($step.Account -eq 'Administrator') { $AdminCredential } else { $StandardCredential }
            $session = Switch-GuestDesktop $session $vm.Id $AdminCredential $credential $account.Sid $step.ShellProcess $step.HoldShiftAtSignIn
            $desktop = Get-GuestDesktop $session $account.Sid $step.ShellProcess
        }
        $phase = 'Execution'
        $result = Invoke-ScenarioStep $session $vm.Id $guestRoot $directory $step $account $accounts.Administrator $desktop $AdminCredential $scenario.Variables
        $results.Add($result)
        if ($result.Status -ne 'Passed') { throw "Step '$($step.Id)' failed. See its result and evidence." }
        if ($step.SessionEnd) {
            . (Join-Path $PSScriptRoot 'internal/SessionTransition.ps1')
            try {
                $session = Complete-GuestSessionEnd $session $vm.Id $AdminCredential `
                    "$guestRoot/output/$($step.Account)/$($step.Id)" (Join-Path $directory "host-evidence/$($step.Id)") `
                    $step.SessionEnd $account.Sid
            } catch {
                $result.Status = 'Failed'; $result.FailureKind = 'SessionTransition'; $result.Error=$_.Exception.Message
                throw
            }
        }
    }
} catch {
    $failureKind = $phase
    $errors.Add($_.Exception.Message)
} finally {
    if ($session) {
        if ($workspace) {
            try {
                if ($session.State -ne 'Opened') {
                    Remove-PSSession -Session $session -ErrorAction SilentlyContinue
                    $session = Open-GuestSession $vm.Id $AdminCredential
                }
                Clear-GuestAutoLogon $session
                $guestEvidence = New-Item -ItemType Directory -Path (Join-Path $directory 'guest-evidence') -Force
                $collected = @('Administrator') + @(if ($StandardCredential) { 'Standard' })
                foreach ($collectedAccount in $collected) {
                    foreach ($skipped in Copy-GuestEvidence $session $guestRoot $collectedAccount $guestEvidence.FullName) {
                        $errors.Add("Evidence file could not be read: $skipped")
                    }
                }
                foreach ($result in $results | Where-Object Status -eq 'Passed') {
                    $relative = "$($result.Account)/$($result.Id)/result.json"
                    if (-not (Test-Path -LiteralPath (Join-Path $guestEvidence.FullName $relative) -PathType Leaf)) {
                        throw "The evidence copy omitted '$relative'."
                    }
                }
            } catch {
                if (-not $failureKind) { $failureKind = 'Evidence' }
                $errors.Add("Guest cleanup or collection failed. Evidence path in VM: $guestRoot. $($_.Exception.Message)")
            }
        }
        Remove-PSSession -Session $session -ErrorAction SilentlyContinue
    }
    try {
        if ($locked -and (Test-Path -LiteralPath $directory)) {
            $summary = [ordered]@{
                SchemaVersion = 1; RunId = $runId; Scenario = $scenario.Name; VM = $vm.Name; VMId = "$($vm.Id)"
                Checkpoint = $Checkpoint; Started = $started.ToUniversalTime().ToString('o')
                Finished = [datetime]::UtcNow.ToString('o'); HostPowerShell = "$($PSVersionTable.PSVersion)"
                Guest = Get-Variable guestInfo -ValueOnly -ErrorAction SilentlyContinue
                Runner = $runner; FailureKind = $failureKind
                InputSha256 = $sources; Steps = @($results.ToArray()); Errors = @($errors.ToArray())
                Status = if ($errors.Count -eq 0 -and $results.Count -eq $scenario.Steps.Count) { 'Passed' } else { 'Failed' }
            }
            $manifestPath = Join-Path $directory 'run.json'
            $archive = "$directory.zip"
            $summary | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $manifestPath
            try {
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                # The input manifest identifies packages, while the result archive contains evidence only.
                $files = @('run.json','host-scripts.json','host-evidence','guest-evidence')
                Write-EvidenceArchive $directory $archive $files
            } catch {
                $errors.Add("Evidence archive failed: $($_.Exception.Message)")
                $summary.Status = 'Failed'
                if (-not $summary.FailureKind) { $summary.FailureKind = 'Evidence' }
                $summary.Errors = @($errors.ToArray())
                $summary | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $manifestPath
            }
            Write-Host "Run $($summary.Status) $manifestPath"
        }
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}
if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
