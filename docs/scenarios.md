# App Scenarios and Hooks

[Back to the README](../README.md)

Put `windows-vm.json` at the app repository root and invoke the shared runner from that directory. Use `-ScenarioPath` to select a different file for a separate account, install scope, or upgrade. Package and hook paths are relative to the selected scenario file and must stay within its directory. If you keep the scenario in a subdirectory, stage its inputs under that subdirectory. Existing `.psd1` scenarios work through `-ScenarioPath`.

## Scenario Fields

An unknown top-level field is an error. Top-level field names are case-sensitive.

| Field | Required | Meaning |
|---|---|---|
| `SchemaVersion` | Yes | `1` |
| `Name` | Yes | Display name used in the run manifest |
| `Steps` | Yes | Ordered list of at least one step. The runner stops at the first failed step |
| `Packages` | When a step uses a package | Object mapping a name to a local file, such as `candidate` to `artifacts/candidate.msi`. Names may use up to 40 letters, digits, underscores or hyphens |
| `Variables` | No | App-specific values and nested objects available to hooks through `$Context.Variables`. Keep credentials out of these values |

### Step Fields

| Field | Default or requirement | Meaning |
|---|---|---|
| `Id` | Required | Unique step ID with up to 40 letters, digits, underscores or hyphens. Used in evidence paths |
| `Account` | Required | `Administrator` or `Standard` guest account |
| `Action` | Required | `InstallMsi`, `UninstallMsi`, `RunPackage`, `ApplyUpdate`, `AssertMsi`, `AssertState`, or `Script` |
| `Integrity` | `Limited` | `Limited` or `Elevated`. For a standard-user elevated step, list `Credential` as the first expected prompt. The guest worker checks the resulting administrator SID and elevated token |
| `Package` | Required for `InstallMsi`, `RunPackage` and `ApplyUpdate` | A key from `Packages`. `ApplyUpdate` needs a Velopack full `.nupkg`. Can also supply the product code source for `UninstallMsi` or `AssertMsi` |
| `Arguments` | Unset | A Windows command-line string for MSI or EXE execution. Supply installer switches and quote values containing spaces. Not allowed for `ApplyUpdate` |
| `ExpectedExitCodes` | `[0]` | Allowed signed 32-bit process exit codes for install, uninstall, EXE execution, or `Update.exe` in `ApplyUpdate`. Other codes fail the step |
| `PromptAnswers` | `[]` | Ordered list of expected UAC responses. Values are `Yes`, `No`, `Cancel` and `Credential`. Extra or missing prompts fail the step |
| `TimeoutSeconds` | `300` | Step timeout, from 1 to 7,200 seconds |
| `PromptWaitSeconds` | `15` | Time to allow for missing expected prompts after the task finishes, from 0 to 120 seconds, within the step timeout |
| `ProductCode` | Required for `UninstallMsi` or `AssertMsi` when `Package` is omitted | Braced MSI product GUID. Supply either this field or `Package` for these actions |
| `Context` | Required for `AssertMsi` | Expected registration context, `User`, `Machine`, or `Absent`. The query checks the executing user's and machine's MSI contexts |
| `InstallPath` | Unset | Optional path check for `AssertMsi`. Expands guest environment variables. Expects the path to be absent when `Context` is `Absent` |
| `InstallRoot` | Required for `ApplyUpdate` | Absolute guest path of the Velopack install root, the directory holding `Update.exe` and `current`. It may start with an environment variable, such as `%LOCALAPPDATA%\Vendor.MyApp`, expanded for the step's account |
| `ExpectedVersion` | Required for `ApplyUpdate` | Semantic version that the package holds and that `current\sq.version` must report after the update. Validation reads the package and refuses a mismatch |
| `PreservedFiles` | `[]` | `ApplyUpdate` only. Absolute guest paths of user data that must exist before the update and keep the same SHA-256 hash after it |
| `Script` | Required for `Script` action; optional otherwise | Relative path to an app-owned `.ps1` hook. When paired with a built-in action, the hook runs after that action's checks |
| `LaunchSearch` | Unset | Printable ASCII Start-menu search string, up to 100 characters. Pair it with a hook that waits for the application window. When English Windows shows "No results found" for the string, the runner closes the search and tries again up to five times, about 15 seconds apart |
| `WizardButtons` | `[]` | Ordered MSI button labels, with access-key ampersands omitted. Supported for MSI install and uninstall steps running directly under the selected account. The driver requires one enabled match for each label. A label that names a radio option, such as `Install just for you`, selects that option and stays on the page, so follow it with the button that leaves the page |
| `Assertions` | Required for `AssertState`; optional otherwise | Ordered read-only checks to run after the built-in action's exit code check and before its hook |
| `AssertionWaitSeconds` | `0` | Time to poll for the state checks to pass, up to 120 seconds and less than the step timeout |
| `FreshSignIn` | `false` | Restart the guest and sign the step's account in again before the step, even when its desktop is already up. Use it after a step changes something that applies at sign-in |
| `SessionEnd` | Unset | Limited `Script` steps only: `SignOut`, `Restart`, or `Shutdown`. After the hook succeeds, release its independent interactive task and verify the application's action. See the transition handshake below |
| `HoldShiftAtSignIn` | `false` | Hold the fixture VM's left Shift key across fresh sign-in and release it on success or failure. Requires `FreshSignIn: true` and `ShellProcess: explorer.exe`. Intended for a replacement shell's Shift escape; the app hook must verify the actual escape log. The runner temporarily sets Winlogon's `IgnoreShiftOverride` for its disposable automatic sign-in, preserving the original value and registry type for cleanup. This setting's current Windows behavior must be qualified by the native run |
| `ShellProcess` | `explorer.exe` | Process name that marks the account's desktop as ready. Set it when the app under test replaces the Windows shell, so the runner does not wait for Explorer |

