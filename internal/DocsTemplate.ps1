# The comparison rules for Sync-DocsTemplate.ps1: which template scripts a project carries, which values
# in them belong to the project, and how a project's copy differs from the template's.
#
# The Docs-Template installer (scripts/setup-docs.ps1) writes these three scripts into a project with a few
# values substituted. docs.ps1 gets the project's image Tag and BaseImage; the other two are verbatim at the
# default ScriptDir and ConfigDir. So the copy a project should have is the template's text with the
# project's own Tag and BaseImage kept, and anything else that differs is drift.

# One entry per synced script: where the template keeps it, where a project keeps it, and whether it carries
# project values (Preserve).
$script:DocsTemplateFile = @(
    [pscustomobject]@{ Template = 'scripts/template/docs.ps1'; Project = 'docs.ps1'; Preserve = $true }
    [pscustomobject]@{ Template = 'scripts/template/Test-Documentation.ps1'; Project = 'build/Test-Documentation.ps1'; Preserve = $false }
    [pscustomobject]@{ Template = 'scripts/template/ConvertTo-DocumentationHomepage.ps1'; Project = 'build/ConvertTo-DocumentationHomepage.ps1'; Preserve = $false }
)

# The parameter defaults in docs.ps1 that the installer sets per project. Group 1 is the text before the
# value and group 2 the text after it.
$script:DocsPreservedPattern = [ordered]@{
    Tag       = '(\[string\]\$Tag = '')[^'']*('')'
    BaseImage = '(\[string\]\$BaseImage = '')[^'']*('')'
}

# Text with LF line endings and no byte order mark, which is how the installer writes these files.
function ConvertTo-DocsLfText([string]$Text) {
    $Text.TrimStart([char]0xFEFF) -replace "`r`n", "`n"
}

# The project's own values in a copy of docs.ps1, as a hashtable of Tag and BaseImage. A value the copy does
# not set is left out.
function Get-DocsPreservedValue([string]$Content) {
    $values = @{}
    foreach ($name in $script:DocsPreservedPattern.Keys) {
        $match = [regex]::Match($Content, $script:DocsPreservedPattern[$name])
        if ($match.Success) { $values[$name] = $match.Value.Substring($match.Groups[1].Length, $match.Length - $match.Groups[1].Length - $match.Groups[2].Length) }
    }
    $values
}

# The template's docs.ps1 with each value in Values put in place of the template's own. The template must
# still hold every one of them; if it does not, the installer and this script have drifted apart.
function Set-DocsPreservedValue([string]$Content, [hashtable]$Values) {
    foreach ($name in $Values.Keys) {
        $regex = [regex]::new($script:DocsPreservedPattern[$name])
        if (-not $regex.IsMatch($Content)) { throw "The template's docs.ps1 has no '$name' parameter default; Sync-DocsTemplate.ps1 needs updating." }
        $Content = $regex.Replace($Content, '${1}' + ([string]$Values[$name]).Replace('$', '$$') + '${2}', 1)
    }
    $Content
}

# What a project's copy of a script should say: the template's text, with the project's own values kept for
# the scripts that carry them. Project is the project's current copy, or $null when it has none.
function Get-DocsExpectedContent($File, [string]$Template, $Project) {
    $expected = ConvertTo-DocsLfText $Template
    if ($File.Preserve -and $null -ne $Project) {
        $expected = Set-DocsPreservedValue $expected (Get-DocsPreservedValue (ConvertTo-DocsLfText $Project))
    }
    $expected
}

# How many lines Expected has that Actual lacks (Added) and the other way round (Removed). Order does not
# matter; a line moved is not counted.
function Get-DocsLineDifference([string]$Expected, [string]$Actual) {
    # Ordinal: a hashtable ignores case, and a case change is a change.
    $count = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
    foreach ($line in $Actual.Split("`n")) { $count[$line] = 1 + $(if ($count.ContainsKey($line)) { $count[$line] } else { 0 }) }
    $added = 0
    foreach ($line in $Expected.Split("`n")) {
        if ($count.ContainsKey($line) -and $count[$line] -gt 0) { $count[$line]-- } else { $added++ }
    }
    $removed = 0
    foreach ($value in $count.Values) { $removed += $value }
    [pscustomobject]@{ Added = $added; Removed = $removed }
}

# Compares one project script with what it should say. Status is Identical, Drifted or Missing; Expected is
# the text to write when it drifted.
function Compare-DocsFile($File, [string]$Template, $Project) {
    if ($null -eq $Project) {
        return [pscustomobject]@{ File = $File.Project; Status = 'Missing'; Added = 0; Removed = 0; Expected = $null }
    }
    $expected = Get-DocsExpectedContent $File $Template $Project
    $actual = ConvertTo-DocsLfText $Project
    if ($expected -ceq $actual) {
        return [pscustomobject]@{ File = $File.Project; Status = 'Identical'; Added = 0; Removed = 0; Expected = $expected }
    }
    $difference = Get-DocsLineDifference $expected $actual
    [pscustomobject]@{ File = $File.Project; Status = 'Drifted'; Added = $difference.Added; Removed = $difference.Removed; Expected = $expected }
}
