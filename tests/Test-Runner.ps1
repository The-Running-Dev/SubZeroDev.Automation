#requires -Version 7.6
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'internal/Scenario.ps1')
. (Join-Path $root 'internal/HyperV.ps1')
. (Join-Path $root 'internal/Unattend.ps1')
& (Join-Path $PSScriptRoot 'Test-SessionTransition.ps1')

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
try {
    foreach ($file in Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.ps1') {
        $parseErrors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$parseErrors)
        Assert (-not $parseErrors.Count) "Parse failure in $($file.Name): $parseErrors"
    }

    if ($IsWindows) {
        $guestPath = (Join-Path $root 'guest').Replace("'","''")
        $guestParse = {
            $ErrorActionPreference = 'Stop'
            foreach ($file in Get-ChildItem -LiteralPath $guestPath -Filter '*.ps1' -File) {
                $errors = $null
                $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors)
                if ($errors) { throw "Windows PowerShell 5.1 cannot parse $($file.Name): $($errors[0].Message)" }
            }
        }
        $command = '$guestPath = ' + "'$guestPath'" + [Environment]::NewLine + $guestParse.ToString()
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        & powershell.exe -NoProfile -OutputFormat Text -EncodedCommand $encoded
        Assert ($LASTEXITCODE -eq 0) 'Windows PowerShell 5.1 guest parsing failed.'

        # A click that raises a UAC prompt can come back as E_UNEXPECTED; any other Invoke failure must still stop the hook.
        $invokeCheck = {
            $ErrorActionPreference = 'Stop'
            Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
            . (Join-Path $guestPath 'Desktop.ps1')
            function New-FakeControl([bool]$Enabled, [int]$HResult) {
                $pattern = [pscustomobject]@{ HResult = $HResult; Count = 0 }
                $pattern | Add-Member ScriptMethod Invoke {
                    $this.Count++
                    if ($this.HResult) { throw [Runtime.InteropServices.COMException]::new('Invoke failed.', $this.HResult) }
                }
                $control = [pscustomobject]@{ Current = [pscustomobject]@{ IsEnabled = $Enabled }; Pattern = $pattern }
                $control | Add-Member ScriptMethod GetCurrentPattern { param($id) $this.Pattern }
                $control
            }
            $clean = New-FakeControl $true 0
            Invoke-AppControl $clean
            if ($clean.Pattern.Count -ne 1) { throw 'A working control was not invoked once.' }
            $unexpected = New-FakeControl $true (-2147418113)
            Invoke-AppControl $unexpected 3>$null
            if ($unexpected.Pattern.Count -ne 1) { throw 'An E_UNEXPECTED click was not attempted once.' }
            $denied = $false
            try { Invoke-AppControl (New-FakeControl $true (-2147024891)) } catch { $denied = $true }
            if (-not $denied) { throw 'An access-denied Invoke was swallowed.' }
            $disabled = $false
            try { Invoke-AppControl (New-FakeControl $false 0) } catch { $disabled = $_.Exception.Message -eq 'The selected control is disabled.' }
            if (-not $disabled) { throw 'A disabled control was invoked.' }
            # A screenshot taken while Windows switches back from a UAC prompt fails with an invalid handle.
            function Copy-DesktopImage([string]$Path) {
                $script:copies++
                if ($script:copies -le $script:failures) {
                    $inner = [ComponentModel.Win32Exception]::new($script:copyError)
                    throw [Management.Automation.MethodInvocationException]::new('Exception calling "CopyFromScreen" with "5" argument(s)', $inner)
                }
            }
            $script:copies = 0; $script:failures = 2; $script:copyError = 6
            Save-DesktopScreenshot 'shot.png'
            if ($script:copies -ne 3) { throw "A screenshot during a desktop switch was not retried: $script:copies copies." }
            $script:copies = 0; $script:failures = 99
            $gaveUp = try { Save-DesktopScreenshot 'shot.png' 1; '' } catch { $_.Exception.Message }
            if ($gaveUp -notlike 'The desktop could not be captured for 1 seconds*') { throw "A desktop that never returned was misreported: $gaveUp" }
            $script:copies = 0; $script:copyError = 5
            $other = try { Save-DesktopScreenshot 'shot.png'; '' } catch { $_.Exception.InnerException.NativeErrorCode }
            if ($script:copies -ne 1 -or $other -ne 5) { throw 'A screenshot failure other than an invalid handle was retried or hidden.' }
        }
        $command = '$guestPath = ' + "'$guestPath'" + [Environment]::NewLine + $invokeCheck.ToString()
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        & powershell.exe -NoProfile -OutputFormat Text -EncodedCommand $encoded
        Assert ($LASTEXITCODE -eq 0) 'Invoke-AppControl or Save-DesktopScreenshot handled a failure incorrectly.'
    }

    # The prompt check refuses any consent.exe outside System32, but a prompt that is still starting has no path yet.
    & {
        function Invoke-Command { param($Session, $ArgumentList, $ScriptBlock) & $ScriptBlock @ArgumentList }
        function Get-ScheduledTask { [pscustomobject]@{ State = 'Running' } }
        function Get-ScheduledTaskInfo { [pscustomobject]@{ LastTaskResult = 267009 } }
        function Start-Sleep {}
        function Get-CimInstance {
            param($ClassName, $Filter)
            if ($Filter -like 'ProcessId=*') { $script:lookups++; if ($script:lookups -ge $script:readableAfter) { $script:later | Where-Object { $_ } } else { $script:first } } else { $script:first }
        }
        $created = [datetime]::new(2026, 12, 12, 6, 31, 3, [DateTimeKind]::Utc)
        $consent = "$env:SystemRoot\System32\consent.exe"
        function New-Consent([string]$Path) { [pscustomobject]@{ ProcessId = 4856; ExecutablePath = $Path; CreationDate = $created } }
        $cases = @(
            @{ Name = 'starting'; First = New-Consent $null; Later = New-Consent $consent; After = 2; Prompts = 1; Fault = $null }
            @{ Name = 'closed'; First = New-Consent $null; Later = $null; After = 1; Prompts = 0; Fault = $null }
            @{ Name = 'unreadable'; First = New-Consent $null; Later = New-Consent $null; After = 1; Prompts = 0; Fault = '*could not be verified*' }
            @{ Name = 'elsewhere'; First = New-Consent 'C:\Temp\consent.exe'; Later = $null; After = 1; Prompts = 0; Fault = '*could not be verified*' }
        )
        foreach ($case in $cases) {
            $script:first = $case.First; $script:later = $case.Later; $script:readableAfter = $case.After; $script:lookups = 0
            $state = $null
            $fault = try { $state = Get-GuestStepState 's' 'task' 1 'C:\out'; $null } catch { $_.Exception.Message }
            if ($case.Fault) { Assert ("$fault" -like $case.Fault) "The $($case.Name) prompt process was not refused: $fault" }
            else { Assert (-not $fault -and $state.Prompts.Count -eq $case.Prompts) "The $($case.Name) prompt process was misread: $fault" }
        }
    }

    if ($IsWindows) {
        # Steps must not wait on Windows Terminal registering after a sign-in: each task account gets the classic console host.
        & {
            function Invoke-Command { param($Session, $ArgumentList, $ScriptBlock) & $ScriptBlock @ArgumentList }
            function New-ScheduledTaskAction {}
            function New-ScheduledTaskPrincipal {}
            function New-ScheduledTaskSettingsSet {}
            function Register-ScheduledTask { $script:registered = $true }
            function Start-ScheduledTask {}
            function Test-Path { param($LiteralPath) $LiteralPath -like "*\$script:signedIn" }
            function Get-CimInstance { param($ClassName, $Filter) if ($script:profiles) { [pscustomobject]@{ LocalPath = 'C:\Users\Other' } } }
            function reg.exe {
                $script:reg.Add($args -join ' ')
                $global:LASTEXITCODE = if ($args[0] -eq $script:failVerb) { 1 } else { 0 }
            }
            $signedInSid = 'S-1-5-21-1-2-3-500'
            $otherSid = 'S-1-5-21-1-2-3-1001'
            function Get-LocalUser { param($Name) [pscustomobject]@{ SID = [pscustomobject]@{ Value = if ($Name -eq 'Administrator') { $signedInSid } else { $otherSid } } } }
            $conhost = '{B23D10C0-E52E-411E-9D5B-C09FDF709C7D}'
            $cases = @(
                @{ Name = 'both'; Profiles = $true; Fail = $null; Fault = $null; Calls = @(
                    "add HKU\$signedInSid\Console\%%Startup /v DelegationConsole /t REG_SZ /d $conhost /f"
                    "add HKU\$signedInSid\Console\%%Startup /v DelegationTerminal /t REG_SZ /d $conhost /f"
                    "load HKU\SZA-$otherSid C:\Users\Other\NTUSER.DAT"
                    "add HKU\SZA-$otherSid\Console\%%Startup /v DelegationConsole /t REG_SZ /d $conhost /f"
                    "add HKU\SZA-$otherSid\Console\%%Startup /v DelegationTerminal /t REG_SZ /d $conhost /f"
                    "unload HKU\SZA-$otherSid") }
                @{ Name = 'no profile'; Profiles = $false; Fail = $null; Fault = $null; Calls = @(
                    "add HKU\$signedInSid\Console\%%Startup /v DelegationConsole /t REG_SZ /d $conhost /f"
                    "add HKU\$signedInSid\Console\%%Startup /v DelegationTerminal /t REG_SZ /d $conhost /f") }
                @{ Name = 'add fails'; Profiles = $true; Fail = 'add'; Fault = '*console host of Administrator could not be set*'; Calls = @(
                    "add HKU\$signedInSid\Console\%%Startup /v DelegationConsole /t REG_SZ /d $conhost /f") }
                @{ Name = 'unload fails'; Profiles = $true; Fail = 'unload'; Fault = '*registry of Guest could not be unloaded*'; Calls = $null }
            )
            foreach ($case in $cases) {
                $script:reg = [Collections.Generic.List[string]]::new()
                $script:signedIn = $signedInSid; $script:profiles = $case.Profiles; $script:failVerb = $case.Fail; $script:registered = $false
                $fault = try { Start-GuestTask 's' 'task' 'Administrator' 'Limited' 'exit 0' 60 @('Guest'); $null } catch { $_.Exception.Message }
                if ($case.Fault) { Assert ("$fault" -like $case.Fault -and -not $script:registered) "The $($case.Name) console host case was not refused: $fault" }
                else { Assert (-not $fault -and $script:registered) "The $($case.Name) console host case failed: $fault" }
                if ($case.Calls) { Assert (($script:reg -join '|') -eq ($case.Calls -join '|')) "The $($case.Name) console host case ran: $($script:reg -join '|')" }
            }
        }
    }

    $entryPoint = Join-Path $root 'Invoke-VmScenario.ps1'
    $valid = & $entryPoint -ScenarioPath (Join-Path $root 'examples/smoke.psd1') -ValidateOnly
    Assert ($valid.StepIds.Count -eq 2) 'The public validation command did not return both smoke steps.'

    $jsonPath = Join-Path $scratch 'windows-vm.json'
    Copy-Item -LiteralPath (Join-Path $root 'examples/smoke.ps1') -Destination $scratch
    $example = Get-Content -LiteralPath (Join-Path $root 'examples/windows-vm.json') -Raw | ConvertFrom-Json -AsHashtable
    $example.Steps[0].TimeoutSeconds = 120
    $example.Steps[0].PromptWaitSeconds = 5
    $example.Steps[0].ExpectedExitCodes = @(0,1603)
    $example | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
    Push-Location $scratch
    try { $fromDefault = & $entryPoint -ValidateOnly }
    finally { Pop-Location }
    $fromJson = Read-Scenario $jsonPath
    Assert (($fromDefault.StepIds -join ',') -eq ($valid.StepIds -join ',')) 'The runner did not discover the app JSON from the working directory.'
    Assert ($fromJson.Variables['ScreenshotName'] -eq 'desktop.png') 'App variables were not loaded.'
    Assert ($fromJson.Steps[0].TimeoutSeconds -eq 120 -and $fromJson.Steps[0].PromptWaitSeconds -eq 5) 'JSON timeout values were not accepted.'
    Assert (($fromJson.Steps[0].ExpectedExitCodes -join ',') -eq '0,1603') 'JSON native exit codes were not accepted.'
    $negative = Read-Scenario (Join-Path $root 'examples/expected-failure.json')
    Assert ($negative.Steps[0].Assertions.Count -eq 1) 'The negative control has no state assertion.'
    $fixtureAdmin = [pscredential]::new('TestAdmin',(ConvertTo-SecureString 'Fixture&<password>' -AsPlainText -Force))
    $fixtureStandard = [pscredential]::new('TestUser',(ConvertTo-SecureString 'Fixture-password' -AsPlainText -Force))
    [xml]$answer = New-FixtureAnswerFile 'TestFixture' $fixtureAdmin $fixtureStandard
    $entries = $answer.SelectNodes("//*[local-name()='LocalAccount']")
    Assert ($entries.Count -eq 2) 'The Windows answer file needs two local accounts.'
    Assert ($entries[0].Group -eq 'Administrators' -and $entries[1].Group -eq 'Users') 'The fixture account groups were not set correctly.'
    Assert ($entries[0].Password.Value -eq 'Fixture&<password>') 'Answer file XML did not preserve the escaped password.'

    $pixels = [byte[]]::new(4 * 2 * 3)
    Assert ((Get-ThumbnailPixelOffset $pixels 4 3) -eq 0) 'A bare thumbnail pixel buffer was not accepted.'
    $prefixed = [byte[]](@(0, 0, 0, 28) + $pixels)
    Assert ((Get-ThumbnailPixelOffset $prefixed 4 3) -eq 4) 'The thumbnail length prefix was not skipped.'
    foreach ($bad in @([byte[]](@(0, 0, 0, 27) + $pixels), [byte[]]$pixels[0..22], [byte[]](@(0, 0, 0, 30, 0, 0) + $pixels))) {
        $fault = try { Get-ThumbnailPixelOffset $bad 4 3; $null } catch { $_.Exception.Message }
        Assert ("$fault" -like 'Hyper-V returned an invalid screenshot*') "A $($bad.Length)-byte thumbnail was accepted."
    }

    . (Join-Path $root 'guest/StateAssertions.ps1')
    $marker = Join-Path $scratch 'state-marker.txt'
    Set-Content -LiteralPath $marker -Value 'test'
    $present = Measure-GuestAssertion ([pscustomobject]@{ Type = 'File'; Path = $marker; State = 'Present' }) 0
    $absent = Measure-GuestAssertion ([pscustomobject]@{ Type = 'File'; Path = "$marker.missing"; State = 'Present' }) 0
    Assert ($present.Passed -and -not $absent.Passed -and $absent.Actual -eq 'Absent') 'File assertion verdicts did not distinguish present and absent files.'

    # ApplyUpdate takes a Velopack full package whose version matches ExpectedVersion, with absolute guest paths.
    function New-TestNupkg([string]$Path, [string]$Id, [string]$Version) {
        $zip = [IO.Compression.ZipFile]::Open($Path, 'Create')
        try {
            $writer = [IO.StreamWriter]::new($zip.CreateEntry("$Id.nuspec").Open())
            try { $writer.Write("<?xml version=`"1.0`"?><package xmlns=`"http://schemas.microsoft.com/packaging/2010/07/nuspec.xsd`"><metadata><id>$Id</id><version>$Version</version></metadata></package>") }
            finally { $writer.Dispose() }
        } finally { $zip.Dispose() }
    }
    $updateDirectory = New-Item -ItemType Directory -Path (Join-Path $scratch 'apply-update')
    New-TestNupkg (Join-Path $updateDirectory.FullName 'next.nupkg') 'Test.App' '1.2.0-preview.1'
    Set-Content -LiteralPath (Join-Path $updateDirectory.FullName 'setup.exe') -Value 'not a real installer'
    $updatePath = Join-Path $updateDirectory.FullName 'update.json'
    function Write-UpdateScenario([hashtable]$Change, [string[]]$Remove = @()) {
        $update = [ordered]@{
            Id = 'update'; Account = 'Standard'; Action = 'ApplyUpdate'; Package = 'Next'
            InstallRoot = '%LOCALAPPDATA%\Test.App'; ExpectedVersion = '1.2.0-preview.1'
            PreservedFiles = @('%APPDATA%\Test.App\settings.json', 'C:\Data\journey.json')
        }
        foreach ($key in $Change.Keys) { $update[$key] = $Change[$key] }
        foreach ($key in $Remove) { $update.Remove($key) }
        [ordered]@{ SchemaVersion = 1; Name = 'update'; Packages = @{ Next = 'next.nupkg'; Setup = 'setup.exe' }; Steps = @($update) } |
            ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $updatePath
    }
    Write-UpdateScenario @{}
    $applied = (Read-Scenario $updatePath).Steps[0]
    Assert ($applied.Package -eq 'Next\next.nupkg' -and $applied.InstallRoot -eq '%LOCALAPPDATA%\Test.App' -and
        $applied.ExpectedVersion -eq '1.2.0-preview.1' -and $applied.PreservedFiles.Count -eq 2) 'A valid ApplyUpdate step was not loaded.'
    $updateCases = @(
        @{ Change = @{ ExpectedVersion = '1.2.0' }; Fault = '*expects 1.2.0, but its package holds 1.2.0-preview.1*' }
        @{ Change = @{ ExpectedVersion = 'v1.2' }; Fault = '*must be a semantic version*' }
        @{ Change = @{ Arguments = '--silent' }; Fault = '*cannot pass Arguments*' }
        @{ Change = @{ InstallRoot = 'Test.App' }; Fault = '*InstallRoot in*absolute guest path*' }
        @{ Change = @{ InstallRoot = 'C:\Test"App' }; Fault = '*InstallRoot in*absolute guest path*' }
        @{ Change = @{ PreservedFiles = @('settings.json') }; Fault = '*PreservedFiles in*absolute guest paths*' }
        @{ Change = @{ Package = 'Setup' }; Fault = '*requires a .nupkg input*' }
        @{ Change = @{}; Remove = @('Package'); Fault = '*Missing or unknown package*' }
        @{ Change = @{}; Remove = @('ExpectedVersion'); Fault = '*must be a semantic version*' }
        @{ Change = @{ Action = 'RunPackage'; Package = 'Setup' }; Fault = '*require an ApplyUpdate step*' }
    )
    foreach ($case in $updateCases) {
        Write-UpdateScenario $case.Change @($case['Remove'] ?? @())
        $fault = try { Read-Scenario $updatePath; $null } catch { $_.Exception.Message }
        Assert ("$fault" -like $case.Fault) "An invalid ApplyUpdate step was misreported: $fault"
    }

    if ($IsWindows) {
        # The guest half runs in Windows PowerShell 5.1 against a fake install, with Update.exe replaced by a stub.
        $applyRoot = (Join-Path $scratch 'apply-guest').Replace("'","''")
        $applyCheck = {
            $ErrorActionPreference = 'Stop'
            Set-StrictMode -Version Latest
            Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
            . (Join-Path $guestPath 'Velopack.ps1')
            function Write-Version([string]$Root, [string]$Version) {
                Set-Content -LiteralPath "$Root\current\sq.version" -Value "<?xml version=`"1.0`"?><package><metadata><id>Test.App</id><version>$Version</version></metadata></package>"
            }
            function New-Package([string]$Path, [string]$Id, [string]$Version) {
                $zip = [IO.Compression.ZipFile]::Open($Path, 'Create')
                try {
                    $writer = [IO.StreamWriter]::new($zip.CreateEntry("$Id.nuspec").Open())
                    try { $writer.Write("<?xml version=`"1.0`"?><package><metadata><id>$Id</id><version>$Version</version></metadata></package>") }
                    finally { $writer.Dispose() }
                } finally { $zip.Dispose() }
            }
            function Invoke-VelopackApply([string]$InstallRoot, [string]$Package, [string]$LogPath) {
                $script:applies++
                if ($script:mode -ne 'stale') { Write-Version $InstallRoot '1.1.0' }
                if ($script:mode -eq 'changed') { Set-Content -LiteralPath $script:settings -Value 'reset' }
                if ($script:mode -eq 'failed') { return 3 }
                0
            }
            $cases = @(
                @{ Mode = 'passed'; Id = 'Test.App'; Fault = $null; Failure = $null; Applies = 1 }
                @{ Mode = 'changed'; Id = 'Test.App'; Fault = $null; Failure = "Preserved file*settings.json' changed*"; Applies = 1 }
                @{ Mode = 'stale'; Id = 'Test.App'; Fault = $null; Failure = "Expected version 1.1.0 after the update, found '1.0.0'."; Applies = 1 }
                @{ Mode = 'failed'; Id = 'Test.App'; Fault = $null; Failure = $null; Applies = 1; Exit = 3 }
                @{ Mode = 'other'; Id = 'Other.App'; Fault = "*Package id 'Other.App' does not match the installed id 'Test.App'*"; Applies = 0 }
                @{ Mode = 'missing'; Id = 'Test.App'; Fault = "*settings.json' is missing before the update*"; Applies = 0 }
                @{ Mode = 'current'; Id = 'Test.App'; Fault = '*Version 1.1.0 is already installed*'; Applies = 0 }
            )
            foreach ($case in $cases) {
                $root = Join-Path $applyRoot $case.Mode
                $null = New-Item -ItemType Directory -Path "$root\install\current" -Force
                Write-Version "$root\install" $(if ($case.Mode -eq 'current') { '1.1.0' } else { '1.0.0' })
                New-Package "$root\next.nupkg" $case.Id '1.1.0'
                $script:settings = "$root\settings.json"
                if ($case.Mode -ne 'missing') { Set-Content -LiteralPath $script:settings -Value 'kept' }
                $script:mode = $case.Mode; $script:applies = 0
                $env:SZA_APPLY_CHECK = $root
                $step = [pscustomobject]@{ InstallRoot = '%SZA_APPLY_CHECK%\install'; ExpectedVersion = '1.1.0'; PreservedFiles = @('%SZA_APPLY_CHECK%\settings.json', $null) }
                $observations = [ordered]@{}
                $exit = $null
                $fault = try { $exit = Invoke-ApplyUpdate $step "$root\next.nupkg" "$root\velopack.log" $observations; $null } catch { $_.Exception.Message }
                if ($script:applies -ne $case.Applies) { throw "The $($case.Mode) update ran Update.exe $script:applies times." }
                if ($case.Fault) {
                    if ("$fault" -notlike $case.Fault) { throw "The $($case.Mode) update was not refused: $fault" }
                    continue
                }
                if ($fault) { throw "The $($case.Mode) update failed: $fault" }
                $expectedExit = if ($case.ContainsKey('Exit')) { $case.Exit } else { 0 }
                if ($exit -ne $expectedExit -or $observations.Before -ne '1.0.0' -or $observations.Package -ne '1.1.0' -or $observations.Preserved.Count -ne 1) {
                    throw "The $($case.Mode) update observations were wrong: exit $exit, $($observations | ConvertTo-Json -Compress -Depth 5)"
                }
                if ($case.Mode -eq 'failed') { continue }
                $failure = Get-ApplyUpdateFailure $step $observations
                if ($case.Failure) {
                    if ("$failure" -notlike $case.Failure) { throw "The $($case.Mode) update was misjudged: $failure" }
                } elseif ($failure -or $observations.After -ne '1.1.0') { throw "The $($case.Mode) update did not pass: $failure" }
            }
        }
        $command = '$guestPath = ' + "'$guestPath'; " + '$applyRoot = ' + "'$applyRoot'" + [Environment]::NewLine + $applyCheck.ToString()
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        & powershell.exe -NoProfile -OutputFormat Text -EncodedCommand $encoded
        Assert ($LASTEXITCODE -eq 0) 'The guest ApplyUpdate checks failed in Windows PowerShell 5.1.'
    }

    $badPath = Join-Path $scratch 'invalid.psd1'
    "@{ SchemaVersion = 1; Name = 'test'; Steps = @(@{ Id = 'x'; Account = 'Standard'; Integrity = 'Elevated'; Action = 'Script' }) }" |
        Set-Content -LiteralPath $badPath
    $fault = try { Read-Scenario $badPath; $null } catch { $_.Exception.Message }
    Assert ("$fault" -like '*Credential as its first prompt answer*') 'An elevated standard step without a credentials prompt was accepted.'

    Assert (-not $fromJson.Steps[0].FreshSignIn -and $fromJson.Steps[0].ShellProcess -eq 'explorer.exe') 'Sign-in defaults were not applied.'
    & {
        # Execute the real guest registration block, stopping before any restart.
        function Invoke-Command {
            param($Session,$ArgumentList,$ScriptBlock)
            if ($ArgumentList) { & $ScriptBlock @ArgumentList } else { 'old-boot' }
        }
        function Get-ItemProperty { param($Path) [pscustomobject]$script:shiftRegistry }
        function Get-Item {
            param($Path)
            $key=[pscustomobject]@{}
            $key | Add-Member ScriptMethod GetValue {
                param($Name,$Default,$Options)
                Assert ($Options -eq [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) 'Expandable registry backup did not request raw text.'
                '%SystemRoot%\original-shift'
            }
            $key | Add-Member ScriptMethod GetValueKind { param($Name) [Microsoft.Win32.RegistryValueKind]::ExpandString }
            $key
        }
        function Set-ItemProperty { param($Path,$Name,$Value,$Type) $script:shiftRegistry[$Name]=$Value }
        function shutdown.exe { throw 'mock: stop before reboot' }
        $script:shiftRegistry=@{ IgnoreShiftOverride='expanded-provider-value' }
        $credential=[pscredential]::new('fixture', (ConvertTo-SecureString 'mock-only' -AsPlainText -Force))
        $fault=try { Switch-GuestDesktopCore 'mock-session' ([guid]::Empty) $credential $credential 'mock-sid' 'explorer.exe' $true 'mock-keyboard'; $null } catch { $_.Exception.Message }
        Assert ($fault -eq 'mock: stop before reboot') "Guest registration did not reach the mocked restart: $fault"
        $saved=[Management.Automation.PSSerializer]::Deserialize($script:shiftRegistry.AutomationShiftOverrideBackup)
        Assert ($saved.Exists -and $saved.Kind -eq 'ExpandString' -and $saved.Value -ceq '%SystemRoot%\original-shift') 'Raw expandable Shift override was not backed up exactly.'
    }
    & {
        function Invoke-Command { param($Session,$ScriptBlock) & $ScriptBlock }
        function Get-ItemProperty { param($Path) [pscustomobject]$script:shiftRegistry }
        function Set-ItemProperty { param($Path,$Name,$Value) $script:shiftRegistry[$Name]=$Value }
        function Remove-ItemProperty { param($Path,$Name,$ErrorAction) $script:shiftRegistry.Remove($Name) }
        function New-ItemProperty { param($Path,$Name,$Value,$PropertyType,[switch]$Force) $script:shiftRegistry[$Name]=$Value; $script:restoredKind=$PropertyType }
        foreach ($saved in @(@{ Exists=$true; Value=17; Kind='DWord' }, @{ Exists=$true; Value='%SystemRoot%\original-shift'; Kind='ExpandString' }, @{ Exists=$false; Value=$null; Kind='String' })) {
            $script:shiftRegistry=@{ AutomationShiftOverrideBackup=[Management.Automation.PSSerializer]::Serialize($saved); IgnoreShiftOverride='1'; AutomationOwnsAutoLogon=1; AutoAdminLogon='1'; DefaultPassword='mock-only' }
            Clear-GuestAutoLogon 'mock-session'
            Assert (-not $script:shiftRegistry.ContainsKey('AutomationShiftOverrideBackup') -and -not $script:shiftRegistry.ContainsKey('DefaultPassword') -and $script:shiftRegistry.AutoAdminLogon -eq '0') 'Temporary sign-in state survived cleanup.'
            if ($saved.Exists) { Assert ($script:shiftRegistry.IgnoreShiftOverride -ceq $saved.Value -and $script:restoredKind -eq $saved.Kind) 'Original Shift override raw value/type was not restored.' }
            else { Assert (-not $script:shiftRegistry.ContainsKey('IgnoreShiftOverride')) 'Originally absent Shift override was not removed.' }
        }
    }
    $example.Steps[0].FreshSignIn = $true
    $example.Steps[0].ShellProcess = 'My.Shell.exe'
    $example | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
    $custom = Read-Scenario $jsonPath
    Assert ($custom.Steps[0].FreshSignIn -and $custom.Steps[0].ShellProcess -eq 'My.Shell.exe') 'Sign-in options were not loaded.'
    Assert (-not $custom.Steps[0].HoldShiftAtSignIn) 'Shift was not opt-in.'
    $example.Steps[0].HoldShiftAtSignIn = $true
    $example.Steps[0].ShellProcess = 'explorer.exe'
    $example | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
    Assert ((Read-Scenario $jsonPath).Steps[0].HoldShiftAtSignIn) 'Held Shift was not loaded.'
    foreach ($case in @(@{ FreshSignIn=$false; ShellProcess='explorer.exe'; HoldShiftAtSignIn=$true }, @{ FreshSignIn=$true; ShellProcess='Other.exe'; HoldShiftAtSignIn=$true }, @{ FreshSignIn=$true; ShellProcess='explorer.exe'; HoldShiftAtSignIn='yes' })) {
        foreach ($field in $case.Keys) { $example.Steps[0][$field]=$case[$field] }
        $example | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
        $fault = try { Read-Scenario $jsonPath; $null } catch { $_.Exception.Message }
        Assert ("$fault" -like '*HoldShiftAtSignIn in*') 'An unsafe or malformed held-Shift scenario was accepted.'
    }
    $example.Steps[0].Remove('HoldShiftAtSignIn')
    $example.Steps[0].FreshSignIn = $true
    $example.Steps[0].ShellProcess = 'explorer.exe'
    foreach ($transition in 'SignOut','Restart','Shutdown','Bogus',42) {
        $example.Steps[0].SessionEnd = $transition
        $example | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
        $loaded=$null
        $fault=try { $loaded=Read-Scenario $jsonPath; $null } catch { $_.Exception.Message }
        if ($transition -in 'SignOut','Restart','Shutdown') {
            Assert (-not $fault -and $loaded.Steps[0].SessionEnd -eq $transition) 'Session transition was not loaded.'
        } else { Assert ("$fault" -like '*SessionEnd in*') 'Invalid session transition was accepted.' }
    }
    $example.Steps[0].Remove('SessionEnd')
    foreach ($case in @(@{Integrity='Elevated';Action='Script'}, @{Integrity='Limited';Action='UninstallMsi'})) {
        $example.Steps[0].SessionEnd='SignOut'
        $example.Steps[0].Integrity=$case.Integrity
        $example.Steps[0].Action=$case.Action
        $example.Steps[0].ProductCode='{11111111-1111-1111-1111-111111111111}'
        $example | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
        $fault=try { Read-Scenario $jsonPath; $null } catch { $_.Exception.Message }
        Assert ("$fault" -like '*SessionEnd in*') 'An unsafe session transition combination was accepted.'
    }
    $example.Steps[0].Remove('SessionEnd')
    $example.Steps[0].Integrity='Limited'
    $example.Steps[0].Action='Script'
    $example.Steps[0].Remove('ProductCode')
    foreach ($case in @{ FreshSignIn = 'yes' }, @{ ShellProcess = "a.exe' OR Name LIKE '%" }) {
        $example.Steps[0].FreshSignIn = $case['FreshSignIn'] ?? $true
        $example.Steps[0].ShellProcess = $case['ShellProcess'] ?? 'My.Shell.exe'
        $example | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
        $fault = try { Read-Scenario $jsonPath; $null } catch { $_.Exception.Message }
        Assert ("$fault" -like "*$($case.Keys) in*") "An invalid $($case.Keys) was accepted."
    }

    & {
        # Execute the real guest accessibility block. Repeated Hyper-V key
        # edges must not open Sticky Keys or change the user's saved setting.
        function Invoke-Command { param($Session,[object[]]$ArgumentList,$ScriptBlock) & $ScriptBlock @ArgumentList }
        function Test-Path { param($LiteralPath) $true }
        function Get-ItemProperty { param($Path) [pscustomobject]$script:accessRegistry[$Path] }
        function Get-Item {
            param($Path)
            $key=[pscustomobject]@{ Path=$Path }
            $key | Add-Member ScriptMethod GetValue { param($Name,$Default,$Options) $script:accessRegistry[$this.Path][$Name] }
            $key | Add-Member ScriptMethod GetValueKind { param($Name) [Microsoft.Win32.RegistryValueKind]$script:accessKind }
            $key
        }
        function Set-ItemProperty { param($Path,$Name,$Value,$Type) $script:accessRegistry[$Path][$Name]=$Value }
        function New-ItemProperty { param($Path,$Name,$Value,$PropertyType,[switch]$Force) $script:accessRegistry[$Path][$Name]=$Value; $script:accessRestoredKind=$PropertyType }
        function Remove-ItemProperty { param($Path,$Name,$ErrorAction) $script:accessRegistry[$Path].Remove($Name) }
        $winlogon='HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        $access='Registry::HKEY_USERS\S-1-5-21-1\Control Panel\Accessibility\StickyKeys'
        foreach ($case in @(@{ Exists=$true; Value='510'; Kind='String' }, @{ Exists=$true; Value=510; Kind='DWord' }, @{ Exists=$false; Value=$null; Kind='String' })) {
            $script:accessRegistry=@{ $winlogon=@{}; $access=@{} }; $script:accessKind=$case.Kind
            if ($case.Exists) { $script:accessRegistry[$access].Flags=$case.Value }
            Set-GuestShiftAccessibility 'mock' 'S-1-5-21-1'
            Assert ([int]$script:accessRegistry[$access].Flags -eq (510 -band (-bnot 12))) 'Sticky Keys hotkey/confirmation remained enabled.'
            Set-GuestShiftAccessibility 'mock' 'S-1-5-21-1'
            Clear-GuestAutoLogon 'mock'
            if ($case.Exists) { Assert ($script:accessRegistry[$access].Flags -ceq $case.Value -and $script:accessRestoredKind -eq $case.Kind) 'Accessibility value/type was not restored exactly.' }
            else { Assert (-not $script:accessRegistry[$access].ContainsKey('Flags')) 'Originally absent accessibility setting survived cleanup.' }
            Assert (-not $script:accessRegistry[$winlogon].ContainsKey('AutomationStickyKeysBackup')) 'Accessibility backup survived successful restoration.'
        }
        $script:accessRegistry=@{ $winlogon=@{}; $access=@{Flags='511'} }
        Set-GuestShiftAccessibility 'mock' 'S-1-5-21-1'
        Assert ($script:accessRegistry[$access].Flags -ceq '511' -and -not $script:accessRegistry[$winlogon].Count) 'An enabled accessibility feature was changed.'
    }
    & {
        $script:shiftEvents=[Collections.Generic.List[string]]::new()
        function Set-GuestShiftAccessibility { param($Session,$Sid) }
        function Start-GuestShiftRefresh { param($Id) 'fixture-worker' }
        function Stop-GuestShiftRefresh {
            param($Worker)
            Assert ($Worker -eq 'fixture-worker') 'Wrong Shift worker stopped.'
            if ($script:shiftCase -in 'worker-failed','all-failed') { throw 'refresh failed' }
        }
        function Get-VirtualComputer { param($Id) 'fixture-vm' }
        function Get-CimAssociatedInstance { param($InputObject,$ResultClassName) 'fixture-keyboard' }
        function Invoke-VirtualMethod {
            param($Target,$Method,$Arguments)
            Assert ($Target -eq 'fixture-keyboard' -and $Arguments.keyCode -eq 0xA0) 'Input escaped the fixture keyboard or used the wrong key.'
            $script:shiftEvents.Add($Method)
            if ($Method -eq 'IsKeyPressed') { return [pscustomobject]@{ keyState=$script:shiftDown } }
            if ($Method -eq 'PressKey') { $script:shiftDown=$true }
            if ($Method -eq 'PressKey' -and $script:shiftCase -eq 'press-failed') { throw 'press failed after guest acceptance' }
            if ($Method -eq 'ReleaseKey' -and $script:shiftCase -in 'both-failed','all-failed') { throw 'release failed' }
            if ($Method -eq 'ReleaseKey') { $script:shiftDown=$false }
        }
        function Switch-GuestDesktopCore {
            param($Session,$Id,$Admin,$User,$Sid,$ShellProcess,$HoldShift,$Keyboard)
            $script:shiftEvents.Add('Core')
            if ($script:shiftCase -in 'core-failed','both-failed','all-failed') { throw 'fresh sign-in failed' }
            'new-session'
        }
        $credential=[pscredential]::new('fixture',(ConvertTo-SecureString 'mock-only' -AsPlainText -Force))
        foreach ($case in 'success','core-failed','press-failed','both-failed','worker-failed','all-failed') {
            $script:shiftCase=$case; $script:shiftEvents.Clear()
            $script:shiftDown=$false
            $fault=$null
            try { $value=Switch-GuestDesktop 'old' ([guid]::Empty) $credential $credential 'sid' 'explorer.exe' $true } catch { $fault=$_.Exception.Message }
            Assert ($script:shiftEvents[0] -eq 'IsKeyPressed' -and $script:shiftEvents[-1] -eq 'ReleaseKey') "Shift was not released after $case."
            Assert (($case -eq 'success' -and $value -eq 'new-session' -and -not $fault) -or ($case -ne 'success' -and $fault)) 'Held-Shift handoff changed the result.'
            if ($case -eq 'both-failed') { Assert ($fault -like 'fresh sign-in failed*release failed*') 'Cleanup hid the original failure.' }
            if ($case -eq 'worker-failed') { Assert ($fault -like '*refresh failed*') 'A failed refresh worker was accepted.' }
            if ($case -eq 'all-failed') { Assert ($fault -like 'fresh sign-in failed*refresh failed*release failed*') 'Worker cleanup hid the original failure or skipped key release.' }
        }
        $script:shiftCase='success'; $script:shiftEvents.Clear(); $script:shiftDown=$true
        $null=Set-GuestShiftState ([guid]::Empty) $true
        Assert (($script:shiftEvents -join ',') -eq 'IsKeyPressed') 'An already held key was pressed again.'
        # Hyper-V can retain its held-key state while Windows clears keyboard
        # state during reboot. The boot poll must deliver a new physical edge.
        $script:shiftEvents.Clear(); $script:shiftDown=$true
        $null=Set-GuestShiftState ([guid]::Empty) $true $true $true
        Assert (($script:shiftEvents -join ',') -eq 'IsKeyPressed,ReleaseKey,PressKey') 'A stale held key was not refreshed after reboot.'
        $script:shiftEvents.Clear(); $script:shiftDown=$false
        $null=Set-GuestShiftState ([guid]::Empty) $false
        Assert (($script:shiftEvents -join ',') -eq 'IsKeyPressed') 'An already released key was released again.'
        $script:shiftCase='success'; $script:shiftEvents.Clear()
        $null=Switch-GuestDesktop 'old' ([guid]::Empty) $credential $credential 'sid'
        Assert (($script:shiftEvents -join ',') -eq 'Core') 'An ordinary sign-in sent keyboard input.'
    }

    & {
        # A PowerShell Direct connection can block across boot. Keyboard input
        # must continue independently before Guardian makes its one-shot check.
        $trace = Join-Path $scratch 'shift-during-connect.txt'
        function Set-GuestShiftAccessibility { param($Session,$Sid) }
        $literal = $trace.Replace("'", "''")
        $mock = @"
param([guid]`$Id,[bool]`$Down,[bool]`$AllowReset=`$false,[bool]`$Refresh=`$false)
if (`$Refresh -and `$Down) { [IO.File]::AppendAllText('$literal', "refresh``n") }
return `$true
"@
        Set-Item Function:local:Set-GuestShiftState ([scriptblock]::Create($mock))
        function Switch-GuestDesktopCore {
            param($Session,$Id,$Admin,$User,$Sid,$ShellProcess,$HoldShift,$RefreshWorker)
            Start-Sleep -Seconds 5
            $count = if (Test-Path -LiteralPath $trace) { @(Get-Content -LiteralPath $trace).Count } else { 0 }
            Assert ($count -ge 2) 'Shift refresh stopped while the guest connection was blocked.'
            'connected'
        }
        $credential=[pscredential]::new('fixture',(ConvertTo-SecureString 'mock-only' -AsPlainText -Force))
        $value=Switch-GuestDesktop 'old' ([guid]::Empty) $credential $credential 'sid' 'explorer.exe' $true
        Assert ($value -eq 'connected') 'Concurrent Shift refresh changed the guest session result.'
        $length=(Get-Item -LiteralPath $trace).Length
        Start-Sleep -Milliseconds 2200
        Assert ((Get-Item -LiteralPath $trace).Length -eq $length) 'Shift refresh continued after cleanup.'
    }

    & {
        # Hyper-V can temporarily return no VM or keyboard instance during a
        # reboot. Neither absence is proof that Shift reached the guest.
        function Get-VirtualComputer {
            param($Id)
            if ($script:missingInput -eq 'provider-error') { throw 'provider failed' }
            if ($script:missingInput -ne 'computer') { 'fixture-vm' }
        }
        function Get-CimAssociatedInstance {
            param([Parameter(Mandatory)][ValidateNotNull()]$InputObject,$ResultClassName)
            Assert ($InputObject -eq 'fixture-vm') 'Wrong VM queried for its keyboard.'
            if ($script:missingInput -ne 'keyboard') { 'fixture-keyboard' }
        }
        function Invoke-VirtualMethod {
            param([Parameter(Mandatory)][ValidateNotNull()]$Target,$Method,$Arguments)
            Assert ($Target -eq 'fixture-keyboard') 'Wrong keyboard received input.'
            $script:keyboardCalls++
            [pscustomobject]@{ keyState=$false }
        }
        foreach ($missing in 'computer','keyboard') {
            $script:missingInput=$missing; $script:keyboardCalls=0
            Assert (-not (Set-GuestShiftState ([guid]::Empty) $true $true $true)) "Missing $missing counted as a held key."
            Assert ($script:keyboardCalls -eq 0) 'A missing input device received a key method.'
            $fault=try { Set-GuestShiftState ([guid]::Empty) $true; $null } catch { $_.Exception.Message }
            Assert ($fault -like "*VM $missing is unavailable*") 'Initial input-device absence was ignored or obscured.'
        }
        $script:missingInput='available'; $script:keyboardCalls=0
        Assert (Set-GuestShiftState ([guid]::Empty) $true $true $true) 'The keyboard was not reacquired after reboot.'
        Assert ($script:keyboardCalls -eq 2) 'The recovered keyboard did not receive a state query and key press.'
        $script:missingInput='provider-error'
        $fault=try { Set-GuestShiftState ([guid]::Empty) $true $true $true; $null } catch { $_.Exception.Message }
        Assert ($fault -eq 'provider failed') 'A provider exception was treated as transient input absence.'
    }

    & {
        function Get-VirtualComputer { param($Id) 'fixture-vm' }
        function Get-CimAssociatedInstance { param($InputObject,$ResultClassName) 'fixture-keyboard' }
        function Invoke-CimMethod { param($InputObject,$MethodName,$Arguments) [pscustomobject]@{ ReturnValue=$script:keyboardCode } }
        $script:keyboardCode=32775
        Assert (-not (Set-GuestShiftState ([guid]::Empty) $true $true)) 'A reset keyboard counted as held.'
        $fault=try { Set-GuestShiftState ([guid]::Empty) $true; $null } catch { $_.Exception.Message }
        Assert ($fault -eq 'Hyper-V IsKeyPressed returned 32775.') 'Initial keyboard failure was ignored.'
        $script:keyboardCode=32769
        $fault=try { Set-GuestShiftState ([guid]::Empty) $true $true; $null } catch { $_.Exception.Message }
        Assert ($fault -eq 'Hyper-V IsKeyPressed returned 32769.') 'Access denial was treated as a reboot.'
    }

    & {
        function Invoke-Command { param($Session, $ArgumentList, $ScriptBlock) & $ScriptBlock @ArgumentList }
        function Get-CimInstance { param($ClassName, $Filter) $script:shellFilter = $Filter; [pscustomobject]@{ SessionId = -1 } }
        $null = Get-GuestDesktop 'test' 'S-1-5-21-1' 'My.Shell.exe'
        Assert ($script:shellFilter -like "Name='My.Shell.exe'*") 'The desktop check did not look for the named shell.'
    }

    & {
        # A timed-out installer keeps msi.log open for writing; the rest of the step's evidence must still be copied.
        function Invoke-Command { param($Session, $ArgumentList, $ScriptBlock) & $ScriptBlock @ArgumentList }
        function Copy-Item { param($FromSession, $LiteralPath, $Destination, [switch]$Recurse) Microsoft.PowerShell.Management\Copy-Item -LiteralPath $LiteralPath -Destination $Destination -Recurse }
        $guestRoot = Join-Path $scratch 'collect-guest'
        $stepOutput = New-Item -ItemType Directory -Path (Join-Path $guestRoot 'output/Administrator/step') -Force
        Set-Content -LiteralPath (Join-Path $stepOutput.FullName 'result.json') -Value '{}'
        $log = [IO.File]::Open((Join-Path $stepOutput.FullName 'msi.log'),'Create','Write','Read')
        $denied = [IO.File]::Open((Join-Path $stepOutput.FullName 'held.bin'),'Create','Write','None')
        try {
            $bytes = [Text.Encoding]::ASCII.GetBytes('installer still running')
            $log.Write($bytes,0,$bytes.Length); $log.Flush()
            $destination = New-Item -ItemType Directory -Path (Join-Path $scratch 'collect-host') -Force
            $skipped = @(Copy-GuestEvidence 'test' $guestRoot 'Administrator' $destination.FullName)
            $copied = Join-Path $destination.FullName 'Administrator/step'
            Assert (Test-Path -LiteralPath (Join-Path $copied 'result.json')) 'Evidence beside a locked log was not copied.'
            Assert ((Get-Content -LiteralPath (Join-Path $copied 'msi.log') -Raw) -eq 'installer still running') 'A log held open for writing was not copied.'
            Assert ($skipped.Count -eq 1 -and $skipped[0] -like '*held.bin*') 'An unreadable evidence file was not reported.'
        } finally { $log.Dispose(); $denied.Dispose() }
    }

    & {
        # A prompt behind other windows must reach the secure desktop before any key is sent, or the step fails.
        function Invoke-Command { param($Session, $ArgumentList, $ScriptBlock) if ($ScriptBlock.ToString().Contains('ConvertFrom-Json')) { $script:reports[$script:tasks.Count - 1] } }
        function Start-GuestTask { param($session, $name, $account, $level, $command, $limit) $script:tasks.Add($command) }
        function Stop-GuestTask {}
        function Start-Sleep {}
        function Get-CimAssociatedInstance { 'mouse' }
        function Invoke-VirtualMethod { param($target, $method, $arguments) $script:clicks.Add($method) }
        $behind = [pscustomobject]@{ Found = $true; Stable = $true; Background = $true; Secure = $false; X = 10; Y = 20 }
        $front = [pscustomobject]@{ Found = $false; Background = $false; Secure = $true }
        $cases = @(
            @{ Reports = @($null); Fault = '*did not report*'; Clicks = 0 }
            @{ Reports = @([pscustomobject]@{ Found = $false; Stable = $false; Background = $true; Secure = $false }); Fault = '*not found at a settled position*'; Clicks = 0 }
            @{ Reports = @([pscustomobject]@{ Found = $true; Stable = $false; Background = $true; Secure = $false }); Fault = '*not found at a settled position*'; Clicks = 0 }
            @{ Reports = @([pscustomobject]@{ Found = $false; Background = $false; Secure = $false; Error = 'UIA failed' }); Fault = '*UIA failed*'; Clicks = 0 }
            @{ Reports = @([pscustomobject]@{ Found = $false; Background = $false; Secure = $false }); Fault = $null; Clicks = 0 }
            @{ Reports = @($front); Fault = $null; Clicks = 0 }
            @{ Reports = @($behind, $front); Fault = $null; Clicks = 2 }
            @{ Reports = @($behind, $behind); Fault = '*stayed behind other windows*'; Clicks = 2 }
        )
        foreach ($case in $cases) {
            $script:reports = $case.Reports
            $script:tasks = [Collections.Generic.List[string]]::new()
            $script:clicks = [Collections.Generic.List[string]]::new()
            $fault = try { Show-BackgroundPrompt 's' 'vm' 'task' 'C:\root' 'C:\out' 'TestAdmin' 1 3 0; $null } catch { $_.Exception.Message }
            if ($case.Fault) { Assert ("$fault" -like $case.Fault) "A background prompt that was not raised did not fail cleanly: $fault" }
            else { Assert (-not $fault) "Prompt raising failed: $fault" }
            Assert ($script:clicks.Count -eq $case.Clicks) "Prompt raising clicked $($script:clicks.Count) times: $fault"
            Assert ($script:tasks.Count -eq $case.Reports.Count -and $script:tasks[0] -like '*prompt-3-raise-1.json*') 'The prompt search did not run once per attempt with a per-prompt result.'
        }
    }

    function Invoke-Command {
        param($Session, $ArgumentList, $ScriptBlock)
        if ($ScriptBlock.ToString().Contains('Test-Path') -and $ScriptBlock.ToString().Contains('wizard.json')) {
            if ($script:testMode -eq 'wizard-failed') { 'Unsupported Pattern.' }
            return
        }
        if ($ScriptBlock.ToString().Contains('Set-Content')) {
            $script:guestConfig = $ArgumentList[-1] | ConvertFrom-Json
        }
        if ($ScriptBlock.ToString().Contains('ConvertFrom-Json')) {
            [pscustomobject]@{ Status = $script:guestStatus; Error = if ($script:guestStatus -eq 'Failed') { 'MSI exit 1603' } }
        }
    }
    function Get-VirtualComputer { 'vm' }
    function Start-GuestTask {}
    function Stop-GuestTask {}
    function Show-BackgroundPrompt {}
    function Wait-PromptFrame {
        param($session,$virtual,$task,$desktop,$output,$prompt,$path)
        $state = Get-GuestStepState
        if ($state.Prompts[0] -ne $prompt) { throw 'Prompt changed in fixture test.' }
    }
    function Save-VirtualScreen {}
    function Start-Sleep {}
    function Send-PromptAnswer { param($vm,$answer,$credential) $script:sent.Add($answer) }
    function Send-VirtualText { param($vm,$value) $script:typed++ }
    function Send-VirtualKeys {
        param($vm,$keys)
        switch ($keys -join ',') { '17,27' { $script:opens++ } '27' { $script:escapes++ } '13' { $script:entered = $true } }
    }
    $StartSearchSettleSeconds = 0
    $StartSearchRetrySeconds = 0
    function Save-GuestStepDiagnostics {
        param($session,$output,$account,$desktop,$seconds,$path)
        $script:diagnosed.Add($path)
        if ($script:testMode -eq 'stalled-broken') { throw 'The session is broken.' }
    }
    function Get-GuestStepState {
        if ($script:testMode -eq 'state-failed') { throw [IO.FileNotFoundException]::new('The system cannot find the file specified.') }
        $script:poll++
        $prompt = switch ($script:testMode) {
            'extra' { if ($script:poll -le 2) { 'a' } elseif ($script:poll -le 4) { 'b' } }
            'unexpected' { 'a' }
            default { }
        }
        $searching = $script:testMode -like 'search-*'
        $searchOpen = $script:typed -gt $script:escapes
        $stalled = $script:testMode -like 'stalled*'
        [pscustomobject]@{
            Done = -not $prompt -and -not $stalled -and $script:testMode -ne 'wizard-failed' -and (-not $searching -or $script:entered)
            State = if ($stalled) { 'Queued' } else { 'Ready' }
            Code = if ($stalled) { 267011 } else { $script:taskExit }; Prompts = @($prompt | Where-Object { $_ }); Ready = -not $stalled
            StartMenuReady = $script:opens -gt $script:escapes; SearchReady = $searchOpen
            SearchEmpty = $searchOpen -and ($script:testMode -eq 'search-empty' -or ($script:testMode -eq 'search-retry' -and $script:opens -eq 1))
        }
    }
    $account = [pscustomobject]@{ Sid = 'test'; Name = 'test' }
    $step = [pscustomobject]@{
        Id = 'test'; Script = $null; Account = 'Administrator'; Integrity = 'Limited'; WizardButtons = @()
        LaunchSearch = $null; TimeoutSeconds = 5; PromptWaitSeconds = 0; PromptAnswers = @('Yes')
    }
    foreach ($case in 'missing','unexpected','extra','msi-failed','wizard-failed','search-retry','search-empty','stalled','stalled-broken','state-failed','passed') {
        $script:testMode = $case
        $script:poll = 0
        $script:opens = 0; $script:escapes = 0; $script:typed = 0; $script:entered = $false
        $script:sent = [Collections.Generic.List[string]]::new()
        $script:diagnosed = [Collections.Generic.List[string]]::new()
        $script:guestStatus = if ($case -eq 'msi-failed') { 'Failed' } else { 'Passed' }
        $script:taskExit = if ($case -eq 'msi-failed') { 1 } else { 0 }
        $step.PromptAnswers = @(if ($case -in 'missing','extra') { 'Yes' })
        $step.WizardButtons = @(if ($case -eq 'wizard-failed') { 'Next' })
        $step.LaunchSearch = if ($case -like 'search-*') { 'Test App' } else { $null }
        $result = Invoke-ScenarioStep 'test' ([guid]::Empty) (Join-Path $scratch 'guest') $scratch $step $account $account 1 $null $fromJson.Variables
        Assert ($script:guestConfig.Variables.ScreenshotName -eq 'desktop.png') 'App variables did not reach the guest configuration.'
        if ($case -in 'passed','search-retry') {
            Assert ($result.Status -eq 'Passed') 'The valid step did not pass.'
        } else {
            Assert ($result.Status -eq 'Failed') "The $case step incorrectly passed."
        }
        if ($case -eq 'missing') { Assert ($result.Error -like '*Expected 1 prompts, observed 0*') 'Missing prompt was misreported.' }
        if ($case -eq 'state-failed') {
            Assert ($result.PSObject.Properties['ErrorDetail'] -and $result.ErrorDetail.ExceptionType -eq 'System.IO.FileNotFoundException' -and $result.ErrorDetail.ScriptStackTrace -like '*Get-GuestStepState*') 'Infrastructure failure lost its type and failing operation.'
        }
        if ($case -eq 'unexpected') { Assert (($script:sent -join ',') -eq 'Cancel') 'Unexpected prompt did not get Cancel.' }
        if ($case -eq 'extra') { Assert (($script:sent -join ',') -eq 'Yes,Cancel') 'The runner repeated a positive answer.' }
        if ($case -eq 'msi-failed') { Assert ($result.Error -like '*MSI exit 1603*') 'MSI failure was not reported.' }
        # A wizard that gave up must end the step with its own error, not a timeout.
        if ($case -eq 'wizard-failed') { Assert ($result.Error -like '*MSI wizard control task failed. Unsupported Pattern*') "Wizard failure was misreported: $($result.Error)" }
        # A Start search that finds nothing is closed and repeated, never launched with Enter.
        if ($case -eq 'search-retry') { Assert ($script:opens -eq 2 -and $script:escapes -eq 1 -and $script:entered) "An empty Start search was not retried: $($result.Error)" }
        # A task that never started its step script must say so, not just that it timed out.
        # Only a step that timed out collects guest diagnostics, and failing to collect them keeps the timeout as its error.
        Assert ($script:diagnosed.Count -eq [int]($case -like 'stalled*')) "Guest diagnostics were collected $($script:diagnosed.Count) times for the $case step."
        if ($case -eq 'stalled-broken') { Assert ($result.DiagnosticsError -eq 'The session is broken.' -and $result.Error -like 'The interactive step timed out.*') "A diagnostics failure was misreported: $($result.Error)" }
        if ($case -like 'stalled*') { Assert ($script:diagnosed[0] -like '*timeout.json') 'Guest diagnostics were not saved as host evidence.' }
        if ($case -eq 'stalled') {
            Assert ($result.Error -eq 'The interactive step timed out. Task state: Queued; last result: 0x41303; step script started: no.') "A stalled task was misreported: $($result.Error)"
        }
        if ($case -eq 'search-empty') {
            Assert ($result.Error -like "*Start search found no result for 'Test App' after 5 attempts*" -and -not $script:entered) "An empty Start search was misreported: $($result.Error)"
        }
    }

    # run.json names the runner commit from a checkout, from a git archive, or as Unknown.
    $repo = New-Item -ItemType Directory -Path (Join-Path $scratch 'runner-repo')
    $null = New-Item -ItemType Directory -Path (Join-Path $repo.FullName 'internal')
    Copy-Item -LiteralPath (Join-Path $root '.gitattributes') -Destination $repo.FullName
    Copy-Item -LiteralPath (Join-Path $root 'internal/runner-commit.txt') -Destination (Join-Path $repo.FullName 'internal')
    Set-Content -LiteralPath (Join-Path $repo.FullName 'tracked.txt') -Value 'one'
    $gitConfig = @('-C', $repo.FullName, '-c', 'user.name=Runner Check', '-c', 'user.email=runner-check@example.invalid', '-c', 'commit.gpgsign=false')
    & git -C $repo.FullName init --quiet 2>$null
    & git @gitConfig add --all 2>$null
    & git @gitConfig commit --quiet -m 'Runner check' 2>$null
    Assert ($LASTEXITCODE -eq 0) 'The runner source check could not make a commit.'
    $head = (& git -C $repo.FullName rev-parse HEAD).Trim()
    $checkout = Get-RunnerSource $repo.FullName
    Assert ($checkout.Commit -eq $head -and $checkout.Source -eq 'Git' -and $checkout.Modified -eq $false) "A clean checkout was misreported: $($checkout | ConvertTo-Json -Compress)"
    Set-Content -LiteralPath (Join-Path $repo.FullName 'tracked.txt') -Value 'two'
    Assert ((Get-RunnerSource $repo.FullName).Modified -eq $true) 'A checkout with changed tracked files was not marked Modified.'
    $archiveZip = Join-Path $scratch 'runner-archive.zip'
    & git -C $repo.FullName archive --format=zip --output $archiveZip HEAD
    Assert ($LASTEXITCODE -eq 0) 'git archive failed.'
    $archived = Join-Path $scratch 'runner-archive'
    Expand-Archive -LiteralPath $archiveZip -DestinationPath $archived
    $fromArchive = Get-RunnerSource $archived
    Assert ($fromArchive.Commit -eq $head -and $fromArchive.Source -eq 'Archive' -and $null -eq $fromArchive.Modified) "An archive was misreported: $($fromArchive | ConvertTo-Json -Compress)"
    $copied = New-Item -ItemType Directory -Path (Join-Path $scratch 'runner-copy')
    Copy-Item -LiteralPath (Join-Path $repo.FullName 'internal') -Destination $copied.FullName -Recurse
    $fromCopy = Get-RunnerSource $copied.FullName
    Assert ($null -eq $fromCopy.Commit -and $fromCopy.Source -eq 'Unknown') "A plain copy was misreported: $($fromCopy | ConvertTo-Json -Compress)"

    $nested = New-Item -ItemType Directory -Path (Join-Path $scratch 'evidence')
    Set-Content -LiteralPath (Join-Path $nested.FullName 'result.txt') -Value 'check'
    $zipPath = Join-Path $scratch 'evidence.zip'
    Write-EvidenceArchive $scratch $zipPath @('evidence')
    $zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
    try { Assert ($zip.Entries[0].FullName -ceq 'evidence/result.txt') 'Archive entry names were not portable.' }
    finally { $zip.Dispose() }
} finally {
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $resolved = (Resolve-Path -LiteralPath $scratch).Path
    if ([IO.Path]::GetDirectoryName($resolved).TrimEnd('\','/') -eq $temp.TrimEnd('\','/') -and
        [IO.Path]::GetFileName($resolved) -match '^automation-check-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
Write-Host 'Scenario validation, update application, prompt handling, native failure handling, runner source and archive checks passed.'
