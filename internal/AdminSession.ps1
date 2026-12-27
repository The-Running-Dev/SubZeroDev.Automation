# The engine behind Invoke-AdminSession.ps1: reads and checks an admin-session JSON file, resolves the values
# it names, and runs its commands, requests and file edits. Every check throws before anything is opened.
# A value that came from a secret is never printed: command output passes through Protect-Output, and error
# messages name a variable, never its value.
. (Join-Path $PSScriptRoot 'Settings.ps1')

$adminSessionFields = @('SchemaVersion', 'Name', 'LabelPrefix', 'BaseUrl', 'Prepare', 'Open', 'Close', 'Variables', 'Environment', 'Steps')
$adminSessionVariableFields = @('Value', 'Env', 'File', 'Prompt', 'Command', 'Secret')
$adminSessionStepFields = @('Name', 'Run', 'WorkingDirectory', 'Request', 'SetJson')
$adminSessionRequestFields = @('Method', 'Url', 'Form', 'Json', 'Headers', 'Save')
$adminSessionSaveFields = @('Variable', 'Path', 'Secret')
$adminSessionSetJsonFields = @('Path', 'Key', 'Value')
$adminSessionCommandFields = @('Command', 'WorkingDirectory', 'Verify')
$adminSessionVerifyFields = @('Url', 'Attempts', 'DelaySeconds')
# Always defined, with the label of this session and the BaseUrl filled in.
$adminSessionBuiltIns = @('label', 'baseUrl')

# {name} in a string is the value of that variable; {{ and }} are a literal brace.
function Get-Placeholder([string]$Text) {
    [regex]::Matches($Text, '(?<!\{)\{([A-Za-z][A-Za-z0-9_]*)\}(?!\})') | ForEach-Object { $_.Groups[1].Value }
}

function Expand-Placeholder([string]$Text, [Collections.IDictionary]$Values) {
    $expanded = [regex]::Replace($Text, '(?<!\{)\{([A-Za-z][A-Za-z0-9_]*)\}(?!\})', {
            param($match)
            $name = $match.Groups[1].Value
            if (-not $Values.Contains($name)) { throw "{$name} has no value here." }
            [string]$Values[$name]
        })
    $expanded.Replace('{{', '{').Replace('}}', '}')
}

# A string, or a list of strings, the first of which is a program or script and the rest its arguments.
function Get-CommandList($Value, [string]$Where) {
    if ($Value -isnot [array] -or $Value.Count -eq 0 -or @($Value | Where-Object { $_ -isnot [string] -or -not $_ }).Count) {
        throw "${Where} must be a list of strings: the program, then its arguments."
    }
    , @($Value)
}

function Get-OptionalObject([Collections.IDictionary]$Data, [string]$Name, [string[]]$Fields, [string]$Where) {
    if (-not $Data.Contains($Name)) { return $null }
    $value = $Data[$Name]
    if ($value -isnot [Collections.IDictionary]) { throw "${Where}: $Name must be an object." }
    Assert-KnownField $value $Fields "$Where $Name"
    $value
}

