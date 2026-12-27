#requires -Version 7.6
# Checks Invoke-AdminSession.ps1 against stub commands and a local HTTP server. The "session" is a marker file
# the stub Open command creates and the stub Close command removes; the server answers on the session's address
# only while the marker exists. The values are made up. Nothing leaves this machine.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
$automation = New-Item -ItemType Directory -Path (Join-Path $scratch 'automation')
Copy-Item -LiteralPath (Join-Path $root 'Invoke-AdminSession.ps1') -Destination $automation
$null = New-Item -ItemType Directory -Path (Join-Path $automation 'internal')
foreach ($helper in 'Settings.ps1', 'AdminSession.ps1') { Copy-Item -LiteralPath (Join-Path $root 'internal' $helper) -Destination (Join-Path $automation 'internal') }
$script = Join-Path $automation 'Invoke-AdminSession.ps1'
$runner = Join-Path $scratch 'runner.ps1'
Set-Content -LiteralPath $runner -Value @'
try { & $env:SESSION_SCRIPT @args; exit 0 }
catch { [Console]::Out.WriteLine("ERROR: $($_.Exception.Message)"); exit 1 }
'@

$secretPassword = "made-up-password-$([guid]::NewGuid().ToString('N'))"
$clientSecret = "made-up-client-secret-$([guid]::NewGuid().ToString('N'))"
$token = "made-up-token-$([guid]::NewGuid().ToString('N'))"

# A repository for one case: stub commands that log their calls, and the session marker.
function New-Repository {
    $repository = Join-Path $scratch "repo-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $null = New-Item -ItemType Directory -Path (Join-Path $repository 'tools'), (Join-Path $repository 'work')
    Set-Content -LiteralPath (Join-Path $repository 'tools' 'session.ps1') -Value @'
param([string]$Action, [string]$Label)
Add-Content -LiteralPath (Join-Path $env:SESSION_LOG 'calls.txt') -Value "session $Action $Label"
$marker = Join-Path $env:SESSION_LOG 'open'
if ($Action -eq 'open') { Set-Content -LiteralPath $marker -Value $Label }
elseif ($env:CLOSE_FAILS -ne '1' -and (Test-Path $marker)) { Remove-Item -LiteralPath $marker }
Write-Output "session $Action done"
if ($env:CLOSE_FAILS -eq '1' -and $Action -eq 'close') { exit 3 }
'@
    Set-Content -LiteralPath (Join-Path $repository 'tools' 'step.ps1') -Value @'
param([string]$Mode, [string]$Argument)
Add-Content -LiteralPath (Join-Path $env:SESSION_LOG 'calls.txt') -Value "step $Mode in $((Get-Location).Path | Split-Path -Leaf) KC=$env:STEP_BASE_URL"
if ($Mode -eq 'echo') { Write-Output "the password is $Argument"; exit 0 }
if ($Mode -eq 'wait') { Set-Content -LiteralPath (Join-Path $env:SESSION_LOG 'waiting') -Value 'x'; Start-Sleep -Seconds 60 }
if ($Mode -eq 'fail') { Write-Output 'step failed on purpose'; exit 9 }
'@
    Set-Content -LiteralPath (Join-Path $repository 'tools' 'password.ps1') -Value "Write-Output '$secretPassword'"
    Set-Content -LiteralPath (Join-Path $repository 'work' 'vars.json') -Value '{ "backup": { "bucket": "b" }, "other": 1 }'
    $repository
}

