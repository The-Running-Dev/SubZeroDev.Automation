#requires -Version 7.6
<#
.SYNOPSIS
Starts an app's release workflow once its release keys are in place: checks every key and GitHub App in
.github/release-keys.json against GitHub, reads the release version from the repository at the ref
to release, dispatches the workflow with that version and watches the run.

.DESCRIPTION
Run it from an app repository's folder. Before anything starts it checks, for each key in the key list:

- the secret exists in its scope (the environment, or the repository);
- the deploy key exists on DeployKeyRepository with the access the list asks for. With the private key
  at KeyPath on this machine the deploy key is matched by key; otherwise by DeployKeyTitle;
- a workflow job that reads an environment secret names that environment. A job without
  `environment:` cannot see an environment secret, so this is reported as a warning.

For each GitHub App in the list it checks:

- the private-key secret and the client-ID variable exist in their scope;
- the App is installed on the account that owns Repositories, and on those repositories when gh can list
  them (with a browser sign-in it cannot, and the installation's settings page is printed instead);
- a workflow job that reads them from an environment names that environment (a warning).

A missing secret, variable, deploy key or installation stops the run. Pass -InitializeKeys to run
Initialize-ReleaseKey.ps1 and Initialize-ReleaseApp.ps1 first, which store whatever is missing.

The version is -Version, else the property -VersionProperty of -VersionFile (Directory.Build.props) at
-Ref, read from GitHub rather than from this checkout, so it is what the workflow will see. Without
-VersionProperty the one property whose name ends in ReleaseVersion is used, else Version. When both
-Version and the file are present they must agree.

Run it signed in with `gh auth login` as a user who can read the repository's secrets and the deploy-key
repository's keys, and run its workflows. -WhatIf runs every check and dispatches nothing.

.EXAMPLE
../SubZeroDev.Automation/Start-Release.ps1

.EXAMPLE
../SubZeroDev.Automation/Start-Release.ps1 -InitializeKeys -Version 1.0.0

.EXAMPLE
../SubZeroDev.Automation/Start-Release.ps1 -Repository owner/app -Workflow publish.yml -VersionProperty AppReleaseVersion -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    # The key list to check. Defaults to .github/release-keys.json in the current folder; optional when
    # -Repository is passed and the app has no release keys.
    [string]$ConfigPath,
    # owner/name of the repository to release. Defaults to the key list's Repository.
    [ValidatePattern('^[^/\s]+/[^/\s]+$')][string]$Repository,
    # The release version. Defaults to the version property read from -VersionFile at -Ref.
    [ValidatePattern('^\d+\.\d+\.\d+([-+][0-9A-Za-z.+-]+)?$')][string]$Version,
    # The workflow file under .github/workflows, or its name.
    [string]$Workflow = 'release.yml',
    # The branch, tag or commit to release.
    [string]$Ref = 'main',
    # The MSBuild file in the repository that holds the version.
    [string]$VersionFile = 'Directory.Build.props',
    # The property of -VersionFile that holds the version.
    [string]$VersionProperty,
    # The workflow_dispatch input that takes the version.
    [string]$VersionInput = 'version',
    # Runs Initialize-ReleaseKey.ps1 and Initialize-ReleaseApp.ps1 on the key list first.
    [switch]$InitializeKeys,
    # Returns once the run has started instead of watching it.
    [switch]$NoWatch
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

$defaultsPath = Join-Path $PSScriptRoot 'release-keys.defaults.json'
. (Join-Path $PSScriptRoot 'internal' 'Settings.ps1')
. (Join-Path $PSScriptRoot 'internal' 'ReleaseKeys.ps1')

# Returns a file's text at Ref, or $null when the repository has no such file there.
function Get-RemoteFile([string]$Path) {
    $encoded = ($Path.Replace('\', '/').TrimStart('/') -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    $text = gh api "repos/$Repository/contents/${encoded}?ref=$([uri]::EscapeDataString($Ref))" -H 'Accept: application/vnd.github.raw' 2> $null
    if ($LASTEXITCODE -ne 0) { return $null }
    $text -join "`n"
}

# Returns the problems that would make the release fail for want of a key, as messages.
function Test-ReleaseKey($Key, [string]$WorkflowText) {
    $problems = @()
    $scope = $Key.Environment ? "$($Key.Repository) ($($Key.Environment) environment)" : "$($Key.Repository) (repository)"
    $scopeArguments = $Key.Environment ? @('-R', $Key.Repository, '-e', $Key.Environment) : @('-R', $Key.Repository)
    $environmentExists = $true
    if ($Key.Environment) {
        gh api "repos/$($Key.Repository)/environments/$($Key.Environment)" *> $null
        $environmentExists = $LASTEXITCODE -eq 0
    }
    if (-not $environmentExists) { $problems += "$($Key.SecretName): the $($Key.Environment) environment does not exist on $($Key.Repository)." }
    elseif ((Get-SecretName $scopeArguments $scope) -notcontains $Key.SecretName) { $problems += "$($Key.SecretName): no such secret on $scope." }
    else { Write-Host "Secret $($Key.SecretName) found on $scope" }

    if ($Key.DeployKeyRepository) {
        $listed = gh repo deploy-key list --repo $Key.DeployKeyRepository --json key,readOnly,title
        if ($LASTEXITCODE -ne 0) { throw "Could not list the deploy keys of $($Key.DeployKeyRepository)." }
        $deployKeys = "$($listed -join "`n")".Trim() ? @(($listed -join "`n") | ConvertFrom-Json) : @()
        # The private key, when it is on this machine, identifies the deploy key whatever its title.
        $identity = $null
        if ($Key.KeyType -eq 'ssh-ed25519' -and (Test-Path -LiteralPath $Key.KeyPath)) {
            $line = @(ssh-keygen -y -P '' -f $Key.KeyPath 2> $null) | Select-Object -First 1
            if ($LASTEXITCODE -eq 0 -and $line) { $identity = Get-PublicKeyIdentity "$line" }
        }
        if ($identity) { $match = $deployKeys | Where-Object { (Get-PublicKeyIdentity $_.key) -eq $identity } | Select-Object -First 1 }
        else { $match = $deployKeys | Where-Object { $_.title -eq $Key.DeployKeyTitle } | Select-Object -First 1 }
        $access = $Key.DeployKeyWrite ? 'write' : 'read-only'
        $how = $identity ? "the key at $($Key.KeyPath)" : "title '$($Key.DeployKeyTitle)'"
        if (-not $match) { $problems += "$($Key.SecretName): $($Key.DeployKeyRepository) has no deploy key with $how." }
        elseif ((Test-DeployKeyReadOnly $match) -eq $Key.DeployKeyWrite) { $problems += "$($Key.SecretName): deploy key '$($match.title)' on $($Key.DeployKeyRepository) is not $access." }
        else { Write-Host "Deploy key '$($match.title)' ($access) found on $($Key.DeployKeyRepository)" }
    }

    # An environment secret is invisible to a job that does not name the environment.
    Test-WorkflowEnvironment $Workflow $WorkflowText $Key.Environment "secrets.$($Key.SecretName)" "$($Key.SecretName), an environment secret"
    , $problems
}

# Returns the problems that would make the release fail for want of a GitHub App credential, as messages.
function Test-ReleaseApp($App, [string]$WorkflowText) {
    $problems = @()
    $scope = $App.Environment ? "$($App.Repository) ($($App.Environment) environment)" : "$($App.Repository) (repository)"
    $scopeArguments = $App.Environment ? @('-R', $App.Repository, '-e', $App.Environment) : @('-R', $App.Repository)
    $environmentExists = $true
    if ($App.Environment) {
        gh api "repos/$($App.Repository)/environments/$($App.Environment)" *> $null
        $environmentExists = $LASTEXITCODE -eq 0
    }
    if (-not $environmentExists) { $problems += "$($App.AppSlug): the $($App.Environment) environment does not exist on $($App.Repository)." }
    else {
        if ((Get-SecretName $scopeArguments $scope) -notcontains $App.PrivateKeySecret) { $problems += "$($App.AppSlug): no secret $($App.PrivateKeySecret) on $scope." }
        else { Write-Host "Secret $($App.PrivateKeySecret) found on $scope" }
        if ((Get-VariableName $scopeArguments $scope) -notcontains $App.ClientIdVariable) { $problems += "$($App.AppSlug): no variable $($App.ClientIdVariable) on $scope." }
        else { Write-Host "Variable $($App.ClientIdVariable) found on $scope" }
    }
    $problems += Test-AppInstallation $App
    Test-WorkflowEnvironment $Workflow $WorkflowText $App.Environment "secrets.$($App.PrivateKeySecret)" "$($App.PrivateKeySecret), an environment secret"
    Test-WorkflowEnvironment $Workflow $WorkflowText $App.Environment "vars.$($App.ClientIdVariable)" "$($App.ClientIdVariable), an environment variable"
    , $problems
}

# Reads the version property from the MSBuild file at Ref. Returns @{ Name; Value } or $null.
function Get-RemoteVersion {
    $text = Get-RemoteFile $VersionFile
    if ($null -eq $text) {
        if ($VersionProperty) { throw "$Repository has no $VersionFile at $Ref, which -VersionProperty $VersionProperty needs." }
        return $null
    }
    try { $document = [xml]$text }
    catch { throw "$VersionFile at $Ref is not valid XML. $($_.Exception.Message)" }
    $properties = @($document.SelectNodes('//*[local-name()="PropertyGroup"]/*') | Where-Object { $_.NodeType -eq 'Element' })
    $name = $VersionProperty
    if (-not $name) {
        $candidates = @($properties | Where-Object { $_.LocalName -like '*ReleaseVersion' } | ForEach-Object LocalName | Select-Object -Unique)
        if ($candidates.Count -gt 1) { throw "$VersionFile has several release versions ($($candidates -join ', ')). Pass -VersionProperty." }
        $name = $candidates ? $candidates[0] : 'Version'
    }
    $values = @($properties | Where-Object { $_.LocalName -eq $name } | ForEach-Object { $_.InnerText.Trim() } | Select-Object -Unique)
    if (-not $values) {
        if ($VersionProperty) { throw "$VersionFile at $Ref has no <$VersionProperty>." }
        return $null
    }
    if ($values.Count -gt 1) { throw "$VersionFile at $Ref sets <$name> to several values: $($values -join ', ')." }
    @{ Name = $name; Value = $values[0] }
}

# Resolve the repository and key list before calling anything.
$configFile = $ConfigPath ? [IO.Path]::GetFullPath($ConfigPath, $PWD.Path) : (Join-Path $PWD.Path '.github' 'release-keys.json')
$keys = @()
$apps = @()
if (Test-Path -LiteralPath $configFile -PathType Leaf) {
    # A release never creates a key, so no backup folder is needed to read the list.
    $list = Read-KeyList $configFile 'SKIP'
    if ($Repository -and $list.Repository -ne $Repository) { throw "$configFile lists the keys of $($list.Repository), not $Repository." }
    $Repository = $list.Repository
    $keys = @($list.Keys)
    $apps = @($list.Apps)
}
elseif ($ConfigPath -or $InitializeKeys) {
    throw "No key list at $configFile."
}
elseif (-not $Repository) {
    throw "No key list at $configFile to read the repository from. Run from the app repository's root folder, or pass -Repository or -ConfigPath."
}

gh auth status *> $null
if ($LASTEXITCODE -ne 0) { throw 'Run gh auth login first.' }

if ($InitializeKeys -and $keys -and $PSCmdlet.ShouldProcess($configFile, 'Initialize-ReleaseKey.ps1')) {
    & (Join-Path $PSScriptRoot 'Initialize-ReleaseKey.ps1') -ConfigPath $configFile | Out-Host
}
if ($InitializeKeys -and $apps -and $PSCmdlet.ShouldProcess($configFile, 'Initialize-ReleaseApp.ps1')) {
    & (Join-Path $PSScriptRoot 'Initialize-ReleaseApp.ps1') -ConfigPath $configFile | Out-Host
}

$workflowText = $null
if ($Workflow -match '\.ya?ml$') {
    $workflowText = Get-RemoteFile ".github/workflows/$Workflow"
    if ($null -eq $workflowText) { throw "$Repository has no .github/workflows/$Workflow at $Ref." }
    if ($workflowText -notmatch '(?m)^\s*workflow_dispatch\s*:') { throw "$Workflow has no workflow_dispatch trigger, so it cannot be started by hand." }
    if ($VersionInput -and $workflowText -notmatch "(?m)^\s+$([regex]::Escape($VersionInput))\s*:") { throw "$Workflow has no '$VersionInput' input. Pass -VersionInput with the input that takes the version." }
}

$problems = @()
foreach ($key in $keys) { $problems += Test-ReleaseKey $key $workflowText }
foreach ($app in $apps) { $problems += Test-ReleaseApp $app $workflowText }
if ($problems) {
    $scripts = @(($keys ? 'Initialize-ReleaseKey.ps1' : $null), ($apps ? 'Initialize-ReleaseApp.ps1' : $null)) | Where-Object { $_ }
    throw "Release keys are not in place:`n  $($problems -join "`n  ")`nRun $($scripts -join ' and '), or re-run with -InitializeKeys."
}

$remote = Get-RemoteVersion
if ($Version -and $remote -and $remote.Value -ne $Version) {
    throw "-Version $Version does not match <$($remote.Name)>$($remote.Value)</$($remote.Name)> in $VersionFile at $Ref."
}
if (-not $Version) {
    if (-not $remote) { throw "$VersionFile at $Ref has no release version. Pass -Version, or -VersionProperty with the property that holds it." }
    if ($remote.Value -notmatch '^\d+\.\d+\.\d+([-+][0-9A-Za-z.+-]+)?$') { throw "<$($remote.Name)> in $VersionFile at $Ref is '$($remote.Value)', not a literal version. Pass -Version." }
    $Version = $remote.Value
}
Write-Host "Version $Version$($remote ? " (<$($remote.Name)> in $VersionFile at $Ref)" : '')"

$inputArguments = $VersionInput ? @('-f', "$VersionInput=$Version") : @()
if (-not $PSCmdlet.ShouldProcess($Repository, "Run $Workflow on $Ref with $($VersionInput ? "$VersionInput=$Version" : 'no inputs')")) { return }

# The runs listed before the dispatch, so the new run is the one not among them.
$runListArguments = @('-R', $Repository, '--workflow', $Workflow, '--event', 'workflow_dispatch', '--limit', '20', '--json', 'databaseId,url')
$before = gh run list @runListArguments
if ($LASTEXITCODE -ne 0) { throw "Could not list the runs of $Workflow on $Repository." }
$known = @("$($before -join "`n")".Trim() ? @(($before -join "`n") | ConvertFrom-Json | ForEach-Object databaseId) : @())

$dispatched = gh workflow run $Workflow -R $Repository --ref $Ref @inputArguments 2>&1
if ($LASTEXITCODE -ne 0) { throw "Could not start $Workflow on $Repository. gh: $($dispatched -join ' ')" }

$runId = $null
$runUrl = $null
if ("$($dispatched -join "`n")" -match 'https://\S+/actions/runs/(\d+)') { $runUrl = $Matches[0]; $runId = $Matches[1] }
for ($attempt = 0; -not $runId -and $attempt -lt 30; $attempt++) {
    if ($attempt) { Start-Sleep -Seconds 2 }
    $after = gh run list @runListArguments
    if ($LASTEXITCODE -ne 0 -or -not "$($after -join "`n")".Trim()) { continue }
    $new = @(($after -join "`n") | ConvertFrom-Json | Where-Object { $_.databaseId -notin $known }) | Select-Object -First 1
    if ($new) { $runId = "$($new.databaseId)"; $runUrl = $new.url }
}
if (-not $runId) { throw "Started $Workflow on $Repository, but its run did not appear within a minute. Check: gh run list -R $Repository --workflow $Workflow" }
Write-Host "Started $runUrl"

if (-not $NoWatch) {
    gh run watch $runId -R $Repository --exit-status
    if ($LASTEXITCODE -ne 0) { throw "The release run failed: $runUrl. See: gh run view $runId -R $Repository --log-failed" }
    Write-Host "Release $Version succeeded."
}
Write-Output $runUrl
