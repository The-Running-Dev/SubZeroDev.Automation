#requires -Version 7.6
# Checks Initialize-ReleaseApp.ps1 against a fake gh on PATH and a fake browser. Every private key, backup and
# key list lives in a scratch folder under the temp directory; nothing reaches GitHub or ~/.keys. The private keys are made up
# here for the run.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
$automation = New-Item -ItemType Directory -Path (Join-Path $scratch 'automation')
foreach ($file in 'Initialize-ReleaseApp.ps1', 'Initialize-ReleaseKey.ps1') { Copy-Item -LiteralPath (Join-Path $root $file) -Destination $automation }
$null = New-Item -ItemType Directory -Path (Join-Path $automation 'internal')
foreach ($helper in 'Settings.ps1', 'ReleaseKeys.ps1', 'GitHubApp.ps1') { Copy-Item -LiteralPath (Join-Path $root 'internal' $helper) -Destination (Join-Path $automation 'internal') }
$script = Join-Path $automation 'Initialize-ReleaseApp.ps1'
# Runs the script and prints a failure's message on one line, where error formatting would wrap it. Its
# functions stand in for the browser and for GitHub's side of requests gh does not make, with files under
# STUB_LOG: browser.txt says what you do on the App's form (create, wrong-state, nothing), and pages.txt,
# form.json and location.txt what the browser saw; made.json is the App GitHub answers with, and requests.txt
# what was asked; installed.txt the status of each installation check, one a line, the last one repeated.
$runner = Join-Path $scratch 'runner.ps1'
Set-Content -LiteralPath $runner -Value @'
function global:Start-Process([string]$Url) {
    $log = $env:STUB_LOG
    Add-Content -LiteralPath (Join-Path $log 'pages.txt') -Value $Url
    if (Test-Path -LiteralPath (Join-Path $log 'no-browser')) { throw 'No browser.' }
    if ($Url -notlike 'http://localhost:*') { return }
    $null = Start-ThreadJob -ArgumentList $Url, $log {
        param($Url, $log)
        $act = Get-Content -LiteralPath (Join-Path $log 'browser.txt')
        $page = (Invoke-WebRequest $Url).Content
        $action = [regex]::Match($page, 'action="([^"]+)"').Groups[1].Value
        $manifest = [Net.WebUtility]::HtmlDecode([regex]::Match($page, 'name="manifest" value="([^"]+)"').Groups[1].Value) | ConvertFrom-Json
        ConvertTo-Json -Depth 5 @{ action = $action; manifest = $manifest } | Set-Content -LiteralPath (Join-Path $log 'form.json')
        if ($act -eq 'nothing') { return }
        $state = $act -eq 'wrong-state' ? 'made-up' : $action.Split('state=')[1]
        $answer = Invoke-WebRequest "$($manifest.redirect_url)?code=one-time-code&state=$state" -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction SilentlyContinue
        "$($answer.StatusCode) $($answer.Headers['Location'])" | Set-Content -LiteralPath (Join-Path $log 'location.txt')
    }
}
function global:Invoke-RestMethod($Method, $Uri, [switch]$SkipHttpErrorCheck, $StatusCodeVariable, $TimeoutSec, $Headers) {
    $log = $env:STUB_LOG
    Add-Content -LiteralPath (Join-Path $log 'requests.txt') -Value "$Method $Uri $($Headers['Authorization'])"
    $status = 503
    if ($Uri -like '*/app-manifests/one-time-code/conversions') {
        $made = Join-Path $log 'made.json'
        $status = (Test-Path -LiteralPath $made) ? 201 : 404
        if ($status -eq 201) { Get-Content -LiteralPath $made -Raw | ConvertFrom-Json }
    }
    elseif ($Uri -like '*/installation' -and (Test-Path -LiteralPath (Join-Path $log 'installed.txt'))) {
        $path = Join-Path $log 'installed.txt'
        $status, $rest = @(Get-Content -LiteralPath $path)
        if ($rest) { Set-Content -LiteralPath $path -Value $rest }
    }
    Set-Variable -Scope 1 -Name $StatusCodeVariable -Value ([int]$status)
}
try { & $env:RELEASE_SCRIPT @args; exit 0 }
catch { [Console]::Out.WriteLine("ERROR: $($_.Exception.Message)"); exit 1 }
'@
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')
# A gh that keeps GitHub's side in files under STUB_LOG and appends each call to gh.txt: app.txt the App's
# client ID, owner and owner type; installation.txt the App's installation as "<id> <selection>", or
# installations-fail when the installations cannot be read; repositories.txt the installation's
# repositories, or repositories-fail; environment.json and policies.txt the environment; secrets/<scope>/<name>
# and variables/<scope>/<name> what is stored.
Set-Content -LiteralPath (Join-Path $stubs 'gh.ps1') -Value @'
$log = $env:STUB_LOG
Add-Content -LiteralPath (Join-Path $log 'gh.txt') -Value ($args -join ' ')
$environment = Join-Path $log 'environment.json'
$policies = Join-Path $log 'policies.txt'
$scope = ($args -contains '-e') ? $args[[array]::IndexOf($args, '-e') + 1] : '_repository'
function Read-Stub([string]$Name) {
    $path = Join-Path $log $Name
    if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path }
}
if ($args[0] -eq 'auth') { exit 0 }
if ($args[0] -eq 'api' -and $args[1] -like 'apps/*') {
    if (-not (Test-Path -LiteralPath (Join-Path $log 'app.txt'))) { exit 1 }
    Read-Stub 'app.txt'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'users/*') { Read-Stub 'owner-type.txt'; exit 0 }