# Reads and checks the file. Returns the settings with every list and object in a known shape.
function Read-AdminSessionFile([string]$Path) {
    $data = Read-JsonFile $Path $adminSessionFields
    $config = [ordered]@{
        Path        = $Path
        Name        = (Get-Setting $data 'Name' $Path) ?? 'Admin session'
        LabelPrefix = (Get-Setting $data 'LabelPrefix' $Path) ?? 'admin-'
        BaseUrl     = Get-Setting $data 'BaseUrl' $Path
        Variables   = [ordered]@{}
        Environment = [ordered]@{}
        Steps       = @()
    }
    if ($config.LabelPrefix -notmatch '^[a-z0-9-]*$') { throw "${Path}: LabelPrefix may hold only lowercase letters, digits and hyphens." }
    if (-not $config.BaseUrl) { throw "${Path}: BaseUrl is required, for example https://{label}.example.com." }
    foreach ($phase in 'Prepare', 'Open', 'Close') {
        $block = Get-OptionalObject $data $phase $adminSessionCommandFields $Path
        if (-not $block -and $phase -eq 'Prepare') { $config[$phase] = $null; continue }
        if (-not $block) { throw "${Path}: $phase is required." }
        $entry = [ordered]@{ Command = (Get-CommandList $block['Command'] "${Path}: $phase.Command"); WorkingDirectory = (Get-Setting $block 'WorkingDirectory' $Path); Verify = $null }
        $verify = Get-OptionalObject $block 'Verify' $adminSessionVerifyFields "${Path}: $phase"
        if ($verify) {
            if ($phase -eq 'Prepare') { throw "${Path}: only Open and Close take Verify." }
        }
        # Open is always waited for, so it has these settings with or without a Verify of its own.
        if ($phase -eq 'Open' -or $verify) {
            $verify ??= @{}
            $entry.Verify = [ordered]@{
                Url          = Get-Setting $verify 'Url' $Path
                Attempts     = (Get-Setting $verify 'Attempts' $Path -Type Integer -Minimum 1 -Maximum 20) ?? ($phase -eq 'Open' ? 20 : 3)
                DelaySeconds = (Get-Setting $verify 'DelaySeconds' $Path -Type Integer -Minimum 0 -Maximum 120) ?? ($phase -eq 'Open' ? 15 : 5)
            }
            if (-not $entry.Verify.Url) {
                if ($phase -eq 'Close') { throw "${Path}: Close.Verify needs a Url." }
                $entry.Verify.Url = '{baseUrl}'
            }
        }
        $config[$phase] = $entry
    }
    $defined = [Collections.Generic.HashSet[string]]::new([string[]]$adminSessionBuiltIns)
    $variables = $data['Variables']
    if ($variables) {
        if ($variables -isnot [Collections.IDictionary]) { throw "${Path}: Variables must be an object." }
        foreach ($name in $variables.Keys) {
            if ($name -notmatch '^[A-Za-z][A-Za-z0-9_]*$' -or $name -in $adminSessionBuiltIns) { throw "${Path}: Variables.$name is not a usable name." }
            $source = $variables[$name]
            if ($source -isnot [Collections.IDictionary]) { throw "${Path}: Variables.$name must be an object." }
            Assert-KnownField $source $adminSessionVariableFields "$Path Variables.$name"
            $chain = @(@('Value', 'Env', 'File', 'Prompt') | Where-Object { $source.Contains($_) })
            if ($source.Contains('Command') -eq ($chain.Count -gt 0)) {
                throw "${Path}: Variables.$name takes either a Command, or any of Env, File, Value and Prompt."
            }
            $entry = [ordered]@{ Value = $null; Command = $null; Env = $null; File = $null; Prompt = $null; Secret = ((Get-Setting $source 'Secret' $Path -Type Bool) ?? -not ($chain.Count -eq 1 -and $source.Contains('Value'))) }
            foreach ($field in 'Value', 'Env', 'File', 'Prompt') { $entry[$field] = Get-Setting $source $field $Path }
            if ($source.Contains('Command')) { $entry.Command = Get-CommandList $source['Command'] "${Path}: Variables.$name.Command" }
            $config.Variables[$name] = $entry
        }
    }
    $environment = $data['Environment']
    if ($environment) {
        if ($environment -isnot [Collections.IDictionary]) { throw "${Path}: Environment must be an object." }
        foreach ($name in $environment.Keys) {
            if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "${Path}: Environment.$name is not a usable name." }
            $config.Environment[$name] = Get-Setting $environment $name $Path
        }
    }
    if ($data['Steps'] -isnot [array] -or $data['Steps'].Count -eq 0) { throw "${Path}: Steps must be a list with at least one step." }
    $steps = @()
    $index = 0
    foreach ($raw in $data['Steps']) {
        $index++
        $where = "$Path Steps[$index]"
        if ($raw -isnot [Collections.IDictionary]) { throw "${where} must be an object." }
        Assert-KnownField $raw $adminSessionStepFields $where
        $kinds = @(@('Run', 'Request', 'SetJson') | Where-Object { $raw.Contains($_) })
        if ($kinds.Count -ne 1) { throw "${where} takes exactly one of Run, Request and SetJson." }
        $step = [ordered]@{ Name = ((Get-Setting $raw 'Name' $Path) ?? "Step $index"); Kind = $kinds[0]; WorkingDirectory = (Get-Setting $raw 'WorkingDirectory' $Path); Command = $null; Request = $null; SetJson = $null }
        switch ($step.Kind) {
            'Run' { $step.Command = Get-CommandList $raw['Run'] "${where}: Run" }
            'Request' {
                $request = Get-OptionalObject $raw 'Request' $adminSessionRequestFields $where
                $method = (Get-Setting $request 'Method' $Path) ?? 'GET'
                if ($method -notin 'GET', 'POST', 'PUT', 'DELETE') { throw "${where}: Request.Method must be GET, POST, PUT or DELETE." }
                if ($request.Contains('Form') -and $request.Contains('Json')) { throw "${where}: a Request takes Form or Json, not both." }
                $save = Get-OptionalObject $request 'Save' $adminSessionSaveFields "$where Request"
                $entry = [ordered]@{ Method = $method; Url = (Get-Setting $request 'Url' $Path); Form = $null; Json = $null; Headers = $null; Save = $null }
                if (-not $entry.Url) { throw "${where}: Request.Url is required." }
                foreach ($field in 'Form', 'Headers') {
                    if ($request.Contains($field)) {
                        if ($request[$field] -isnot [Collections.IDictionary]) { throw "${where}: Request.$field must be an object of strings." }
                        $entry[$field] = [ordered]@{}
                        foreach ($key in $request[$field].Keys) { $entry[$field][$key] = Get-Setting $request[$field] $key $Path }
                    }
                }
                if ($request.Contains('Json')) {
                    if ($request['Json'] -isnot [Collections.IDictionary]) { throw "${where}: Request.Json must be an object of strings." }
                    $entry.Json = [ordered]@{}
                    foreach ($key in $request['Json'].Keys) { $entry.Json[$key] = Get-Setting $request['Json'] $key $Path }
                }
                if ($save) {
                    $entry.Save = [ordered]@{ Variable = (Get-Setting $save 'Variable' $Path); Path = (Get-Setting $save 'Path' $Path); Secret = ((Get-Setting $save 'Secret' $Path -Type Bool) ?? $true) }
                    if (-not $entry.Save.Variable -or $entry.Save.Variable -notmatch '^[A-Za-z][A-Za-z0-9_]*$' -or $entry.Save.Variable -in $adminSessionBuiltIns) { throw "${where}: Request.Save.Variable is not a usable name." }
                    if (-not $entry.Save.Path) { throw "${where}: Request.Save.Path is required." }
                }
                $step.Request = $entry
            }
            'SetJson' {
                $set = Get-OptionalObject $raw 'SetJson' $adminSessionSetJsonFields $where
                $step.SetJson = [ordered]@{ Path = (Get-Setting $set 'Path' $Path); Key = (Get-Setting $set 'Key' $Path); Value = (Get-Setting $set 'Value' $Path) }
                foreach ($field in 'Path', 'Key', 'Value') { if (-not $step.SetJson[$field]) { throw "${where}: SetJson.$field is required." } }
            }
        }
        $steps += , $step
    }
    $config.Steps = $steps
    # Every {name} must be defined before the place that uses it: a built-in, a variable, or an earlier Save.
    foreach ($name in $config.Variables.Keys) { $null = $defined.Add($name) }
    $texts = @{
        BaseUrl = @($config.BaseUrl)
        Prepare = @($(if ($config.Prepare) { $config.Prepare.Command }))
        Open    = @($config.Open.Command + $config.Open.Verify.Url)
        Close   = @($config.Close.Command + $(if ($config.Close.Verify) { $config.Close.Verify.Url }))
    }
    foreach ($phase in $texts.Keys) {
        $allowed = $phase -eq 'BaseUrl' ? @('label') : ($phase -eq 'Prepare' ? @() : $defined)
        foreach ($name in $texts[$phase] | ForEach-Object { Get-Placeholder $_ }) {
            if ($name -notin $allowed) { throw "${Path}: $phase uses {$name}, which is not defined there." }
        }
    }
    foreach ($variable in $config.Variables.Values) {
        foreach ($text in @($variable.Value) + @($variable.Command)) {
            foreach ($name in Get-Placeholder $text) { if ($name -notin $adminSessionBuiltIns -and $name -notin $config.Variables.Keys) { throw "${Path}: a variable uses {$name}, which is not defined." } }
        }
    }
    foreach ($text in $config.Environment.Values) {
        foreach ($name in Get-Placeholder $text) { if ($name -notin $defined) { throw "${Path}: Environment uses {$name}, which is not defined." } }
    }
    $number = 0
    foreach ($step in $config.Steps) {
        $number++
        $used = switch ($step.Kind) {
            'Run' { $step.Command }
            'Request' { @($step.Request.Url) + @('Form', 'Json', 'Headers' | ForEach-Object { $step.Request[$_] } | Where-Object { $_ } | ForEach-Object { $_.Values }) }
            'SetJson' { @($step.SetJson.Path, $step.SetJson.Value) }
        }
        foreach ($name in $used | Where-Object { $_ } | ForEach-Object { Get-Placeholder $_ }) {
            if ($name -notin $defined) { throw "${Path}: Steps[$number] uses {$name}, which is not defined before it." }
        }
        if ($step.Kind -eq 'Request' -and $step.Request.Save) { $null = $defined.Add($step.Request.Save.Variable) }
    }
    [pscustomobject]$config
}

