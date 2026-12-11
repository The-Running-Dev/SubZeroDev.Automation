# VM Host Defaults

[Back to the README](../README.md)

[vm.defaults.json](../vm.defaults.json) beside the scripts holds the settings that describe this Hyper-V host, so a run does not have to repeat them. It is committed with the scripts. There is no uncommitted per-host file.

Each setting is taken from the first of these that has it:

1. The parameter passed on the command line.
2. The field in `vm.defaults.json`.
3. The built-in default.

A value from the file works exactly as if it were passed as the parameter. A relative path is resolved from the current PowerShell directory, and a leading `~` is the home folder.

## Fields

| Field | Used by | Built-in default |
|---|---|---|
| `SchemaVersion` | All | Required. `1` |
| `VMName` | `Invoke-VmScenario.ps1` run and preflight, `Test-VmFixture.ps1` | None. Without it, `-VMName` is required |
| `Checkpoint` | `Invoke-VmScenario.ps1` run and preflight, `Test-VmFixture.ps1`, `New-VmFixture.ps1` | `clean` |
| `ResultsDirectory` | `Invoke-VmScenario.ps1` run, `Test-VmFixture.ps1` | `vm-results` |
| `IsoPath` | `New-VmFixture.ps1` | None. Without it, `-IsoPath` is required |
| `FixtureDirectory` | `New-VmFixture.ps1` | None. Without it, `-FixtureDirectory` is required |
| `Edition` | `New-VmFixture.ps1` | `Windows 11 Pro` |
| `SwitchName` | `New-VmFixture.ps1` | None: a disconnected fixture |
| `MemoryGiB` | `New-VmFixture.ps1` | `8`, from 4 to 64 |
| `DiskGiB` | `New-VmFixture.ps1` | `96`, from 64 to 512 |
| `Processors` | `New-VmFixture.ps1` | `4`, from 2 to 32 |

`New-VmFixture.ps1` never reads `VMName`: it always creates a new VM, so `-VMName` stays required. It records the memory, disk, processors and switch it used in the fixture's `fixture.json`.

The committed file sets only `Checkpoint`:

```json
{
  "SchemaVersion": 1,
  "Checkpoint": "clean"
}
```

## Rules

- An unknown field is an error, and names the known fields. Field names are case-sensitive.
- A value of the wrong type is an error that names the file and the field.
- The file is checked before any Hyper-V call, so a bad file changes nothing.
- Credentials never go in the file. `-AdminCredential` and `-StandardCredential` stay parameters.
- The file never weakens a refusal. `New-VmFixture.ps1` still refuses a VM name or fixture folder that already exists, and `-WhatIf` still builds nothing. A run or a qualification still needs `-DisposableVm` and an elevated host shell, and the target VM and checkpoint must each match exactly one.
- Validation mode (`-ValidateOnly`) does not read the file.
