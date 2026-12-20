function Resolve-ScenarioFile([string]$root, [string]$relative) {
    if (-not $relative -or [IO.Path]::IsPathRooted($relative)) { throw "Expected a scenario-relative file, got '$relative'." }
    $full = [IO.Path]::GetFullPath($relative, $root)
    if (-not $full.StartsWith($root.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Input '$relative' must be inside the scenario directory."
    }
    $file = Get-Item -LiteralPath $full
    if ($file.PSIsContainer) { throw "Expected a file at '$relative'." }
    $file.FullName
}

function Read-Scenario([string]$path) {
    $file = Get-Item -LiteralPath $path
    $data = switch ($file.Extension) {
        '.json' {
            # Keep array roots intact so a single object wrapped in an array is rejected.
            Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate -DateKind String
        }
        '.psd1' { Import-PowerShellDataFile -LiteralPath $file.FullName }
        default { throw "Scenario '$path' must have a .json or .psd1 extension." }
    }
    # A misspelled top-level field would otherwise be ignored silently.
    if ($data -is [System.Collections.IDictionary]) {
        $fields = 'SchemaVersion','Name','Steps','Variables','Packages'
        foreach ($key in $data.Keys) {
            if ($key -cnotin $fields) { throw "Scenario '$path' has an unknown field '$key'. Known fields: $($fields -join ', ')." }
        }
    }
    if ($data -isnot [System.Collections.IDictionary] -or $data['SchemaVersion'] -ne 1 -or
        $data['Name'] -isnot [string] -or -not $data['Name'].Trim() -or -not $data['Steps']) {
        throw 'A scenario requires a top-level object with SchemaVersion 1, Name, and at least one step.'
    }
    $variables = $data['Variables'] ?? @{}
    if ($variables -isnot [System.Collections.IDictionary]) { throw 'Variables must be an object with named values.' }
    $packages = @{}
    if ($data.ContainsKey('Packages')) {
        if ($data['Packages'] -isnot [System.Collections.IDictionary]) { throw 'Packages must be an object with named relative paths.' }
        foreach ($key in $data['Packages'].Keys) {
            if ($key -notmatch '^[A-Za-z0-9_-]{1,40}$') { throw "Invalid package name '$key'." }
            $packages[$key] = Resolve-ScenarioFile $file.DirectoryName $data['Packages'][$key]
        }
    }
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $steps = foreach ($raw in $data['Steps']) {
        if ($raw -isnot [System.Collections.IDictionary] -or $raw['Id'] -isnot [string] -or
            $raw['Id'] -notmatch '^[A-Za-z0-9_-]{1,40}$' -or -not $ids.Add($raw['Id'])) {
            throw 'Each step needs a unique Id with up to 40 letters, digits, underscores or hyphens.'
        }
        $id = $raw['Id']
        foreach ($key in $raw.Keys) {
            if ($key -notin 'Id','Account','Integrity','Action','Package','Arguments','ExpectedExitCodes','Script','PromptAnswers','TimeoutSeconds','ProductCode','Context','InstallPath','LaunchSearch','PromptWaitSeconds','WizardButtons','Assertions','AssertionWaitSeconds','FreshSignIn','HoldShiftAtSignIn','ShellProcess','InstallRoot','ExpectedVersion','PreservedFiles','SessionEnd') {
                throw "Step '$id' contains unknown field '$key'."
            }
        }
        $account = $raw['Account']
        $integrity = $raw['Integrity'] ?? 'Limited'
        $action = $raw['Action']
        $package = $raw['Package']
        $answers = @($raw['PromptAnswers'] ?? @())
        $timeout = $raw['TimeoutSeconds'] ?? 300
        $promptWait = $raw['PromptWaitSeconds'] ?? 15
        if ($account -cnotin 'Administrator','Standard' -or $integrity -cnotin 'Limited','Elevated') { throw "Invalid account or integrity in '$id'." }
        if ($action -cnotin 'InstallMsi','UninstallMsi','RunPackage','AssertMsi','AssertState','Script','ApplyUpdate') { throw "Unknown action in '$id'." }
        if (($timeout -isnot [int] -and $timeout -isnot [long]) -or $timeout -lt 1 -or $timeout -gt 7200) { throw "Invalid timeout in '$id'." }
        if (($promptWait -isnot [int] -and $promptWait -isnot [long]) -or $promptWait -lt 0 -or $promptWait -gt 120) { throw "Invalid prompt wait in '$id'." }
        foreach ($answer in $answers) {
            if ($answer -cnotin 'Yes','No','Cancel','Credential') { throw "Invalid prompt answer '$answer' in '$id'." }
        }
        if ($account -eq 'Standard' -and $integrity -eq 'Elevated' -and ($answers.Count -eq 0 -or $answers[0] -ne 'Credential')) {
            throw "Step '$id' needs Credential as its first prompt answer."
        }
        if ($package -or $action -in 'InstallMsi','RunPackage','ApplyUpdate') {
            if (-not $package -or -not $packages.ContainsKey($package)) { throw "Missing or unknown package in '$id'." }
            $requiredExtension = if ($action -eq 'InstallMsi') { '.msi' } else { '.exe' }
            if ($action -in 'AssertMsi','UninstallMsi') { $requiredExtension = '.msi' }
            if ($action -eq 'ApplyUpdate') { $requiredExtension = '.nupkg' }
            if ($action -notin 'Script','AssertState' -and [IO.Path]::GetExtension($packages[$package]) -ne $requiredExtension) {
                throw "Step '$id' requires a $requiredExtension input."
            }
        }
        if ($action -in 'AssertMsi','UninstallMsi') {
            if ($raw['ProductCode'] -and $package) { throw "Specify either ProductCode or Package in step '$id'." }
            if (-not $package -and $raw['ProductCode'] -notmatch '^\{[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\}$') {
                throw "Step '$id' needs either a braced MSI product code or a named MSI Package."
            }
        }
        if ($action -eq 'AssertMsi' -and $raw['Context'] -cnotin 'Machine','User','Absent') { throw "Invalid MSI context in '$id'." }
        $buttons = @($raw['WizardButtons'] ?? @())
        if ($buttons.Count -and $action -notin 'InstallMsi','UninstallMsi') { throw "WizardButtons in '$id' require an MSI step." }
        if ($buttons.Count -and $account -eq 'Standard' -and $integrity -eq 'Elevated') { throw "WizardButtons in '$id' require a task running directly as the interactive account." }
        foreach ($button in $buttons) {
            if ($button -isnot [string] -or -not $button.Trim()) { throw "Empty MSI wizard button in '$id'." }
        }
        $hook = if ($raw['Script']) { Resolve-ScenarioFile $file.DirectoryName $raw['Script'] }
        if (($action -eq 'Script' -and -not $hook) -or ($hook -and [IO.Path]::GetExtension($hook) -ne '.ps1')) { throw "Step '$id' needs a valid PowerShell hook." }
        $exitCodes = @($raw['ExpectedExitCodes'] ?? @(0))
        if (-not $exitCodes.Count -or @($exitCodes | Where-Object {
            ($_ -isnot [int] -and $_ -isnot [long]) -or $_ -lt [int]::MinValue -or $_ -gt [int]::MaxValue
        }).Count) { throw "Invalid expected exit codes in '$id'." }
        $search = $raw['LaunchSearch']
        if ($search -and ($search -isnot [string] -or $search -notmatch '^[\x20-\x7e]{1,100}$')) { throw "LaunchSearch in '$id' must be printable ASCII." }
        if ($raw['Arguments'] -and $raw['Arguments'] -isnot [string]) { throw "Arguments in '$id' must be an explicit Windows command-line string." }
        $preservedFiles = @($raw['PreservedFiles'] ?? @())
        if ($action -eq 'ApplyUpdate') {
            # Guest paths may start with an environment variable, which the guest expands for the step's account.
            $guestPath = '^(?:%[A-Za-z_][A-Za-z0-9_()]*%|[A-Za-z]:)\\[^"<>|?*\x00-\x1f]*$'
            if ($raw['Arguments']) { throw "Step '$id' cannot pass Arguments to ApplyUpdate." }
            if ($raw['InstallRoot'] -isnot [string] -or $raw['InstallRoot'] -notmatch $guestPath) { throw "InstallRoot in '$id' must be an absolute guest path." }
            if ($raw['ExpectedVersion'] -isnot [string] -or $raw['ExpectedVersion'] -notmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') {
                throw "ExpectedVersion in '$id' must be a semantic version."
            }
            foreach ($preserved in $preservedFiles) {
                if ($preserved -isnot [string] -or $preserved -notmatch $guestPath) { throw "PreservedFiles in '$id' must be absolute guest paths." }
            }
            . (Join-Path $PSScriptRoot '../guest/Velopack.ps1')
            $identity = Get-NupkgIdentity $packages[$package]
            if ($identity.Version -ne $raw['ExpectedVersion']) { throw "Step '$id' expects $($raw['ExpectedVersion']), but its package holds $($identity.Version)." }
        } elseif ($raw.ContainsKey('InstallRoot') -or $raw.ContainsKey('ExpectedVersion') -or $raw.ContainsKey('PreservedFiles')) {
            throw "InstallRoot, ExpectedVersion and PreservedFiles in '$id' require an ApplyUpdate step."
        }
        $assertions = @($raw['Assertions'] ?? @())
        if ($action -eq 'AssertState' -and -not $assertions.Count) { throw "Step '$id' needs at least one assertion." }
        $assertionWait = $raw['AssertionWaitSeconds'] ?? 0
        if (($assertionWait -isnot [int] -and $assertionWait -isnot [long]) -or $assertionWait -lt 0 -or
            $assertionWait -gt 120 -or $assertionWait -ge $timeout) { throw "Invalid assertion wait in '$id'." }
        foreach ($check in $assertions) { Confirm-StateAssertion $check $id }
        $freshSignIn = $raw['FreshSignIn'] ?? $false
        $sessionEnd = $raw['SessionEnd']
        if ($null -ne $sessionEnd -and ($sessionEnd -cnotin 'SignOut','Restart','Shutdown' -or $action -ne 'Script' -or $integrity -ne 'Limited')) {
            throw "SessionEnd in '$id' requires a limited Script step and SignOut, Restart or Shutdown."
        }
        if ($freshSignIn -isnot [bool]) { throw "FreshSignIn in '$id' must be true or false." }
        $shell = $raw['ShellProcess'] ?? 'explorer.exe'
        if ($shell -isnot [string] -or $shell -notmatch '^[A-Za-z0-9_. -]{1,100}\.exe$') { throw "ShellProcess in '$id' must be an .exe file name." }
        $holdShift = $raw['HoldShiftAtSignIn'] ?? $false
        if ($holdShift -isnot [bool] -or ($holdShift -and (-not $freshSignIn -or $shell -ine 'explorer.exe'))) {
            throw "HoldShiftAtSignIn in '$id' must be boolean and requires FreshSignIn with explorer.exe."
        }
        [pscustomobject]@{
            Id = $id; Account = $account; Integrity = $integrity; Action = $action
            Package = if ($package) { "$package\$([IO.Path]::GetFileName($packages[$package]))" }
            Arguments = $raw['Arguments']; ExpectedExitCodes = [int[]]$exitCodes; PromptAnswers = $answers
            TimeoutSeconds = [int]$timeout; PromptWaitSeconds = [int]$promptWait; Script = $hook
            ProductCode = $raw['ProductCode']; Context = $raw['Context']; InstallPath = $raw['InstallPath']; LaunchSearch = $search
            WizardButtons = $buttons
            Assertions = $assertions; AssertionWaitSeconds = [int]$assertionWait
            FreshSignIn = $freshSignIn; ShellProcess = $shell; HoldShiftAtSignIn = $holdShift
            SessionEnd = $sessionEnd
            InstallRoot = $raw['InstallRoot']; ExpectedVersion = $raw['ExpectedVersion']; PreservedFiles = $preservedFiles
        }
    }
    [pscustomobject]@{ Name = $data['Name']; Path = $file.FullName; Packages = $packages; Steps = @($steps); Variables = $variables }
}

function Confirm-StateAssertion($check, [string]$stepId) {
    if ($check -isnot [System.Collections.IDictionary]) { throw "Each assertion in '$stepId' must be an object." }
    $required = switch -CaseSensitive ($check['Type']) {
        'File' { @('Path','State') }
        'FileVersion' { @('Path','Value') }
        'RegistryValue' { @('Path','Name','Value') }
        'Service' { @('Name','State') }
        'Process' { @('Name','State') }
        default { throw "Unknown assertion type in '$stepId'." }
    }
    foreach ($field in $check.Keys) {
        if ($field -notin (@('Type') + $required)) { throw "Unknown assertion field '$field' in '$stepId'." }
    }
    foreach ($field in $required) {
        if (-not $check.Contains($field) -or $null -eq $check[$field]) { throw "Missing assertion field '$field' in '$stepId'." }
        if ($field -ne 'Value' -and ($check[$field] -isnot [string] -or -not $check[$field].Trim())) {
            throw "Malformed assertion field '$field' in '$stepId'."
        }
    }
    if ($check['Type'] -eq 'File' -and $check['State'] -cnotin 'Present','Absent') { throw "Invalid file state in '$stepId'." }
    if ($check['Type'] -eq 'Service' -and $check['State'] -cnotin 'Running','Stopped','Absent') { throw "Invalid service state in '$stepId'." }
    if ($check['Type'] -eq 'Process' -and $check['State'] -cnotin 'Present','Window','Absent') { throw "Invalid process state in '$stepId'." }
    if ($check['Type'] -eq 'FileVersion' -and $check['Value'] -isnot [string]) { throw "FileVersion in '$stepId' requires a version string." }
    if ($check['Type'] -eq 'RegistryValue') {
        if ($check['Path'] -notmatch '^(HKCU|HKLM):\\' -or
            ($check['Value'] -isnot [string] -and $check['Value'] -isnot [int] -and $check['Value'] -isnot [long])) {
            throw "RegistryValue in '$stepId' requires an HKCU or HKLM path and a string or integer value."
        }
    }
}

function Get-PromptDecision($answers, [int]$index) {
    if ($index -ge @($answers).Count) { return [pscustomobject]@{ Answer = 'Cancel'; Expected = $false } }
    [pscustomobject]@{ Answer = $answers[$index]; Expected = $true }
}

function Write-EvidenceArchive([string]$directory, [string]$destination, [string[]]$names) {
    $partial = "$destination.partial"
    try {
        $zip = [IO.Compression.ZipFile]::Open($partial, [IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($name in $names) {
                $path = Join-Path $directory $name
                if (-not (Test-Path -LiteralPath $path)) { continue }
                $items = if (Test-Path -LiteralPath $path -PathType Container) {
                    Get-ChildItem -LiteralPath $path -File -Recurse
                } else { Get-Item -LiteralPath $path }
                foreach ($item in $items) {
                    $entry = [IO.Path]::GetRelativePath($directory, $item.FullName).Replace('\', '/')
                    $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $item.FullName, $entry)
                }
            }
        } finally { $zip.Dispose() }
        Move-Item -LiteralPath $partial -Destination $destination -ErrorAction Stop
    } finally {
        if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
    }
}

# Names the runner commit for run.json: from git in a checkout, from the commit that
# git archive writes into runner-commit.txt in an archive, and null when neither says.
function Get-RunnerSource([string]$root) {
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($git -and (Test-Path -LiteralPath (Join-Path $root '.git'))) {
        $commit = & $git.Source -C $root rev-parse --verify HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and "$commit" -match '^[0-9a-f]{40}$') {
            $changes = & $git.Source -C $root status --porcelain --untracked-files=no 2>$null
            $modified = if ($LASTEXITCODE -eq 0) { [bool]$changes } else { $null }
            return [ordered]@{ Commit = "$commit"; Source = 'Git'; Modified = $modified }
        }
    }
    $stamp = Join-Path $root 'internal/runner-commit.txt'
    if (Test-Path -LiteralPath $stamp -PathType Leaf) {
        $commit = (Get-Content -LiteralPath $stamp -Raw).Trim()
        if ($commit -match '^[0-9a-f]{40}$') { return [ordered]@{ Commit = $commit; Source = 'Archive'; Modified = $null } }
    }
    [ordered]@{ Commit = $null; Source = 'Unknown'; Modified = $null }
}
