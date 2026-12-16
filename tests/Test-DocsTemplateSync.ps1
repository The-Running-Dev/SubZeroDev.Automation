#requires -Version 7.6
# Checks Sync-DocsTemplate.ps1 against a template and projects built in a scratch folder under the temp
# directory. Nothing reaches GitHub.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false
$root = Split-Path -Parent $PSScriptRoot
$script = Join-Path $root 'Sync-DocsTemplate.ps1'
. (Join-Path $root 'internal' 'DocsTemplate.ps1')

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch

function Write-Raw([string]$Path, [string]$Text) {
    $null = New-Item -ItemType Directory -Force (Split-Path $Path)
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function Read-Raw([string]$Path) { [IO.File]::ReadAllText($Path) }

$templateDocs = "param(`n    [string]`$Tag = 'project-docs',`n    [string]`$BaseImage = 'ghcr.io/the-running-dev/docs-template:latest'`n)`nWrite-Host `$Tag`n"
$templateGate = "gate one`ngate two`ngate three`n"
$templateHome = "home one`nhome two`n"

function New-Template {
    $path = Join-Path $scratch "template-$([guid]::NewGuid().ToString('N'))"
    Write-Raw (Join-Path $path 'docs.ps1') $templateDocs
    Write-Raw (Join-Path $path 'Test-Documentation.ps1') $templateGate
    Write-Raw (Join-Path $path 'ConvertTo-DocumentationHomepage.ps1') $templateHome
    $path
}

function New-Project([string]$LocalRoot, [string]$Name, [hashtable]$Files) {
    foreach ($file in $Files.Keys) { Write-Raw (Join-Path $LocalRoot $Name $file) $Files[$file] }
}

function Invoke-Sync([string[]]$Arguments) {
    $output = pwsh -NoProfile -NonInteractive -File $script @Arguments 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
}

$checks = 0
function Check([string]$Name, [scriptblock]$Body) {
    & $Body
    $script:checks++
}

try {
    # The comparison rules.
    $docsFile = $script:DocsTemplateFile | Where-Object Project -EQ 'docs.ps1'
    Check 'preserved values are read' {
        $values = Get-DocsPreservedValue "[string]`$Tag = 'my-docs',`n[string]`$BaseImage = 'ghcr.io/x/y@sha256:abc'"
        Assert ($values.Tag -ceq 'my-docs' -and $values.BaseImage -ceq 'ghcr.io/x/y@sha256:abc') 'The Tag and BaseImage were not read from docs.ps1.'
    }
    Check 'a project with its own Tag is identical' {
        $result = Compare-DocsFile $docsFile $templateDocs ($templateDocs -replace 'project-docs', 'journal-docs')
        Assert ($result.Status -eq 'Identical') "A project differing only in Tag was $($result.Status)."
    }
    Check 'CRLF and a byte order mark are not drift' {
        $result = Compare-DocsFile ($script:DocsTemplateFile[1]) $templateGate ([char]0xFEFF + ($templateGate -replace "`n", "`r`n"))
        Assert ($result.Status -eq 'Identical') "CRLF with a BOM was $($result.Status)."
    }
    Check 'changed lines are counted' {
        $result = Compare-DocsFile ($script:DocsTemplateFile[1]) $templateGate "gate one`ngate TWO`ngate three`nextra`n"
        Assert ($result.Status -eq 'Drifted' -and $result.Added -eq 1 -and $result.Removed -eq 2) "Expected +1/-2, got +$($result.Added)/-$($result.Removed)."
    }
    Check 'a missing script is reported, not created' {
        Assert ((Compare-DocsFile $docsFile $templateDocs $null).Status -eq 'Missing') 'An absent script was not Missing.'
    }
    Check 'a template without the parameter default is refused' {
        $threw = $false
        try { Get-DocsExpectedContent $docsFile 'no defaults here' "[string]`$Tag = 'a'" | Out-Null } catch { $threw = $true }
        Assert $threw 'A template without a Tag default was accepted.'
    }
    Check 'a dollar sign in a preserved value is kept literally' {
        $expected = Get-DocsExpectedContent $docsFile $templateDocs ($templateDocs -replace 'project-docs', 'a$1b')
        Assert ($expected.Contains("'a`$1b'")) 'A $ in the Tag was read as a group reference.'
    }

    # The script, offline.
    $template = New-Template
    $local = Join-Path $scratch 'projects'
    $same = @{ 'docs.ps1' = ($templateDocs -replace 'project-docs', 'same-docs'); 'build/Test-Documentation.ps1' = $templateGate; 'build/ConvertTo-DocumentationHomepage.ps1' = $templateHome }
    New-Project $local 'Same' $same
    New-Project $local 'Old' @{ 'docs.ps1' = ($templateDocs -replace 'project-docs', 'old-docs' -replace 'write-host', 'Write-Output'); 'build/Test-Documentation.ps1' = "gate one`nold two`n"; 'build/ConvertTo-DocumentationHomepage.ps1' = $templateHome }
    New-Project $local 'Bare' @{ 'build/Test-Documentation.ps1' = $templateGate }
    $common = @('-TemplatePath', $template, '-LocalRoot', $local)

    Check 'an identical project exits 0' {
        $run = Invoke-Sync (@('-Repository', 'o/Same') + $common)
        Assert ($run.ExitCode -eq 0 -and $run.Output -match '3 identical, 0 drifted, 0 missing') "Identical project: exit $($run.ExitCode). $($run.Output)"
    }
    Check 'drift exits 1 and is named' {
        $run = Invoke-Sync (@('-Repository', 'o/Same,o/Old,o/Bare') + $common)
        Assert ($run.ExitCode -eq 1) "Drift exited $($run.ExitCode)."
        Assert ($run.Output -match '(?m)o/Old\s+build/Test-Documentation\.ps1\s+Drifted\s+2\s+1') "The drifted gate was not reported. $($run.Output)"
        Assert ($run.Output -match '(?m)o/Bare\s+docs\.ps1\s+Missing') "The missing docs.ps1 was not reported. $($run.Output)"
        Assert ($run.Output -match '5 identical, 2 drifted, 2 missing') "The summary is wrong. $($run.Output)"
    }
    Check 'a report changes nothing' {
        Assert ((Read-Raw (Join-Path $local 'Old' 'build' 'Test-Documentation.ps1')) -ceq "gate one`nold two`n") 'A report rewrote a file.'
    }
    Check 'apply rewrites drift, keeps the project values, and leaves the rest' {
        $run = Invoke-Sync (@('-Repository', 'o/Old,o/Bare', '-Apply') + $common)
        Assert ($run.ExitCode -eq 0) "Apply exited $($run.ExitCode). $($run.Output)"
        Assert ((Read-Raw (Join-Path $local 'Old' 'build' 'Test-Documentation.ps1')) -ceq $templateGate) 'The gate was not brought to the template.'
        $docs = Read-Raw (Join-Path $local 'Old' 'docs.ps1')
        Assert ($docs.Contains("'old-docs'") -and $docs.Contains('Write-Host') -and -not $docs.Contains("'project-docs'")) 'docs.ps1 lost its Tag or kept the old body.'
        Assert (-not $docs.Contains("`r")) 'A written file has CRLF line endings.'
        Assert (-not (Test-Path (Join-Path $local 'Bare' 'docs.ps1'))) 'A missing script was created.'
    }
    Check 'after apply the projects are in sync' {
        $run = Invoke-Sync (@('-Repository', 'o/Same,o/Old') + $common)
        Assert ($run.ExitCode -eq 0) "After apply exited $($run.ExitCode). $($run.Output)"
    }
    Check 'half the offline options is refused' {
        $run = Invoke-Sync @('-LocalRoot', $local)
        Assert ($run.ExitCode -ne 0 -and $run.Output -match 'go together') "A lone -LocalRoot was accepted. $($run.Output)"
    }
}
finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Docs template sync checks passed ($checks cases)."
exit 0
