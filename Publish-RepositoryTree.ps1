#requires -Version 7.6
<#
.SYNOPSIS
Publishes a folder as the whole content of another repository's branch, in one commit with an annotated
tag, over HTTPS with a token. For release workflows that ship a rendered definition, docs or a
distribution to a repository of their own.

.DESCRIPTION
The commit replaces everything on -Branch with the files of -Path, so files removed from -Path are
removed from the branch too. The branch and the tag are pushed atomically: either both land or neither
does. A tag that already exists stops the run before anything is pushed. A repository with no commits
yet gets its first commit on -Branch.

The token is read from the environment variable named by -TokenVariable (GH_TOKEN), and handed to git by
a credential helper, never on a command line or in a URL. In GitHub Actions it is typically a GitHub App
installation token from actions/create-github-app-token, with contents: write on -Repository.

-CheckOnly runs before a release builds anything: it checks the tag does not exist and the token can
write, with a dry-run push of a probe branch, and pushes nothing.

When GITHUB_OUTPUT is set, the commit is written to it as commit=<sha>.

.EXAMPLE
./Publish-RepositoryTree.ps1 -Repository owner/app-definition -Tag v1.2.0 -CheckOnly

.EXAMPLE
./Publish-RepositoryTree.ps1 -Repository owner/app-definition -Path artifacts/definition -Tag v1.2.0 -Message 'Release 1.2.0' -Body "Built from owner/app@$env:GITHUB_SHA."
#>
[CmdletBinding()]
param(
    # owner/name of the repository to publish to.
    [Parameter(Mandatory)][ValidatePattern('^[^/\s]+/[^/\s]+$')][string]$Repository,
    # The folder whose content becomes the branch's content. Not needed with -CheckOnly.
    [string]$Path,
    # The annotated tag to create on the commit, e.g. v1.2.0.
    [Parameter(Mandatory)][string]$Tag,
    [string]$Branch = 'main',
    # The commit's subject and the tag's message. Defaults to "Release <Tag>".
    [string]$Message,
    # More paragraphs for the commit message.
    [string]$Body,
    [string]$AuthorName = 'github-actions[bot]',
    [string]$AuthorEmail = '41898282+github-actions[bot]@users.noreply.github.com',
    # The environment variable that holds the token.
    [ValidatePattern('^[A-Za-z_][A-Za-z0-9_]*$')][string]$TokenVariable = 'GH_TOKEN',
    # Another remote to push to instead of https://github.com/<Repository>.git, such as a local bare
    # repository. A non-HTTPS remote needs no token.
    [string]$RemoteUrl,
    # Checks the tag is free and the token can write, and pushes nothing.
    [switch]$CheckOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

. (Join-Path $PSScriptRoot 'internal' 'GitToken.ps1')

$url = $RemoteUrl ? $RemoteUrl : "https://github.com/$Repository.git"
$credential = @()
if ($url -match '^https://') {
    if (-not [Environment]::GetEnvironmentVariable($TokenVariable)) { throw "`$env:$TokenVariable is empty; it must hold a token that can write to $Repository." }
    $credential = Get-GitTokenArgument $TokenVariable
}
if (-not $Message) { $Message = "Release $Tag" }
$env:GIT_TERMINAL_PROMPT = '0'

# Runs git and returns its output lines; throws with git's own words on failure.
function Invoke-Git([string]$What) {
    $output = @(git @args 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "Could not $What. git: $(($output | ForEach-Object { "$_" }) -join ' ')" }
    $output | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }
}

git check-ref-format "refs/tags/$Tag" *> $null
if ($LASTEXITCODE -ne 0) { throw "'$Tag' is not a valid tag name." }
git check-ref-format "refs/heads/$Branch" *> $null
if ($LASTEXITCODE -ne 0) { throw "'$Branch' is not a valid branch name." }
if (-not $CheckOnly) {
    if (-not $Path) { throw 'Pass -Path with the folder to publish, or -CheckOnly.' }
    $source = [IO.Path]::GetFullPath($Path, $PWD.Path)
    if (-not (Test-Path -LiteralPath $source -PathType Container)) { throw "No folder at $source." }
}

$remoteRefs = Invoke-Git "read $Repository; check the token can read it" @credential ls-remote $url "refs/tags/$Tag" "refs/heads/$Branch"
if ($remoteRefs | Where-Object { $_ -match "\srefs/tags/$([regex]::Escape($Tag))$" }) { throw "$Repository already has the tag $Tag." }
$branchExists = [bool]($remoteRefs | Where-Object { $_ -match "\srefs/heads/$([regex]::Escape($Branch))$" })

$work = Join-Path ([IO.Path]::GetTempPath()) "publish-tree-$([guid]::NewGuid().ToString('N'))"
$identity = @('-c', "user.name=$AuthorName", '-c', "user.email=$AuthorEmail")
try {
    $null = Invoke-Git 'create a work repository' init --quiet $work
    # The files are published as they are, whatever the machine's line-ending settings.
    $null = Invoke-Git 'configure the work repository' -C $work config core.autocrlf false

    if ($CheckOnly) {
        # receive-pack, which a dry-run push asks for, needs write access; nothing is sent.
        $null = Invoke-Git 'create a probe commit' -C $work @identity commit --quiet --allow-empty -m 'Write probe'
        $null = Invoke-Git "write to $Repository; check the token has contents: write on it" -C $work @credential push --dry-run --quiet $url 'HEAD:refs/heads/release-write-probe'
        Write-Host "$Repository has no tag $Tag, and the token can write to it."
        return
    }

    if ($branchExists) {
        $null = Invoke-Git "fetch $Branch of $Repository" -C $work @credential fetch --quiet --depth 1 $url "refs/heads/$Branch"
        $null = Invoke-Git "check out $Branch" -C $work checkout --quiet -B $Branch FETCH_HEAD
    }
    else {
        $null = Invoke-Git "start $Branch" -C $work checkout --quiet --orphan $Branch
    }
    Get-ChildItem -LiteralPath $work -Force | Where-Object Name -ne '.git' | Remove-Item -Recurse -Force
    Get-ChildItem -LiteralPath $source -Force | Where-Object Name -ne '.git' | Copy-Item -Destination $work -Recurse -Force
    $null = Invoke-Git 'stage the files' -C $work add --all
    $messageArguments = @('-m', $Message) + ($Body ? @('-m', $Body) : @())
    $null = Invoke-Git 'commit' -C $work @identity commit --quiet --allow-empty @messageArguments
    $null = Invoke-Git "tag $Tag" -C $work @identity tag -a $Tag -m $Message
    $commit = (Invoke-Git 'read the commit' -C $work rev-parse HEAD | Select-Object -First 1).Trim()
    $null = Invoke-Git "push $Branch and $Tag to $Repository" -C $work @credential push --atomic --quiet $url "refs/heads/${Branch}:refs/heads/$Branch" "refs/tags/${Tag}:refs/tags/$Tag"
    Write-Host "Published $commit to $Repository $Branch as $Tag"
    if ($env:GITHUB_OUTPUT) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "commit=$commit" }
    Write-Output $commit
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}
