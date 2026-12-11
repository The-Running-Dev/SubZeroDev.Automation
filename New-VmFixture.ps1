#requires -Version 7.6
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9-]{0,14}$')][string]$VMName,
    # Every setting below except the credentials defaults to vm.defaults.json beside this script.
    [string]$IsoPath,
    [string]$FixtureDirectory,
    [Parameter(Mandatory)][pscredential]$AdminCredential,
    [Parameter(Mandatory)][pscredential]$StandardCredential,
    [string]$Edition,
    [string]$Checkpoint,
    [string]$SwitchName,
    [ValidateRange(4,64)][int]$MemoryGiB,
    [ValidateRange(64,512)][int]$DiskGiB,
    [ValidateRange(2,32)][int]$Processors
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'internal/VmSettings.ps1')
$defaults = Read-VmDefault
$IsoPath = Get-VmSetting $PSBoundParameters $defaults 'IsoPath' ''
$FixtureDirectory = Get-VmSetting $PSBoundParameters $defaults 'FixtureDirectory' ''
if (-not $IsoPath) { throw "No ISO. Pass -IsoPath, or set IsoPath in $vmDefaultsPath." }
if (-not $FixtureDirectory) { throw "No fixture folder. Pass -FixtureDirectory, or set FixtureDirectory in $vmDefaultsPath." }
$IsoPath = Resolve-SettingPath $IsoPath $PWD.Path
$FixtureDirectory = Resolve-SettingPath $FixtureDirectory $PWD.Path
$Edition = Get-VmSetting $PSBoundParameters $defaults 'Edition' 'Windows 11 Pro'
$Checkpoint = Get-VmSetting $PSBoundParameters $defaults 'Checkpoint' 'clean'
$SwitchName = Get-VmSetting $PSBoundParameters $defaults 'SwitchName' ''
$MemoryGiB = Get-VmSetting $PSBoundParameters $defaults 'MemoryGiB' 8
$DiskGiB = Get-VmSetting $PSBoundParameters $defaults 'DiskGiB' 96
$Processors = Get-VmSetting $PSBoundParameters $defaults 'Processors' 4
Write-Host ("Fixture '$VMName' in $FixtureDirectory from $IsoPath, edition '$Edition', checkpoint '$Checkpoint', " +
    "$MemoryGiB GiB memory, $DiskGiB GiB disk, $Processors processors, $($SwitchName ? "switch '$SwitchName'" : 'no network switch')")
if (-not $IsWindows -or -not ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Provision the fixture from an elevated Windows Hyper-V host.'
}
foreach ($credential in $AdminCredential,$StandardCredential) {
    if ($credential.UserName -notmatch '^[A-Za-z0-9_.-]{1,20}$' -or -not $credential.Password.Length) {
        throw 'Use an unqualified local guest account name and a nonempty password.'
    }
}
if ($AdminCredential.UserName -eq $StandardCredential.UserName) { throw 'The fixture needs two distinct accounts.' }
$iso = Get-Item -LiteralPath $IsoPath
if ($iso.PSIsContainer -or $iso.Extension -ne '.iso') { throw 'Supply a Windows 11 x64 installation ISO.' }
$parent = Get-Item -LiteralPath $FixtureDirectory
if (-not $parent.PSIsContainer) { throw 'FixtureDirectory must name an existing directory.' }
$homePath = Join-Path $parent.FullName $VMName
if ((Test-Path -LiteralPath $homePath) -or (Get-VM | Where-Object Name -eq $VMName)) {
    throw "VM or fixture path '$VMName' already exists. Choose a new name."
}
if ($SwitchName -and -not (Get-VMSwitch | Where-Object Name -eq $SwitchName)) { throw "Virtual switch '$SwitchName' does not exist." }
if (-not $PSCmdlet.ShouldProcess($homePath, "Create VM '$VMName' and checkpoint '$Checkpoint'")) { return }