if ($args[0] -eq 'api' -and $args[1] -like 'orgs/*/installations') {
    if (Test-Path -LiteralPath (Join-Path $log 'installations-fail')) { exit 1 }
    Read-Stub 'installation.txt'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'user/installations/*/repositories') {
    if (Test-Path -LiteralPath (Join-Path $log 'repositories-fail')) { exit 1 }
    Read-Stub 'repositories.txt'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -eq '-X' -and $args[2] -eq 'PUT') {
    Set-Content -LiteralPath $environment '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -eq '-X' -and $args[2] -eq 'POST') {
    Add-Content -LiteralPath $policies (($args | Where-Object { $_ -like 'name=*' }) -replace '^name=')
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like '*/deployment-branch-policies') {
    Read-Stub 'policies.txt'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'repos/*/environments/*') {
    if (-not (Test-Path -LiteralPath $environment)) { exit 1 }
    Get-Content -LiteralPath $environment -Raw
    exit 0
}
if ($args[0] -in 'secret', 'variable' -and $args[1] -eq 'set') {
    $folder = Join-Path $log "$($args[0])s" $scope
    $null = New-Item -ItemType Directory -Force $folder
    $value = ($args -contains '--body') ? $args[[array]::IndexOf($args, '--body') + 1] : [string]::Concat(@($input))
    Set-Content -LiteralPath (Join-Path $folder $args[2]) -Value $value -NoNewline
    exit 0
}
if ($args[0] -eq 'variable' -and $args[1] -eq 'get') {
    $path = Join-Path $log 'variables' $scope $args[2]
    if (-not (Test-Path -LiteralPath $path)) { exit 1 }
    Get-Content -LiteralPath $path
    exit 0
}
if ($args[0] -in 'secret', 'variable' -and $args[1] -eq 'list') {
    if ($scope -ne '_repository' -and -not (Test-Path -LiteralPath $environment)) { exit 1 }
    $folder = Join-Path $log "$($args[0])s" $scope
    if (Test-Path -LiteralPath $folder) { Get-ChildItem -LiteralPath $folder | ForEach-Object Name }
    exit 0
}
exit 1
'@

function New-Folder([string]$Name) {
    $path = Join-Path $scratch "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Path $path | Out-Null
    $path
}

function Set-StubFile([string]$Log, [string]$Path, [string]$Text) {
    $file = Join-Path $Log $Path
    New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null
    Set-Content -LiteralPath $file -Value $Text
}

# A GitHub side where the App can be read and is installed on the distribution repository only.
function New-Remote {
    $log = New-Folder 'log'
    Set-StubFile $log 'app.txt' "Iv23liExample`nOcto-Org`nOrganization"
    Set-StubFile $log 'installation.txt' '42 selected'
    Set-StubFile $log 'repositories.txt' 'Octo-Org/Sample.App.Distribution'
    $log
}