### Actions

For `SessionEnd`, the hook prepares the application's confirmation UI and an independent interactive task, then returns without ending its own session. Write `transition-ready.json` into `OutputPath` with `Action`, UTC `Prepared`, and `Identity` containing the executing account's `sid`, token authentication `logon` ID, and UTC OS `boot` time. The runner validates that identity against the current logon and VM before creating `transition-go`. The task waits for that file, writes `transition-click.json` (`Action`, UTC `TriggeredUtc`), and invokes the real application control. The runner independently observes the original logon ending without a boot change, the boot time changing, or Hyper-V reaching `Off`, respectively. Missing observations or a mismatched receipt fail the step. Only after observing shutdown does it start the VM again for evidence collection; it never restarts the guest to qualify the application's restart. `host-evidence/<step>/session-transition.json` records the result. Use a following `FreshSignIn` step to return to a usable desktop.

| Action | Behavior |
|---|---|
| `InstallMsi` | Runs `msiexec /i` for the MSI in `Package` and captures a verbose log |
| `UninstallMsi` | Runs `msiexec /x` for the product identified by `ProductCode` or the MSI in `Package` and captures a verbose log |
| `RunPackage` | Runs the EXE in `Package` and waits for that process to exit. If a bootstrapper starts another process, use a hook to verify that installation actually completed |
| `ApplyUpdate` | Upgrades an installed Velopack app to the `.nupkg` in `Package` with `Update.exe --silent apply --norestart --package`, and keeps `velopack.log` as evidence. Before it runs, the package id must match the installed id, its version must equal `ExpectedVersion`, the installed version must differ, and every preserved file must exist. Afterwards the installed version must equal `ExpectedVersion` and every preserved file must be unchanged |
| `AssertMsi` | Checks registered installation context, and checks guest path presence when `InstallPath` is set |
| `AssertState` | Checks files, versions, registry values, services, and processes in the selected guest account |
| `Script` | Runs the specified hook and uses a thrown error as a failed assertion |

The host captures the screen before answering each tracked elevation prompt. If an extra prompt appears, the host attempts to cancel it and marks the step failed. For a declined install, pair the expected installer exit code and prompt with a subsequent `AssertMsi` step to verify that the product is absent.

### State Assertions