# The fake service: /s/<label> answers 200 while the marker holds that label, after one 503 when a 'late' file
# asks for it; /moved redirects; /token, /clients and /secret/<id> answer a bearer-token flow like Keycloak's admin API.
$port = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$port.Start(); $portNumber = $port.LocalEndpoint.Port; $port.Stop()
$listener = [Net.HttpListener]::new()
$listener.Prefixes.Add("http://127.0.0.1:$portNumber/")
$listener.Start()
$server = [powershell]::Create()
$null = $server.AddScript({
        param($listener, $token, $clientSecret)
        while ($listener.IsListening) {
            try { $context = $listener.GetContext() } catch { break }
            $request = $context.Request; $response = $context.Response
            $path = $request.Url.AbsolutePath
            $status = 404; $body = ''
            if ($path -like '/s/*') {
                $marker = Join-Path $env:SESSION_LOG 'open'
                if ((Test-Path $marker) -and ((Get-Content $marker -Raw).Trim() -eq $path.Substring(3))) { $status = 200 }
                $late = Join-Path $env:SESSION_LOG 'late'
                if ($status -eq 200 -and (Test-Path $late)) { Remove-Item -LiteralPath $late; $status = 503 }
            }
            elseif ($path -eq '/moved') { $status = 302; $response.RedirectLocation = '/elsewhere' }
            elseif ($path -eq '/token' -and $request.HttpMethod -eq 'POST') {
                $form = [IO.StreamReader]::new($request.InputStream).ReadToEnd()
                if ($form -like '*password=made-up-password-*') { $status = 200; $body = "{`"access_token`":`"$token`"}" } else { $status = 401 }
            }
            elseif ($request.Headers['Authorization'] -ne "Bearer $token") { $status = 401 }
            elseif ($path -eq '/clients') { $status = 200; $body = '[{"id":"client-id-1"},{"id":"other"}]' }
            elseif ($path -eq '/secret/client-id-1') { $status = 200; $body = "{`"value`":`"$clientSecret`"}" }
            $response.StatusCode = $status
            $response.ContentType = 'application/json'
            $bytes = [Text.Encoding]::UTF8.GetBytes($body)
            $response.OutputStream.Write($bytes, 0, $bytes.Length)
            $response.Close()
        }
    }).AddArgument($listener).AddArgument($token).AddArgument($clientSecret)

function Write-Config([string]$Repository, [hashtable]$Overrides = @{}, [scriptblock]$Edit) {
    $config = [ordered]@{
        SchemaVersion = 1
        Name          = 'Test session'
        LabelPrefix   = 'test-'
        BaseUrl       = "http://127.0.0.1:$portNumber/s/{label}"
        Open          = @{ Command = @('./tools/session.ps1', 'open', '{label}'); Verify = @{ DelaySeconds = 0 } }
        Close         = @{ Command = @('./tools/session.ps1', 'close', '{label}'); Verify = @{ Url = '{baseUrl}'; Attempts = 2; DelaySeconds = 0 } }
        Variables     = [ordered]@{
            adminPassword = @{ Command = @('./tools/password.ps1') }
        }
        Environment   = @{ STEP_BASE_URL = '{baseUrl}' }
        Steps         = @(
            @{ Name = 'Show output'; Run = @('./tools/step.ps1', 'echo', '{adminPassword}'); WorkingDirectory = 'work' }
            @{ Name = 'Get a token'; Request = @{ Method = 'POST'; Url = "http://127.0.0.1:$portNumber/token"; Form = @{ grant_type = 'password'; password = '{adminPassword}' }; Save = @{ Variable = 'token'; Path = 'access_token' } } }
            @{ Name = 'Find the client'; Request = @{ Url = "http://127.0.0.1:$portNumber/clients"; Headers = @{ Authorization = 'Bearer {token}' }; Save = @{ Variable = 'clientId'; Path = '[0].id' } } }
            @{ Name = 'Read the secret'; Request = @{ Url = "http://127.0.0.1:$portNumber/secret/{clientId}"; Headers = @{ Authorization = 'Bearer {token}' }; Save = @{ Variable = 'clientSecret'; Path = 'value' } } }
            @{ Name = 'Save it'; SetJson = @{ Path = 'work/vars.json'; Key = 'invite_client_secret'; Value = '{clientSecret}' } }
        )
    }
    foreach ($key in $Overrides.Keys) { $config[$key] = $Overrides[$key] }
    if ($Edit) { & $Edit $config }
    New-Item -ItemType Directory -Force (Join-Path $Repository '.github') | Out-Null
    $path = Join-Path $Repository '.github' 'admin-session.json'
    Set-Content -LiteralPath $path -Value ($config | ConvertTo-Json -Depth 10)
    $path
}