# A GitHub side where the App does not exist yet and you click Create on its form. Answers are the statuses of
# the installation checks; Made overrides fields of the App GitHub answers with.
function New-NewAppRemote([string]$OwnerType, [string[]]$Answers, [hashtable]$Made = @{}) {
    $log = New-Folder 'log'
    Set-StubFile $log 'owner-type.txt' $OwnerType
    Set-StubFile $log 'browser.txt' 'create'
    Set-StubFile $log 'installed.txt' ($Answers -join "`n")
    $app = @{
        slug = 'sample-releases'; client_id = 'Iv23liNew'; client_secret = 'made-up-client-secret'; webhook_secret = 'made-up-webhook-secret'
        owner = @{ login = 'Octo-Org' }; html_url = 'https://github.com/apps/sample-releases'; pem = (Get-Content -LiteralPath (New-AppKey) -Raw)
    }
    foreach ($name in $Made.Keys) { $app[$name] = $Made[$name] }
    Set-StubFile $log 'made.json' (ConvertTo-Json $app)
    $log
}

# An RSA private key in the PKCS#1 PEM form GitHub issues for an App.
function New-AppKey {
    $path = Join-Path (New-Folder 'keys') 'sample-releases.pem'
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    try { Set-Content -LiteralPath $path -Value $rsa.ExportRSAPrivateKeyPem() -NoNewline }
    finally { $rsa.Dispose() }
    $path
}

# An app repository folder with .github/release-keys.json holding one App entry; returns the folder. App
# overrides fields of the entry; a $null value removes the field. List overrides top-level fields.
function New-App([hashtable]$App = @{}, [hashtable]$List = @{}) {
    $folder = New-Folder 'app'
    $entry = [ordered]@{
        AppSlug         = 'sample-releases'
        Repositories    = @('Octo-Org/Sample.App.Distribution')
        Environment     = 'release'
        PrivateKeyPath  = Join-Path $scratch 'no-such-key.pem'
        BackupDirectory = 'SKIP'
    }
    foreach ($name in $App.Keys) {
        if ($null -eq $App[$name]) { $entry.Remove($name) } else { $entry[$name] = $App[$name] }
    }
    $data = [ordered]@{ SchemaVersion = 1; Repository = 'Octo-Org/Sample.App'; Apps = @($entry) }
    foreach ($name in $List.Keys) { $data[$name] = $List[$name] }
    $github = New-Item -ItemType Directory (Join-Path $folder '.github')
    ConvertTo-Json -Depth 5 -InputObject $data | Set-Content -LiteralPath (Join-Path $github 'release-keys.json')
    $folder
}

function Invoke-Script([string]$Log, [string]$Folder, [string[]]$Arguments = @(), [string]$Script = $script) {
    $savedPath = $env:PATH
    $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
    $env:STUB_LOG = $Log
    $env:RELEASE_SCRIPT = $Script
    try {
        $output = pwsh -NoProfile -NonInteractive -WorkingDirectory $Folder -File $runner @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Env:STUB_LOG, Env:RELEASE_SCRIPT
    }
}

function Get-GhCall([string]$Log) {
    $path = Join-Path $Log 'gh.txt'
    (Test-Path -LiteralPath $path) ? @(Get-Content -LiteralPath $path) : @()
}

function Get-Stored([string]$Log, [string]$Path) {
    $file = Join-Path $Log $Path
    (Test-Path -LiteralPath $file) ? (Get-Content -LiteralPath $file -Raw) : $null
}