| `Type` | Fields | Check |
|---|---|---|
| `File` | `Path`, `State` | Literal file is `Present` or `Absent`. Guest environment variables in the path are expanded |
| `FileVersion` | `Path`, `Value` | Exact Windows file version string |
| `RegistryValue` | `Path`, `Name`, `Value` | Exact string or integer value in an `HKCU:\` or `HKLM:\` key |
| `Service` | `Name`, `State` | Service by its service name is `Running`, `Stopped`, or `Absent` |
| `Process` | `Name`, `State` | Exact process name without `.exe` in the step's desktop session. Expect `Present`, `Window`, or `Absent` |

For example, the following step waits up to 20 seconds for a service and checks an installed file. Pair a process-window assertion with `LaunchSearch` and an assertion wait long enough for the app to start.

```json
{
  "Id": "service-ready",
  "Account": "Administrator",
  "Action": "AssertState",
  "AssertionWaitSeconds": 20,
  "Assertions": [
    { "Type": "Service", "Name": "MyAppHost", "State": "Running" },
    { "Type": "File", "Path": "%ProgramFiles%\\Vendor\\MyApp\\MyAppHost.exe", "State": "Present" }
  ]
}
```

## Example Per-User Install and Launch

```json
{
  "SchemaVersion": 1,
  "Name": "Per-user install and launch",
  "Packages": { "candidate": "artifacts/candidate.msi" },
  "Variables": { "ProcessName": "MyApp" },
  "Steps": [
    {
      "Id": "install",
      "Account": "Standard",
      "Action": "InstallMsi",
      "Package": "candidate",
      "Arguments": "ALLUSERS=2 MSIINSTALLPERUSER=1 /qb",
      "PromptAnswers": [],
      "ExpectedExitCodes": [0]
    },
    {
      "Id": "registered",
      "Account": "Standard",
      "Action": "AssertMsi",
      "Package": "candidate",
      "Context": "User",
      "InstallPath": "%LOCALAPPDATA%\\Vendor\\MyApp\\MyApp.exe"
    },
    {
      "Id": "launch",
      "Account": "Standard",
      "Action": "Script",
      "LaunchSearch": "My App",
      "Script": "automation/assert-launch.ps1"
    }
  ]
}
```

The command-line properties and installed path in this example depend on the app's MSI. Use the actual path and scope switches your installer supports.

## Example Upgrade

Install the previous release, apply the candidate's full package, and check that the update kept the app's data. Build both releases with the shared release scripts, then stage the previous `Setup.exe` and the candidate's `-full.nupkg`.

```json
{
  "SchemaVersion": 1,
  "Name": "Upgrade from the previous release",
  "Packages": {
    "previous": "artifacts/previous/MyApp-1.4.0-win-stable-Setup.exe",
    "candidate": "artifacts/candidate/MyApp-1.5.0-win-stable-full.nupkg"
  },
  "Steps": [
    { "Id": "install-previous", "Account": "Standard", "Action": "RunPackage", "Package": "previous", "Arguments": "--silent" },
    { "Id": "seed", "Account": "Standard", "Action": "Script", "Script": "automation/seed-data.ps1" },
    {
      "Id": "upgrade",
      "Account": "Standard",
      "Action": "ApplyUpdate",
      "Package": "candidate",
      "InstallRoot": "%LOCALAPPDATA%\\MyApp",
      "ExpectedVersion": "1.5.0",
      "PreservedFiles": ["%APPDATA%\\Vendor\\MyApp\\settings.json"]
    },
    {
      "Id": "upgraded",
      "Account": "Standard",
      "Action": "AssertState",
      "Assertions": [{ "Type": "File", "Path": "%LOCALAPPDATA%\\MyApp\\current\\MyApp.exe", "State": "Present" }]
    }
  ]
}
```

`ApplyUpdate` applies the package directly, the way Velopack applies an update that the app has downloaded. It does not exercise the app's own update check or feed, because release builds read only their published feed. Test the app's update client in its own repository.

## Write an App Hook

Hooks run in Windows PowerShell 5.1 under the step's account and token. Accept `-Context`, throw on failed assertions, and return small JSON-compatible objects for observations. Write logs and screenshots to `$Context.OutputPath`. Let the guest worker handle the exit code and result file.

| Context property | Value |
|---|---|
| `Variables` | Scenario-level app variables |
| `Step` | Normalized configuration for the current step |
| `OutputPath` | Writable guest evidence directory for this step |
| `PackagePath` | Staged guest path for the current step's selected package, when applicable |
| `PackagesDirectory` | Guest root containing staged inputs in `<package-name>/<filename>` subpaths |

For the example above, create `automation/assert-launch.ps1`.

```powershell
param([Parameter(Mandatory)]$Context)

$window = Wait-AppWindow -ProcessName $Context.Variables.ProcessName -TimeoutSeconds 30
Save-DesktopScreenshot -Path (Join-Path $Context.OutputPath 'launched.png')
[pscustomobject]@{ ProcessName = $window.ProcessName; Title = $window.MainWindowTitle }
```

See [the desktop helpers](../guest/Desktop.ps1) for `Wait-AppWindow`, `Find-AppControl`, `Invoke-AppControl`, and `Save-DesktopScreenshot`. `Invoke-AppControl` continues with a warning when UI Automation reports `E_UNEXPECTED`, which happens when the click raises a UAC prompt, so check what the click should have changed. `Save-DesktopScreenshot` waits up to 30 seconds while a UAC prompt or the lock screen holds the input desktop. Stage companion scripts or fixtures as named packages so the hook can find them inside the VM.

## Apply the Pattern Across Apps

| App | Keep in the app repository |
|---|---|
| A desktop utility | Machine-wide and per-user MSI scenarios, expected prompt sequences, banner and cleanup assertions |
| A game | Installer or portable bundle, a smoke launch check, an upgrade from the previous release, and game-specific assertions |
| An app with a service | Baseline and candidate packages, clean-install and upgrade scenarios, and service recovery and persistence checks |

Use the [included smoke scenario](../examples/windows-vm.json) to qualify a fixture before introducing app-specific steps.