. (Join-Path $PSScriptRoot 'internal/Unattend.ps1')
. (Join-Path $PSScriptRoot 'internal/Fixture.ps1')
. (Join-Path $PSScriptRoot 'internal/HyperV.ps1')
$directory = New-Item -ItemType Directory -Path $homePath
$vhd = Join-Path $directory.FullName "$VMName.vhdx"
$isoHash = (Get-FileHash -LiteralPath $iso.FullName).Hash
$mountedIso = $false
$mountedVhd = $false
try {
    $image = Get-DiskImage -ImagePath $iso.FullName
    if (-not $image.Attached) {
        $image = Mount-DiskImage -ImagePath $iso.FullName -StorageType ISO -PassThru
        $mountedIso = $true
    }
    $media = $image | Get-Volume
    if (@($media).Count -ne 1 -or -not $media.DriveLetter) { throw 'The ISO must expose one mounted volume with a drive letter.' }
    $wim = @('install.wim','install.esd' | ForEach-Object {
        $candidate = Join-Path "$($media.DriveLetter):\sources" $_
        if (Test-Path -LiteralPath $candidate) { $candidate }
    }) | Select-Object -First 1
    if (-not $wim) { throw 'The ISO contains no sources/install.wim or install.esd.' }
    $editions = @(Get-WindowsImage -ImagePath $wim | Where-Object ImageName -eq $Edition)
    if ($editions.Count -ne 1) { throw "The ISO must contain exactly one '$Edition' image." }
    $index = $editions[0].ImageIndex
    $null = New-VHD -Path $vhd -SizeBytes ($DiskGiB * 1GB) -Dynamic
    $vhdMount = Mount-VHD -Path $vhd -PassThru
    $mountedVhd = $true
    $disk = $vhdMount | Get-Disk
    if (@($disk).Count -ne 1 -or $disk.IsBoot -or $disk.IsSystem -or $disk.PartitionStyle -ne 'RAW') {
        throw 'Refusing to partition anything except the newly mounted empty fixture VHDX.'
    }
    Initialize-Disk -Number $disk.Number -PartitionStyle GPT
    $efi = New-Partition -DiskNumber $disk.Number -Size 260MB -AssignDriveLetter -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
    $null = Format-Volume -Partition $efi -FileSystem FAT32 -NewFileSystemLabel System -Confirm:$false
    $msr = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
    if (-not (Get-Partition -DiskNumber $disk.Number | Where-Object GptType -eq $msr)) {
        $null = New-Partition -DiskNumber $disk.Number -Size 16MB -GptType $msr
    }
    $windows = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter
    $null = Format-Volume -Partition $windows -FileSystem NTFS -NewFileSystemLabel Windows -Confirm:$false
    if (-not $windows.DriveLetter -or -not $efi.DriveLetter -or $windows.DriveLetter -eq $efi.DriveLetter) {
        throw 'The fixture EFI and Windows partitions need separate drive letters.'
    }
    $winRoot = "$($windows.DriveLetter):\"
    Expand-WindowsImage -ImagePath $wim -Index $index -ApplyPath $winRoot | Out-Null
    & bcdboot.exe (Join-Path $winRoot 'Windows') /s "$($efi.DriveLetter):" /f UEFI
    if ($LASTEXITCODE) { throw "bcdboot failed with exit code $LASTEXITCODE." }
    $panther = New-Item -ItemType Directory -Path (Join-Path $winRoot 'Windows\Panther') -Force
    $answer = New-FixtureAnswerFile $VMName $AdminCredential $StandardCredential
    [IO.File]::WriteAllText((Join-Path $panther.FullName 'unattend.xml'),$answer,[Text.UTF8Encoding]::new($false))
} finally {
    try { if ($mountedVhd) { Dismount-VHD -Path $vhd } }
    finally { if ($mountedIso) { Dismount-DiskImage -ImagePath $iso.FullName | Out-Null } }
}

$vmOptions = @{ Name = $VMName; Generation = 2; MemoryStartupBytes = $MemoryGiB * 1GB; VHDPath = $vhd; Path = $directory.FullName }
if ($SwitchName) { $vmOptions.SwitchName = $SwitchName }
$vm = New-VM @vmOptions
Set-VM -VM $vm -ProcessorCount $Processors -StaticMemory -AutomaticCheckpointsEnabled $false
Set-VMFirmware -VM $vm -EnableSecureBoot On -SecureBootTemplate MicrosoftWindows
Set-VMKeyProtector -VM $vm -NewLocalKeyProtector
Enable-VMTPM -VM $vm
$session = $null
try {
    Start-VM -VM $vm | Out-Null
    Write-Host "Waiting for Windows setup on $VMName."
    $session = Open-GuestSession $vm.Id $AdminCredential 1800
    $session = Wait-GuestSetup $session $vm.Id $AdminCredential 1800
    $initial = Get-GuestFixture $session $AdminCredential.UserName $StandardCredential.UserName $false
    Confirm-GuestLogon $session $StandardCredential
    $session = Switch-GuestDesktop $session $vm.Id $AdminCredential $AdminCredential $initial.Accounts.Administrator.Sid
    $session = Switch-GuestDesktop $session $vm.Id $AdminCredential $StandardCredential $initial.Accounts.Standard.Sid
    $fixture = Get-GuestFixture $session $AdminCredential.UserName $StandardCredential.UserName
    Invoke-Command -Session $session -ScriptBlock {
        $ErrorActionPreference = 'Stop'
        foreach ($file in 'Panther\unattend.xml','Panther\Unattend\unattend.xml','System32\Sysprep\unattend.xml') {
            $path = Join-Path $env:SystemRoot $file
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        }
        & shutdown.exe /s /t 2
        if ($LASTEXITCODE) { throw "Guest shutdown returned $LASTEXITCODE." }
    }
    $stopping = [Diagnostics.Stopwatch]::StartNew()
    while ((Get-VM -Id $vm.Id).State -ne 'Off') {
        if ($stopping.Elapsed.TotalMinutes -ge 5) { throw 'Fixture did not shut down before checkpoint creation.' }
        Start-Sleep -Seconds 2
    }
    Checkpoint-VM -VM $vm -SnapshotName $Checkpoint
    $manifestPath = Join-Path $directory.FullName 'fixture.json'
    [ordered]@{
        SchemaVersion = 1; VM = $VMName; VMId = "$($vm.Id)"; Checkpoint = $Checkpoint
        Edition = $Edition; IsoSha256 = $isoHash; ImageIndex = $index; Guest = $fixture
        Hardware = [ordered]@{ MemoryGiB = $MemoryGiB; DiskGiB = $DiskGiB; Processors = $Processors; SwitchName = $SwitchName }
        Created = [datetime]::UtcNow.ToString('o')
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $manifestPath
    Write-Host "Fixture manifest $manifestPath"
} catch {
    Write-Warning "Inspect the guest setup and its answer-file copies before sharing or reusing this fixture. Fixture path: $homePath"
    throw
} finally {
    if ($session) { Remove-PSSession -Session $session -ErrorAction SilentlyContinue }
}
