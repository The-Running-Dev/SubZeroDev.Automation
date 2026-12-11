# Release Keys

[Back to the README](../README.md)

`Initialize-ReleaseKey.ps1` is a one-time maintainer setup for the private keys that release workflows use in CI: a release-tag signing key, an updater package signing key, or a deploy key that lets a release job push to another repository. For each key it creates the key or reuses an existing one, copies it to an offline backup, and stores it as a GitHub Actions secret. Optionally, it adds the public half as a deploy key on another repository, appends it to an `allowed_signers` file, or writes it to a public-key file in the app repository. Re-running it is safe and changes nothing already in place.

Each app repository lists its keys in `.github/release-keys.json`. The list holds names and paths only, never a key, so it is committed and reviewed like any other file.

## Before You Run It

- Use PowerShell 7.6 or later, with `ssh-keygen` (OpenSSH) on `PATH` for SSH keys.
- Sign in with `gh auth login` as an admin of the repository that holds the secrets and of any deploy-key repository.
- Plug in the offline backup drive (see [Backup Folder](#backup-folder)), or set `SKIP` for keys that are already backed up.

## Run It

From the app repository's folder, with this repository checked out beside it:

```powershell
& ../SubZeroDev.Automation/Initialize-ReleaseKey.ps1
```

To set up one key from the list:

```powershell
& ../SubZeroDev.Automation/Initialize-ReleaseKey.ps1 -SecretName RELEASE_SIGNING_KEY
```

| Parameter | Default | Meaning |
|---|---|---|
| `-ConfigPath` | `.github/release-keys.json` in the current folder | The key list to read, or to save a new key to |
| `-SecretName` | All keys | Sets up only the key with this `SecretName` |

### Add a Key From the Command Line

To add a key without editing the list, pass `-Repository` and `-SecretName`, plus any key field below except `BackupDirectory` as a parameter of the same name (`-DeployKeyWrite` is a switch). Run it from the app repository's root folder, or pass `-ConfigPath`:

```powershell
& ../SubZeroDev.Automation/Initialize-ReleaseKey.ps1 -Repository Octo-Org/Sample.App -SecretName RELEASE_SIGNING_KEY -Environment release -KeyPath ~/.keys/sample.app-release-signing
```

Once the key is set up, the script adds it to the key list, and creates the list when it is missing. Later runs then need no parameters. Commit the list like any other change.

- Only the parameters passed are saved. A relative path resolves from the current folder and is saved relative to the repository root; a path under the home folder is saved as `~/...`.
- The same rules apply as for a listed key: `KeyPath` outside the repository, public-key files inside it.
- The backup folder is the list's `BackupDirectory` when the list sets one, else the Automation default.
- The script refuses, before anything happens, to run outside a repository root without `-ConfigPath`, to save to the Automation repository, to add to a list whose `Repository` differs, and to add a `SecretName` the list already holds with other settings. A key the list already holds with the same settings is set up and the list is left as it is.

## The Key List

See [examples/release-keys.json](../examples/release-keys.json) for a list with all three kinds of key.

| Field | Type | Default or requirement |
|---|---|---|
| `SchemaVersion` | Number | Required. `1` |
| `Repository` | String | Required. `owner/name` of the repository that holds the secrets. It is not read from the git remote, which a fork or a second remote could point elsewhere |
| `BackupDirectory` | String | The Automation default. Backup folder for every key in the list, or `SKIP` |
| `Keys` | List | Required. One entry per key, with the fields below |

Fields of each key:

| Field | Applies to | Type | Default or requirement |
|---|---|---|---|
| `SecretName` | All | String | Required. Actions secret name, such as `RELEASE_SIGNING_KEY`, `DISTRIBUTION_DEPLOY_KEY` or `UPDATER_PACKAGE_SIGNING_KEY`. Unique in the list |
| `KeyType` | All | String | `ssh-ed25519`. Use `ecdsa-p256` for an updater package signing key |
| `KeyPath` | All | String | `~/.keys/<repository name, lowercase>-<secret name, lowercase, hyphens>`, plus `.pem` for `ecdsa-p256`. Set the existing path to reuse a key. Must be outside the repository |
| `BackupDirectory` | All | String | The list's `BackupDirectory`. Backup folder for this key, or `SKIP` |
| `Environment` | All | String | None. When set, stores an environment secret and restricts the environment to `Branch`. When omitted, stores a repository secret |
| `Branch` | Environment secret | String | `main`. Requires `Environment` |
| `Principal` | `ssh-ed25519` | String | `release-workflow@<repository name>`. Comment of a new key and principal of the `allowed_signers` line and public-key file |
| `DeployKeyRepository` | `ssh-ed25519` | String | None. `owner/name` to add the public half to as a deploy key |
| `DeployKeyTitle` | Deploy key | String | `<Repository> <SecretName>`. Requires `DeployKeyRepository` |
| `DeployKeyWrite` | Deploy key | `true` or `false` | `false` (read-only). `true` adds the deploy key with write access. Requires `DeployKeyRepository` |
| `AllowedSignersPath` | `ssh-ed25519` | String | None. File to append the `allowed_signers` line to. Must be inside the repository |
| `PublicKeyPath` | All | String | None. File to write the public half to: the SSH line `<type> <key> <principal>`, or the SubjectPublicKeyInfo PEM with CRLF line endings for `ecdsa-p256`. Must be inside the repository |

Paths:

- A relative path resolves from the repository root: the folder that holds `.github`, or the list's own folder for a list elsewhere.
- A path starting with `~` resolves from the home folder.

The script checks the whole list before it sets up any key. It refuses an unknown field (field names are case-sensitive), a missing `SchemaVersion`, a duplicate `SecretName`, a wrong value type, and a path on the wrong side of the repository root, so a typo cannot leave the setup half done. If a key fails while being set up, the run stops; fix the cause and run it again.

A workflow job reads an environment secret only when it names the environment (`environment: release`). A job without `environment:` reads repository secrets only.

## Backup Folder

The backup folder of a key is the first of:

1. The key's `BackupDirectory`.
2. The list's `BackupDirectory`.
3. `BackupDirectory` in [release-keys.defaults.json](../release-keys.defaults.json) beside the script: `E:\`, the offline backup drive.

`SKIP` means the key is already backed up. The script stops when the folder does not exist, so plug in the drive first.

## What It Does

For each key:

1. Reuses the file at `KeyPath` unchanged when it exists. Otherwise it creates a passphrase-less ed25519 SSH key with `ssh-keygen`, or an ECDSA P-256 PKCS#8 PEM key with .NET. It refuses to create a key when the secret already exists, because a mistyped `KeyPath` would otherwise replace a secret that installed apps or past signatures depend on.
2. On Windows, restricts the key file to the current user. Windows OpenSSH ignores a private key that other accounts can read.
3. Refuses an SSH key with a passphrase or of another type than `ssh-ed25519`, and an ECDSA key that is encrypted, public-only or on another curve than P-256.
4. Refuses a `PublicKeyPath` file that holds a different key, before anything changes.
5. Copies the key to the backup folder. Refuses a backup that exists but has a different hash.
6. With `Environment`, creates the environment when missing and restricts it to `Branch`. An environment already restricted to protected branches is left as it is.
7. Pipes the private key to `gh secret set` on stdin, so it never appears on screen, in the clipboard or on a command line. Then confirms the secret is listed.
8. With `DeployKeyRepository`, adds the public half as a deploy key, unless that repository already has the key. A key already present with different access is refused; delete that deploy key and re-run to change it.
9. With `AllowedSignersPath`, appends the `allowed_signers` line unless the file already lists the key.
10. With `PublicKeyPath`, writes the public half when the file is missing.
11. Prints the `allowed_signers` line of an SSH key, or the public key PEM of an ECDSA key.

## Examples

Set `KeyPath` to the existing key so it is reused unchanged; a new key breaks every installed app (package signing) or every past tag (`allowed_signers`).

A repository secret plus a write deploy key on the distribution repository, backed up to the default drive (`SubZeroDev.Licensing/.github/release-keys.json`):

```json
{
  "SchemaVersion": 1,
  "Repository": "AbsoluteZeroDev/SubZeroDev.Licensing",
  "Keys": [
    {
      "SecretName": "DISTRIBUTION_DEPLOY_KEY",
      "KeyPath": "~/.keys/subzerodev.licensing-distribution-deploy",
      "DeployKeyRepository": "AbsoluteZeroDev/SubZeroDev.Licensing.Distribution",
      "DeployKeyWrite": true,
      "DeployKeyTitle": "release",
      "Principal": "release@SubZeroDev.Licensing.Distribution"
    }
  ]
}
```

Release-tag signing in the `release` environment, with the `allowed_signers` line in the app repository (`SubZeroDev.HollowMoon/.github/release-keys.json`):

```json
{
  "SchemaVersion": 1,
  "Repository": "AbsoluteZeroDev/SubZeroDev.HollowMoon",
  "BackupDirectory": "SKIP",
  "Keys": [
    {
      "SecretName": "RELEASE_SIGNING_KEY",
      "Environment": "release",
      "KeyPath": "~/.keys/subzerodev.hollowmoon-release-signing",
      "AllowedSignersPath": ".github/allowed_signers"
    }
  ]
}
```

Updater package signing with the public key embedded in the app (`SubZeroDev.HotCorners/.github/release-keys.json`):

```json
{
  "SchemaVersion": 1,
  "Repository": "AbsoluteZeroDev/SubZeroDev.HotCorners",
  "BackupDirectory": "SKIP",
  "Keys": [
    {
      "SecretName": "UPDATER_PACKAGE_SIGNING_KEY",
      "Environment": "release",
      "KeyType": "ecdsa-p256",
      "KeyPath": "~/.keys/hotcorners-package-signing.pem",
      "PublicKeyPath": "src/SubZeroDev.HotCorners.App/PackageSigningKey.pem"
    }
  ]
}
```

## Start the Release

`Start-Release.ps1` starts the release workflow once the keys are in place. From the app repository's folder:

```powershell
& ../SubZeroDev.Automation/Start-Release.ps1
```

It checks everything first, and starts nothing when a check fails:

1. Each key in the list: the secret exists in its scope, and the deploy key exists on `DeployKeyRepository` with the access the list asks for. The deploy key is matched by key when the private key is at `KeyPath` on this machine, else by `DeployKeyTitle`.
2. The workflow at the ref has a `workflow_dispatch` trigger and the version input. A job that reads an environment secret but does not name that environment gets a warning: it would see an empty secret.
3. The version: the one property whose name ends in `ReleaseVersion` in `Directory.Build.props` at the ref, else `Version`. It is read from GitHub, not from the checkout, so it is what the workflow sees. A `-Version` that differs from it is refused.

Then it dispatches the workflow with `version=<version>`, finds the new run and watches it until it ends. The script fails when the run fails, and prints the run URL either way.

| Parameter | Default | Meaning |
|---|---|---|
| `-ConfigPath` | `.github/release-keys.json` in the current folder | The key list to check. Without one, pass `-Repository`; no key is checked |
| `-Repository` | The list's `Repository` | `owner/name` of the repository to release |
| `-Version` | Read from `-VersionFile` | The release version. Must match the file when the file has one |
| `-Workflow` | `release.yml` | The workflow file under `.github/workflows` |
| `-Ref` | `main` | The branch, tag or commit to release |
| `-VersionFile` | `Directory.Build.props` | The MSBuild file that holds the version |
| `-VersionProperty` | The `*ReleaseVersion` property, else `Version` | Needed when the file has several `*ReleaseVersion` properties |
| `-VersionInput` | `version` | The workflow input that takes the version |
| `-InitializeKeys` | Off | Runs `Initialize-ReleaseKey.ps1` on the list first, so one command sets up the keys and releases |
| `-NoWatch` | Off | Returns once the run has started |
| `-WhatIf` | Off | Runs every check and starts nothing |

First release of an app whose keys are not set up yet, backing up to the default drive:

```powershell
& ../SubZeroDev.Automation/Start-Release.ps1 -InitializeKeys
```
## Rotate a Key

The script never replaces a stored secret with a new key. To rotate, move the old key file away, delete the secret (`gh secret delete <name> -R <owner/name>`, plus `-e <environment>` for an environment secret), delete the old deploy key and public-key file where used, then run the script again. Keep the old public key in `allowed_signers` so past tags still verify.

## Test the Script

The checks run a copy of each script against a fake `gh` on `PATH`, with every key, key list and backup in a scratch folder under the temp directory. Nothing reaches GitHub or `~/.keys`.

```powershell
pwsh -NoProfile -File ./tests/Test-ReleaseKey.ps1
pwsh -NoProfile -File ./tests/Test-StartRelease.ps1
```
