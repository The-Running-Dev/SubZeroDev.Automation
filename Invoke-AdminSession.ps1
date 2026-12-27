#requires -Version 7.6
<#
.SYNOPSIS
Runs a short admin session end to end from a JSON file: opens it, runs the steps that need it, and closes it
again whatever happens. For work that must reach an admin API which is not public, such as a temporary
tunnel route to an identity provider, so the whole procedure is one command rather than a list of steps.

.DESCRIPTION
Run it from the repository the session belongs to. The file (by default .github/admin-session.json) says:

- Prepare (optional): a command run before anything opens, such as `tofu init`, so a stale module cache
  cannot fail the open and the close alike. It runs first, takes no placeholders, and if it fails nothing
  was opened, so nothing is closed.
- Open and Close: the commands that open and close the session. Open gets a fresh, unguessable {label}
  (LabelPrefix and 12 random lowercase letters and digits). Before the first step, the run waits until
  Open.Verify.Url ({baseUrl}) answers below 400. Close runs in a `finally`, so a failed step or Ctrl+C still
  closes the session; Close.Verify then checks that the session's address no longer answers.
- Variables: values the steps need, each from the output of a Command, or the first of these that answers:
  an Env (User, then process, environment variable), a File (its trimmed contents), a Value (a default) and
  a Prompt (a masked question). A value is a secret unless it is only a Value, or "Secret": false.
- Environment: variables set for the steps only, and put back afterwards.
- Steps, in order, each one of:
    Run      a program and its arguments, from WorkingDirectory;
    Request  an HTTP request whose answer is never printed, and from which Save keeps one value (a path
             such as access_token or [0].id) in a variable;
    SetJson  sets one top-level key of a JSON file, such as a var-file, keeping the rest.

{name} in a string is the value of a variable, {label} and {baseUrl} are always defined, and {{ and }} are
literal braces. Every file, folder, program, variable and placeholder is checked before the session opens, so
a mistake changes nothing. A secret's value never appears on screen, in an error message or on a command line:
command output is masked, and a Request failure names the status, or why there was no answer.

-WhatIf runs those checks and lists what would run, and opens nothing.

.EXAMPLE
../SubZeroDev.Automation/Invoke-AdminSession.ps1 -ConfigPath deploy/identity-provider/invite-client.json -WhatIf

.EXAMPLE
../SubZeroDev.Automation/Invoke-AdminSession.ps1 -ConfigPath deploy/identity-provider/invite-client.json
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    # The session file. A relative path is resolved from the current folder, which is also the folder the
    # commands in it start from.
    [string]$ConfigPath = '.github/admin-session.json'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

. (Join-Path $PSScriptRoot 'internal' 'AdminSession.ps1')

