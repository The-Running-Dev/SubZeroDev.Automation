# Release Packages

[Back to the README](../README.md)

`New-ReleasePackage.ps1` builds an app's Velopack release: it publishes the app, packs it into a Portable zip, a `Setup.exe`, an MSI and the update feed, signs each full package for the updater, writes `SHA256SUMS` and checks the whole folder. `Publish-Release.ps1` checks that folder again and publishes it as a GitHub release of the app's release repository: it uploads everything to a draft, compares each uploaded file with the local one, and only then publishes the draft.

Both scripts replace the `Pack-Application.ps1` and `Publish-Release.ps1` copies that each app repository used to keep. What differed between those copies is now in the app's `.github/release.json`.

## Before You Run It

- Use PowerShell 7.6 or later and the .NET SDK the app builds with.
- Pin `vpk` in the app repository's tool manifest (`.config/dotnet-tools.json`); the script runs `dotnet tool restore` from the repository root and packs with that version.
- `Publish-Release.ps1` needs `gh`, with `GH_TOKEN` allowed to write the release repository's contents.

## Settings

Put `.github/release.json` in the app repository; [examples/release.json](../examples/release.json) is a complete one. Paths are relative to the repository root and must not leave it. A misspelled or unknown field is an error, so a typo cannot fall back to a default.

| Field | Required | Meaning |
|---|---|---|
| `SchemaVersion` | Yes | `1` |
| `AppId` | Yes | The Velopack package id, such as `Sample.App`. Letters, digits, `.`, `_` and `-` |
| `MainExe` | Yes | The executable at the package root that Velopack starts, such as `Launcher.exe` |
| `ReleaseRepository` | Yes | `owner/name` of the repository the release goes to. `Publish-Release.ps1` refuses any other |
| `Publish` | Yes | The projects to publish, in order; see below |
| `PublicKey` | No | The updater's package signing public key, as a `PUBLIC KEY` PEM file. When set, a signed build and every publish must carry signatures from it |
| `Icon` | No | The installer icon (`.ico`) |
| `PackTitle` | No | The display name in the installers |
| `InstallLocation` | No | `PerUser` (default), `PerMachine` or `Either`, Velopack's `--instLocation` for the MSI |
| `VelopackFramework` | No | Velopack's `--framework`, such as `webview2`, for prerequisites the installer adds |
| `VersionStyle` | No | `Version` (default) passes `-p:Version=`; `PrefixSuffix` passes `-p:VersionPrefix=` and `-p:VersionSuffix=` for apps that build their version from the two |
| `RequiredFiles` | No | Files the published folder must hold, relative to it. Velopack would pack a folder without them |

Each `Publish` entry:

| Field | Required | Meaning |
|---|---|---|
| `Project` | Yes | The project file |
| `Directory` | No | A subfolder of the publish folder to publish into; by default the folder itself |
| `Framework` | No | The target framework, for a multi-targeted project (`-f`) |
| `Properties` | No | Extra MSBuild properties, each `Name=Value`. They cannot set the version, which comes from `-Version` |

Every project publishes self-contained for `win-x64`, in Release, without single-file.

## Build the Release

From the app repository's root folder:

```powershell
& ../SubZeroDev.Automation/New-ReleasePackage.ps1 -Version 1.2.0 -ReleaseNotes docs/release-notes/v1.2.0.md -OutputDirectory artifacts/release
```

| Parameter | Default | Meaning |
|---|---|---|
| `-Version` | Required | `X.Y.Z` releases to the `win-stable` channel, `X.Y.Z-preview.N` to `win-preview` |
| `-ReleaseNotes` | Required | The Markdown notes; they become the release body and `RELEASE-NOTES.md` |
| `-OutputDirectory` | Required | A folder that does not exist yet. The publish goes to `application\` and the release to `assets\` |
| `-ConfigPath` | `.github/release.json` | The settings to use, such as a second file for a test build with another `AppId` |
| `-PublishDirectory` | `application\` under the output | Where to publish |
| `-NuGetConfig` | None | A `NuGet.config` for the publish's restore, such as one with a private feed's credentials |
| `-SkipPublish` | Off | Pack an existing `-PublishDirectory` that an earlier step built |

The installers are named with the version, such as `Sample.App-1.2.0-win-stable-Setup.exe`, so a downloaded file says which build it is.

The packages name their author as `SubZeroDev`. The value is fixed in the script, so change it there for your own apps.

### Signing

- **Updater package signatures.** Set `UPDATER_PACKAGE_SIGNING_KEY` to the private key PEM (the Actions secret `Initialize-ReleaseKey.ps1` stores). Each full package gets a `.sig` that clients pinning the public key check before they install an update. Without the variable the build warns and stays unsigned, and a publish against a configured `PublicKey` refuses it. The signature format is SubZeroDev.Platform.Updater's; `internal/PackageSignature.ps1` is a copy of its script, and the tests check it against the updater's own verification.
- **Authenticode.** Optional and done by `vpk`. Set `VELOPACK_AZURE_SIGN_FILE` to an Azure Trusted Signing metadata file, or `VELOPACK_SIGN_TEMPLATE` to a signing command template. `VELOPACK_SIGN_PARAMS` also works but puts its arguments, possibly a certificate password, on the `signtool` command line, so the script warns.

## Publish the Release

```powershell
& ../SubZeroDev.Automation/Publish-Release.ps1 -Version 1.2.0 -AssetsDirectory artifacts/release/assets
```

| Parameter | Default | Meaning |
|---|---|---|
| `-Version` | Required | The version the folder holds; the tag is `v<version>` |
| `-AssetsDirectory` | Required | The `assets` folder `New-ReleasePackage.ps1` made |
| `-Repository` | `ReleaseRepository` | Must match the settings; it is there so a workflow can state where it publishes |
| `-ConfigPath` | `.github/release.json` | The settings to use |
| `-ValidateOnly` | Off | Check the folder and stop before calling GitHub |

The script refuses a release that already exists, even a draft. Only a definite "release not found" lets it create one, so an authentication or network failure stops it too. A preview version is published as a prerelease. If anything fails after the draft exists, the release stays a draft for you to inspect or delete.

The folder check, in both scripts:

- the three installers, the feed, `RELEASE-NOTES.md` and `SHA256SUMS` are there;
- `SHA256SUMS` lists every other file once, with its hash;
- the feed lists exactly one full package, of this `AppId` and version, whose size and hash match the file;
- with a `PublicKey`, each full package has a valid signature from it.

## In a Release Workflow

Check this repository out at a pinned commit beside the app, then run the scripts from the app's root folder:

```yaml
      - name: Check out the release scripts
        uses: actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683
        with:
          repository: The-Running-Dev/SubZeroDev.Automation
          ref: <commit SHA>
          path: automation
          persist-credentials: false
      - name: Build the release
        shell: pwsh
        env:
          UPDATER_PACKAGE_SIGNING_KEY: ${{ secrets.UPDATER_PACKAGE_SIGNING_KEY }}
        run: ./automation/New-ReleasePackage.ps1 -Version $env:VERSION -ReleaseNotes "docs/release-notes/v$env:VERSION.md" -OutputDirectory artifacts/release
      - name: Publish the release
        shell: pwsh
        env:
          GH_TOKEN: ${{ steps.app-token.outputs.token }}
        run: ./automation/Publish-Release.ps1 -Version $env:VERSION -AssetsDirectory artifacts/release/assets
```

The `automation` folder sits inside the app checkout, so add it to the app's `.gitignore` if a later step commits. Pin a commit rather than `main`, so a change here reaches a release only when the app takes it.
