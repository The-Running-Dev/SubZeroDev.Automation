# Upgrade scenarios

[Back to the README](../README.md)

Each folder holds a VM scenario that installs a published release of an app, seeds user data, upgrades it to the next release with the `ApplyUpdate` action, and checks that the data survived and the new version runs. The steps are `install-previous`, `seed-previous`, `apply-candidate` and `start-updated-app`. Every step runs as the standard guest account.

| Folder | App | Install root | Releases |
|---|---|---|---|
| `cleaner` | Cleaner 1.0.0-preview.1 to preview.2 | `%LOCALAPPDATA%\SubZeroDev.Cleaner` | `AbsoluteZeroDev/SubZeroDev.Cleaner.Releases` |
| `media` | Media 0.1.0-preview.2 to preview.3 | `%LOCALAPPDATA%\SubZeroDev.Media.Desktop` | `The-Running-Dev/SubZeroDev.Media.Releases` |
| `hotcorners` | HotCorners 1.0.0-preview.3 to preview.4 | `%LOCALAPPDATA%\SubZeroDev.HotCorners` | `The-Running-Dev/SubZeroDev.HotCorners.Releases` |
| `hollowmoon` | Hollow Moon 0.1.5 to 0.1.6 | `%LOCALAPPDATA%\SubZeroDev.HollowMoon` | `The-Running-Dev/SubZeroDev.HollowMoon.Releases` (0.1.5 only; take the 0.1.6 `full.nupkg` from the app's own release build) |

## Stage the packages

The packages are not in the repository. Put them beside `upgrade.json` at the paths in its `Packages` object: the previous release's `Setup.exe` under `previous/` and the candidate's `full.nupkg` under `candidate/`. Download them from the release repository and check each against the release's `SHA256SUMS` before a run. For example:

```powershell
gh release download v1.0.0-preview.3 -R The-Running-Dev/SubZeroDev.HotCorners.Releases -p '*-Setup.exe' -p SHA256SUMS -D upgrades/hotcorners/previous
gh release download v1.0.0-preview.4 -R The-Running-Dev/SubZeroDev.HotCorners.Releases -p '*-full.nupkg' -p SHA256SUMS -D upgrades/hotcorners/candidate
```

To test other versions, change the file names in `Packages`, the `PreviousVersion` and `CandidateVersion` variables, and `ExpectedVersion` in the `apply-candidate` step. Staged packages and `verdict.json` are ignored by git.

## Run

```powershell
./upgrades/Invoke-UpgradeRun.ps1 -ScenarioPath upgrades/hotcorners/upgrade.json
```

`Invoke-UpgradeRun.ps1` validates the scenario, prompts for the `TestAdmin` and `TestUser` passwords, checks the administrator password, restores the `clean` checkpoint and runs the scenario. It stops without touching the VM while a job of the Actions runner in `-RunnerRoot` is running. The result is written to `verdict.json` beside the scenario.

## What the runs prove

- `ApplyUpdate` applies the package directly. It bypasses the app's own update check and signature verification, so these scenarios test the package upgrade, not the in-app update flow.
- Data preservation is checked for the files listed in `PreservedFiles` (a canary file for Cleaner, Media and HotCorners; the journey and settings files for Hollow Moon). Other data is not compared.
- The apps that run in the tray or keep helper processes are stopped by the hooks after each check.
- A pass on one run does not rule out a flaky step. Rerun before trusting a single result.
