#requires -Version 7.6
# Checks the committed upgrade scenarios without a VM or packages: their structure, that the versions in the
# package names, variables and ApplyUpdate step agree, and that every guest hook exists, is ASCII and parses.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
$upgrades = Join-Path $root 'upgrades'

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$folders = @(Get-ChildItem -LiteralPath $upgrades -Directory)
Assert ($folders.Count -ge 5) "Expected at least 5 upgrade scenario folders, found $($folders.Count)."
foreach ($folder in $folders) {
    $name = $folder.Name
    $path = Join-Path $folder.FullName 'upgrade.json'
    Assert (Test-Path -LiteralPath $path) "${name}: upgrade.json is missing."
    $scenario = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
    $unknown = @($scenario.Keys | Where-Object { $_ -notin 'SchemaVersion', 'Name', 'Packages', 'Variables', 'Steps' })
    Assert (-not $unknown) "${name}: unknown field $($unknown -join ', ')."
    Assert ($scenario.SchemaVersion -eq 1) "${name}: SchemaVersion must be 1."

    $ids = @($scenario.Steps | ForEach-Object { $_.Id })
    # An app updated with ApplyUpdate ends with start-updated-app; the updater probe updates itself in self-update.
    $apply = @($scenario.Steps | Where-Object Action -eq 'ApplyUpdate')
    $stepPattern = if ($apply.Count) { '^install-previous,.*apply-candidate,.*start-updated' } else { '^install-previous,.*self-update$' }
    Assert (($ids -join ',') -match $stepPattern) "${name}: unexpected steps $($ids -join ', ')."
    Assert (@($ids | Select-Object -Unique).Count -eq $ids.Count) "${name}: step IDs are not unique."
    foreach ($step in $scenario.Steps) {
        Assert ($step.Account -eq 'Standard') "${name}/$($step.Id): upgrade steps run as the standard account."
        if ($step.Contains('Package')) { Assert ($scenario.Packages.Contains($step.Package)) "${name}/$($step.Id): package '$($step.Package)' is not defined." }
        if ($step.Contains('Script')) {
            $hook = [IO.Path]::GetFullPath((Join-Path $folder.FullName $step.Script))
            Assert ($hook.StartsWith($folder.FullName + [IO.Path]::DirectorySeparatorChar)) "${name}/$($step.Id): the hook leaves the scenario folder."
            Assert (Test-Path -LiteralPath $hook -PathType Leaf) "${name}/$($step.Id): hook $($step.Script) is missing."
        }
    }

    # The previous and candidate packages carry the versions the scenario says it tests.
    $previousVersion = $scenario.Variables.PreviousVersion
    $candidateVersion = $scenario.Variables.CandidateVersion
    Assert ($previousVersion -and $candidateVersion -and $previousVersion -ne $candidateVersion) "${name}: the versions must be set and differ."
    Assert ($scenario.Packages.previous -like "*$previousVersion*") "${name}: the previous package is not version $previousVersion."
    Assert ($scenario.Packages.candidate -like "*$candidateVersion*") "${name}: the candidate package is not version $candidateVersion."
    if ($apply.Count) {
        Assert ($apply.Count -eq 1) "${name}: expected one ApplyUpdate step."
        Assert ($apply[0].ExpectedVersion -eq $candidateVersion) "${name}: ApplyUpdate expects $($apply[0].ExpectedVersion), not $candidateVersion."
        Assert ($apply[0].Package -eq 'candidate') "${name}: ApplyUpdate must use the candidate package."
        Assert (@($apply[0].PreservedFiles).Count -ge 1) "${name}: ApplyUpdate keeps no preserved file."
        Assert ($apply[0].InstallRoot -like '%LOCALAPPDATA%\*') "${name}: the install root must be under %LOCALAPPDATA%."
    }

    # Guest hooks run alone in Windows PowerShell 5.1: ASCII, no byte order mark, no parse errors.
    foreach ($hook in Get-ChildItem -LiteralPath (Join-Path $folder.FullName 'hooks') -Filter *.ps1) {
        $bytes = [IO.File]::ReadAllBytes($hook.FullName)
        Assert (-not ($bytes | Where-Object { $_ -gt 127 })) "${name}/$($hook.Name): contains non-ASCII bytes."
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseInput([Text.Encoding]::ASCII.GetString($bytes), [ref]$null, [ref]$errors)
        if ($errors) { throw "${name}/$($hook.Name): $($errors[0].Message)" }
    }
}
'Upgrade scenario checks passed.'
