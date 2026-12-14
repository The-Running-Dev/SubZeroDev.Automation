# Results and Troubleshooting

[Back to the README](../README.md)

## Read a Run

After the runner acquires the VM lock and creates the run directory, it stages the inputs and assigns a unique run ID. It prints the host path to `run.json` at the end of the run. Failures before creating the run directory appear in the terminal.

| Path under `-ResultsDirectory` | Contents |
|---|---|
| `<run-id>/run.json` | Overall status, failure phase, VM and checkpoint, runner commit, host and guest versions, input SHA-256 hashes, step results, and errors |
| `<run-id>/host-scripts.json` | SHA-256 hashes of the host entry point and runner scripts |
| `<run-id>/guest-evidence/<account>/<step-id>/` | When available, `result.json`, `worker.log`, `msi.log`, `wizard.json`, and files written by hooks |
| `<run-id>/host-evidence/<step-id>/` | Host-captured prompt screenshots and any failure screenshot. A step that timed out also has `timeout.json`: the desktop's processes, recent guest events, the account's console host, and the step's output files |
| `<run-id>/inputs/` | Staged scenario, worker scripts, hooks, and exact package files |
| `<run-id>.zip` | Manifest and collected evidence. Inputs stay in the local run directory |

A run passes only when every configured step passes and the expected evidence is collected. Run failures are reported as terminating errors. A failed run can still produce a ZIP with partial evidence. In CI, publish results even when the runner command fails.

`Runner` names the commit of this repository that ran the scenario. `Source` says how it was found:

| `Source` | Meaning |
|---|---|
| `Git` | The runner ran from a git checkout. `Modified` is `true` when tracked files differed from that commit; untracked files are not counted |
| `Archive` | The runner ran from a `git archive` of the repository, which writes the commit into `internal/runner-commit.txt`. `Modified` is `null` because an archive cannot show later edits |
| `Unknown` | Neither applies: for example, a plain copy of the files, or a checkout that git refuses to read for the current account. `Commit` is `null` |

To stage the runner on another host, copy a `git archive` of a commit rather than the working folder, so `run.json` can name that commit. The SHA-256 of every staged package and script is under `InputSha256`.

Use `FailureKind` to start at the failing phase. `Fixture` covers restored guest and desktop preparation, `Staging` covers copying and verifying inputs, `Execution` covers interactive actions and assertions, and `Evidence` covers collection and packaging. Step results distinguish `Infrastructure`, `PromptMismatch`, `Assertion` and other `GuestFailure` cases. For a failed state assertion, the guest result includes its target, expected value, and observed value.

## Diagnose Common Failures

| Symptom | Check |
|---|---|
| Scenario file or package missing | Run from the app checkout or pass `-ScenarioPath`. Build or stage input files where that scenario expects them, then rerun `-ValidateOnly` |
| Hyper-V access or checkpoint error | Run on the host that owns the VM in an elevated PowerShell 7 shell. Check the exact VM and checkpoint names |
| PowerShell Direct connection fails | Start the VM, verify the guest administrator credential, and run the [PowerShell Direct check](setup.md#check-powershell-direct-and-create-the-checkpoint) |
| Guest misses the desktop or fails the token check | Confirm both guest profiles have completed first sign-in. Close other interactive sessions and verify local group membership and UAC policy |
| Prompt count differs | Read the step's expected sequence, host screenshots, and MSI log. Determine whether the package used the intended scope or whether another process requested elevation |
| Installer exit code differs | Open `msi.log` and the step's `NativeExitCode`. Only list an exit code as expected when it represents the outcome the scenario asserts |
| MSI wizard button is missing or ambiguous | Compare `WizardButtons` to the enabled names in the actual dialogs. Include the intended sequence and use labels from the fixture's language. Choose a wizard option, such as the install scope, with its radio label rather than a command-line property: `msiexec` uppercases property names, so it cannot set a private property such as `WixAppFolder` |
| Hook cannot find the app or control | Check the account, process name, installed path, and UI selector against the screenshot. If the launcher starts and exits before the app appears, have the hook wait for the real app process |
| Evidence collection failed | Check the error in `run.json` and inspect `C:\ProgramData\SubZeroDev.Automation\<run-id>\output` in the guest before another run restores the checkpoint |

Rerunning starts a new run from the selected checkpoint. If an interrupted run may contain useful evidence or a temporary sign-in configuration, inspect the guest before retrying. The runner does not replay a partially completed installer step within the same run.

For local checks that leave Hyper-V untouched, run `pwsh -NoProfile -File ./tests/Test-Runner.ps1` from the shared runner checkout. Use the [two-account smoke run](setup.md#run-the-smoke-test) to exercise a real fixture.
