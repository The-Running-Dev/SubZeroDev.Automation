# Shared helpers that create a GitHub App, sign in as it, and wait for its installation. GitHub has no API for
# the first and last: both need a click in the browser, which these open and wait for. Needs
# internal/ReleaseKeys.ps1.

# A request to GitHub that is not made as gh's user. Returns the status code, 0 when there was no answer,
# and the answer's body.
function Invoke-GitHub([string]$Method, [string]$Path, [hashtable]$Headers = @{}) {
    $status = 0
    $body = $null
    try {
        $body = Invoke-RestMethod -Method $Method -Uri "https://api.github.com/$Path" -SkipHttpErrorCheck -StatusCodeVariable 'status' `
            -TimeoutSec 30 -Headers (@{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' } + $Headers)
    }
    catch { $status = 0 }
    @{ Status = [int]$status; Body = $body }
}

# Opens a page in the default browser. Returns whether it could.
function Open-Page([string]$Url) {
    try { Start-Process $Url; $true }
    catch { $false }
}

# The token an App signs in as itself with: a JWT signed with its private key, good for nine minutes. It is
# issued a minute ago to allow for this machine's clock running ahead.
function New-AppToken([string]$ClientId, [string]$PrivateKeyPath) {
    $encode = { param([byte[]]$Bytes) [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $parts = foreach ($part in [ordered]@{ alg = 'RS256'; typ = 'JWT' }, [ordered]@{ iat = $now - 60; exp = $now + 540; iss = $ClientId }) {
        & $encode ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress $part)))
    }
    $text = $parts -join '.'
    $rsa = [Security.Cryptography.RSA]::Create()
    try {
        $rsa.ImportFromPem((Get-Content -LiteralPath $PrivateKeyPath -Raw))
        $signature = $rsa.SignData([Text.Encoding]::ASCII.GetBytes($text), [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
    }
    finally { $rsa.Dispose() }
    "$text.$(& $encode $signature)"
}

# Writes a new private key file that only the current user can read. Refuses to replace a file.
function Save-PrivateKey([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null
    $options = [IO.FileStreamOptions]@{ Mode = 'CreateNew'; Access = 'Write' }
    if (-not $IsWindows) { $options.UnixCreateMode = [IO.UnixFileMode]'UserRead, UserWrite' }
    [IO.File]::Open($Path, $options).Dispose()
    # Restricted while still empty, so the key is never readable by others.
    Set-OwnerOnlyAccess $Path
    [IO.File]::WriteAllText($Path, $Text)
}

# Starts a listener on a free port of this machine that only this machine can reach.
function Start-LocalListener {
    for ($attempt = 1; ; $attempt++) {
        $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $probe.Start()
        $port = $probe.LocalEndpoint.Port
        $probe.Stop()
        $listener = [Net.HttpListener]::new()
        $listener.Prefixes.Add("http://localhost:$port/")
        try {
            $listener.Start()
            return @{ Listener = $listener; Url = "http://localhost:$port/" }
        }
        catch {
            $listener.Close()
            if ($attempt -ge 5) { throw "Could not listen on this machine for GitHub's answer. $($_.Exception.Message)" }
        }
    }
}

function Send-Page($Context, [int]$Status, [string]$Body) {
    $bytes = [Text.Encoding]::UTF8.GetBytes("<!doctype html><meta charset=`"utf-8`"><title>GitHub App setup</title>$Body")
    $Context.Response.StatusCode = $Status
    $Context.Response.ContentType = 'text/html; charset=utf-8'
    $Context.Response.Headers['Cache-Control'] = 'no-store'
    # A browser that has gone away does not matter.
    try { $Context.Response.Close($bytes, $true) } catch { $null = $_ }
}

# Creates the App under the owner of its Repositories, through GitHub's App manifest flow: a page on this
# machine hands the browser the filled-in form, you click Create, and GitHub sends the browser back with a
# one-time code that is exchanged for the App's private key. Saves the key to PrivateKeyPath, sends the
# browser on to the App's installation page and returns the client ID. The App is private and has no webhook.
function New-GitHubApp($App, [int]$TimeoutSeconds) {
    if ($App.BackupDirectory -ne 'SKIP' -and -not (Test-Path -LiteralPath $App.BackupDirectory -PathType Container)) {
        throw "Backup folder not found: $($App.BackupDirectory)"
    }
    $type = gh api "users/$($App.Owner)" --jq '.type'
    if ($LASTEXITCODE -ne 0) { throw "Could not read the GitHub account $($App.Owner)." }
    $account = $type -eq 'Organization' ? "https://github.com/organizations/$($App.Owner)/settings/apps" : 'https://github.com/settings/apps'

    $state = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $local = Start-LocalListener
    try {
        $homepage = "https://github.com/$($App.Repository)"
        $manifest = ConvertTo-Json -Compress -Depth 5 ([ordered]@{
                name                = $App.AppSlug
                url                 = $homepage
                public              = $false
                redirect_url        = "$($local.Url)created"
                hook_attributes     = [ordered]@{ url = $homepage; active = $false }
                default_events      = @()
                default_permissions = $App.Permissions
            })
        $form = "<form method=`"post`" action=`"$account/new?state=$state`"><input type=`"hidden`" name=`"manifest`" value=`"$([Net.WebUtility]::HtmlEncode($manifest))`">" +
        '<button>Continue to GitHub</button></form><script>document.forms[0].submit()</script>'

        Write-Host "Creating the GitHub App $($App.AppSlug) on $($App.Owner). In the browser, click Create GitHub App; GitHub may ask for your password first."
        Write-Host "  $($local.Url)"
        Write-Host "If GitHub says the name is taken, the App already exists: press Ctrl+C, generate a private key at $account/$($App.AppSlug), save it to $($App.PrivateKeyPath) and run this again."
        if (-not (Open-Page $local.Url)) { Write-Warning 'Could not open the browser. Open the address above on this machine.' }

        $watch = [Diagnostics.Stopwatch]::StartNew()
        $request = $local.Listener.GetContextAsync()
        while ($true) {
            # Waits in short steps, so Ctrl+C works.
            while (-not $request.Wait(250)) {
                if ($watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                    throw "GitHub did not report the App $($App.AppSlug) as created within $TimeoutSeconds seconds. Nothing was stored. If you did create it, generate a private key at $account/$($App.AppSlug) and save it to $($App.PrivateKeyPath). Then run this again."
                }
            }
            $context = $request.Result
            $request = $local.Listener.GetContextAsync()
            $path = $context.Request.Url.AbsolutePath
            if ($path -eq '/') { Send-Page $context 200 $form; continue }
            if ($path -ne '/created') { Send-Page $context 404 'Not found.'; continue }
            # Only the page GitHub was sent to from here knows the state.
            if ($context.Request.QueryString['state'] -cne $state) { Send-Page $context 400 'This is not the setup this script started.'; continue }
            $code = "$($context.Request.QueryString['code'])"
            if ($code -notmatch '^[A-Za-z0-9_-]+$') { Send-Page $context 400 'GitHub sent no code.'; continue }

            $answer = Invoke-GitHub 'POST' "app-manifests/$code/conversions"
            $made = $answer.Status -eq 201 ? $answer.Body : $null
            if (-not $made -or -not $made.pem -or "$($made.slug)" -cnotmatch $appSlugPattern) {
                Send-Page $context 502 'GitHub did not hand over the App. See the terminal.'
                throw "GitHub created the App but did not hand over its private key (HTTP $($answer.Status)). Generate one at $account/$($App.AppSlug), save it to $($App.PrivateKeyPath) and run this again."
            }
            if ($made.slug -cne $App.AppSlug -or $made.owner.login -ne $App.Owner) {
                # GitHub hands the key over once, so it is kept even for an App the list does not name.
                $keyPath = Join-Path (Split-Path $App.PrivateKeyPath) "$($made.slug).$($made.owner.login).pem"
                Send-Page $context 200 'The App does not match the key list. See the terminal.'
                Save-PrivateKey $keyPath $made.pem
                throw "GitHub created $($made.slug) on $($made.owner.login), not $($App.AppSlug) on $($App.Owner). Its private key is in $keyPath. Delete that App at $($made.html_url) and run this again, or name it in the key list."
            }
            try { Save-PrivateKey $App.PrivateKeyPath $made.pem }
            catch {
                Send-Page $context 500 'Could not save the private key. See the terminal.'
                throw "GitHub created $($App.AppSlug), but its private key could not be saved to $($App.PrivateKeyPath). $($_.Exception.Message) Generate another at $account/$($App.AppSlug)."
            }
            $context.Response.Redirect((Get-InstallPage $App))
            try { $context.Response.Close() } catch { $null = $_ }
            Write-Host "Created $($App.AppSlug); its private key is in $($App.PrivateKeyPath)"
            return $made.client_id
        }
    }
    finally { $local.Listener.Close() }
}

function Get-InstallPage($App) { "https://github.com/apps/$($App.AppSlug)/installations/new" }

# Asks GitHub, signed in as the App, whether it is installed on each of its Repositories. With Wait, opens the
# installation page and waits for a missing one; Created says the browser is on that page already. Returns
# what is wrong, or nothing.
function Confirm-AppInstallation($App, [string]$ClientId, [bool]$Wait, [bool]$Created, [int]$TimeoutSeconds) {
    $page = Get-InstallPage $App
    $watch = $null
    while ($true) {
        $missing = @()
        $refused = $false
        foreach ($target in $App.Repositories) {
            $token = New-AppToken $ClientId $App.PrivateKeyPath
            $status = (Invoke-GitHub 'GET' "repos/$target/installation" @{ Authorization = "Bearer $token" }).Status
            if ($status -eq 200) { continue }
            if ($status -eq 401) { $refused = $true }
            # Without a usable answer, what gh can see is the next best thing. Once waiting, it is asked again.
            elseif ($status -ne 404 -and -not $watch -and -not $Created) { return Test-AppInstallation $App }
            $missing += $target
        }
        if (-not $missing) {
            Write-Host "$($App.AppSlug) is installed on $($App.Repositories -join ', ')"
            return
        }
        $timedOut = $watch -and $watch.Elapsed.TotalSeconds -ge $TimeoutSeconds
        # GitHub may take a moment to know a new App.
        if ($refused -and ($timedOut -or -not ($watch -or $Created))) {
            return "GitHub refused $($App.PrivateKeyPath) with the client ID ${ClientId}: one of them is not $($App.AppSlug)'s, the key was deleted, or this machine's clock is wrong."
        }
        if (-not $Wait -or $timedOut) { return "$($App.AppSlug) is not installed on $($missing -join ', '). Install it: $page" }
        if (-not $watch) {
            Write-Host "Install $($App.AppSlug): in the browser, choose Only select repositories, select $($App.Repositories -join ', ') and click Install."
            Write-Host "  $page"
            if (-not $Created -and -not (Open-Page $page)) { Write-Warning 'Could not open the browser. Open the address above.' }
            Write-Host 'Waiting for the installation ...'
            $watch = [Diagnostics.Stopwatch]::StartNew()
        }
        Start-Sleep -Seconds 3
    }
}
