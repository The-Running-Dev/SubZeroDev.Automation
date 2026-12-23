# SubZeroDev.Automation

Run install, launch, and uninstall acceptance tests for Windows apps in a disposable Hyper-V VM. One shared runner restores the VM, executes each step under the configured guest account, and collects logs, screenshots, and a machine-readable verdict. Each app owns its installer inputs, scenario JSON, and any PowerShell hooks.

The repository also holds shared release tooling for the same apps: `Initialize-ReleaseKey.ps1` reads the key list an app repository keeps in `.github/release-keys.json` and sets up the private keys its release workflows use in CI, such as signing and deploy keys. `Initialize-ReleaseApp.ps1` stores the credentials of the GitHub Apps the list names, which release jobs mint short-lived tokens with, and `Publish-RepositoryTree.ps1` pushes a folder to another repository with such a token. `Start-Release.ps1` then checks those credentials and the release version, starts the release workflow and watches the run. See [Release keys](docs/release-keys.md). In that workflow, `New-ReleasePackage.ps1` builds and signs the Velopack release from the app's `.github/release.json`, and `Publish-Release.ps1` publishes it to the app's release repository; see [Release packages](docs/release-packages.md).

## Quick Start

1. Prepare a dedicated Windows 11 VM on an elevated PowerShell 7.6+ Hyper-V host. Create the local test accounts, then save an offline checkpoint named `clean`. Follow the [VM setup guide](docs/setup.md).
2. Clone this repository and validate the included two-account smoke scenario.

   ```powershell
   git clone https://github.com/The-Running-Dev/SubZeroDev.Automation.git
   Set-Location SubZeroDev.Automation
   pwsh -NoProfile -File ./Invoke-VmScenario.ps1 -ScenarioPath ./examples/windows-vm.json -ValidateOnly
   ```

3. Run the [smoke test on your VM](docs/setup.md#run-the-smoke-test). After that, put `windows-vm.json` at your app repository root, build the packages it references, and run the shared script from the app checkout.

   ```powershell
   pwsh -NoProfile -File ../SubZeroDev.Automation/Invoke-VmScenario.ps1 -ValidateOnly
   ```

The script loads `windows-vm.json` from your current directory. Use `-ScenarioPath` for a separate install, upgrade, or uninstall scenario. A real run restores the selected checkpoint and discards guest changes made after it.

## Documentation

| Guide | What it covers |
|---|---|
| [VM setup](docs/setup.md) | Host prerequisites, Windows guest accounts, checkpoints, and the first smoke run |
| [Runner parameters](docs/parameters.md) | Every command-line parameter, defaults, validation mode, and invocation examples |
| [VM host defaults](docs/vm-defaults.md) | The committed `vm.defaults.json`: the host's VM name, checkpoint, and results folder, and how parameters override them |
| [App scenarios and hooks](docs/scenarios.md) | JSON fields, MSI and EXE actions, prompt expectations, and app-specific checks |
| [GitHub Actions](docs/ci.md) | Run acceptance from a trusted app workflow and collect evidence on a dedicated Hyper-V runner |
| [Results and troubleshooting](docs/results.md) | Evidence files, interpreting failures, and retrying a run |
| [Release keys](docs/release-keys.md) | One-time setup of the release signing keys, deploy keys and GitHub Apps an app lists in `.github/release-keys.json`: backup, Actions secret, deploy key, public-key files and App installation; publishing to another repository with an App token; then starting the release with `Start-Release.ps1` |
| [Admin sessions](docs/admin-session.md) | Running a whole admin procedure from a JSON file with `Invoke-AdminSession.ps1`: open a temporary session, run commands, requests and var-file edits that need it, and close it again whatever happens, with secrets kept off the screen |
| [New app setup](docs/app-deploy.md) | Doing an app repository's one-time deployment setup, secrets and release App together, with `Initialize-AppDeploy.ps1` |
| [Settings deploys](docs/settings-deploy.md) | Setting the shared OpenTofu credentials on each app repository's `infrastructure` environment from your User environment variables with `Initialize-SettingsDeploy.ps1` |
| [Repository secrets](docs/repository-secrets.md) | Keeping an app repository's secrets in Bitwarden Secrets Manager: the `.github/secrets.json` list of what it needs, checking the store against it and copying GitHub secrets from it with `Sync-RepositorySecrets.ps1`, and what stays manual |
| [Release packages](docs/release-packages.md) | Building, signing and checking an app's Velopack release with `New-ReleasePackage.ps1` from its `.github/release.json`, and publishing it with `Publish-Release.ps1` |
| [Docs template sync](docs/docs-template-sync.md) | Reporting which documentation projects have drifted from Docs-Template's `docs.ps1`, gate and homepage scripts with `Sync-DocsTemplate.ps1`, and opening a pull request in each |

Use the shared checkout on `main` during local iterations. CI can pin a known commit when it needs to reproduce an acceptance result. Both use the same app scenario.
