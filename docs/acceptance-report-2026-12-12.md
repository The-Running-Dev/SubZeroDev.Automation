# SubZeroDev.Automation — Hyper-V live acceptance results

Host `beast`, fixture `SzaVerify01`. Report date 2026-12-12, updated 2026-12-13 for Cleaner Run S (check 9) and 2026-12-14 for the FileManager upgrade (check 7) and the caller's runner pin. All times are UTC, taken from each `run.json`.

## Verdicts

| # | Check | Verdict | Evidence ID |
|---|---|---|---|
| 1 | ISO provisioning (ISO → `clean` checkpoint) | **passed** | `D:\VMs\SzaVerify01\fixture.json` |
| 2 | Preflight against the live and restored guest | **passed** | gate inside every run below |
| 3 | Desktop smoke (admin + standard) | **passed** | `85ac301185494bae8ddd192519bab160` |
| 4 | Deliberate failure (negative control) | **passed** (failed as designed) | `2464583f9f4248f8971eba6d928126c0` |
| 5 | HollowMoon 0.1.5 per-user MSI | **passed** | `8efbe6af455f4825909c1cd691ef7d45` |
| 6 | FileManager clean-install bundle | **passed** | `e7ce4b2025fd4288b2cf650521ff4adb` |
| 7 | FileManager N → N+1 upgrade | **passed** (2026-12-14, after two hook fixes) | `7f58a754f25241fdaadedfd5854d38e4` |
| 8 | Cleaner Run M (machine-wide, M04–M28) | **passed** | `cdd5d15bdbc7439386378a331fc1736f` |
| 9 | Cleaner Run S (standard user, full wizard) | **passed** (2026-12-13, after fixes) | `05c97c28335e43fe92c238ec476aaa9b` |
| 10 | GitHub Actions caller — passing run | **passed** | Actions run 49006842016 |
| 11 | GitHub Actions caller — failing run | **passed** (failed as designed, evidence kept) | Actions run 49008595607 |

