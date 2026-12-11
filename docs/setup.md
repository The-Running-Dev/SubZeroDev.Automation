# Set Up the Hyper-V Test VM

[Back to the README](../README.md)

## Host Prerequisites

- Use a Windows host with Hyper-V and the Hyper-V PowerShell module installed. Run PowerShell 7.6 LTS or later as an administrator on the machine that owns the VM. [Install Hyper-V on Windows](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/get-started/install-hyper-v)
- PowerShell Direct connects to the guest from its Hyper-V host. It does not depend on guest networking, SSH, or WinRM. The interactive worker uses Windows PowerShell 5.1 already present in the guest. [PowerShell Direct requirements](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/powershell-direct)
- For CI, use a self-hosted Windows runner on the Hyper-V host. Its service identity needs the same host permissions and access to the guest test credentials as a local operator.

From the elevated host shell, check the version, module, and access to the local hypervisor.

```powershell
$PSVersionTable.PSVersion
Get-Command Get-VM, Start-VM, Checkpoint-VM, Restore-VMSnapshot
Get-VM
```

## Prepare the Guest

1. Create a dedicated Generation 2 Windows 11 VM in Hyper-V Manager and install Windows. Configure Secure Boot and a virtual TPM for Windows 11. Use a fixture reserved for these runs so restoring its checkpoint cannot discard any other work. [Create a virtual machine in Hyper-V](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/get-started/create-a-virtual-machine-in-hyper-v)
2. Create two distinct guest-local accounts. For example, put `TestAdmin` directly in the local Administrators group and leave `TestUser` as a standard user. Use a named administrator account created for testing. The runner rejects the built-in Administrator account.
3. Leave the default Windows UAC settings in place, including the secure desktop and credential prompts for the standard user. Disable any preconfigured automatic sign-in before taking the checkpoint. If a scenario types the administrator password into a credential dialog, the dialog must already select `TestAdmin` and its password must use printable ASCII.
4. Sign in once as each account using the basic Hyper-V console, wait for the desktop and Start menu to finish initializing, and dismiss first-sign-in screens. Run the fixture with a single interactive desktop. Sign out of any RDP sessions, and keep the keyboard and mouse clear during a run.
5. Add any OS prerequisites that belong in the fixture. Leave the app under test absent for a clean install scenario. To test upgrades, use the clean fixture and install the baseline in the scenario, or deliberately create a separate checkpoint whose baseline state matches the test.

