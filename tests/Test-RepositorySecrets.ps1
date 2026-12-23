#requires -Version 7.6
# Checks Sync-RepositorySecrets.ps1 against a fake gh and a fake bws on PATH. The token and the values are made
# up here; the store's side is JSON files in a scratch folder under the temp directory. Nothing reaches GitHub
# or Bitwarden.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

# The script reads the User scope first, so a real token there would replace the made-up one. CI has none.
if ($IsWindows -and [Environment]::GetEnvironmentVariable('BWS_ACCESS_TOKEN', 'User')) {
    Write-Host 'Repository secrets checks skipped: this machine sets BWS_ACCESS_TOKEN in the User scope. CI runs them.'
    exit 0
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
$automation = New-Item -ItemType Directory -Path (Join-Path $scratch 'automation')
Copy-Item -LiteralPath (Join-Path $root 'Sync-RepositorySecrets.ps1') -Destination $automation
$null = New-Item -ItemType Directory -Path (Join-Path $automation 'internal')
foreach ($helper in 'Settings.ps1', 'ReleaseKeys.ps1', 'SecretStore.ps1') { Copy-Item -LiteralPath (Join-Path $root 'internal' $helper) -Destination (Join-Path $automation 'internal') }
$script = Join-Path $automation 'Sync-RepositorySecrets.ps1'
$runner = Join-Path $scratch 'runner.ps1'
Set-Content -LiteralPath $runner -Value @'
try { & $env:SECRETS_SCRIPT @args; exit 0 }
catch { [Console]::Out.WriteLine("ERROR: $($_.Exception.Message)"); exit 1 }
'@
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')
# A gh that keeps GitHub's side in files under STUB_LOG and appends each call to gh.txt: secrets/<scope>/<name>
# holds what is stored, where <scope> is the repository with its slash replaced by a dot, followed by
# .env.<environment> for an environment secret.
Set-Content -LiteralPath (Join-Path $stubs 'gh.ps1') -Value @'
$WhatIfPreference = $false
$log = $env:STUB_LOG
Add-Content -LiteralPath (Join-Path $log 'gh.txt') -Value ($args -join ' ')
function Get-Scope {
    $scope = $args[[array]::IndexOf($args, '-R') + 1] -replace '/', '.'
    if ($args -contains '-e') { $scope += ".env.$($args[[array]::IndexOf($args, '-e') + 1])" }
    $scope
}
if ($args[0] -eq 'auth') { exit 0 }
if ($args[0] -eq 'api' -and $args[1] -like 'repos/*/environments') {
    if (Test-Path -LiteralPath (Join-Path $log 'unreadable.txt')) { exit 1 }
    'production'
    exit 0
}
if ($args[0] -eq 'api' -and $args[1] -like 'repos/*/environments/*/deployment-branch-policies') { exit 0 }
if ($args[0] -eq 'api' -and $args[1] -like 'repos/*/environments/*') { '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'; exit 0 }
if ($args[0] -eq 'api' -and $args[1] -eq '-X') { exit 0 }
if ($args[0] -in 'secret', 'variable' -and $args[1] -eq 'set') {
    $folder = Join-Path $log "$($args[0])s" (Get-Scope @args)
    $null = New-Item -ItemType Directory -Force $folder
    Set-Content -LiteralPath (Join-Path $folder $args[2]) -Value ([string]::Concat(@($input))) -NoNewline
    exit 0
}
if ($args[0] -in 'secret', 'variable' -and $args[1] -eq 'list') {
    $folder = Join-Path $log "$($args[0])s" (Get-Scope @args)
    if (Test-Path -LiteralPath $folder) { Get-ChildItem -LiteralPath $folder | ForEach-Object Name }
    exit 0
}
if ($args[0] -eq 'workflow' -and $args[1] -eq 'run') { exit 0 }
exit 1
'@
# A bws that answers from projects.json and secrets.json under STUB_LOG, only for the expected token, and
# appends each call to bws.txt with credential arguments omitted.
Set-Content -LiteralPath (Join-Path $stubs 'bws.ps1') -Value @'
$log = $env:STUB_LOG
$writing = $args[0] -eq 'secret' -and $args[1] -in 'create', 'edit'
$display = $writing ? ($args[0..1] -join ' ') : ($args -join ' ')
Add-Content -LiteralPath (Join-Path $log 'bws.txt') -Value "$display token-ok=$($env:BWS_ACCESS_TOKEN -eq $env:STUB_TOKEN) server=$env:BWS_SERVER_URL"
if ($env:BWS_ACCESS_TOKEN -ne $env:STUB_TOKEN) { [Console]::Error.WriteLine('invalid token'); exit 1 }
if ($null -ne $env:BWS_SERVER_URL -and $env:BWS_SERVER_URL -eq '') { [Console]::Error.WriteLine("invalid value '' for '--server-url'"); exit 2 }
if ($args[0] -eq 'project' -and $args[1] -eq 'list') { Get-Content -LiteralPath (Join-Path $log 'projects.json') -Raw; exit 0 }
if ($args[0] -eq 'secret' -and $args[1] -eq 'list') {
    @(Get-Content -LiteralPath (Join-Path $log 'secrets.json') -Raw | ConvertFrom-Json | Where-Object projectId -eq $args[2]) | ConvertTo-Json -AsArray
    exit 0
}
if ($writing) {
    if ($args[2] -ne '--output' -or $args[3] -ne 'none') { exit 3 }
    $path = Join-Path $log 'secrets.json'
    $entries = @(Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
    if ($args[1] -eq 'create') {
        $entry = [pscustomobject]@{ id = [guid]::NewGuid().ToString(); projectId = $args[-1]; key = $args[-3]; value = $args[-2] }
        $entries += $entry
    }
    else {
        $entry = $entries | Where-Object id -eq $args[-1] | Select-Object -First 1
        if (-not $entry -or $args[-2] -notlike '--value=*') { exit 4 }
        $entry.value = $args[-2].Substring('--value='.Length)
    }
    if (Test-Path -LiteralPath (Join-Path $log 'alter-readback.txt')) { $entry.value = 'incorrect-stored-value' }
    ConvertTo-Json -InputObject $entries | Set-Content -LiteralPath $path
    exit 0
}
exit 1
'@

function New-Folder([string]$Name) {
    $path = Join-Path $scratch "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Path $path | Out-Null
    $path
}

$projectId = '11111111-1111-1111-1111-111111111111'
# A fresh case: a checkout with a manifest, and a store holding Values (name => value) in the project.
function New-Case($Manifest, $Values, [string]$Project = 'Sample.App') {
    $case = New-Folder 'case'
    $checkout = New-Item -ItemType Directory -Path (Join-Path $case 'checkout')
    $log = New-Item -ItemType Directory -Path (Join-Path $case 'log')
    $null = New-Item -ItemType Directory -Path (Join-Path $checkout '.github')
    Set-Content -LiteralPath (Join-Path $checkout '.github' 'secrets.json') -Value ($Manifest | ConvertTo-Json -Depth 5)
    @(@{ id = $projectId; name = $Project }, @{ id = '22222222-2222-2222-2222-222222222222'; name = 'Other' }) |
        ConvertTo-Json -AsArray | Set-Content -LiteralPath (Join-Path $log 'projects.json')
    $secrets = @(foreach ($name in $Values.Keys) { @{ id = [guid]::NewGuid().ToString(); projectId = $projectId; key = $name; value = $Values[$name] } })
    $secrets += @{ id = [guid]::NewGuid().ToString(); projectId = '22222222-2222-2222-2222-222222222222'; key = 'ELSEWHERE'; value = 'not-this-one' }
    ConvertTo-Json -InputObject $secrets | Set-Content -LiteralPath (Join-Path $log 'secrets.json')
    [pscustomobject]@{ Checkout = $checkout.FullName; Log = $log.FullName }
}

function Invoke-Script($Case, [string]$GivenToken, [string[]]$Arguments) {
    $savedPath = $env:PATH
    $env:PATH = "$stubs$([IO.Path]::PathSeparator)$env:PATH"
    $env:STUB_LOG = $Case.Log
    $env:STUB_TOKEN = $token
    $env:SECRETS_SCRIPT = $script
    $env:BWS_ACCESS_TOKEN = $GivenToken
    try {
        # Input redirected, so the script cannot prompt.
        $output = '' | pwsh -NoProfile -NonInteractive -WorkingDirectory $Case.Checkout -File $runner @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Env:STUB_LOG, Env:STUB_TOKEN, Env:SECRETS_SCRIPT, Env:BWS_ACCESS_TOKEN -ErrorAction Ignore
    }
}

function Get-Call($Case, [string]$Tool) {
    $path = Join-Path $Case.Log "$Tool.txt"
    (Test-Path -LiteralPath $path) ? @(Get-Content -LiteralPath $path) : @()
}

function Get-Stored($Case, [string]$Path, [string]$Kind = 'secrets') {
    $file = Join-Path $Case.Log $Kind $Path
    (Test-Path -LiteralPath $file) ? (Get-Content -LiteralPath $file -Raw) : $null
}

function Assert-NoValueShown($Result, $Case, [string[]]$Values) {
    $calls = ((Get-Call $Case 'gh') + (Get-Call $Case 'bws')) -join "`n"
    foreach ($value in $Values) {
        Assert (-not $Result.Output.Contains($value)) "A value was printed: $($Result.Output)"
        Assert (-not $calls.Contains($value)) 'A value was on a command line.'
    }
}

$repository = 'Octo-Org/Sample.App'
$token = "made-up-token-$([guid]::NewGuid().ToString('N'))"
$values = [ordered]@{
    STACK_PASSWORD = "made-up-stack-$([guid]::NewGuid().ToString('N'))"
    DEPLOY_KEY     = "made-up-env-$([guid]::NewGuid().ToString('N'))"
    PUBLISH_TOKEN  = "made-up-repo-$([guid]::NewGuid().ToString('N'))"
}
$manifest = [ordered]@{
    SchemaVersion = 1
    Store         = [ordered]@{ Project = 'Sample.App' }
    Workflow      = 'Settings'
    Secrets       = @(
        [ordered]@{ Name = 'STACK_PASSWORD'; Origin = 'Generated once' }
        [ordered]@{ Name = 'DEPLOY_KEY'; Target = 'Environment' }
        [ordered]@{ Name = 'PUBLISH_TOKEN'; Target = 'Repository' }
        [ordered]@{ Name = 'DISCORD_HOOK'; Required = $false; Origin = 'Discord channel settings' }
    )
}
$shown = @($token) + @($values.Values)

$checks = 0
try {
    # One run writes Bitwarden secrets and JSON variables to their respective scopes, then starts Settings.
    $case = New-Case $manifest $values
    $variableValue = "https://example.test/$([guid]::NewGuid().ToString('N'))"
    $variableFile = Join-Path $case.Checkout 'variables.local.json'
    @{ Public_Url = $variableValue } | ConvertTo-Json | Set-Content -LiteralPath $variableFile
    $args = @('-Repository', $repository, '-VariablesPath', 'variables.local.json', '-VariablesEnvironment', 'production', '-StartWorkflow')
    $result = Invoke-Script $case $token ($args + '-WhatIf')
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'Set variable PUBLIC_URL') "The combined dry run failed: $($result.Output)"
    Assert (-not ((Get-Call $case 'gh') | Where-Object { $_ -match '^(secret set|variable set|api -X|workflow run)' })) 'The combined dry run attempted a write.'
    $result = Invoke-Script $case $token $args
    Assert ($result.ExitCode -eq 0) "The combined sync failed: $($result.Output)"
    Assert ((Get-Stored $case 'Octo-Org.Sample.App.env.infrastructure/DEPLOY_KEY') -eq $values['DEPLOY_KEY']) 'The environment secret was not synced.'
    Assert ((Get-Stored $case 'Octo-Org.Sample.App.env.production/PUBLIC_URL' 'variables') -eq $variableValue) 'The environment variable was not synced.'
    Assert ((Get-Call $case 'gh')[-1] -eq "workflow run Settings -R $repository") 'The workflow was not dispatched after both syncs.'
    Assert-NoValueShown $result $case ($shown + $variableValue)
    $checks++

    # A variable-only run defaults to repository scope and can run without a secrets manifest or token.
    $case = New-Case $manifest $values
    Remove-Item -LiteralPath (Join-Path $case.Checkout '.github' 'secrets.json')
    $variableFile = Join-Path $case.Checkout 'variables.local.json'
    @{ PUBLIC_URL = $variableValue } | ConvertTo-Json | Set-Content -LiteralPath $variableFile
    $args = @('-Repository', $repository, '-VariablesPath', 'variables.local.json', '-VariablesOnly')
    $result = Invoke-Script $case '' $args
    Assert ($result.ExitCode -eq 0) "The variable-only sync failed: $($result.Output)"
    Assert ((Get-Stored $case 'Octo-Org.Sample.App/PUBLIC_URL' 'variables') -eq $variableValue) 'The repository variable was not synced.'
    Assert (-not (Get-Call $case 'bws')) 'The variable-only sync called Bitwarden.'
    $checks++

    # Local inputs create or update prefixed vault entries before GitHub receives the read-back values.
    $copy = $manifest | ConvertTo-Json -Depth 5 | ConvertFrom-Json -AsHashtable
    $copy.Store.Prefix = 'SAMPLE_'
    $case = New-Case $copy @{
        SAMPLE_STACK_PASSWORD = $values['STACK_PASSWORD']
        SAMPLE_DEPLOY_KEY     = 'old-deploy-key'
        OTHER_DEPLOY_KEY      = 'another-repository-key'
    }
    @{ PUBLIC_URL = $variableValue } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $case.Checkout 'variables.local.json')
    $savedDeployKey = $env:DEPLOY_KEY
    $savedPublishToken = $env:PUBLISH_TOKEN
    try {
        $env:DEPLOY_KEY = $values['DEPLOY_KEY']
        $env:PUBLISH_TOKEN = $values['PUBLISH_TOKEN']
        $args = @('-Repository', $repository, '-ImportSecretsFromEnvironment', '-VariablesPath', 'variables.local.json')
        $result = Invoke-Script $case $token ($args + '-WhatIf')
        Assert ($result.ExitCode -eq 0 -and $result.Output -match 'Import secret SAMPLE_PUBLISH_TOKEN') "The import preview failed: $($result.Output)"
        Assert (-not ((Get-Call $case 'bws') | Where-Object { $_ -match '^secret (create|edit)' })) 'The dry run wrote to Bitwarden.'
        Assert (-not ((Get-Call $case 'gh') | Where-Object { $_ -match '^(secret set|variable set|api -X)' })) 'The dry run wrote to GitHub.'
        $result = Invoke-Script $case $token $args
        Assert ($result.ExitCode -eq 0) "The Bitwarden import failed: $($result.Output)"
        $vault = Get-Content -Raw -LiteralPath (Join-Path $case.Log 'secrets.json') | ConvertFrom-Json
        Assert (($vault | Where-Object key -eq 'SAMPLE_DEPLOY_KEY').value -eq $values['DEPLOY_KEY']) 'The environment secret was not updated in Bitwarden.'
        Assert (($vault | Where-Object key -eq 'SAMPLE_PUBLISH_TOKEN').value -eq $values['PUBLISH_TOKEN']) 'The repository secret was not created in Bitwarden.'
        Assert (($vault | Where-Object key -eq 'OTHER_DEPLOY_KEY').value -eq 'another-repository-key') 'The import changed another repository key.'
        Assert ((Get-Stored $case 'Octo-Org.Sample.App.env.infrastructure/DEPLOY_KEY') -eq $values['DEPLOY_KEY']) 'The environment secret was not synced from Bitwarden.'
        Assert ((Get-Stored $case 'Octo-Org.Sample.App/PUBLISH_TOKEN') -eq $values['PUBLISH_TOKEN']) 'The repository secret was not synced from Bitwarden.'
        Assert ((Get-Stored $case 'Octo-Org.Sample.App/PUBLIC_URL' 'variables') -eq $variableValue) 'The local repository variable was not synced.'
        Assert-NoValueShown $result $case ($shown + $variableValue)
        $before = @((Get-Call $case 'bws') | Where-Object { $_ -match '^secret (create|edit)' }).Count
        Assert ($before -eq 2) 'Expected one vault edit and one vault create.'
        $result = Invoke-Script $case $token $args
        Assert ($result.ExitCode -eq 0 -and @((Get-Call $case 'bws') | Where-Object { $_ -match '^secret (create|edit)' }).Count -eq $before) 'Retrying the import rewrote identical vault values.'
        $checks++
    }
    finally {
        $env:DEPLOY_KEY = $savedDeployKey
        $env:PUBLISH_TOKEN = $savedPublishToken
    }

    # A vault write that returns an unexpected value blocks GitHub. Retrying with a healthy vault succeeds.
    $case = New-Case $manifest $values
    $newDeployKey = "replacement-$([guid]::NewGuid().ToString('N'))"
    @{ DEPLOY_KEY = $newDeployKey } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $case.Checkout 'secrets.local.json')
    $marker = Join-Path $case.Log 'alter-readback.txt'
    New-Item -ItemType File -Path $marker | Out-Null
    $args = @('-Repository', $repository, '-LocalSecretsPath', 'secrets.local.json', '-StartWorkflow')
    $result = Invoke-Script $case $token $args
    Assert ($result.ExitCode -ne 0 -and $result.Output -match "Bitwarden did not return the expected value for 'DEPLOY_KEY'") 'A vault read-back mismatch was not reported.'
    Assert (-not ((Get-Call $case 'gh') | Where-Object { $_ -match '^(secret set|variable set|api -X|workflow run)' })) 'A vault read-back mismatch caused a GitHub write.'
    Assert-NoValueShown $result $case ($shown + $newDeployKey)
    Remove-Item -LiteralPath $marker
    $result = Invoke-Script $case $token $args
    Assert ($result.ExitCode -eq 0 -and (Get-Stored $case 'Octo-Org.Sample.App.env.infrastructure/DEPLOY_KEY') -eq $newDeployKey) "The JSON import retry failed: $($result.Output)"
    $checks++

    # A local file cannot add keys outside the manifest.
    $case = New-Case $manifest $values
    '{"UNDECLARED":"local-value"}' | Set-Content -LiteralPath (Join-Path $case.Checkout 'secrets.local.json')
    $result = Invoke-Script $case $token @('-Repository', $repository, '-LocalSecretsPath', 'secrets.local.json')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'must be declared in the manifest') 'An undeclared key was accepted.'
    Assert (-not (Get-Call $case 'bws')) 'An undeclared key caused a Bitwarden call.'
    $checks++

    # A required key missing from both the local input and Bitwarden blocks any writes.
    $case = New-Case $manifest @{ STACK_PASSWORD = $values['STACK_PASSWORD']; DEPLOY_KEY = $values['DEPLOY_KEY'] }
    @{ DEPLOY_KEY = $newDeployKey } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $case.Checkout 'secrets.local.json')
    $result = Invoke-Script $case $token @('-Repository', $repository, '-LocalSecretsPath', 'secrets.local.json')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Add these[\s\S]+PUBLISH_TOKEN') "A missing required secret was not reported: $($result.Output)"
    Assert (-not ((Get-Call $case 'bws') | Where-Object { $_ -match '^secret (create|edit)' })) 'Missing required data caused a Bitwarden write.'
    Assert (-not ((Get-Call $case 'gh') | Where-Object { $_ -match '^(secret set|variable set|api -X)' })) 'Missing required data caused a GitHub write.'
    $checks++

    # A malformed file or a declared secret name in the variables file stops all writes.
    foreach ($invalid in @(
            @{ Payload = '{"PUBLIC_URL":true}'; Error = 'must be a JSON string' },
            @{ Payload = '{"DEPLOY_KEY":"not-a-variable"}'; Error = 'declared as a secret' },
            @{ Payload = '{"PUBLIC_URL":"one","public_url":"two"}'; Error = 'Duplicate GitHub variable' }
        )) {
        $case = New-Case $manifest $values
        $invalid.Payload | Set-Content -LiteralPath (Join-Path $case.Checkout 'variables.local.json')
        $result = Invoke-Script $case $token @('-Repository', $repository, '-VariablesPath', 'variables.local.json')
        Assert ($result.ExitCode -ne 0 -and $result.Output -match $invalid.Error) "Invalid variables were accepted: $($result.Output)"
        Assert (-not ((Get-Call $case 'gh') | Where-Object { $_ -match '^(secret set|variable set|api -X)' })) 'Invalid variables caused a write.'
        $checks++
    }

    # A full run: the token and the Environment and Repository secrets are set from the store, Stack ones are
    # only checked, the optional missing one is reported, and the workflow starts.
    $case = New-Case $manifest $values
    $result = Invoke-Script $case $token @('-Repository', $repository, '-SetToken', '-StartWorkflow')
    Assert ($result.ExitCode -eq 0) "The sync failed: $($result.Output)"
    Assert ((Get-Stored $case 'Octo-Org.Sample.App.env.infrastructure/BWS_ACCESS_TOKEN') -eq $token) 'The token was not stored in the environment.'
    Assert ((Get-Stored $case 'Octo-Org.Sample.App.env.infrastructure/DEPLOY_KEY') -eq $values['DEPLOY_KEY']) 'The Environment secret does not hold its value.'
    Assert ((Get-Stored $case 'Octo-Org.Sample.App/PUBLISH_TOKEN') -eq $values['PUBLISH_TOKEN']) 'The Repository secret does not hold its value.'
    Assert (-not ((Get-Call $case 'gh') | Where-Object { $_ -like 'secret set STACK_PASSWORD*' })) 'A Stack secret was copied to GitHub.'
    Assert (-not ((Get-Call $case 'gh') | Where-Object { $_ -like 'secret set DISCORD_HOOK*' })) 'A secret missing from the store was set.'
    Assert ((Get-Call $case 'gh') -contains "workflow run Settings -R $repository") 'The workflow was not started.'
    Assert ($result.Output -match 'DISCORD_HOOK\s+Stack\s+no\s+no') "The report does not show the missing optional secret: $($result.Output)"
    Assert ($result.Output -notmatch 'ELSEWHERE') 'A secret from another project was read.'
    Assert (-not ((Get-Call $case 'bws') | Where-Object { $_ -match 'token-ok=False' })) 'bws did not get the token through its environment.'
    Assert-NoValueShown $result $case $shown
    $checks++

    # -WhatIf reads and reports, and writes nothing.
    $case = New-Case $manifest $values
    $result = Invoke-Script $case $token @('-Repository', $repository, '-SetToken', '-StartWorkflow', '-WhatIf')
    Assert ($result.ExitCode -eq 0) "-WhatIf failed: $($result.Output)"
    Assert ($result.Output -match 'Set secret DEPLOY_KEY from the store') "-WhatIf did not list the writes: $($result.Output)"
    Assert (-not ((Get-Call $case 'gh') | Where-Object { $_ -like 'secret set*' -or $_ -like 'api -X*' -or $_ -like 'workflow run*' })) '-WhatIf changed something.'
    Assert-NoValueShown $result $case $shown
    $checks++

    # A required secret missing from the store stops the run before anything is written, naming it and its origin.
    $partial = [ordered]@{ DEPLOY_KEY = $values['DEPLOY_KEY']; PUBLISH_TOKEN = $values['PUBLISH_TOKEN'] }
    $case = New-Case $manifest $partial
    $result = Invoke-Script $case $token @('-Repository', $repository, '-SetToken')
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'STACK_PASSWORD: Generated once') "A missing required secret was not refused: $($result.Output)"
    Assert (-not ((Get-Call $case 'gh') | Where-Object { $_ -like 'secret set*' })) 'Something was written with a required secret missing.'
    $checks++

    # Without a manifest, -SetToken still stores a token that signs in, under the defaults, and nothing else.
    $case = New-Case $manifest $values
    Remove-Item -LiteralPath (Join-Path $case.Checkout '.github' 'secrets.json')
    $result = Invoke-Script $case $token @('-Repository', $repository, '-SetToken')
    Assert ($result.ExitCode -eq 0) "-SetToken without a manifest failed: $($result.Output)"
    Assert ((Get-Stored $case 'Octo-Org.Sample.App.env.infrastructure/BWS_ACCESS_TOKEN') -eq $token) 'The token was not stored without a manifest.'
    Assert (@((Get-Call $case 'gh') | Where-Object { $_ -like 'secret set*' }).Count -eq 1) 'More than the token was set without a manifest.'
    Assert (-not ((Get-Call $case 'bws') | Where-Object { $_ -like 'secret list*' })) 'Secrets were read without a manifest.'
    Assert-NoValueShown $result $case $shown
    $result = Invoke-Script $case 'wrong-token-value' @('-Repository', $repository, '-SetToken')
    Assert ($result.ExitCode -ne 0 -and -not ((Get-Call $case 'gh') | Where-Object { $_ -like 'secret set*' } | Select-Object -Skip 1)) 'A refused token was stored without a manifest.'
    $result = Invoke-Script $case $token @('-Repository', $repository)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'No secrets manifest') "A run without a manifest or -SetToken was not refused: $($result.Output)"
    $checks++

    # An empty BWS_SERVER_URL, which bws refuses, means the default server.
    $case = New-Case $manifest $values
    $env:BWS_SERVER_URL = ''
    try { $result = Invoke-Script $case $token @('-Repository', $repository) }
    finally { Remove-Item Env:BWS_SERVER_URL -ErrorAction Ignore }
    Assert ($result.ExitCode -eq 0) "An empty BWS_SERVER_URL failed the run: $($result.Output)"
    $checks++

    # A token the store refuses, and a project the token cannot see, are refused without printing the token.
    $case = New-Case $manifest $values
    $result = Invoke-Script $case 'wrong-token-value' @('-Repository', $repository)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'bws project list failed') "A refused token was not reported: $($result.Output)"
    Assert (-not $result.Output.Contains('wrong-token-value')) 'The token was printed.'
    $case = New-Case $manifest $values 'Renamed'
    $result = Invoke-Script $case $token @('-Repository', $repository)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match "cannot see a Bitwarden project named 'Sample.App'. It sees: Other, Renamed") "A missing project was not reported: $($result.Output)"
    $checks++

    # No token and no terminal to ask in.
    $case = New-Case $manifest $values
    $result = Invoke-Script $case '' @('-Repository', $repository)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'Set BWS_ACCESS_TOKEN') "A missing token was not refused: $($result.Output)"
    $checks++

    # Manifest checks: an unknown field, a bad name, a duplicate, an unknown target, and ServerUrl reaching bws.
    foreach ($bad in @(
            @{ Change = { param($m) $m['Secrets'][0]['Nmae'] = 'X' }; Error = "unknown field 'Nmae'" }
            @{ Change = { param($m) $m['Secrets'][0]['Name'] = 'lower_case' }; Error = 'must be upper case' }
            @{ Change = { param($m) $m['Secrets'][1]['Name'] = 'STACK_PASSWORD' }; Error = 'STACK_PASSWORD is listed twice' }
            @{ Change = { param($m) $m['Secrets'][0]['Target'] = 'Vault' }; Error = 'Target must be one of' }
            @{ Change = { param($m) $m['Secrets'][0]['Name'] = 'BWS_ACCESS_TOKEN' }; Error = "the store's own token" }
            @{ Change = { param($m) $m['Store'].Remove('Project') }; Error = 'Store.Project names the Bitwarden project' }
            @{ Change = { param($m) $m['Store']['ServerUrl'] = 'http://vault.example' }; Error = 'must be an https:// address' }
            @{ Change = { param($m) $m['Store']['Prefix'] = 'sample' }; Error = 'Store.Prefix must be upper case' }
        )) {
        $copy = $manifest | ConvertTo-Json -Depth 5 | ConvertFrom-Json -AsHashtable
        & $bad.Change $copy
        $case = New-Case $copy $values
        $result = Invoke-Script $case $token @('-Repository', $repository)
        Assert ($result.ExitCode -ne 0 -and $result.Output.Contains($bad.Error)) "Expected '$($bad.Error)': $($result.Output)"
        Assert (-not (Get-Call $case 'bws')) "The store was read despite '$($bad.Error)'."
    }
    $copy = $manifest | ConvertTo-Json -Depth 5 | ConvertFrom-Json -AsHashtable
    $copy['Store']['ServerUrl'] = 'https://vault.bitwarden.eu/'
    $case = New-Case $copy $values
    $result = Invoke-Script $case $token @('-Repository', $repository)
    Assert ($result.ExitCode -eq 0) "ServerUrl failed: $($result.Output)"
    Assert (-not ((Get-Call $case 'bws') | Where-Object { $_ -notmatch 'server=https://vault.bitwarden.eu$' })) 'ServerUrl did not reach bws.'
    $checks++

    # A shared project: only keys with this repository's prefix are read, under the manifest's names.
    $copy = $manifest | ConvertTo-Json -Depth 5 | ConvertFrom-Json -AsHashtable
    $copy['Store']['Prefix'] = 'SAMPLE_'
    $shared = [ordered]@{ OTHER_DEPLOY_KEY = 'made-up-other-app' }
    foreach ($name in $values.Keys) { $shared["SAMPLE_$name"] = $values[$name] }
    $case = New-Case $copy $shared
    $result = Invoke-Script $case $token @('-Repository', $repository)
    Assert ($result.ExitCode -eq 0) "The prefixed run failed: $($result.Output)"
    Assert ((Get-Stored $case 'Octo-Org.Sample.App.env.infrastructure/DEPLOY_KEY') -eq $values['DEPLOY_KEY']) 'A prefixed secret was not copied under its manifest name.'
    Assert ($result.Output -notmatch 'OTHER_DEPLOY_KEY') "Another repository's secret was reported: $($result.Output)"
    Assert-NoValueShown $result $case ($shown + 'made-up-other-app')
    $shared.Remove('SAMPLE_STACK_PASSWORD')
    $case = New-Case $copy $shared
    $result = Invoke-Script $case $token @('-Repository', $repository)
    Assert ($result.ExitCode -ne 0 -and $result.Output -match 'SAMPLE_STACK_PASSWORD: Generated once') "A missing prefixed secret was not named with its prefix: $($result.Output)"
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
Write-Host "Repository secrets checks passed ($checks cases)."
exit 0
