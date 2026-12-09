# SubZeroDev.Automation

Run Windows desktop acceptance scenarios in a disposable Hyper-V guest. The
host uses PowerShell 7.6 LTS. The interactive worker uses the guest's
Windows PowerShell 5.1.

## Use It From An App Repository

Keep the scenario and its PowerShell hooks in the app repository. Have the
app's build stage its exact installer files beside the scenario for that run.
Check out this repository alongside the app at a pinned commit SHA. A CI job
can use a second checkout on a self-hosted Windows Hyper-V runner, and a
local operator can use the same pinned checkout. Adopt fixes by advancing
the pin. The app builds its own installers.

| App | Inputs and scenarios |
|---|---|
| Cleaner | Candidate MSI. Use separate machine and standard-user scenarios. Assert declined versus accepted prompts, installer exit code, MSI context, install paths and uninstall. Use guest hooks for the banner, cleanup seed, theme and app-driven elevation check. |
| HallowMoon | Candidate installer or game bundle. Use an MSI or EXE action for the package, or a hook for portable unpacking. A launch hook can check the first window and collect evidence. Keep movement, combat and campaign assertions in the game's own test code. |
| FileManager | Baseline and candidate MSI, plus the app's acceptance harness. Keep clean install and N → N+1 upgrade scenarios, and run the existing service, payload and persistence probes through guest hooks or script entry points. |

## Prepare A Fixture

Use a dedicated Windows 11 Generation 2 VM. Create a local administrator and a
separate standard user, complete both first sign-ins and dismiss any Windows
setup prompts, then take an offline checkpoint, conventionally named `clean`.
Leave the default UAC prompt policies enabled. Use the Hyper-V console, with
no competing RDP sessions or other operators. For scripted UAC credential
entry, the lab administrator must be the account selected on the credential
dialog, and its test password must consist of printable ASCII.

The runner assumes a prepared checkpoint. Provisioning Windows from an ISO,
initial user creation and app-specific fixture setup belong to fixture
preparation in this version. The runner restores the checkpoint before every
run. It uses temporary Winlogon autologon for account switches, clears the
password after sign-in, and tries again during cleanup if necessary. A failed
run leaves the VM available for inspection. Restoring it will discard the
guest's post-checkpoint state, so recover any local evidence first if collection
failed.

Run from an elevated host shell. Credentials are guest-local accounts. Pass a
`PSCredential` obtained interactively or supplied by the runner's secret store.
When using `Import-Clixml` on Windows, create the DPAPI-protected credential
file under the same host identity that runs the scenarios.

```powershell
pwsh -NoProfile -File ./Invoke-VmScenario.ps1 -ScenarioPath ./examples/smoke.psd1 -ValidateOnly

# After preparing your dedicated disposable VM:
$admin = Get-Credential -UserName TestAdmin -Message 'Guest administrator'
$standard = Get-Credential -UserName TestUser -Message 'Guest standard account'
./Invoke-VmScenario.ps1 -ScenarioPath ./examples/smoke.psd1 -VMName AppTest `
    -AdminCredential $admin -StandardCredential $standard -DisposableVm
```

## Define A Scenario

Use a `.psd1` with `SchemaVersion = 1`, `Name`, optional named `Packages`, and
an ordered `Steps` array. Files are relative to the scenario directory. Use
the included smoke scenario to check interactive desktop access first.

```powershell
@{
    SchemaVersion = 1
    Name = 'Candidate per-user install'
    Packages = @{ candidate = 'packages/candidate.msi' }
    Steps = @(
        @{ Id = 'install'; Account = 'Standard'; Action = 'InstallMsi'; Package = 'candidate'
           Arguments = 'ALLUSERS=2 MSIINSTALLPERUSER=1 /qb'; PromptAnswers = @(); ExpectedExitCodes = @(0) }
        @{ Id = 'registered'; Account = 'Standard'; Action = 'AssertMsi'; Package = 'candidate'
           Context = 'User'; InstallPath = '%LOCALAPPDATA%\Vendor\App\App.exe' }
        @{ Id = 'uninstall'; Account = 'Standard'; Action = 'UninstallMsi'; Package = 'candidate'
           Arguments = '/qb'; PromptAnswers = @(); ExpectedExitCodes = @(0) }
        @{ Id = 'removed'; Account = 'Standard'; Action = 'AssertMsi'; Package = 'candidate'
           Context = 'Absent'; InstallPath = '%LOCALAPPDATA%\Vendor\App\App.exe' }
    )
}
```

- An account is `Administrator` or `Standard`. `Integrity` defaults to
  `Limited`. A standard account running an `Elevated` step must expect
  `Credential` first and the worker verifies the resulting administrator SID.
- `InstallMsi`, `UninstallMsi` and `RunPackage` check the process exit code
  against `ExpectedExitCodes`. For `UninstallMsi` and `AssertMsi`, use a named
  MSI `Package` to read its product code, or supply `ProductCode` explicitly.
  `AssertMsi` checks the current user's and machine's registration contexts.
- `PromptAnswers` lists the exact expected sequence from `Yes`, `No`,
  `Cancel` and `Credential`. Its default is zero prompts. The host captures
  a screenshot before input, fails missing prompts, and cancels and fails on
  unexpected ones. The console handling assumes the prepared fixture's UAC
  dialogs and focus order.
- `WizardButtons` can list exact, ordered button names for an MSI's full
  wizard. The worker scopes matches to MSI windows on its desktop, skips
  disabled buttons, and fails if a requested button was missed.
- `Script` runs a trusted app-owned PowerShell hook with `-Context`. A hook
  throws on failed assertions and can return JSON-friendly observations. Use
  this for app launch assertions, service checks, UI Automation and custom
  installers. The provided guest helpers can wait for an app window, find an
  AutomationId or exact Name, invoke a control and capture the desktop.
  A hook that waits for a new window can use `LaunchSearch` to request a Start
  menu launch. Hooks should not call `exit`. Put supporting files in named
  packages and locate them under `$Context.PackagesDirectory`.

## Results

Each run receives its own ID and a host lock for the target VM. The results
directory contains `run.json`, a ZIP with normalized entry paths, guest
results and logs, host prompt screenshots, and hashes of the deployed inputs
and host scripts. Installers and hook source stay outside the evidence ZIP.
The runner reports failure if the guest task, prompt assertions, installer
assertions, or current run's evidence collection fails. Interrupted runs are
reproducible from the checkpoint and staged inputs. A partially completed
installer step is never replayed automatically.

To run the local checks without creating or changing any VM:

```powershell
pwsh -NoProfile -File ./tests/Test-Runner.ps1
```
