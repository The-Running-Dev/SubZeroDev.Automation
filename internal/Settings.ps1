# Shared helpers for the config-driven scripts: reading and checking JSON settings files, resolving
# their paths, and saving them back. Every check throws before the calling script changes anything.

# Reads a JSON object, rejects fields not in Fields and requires "SchemaVersion": 1.
function Read-JsonFile([string]$Path, [string[]]$Fields) {
    try { $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable }
    catch { throw "$Path is not valid JSON. $($_.Exception.Message)" }
    if ($data -isnot [Collections.IDictionary]) { throw "$Path must hold a JSON object." }
    Assert-KnownField $data $Fields $Path
    $version = $data['SchemaVersion']
    if (-not ($version -is [long] -or $version -is [int]) -or $version -ne 1) { throw "$Path needs `"SchemaVersion`": 1." }
    $data
}

# A misspelled field would otherwise be ignored silently and its default used instead.
function Assert-KnownField([Collections.IDictionary]$Data, [string[]]$Fields, [string]$Where) {
    foreach ($name in $Data.PSBase.Keys) {
        if ($name -cnotin $Fields) { throw "$Where has an unknown field '$name'. Known fields: $($Fields -join ', ')." }
    }
}

# Returns one field's value, or $null when it is absent. Type is String (non-empty), Bool, or Integer,
# with Minimum and Maximum bounding an Integer.
function Get-Setting {
    param(
        [Collections.IDictionary]$Data,
        [string]$Name,
        [string]$Where,
        [ValidateSet('String', 'Bool', 'Integer')][string]$Type = 'String',
        [long]$Minimum = [long]::MinValue,
        [long]$Maximum = [long]::MaxValue
    )
    if (-not $Data.Contains($Name)) { return $null }
    $value = $Data[$Name]
    switch ($Type) {
        'Bool' {
            if ($value -isnot [bool]) { throw "${Where}: $Name must be true or false." }
            return $value
        }
        'Integer' {
            if (-not ($value -is [long] -or $value -is [int]) -or $value -lt $Minimum -or $value -gt $Maximum) {
                throw "${Where}: $Name must be a whole number from $Minimum to $Maximum."
            }
            return [int]$value
        }
    }
    if ($value -isnot [string] -or -not $value.Trim()) { throw "${Where}: $Name must be a non-empty string." }
    $value
}

# Expands a leading ~ to the home folder, which PowerShell leaves alone in a string, and resolves a
# relative path from BaseDirectory.
function Resolve-SettingPath([string]$Path, [string]$BaseDirectory) {
    if ($Path -eq '~' -or $Path -match '^~[\\/]') {
        $rest = $Path.Substring(1).TrimStart('\', '/')
        $Path = $rest ? (Join-Path $HOME $rest) : $HOME
    }
    [IO.Path]::GetFullPath($Path, $BaseDirectory)
}

function Test-InsideFolder([string]$Path, [string]$Folder) {
    $relative = [IO.Path]::GetRelativePath($Folder, $Path)
    -not ($relative -eq '..' -or $relative.StartsWith("..$([IO.Path]::DirectorySeparatorChar)") -or [IO.Path]::IsPathRooted($relative))
}

# The form a path is saved in: inside Root relative to it, under the home folder as ~/..., anywhere else
# in full. Forward slashes keep the file the same on every machine.
function ConvertTo-StoredPath([string]$Path, [string]$Root) {
    if (Test-InsideFolder $Path $Root) { return [IO.Path]::GetRelativePath($Root, $Path).Replace('\', '/') }
    if (Test-InsideFolder $Path $HOME) { return "~/$([IO.Path]::GetRelativePath($HOME, $Path).Replace('\', '/'))" }
    $Path
}

# Written beside the file and then moved over it, so an interrupted write cannot leave half a file.
function Save-JsonFile([string]$Path, $Data) {
    New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temporary, (ConvertTo-Json -InputObject $Data -Depth 5) + [Environment]::NewLine)
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}
