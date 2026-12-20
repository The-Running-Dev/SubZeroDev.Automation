# Settings Deploys

[Back to the README](../README.md)

An app repository whose settings workflow runs OpenTofu in CI (SubZeroDev.Adventures' `.github/workflows/settings.yml` is the first) reads its credentials from secrets on an `infrastructure` environment. Most of them are the same for every app: the Cloudflare token, the R2 state bucket, the state passphrase, the Portainer key, the Cloudflare Access service token and the Infra dispatch GitHub App. `Initialize-SettingsDeploy.ps1` sets those on one or more repositories from your User environment variables, so they are not pasted into GitHub's settings page each time a deployment moves to CI.

Every app deploys through the Infra dispatch GitHub App. The workflow mints its one-hour GitHub tokens from it with `DISPATCH_APP_CLIENT_ID` and `DISPATCH_APP_PRIVATE_KEY`, so no personal token is stored. The App must also be installed on the repository, with the permissions the app's deploy README lists; that is done on GitHub.

## Before You Run It

- Use PowerShell 7.6 or later.
- Sign in with `gh auth login` as an admin of each repository.
- Set the User environment variables below. They are the ones `deploy/tofu.ps1` already reads.

| Secret | User environment variable |
|---|---|
| `CLOUDFLARE_API_TOKEN` | `CLOUDFLARE_API_TOKEN` |
| `R2_ACCOUNT_ID` | `R2_ACCOUNT_ID` |
| `R2_ACCESS_KEY_ID` | `R2_ACCESS_KEY_ID` |
| `R2_SECRET_ACCESS_KEY` | `R2_SECRET_ACCESS_KEY` |
| `STATE_PASSPHRASE` | `TF_VAR_state_passphrase` |
| `PORTAINER_API_KEY` | `TF_VAR_portainer_api_key` |
| `CF_ACCESS_CLIENT_ID` | `TF_VAR_cf_access_client_id` |
| `CF_ACCESS_CLIENT_SECRET` | `TF_VAR_cf_access_client_secret` |
| `DISPATCH_APP_CLIENT_ID` | `TF_VAR_dispatch_app_client_id` |
| `DISPATCH_APP_PRIVATE_KEY` | the `.pem` file `DISPATCH_APP_KEY_PATH` names |

A variable missing from the User scope is read from the current process, so one set in this session for a single run also works.

`STACK_SECRETS` is not set here. It holds the app's own passwords and keys, differs per app, and is written by the app's own Settings Bootstrap workflow. An app's own secrets are moving to Bitwarden Secrets Manager instead, one project per app: see [Repository Secrets](repository-secrets.md).

## Run It

See what would change, without changing anything:

```powershell
& ../SubZeroDev.Automation/Initialize-SettingsDeploy.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures -WhatIf
```

Set every secret on several repositories:

```powershell
& ../SubZeroDev.Automation/Initialize-SettingsDeploy.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures, The-Running-Dev/SubZeroDev.Dashboard
```

Rotate one credential: change its User variable, then:

```powershell
& ../SubZeroDev.Automation/Initialize-SettingsDeploy.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures -Name CLOUDFLARE_API_TOKEN
```

| Parameter | Default | Meaning |
|---|---|---|
| `-Repository` | required | The repositories, as `owner/name`; a list or one comma-separated string |
| `-Environment` | `infrastructure` | The environment the settings workflow reads its secrets from |
| `-Branch` | `main` | The branch allowed to deploy to that environment |
| `-Name` | all ten | Sets only these secrets |
| `-WhatIf` | | Runs every check and lists what would change, without changing anything |

## What It Does

1. Reads every value and checks the App key file is an unencrypted RSA private key. A missing variable is reported by name and stops the run.
2. Checks it can read the environments of every repository. Nothing is written until all of them pass, so a typo cannot leave the setup half done.
3. For each repository, creates the environment when missing and lets `-Branch` deploy to it. An environment that deploys from protected branches only is left as it is.
4. Pipes each value to `gh secret set` on standard input, so it never appears on screen, in a log or on a command line, then checks each secret is listed.

Re-running it is safe: it overwrites each secret with the current value and adds no second branch policy.
