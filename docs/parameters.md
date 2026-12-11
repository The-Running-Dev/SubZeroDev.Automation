# Runner Parameters

[Back to the README](../README.md)

## Command-Line Reference

`Invoke-VmScenario.ps1` has three modes. Validation reads the scenario and verifies its referenced files. Preflight checks a running fixture through PowerShell Direct without restoring its checkpoint. Run mode restores the checkpoint, executes the scenario, and collects evidence.

| Parameter | Mode | Type | Default or requirement |
|---|---|---|---|
| `-ScenarioPath` | All | String | `windows-vm.json` in the current PowerShell directory. Accepts JSON and PowerShell data files (`.psd1`) |
| `-ValidateOnly` | Validation | Switch | Selects validation mode. Prints the scenario name, ordered step IDs, and package names |
| `-Preflight` | Preflight | Switch | Checks Hyper-V devices, the checkpoint name, PowerShell Direct, guest UAC policy, local account membership, and initialized desktop profiles on the running fixture |
| `-VMName` | Run and preflight | String | `VMName` in [vm.defaults.json](vm-defaults.md), else required. Exact name of one local Hyper-V VM |
| `-Checkpoint` | Run and preflight | String | `Checkpoint` in [vm.defaults.json](vm-defaults.md), else `clean`. Exact name of one existing checkpoint on the target VM |
| `-AdminCredential` | Run and preflight | PSCredential | Required. Named local guest administrator with a nonempty password. Used for PowerShell Direct and administrator operations |
| `-StandardCredential` | Run and preflight | PSCredential | Required if any step uses `Account: Standard`. Must name a distinct guest-local standard user |
| `-DisposableVm` | Run | Switch | Required. Acknowledges that the runner restores the target VM and discards its post-checkpoint state |
| `-ResultsDirectory` | Run | String | `ResultsDirectory` in [vm.defaults.json](vm-defaults.md), else `vm-results`. A relative path is under the current PowerShell directory. Use an absolute path for a different output location |

Use unqualified local guest account names in both credentials. The runner accepts up to 20 letters, digits, periods, underscores or hyphens in an account name.

## Check a Running Fixture

With the VM already running, supply the VM name and credentials. This checks the current guest and the existence of the named checkpoint. A real run checks the guest again after restoring that checkpoint.

```powershell
& ../SubZeroDev.Automation/Invoke-VmScenario.ps1 -Preflight -VMName 'AppTest' `
    -AdminCredential $admin -StandardCredential $standard
```

## Validate the App's Default Scenario

From the app repository root, with the shared runner in a sibling checkout, stage the files named in `Packages` before validation.

```powershell
pwsh -NoProfile -File ../SubZeroDev.Automation/Invoke-VmScenario.ps1 -ValidateOnly
```

To select a separate scenario, name its file explicitly. Package and hook paths resolve relative to the selected scenario file.

```powershell
pwsh -NoProfile -File ../SubZeroDev.Automation/Invoke-VmScenario.ps1 `
    -ScenarioPath ./automation/upgrade.json -ValidateOnly
```

## Run With an Explicit Checkpoint

Open an elevated PowerShell shell on the Hyper-V host. The following example uses credentials obtained as shown in the [setup guide](setup.md#check-powershell-direct-and-create-the-checkpoint).

```powershell
& ../SubZeroDev.Automation/Invoke-VmScenario.ps1 `
    -ScenarioPath ./windows-vm.json `
    -VMName 'AppTest' `
    -Checkpoint 'clean' `
    -AdminCredential $admin `
    -StandardCredential $standard `
    -ResultsDirectory 'C:\VmEvidence\MyApp' `
    -DisposableVm
```

Use the [scenario reference](scenarios.md) for settings inside the JSON, such as account selection, timeouts, and expected installer behavior.