# The current value of a variable that comes from the User or process environment, else $null.
function Read-EnvironmentValue([string]$Name) {
    $value = [Environment]::GetEnvironmentVariable($Name, 'User')
    if (-not $value) { $value = [Environment]::GetEnvironmentVariable($Name, 'Process') }
    $value
}

# Where each variable would come from, checked without reading a secret out: a File must exist, an Env or File
# chain must have a source that can answer. Returns the problems, one string each.
function Test-AdminSessionInput($Config, [string]$Root, [bool]$CanPrompt) {
    foreach ($name in $Config.Variables.Keys) {
        $variable = $Config.Variables[$name]
        if ($variable.Command) {
            $problem = Test-CommandStart $variable.Command $Root $null
            if ($problem) { "Variables.$name.Command: $problem" }
            continue
        }
        $answers = ($null -ne $variable.Value) -or ($variable.Env -and (Read-EnvironmentValue $variable.Env)) -or
            ($variable.File -and (Test-Path -LiteralPath (Resolve-SettingPath $variable.File $Root) -PathType Leaf)) -or
            ($variable.Prompt -and $CanPrompt)
        if (-not $answers) {
            $tried = @(if ($variable.Env) { "the User environment variable $($variable.Env)" }; if ($variable.File) { "the file $($variable.File)" }; if ($variable.Prompt) { 'a prompt, which needs an interactive terminal' })
            "Variables.${name}: no value from $($tried -join ', or ')."
        }
    }
    foreach ($phase in 'Prepare', 'Open', 'Close' | Where-Object { $Config.$_ }) {
        $problem = Test-CommandStart $Config.$phase.Command $Root $Config.$phase.WorkingDirectory
        if ($problem) { "${phase}: $problem" }
    }
    $number = 0
    foreach ($step in $Config.Steps) {
        $number++
        if ($step.Kind -eq 'Run') { $problem = Test-CommandStart $step.Command $Root $step.WorkingDirectory; if ($problem) { "Steps[$number] '$($step.Name)': $problem" } }
        elseif ($step.WorkingDirectory) { "Steps[$number] '$($step.Name)': WorkingDirectory applies to Run only." }
        if ($step.Kind -eq 'SetJson' -and $step.SetJson.Path -notmatch '\{') {
            if (-not (Test-Path -LiteralPath (Resolve-SettingPath $step.SetJson.Path $Root) -PathType Leaf)) { "Steps[$number] '$($step.Name)': $($step.SetJson.Path) does not exist." }
        }
    }
}