function Invoke-Session([string]$Repository, [string[]]$Arguments = @(), [hashtable]$Environment = @{}) {
    $log = New-Item -ItemType Directory -Force (Join-Path $Repository 'log')
    $env:SESSION_LOG = $log.FullName
    $env:SESSION_SCRIPT = $script
    foreach ($name in $Environment.Keys) { [Environment]::SetEnvironmentVariable($name, $Environment[$name], 'Process') }
    try {
        $output = pwsh -NoProfile -NonInteractive -WorkingDirectory $Repository -File $runner @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String); Calls = (Test-Path (Join-Path $log 'calls.txt')) ? @(Get-Content (Join-Path $log 'calls.txt')) : @() }
    }
    finally {
        Remove-Item Env:SESSION_LOG, Env:SESSION_SCRIPT
        foreach ($name in $Environment.Keys) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    }
}

$handle = $server.BeginInvoke()
try {
    # The server reads the log folder from the environment of this process.
    # A full run: opens with a label, runs every step, closes, confirms it is closed.
    $repository = New-Repository
    $null = Write-Config $repository
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -eq 0) "A full run failed: $($run.Output)"
    Assert ($run.Calls[0] -match '^session open test-[a-z0-9]{12}$') "Open was not called with a label: $($run.Calls -join '; ')"
    $label = ($run.Calls[0] -split ' ')[2]
    Assert ($run.Calls[1] -eq "step echo in work KC=http://127.0.0.1:$portNumber/s/$label") "The step did not run in its folder with the environment set: $($run.Calls[1])"
    Assert ($run.Calls[-1] -eq "session close $label") "Close was not last: $($run.Calls -join '; ')"
    $vars = Get-Content (Join-Path $repository 'work' 'vars.json') -Raw | ConvertFrom-Json
    Assert ($vars.invite_client_secret -eq $clientSecret) 'The secret was not written to the var-file.'
    Assert ($vars.backup.bucket -eq 'b' -and $vars.other -eq 1) 'SetJson dropped the other keys.'
    foreach ($value in $secretPassword, $clientSecret, $token) { Assert ($run.Output -notlike "*$value*") "A secret reached the output: $value" }
    Assert ($run.Output -like '*the password is ****') 'A secret echoed by a tool was not masked.'
    Assert ($run.Output -like '*no longer answers*') 'The close was not verified.'
    Assert ($null -eq $env:STEP_BASE_URL) 'The step environment leaked into this process.'

    # -WhatIf checks and lists, and opens nothing.
    $repository = New-Repository
    $null = Write-Config $repository
    $run = Invoke-Session $repository @('-WhatIf')
    Assert ($run.ExitCode -eq 0 -and $run.Calls.Count -eq 0) "-WhatIf ran something: $($run.Calls -join '; ') $($run.Output)"
    Assert ($run.Output -like '*Get a token*') '-WhatIf did not list the steps.'

    # Prepare runs first, and a Prepare that fails opens nothing and closes nothing.
    $repository = New-Repository
    $null = Write-Config $repository -Edit { param($c) $c.Prepare = @{ Command = @('./tools/step.ps1', 'prepare') } }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -eq 0 -and $run.Calls[0] -like 'step prepare *' -and $run.Calls[1] -like 'session open *') "Prepare did not run first: $($run.Calls -join '; ')"
    $repository = New-Repository
    $null = Write-Config $repository -Edit { param($c) $c.Prepare = @{ Command = @('./tools/step.ps1', 'fail') } }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -ne 0 -and $run.Calls.Count -eq 1 -and $run.Calls[0] -like 'step fail *') "A failing Prepare opened or closed something: $($run.Calls -join '; ') $($run.Output)"

    # A failing step still closes the session, and the run fails.
    $repository = New-Repository
    $null = Write-Config $repository -Edit { param($c) $c.Steps = @(@{ Name = 'Boom'; Run = @('./tools/step.ps1', 'fail') }) }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -ne 0 -and $run.Output -like '*failed, and the session was closed*exited with 9*') "A failing step did not report as expected: $($run.Output)"
    Assert ($run.Calls[-1] -like 'session close *') 'A failing step did not close the session.'

    # A close that fails is reported loudly, with the command to run by hand.
    $repository = New-Repository
    $null = Write-Config $repository
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository -Environment @{ CLOSE_FAILS = '1' }
    Assert ($run.ExitCode -ne 0 -and $run.Output -like '*NOT confirmed closed*session.ps1 close*') "A failed close was not reported: $($run.Output)"

    # A session that still answers after close is not closed.
    $repository = New-Repository
    $null = Write-Config $repository -Edit { param($c) $c.Close.Command = @('./tools/password.ps1') }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -ne 0 -and $run.Output -like '*still answers after 2 checks*') "An open session was reported closed: $($run.Output)"

    # Ctrl+C stops the pipeline, as Stop() does here; the session is closed all the same.
    $repository = New-Repository
    $null = Write-Config $repository -Edit { param($c) $c.Steps = @(@{ Name = 'Wait'; Run = @('./tools/step.ps1', 'wait') }) }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $interrupted = [powershell]::Create()
    $null = $interrupted.AddScript('param($repository, $script) Set-Location -LiteralPath $repository; & $script').AddArgument($repository).AddArgument($script)
    $running = $interrupted.BeginInvoke()
    $waiting = Join-Path $env:SESSION_LOG 'waiting'
    for ($i = 0; $i -lt 150 -and -not (Test-Path $waiting) -and -not $running.IsCompleted; $i++) { Start-Sleep -Milliseconds 200 }
    # Do not read $interrupted.Streams before Stop(): enumerating one waits for the run to end.
    Assert (Test-Path $waiting) 'The interrupted case never reached its step.'
    $interrupted.Stop()
    $interrupted.Dispose()
    Assert (@(Get-Content (Join-Path $env:SESSION_LOG 'calls.txt'))[-1] -like 'session close *') 'An interrupted run did not close the session.'

    # The first step waits for the new address to answer, and a wait that runs out runs no step and closes.
    $repository = New-Repository
    $null = Write-Config $repository
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $late = Join-Path $repository 'log' 'late'
    Set-Content -LiteralPath $late -Value 'x'
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -eq 0 -and -not (Test-Path $late)) "An address that answers late failed the run: $($run.Output)"
    $repository = New-Repository
    $null = Write-Config $repository -Edit { param($c) $c.Open.Verify = @{ Url = '{baseUrl}/nothing-here/{label}'; Attempts = 2; DelaySeconds = 0 } }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -ne 0 -and $run.Output -like '*did not answer after 2 checks*HTTP 404*') "A wait that ran out did not report as expected: $($run.Output)"
    Assert ($run.Calls.Count -eq 2 -and $run.Calls[-1] -like 'session close *') "A wait that ran out ran a step or did not close: $($run.Calls -join '; ')"

    # A redirect is an answer below 400, so an address that redirects is not closed.
    $repository = New-Repository
    $null = Write-Config $repository -Edit { param($c) $c.Close.Verify.Url = "http://127.0.0.1:$portNumber/moved" }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -ne 0 -and $run.Output -like '*still answers after 2 checks*') "A redirecting address was reported closed: $($run.Output)"

    # A request that gets no answer says why.
    $unused = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $unused.Start(); $unusedPort = $unused.LocalEndpoint.Port; $unused.Stop()
    $repository = New-Repository
    $null = Write-Config $repository -Edit { param($c) $c.Steps = @(@{ Name = 'Unreachable'; Request = @{ Url = "http://127.0.0.1:$unusedPort/token" } }) }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -ne 0 -and $run.Output -like "*/token failed: *127.0.0.1:$unusedPort*") "A refused connection was not explained: $($run.Output)"

    # A rejected request names the status and never a value.
    $repository = New-Repository
    $null = Write-Config $repository -Edit { param($c) $c.Steps[1].Request.Form.password = 'wrong' }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -ne 0 -and $run.Output -like '*failed with HTTP 401*') "A rejected request was not reported by status: $($run.Output)"
    Assert ($run.Output -notlike "*$secretPassword*") 'A rejected request leaked the password.'

    # Mistakes stop the run before anything opens.
    $cases = @(
        @{ Name = 'unknown field'; Edit = { param($c) $c['Colour'] = 'blue' }; Message = '*unknown field ''Colour''*' }
        @{ Name = 'undefined placeholder'; Edit = { param($c) $c.Steps[0].Run = @('./tools/step.ps1', 'echo', '{nope}') }; Message = '*{nope}*not defined*' }
        @{ Name = 'placeholder before its Save'; Edit = { param($c) $c.Steps = @($c.Steps[2], $c.Steps[1]) }; Message = '*{token}*not defined before it*' }
        @{ Name = 'missing script'; Edit = { param($c) $c.Open.Command = @('./tools/nope.ps1') }; Message = '*Open:*nope.ps1 does not exist*' }
        @{ Name = 'missing variable source'; Edit = { param($c) $c.Variables = @{ adminPassword = @{ Env = 'ADMIN_SESSION_TEST_UNSET'; File = 'nope.key' } } }; Message = '*Variables.adminPassword: no value*' }
        @{ Name = 'two sources'; Edit = { param($c) $c.Variables = @{ both = @{ Value = 'x'; Command = @('./tools/password.ps1') } } }; Message = '*Variables.both takes either a Command*' }
        @{ Name = 'missing var-file'; Edit = { param($c) $c.Steps[4].SetJson.Path = 'work/none.json' }; Message = '*none.json does not exist*' }
        @{ Name = 'placeholder in Prepare'; Edit = { param($c) $c.Prepare = @{ Command = @('./tools/step.ps1', '{label}') } }; Message = '*Prepare uses {label}*' }
        @{ Name = 'no steps'; Edit = { param($c) $c.Steps = @() }; Message = '*Steps must be a list*' }
    )
    foreach ($case in $cases) {
        $repository = New-Repository
        $null = Write-Config $repository -Edit $case.Edit
        $run = Invoke-Session $repository
        Assert ($run.ExitCode -ne 0 -and $run.Output -like $case.Message) "Case '$($case.Name)' was not refused as expected: $($run.Output)"
        Assert ($run.Calls.Count -eq 0) "Case '$($case.Name)' ran something before refusing."
    }

    # A path from a variable: the environment names it, else its default does.
    $repository = New-Repository
    Set-Content -LiteralPath (Join-Path $repository 'work' 'other.json') -Value '{ "kept": true }'
    $null = Write-Config $repository -Edit {
        param($c)
        $c.Variables.varFile = @{ Env = 'ADMIN_SESSION_TEST_VARFILE'; Value = 'work/vars.json' }
        $c.Steps[4].SetJson.Path = '{varFile}'
    }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository -Environment @{ ADMIN_SESSION_TEST_VARFILE = (Join-Path $repository 'work' 'other.json') }
    Assert ($run.ExitCode -eq 0) "A var-file named by the environment failed: $($run.Output)"
    Assert ((Get-Content (Join-Path $repository 'work' 'other.json') -Raw | ConvertFrom-Json).invite_client_secret -eq $clientSecret) 'The var-file named by the environment was not written.'
    Assert (-not ((Get-Content (Join-Path $repository 'work' 'vars.json') -Raw) -like '*invite_client_secret*')) 'The default var-file was written although the environment named another.'
    $callsBefore = $run.Calls.Count
    $run = Invoke-Session $repository -Environment @{ ADMIN_SESSION_TEST_VARFILE = (Join-Path $repository 'work' 'missing.json') }
    Assert ($run.ExitCode -ne 0 -and $run.Output -like '*missing.json does not exist*' -and $run.Calls.Count -eq $callsBefore) "A missing var-file was not refused before opening: $($run.Output)"

    # A secret from the environment and from a file are both read; the environment wins.
    $repository = New-Repository
    Set-Content -LiteralPath (Join-Path $repository 'work' 'pw.key') -Value "$secretPassword`n"
    $null = Write-Config $repository -Edit { param($c) $c.Variables = @{ adminPassword = @{ Env = 'ADMIN_SESSION_TEST_PW'; File = 'work/pw.key' } } }
    $env:SESSION_LOG = (New-Item -ItemType Directory -Force (Join-Path $repository 'log')).FullName
    $run = Invoke-Session $repository
    Assert ($run.ExitCode -eq 0) "A password read from a file failed: $($run.Output)"
    $run = Invoke-Session $repository -Environment @{ ADMIN_SESSION_TEST_PW = 'wrong' }
    Assert ($run.ExitCode -ne 0 -and $run.Output -like '*HTTP 401*') 'The environment variable did not win over the file.'
}
finally {
    $listener.Stop()
    $server.Dispose()
    Remove-Item Env:SESSION_LOG -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host 'Admin session checks passed.'
# The last child run failed on purpose; its exit code must not become this script's.
exit 0
