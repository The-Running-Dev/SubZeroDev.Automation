#requires -Version 7.6
<#
.SYNOPSIS
Reports how far projects' documentation scripts have drifted from Docs-Template, and optionally opens a pull
request in each drifted project that brings them back in line.

.DESCRIPTION
Docs-Template's installer writes three scripts into a project: docs.ps1, build/Test-Documentation.ps1 and
build/ConvertTo-DocumentationHomepage.ps1. Nothing keeps them current afterwards, so projects fall behind
the template's fixes. This compares each project's copy with the template at -TemplateRef and reports it as
Identical, Drifted (with the lines added and removed) or Missing. The exit code is 1 when anything drifted.

The project's own Tag and BaseImage in docs.ps1 are kept and never counted as drift. A script a project
does not have is reported and never created. Workflows are not touched: the installer deletes docs.yml, which
projects use to call the shared docs workflow, so this does not run it.

-Apply clones each drifted project into -WorkDirectory, runs the project's documentation gate before and
after, commits the new scripts to -Branch and opens a non-draft pull request against the project's default
branch. It stops at the pull request; merging stays with the owner. A project whose -Branch already exists
on the remote is skipped, so a pull request in review is not overwritten.

With -LocalRoot and -TemplatePath nothing touches GitHub: projects are read from <LocalRoot>/<name>/ and the
template from the three files in -TemplatePath, and -Apply rewrites the project's files in place. This is
how the tests run.

.EXAMPLE
./Sync-DocsTemplate.ps1

