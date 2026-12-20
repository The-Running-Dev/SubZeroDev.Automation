# Admin Sessions

[Back to the README](../README.md)

Some admin work has to reach an API that is not public: a temporary tunnel route to an identity provider's admin API, for example. Done by hand it is a list of steps, each one a chance to leave the session open or paste a secret where it should not go. `Invoke-AdminSession.ps1` runs the whole procedure from a JSON file in the repository that owns it: it opens the session, runs the steps that need it, and closes it again whatever happens.

## Run It

From the repository the session belongs to:

```powershell
& ../SubZeroDev.Automation/Invoke-AdminSession.ps1 -ConfigPath deploy/identity-provider/admin-session.json -WhatIf
& ../SubZeroDev.Automation/Invoke-AdminSession.ps1 -ConfigPath deploy/identity-provider/admin-session.json
```

`-WhatIf` runs every check and lists what would run, and opens nothing. Without `-ConfigPath` the file is `.github/admin-session.json`. Use PowerShell 7.6 or later. Relative paths, and the folder each command starts from, are relative to the current folder.

## The File

[examples/admin-session.json](../examples/admin-session.json) is a complete one. Every field name is case-sensitive and an unknown field is an error.

| Field | Meaning |
|---|---|
| `SchemaVersion` | Required. `1` |
| `Name` | What the session is for, shown in the output |
| `LabelPrefix` | Lowercase letters, digits and hyphens. `{label}` is this followed by 12 random lowercase letters and digits, so the address cannot be guessed |
| `BaseUrl` | Required. The session's address, usually built from `{label}`. Available as `{baseUrl}` |
| `Prepare` | Optional. `Command` and `WorkingDirectory` as for `Open`, run first, before any variable is read and before anything opens. It takes no placeholders. For something like `tofu init`, whose staleness would fail both the open and the close. If it fails nothing was opened, so nothing is closed |
| `Open` | Required. `Command`: the program and its arguments, as a list. Optional `WorkingDirectory` |
| `Close` | Required. Same as `Open`. Optional `Verify`: `Url`, `Attempts` (3) and `DelaySeconds` (5). The session counts as closed when that address fails or answers 400 or above |
| `Variables` | Values the steps need, by name. Each is a `Command` (its trimmed output), or any of `Env`, `File`, `Value` and `Prompt`, where the first that answers wins in that order. `Env` is a User or process environment variable, `File` a file whose trimmed contents are the value, `Value` a default and `Prompt` a masked question. A value is a secret unless it is only a `Value`, or `"Secret": false` |
| `Environment` | Environment variables set for the steps, and put back afterwards. Values may use placeholders |
| `Steps` | Required, in order. Each has an optional `Name` and exactly one of `Run`, `Request` and `SetJson` |

A step is one of:

- `Run`: a list, the program and its arguments. A program given as a path (`./deploy/tofu.ps1`) is resolved from the current folder; anything else is looked up on `PATH`. `WorkingDirectory` is the folder it starts in.
- `Request`: `Method` (`GET` by default, `POST`, `PUT` or `DELETE`), `Url`, and `Form` or `Json` (objects of strings) and `Headers`. The answer is never printed. `Save` keeps one value of it: `Variable` names it and `Path` finds it, such as `access_token`, `[0].id` or `realm.keys[2].kid`. A saved value is a secret unless `"Secret": false`.
- `SetJson`: sets one top-level `Key` of the JSON file at `Path` to `Value`, keeping the other keys and their order.

`{name}` in a string is the value of that variable. `{label}` and `{baseUrl}` always exist, a `Save` defines its variable for the steps after it, and `{{` and `}}` are literal braces.

## What It Checks, and When

Before anything opens: the file's shape, that every `{name}` is defined before the place that uses it, that each script and folder exists and each program is on `PATH`, that each variable has a source that can answer, and that each `SetJson` file exists. A mistake stops the run with nothing changed.

Then it reads the variables, opens the session, runs the steps, and closes. Close runs even when a step failed. If it cannot confirm the session closed, the run fails loudly and prints the command to close it by hand.

## Secrets

A secret's value is never printed, never part of an error message and never needs to be on a command line:

- Output of a command passes through a mask, so a tool that echoes a secret shows `***`.
- A failed request names the method, the address and the status, never the body.
- Prefer `Environment` over an argument for handing a secret to a tool: an argument is visible in the process list.

A `Command` variable's standard error is discarded, so a tool cannot leak through it either. Keep the files a `File` names, and any var-file a `SetJson` writes, outside the repository.

## Checks

`tests/Test-AdminSession.ps1` runs a full session against stub commands and a local HTTP server: the label, the order, the environment, a request chain into a var-file, masking, a failed step that still closes, a close that fails or does not take effect, and the refusals above. CI runs it.