Use these steps for an existing VM. To build a dedicated fixture automatically from a Windows ISO, use the [fixture builder](#build-a-fixture-from-an-iso). The runner restores the supplied checkpoint at the start of each run.

## Check PowerShell Direct and Create the Checkpoint

With the guest running, test the same local administrator credential the runner will use. Enter an unqualified guest account name such as `TestAdmin`.

```powershell
$vmName = 'AppTest'
$admin = Get-Credential -UserName TestAdmin -Message 'Guest administrator'
$standard = Get-Credential -UserName TestUser -Message 'Guest standard account'

$session = New-PSSession -VMName $vmName -Credential $admin
try {
    Invoke-Command -Session $session -ScriptBlock {
        hostname
        $PSVersionTable.PSVersion
        Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' |
            Select-Object EnableLUA, ConsentPromptBehaviorAdmin, ConsentPromptBehaviorUser, PromptOnSecureDesktop
    }
} finally {
    Remove-PSSession -Session $session
}
```

The command should report the guest hostname. The runner expects `EnableLUA` and `PromptOnSecureDesktop` to be `1`, `ConsentPromptBehaviorAdmin` to be `5`, and `ConsentPromptBehaviorUser` to be `3`. Shut down the guest through Windows, then capture its offline state. Choose a separate checkpoint name if you already have a baseline you want to keep. [Hyper-V checkpoint documentation](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/checkpoints)

```powershell
Get-VM -Name $vmName | Select-Object Name, State   # Expect Off.
Checkpoint-VM -Name $vmName -SnapshotName clean
Get-VMSnapshot -VMName $vmName -Name clean
```

## Run the Smoke Test

From the shared runner checkout, use the same host shell and guest credentials. The example runs once under each account's limited token and captures each desktop.

```powershell
./Invoke-VmScenario.ps1 -ScenarioPath ./examples/windows-vm.json -VMName $vmName `
    -AdminCredential $admin -StandardCredential $standard -DisposableVm
```

Open `vm-results/<run-id>/run.json` and check for `Status: Passed` and both step results. The two desktop screenshots are under the Administrator and Standard folders in `guest-evidence`. See [results and troubleshooting](results.md) if either step fails.

For unattended runs, supply guest credentials from the host runner's secret store. On Windows, a credential exported with `Export-Clixml` can also be imported by the same Windows identity on the same host. Keep credential files outside the app repository and its evidence directory. [Windows credential export behavior](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/export-clixml)

## Build a Fixture From an ISO

Run `New-VmFixture.ps1` in an elevated PowerShell 7.6+ shell on the Hyper-V host. Use an x64 Windows 11 ISO containing the en-US edition you select, an existing host directory for the new fixture files, and a VM name that has never been used there.

```powershell
./New-VmFixture.ps1 -VMName AppFixture01 -IsoPath 'C:\Images\Windows11.iso' `
    -FixtureDirectory 'C:\VmFixtures' -AdminCredential $admin -StandardCredential $standard
```

| Parameter | Default or requirement |
|---|---|
| `-VMName` | Required. New VM and computer name starting with a letter, up to 15 letters, digits or hyphens |
| `-IsoPath` | `IsoPath` in [vm.defaults.json](vm-defaults.md), else required. Existing Windows 11 x64 installation ISO |
| `-FixtureDirectory` | `FixtureDirectory` in [vm.defaults.json](vm-defaults.md), else required. Existing parent directory on the host. A new named subdirectory holds the fixture |
| `-AdminCredential` | Required. New guest-local administrator and password |
| `-StandardCredential` | Required. Distinct guest-local standard user and password |
| `-Edition` | `Windows 11 Pro`. Image name from the ISO |
| `-Checkpoint` | `clean`. Name of the initial offline checkpoint |
| `-SwitchName` | Optional existing Hyper-V virtual switch. Omit for a disconnected fixture |
| `-MemoryGiB`, `-DiskGiB`, `-Processors` | `8`, `96`, and `4` |

Every parameter except `-VMName` and the credentials can come from [vm.defaults.json](vm-defaults.md) instead, and a parameter you pass wins over the file. The table gives the built-in defaults.
| `-WhatIf` | Check inputs and show the planned creation without staging the ISO or creating a VM |

The builder creates and partitions a fresh VHDX, applies the Windows image, enables Secure Boot and vTPM, and lets Windows process a local-account answer file. It completes both desktop sign-ins, clears the answer file from the guest, and shuts down before taking the checkpoint. `fixture.json` records the ISO hash, image index, and installed Windows build. ISO and first-boot behavior vary by Windows build. If provisioning stops, inspect the fixture and its answer-file copies before reuse or export. The answer file contains disposable guest test passwords until cleanup. [Windows Unattend local accounts](https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/unattend/microsoft-windows-shell-setup-useraccounts-localaccounts-localaccount)

## Qualify a Fixture

Start the dedicated fixture so the read-only preflight can verify PowerShell Direct and the guest accounts. The qualification command then runs the two-account smoke scenario and a deliberate missing-file failure from the checkpoint. Both must produce evidence, and the negative control must fail on the intended assertion.

```powershell
Start-VM -Name AppFixture01
./Test-VmFixture.ps1 -VMName AppFixture01 -AdminCredential $admin `
    -StandardCredential $standard -DisposableVm
```

`-VMName`, `-Checkpoint` and `-ResultsDirectory` default to [vm.defaults.json](vm-defaults.md), the same as for the runner, and the qualification hands the values it used to every run. Add `-AppScenario` with one or more app scenario paths to execute actual package checks on the same fixture after qualification. Run Cleaner's machine install and standard-user install as separate scenarios. Each invocation restores the checkpoint, including when a previous run is still in the guest. Use a separate fixture for qualification whenever another test or operator is using a VM.
