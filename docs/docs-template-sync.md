# Docs Template Sync

[Back to the README](../README.md)

Docs-Template's installer writes three scripts into each documentation project, and nothing updates them afterwards. `Sync-DocsTemplate.ps1` finds the projects that have fallen behind and can open a pull request in each.

| Script in the project | Source in Docs-Template |
|---|---|
| `docs.ps1` | `scripts/template/docs.ps1` |
| `build/Test-Documentation.ps1` | `scripts/template/Test-Documentation.ps1` |
| `build/ConvertTo-DocumentationHomepage.ps1` | `scripts/template/ConvertTo-DocumentationHomepage.ps1` |

Docs-Template stays the owner of the scripts. This only compares and copies; it does not hold a second version.

## Report Drift

Sign in with `gh auth login`, then run it with no parameters to check the projects listed in the script's `-Repository` default.

```powershell
pwsh -NoProfile -File ./Sync-DocsTemplate.ps1
```

Each script of each project is `Identical`, `Drifted` (with the lines the template has that the project lacks, and the other way round) or `Missing`. The exit code is 1 when anything drifted, so it can run as a scheduled check. `-TemplateRef` compares against a branch, tag or commit other than `main`, and `-Repository` takes `owner/name`, repeated or comma-separated.

A project's own `$Tag` and `$BaseImage` in `docs.ps1` are what the installer sets per project, so they are never drift. CRLF line endings and a byte order mark are not drift either. A script the project does not have is reported and never created.

## Open the Pull Requests

```powershell
pwsh -NoProfile -File ./Sync-DocsTemplate.ps1 -Repository The-Running-Dev/SubZeroDev.Journal -Apply
```

For each drifted project this clones it under the temp directory (`-WorkDirectory` picks another), runs its `build/Test-Documentation.ps1` gate, writes the scripts with the project's `$Tag` and `$BaseImage` kept, runs the gate again, commits to the `sync-docs-template` branch and opens a non-draft pull request. The pull request body lists the changed scripts and the gate result before and after. `-SkipGate` leaves the gate out.

It stops at the pull request; review and merge stay with the project's owner. It skips:

- a project whose `sync-docs-template` branch already exists on GitHub, so a pull request in review is not overwritten;
- a project whose gate passes before the update and fails after it. Its clone stays in the work directory.

The installer's workflow step is deliberately not used. It deletes `docs.yml`, which projects use to call the shared docs workflow in GitHub-ActionTemplates.

## Test It Offline

`-TemplatePath` (a folder with the three scripts) and `-LocalRoot` (a folder with each project as `<name>/`) replace GitHub, and `-Apply` then rewrites the files in place. `tests/Test-DocsTemplateSync.ps1` uses this and needs no network.