# $null when the command can start: its folder exists, and its first word is a script that exists (a path is
# relative to the repository, not to WorkingDirectory) or a program on PATH.
# A word that holds a {placeholder} is only known at run time, so it is not checked here.
function Test-CommandStart([string[]]$Command, [string]$Root, [string]$WorkingDirectory) {
    $folder = $WorkingDirectory ? (Resolve-SettingPath $WorkingDirectory $Root) : $Root
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { return "the folder $folder does not exist." }
    $program = $Command[0]
    if ($program -match '\{') { return $null }
    if ($program -match '[\\/]' -or $program -match '\.ps1$') {
        if (-not (Test-Path -LiteralPath (Resolve-SettingPath $program $Root) -PathType Leaf)) { return "$program does not exist (looked from $Root)." }
    }
    elseif (-not (Get-Command $program -ErrorAction SilentlyContinue)) { return "$program is not a command on this machine." }
    $null
}

# Reads one variable's value: the first of Env, File, Value and Prompt that answers (a Value is the default, so a
# Prompt after it is never asked). Returns the string.
function Resolve-AdminSessionVariable([string]$Name, $Variable, [string]$Root, [Collections.IDictionary]$Values) {
    if ($Variable.Command) {
        $expanded = @($Variable.Command | ForEach-Object { Expand-Placeholder $_ $Values })
        $text = Invoke-CommandCapture $expanded $Root $Root
        if (-not $text) { throw "Variables.$Name.Command printed nothing." }
        return $text
    }
    if ($Variable.Env) { $value = Read-EnvironmentValue $Variable.Env; if ($value) { return $value } }
    if ($Variable.File) {
        $path = Resolve-SettingPath $Variable.File $Root
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $value = (Get-Content -LiteralPath $path -Raw).Trim()
            if ($value) { return $value }
        }
    }
    if ($null -ne $Variable.Value) { return Expand-Placeholder $Variable.Value $Values }
    if ($Variable.Prompt) {
        $value = Read-Host $Variable.Prompt -MaskInput
        if ($value) { return $value }
    }
    throw "Variables.$Name has no value."
}