$checks = 0
try {
    # Without PrivateKeyPath or <slug>.pem, the newest key under GitHub's download name is used.
    $log = New-Remote
    $userHome = New-Folder 'home'
    $keys = New-Item -ItemType Directory (Join-Path $userHome '.keys')
    $newest = Join-Path $keys 'sample-releases.2026-12-12.private-key.pem'
    Copy-Item -LiteralPath (New-AppKey) -Destination $newest
    Copy-Item -LiteralPath (New-AppKey) -Destination (Join-Path $keys 'sample-releases.2026-01-01.private-key.pem')
    $savedHome = $env:HOME, $env:USERPROFILE
    $env:HOME = $env:USERPROFILE = $userHome
    try { $result = Invoke-Script $log (New-App @{ PrivateKeyPath = $null }) }
    finally { $env:HOME, $env:USERPROFILE = $savedHome }
    Assert ($result.ExitCode -eq 0) "A setup from the downloaded key failed: $($result.Output)"
    Assert ((Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY') -eq (Get-Content -LiteralPath $newest -Raw)) 'The newest downloaded key was not stored.'
    $checks++

    # First setup: the environment is created for main, the private key is stored as it is through stdin and
    # backed up, the client ID read from GitHub is stored as a variable, and the installation is checked.
    $log = New-Remote
    $key = New-AppKey
    $backup = New-Folder 'backup'
    $result = Invoke-Script $log (New-App @{ PrivateKeyPath = $key; BackupDirectory = $backup })
    Assert ($result.ExitCode -eq 0) "A first setup failed: $($result.Output)"
    $keyText = Get-Content -LiteralPath $key -Raw
    Assert ((Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY') -eq $keyText) 'The private key was not stored as it is.'
    Assert ((Get-Stored $log 'variables/release/RELEASE_APP_CLIENT_ID') -eq 'Iv23liExample') 'The client ID was not stored.'
    Assert ((Get-Content -LiteralPath (Join-Path $log 'policies.txt')) -contains 'main') 'main may not deploy to the environment.'
    Assert ((Get-FileHash (Join-Path $backup 'sample-releases.pem')).Hash -eq (Get-FileHash $key).Hash) 'The private key was not backed up.'
    $body = ($keyText -split "`n")[1].Trim()
    Assert (-not ((Get-GhCall $log) -join "`n").Contains($body)) 'The private key reached a gh command line.'
    Assert (-not $result.Output.Contains($body)) 'The private key was printed.'
    Assert ($result.Output -match 'sample-releases is installed on Octo-Org/Sample.App.Distribution') "The installation was not confirmed: $($result.Output)"
    $checks++

    # A re-run without the private key on this machine keeps the secret, and stores -ClientId when gh cannot
    # read the App, which a later run then reads back. Without the secret either, it says where to generate a
    # key.
    Remove-Item -LiteralPath (Join-Path $log 'app.txt')
    $folder = New-App
    $result = Invoke-Script $log $folder @('-ClientId', 'Iv23liOther')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'RELEASE_APP_PRIVATE_KEY on .* is left as it is') "A re-run without the key failed: $($result.Output)"
    Assert ((Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY') -eq $keyText) 'A re-run without the key changed the secret.'
    Assert ((Get-Stored $log 'variables/release/RELEASE_APP_CLIENT_ID') -eq 'Iv23liOther') '-ClientId was not stored.'
    $result = Invoke-Script $log $folder
    Assert ($result.ExitCode -eq 0 -and (Get-Stored $log 'variables/release/RELEASE_APP_CLIENT_ID') -eq 'Iv23liOther') "The stored client ID was not used: $($result.Output)"
    Remove-Item -LiteralPath (Join-Path $log 'variables') -Recurse
    $result = Invoke-Script $log $folder
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Could not read the GitHub App sample-releases') "An unreadable App without -ClientId was not refused: $($result.Output)"
    $log = New-Remote
    $result = Invoke-Script $log $folder
    Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape('Generate a private key at https://github.com/organizations/Octo-Org/settings/apps/sample-releases')) "A missing key and secret were not reported: $($result.Output)"
    Assert (-not (Get-Stored $log 'variables/release/RELEASE_APP_CLIENT_ID')) 'A refused setup stored the client ID.'
    $checks++

    # Installation problems are reported after the credentials are stored; what gh cannot read is a warning.
    $installationCases = @(
        @{ Setup = { param($l) Set-StubFile $l 'installation.txt' '' }; Exit = 1; Match = 'is not installed on Octo-Org. Install it: https://github.com/apps/sample-releases/installations/new' },
        @{ Setup = { param($l) Set-StubFile $l 'repositories.txt' 'Octo-Org/Another' }; Exit = 1; Match = 'is not installed on Octo-Org/Sample.App.Distribution. Add them: https://github.com/organizations/Octo-Org/settings/installations/42' },
        @{ Setup = { param($l) Set-StubFile $l 'installation.txt' '42 all'; Set-StubFile $l 'repositories-fail' '' }; Exit = 0; Match = 'installed on every repository of Octo-Org' },
        @{ Setup = { param($l) Set-StubFile $l 'repositories-fail' '' }; Exit = 0; Match = 'Check that https://github.com/organizations/Octo-Org/settings/installations/42 includes' },
        @{ Setup = { param($l) Set-StubFile $l 'installations-fail' '' }; Exit = 0; Match = 'Could not read the App installations of Octo-Org' }
    )
    foreach ($case in $installationCases) {
        $log = New-Remote
        & $case.Setup $log
        $result = Invoke-Script $log (New-App @{ PrivateKeyPath = (New-AppKey) })
        Assert ($result.ExitCode -eq $case.Exit -and $result.Output -match [regex]::Escape($case.Match)) "Expected exit $($case.Exit) with '$($case.Match)': $($result.Output)"
        Assert (Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY') "The credentials were not stored before '$($case.Match)'."
        if ($case.Exit -ne 0) { Assert ($result.Output -match 'The credentials are stored, but') "The stored credentials were not mentioned: $($result.Output)" }
    }
    $checks++

    # An App that does not exist yet is created from the browser: the form holds what the key list says, the key
    # is saved, backed up and stored, and the installation is waited for. A re-run finds everything in place.
    foreach ($type in 'Organization', 'User') {
        $log = New-NewAppRemote $type @('404', '401', '404', '200')
        $home2 = New-Folder 'home'
        $key = Join-Path $home2 '.keys' 'sample-releases.pem'
        $backup = New-Folder 'backup'
        $folder = New-App @{ PrivateKeyPath = $key; BackupDirectory = $backup; Permissions = @{ contents = 'write'; pull_requests = 'read' } }
        $result = Invoke-Script $log $folder
        Assert ($result.ExitCode -eq 0) "Creating an App failed: $($result.Output)"
        $made = Get-Stored $log 'made.json' | ConvertFrom-Json
        $form = Get-Stored $log 'form.json' | ConvertFrom-Json
        $expected = $type -eq 'User' ? 'https://github.com/settings/apps/new?state=' : 'https://github.com/organizations/Octo-Org/settings/apps/new?state='
        Assert ($form.action -match "^$([regex]::Escape($expected))[0-9A-F]{64}$") "The form goes to $($form.action)."
        $manifest = $form.manifest
        Assert ($manifest.name -eq 'sample-releases' -and $manifest.public -eq $false -and $manifest.hook_attributes.active -eq $false) "The form is wrong: $($manifest | ConvertTo-Json)"
        Assert ($manifest.default_permissions.contents -eq 'write' -and $manifest.default_permissions.pull_requests -eq 'read' -and @($manifest.default_permissions.PSObject.Properties).Count -eq 2) 'The form asks for other permissions.'
        Assert ((Get-Stored $log 'location.txt').Trim() -eq '302 https://github.com/apps/sample-releases/installations/new') "The browser was not sent to the installation: $(Get-Stored $log 'location.txt')"
        Assert ((Get-Content -LiteralPath $key -Raw) -eq $made.pem -and (Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY') -eq $made.pem) 'The new key was not saved and stored.'
        Assert ((Get-FileHash (Join-Path $backup 'sample-releases.pem')).Hash -eq (Get-FileHash $key).Hash) 'The new key was not backed up.'
        if ($IsWindows) { Assert (@((Get-Acl -LiteralPath $key).Access).Count -eq 1) 'Others can read the new key.' }
        else { Assert ((Get-Item -LiteralPath $key).UnixFileMode -eq 'UserRead, UserWrite') 'Others can read the new key.' }
        Assert ((Get-Stored $log 'variables/release/RELEASE_APP_CLIENT_ID') -eq 'Iv23liNew') 'The new client ID was not stored.'
        Assert ($result.Output -match 'sample-releases is installed on') "The installation was not waited for: $($result.Output)"
        foreach ($hidden in ($made.pem -split "`n")[1].Trim(), $made.client_secret, $made.webhook_secret, 'one-time-code') {
            Assert (-not $result.Output.Contains($hidden) -and -not ((Get-GhCall $log) -join "`n").Contains($hidden)) 'A secret of the new App was shown.'
        }
        Assert (@(Get-Content -LiteralPath (Join-Path $log 'pages.txt')).Count -eq 1) 'The installation page was opened a second time.'

        # The installation is asked for as the App: the token is signed with its key and names its client ID.
        $token = (@(Get-Content -LiteralPath (Join-Path $log 'requests.txt'))[-1] -split ' ')[-1].Split('.')
        $decode = { param($Text) $Text = $Text.Replace('-', '+').Replace('_', '/'); [Convert]::FromBase64String($Text.PadRight([math]::Ceiling($Text.Length / 4) * 4, '=')) }
        $rsa = [Security.Cryptography.RSA]::Create()
        try {
            $rsa.ImportFromPem($made.pem)
            Assert ($rsa.VerifyData([Text.Encoding]::ASCII.GetBytes("$($token[0]).$($token[1])"), (& $decode $token[2]), 'SHA256', [Security.Cryptography.RSASignaturePadding]::Pkcs1)) 'The App token is not signed with its key.'
        }
        finally { $rsa.Dispose() }
        $claims = [Text.Encoding]::UTF8.GetString((& $decode $token[1])) | ConvertFrom-Json
        Assert ($claims.iss -eq 'Iv23liNew' -and $claims.exp - $claims.iat -le 600) "The App token is wrong: $($claims | ConvertTo-Json)"

        $result = Invoke-Script $log $folder
        Assert ($result.ExitCode -eq 0 -and @(Get-Content -LiteralPath (Join-Path $log 'pages.txt')).Count -eq 1) "A re-run opened the browser: $($result.Output)"
        $checks++
    }

    # What stops a creation, and what is left behind. Key says whether the private key may exist afterwards.
    $creationCases = @(
        @{ Name = 'a wrong state'; Setup = { param($l) Set-StubFile $l 'browser.txt' 'wrong-state' }; Match = 'did not report the App sample-releases as created within 3 seconds'; Asked = $false },
        @{ Name = 'nobody clicking'; Setup = { param($l) Set-StubFile $l 'browser.txt' 'nothing' }; Match = 'did not report the App'; Asked = $false },
        @{ Name = 'no browser'; Setup = { param($l) Set-StubFile $l 'no-browser' '' }; Match = 'did not report the App'; Asked = $false },
        @{ Name = '-NoBrowser'; Arguments = @('-NoBrowser'); Match = 'run this without -NoBrowser'; Asked = $false },
        @{ Name = 'no Permissions'; App = @{ Permissions = $null }; Match = 'add Permissions to its entry'; Asked = $false },
        @{ Name = 'a missing backup folder'; App = @{ BackupDirectory = (Join-Path $scratch 'no-such-folder') }; Match = 'Backup folder not found'; Asked = $false },
        @{ Name = 'an existing secret'; Setup = { param($l) Set-StubFile $l 'environment.json' '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'; Set-StubFile $l 'secrets/release/RELEASE_APP_PRIVATE_KEY' 'kept' }; Match = 'Could not read the GitHub App'; Asked = $false },
        @{ Name = 'a used code'; Setup = { param($l) Remove-Item -LiteralPath (Join-Path $l 'made.json') }; Match = 'did not hand over its private key (HTTP 404)'; Asked = $true },
        @{ Name = 'another name'; Made = @{ slug = 'sample-releases-2' }; Match = 'GitHub created sample-releases-2 on Octo-Org, not sample-releases on Octo-Org'; Asked = $true; Kept = 'sample-releases-2.Octo-Org.pem' },
        @{ Name = 'another account'; Made = @{ owner = @{ login = 'someone' } }; Match = 'GitHub created sample-releases on someone'; Asked = $true; Kept = 'sample-releases.someone.pem' }
    )
    foreach ($case in $creationCases) {
        $log = New-NewAppRemote 'Organization' @('200') ($case['Made'] ?? @{})
        if ($case['Setup']) { & $case.Setup $log }
        $keys = New-Folder 'keys'
        $entry = @{ PrivateKeyPath = (Join-Path $keys 'sample-releases.pem'); Permissions = @{ contents = 'write' } }
        foreach ($name in ($case['App'] ?? @{}).Keys) { $entry[$name] = $case.App[$name] }
        $result = Invoke-Script $log (New-App $entry) (@('-TimeoutSeconds', '3') + @($case['Arguments'] ?? @()))
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match)) "With $($case.Name), expected '$($case.Match)': $($result.Output)"
        Assert ((Test-Path -LiteralPath (Join-Path $log 'requests.txt')) -eq $case.Asked) "With $($case.Name), GitHub was $($case.Asked ? 'not ' : '')asked for the App."
        Assert ((@(Get-ChildItem -LiteralPath $keys | ForEach-Object Name) -join ',') -eq "$($case['Kept'])") "With $($case.Name), the keys folder holds $(Get-ChildItem -LiteralPath $keys)."
        Assert (-not ((Get-GhCall $log) | Where-Object { $_ -match '^(secret|variable) set' })) "With $($case.Name), credentials were stored."
        if ($case['Kept'] -and $IsWindows) { Assert (@((Get-Acl -LiteralPath (Join-Path $keys $case.Kept)).Access).Count -eq 1) "With $($case.Name), others can read the kept key." }
    }
    $checks++

    # With the private key here, a missing installation is asked for as the App: the page is opened and waited
    # for, or only reported with -NoBrowser. A key GitHub refuses is reported without waiting.
    $waitCases = @(
        @{ Answers = @('200'); Exit = 0; Pages = 0; Match = 'sample-releases is installed on Octo-Org/Sample.App.Distribution' },
        @{ Answers = @('404', '503', '200'); Exit = 0; Pages = 1; Match = 'sample-releases is installed on Octo-Org/Sample.App.Distribution' },
        @{ Answers = @('404'); Exit = 1; Pages = 1; Match = 'is not installed on Octo-Org/Sample.App.Distribution. Install it: https://github.com/apps/sample-releases/installations/new' },
        @{ Answers = @('404', '200'); Arguments = @('-NoBrowser'); Exit = 1; Pages = 0; Match = 'is not installed on Octo-Org/Sample.App.Distribution' },
        @{ Answers = @('401', '200'); Exit = 1; Pages = 0; Match = 'GitHub refused' }
    )
    foreach ($case in $waitCases) {
        $log = New-Remote
        Set-StubFile $log 'installed.txt' ($case.Answers -join "`n")
        $result = Invoke-Script $log (New-App @{ PrivateKeyPath = (New-AppKey) }) (@('-TimeoutSeconds', '8') + @($case['Arguments'] ?? @()))
        Assert ($result.ExitCode -eq $case.Exit -and $result.Output -match [regex]::Escape($case.Match)) "With answers $($case.Answers), expected exit $($case.Exit) with '$($case.Match)': $($result.Output)"
        $pages = Join-Path $log 'pages.txt'
        Assert (((Test-Path -LiteralPath $pages) ? @(Get-Content -LiteralPath $pages).Count : 0) -eq $case.Pages) "With answers $($case.Answers), the browser was not opened $($case.Pages) time(s)."
    }
    $checks++

    # A repository-level App needs no environment, and custom names are used.
    $log = New-Remote
    $result = Invoke-Script $log (New-App @{ PrivateKeyPath = (New-AppKey); Environment = $null; ClientIdVariable = 'DOCS_APP_ID'; PrivateKeySecret = 'DOCS_APP_KEY' })
    Assert ($result.ExitCode -eq 0 -and (Get-Stored $log 'secrets/_repository/DOCS_APP_KEY') -and (Get-Stored $log 'variables/_repository/DOCS_APP_ID')) "A repository-level App failed: $($result.Output)"
    Assert (-not ((Get-GhCall $log) | Where-Object { $_ -like 'api -X PUT*' })) 'A repository-level App created an environment.'
    $checks++

    # A file that is not an unencrypted RSA private key is refused before anything is stored.
    $encrypted = Join-Path (New-Folder 'keys') 'encrypted.pem'
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    try {
        $parameters = [Security.Cryptography.PbeParameters]::new([Security.Cryptography.PbeEncryptionAlgorithm]::Aes256Cbc, [Security.Cryptography.HashAlgorithmName]::SHA256, 1000)
        Set-Content -LiteralPath $encrypted -Value $rsa.ExportEncryptedPkcs8PrivateKeyPem('made-up', $parameters)
    }
    finally { $rsa.Dispose() }
    $notKey = Join-Path (New-Folder 'keys') 'not-a-key.pem'
    Set-Content -LiteralPath $notKey -Value 'not a key'
    foreach ($path in $encrypted, $notKey) {
        $log = New-Remote
        $result = Invoke-Script $log (New-App @{ PrivateKeyPath = $path })
        Assert ($result.ExitCode -ne 0 -and $result.Output -match 'is not an unencrypted RSA private key') "$path was not refused: $($result.Output)"
        Assert (-not (Get-Stored $log 'secrets/release/RELEASE_APP_PRIVATE_KEY')) "$path was stored."
    }
    $checks++

    # Key list checks, each refused before gh is called.
    $cases = @(
        @{ Match = "AppSlug 'Sample_Releases' is not an App slug"; App = @{ AppSlug = 'Sample_Releases' } },
        @{ Match = 'Repositories needs at least one'; App = @{ Repositories = @() } },
        @{ Match = 'Repositories must hold owner/name'; App = @{ Repositories = @('Sample.App') } },
        @{ Match = 'Repositories must be a list of owner/name strings'; App = @{ Repositories = 'Octo-Org/Sample.App' } },
        @{ Match = 'must share one owner'; App = @{ Repositories = @('Octo-Org/A', 'Other-Org/B') } },
        @{ Match = 'Branch needs Environment'; App = @{ Environment = $null; Branch = 'main' } },
        @{ Match = "'bad-name' is not a valid secret or variable name"; App = @{ PrivateKeySecret = 'bad-name' } },
        @{ Match = 'is inside the repository'; App = @{ PrivateKeyPath = '.keys/app.pem' } },
        @{ Match = 'No BackupDirectory'; App = @{ BackupDirectory = $null } },
        @{ Match = 'Unknown'; App = @{ ClientSecret = 'x' } },
        @{ Match = 'Permissions must be an object'; App = @{ Permissions = 'write' } },
        @{ Match = 'Permissions must be an object'; App = @{ Permissions = @{} } },
        @{ Match = "'Pull requests' is not a permission name"; App = @{ Permissions = @{ 'Pull requests' = 'read' } } },
        @{ Match = 'Permissions contents must be read, write or admin'; App = @{ Permissions = @{ contents = 'Write' } } },
        @{ Match = 'needs a non-empty "Keys" or "Apps" list'; List = @{ Apps = @() } },
        @{ Match = 'for two Apps'; List = @{ Apps = @(
                    [ordered]@{ AppSlug = 'one'; Repositories = @('Octo-Org/A'); BackupDirectory = 'SKIP' },
                    [ordered]@{ AppSlug = 'two'; Repositories = @('Octo-Org/B'); BackupDirectory = 'SKIP' }) } },
        @{ Match = 'lists no GitHub App named other-releases'; Arguments = @('-AppSlug', 'other-releases') }
    )
    foreach ($case in $cases) {
        $log = New-Remote
        $result = Invoke-Script $log (New-App ($case['App'] ?? @{}) ($case['List'] ?? @{})) ($case['Arguments'] ?? @())
        Assert ($result.ExitCode -ne 0 -and $result.Output -match [regex]::Escape($case.Match)) "Not refused with '$($case.Match)': $($result.Output)"
        Assert (-not (Get-GhCall $log)) "gh was called before refusing with '$($case.Match)'."
    }
    $checks++

    # Initialize-ReleaseKey.ps1 leaves the Apps of a list to this script.
    $log = New-Remote
    $result = Invoke-Script $log (New-App) @() (Join-Path $automation 'Initialize-ReleaseKey.ps1')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'also lists 1 GitHub App\(s\); Initialize-ReleaseApp.ps1 sets those up') "Initialize-ReleaseKey.ps1 did not point to this script: $($result.Output)"
    Assert (-not ((Get-GhCall $log) | Where-Object { $_ -like 'secret set*' -or $_ -like 'variable set*' })) 'Initialize-ReleaseKey.ps1 stored App credentials.'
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
Write-Host "Release App checks passed ($checks cases)."
exit 0
