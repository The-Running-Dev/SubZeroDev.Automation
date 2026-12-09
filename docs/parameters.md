# Runner Parameters

[Back to the README](../README.md)

## Command-Line Reference

`Invoke-VmScenario.ps1` has two modes. Validation reads the scenario and verifies its referenced input files. Run mode restores a checkpoint, executes the scenario, and collects evidence.

| Parameter | Mode | Type | Default or requirement |
|---|---|---|---|
| `-ScenarioPath` | Both | String | `windows-vm.json` in the current PowerShell directory. Accepts JSON and PowerShell data files (`.psd1`) |
| `-ValidateOnly` | Validation | Switch | Selects validation mode. Prints the scenario name, ordered step IDs, and package names |
| `-VMName` | Run | String | Required. Exact name of one local Hyper-V VM |
| `-Checkpoint` | Run | String | `clean`. Exact name of one existing checkpoint on the target VM |
| `-AdminCredential` | Run | PSCredential | Required. Named local guest administrator with a nonempty password. Used for PowerShell Direct and administrator operations |
| `-StandardCredential` | Run | PSCredential | Required if any step uses `Account: Standard`. Must name a distinct guest-local standard user |
| `-DisposableVm` | Run | Switch | Required. Acknowledges that the runner restores the target VM and discards its post-checkpoint state |
| `-ResultsDirectory` | Run | String | `vm-results` under the current PowerShell directory. Use an absolute path for a different output location |

Use unqualified local guest account names in both credentials. The runner accepts up to 20 letters, digits, periods, underscores or hyphens in an account name.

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