# A script or program given as a path is resolved from the repository; anything else is looked up on PATH.
function Get-Program([string]$Program, [string]$Root) {
    ($Program -match '[\\/]' -or $Program -match '\.ps1$') ? (Resolve-SettingPath $Program $Root) : $Program
}

# Output of a command as one trimmed string, with its error output kept off the result. A failure names the exit code only.
function Invoke-CommandCapture([string[]]$Command, [string]$Folder, [string]$Root) {
    $global:LASTEXITCODE = 0
    $program = Get-Program $Command[0] $Root
    $arguments = @($Command | Select-Object -Skip 1)
    Push-Location -LiteralPath $Folder
    try { $lines = & $program @arguments 2>$null }
    finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { throw "$($Command[0]) exited with $LASTEXITCODE." }
    ([string]::Join("`n", @($lines | ForEach-Object { "$_" }))).Trim()
}

# A secret's value must not reach the screen even when a tool echoes it.
function Protect-Output([string]$Text, [string[]]$Secrets) {
    foreach ($secret in $Secrets | Where-Object { $_ -and $_.Length -ge 4 } | Sort-Object Length -Descending) { $Text = $Text.Replace($secret, '***') }
    $Text
}

# Runs a command, showing its output with the secrets masked, and throws when it exits non-zero.
function Invoke-CommandStep([string[]]$Command, [string]$Folder, [string]$Root, [string[]]$Secrets) {
    $global:LASTEXITCODE = 0
    $program = Get-Program $Command[0] $Root
    $arguments = @($Command | Select-Object -Skip 1)
    Push-Location -LiteralPath $Folder
    try {
        & $program @arguments 2>&1 | ForEach-Object { Write-Host (Protect-Output "$_" $Secrets) }
    }
    finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { throw "$($Command[0]) exited with $LASTEXITCODE." }
}

# The value at a path such as access_token, [0].id or realm.keys[2].kid in a parsed JSON response.
function Get-ResponseValue($Response, [string]$Path) {
    $current = $Response
    foreach ($token in [regex]::Matches($Path, '\[(\d+)\]|([^.\[\]]+)')) {
        if ($token.Groups[1].Success) {
            $items = @($current)
            $position = [int]$token.Groups[1].Value
            if ($position -ge $items.Count) { throw "the response has no item $position at $Path." }
            $current = $items[$position]
        }
        else {
            $property = $current.PSObject.Properties[$token.Groups[2].Value]
            if (-not $property) { throw "the response has no $($token.Groups[2].Value) at $Path." }
            $current = $property.Value
        }
    }
    if ($null -eq $current -or $current -is [Collections.IEnumerable] -and $current -isnot [string]) { throw "the response has no single value at $Path." }
    [string]$current
}

