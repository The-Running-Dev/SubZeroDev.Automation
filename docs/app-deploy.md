# New App Setup

[Back to the README](../README.md)

`Initialize-AppDeploy.ps1` does an app repository's one-time deployment setup in one command:

```powershell
& ../SubZeroDev.Automation/Initialize-AppDeploy.ps1 -Repository AbsoluteZeroDev/SubZeroDev.ProjectAir
```

No checkout of the app is needed. The script reads the repository's default branch and runs what it asks for:

| The repository has | The script |
|---|---|
| `.github/workflows/settings.yml` | Sets the `infrastructure` environment's secrets ([Settings Deploys](settings-deploy.md)) |
| `.github/release-keys.json` with `Apps` | Installs each App on the list's repositories, then stores its credentials ([Release Keys](release-keys.md#github-apps)) |

## Before You Run It

- Use PowerShell 7.6 or later.
- Sign in with `gh auth login` as an admin of the repository and of its organization.
- For a settings deploy, set the User environment variables [Settings Deploys](settings-deploy.md#before-you-run-it) lists.
- For a release App, its private key is read from `~/.keys/<app>.pem`, or from GitHub's download name in the same folder (`<app>.<date>.private-key.pem`, newest first). If the file is missing, the script says where to generate one.

`-WhatIf` lists what would change and changes nothing.

## What Still Needs You

- GitHub lets only some kinds of token add a repository to an App installation. When `gh`'s sign-in is not one of them, the script opens the installation page; add the repository there and press Enter. `-NoBrowser` prints the page instead.
- Signing and deploy keys write public files into the repository. Run `Initialize-ReleaseKey.ps1` from a checkout.
- The Infra dispatch App, which some apps also need on their repository, is not installed here; the app's deploy README says when.