.EXAMPLE
./Sync-DocsTemplate.ps1 -Repository The-Running-Dev/SubZeroDev.Journal -Apply
#>
[CmdletBinding()]
param(
    # owner/name of each project to check. A comma-separated list works too, for pwsh -File.
    [string[]]$Repository = @(
        'The-Running-Dev/SubZeroDev.GameEngine'
        'The-Running-Dev/SubZeroDev.GameOfLife'
        'The-Running-Dev/SubZeroDev.GitHub'
        'The-Running-Dev/SubZeroDev.Journal'
        'The-Running-Dev/SubZeroDev.PSGenerator'
        'The-Running-Dev/SubZeroDev.Platform'
        'The-Running-Dev/SubZeroDev.PluginContract'
        'The-Running-Dev/SubZeroDev.Plugins.GitHub'
        'The-Running-Dev/SubZeroDev.SunTrap'
        'The-Running-Dev/SubZeroDev.WinGet'
    ),
    [ValidatePattern('^[^/\s]+/[^/\s]+$')][string]$TemplateRepository = 'The-Running-Dev/Docs-Template',
    # The branch, tag or commit of the template to compare against.
    [string]$TemplateRef = 'main',
    # A folder holding the template's three scripts by file name, in place of the template repository.
    [string]$TemplatePath,
    # A folder holding each project as <name>/, in place of GitHub.
    [string]$LocalRoot,
    # Opens a pull request in each drifted project. With -LocalRoot, rewrites the files in place.
    [switch]$Apply,
    # The branch the pull request comes from.
    [string]$Branch = 'sync-docs-template',
    # Where -Apply clones the projects. A new folder under the temp directory by default.
    [string]$WorkDirectory,
    # Does not run the project's documentation gate around the update.
    [switch]$SkipGate
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

. (Join-Path $PSScriptRoot 'internal' 'DocsTemplate.ps1')

if ([bool]$LocalRoot -ne [bool]$TemplatePath) { throw '-LocalRoot and -TemplatePath go together: give both or neither.' }
$offline = [bool]$LocalRoot

$Repository = @($Repository -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
foreach ($repo in $Repository) { if ($repo -notmatch '^[^/\s]+/[^/\s]+$') { throw "'$repo' is not owner/name." } }

# The text of a file in a GitHub repository at a ref, or $null when it is not there. Read as base64 so the
# bytes, trailing newline included, arrive as they are.
function Get-GitHubFile([string]$Repo, [string]$Path, [string]$Ref) {
    $output = @(gh api "repos/$Repo/contents/${Path}?ref=$([uri]::EscapeDataString($Ref))" --jq .content 2>&1)
    if ($LASTEXITCODE -ne 0) {
        if (($output -join "`n") -match 'HTTP 404') { return $null }
        throw "gh could not read $Repo/${Path}@${Ref}: $($output -join ' ')"
    }
    [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((($output -join '') -replace '\s', '')))
}

function Get-LocalFile([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Leaf) { [IO.File]::ReadAllText($Path) } else { $null }
}

# LF and no byte order mark, as the installer writes them.
function Write-DocsFile([string]$Path, [string]$Text) {
    $null = New-Item -ItemType Directory -Force (Split-Path $Path)
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function Invoke-Native([string]$What) {
    $output = @(& $args[0] @($args | Select-Object -Skip 1) 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "$What failed ($LASTEXITCODE): $($output -join ' ')" }
    $output
}

# Runs the project's documentation gate in a clone. Returns 'passed', 'failed' with its last lines, or
# 'not present'.
function Invoke-DocumentationGate([string]$Folder) {
    $gate = Join-Path $Folder 'build' 'Test-Documentation.ps1'
    if (-not (Test-Path -LiteralPath $gate)) { return 'not present' }
    Push-Location $Folder
    try {
        $output = @(pwsh -NoProfile -NonInteractive -File $gate 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -eq 0) { return 'passed' }
        'failed: ' + (($output | Where-Object { $_.Trim() } | Select-Object -Last 4) -join ' | ')
    }
    finally { Pop-Location }
}

# Template text, by project file path.
$templateText = @{}
$templateLabel = 'local'
if ($offline) {
    foreach ($file in $script:DocsTemplateFile) {
        $text = Get-LocalFile (Join-Path $TemplatePath (Split-Path -Leaf $file.Template))
        if ($null -eq $text) { throw "$TemplatePath has no $(Split-Path -Leaf $file.Template)." }
        $templateText[$file.Project] = $text
    }
}
else {
    $templateLabel = (@(gh api "repos/$TemplateRepository/commits/$([uri]::EscapeDataString($TemplateRef))" --jq .sha 2>&1) -join '')
    if ($LASTEXITCODE -ne 0 -or $templateLabel -notmatch '^[0-9a-f]{40}$') { throw "gh could not resolve $TemplateRepository@${TemplateRef}: $templateLabel" }
    foreach ($file in $script:DocsTemplateFile) {
        $text = Get-GitHubFile $TemplateRepository $file.Template $templateLabel
        if ($null -eq $text) { throw "$TemplateRepository@$templateLabel has no $($file.Template)." }
        $templateText[$file.Project] = $text
    }
}

$results = foreach ($repo in $Repository) {
    $name = $repo.Split('/')[1]
    $default = $null
    foreach ($file in $script:DocsTemplateFile) {
        if ($offline) { $project = Get-LocalFile (Join-Path $LocalRoot $name $file.Project) }
        else {
            if (-not $default) { $default = (@(gh api "repos/$repo" --jq .default_branch 2>&1) -join '').Trim(); if ($LASTEXITCODE -ne 0) { throw "gh could not read $repo`: $default" } }
            $project = Get-GitHubFile $repo $file.Project $default
        }
        $comparison = Compare-DocsFile $file $templateText[$file.Project] $project
        [pscustomobject]@{ Repository = $repo; File = $comparison.File; Status = $comparison.Status; Added = $comparison.Added; Removed = $comparison.Removed; Expected = $comparison.Expected; Default = $default }
    }
}
$results = @($results)

$results | Select-Object Repository, File, Status, Added, Removed | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$drifted = @($results | Where-Object Status -EQ 'Drifted')
$summary = "$(@($results | Where-Object Status -EQ 'Identical').Count) identical, $($drifted.Count) drifted, $(@($results | Where-Object Status -EQ 'Missing').Count) missing against template $templateLabel."
Write-Host $summary

if (-not $Apply) {
    if ($drifted) { exit 1 }
    exit 0
}

if ($offline) {
    foreach ($item in $drifted) { Write-DocsFile (Join-Path $LocalRoot $item.Repository.Split('/')[1] $item.File) $item.Expected }
    Write-Host "Rewrote $($drifted.Count) file(s) in place."
    exit 0
}

if (-not $WorkDirectory) { $WorkDirectory = Join-Path ([IO.Path]::GetTempPath()) "docs-sync-$([guid]::NewGuid().ToString('N'))" }
$null = New-Item -ItemType Directory -Force $WorkDirectory
$failed = 0
foreach ($group in ($drifted | Group-Object Repository)) {
    $repo = $group.Name
    $name = $repo.Split('/')[1]
    try {
        $remote = @(git ls-remote --heads "https://github.com/$repo.git" $Branch 2>&1)
        if ($LASTEXITCODE -ne 0) { throw "git ls-remote failed: $($remote -join ' ')" }
        if ($remote.Count -gt 0) { Write-Host "$repo`: branch $Branch already exists; skipped."; continue }

        $folder = Join-Path $WorkDirectory $name
        $null = Invoke-Native "git clone $repo" git clone --quiet --depth 1 "https://github.com/$repo.git" $folder
        $base = $group.Group[0].Default
        $null = Invoke-Native 'git switch' git -C $folder switch --quiet -c $Branch

        $before = $SkipGate ? 'skipped' : (Invoke-DocumentationGate $folder)
        foreach ($item in $group.Group) { Write-DocsFile (Join-Path $folder $item.File) $item.Expected }
        $after = $SkipGate ? 'skipped' : (Invoke-DocumentationGate $folder)
        if ($before -eq 'passed' -and $after -ne 'passed') { throw "the documentation gate passed before the update and does not after it (clone kept at $folder): $after" }

        foreach ($item in $group.Group) { $null = Invoke-Native 'git add' git -C $folder add '--' $item.File }
        $null = Invoke-Native 'git diff --check' git -C $folder diff --cached --check
        $short = $templateLabel.Substring(0, 7)
        $null = Invoke-Native 'git commit' git -C $folder commit --quiet -m "Sync documentation scripts with Docs-Template $short"
        $null = Invoke-Native 'git push' git -C $folder push --quiet -u origin $Branch

        $changes = ($group.Group | ForEach-Object { "- ``$($_.File)``: +$($_.Added) / -$($_.Removed) lines" }) -join "`n"
        $body = @"
Brings this project's documentation scripts in line with [$TemplateRepository@$short](https://github.com/$TemplateRepository/commit/$templateLabel).

$changes

The project's own ``Tag`` and ``BaseImage`` in ``docs.ps1`` are kept. Workflows are untouched.

Documentation gate (``build/Test-Documentation.ps1``) run in a clone: before this change **$before**, after it **$after**.

Opened by ``Sync-DocsTemplate.ps1`` in The-Running-Dev/SubZeroDev.Automation.
"@
        $url = Invoke-Native "gh pr create in $repo" gh pr create --repo $repo --base $base --head $Branch --title "Sync documentation scripts with Docs-Template $short" --body $body
        Write-Host "$repo`: $($url | Where-Object { $_ -match '^https://github\.com/.+/pull/\d+$' } | Select-Object -Last 1)"
    }
    catch {
        $failed++
        Write-Host "$repo`: $($_.Exception.Message)"
    }
}
if ($failed) { exit 1 }
exit 0