# Sends one request. The response body is never printed; only the one value Save names is kept.
function Invoke-RequestStep($Request, [Collections.IDictionary]$Values, [string[]]$Secrets) {
    $parameters = @{ Method = $Request.Method; Uri = (Expand-Placeholder $Request.Url $Values) }
    if ($Request.Headers) {
        $parameters.Headers = @{}
        foreach ($key in $Request.Headers.Keys) { $parameters.Headers[$key] = Expand-Placeholder $Request.Headers[$key] $Values }
    }
    if ($Request.Form) {
        $parameters.Body = @{}
        foreach ($key in $Request.Form.Keys) { $parameters.Body[$key] = Expand-Placeholder $Request.Form[$key] $Values }
    }
    if ($Request.Json) {
        $body = [ordered]@{}
        foreach ($key in $Request.Json.Keys) { $body[$key] = Expand-Placeholder $Request.Json[$key] $Values }
        $parameters.Body = $body | ConvertTo-Json -Compress
        $parameters.ContentType = 'application/json'
    }
    try { $response = Invoke-RestMethod @parameters }
    catch {
        # Only an answer has a Response. A connection, name or certificate failure has just its message.
        $reason = $_.Exception -is [Microsoft.PowerShell.Commands.HttpResponseException] ?
            " with HTTP $([int]$_.Exception.Response.StatusCode)." :
            ": $(Protect-Output (Get-FailureReason $_) $Secrets)"
        throw "$($Request.Method) $($Request.Url) failed$reason"
    }
    if (-not $Request.Save) { return $null }
    try { Get-ResponseValue $response $Request.Save.Path }
    catch { throw "$($Request.Method) $($Request.Url): $($_.Exception.Message)" }
}

# Sets one top-level key of a JSON file, keeping the others and their order, and writes it back whole.
function Set-JsonValue([string]$Path, [string]$Key, [string]$Value) {
    $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if ($data -isnot [pscustomobject]) { throw "$Path must hold a JSON object." }
    $data | Add-Member -NotePropertyName $Key -NotePropertyValue $Value -Force
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temporary, (ConvertTo-Json -InputObject $data -Depth 20) + [Environment]::NewLine)
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}

# A hostname nobody can guess: the prefix and 12 random lowercase letters and digits.
function New-SessionLabel([string]$Prefix) {
    $alphabet = [char[]]'abcdefghijklmnopqrstuvwxyz0123456789'
    $Prefix + -join (1..12 | ForEach-Object { $alphabet[[Security.Cryptography.RandomNumberGenerator]::GetInt32($alphabet.Length)] })
}

# Why a request got no answer: the message, and the cause under it when that says more.
function Get-FailureReason([Management.Automation.ErrorRecord]$Failure) {
    $message = $Failure.Exception.Message
    $cause = $Failure.Exception.GetBaseException().Message
    if (-not $message.Contains($cause)) { $message += " $cause" }
    $message
}

# The status the address answers with, a redirect included; throws when there is no answer. Not following a
# redirect is an error of its own to Invoke-WebRequest, which would hide the answer unless silenced.
function Get-AddressStatus([string]$Url, [string]$Method) {
    [int](Invoke-WebRequest -Uri $Url -Method $Method -TimeoutSec 15 -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction SilentlyContinue).StatusCode
}

# Waits until the new address answers below 400. The pause comes before every check, the first one too: a name
# looked up before it exists can be remembered as missing for minutes.
function Wait-AddressOpen([string]$Url, [int]$Attempts, [int]$DelaySeconds, [string[]]$Secrets) {
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        Start-Sleep -Seconds $DelaySeconds
        try {
            $status = Get-AddressStatus $Url 'Get'
            if ($status -lt 400) { return }
            $last = "HTTP $status"
        }
        catch { $last = Get-FailureReason $_ }
    }
    throw (Protect-Output "$Url did not answer after $Attempts checks. The last one gave: $last" $Secrets)
}

# $true when the address fails or answers 400 or above, which is what a closed session looks like.
function Test-AddressClosed([string]$Url) {
    try { (Get-AddressStatus $Url 'Head') -ge 400 }
    catch { $true }
}