$root = (Get-Location).ProviderPath
$path = Resolve-SettingPath $ConfigPath $root
if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "$ConfigPath does not exist. Pass -ConfigPath, or run this from the repository that holds .github/admin-session.json." }
$config = Read-AdminSessionFile $path
$interactive = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected
$problems = @(Test-AdminSessionInput $config $root $interactive)
if ($problems) { throw "$path cannot run:`n  - $($problems -join "`n  - ")" }

$list = @()
if ($config.Prepare) { $list += "Prepare ($($config.Prepare.Command -join ' '))" }
$list += "Open the session ($($config.Open.Command -join ' '))"
$list += "Wait for $($config.Open.Verify.Url) to answer"
$list += $config.Steps | ForEach-Object { "$($_.Name) ($($_.Kind))" }
$list += "Close the session ($($config.Close.Command -join ' ')), and check that it is closed"
if (-not $PSCmdlet.ShouldProcess($config.Name, "Open, run $($config.Steps.Count) steps, close")) {
    $list | ForEach-Object { Write-Host "  - $_" }
    return
}

$values = [ordered]@{}
$secrets = [Collections.Generic.List[string]]::new()
function Expand-Command([string[]]$Command) { @($Command | ForEach-Object { Expand-Placeholder $_ $values }) }
function Get-Folder([string]$WorkingDirectory) { $WorkingDirectory ? (Resolve-SettingPath $WorkingDirectory $root) : $root }

# Prepare comes first, before a variable's command runs: a stale `tofu init` fails those too.
if ($config.Prepare) {
    Write-Host "$($config.Name): preparing"
    Invoke-CommandStep $config.Prepare.Command (Get-Folder $config.Prepare.WorkingDirectory) $root $secrets
}

# Every variable is read before the session opens, so a missing value cannot leave one open.
foreach ($name in $config.Variables.Keys) {
    $variable = $config.Variables[$name]
    $values[$name] = Resolve-AdminSessionVariable $name $variable $root $values
    if ($variable.Secret) { $secrets.Add($values[$name]) }
}
$values['label'] = New-SessionLabel $config.LabelPrefix
$values['baseUrl'] = Expand-Placeholder $config.BaseUrl $values

# A file a SetJson step names through a variable is checked now too, while nothing is open yet.
foreach ($step in $config.Steps | Where-Object { $_.Kind -eq 'SetJson' }) {
    try { $file = Resolve-SettingPath (Expand-Placeholder $step.SetJson.Path $values) $root } catch { continue }
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "$($step.Name): $file does not exist." }
}

$saved = @{}
$failure = $null
$opened = $false
$finished = $false
Write-Host "$($config.Name): opening $($values['baseUrl'])"
try {
    $opened = $true
    Invoke-CommandStep (Expand-Command $config.Open.Command) (Get-Folder $config.Open.WorkingDirectory) $root $secrets
    $wait = $config.Open.Verify
    $address = Expand-Placeholder $wait.Url $values
    Write-Host "  waiting for $(Protect-Output $address $secrets) to answer"
    Wait-AddressOpen $address $wait.Attempts $wait.DelaySeconds $secrets
    foreach ($name in $config.Environment.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, (Expand-Placeholder $config.Environment[$name] $values), 'Process')
    }
    $number = 0
    foreach ($step in $config.Steps) {
        $number++
        Write-Host "[$number/$($config.Steps.Count)] $($step.Name)"
        switch ($step.Kind) {
            'Run' { Invoke-CommandStep (Expand-Command $step.Command) (Get-Folder $step.WorkingDirectory) $root $secrets }
            'Request' {
                $saveVariable = $step.Request.Save
                $answer = Invoke-RequestStep $step.Request $values $secrets
                if ($saveVariable) {
                    $values[$saveVariable.Variable] = $answer
                    if ($saveVariable.Secret) { $secrets.Add($answer) }
                }
            }
            'SetJson' {
                $file = Resolve-SettingPath (Expand-Placeholder $step.SetJson.Path $values) $root
                if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "$file does not exist." }
                Set-JsonValue $file $step.SetJson.Key (Expand-Placeholder $step.SetJson.Value $values)
                Write-Host "  set $($step.SetJson.Key) in $file"
            }
        }
    }
    $finished = $true
}
catch { $failure = $_; $finished = $true }
finally {
    # Everything from here on is in the finally, so Ctrl+C, which skips what follows it, still closes.
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
    if ($opened) {
        Write-Host "$($config.Name): closing$($finished ? '' : ' after an interruption. Do not press Ctrl+C again')"
        $closeProblem = $null
        try {
            Invoke-CommandStep (Expand-Command $config.Close.Command) (Get-Folder $config.Close.WorkingDirectory) $root $secrets
            $verify = $config.Close.Verify
            if ($verify) {
                $address = Expand-Placeholder $verify.Url $values
                $closed = $false
                for ($attempt = 1; $attempt -le $verify.Attempts -and -not $closed; $attempt++) {
                    if ($attempt -gt 1) { Start-Sleep -Seconds $verify.DelaySeconds }
                    $closed = Test-AddressClosed $address
                }
                if (-not $closed) { throw "$address still answers after $($verify.Attempts) checks." }
                Write-Host "  $address no longer answers"
            }
        }
        catch { $closeProblem = $_.Exception.Message }
        if ($closeProblem) {
            $message = "The session is NOT confirmed closed: $closeProblem Close it by hand: $($config.Close.Command -join ' ')"
            if ($failure) { $message += "`nThe run also failed: $($failure.Exception.Message)" }
            # An interrupted run drops what a finally throws, so say it here as well.
            if (-not $finished) { Write-Warning $message }
            throw $message
        }
    }
}
if ($failure) { throw "$($config.Name) failed, and the session was closed. $($failure.Exception.Message)" }
Write-Host "$($config.Name): done"
