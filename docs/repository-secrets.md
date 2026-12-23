# Repository Secrets and Variables

[Back to the README](../README.md)

An app repository's secrets are kept in Bitwarden Secrets Manager, not on a PC and not only in GitHub, where a secret can be written but never read back. The repository lists the secrets it needs in `.github/secrets.json`. Each one's value is entered once in Bitwarden, from any device, under the same name after the repository's prefix: `ADVENTURES_DB_PASSWORD` for Adventures' `DB_PASSWORD`. `Sync-RepositorySecrets.ps1` checks the list against the store and copies the secrets that must be GitHub secrets into the repository. The repository's settings workflow reads the rest from the store itself.

## What Stays Manual

Some steps can't be automated, because the value starts outside anything a script can reach:

- **Creating a credential on another service.** A Discord webhook is made in Discord, and a Resend key in Resend's dashboard. The manifest's `Origin` says where each comes from. Put it in Bitwarden or import it using the manifest's name.
- **Choosing a value.** An address to notify, for example.
- **The machine account's token, once per repository.** It is the one secret that can't come from the store, because it is what reads the store. `-SetToken` stores it, and you run it again after rotating the token.

A value that is only random needs none of this. Let OpenTofu generate it (`random_password`, or the app module's `generated`) instead of listing it here.

## Set Up Bitwarden

Once:

1. In Bitwarden Secrets Manager, create the project `SubZeroDev`.
2. Create a machine account, give it **Can read** on that project and nothing else, and create an access token for it. Copy the token once and keep it until you run the script. Bitwarden never shows it again.

For each repository:

1. Add each secret the manifest lists to the project. Name it `Store.Prefix` followed by the manifest's `Name`, such as `ADVENTURES_INVITE_REQUESTS_DISCORD_WEBHOOK`, and paste the value.
2. Run the script with `-SetToken` (below). It asks for the token, or reads `BWS_ACCESS_TOKEN`.

All repositories share the project and the token, which fits Secrets Manager's free plan (3 projects, 3 machine accounts). The cost is that the token can read every app's secrets, so a token leaked from any one repository exposes them all. On a paid plan, give each repository its own project and machine account, drop `Prefix`, and one leaked token exposes one repository. The script only ever reads the keys with its own prefix.

## Before You Run It

- Use PowerShell 7.6 or later.
- Install `bws`, [Bitwarden's Secrets Manager CLI](https://bitwarden.com/help/secrets-manager-cli/), on PATH.
- Sign in with `gh auth login` as an admin of the repository.
- Run it from the repository's checkout, where `.github/secrets.json` is.

## Run It

Check the store against the manifest and list what would change, without changing anything:

```powershell
& ../SubZeroDev.Automation/Sync-RepositorySecrets.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures -WhatIf
```

The first time, store the token as well, then start the settings workflow:

```powershell
& ../SubZeroDev.Automation/Sync-RepositorySecrets.ps1 -Repository The-Running-Dev/SubZeroDev.Adventures -SetToken -StartWorkflow
```

| Parameter | Default | Meaning |
|---|---|---|
| `-Repository` | required | The repository the manifest belongs to, as `owner/name` |
| `-ManifestPath` | `.github/secrets.json` | The manifest, relative to the current folder |
| `-VariablesPath` | | Local JSON file containing GitHub Actions variable names and values |
| `-VariablesEnvironment` | | GitHub environment to write the variables to. Omit for repository variables |
| `-VariablesOnly` | | Run with the local variables file and skip the Bitwarden sync |
| `-ImportSecretsFromEnvironment` | | Update Bitwarden from local environment variables before syncing GitHub |
| `-LocalSecretsPath` | | Import a private local JSON file of secret values into Bitwarden before syncing GitHub |
| `-SetToken` | | Also stores the machine account's token as the environment secret `Store.TokenSecret` |
| `-StartWorkflow` | | Starts the manifest's `Workflow` when the rest is done |
| `-WhatIf` | | Runs every check, prints the report and lists what would change, without changing anything |

For routine syncs the token comes from the `BWS_ACCESS_TOKEN` User environment variable, then the process one, then a masked prompt. For imports, the process variable takes precedence so a short-lived write token can be used alongside a saved read token.

On its own, `-SetToken` also works before the repository has a manifest. It checks that the token can sign in to Bitwarden, then stores it as `BWS_ACCESS_TOKEN` on the `infrastructure` environment. For an account on another Bitwarden server, set `BWS_SERVER_URL` first.

## Sync Variables From Local JSON

Put ordinary GitHub Actions variable names and string values in a local JSON object like [examples/variables.json](../examples/variables.json). Keep credentials in Bitwarden or local environment variables. The variables file can go in the app checkout's ignored files. Names are normalized to uppercase. A name from the secrets manifest is rejected when syncing both together. Multi-line values are supported. Omit a trailing line break.

Run one command to sync the secrets and the variables:

```powershell
& ../SubZeroDev.Automation/Sync-RepositorySecrets.ps1 `
    -Repository The-Running-Dev/SubZeroDev.com `
    -VariablesPath deploy/contact.variables.local.json `
    -VariablesEnvironment production
```

Omit `-VariablesEnvironment` for repository-level variables. The secrets still use the scopes in `.github/secrets.json`. If an explicitly named environment is missing, the script creates it with the existing main-branch deployment policy. Add `-WhatIf` to validate and preview both sets of writes. Use the same command after changing a value.

To sync just variables, add `-VariablesOnly` and omit `-SetToken` and `-StartWorkflow`. This mode needs GitHub CLI access only.

## Import Local Credentials Into Bitwarden

Use a Bitwarden machine token with **Can read, write** access to the manifest's project. Give each local environment variable the same name as its secret in `.github/secrets.json`. Process values take precedence over saved Windows user values. For example, from a SubZeroDev.com checkout:

```powershell
$env:BWS_ACCESS_TOKEN = Read-Host 'Bitwarden token with project write access' -MaskInput
$env:CONTACT_CLOUDFLARE_API_TOKEN = Read-Host 'Worker deployment token' -MaskInput
$env:CONTACT_TURNSTILE_SECRET_KEY = Read-Host 'Turnstile secret key' -MaskInput
$env:CONTACT_INBOX = Read-Host 'Verified inbox address'

& ../SubZeroDev.Automation/Sync-RepositorySecrets.ps1 `
    -Repository The-Running-Dev/SubZeroDev.com `
    -ImportSecretsFromEnvironment `
    -VariablesPath deploy/contact.variables.local.json `
    -VariablesEnvironment production
```

For a private local JSON file, use `-LocalSecretsPath <path>` in place of `-ImportSecretsFromEnvironment`. The file is a flat mapping of manifest names to secret strings. Keep it outside the checkout.

The script updates matching Bitwarden entries and creates missing ones using the manifest's project and prefix. It verifies the imported values by reading the project again before it writes GitHub secrets or starts the settings workflow. Entries absent locally keep their Bitwarden values. `Stack` entries are stored in Bitwarden for the settings workflow. `-WhatIf` previews both writes. Run `-SetToken` separately with a read-only token if the repository's settings workflow needs one.

The Bitwarden CLI takes the new value as a process argument on create and edit. The script suppresses the CLI response and prints only names. The GitHub secret sync sends values from Bitwarden on standard input.

## The File

[examples/secrets.json](../examples/secrets.json) is a complete one. Every field name is case-sensitive and an unknown field is an error.

| Field | Meaning |
|---|---|
| `SchemaVersion` | Required. `1` |
| `Store.Project` | Required. The Bitwarden project's name, such as `SubZeroDev`. The token must be able to read it |
| `Store.Prefix` | What this repository's secret names start with in the project, such as `ADVENTURES_`. Upper case, ending in `_`. Keys without it are ignored, so repositories can share a project |
| `Store.ServerUrl` | The Bitwarden server, such as `https://vault.bitwarden.eu` for an EU account. Leave it out for bitwarden.com |
| `Store.TokenSecret` | The environment secret the token is stored as. `BWS_ACCESS_TOKEN` |
| `Store.Environment` | The GitHub environment for the token and for `Environment` secrets. `infrastructure` |
| `Workflow` | The workflow `-StartWorkflow` starts, usually `Settings` |
| `Secrets` | Required, a list. Each entry has `Name`, and optionally `Target`, `Required` and `Origin` |

Each entry of `Secrets`:

| Field | Meaning |
|---|---|
| `Name` | Required. Upper case letters, digits and underscores. It's the secret's name in GitHub and in the stack, and, after `Store.Prefix`, in Bitwarden |
| `Target` | `Stack` (the default): the settings workflow reads it from the store and passes it to the stack, so nothing is copied to GitHub. `Environment`: copied to a secret of `Store.Environment`. `Repository`: copied to a repository secret |
| `Required` | `true` by default. A required secret missing from the store stops the run, and the settings workflow, by name |
| `Origin` | Where the value comes from, shown when it is missing |

## What It Does

1. Reads and checks the manifest, then reads the token.
2. Checks it can read the repository's environments, finds the project by name among those the token can read, and lists its secrets with this repository's prefix.
3. Prints a report of every listed secret by name, whether it is required, and whether the store holds it. It also names the secrets in the store that the manifest doesn't list. A required secret that is missing stops the run here, so nothing has been written.
4. With `-SetToken`, creates the environment if it is missing, lets `main` deploy to it, and stores the token.
5. Copies each `Environment` and `Repository` secret the store holds, piping each value to `gh secret set` on standard input, then checks each one is listed.
6. With `-StartWorkflow`, starts the workflow.

The GitHub sync pipes values on standard input and reports only names. The Bitwarden token reaches `bws` through its environment, and Bitwarden error output is dropped.

## In the Settings Workflow

A repository's settings workflow reads its `Stack` secrets from the same store on every run, with the same manifest and the token `-SetToken` stored. It fails by name when a required one is missing, so a missing secret is found before the plan. SubZeroDev.Adventures' `deploy/README.md`, "Secrets in Bitwarden", shows how. After you change a value in Bitwarden, run the workflow, or let its schedule pick the change up.