Every evidence ID is a folder, with a matching `.zip`, under `D:\VmEvidence\SzaVerify01-results\` on beast. The qualification pair sits under `qualification-24768518eb724ebda78c0f26eee87f17\smoke\` and `…\negative\`.

## Fixture

| Item | Value |
|---|---|
| VM | `SzaVerify01`, id `5c580108-0019-4624-80f9-af83a91d69af`, Generation 2, Secure Boot (MicrosoftWindows template), vTPM on |
| Hardware | 4 vCPU, 8 GiB, 96 GiB disk, no network switch |
| Windows | Windows 11 Pro, build **26300.9457**, image index 6, guest Windows PowerShell 5.1.26100.9444 |
| ISO SHA-256 | `BD4307DF32BC8AF33B39CCECB1174AEB345386630F89A2B86C7A4E36B55EA650` |
| Checkpoint | `clean`, Standard, created 2026-12-11 19:51:35Z. Every run below restored it. |
| Accounts | `TestAdmin` (S-1-5-21-459677383-558995070-1082647391-1000), `TestUser` (…-1001). Passwords were typed in for each run and never stored. |
| Answer-file check | An offline inspection before the checkpoint was accepted found no `unattend.xml`, `AutoAdminLogon` = 0, no Winlogon `DefaultPassword`, and setup flags cleared. The runner's fixture check repeats this on every run and refuses a guest with `AutoAdminLogon` = 1 or a `DefaultPassword` value. |
| Host | PowerShell 7.6.10 |

## Tested commits and packages

Before #24, `run.json` did not record the runner commit. For those local runs the commit below is the `main` commit that was live at the run's start, matched by merge time. The exception is Cleaner S: it ran from a `git archive` of the pull request heads, before they were merged. The Actions runs pin the commit explicitly.

| Check | Runner commit | App commit | Package SHA-256 |
|---|---|---|---|
| Qualification (3, 4) | `956eb031b321db3b00ed64fdede3f692654124a2` (#12) | — | — |
| HollowMoon (5) | `f0ce31c404d93e65471d639d72ccc6c0b47e4674` (#13) | HollowMoon v0.1.5 `e4fc0eb6df071ae517d500773825d65a186e9db9` | `candidate.msi` `BC4DF3EB5B506C4DEB8C88DF80988C2ED7F0A28901E8D462FD0505882F5343E3` |
| FileManager clean install (6) | `e181b7251fe1ab161156e70a5a8d3aa263afc2bb` (#15) | FileManager `7cccf9cb37a7a1c8f6ba08702354c998454357ab` | `fm-bundle.zip` `F570ECF6E24E5F1029E9262D50848336229DE88E16521B0EB4F03761AE3ADC4F` |
| Cleaner S (9) | `04328b0ad5b537aa2862717c123beef89d544a68` (#22 head, merged as `c4d50ed`) | MSI from Cleaner `0175ffe`; scenario `78dea5b` (#65 head, merged as `4446beb`) | `candidate.msi` `2FADC7301DD108D83B5DFA3C09A606F1550E8D6771F32750A9D84D892FB0CCB5` |
| FileManager upgrade (7) | `55b9250213e9debe6a2360504ec367a933d3d063` (#25, recorded in `run.json` `Runner`, not modified); the failed attempts used `a7ff1a2` (#24) | FileManager `eeacbcb` (#54 head, merged as `8827025`); N = 0.1.0, N+1 = 1.0.0 from the earlier bundle | `fm-bundle.zip` `679EDDBC2817B4A1D9C96DC5B8EC30CCDF75D06137586680780E2C2C90E4F6DB` |
| Cleaner M (8) | `b383d9458257e69165b5f29d9e29a6dcf66fe1c4` (#21) | Cleaner `0175ffe` | `candidate.msi` `2FADC7301DD108D83B5DFA3C09A606F1550E8D6771F32750A9D84D892FB0CCB5` |
| Actions runs (10, 11) | `b383d9458257e69165b5f29d9e29a6dcf66fe1c4` (pinned in `uses:` and `runner_ref`) | Caller `5356b732c706ec5cbaa4ad25053406bc003f765f` | built marker, below |

Each package was built or collected at the listed app commit, outside the user's own checkouts. The SHA-256 under `InputSha256` in each `run.json` matches the hash in this table.

Every earlier failed attempt of these checks used the same package hash as its passing run.

## Results

### 1–4. Qualification

- **Smoke, passed** (2026-12-11 19:54:03–20:05:43). `admin-desktop` ran as TestAdmin and `standard-desktop` as TestUser. Each ran in console session 1 with its own SID and a non-elevated token, and each saved a `desktop.png`. The manifest and ZIP are both present (ZIP 4,661,435 bytes).
- **Negative control, failed as designed** (20:05:43–20:16:13). The run reported `FailureKind: Execution`. Step `missing-file` reported `FailureKind: Assertion` (expected Present, actual Absent) and still produced its own ZIP.

### 5. HollowMoon — passed

Run 2026-12-11 21:58:53–22:11:26, 8 steps covering install, smoke test, launch and removal. The one earlier attempt (`38cf0304`) was given an invalid guest credential, so no step ran.

### 6. FileManager clean install — passed

Run 2026-12-12 10:15:28–10:25:25, 1 step (`run-on-vm.ps1 -DisposableVm -NoPrerequisiteInstall`). Earlier attempts:

- `07424934`: invalid guest credential, so no step ran.
- `835bac00`: `clean-install` failed with GuestFailure, before the runner fixes #14–#15.

### 7. FileManager upgrade — passed (2026-12-14, after two hook fixes)

Passing run `7f58a754f25241fdaadedfd5854d38e4`, 2026-12-14 12:48:04–13:22:49, 1 step (`clean-install-and-upgrade`, TestAdmin, elevated), Status Passed, task exit 0.

- **Guest outcome** (`outcomes.json`): `clean-install` Passed (40 passed, 0 failed, 3 not run); `upgrade` Passed: "Selected installed-MSI scenarios passed with synthetic durable jobs. S18 remains incomplete." The log confirms the bundled PowerShell 7.7.1 and Python 3.13.17 were used. The step took about 35 minutes.
- **Evidence:** `outcomes.json`, `fm-results.zip` (126 entries, SHA-256 `3754BFC185B00BAD28B6D3EFEC016111FE86AB7CA405C166B70FCD230017B157`), the timestamped `run-on-vm.log` (60 lines) and `result.json`, under `guest-evidence\Administrator\clean-install-and-upgrade\`. The hook's short work folder kept every path under the limit.
- **Collision before it (2026-12-13).** A second rerun at 17:13Z never started its scenario. Another session's WindowManager acceptance job (Actions run 49134440872) took the `beast-hyperv` runner at 17:13:22, while the guest passwords were being typed. 14 seconds later this run's password pre-check restored SzaVerify01 to `clean`, before that job's own restore at 17:15, then signed in three times as TestAdmin while the job's guest started. The scenario runner's VM lock then refused this run. That job failed at about 18:00 on a product check ("Coexistence: starts-beside-explorer"), not on sign-in. The launch script now checks the runner again after the password prompts and holds the same VM lock through its restore and sign-in check.

The attempts before it:

Run `2493f6dd57e64e6bba815fb4b6cebc40`, 2026-12-13 13:25:06–14:26:59, same step: passed in the guest, evidence collection failed.

- **What unblocked it.** The guest has no network, PowerShell 7 or Python. FileManager #54 lets the VM bundle carry offline zips of PowerShell 7.7.1 and the Python 3.13.17 embeddable package, each checked against its published SHA-256. `run-on-vm.ps1` uses them first and passes the candidate MSI's ProductVersion (1.0.0) as `-UpgradeVersion`. N (`baseline.msi`, 0.1.0) was already in the bundle.
- **Guest outcome** (`outcomes.json`): `clean-install` Passed (40 passed, 0 failed, 3 not run); `upgrade` Passed: "Selected installed-MSI scenarios passed with synthetic durable jobs." The log confirms that the bundled PowerShell and Python were used.
- **Why the run is Failed.** After both parts passed, `run-on-vm.ps1` ran `Compress-Archive` on its results. The results were under the runner's output folder, and the upgrade evidence nests deep enough to pass Windows PowerShell 5.1's 260-character path limit. The archive failed, and so did the host's copy of two upgrade log files. The run reports `FailureKind: Execution`.
- **Fix.** The scenario hook now works in a short folder (`C:\fmr-<time>`) and returns only `outcomes.json`, `fm-results.zip` and the console log. It also treats a non-zero exit as a failure. The fix passed a local Windows PowerShell 5.1 test with stub bundles, and the scenario re-validated on beast.
- **Rerun `705e6fbf398a41bfa5b1b31e9f24eccc`** (15:50:15–17:03:53Z, same bundle `679EDDBC…E6DB`, runner a7ff1a2) was **Failed, FailureKind Infrastructure: "The interactive step timed out."** The step's limit was 3600 s. In the first run the same step took about 52 minutes before the archive error, so the guest work runs close to the limit. The console log was buffered and stopped at 4096 bytes, partway through the clean-install checks. That part matches the first run (signature check Failed as expected, all install, uninstall and data-removal checks Passed), so the log does not show where the extra time went. The host failure screenshot is black, because the step runs hidden.
- **Second fix, re-run as `7f58a754…` (passed, above).** The step limit is now 7200 s, the scenario maximum. The hook writes the log one timestamped line at a time, so a timeout still shows how far the run got. Re-tested locally with the stub bundles, re-validated on beast (hook SHA-256 `F6F00580…40A8`).
- The MSI payload signature check reports `Administrative extract exited 1603`. By design, FileManager downgrades this check to NotRun until there is a production certificate.

### 8. Cleaner Run M — passed (shared runner)

Run 13, 2026-12-12 15:25:27–15:41:51, 15 steps (M04–M28), all passed:

- M25 answered No to the UAC prompt, then OK in the wizard, and exited with 1603 as expected.
- M26 answered Yes and exited with 0.

Runs 1–12 failed. Run 1 was given an invalid guest credential. Runs 2–12 failed on runner defects, not on Cleaner, and each defect was fixed on the runner and merged before the next attempt:

| Run | Evidence ID | Start (UTC) | Runner at start | Failed step | Next runner fix merged |
|---|---|---|---|---|---|
| 1 | `c3992c71…` | 12-11 20:48 | `f0ce31c` | none run: Fixture, "The credential is invalid." | — |
| 2 | `f9b9d613…` | 12-11 21:20 | `f0ce31c` | M04-decline-install, Infrastructure | #14 `dc0d055` |
| 3 | `7b7b6b39…` | 12-12 09:19 | `dc0d055` | M04-decline-install, Infrastructure | #15 `e181b72` |
| 4 | `ca6a6827…` | 09:41 | `e181b72` | M04-decline-install, Infrastructure | #16 `57abb1f` |
| 5 | `e5910dd6…` | 10:44 | `57abb1f` | M04-decline-install, Infrastructure | #17 `ec168d0` |
| 6–8 | `48ef93a9…`, `20889a6c…`, `0eb6f452…` | 11:16–12:15 | `ec168d0` | M21-restart-credential, GuestFailure | #18 `448a3e0` |
| 9 | `c86d03ef…` | 12:52 | `448a3e0` | M25-decline-uninstall, Infrastructure | — |
| 10 | `ee231574…` | 13:23 | `448a3e0` | M17-standard-launch, GuestFailure | #19 `aa7497b` |
| 11 | `2c83c17b…` | 13:48 | `aa7497b` | M07-admin-launch-declined, GuestFailure | #20 `414f4e2` |
| 12 | `db24df19…` | 14:05 | `414f4e2` | M25-decline-uninstall, Infrastructure | #21 `b383d94` |
| 13 | `cdd5d15b…` | 15:25 | `b383d94` | — (Passed) | — |

### 9. Cleaner Run S — passed (2026-12-13, after a Cleaner fix and a runner fix)

Run `05c97c28335e43fe92c238ec476aaa9b`, 2026-12-13 10:02:46–10:18:25, 10 steps (S01–S05), all passed:

- `S01-install-ui`: TestUser keeps the wizard's defaults. The scope page pre-selects "Install for all users", so Install raises a credentials prompt. The prompt is cancelled and the install exits with 1602, as expected. `S01-not-installed` confirms nothing was installed.
- `S01b-install-per-user`: the wizard pressed Next, "Install just for you", Next, Install and Finish. The MSI log shows `WixAppFolder = WixPerUserFolder`, `ALLUSERS = 2`, `MSIINSTALLPERUSER = 1`, `Privileged = 0` and "No elevation is required". The install exited with 0 and no prompt appeared.
- S01b's state checks, the launch from Finish (S02), the launch from Start (S03), the uninstall (S05) and the residue check all passed.

**Earliest reproducible failure:** run `c3e6e24de3284dc1bc031e94573be210`, 2026-12-12 10:50:14–10:56:20, runner `57abb1f`. Every Run S attempt used the same MSI hash.

| Run | Evidence ID | Start (UTC) | Runner | Cleaner scenario | Failed step | Fix |
|---|---|---|---|---|---|---|
| 1 | `5fa44a72…` | 12-12 | — | — | none run: invalid guest credential | — |
| 2–3 | `de031d73…`, `751e02f1…` | 12-12 | before #15 / #16 | — | `S01-install-ui`, Infrastructure | runner #15, #16 |
| 4 | `c3e6e24d…` | 12-12 10:50 | `57abb1f` | before #64 | `S01-install-ui`, PromptMismatch: "Unexpected elevation prompt 1 was cancelled." | Cleaner #64 |
| 5 | `786a506a…` | 12-13 09:34 | `b383d94` | `88587d8` (#64) | `S01b-install-per-user`, PromptMismatch, exit 1602 | runner #22, Cleaner #65 |
| 6 | `05c97c28…` | 12-13 10:02 | `04328b0` (#22) | `78dea5b` (#65) | — (Passed) | — |

- **Run 4 cause (app finding).** For a standard user, Windows Installer sets `AdminUser` and `Privileged` to 1 while the wizard runs. Velopack's scope page therefore offers both scopes and keeps "Install for all users" (`WixAppFolder=WixPerMachineFolder`) as the default. Cleaner kept the MSI and changed the scenario to expect the prompt with the defaults (Cleaner #64, decision of 2026-12-13).
- **Run 5 cause (scenario and runner).** #64 chose the per-user scope by passing `WixAppFolder=WixPerUserFolder` to `msiexec`. `msiexec` uppercases property names, so it set `WIXAPPFOLDER`, which the scope page never reads, and Install asked for credentials again.
  - Runner fix #22: a `WizardButtons` label can name a radio option, which the driver selects and confirms with `BM_GETCHECK` before going on to the next label on the same page.
  - Cleaner fix #65: S01b chooses "Install just for you" in the wizard. A new decision entry corrects the earlier one.
- Run 4 was reported here as needing no change in this repo. That turned out wrong: Run S needed runner #22.

### 10. Actions caller, passing run — passed

- Run: https://github.com/The-Running-Dev/SubZeroDev.Automation.Acceptance/actions/runs/49006842016
- Caller commit `5356b73`, scenario `windows-vm.json`. Build job 150736342841; acceptance job 150736384735 (16m32s) on self-hosted runner `beast-hyperv`.
- `run.json` `c50a9d3a2b4044778cb54d6459e603c0`: Passed, 0 errors, 17:57:17–18:13:05. `admin-desktop` (TestAdmin) and `standard-desktop` (TestUser) both passed.
- Built input `marker.txt`, SHA-256 `313943b777b4f82f03289a8b07f9f1eb770c15c570d5c80f2d973159f6747d63`. The same hash appears in the build job summary, in `run.json` `InputSha256` (`packages/marker/marker.txt`) and in the guest hook's observations.
- Artifacts:
  - `vm-evidence-49006842016-1-SzaVerify01`: id 16631515963, 4,663,888 bytes, 10 entries, no staged inputs.
  - `windows-packages`: id 16630802119.

### 11. Actions caller, failing run — passed (failed as designed)

- Run: https://github.com/The-Running-Dev/SubZeroDev.Automation.Acceptance/actions/runs/49008595607
- Same caller commit, scenario `expected-failure.json`. Build job 150742023173; acceptance job 150742083147 (16m51s).
- The `Run scenario` step exited 1. `Summarize verdict` and `Upload evidence` still ran.
- `run.json` `4f61d8e512c042a4965d099e50d3eb4c`: Failed, `FailureKind: Execution`, 18:14:30–18:30:07.
  - `staged-input` passed (TestUser). Its marker `ac07ac7927b64215ce084b51aea0bee91b380209106d0a7a6d2d935ad47fd124` matched in the build summary, in `InputSha256` and in the guest.
  - `missing-file` failed with `Assertion` on the deliberately absent `C:\Windows\SubZeroDev.Automation-negative-control-57c15754-…`.
- Artifact `vm-evidence-49008595607-1-SzaVerify01`: id 16632435647, 3,605,860 bytes, digest `sha256:c95c75aa…3554`. It holds 10 entries, including `host-evidence/missing-file/failure.png`, and no staged inputs.
- **Known limit:** the job's step summary was uploaded (the runner's Worker log queued it at 18:30:10). GitHub shows step summaries only to signed-in viewers, and the API doesn't return them, so its rendered text was not read back.
  - Its content is derived from the same `run.json`: Status Failed, Failure phase Execution, Failed step `missing-file`, Step failure Assertion.
  - Check: open the run signed in and confirm those four lines.

## Original Cleaner M evidence (kept separate)

The original reference run used **Cleaner's own runner**, not this one: [Cleaner PR #41](https://github.com/AbsoluteZeroDev/SubZeroDev.Cleaner/pull/41#issuecomment-7563413246) reports a clean 49-minute M01–M28 run with `20261209-213658-vmcheck-M.zip` exported.

That archive was not recovered: a search of beast's drives (5 levels deep), `D:\Dropbox\Projects` (6 levels) and the local Downloads folder found no `*vmcheck-M*` file. None of the shared-runner results above use it or compare against it. Its scope (M01–M28) also differs from the shared-runner Run M (M04–M28).

## Isolation

- Only `SzaVerify01` was started, stopped, restored or given input. Every run above names it in `run.json`.
- **CleanerCheck** (the VM running the user's Cleaner run) and **Win11** on beast were not touched. At the time of this report both were still running with unbroken uptime (about 9 h 41 m).
- The user's local Cleaner checkout and its `vmcheck/auto-per-user` worktree were not modified. Cleaner packages were built in a separate clone.
- `FM-Client-26H2` and `FM-Host-26H2` were not touched.
- The 2026-12-13 Run S attempts (runs 5 and 6 in check 9) also used only `SzaVerify01`.
- The FileManager upgrade run (check 7) used only `SzaVerify01`. It started after the `beast-hyperv` runner's WindowManager job had ended, and the launch script refused to start while a runner job was active. `FmFixture01` and `FmFixture02`, used by another session's sign-in test, were not touched.
- While building #22, a wizard test ran on the user's own PC instead of a VM. It reinstalled Cleaner per user over the existing per-user install there. That install was removed on 2026-12-13 at the user's request: `msiexec /x` exited with 0. Only the user's `vmkit` folder from 12-12 is left under `%LOCALAPPDATA%\SubZeroDev.Cleaner`.
- `FmFixture01` on beast logged VMMS 20790 "Failed to set security info" events at 17:32, 17:43, 17:52 and 18:05. They started before the first Actions dispatch and come from that VM's own activity, not from these runs.

## Infrastructure left in place

- **Self-hosted runner `beast-hyperv`**: labels `self-hosted, Windows, X64, windows-hyperv`, runner 2.339.0 at `D:\actions-runner`.
  - It runs as a LocalSystem service, `actions.runner.The-Running-Dev-SubZeroDev.Automation.Acceptance.beast-hyperv`, and is registered to the public caller repo.
  - Kept at the user's request.
  - Safeguards: the reusable workflow only runs on `workflow_dispatch` from a protected ref, `main` has a ruleset, and fork pull requests from all external contributors need approval.
- **Caller repo** `The-Running-Dev/SubZeroDev.Automation.Acceptance` at `da5e27a` (2026-12-14): `vm-acceptance.yml` (dispatch), `validate.yml` (PR/push check that validates the caller's scenarios) and `windowmanager.yml` (WindowManager acceptance, added later and pinned separately).
  - `vm-acceptance.yml` and `validate.yml` run on runner commit `12288f727005d88875e9e68f462e00bc52755d5e`. Checks 10 and 11 above ran at caller `5356b73` on runner `b383d94`.
  - Confirmation on the new pin: Actions run 49318462437 (`windows-vm.json`, 2026-12-14 15:13:22–15:42:20) Passed, `admin-desktop` and `standard-desktop` Passed, `run.json` `bd64f655947f4226a9a6a0cb723f15c0` records runner `12288f7`, not modified.
  - The `GUEST_*` secrets were set by the user.
  - Moving to a new runner commit means updating both the `uses:` ref and `runner_ref`.
