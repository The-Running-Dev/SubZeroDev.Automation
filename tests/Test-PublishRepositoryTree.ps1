#requires -Version 7.6
# Checks Publish-RepositoryTree.ps1 against a local bare repository in a scratch folder under the temp
# directory, and the token credential helper with a made-up token. Nothing reaches GitHub.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false
$root = Split-Path -Parent $PSScriptRoot
$script = Join-Path $root 'Publish-RepositoryTree.ps1'

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch

function New-Folder([string]$Name) { (New-Item -ItemType Directory -Path (Join-Path $scratch "$Name-$([guid]::NewGuid().ToString('N'))")).FullName }

function New-Remote {
    $path = New-Folder 'remote'
    git init --quiet --bare -b main $path
    if ($LASTEXITCODE -ne 0) { throw 'git init --bare failed.' }
    $path
}

function New-Source([hashtable]$Files) {
    $path = New-Folder 'source'
    foreach ($name in $Files.Keys) {
        $file = Join-Path $path $name
        $null = New-Item -ItemType Directory -Force (Split-Path $file)
        [IO.File]::WriteAllText($file, $Files[$name])
    }
    $path
}

function Invoke-Publish([string[]]$Arguments, [hashtable]$Environment = @{}) {
    $saved = @{}
    foreach ($name in $Environment.Keys) { $saved[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $Environment[$name]) }
    try {
        $output = pwsh -NoProfile -NonInteractive -File $script @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    }
    finally {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
}

function Get-RemoteFile([string]$Remote, [string]$Ref) { @(git -C $Remote ls-tree -r --name-only $Ref) | Sort-Object }

$checks = 0
try {
    # The first release starts the branch of an empty repository: one commit holding the folder's files,
    # hidden ones included, with the annotated tag on it and the bot as its author.
    $remote = New-Remote
    $source = New-Source @{ 'a.txt' = "one`r`n"; 'sub/b.txt' = 'two'; '.hidden' = 'three' }
    $output = Join-Path $scratch 'github-output.txt'
    $result = Invoke-Publish @('-Repository', 'Octo-Org/Site', '-Path', $source, '-Tag', 'v1.0.0', '-RemoteUrl', $remote, '-Body', 'Built from Octo-Org/App@abc.') @{ GITHUB_OUTPUT = $output }
    Assert ($result.ExitCode -eq 0) "The first publish failed: $($result.Output)"
    $commit = (git -C $remote rev-parse main).Trim()
    Assert ($result.Output -match "Published $commit to Octo-Org/Site main as v1.0.0") "The commit was not reported: $($result.Output)"
    Assert ((Get-RemoteFile $remote main) -join ',' -eq '.hidden,a.txt,sub/b.txt') "The branch does not hold the folder's files: $((Get-RemoteFile $remote main) -join ',')"
    Assert ((git -C $remote cat-file -t v1.0.0).Trim() -eq 'tag') 'v1.0.0 is not an annotated tag.'
    Assert ((git -C $remote rev-parse 'v1.0.0^{commit}').Trim() -eq $commit) 'v1.0.0 is not on the published commit.'
    Assert ((git -C $remote log -1 --format='%an <%ae>|%s|%b' main).Trim() -eq 'github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>|Release v1.0.0|Built from Octo-Org/App@abc.') "The commit's author or message is wrong: $(git -C $remote log -1 --format='%an <%ae>|%s|%b' main)"
    Assert ((git -C $remote cat-file -p 'main:a.txt' | Out-String) -match "one`r`n") 'The file was not published byte for byte.'
    Assert ((Get-Content -LiteralPath $output) -contains "commit=$commit") 'The commit was not written to GITHUB_OUTPUT.'
    $checks++

    # The next release replaces the whole branch: a file gone from the folder is gone from the branch, and
    # the new commit follows the previous one.
    $source = New-Source @{ 'a.txt' = 'one again'; 'c.txt' = 'four' }
    $result = Invoke-Publish @('-Repository', 'Octo-Org/Site', '-Path', $source, '-Tag', 'v1.1.0', '-RemoteUrl', $remote, '-Message', 'Release 1.1.0')
    Assert ($result.ExitCode -eq 0) "The second publish failed: $($result.Output)"
    Assert ((Get-RemoteFile $remote main) -join ',' -eq 'a.txt,c.txt') "The branch was not replaced: $((Get-RemoteFile $remote main) -join ',')"
    Assert ((git -C $remote rev-parse 'main^').Trim() -eq $commit) 'The new commit does not follow the previous release.'
    Assert ((git -C $remote log -1 --format=%s main).Trim() -eq 'Release 1.1.0') '-Message was not the subject.'
    Assert ((git -C $remote tag -l --format='%(contents:subject)' v1.1.0).Trim() -eq 'Release 1.1.0') '-Message was not the tag message.'
    $checks++

    # A tag that exists stops the run before anything is pushed.
    $before = (git -C $remote rev-parse main).Trim()
    $result = Invoke-Publish @('-Repository', 'Octo-Org/Site', '-Path', $source, '-Tag', 'v1.1.0', '-RemoteUrl', $remote)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'already has the tag v1.1.0') "An existing tag was not refused: $($result.Output)"
    Assert ((git -C $remote rev-parse main).Trim() -eq $before) 'The branch moved although the tag existed.'
    $checks++

    # -CheckOnly checks the tag and the write access, and pushes nothing, not even the probe.
    $result = Invoke-Publish @('-Repository', 'Octo-Org/Site', '-Tag', 'v2.0.0', '-RemoteUrl', $remote, '-CheckOnly')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'has no tag v2.0.0, and the token can write') "-CheckOnly failed: $($result.Output)"
    Assert (-not (git -C $remote for-each-ref refs/heads/release-write-probe)) '-CheckOnly pushed its probe branch.'
    Assert ((git -C $remote rev-parse main).Trim() -eq $before) '-CheckOnly moved the branch.'
    Assert (-not (git -C $remote tag -l v2.0.0)) '-CheckOnly created the tag.'
    $result = Invoke-Publish @('-Repository', 'Octo-Org/Site', '-Tag', 'v1.0.0', '-RemoteUrl', $remote, '-CheckOnly')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'already has the tag v1.0.0') "-CheckOnly did not refuse an existing tag: $($result.Output)"
    $checks++

    # Refused before git touches a remote.
    $cases = @(
        @{ Match = 'is not a valid tag name'; Arguments = @('-Tag', 'v1..0', '-RemoteUrl', $remote, '-CheckOnly') },
        @{ Match = 'Pass -Path'; Arguments = @('-Tag', 'v3.0.0', '-RemoteUrl', $remote) },
        @{ Match = 'No folder at'; Arguments = @('-Tag', 'v3.0.0', '-RemoteUrl', $remote, '-Path', (Join-Path $scratch 'missing')) },
        @{ Match = 'PUBLISH_TEST_TOKEN is empty'; Arguments = @('-Tag', 'v3.0.0', '-TokenVariable', 'PUBLISH_TEST_TOKEN', '-RemoteUrl', 'https://example.invalid/site.git', '-CheckOnly') },
        @{ Match = 'Could not read Octo-Org/Site'; Arguments = @('-Tag', 'v3.0.0', '-RemoteUrl', (Join-Path $scratch 'no-such-remote'), '-CheckOnly') }
    )
    foreach ($case in $cases) {
        $result = Invoke-Publish (@('-Repository', 'Octo-Org/Site') + $case.Arguments) @{ PUBLISH_TEST_TOKEN = $null }
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match)) "Not refused with '$($case.Match)': $($result.Output)"
    }
    Assert ((git -C $remote rev-parse main).Trim() -eq $before) 'A refused run moved the branch.'
    $checks++

    # The credential helper answers git with the token from the variable, which is not in its arguments.
    . (Join-Path $root 'internal' 'GitToken.ps1')
    $made = "made-up-$([guid]::NewGuid().ToString('N'))"
    $env:PUBLISH_TEST_TOKEN = $made
    try {
        $gitArguments = Get-GitTokenArgument 'PUBLISH_TEST_TOKEN'
        Assert (-not ($gitArguments -join ' ').Contains($made)) 'The token is in the git arguments.'
        $filled = "protocol=https`nhost=example.invalid`n`n" | git @gitArguments credential fill 2>&1 | Out-String
        Assert ($LASTEXITCODE -eq 0 -and $filled -match '(?m)^username=x-access-token\s*$' -and $filled -match "(?m)^password=$made\s*$") "The helper did not give the token: exit $LASTEXITCODE"
    }
    finally { Remove-Item Env:PUBLISH_TEST_TOKEN }
    $failed = $false
    try { $null = Get-GitTokenArgument 'NOT-A-NAME' } catch { $failed = $true }
    Assert $failed 'A variable name that is not one was accepted.'
    $checks++
}
finally {
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $resolved = (Resolve-Path -LiteralPath $scratch).Path
    if ([IO.Path]::GetDirectoryName($resolved).TrimEnd('\', '/') -eq $temp.TrimEnd('\', '/') -and
        [IO.Path]::GetFileName($resolved) -match '^automation-check-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
Write-Host "Publish repository tree checks passed ($checks cases)."
exit 0
