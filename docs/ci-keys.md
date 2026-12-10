# CI Keys

[Back to the README](../README.md)

`Initialize-CiKey.ps1` is a one-time maintainer setup for a private key that only CI uses: a release-tag signing key, an updater package signing key, or a deploy key that lets a release job push to another repository. It creates the key or reuses an existing one, copies it to an offline backup, and stores it as a GitHub Actions secret. Optionally, it adds the public half as a deploy key on another repository, appends it to an `allowed_signers` file, or writes it to a public-key file in an app repository. Re-running it is safe and changes nothing already in place.

## Before You Run It

- Use PowerShell 7.6 or later, with `ssh-keygen` (OpenSSH) on `PATH` for SSH keys.
- Sign in with `gh auth login` as an admin of the repository that holds the secret and of the deploy-key repository.
- Have an offline backup folder ready, such as a USB drive, or pass `SKIP` when the key is already backed up.

## What It Does

1. Checks `gh auth status`.
2. Reuses the file at `-KeyPath` unchanged when it exists. Otherwise it creates a passphrase-less ed25519 SSH key with `ssh-keygen`, or an ECDSA P-256 PKCS#8 PEM key with .NET. It refuses to create a key when the secret already exists, because a mistyped `-KeyPath` would otherwise replace a secret that installed apps or past signatures depend on.
3. On Windows, restricts the key file to the current user. Windows OpenSSH ignores a private key that other accounts can read.
4. Refuses an SSH key with a passphrase or of another type than `ssh-ed25519`, and an ECDSA key that is encrypted, public-only or on another curve than P-256.
5. Refuses a `-PublicKeyPath` file that holds a different key, before anything changes.
6. Copies the key to `-BackupDirectory`. Refuses a backup that exists but has a different hash.
7. With `-Environment`, creates the environment when missing and restricts it to `-Branch`. An environment already restricted to protected branches is left as it is.
8. Pipes the private key to `gh secret set` on stdin, so it never appears on screen, in the clipboard or on a command line. Then confirms the secret is listed.
9. With `-DeployKeyRepository`, adds the public half as a deploy key, unless that repository already has the key. A key already present with different access is refused; delete that deploy key and re-run to change it.
10. With `-AllowedSignersPath`, appends the `allowed_signers` line unless the file already lists the key.
11. With `-PublicKeyPath`, writes the public half when the file is missing.
12. Prints the `allowed_signers` line of an SSH key, or the public key PEM of an ECDSA key.

## Parameters

| Parameter | Mode | Type | Default or requirement |
|---|---|---|---|
| `-Repository` | All | String | Required. `owner/name` of the repository that holds the secret |
| `-SecretName` | All | String | Required. Actions secret name, such as `RELEASE_SIGNING_KEY`, `DISTRIBUTION_DEPLOY_KEY` or `UPDATER_PACKAGE_SIGNING_KEY` |
| `-BackupDirectory` | All | String | Required. Existing offline folder for the backup copy, or `SKIP` when the key is already backed up |
| `-KeyType` | All | String | `ssh-ed25519`. Use `ecdsa-p256` for an updater package signing key |
| `-KeyPath` | All | String | `~/.keys/<repository name, lowercase>-<secret name, lowercase, hyphens>`, plus `.pem` for `ecdsa-p256`. Pass the existing path to reuse a key |
| `-Environment` | All | String | None. When given, stores an environment secret and restricts the environment to `-Branch`. When omitted, stores a repository secret |
| `-Branch` | Environment secret | String | `main`. Requires `-Environment` |
| `-Principal` | `ssh-ed25519` | String | `release-workflow@<repository name>`. Comment of a new key and principal of the `allowed_signers` line and public-key file |
| `-DeployKeyRepository` | `ssh-ed25519` | String | None. `owner/name` to add the public half to as a deploy key |
| `-DeployKeyTitle` | Deploy key | String | `<Repository> <SecretName>`. Requires `-DeployKeyRepository` |
| `-DeployKeyWrite` | Deploy key | Switch | Read-only when omitted. Adds the deploy key with write access. Requires `-DeployKeyRepository` |
| `-AllowedSignersPath` | `ssh-ed25519` | String | None. File to append the `allowed_signers` line to |
| `-PublicKeyPath` | All | String | None. File to write the public half to: the SSH line `<type> <key> <principal>`, or the SubjectPublicKeyInfo PEM with CRLF line endings for `ecdsa-p256` |

A workflow job reads an environment secret only when it names the environment (`environment: release`). A job without `environment:` reads repository secrets only.

## Examples

Run from a sibling checkout of this repository. Pass the existing key with `-KeyPath` so it is reused unchanged; a new key breaks every installed app (package signing) or every past tag (`allowed_signers`).

A repository secret plus a write deploy key on the distribution repository:

```powershell
& ../SubZeroDev.Automation/Initialize-CiKey.ps1 -Repository AbsoluteZeroDev/SubZeroDev.Licensing `
    -SecretName DISTRIBUTION_DEPLOY_KEY -BackupDirectory E:\ `
    -DeployKeyRepository AbsoluteZeroDev/SubZeroDev.Licensing.Distribution -DeployKeyWrite `
    -DeployKeyTitle release -Principal release@SubZeroDev.Licensing.Distribution
```

Release-tag signing in the `release` environment, with the `allowed_signers` line in the app repository:

```powershell
& ../SubZeroDev.Automation/Initialize-CiKey.ps1 -Repository AbsoluteZeroDev/SubZeroDev.HollowMoon `
    -SecretName RELEASE_SIGNING_KEY -Environment release -BackupDirectory SKIP `
    -KeyPath ~/.keys/subzerodev.hollowmoon-release-signing `
    -AllowedSignersPath ../SubZeroDev.HollowMoon/.github/allowed_signers
```

Updater package signing with the public key embedded in the app:

```powershell
& ../SubZeroDev.Automation/Initialize-CiKey.ps1 -Repository The-Running-Dev/SubZeroDev.HotCorners `
    -SecretName UPDATER_PACKAGE_SIGNING_KEY -Environment release -KeyType ecdsa-p256 -BackupDirectory SKIP `
    -KeyPath ~/.keys/hotcorners-package-signing.pem `
    -PublicKeyPath ../SubZeroDev.HotCorners/src/SubZeroDev.HotCorners.App/PackageSigningKey.pem
```

## Rotate a Key

The script never replaces a stored secret with a new key. To rotate, move the old key file away, delete the secret (`gh secret delete <name> -R <owner/name>`, plus `-e <environment>` for an environment secret), delete the old deploy key and public-key file where used, then run the script again. Keep the old public key in `allowed_signers` so past tags still verify.

## Test the Script

The checks run the script against a fake `gh` on `PATH`, with every key in a scratch folder under the temp directory. Nothing reaches GitHub or `~/.keys`.

```powershell
pwsh -NoProfile -File ./tests/Test-CiKey.ps1
```
