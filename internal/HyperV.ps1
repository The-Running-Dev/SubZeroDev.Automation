# Start search waits this long for results before pressing Enter, and this long after closing an empty search.
$StartSearchSettleSeconds = 3
$StartSearchRetrySeconds = 10

function Open-GuestSession([guid]$id, [pscredential]$credential, [int]$timeoutSeconds = 300) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { return New-PSSession -VMId $id -Credential $credential }
        catch {
            if ($timer.Elapsed.TotalSeconds -ge $timeoutSeconds) { throw }
            Start-Sleep -Seconds 5
        }
    } while ($true)
}

function Wait-GuestSetup($session, [guid]$id, [pscredential]$credential, [int]$timeoutSeconds = 1800) {
    # PowerShell Direct accepts the new administrator before Windows setup finishes. Until then setup
    # signs in its temporary defaultuser0 account automatically, so wait for setup to finish and stay
    # finished. A fixture whose sign-in is still automatic afterwards is refused by Get-GuestFixture.
    # CloudExperienceHostBroker is not checked: on build 26300 it kept running for 29 minutes after
    # setup had cleared its flags and its automatic sign-in.
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $quiet = $null
    $busy = 'no guest session yet'
    while ($true) {
        if (-not $session -or $session.State -ne 'Opened') {
            if ($session) { Remove-PSSession -Session $session -ErrorAction SilentlyContinue }
            $session = Open-GuestSession $id $credential ([math]::Max(60, $timeoutSeconds - [int]$timer.Elapsed.TotalSeconds))
        }
        try {
            $busy = Invoke-Command -Session $session -ScriptBlock {
                $setup = Get-ItemProperty 'HKLM:\SYSTEM\Setup'
                $logon = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
                $setupUser = $logon.PSObject.Properties['DefaultUserName'] -and $logon.DefaultUserName -eq 'defaultuser0'
                if ($setup.SystemSetupInProgress -ne 0) { 'SystemSetupInProgress is set' }
                elseif ($setup.OOBEInProgress -ne 0) { 'OOBEInProgress is set' }
                elseif (Get-Process msoobe -ErrorAction SilentlyContinue) { 'msoobe is running' }
                elseif ($setupUser -and $logon.AutoAdminLogon -eq '1') { 'setup still signs in defaultuser0 automatically' }
            }
        } catch {
            if ($session.State -eq 'Opened') { throw }
            $busy = 'the guest session ended'
        }
        if ($busy) { $quiet = $null }
        elseif (-not $quiet) { $quiet = [Diagnostics.Stopwatch]::StartNew() }
        elseif ($quiet.Elapsed.TotalSeconds -ge 60) { return $session }
        if ($timer.Elapsed.TotalSeconds -ge $timeoutSeconds) {
            $last = if ($busy) { $busy } else { 'setup had not been finished for a full minute' }
            throw "Windows setup did not finish on the fixture within $([int]($timeoutSeconds / 60)) minutes (last check: $last)."
        }
        Start-Sleep -Seconds 5
    }
}

function Initialize-GuestRun($session, [string]$root, [hashtable]$accounts) {
    Invoke-Command -Session $session -ArgumentList $root,$accounts -ScriptBlock {
        param($root,$accounts)
        $ErrorActionPreference = 'Stop'
        function Protect-Folder([string]$path, [string]$sid, [string]$rights) {
            $null = New-Item -ItemType Directory -Path $path -Force
            $acl = Get-Acl -LiteralPath $path
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($rule in @($acl.Access)) { $acl.RemoveAccessRuleSpecific($rule) }
            $rules = @{ 'S-1-5-18' = 'FullControl'; 'S-1-5-32-544' = 'FullControl' }
            if ($sid) { $rules[$sid] = $rights }
            foreach ($key in $rules.Keys) {
                $identity = [Security.Principal.SecurityIdentifier]::new($key)
                $rule = [Security.AccessControl.FileSystemAccessRule]::new($identity, $rules[$key], 'ContainerInherit,ObjectInherit', 'None', 'Allow')
                $acl.AddAccessRule($rule)
            }
            Set-Acl -LiteralPath $path -AclObject $acl
        }
        $base = Split-Path -Parent $root
        if (Test-Path -LiteralPath $base) {
            if ((Get-Item -LiteralPath $base -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Fixture run directory cannot be a reparse point.'
            }
        }
        Protect-Folder $base 'S-1-5-32-545' 'ReadAndExecute'
        $null = New-Item -ItemType Directory -Path "$root\input","$root\output" -Force
        foreach ($role in $accounts.Keys) {
            Protect-Folder "$root\output\$role" $accounts[$role].Sid 'Modify'
        }
    }
}

function Confirm-GuestInputs($session, [string]$root, $hashes) {
    Invoke-Command -Session $session -ArgumentList "$root\input",([hashtable]$hashes) -ScriptBlock {
        param($root,$hashes)
        foreach ($name in $hashes.Keys) {
            $hash = (Get-FileHash -LiteralPath (Join-Path $root $name) -ErrorAction Stop).Hash
            if ($hash -ne $hashes[$name]) { throw "Guest input hash mismatch for '$name'." }
        }
    }
}

function Get-GuestDesktop($session, [string]$sid, [string]$shellProcess = 'explorer.exe') {
    Invoke-Command -Session $session -ArgumentList $sid,$shellProcess -ScriptBlock {
        param($sid,$shellProcess)
        if (-not ('AutomationConsole' -as [type])) {
            Add-Type @'
using System.Runtime.InteropServices;
public static class AutomationConsole {
    [DllImport("kernel32.dll")] public static extern uint WTSGetActiveConsoleSessionId();
}
'@
        }
        $console = [AutomationConsole]::WTSGetActiveConsoleSessionId()
        if ($console -eq [uint32]::MaxValue) { return }
        $shells = @(Get-CimInstance Win32_Process -Filter "Name='$shellProcess' AND SessionId>0")
        # A fixture uses the Hyper-V console, with one active desktop. An RDP
        # session or fast user switching can otherwise send input to the wrong desktop.
        $windows = @($shells.SessionId | Sort-Object -Unique)
        if ($windows.Count -ne 1 -or $windows[0] -ne $console) { return }
        foreach ($shell in $shells) {
            $owner = Invoke-CimMethod -InputObject $shell -MethodName GetOwnerSid
            if ($owner.ReturnValue -eq 0 -and $owner.Sid -eq $sid) {
                return [int]$shell.SessionId
            }
        }
    }
}

function Clear-GuestAutoLogon($session) {
    Invoke-Command -Session $session -ScriptBlock {
        $ErrorActionPreference = 'Stop'
        $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        $properties = Get-ItemProperty $key
        if ($properties.PSObject.Properties['AutomationStickyKeysBackup']) {
            $saved = [Management.Automation.PSSerializer]::Deserialize($properties.AutomationStickyKeysBackup)
            if ($saved.Exists) {
                $null = New-ItemProperty $saved.Path Flags -Value $saved.Value -PropertyType $saved.Kind -Force
            } else { Remove-ItemProperty $saved.Path Flags -ErrorAction SilentlyContinue }
            Remove-ItemProperty $key AutomationStickyKeysBackup
        }
        if ($properties.PSObject.Properties['AutomationShiftOverrideBackup']) {
            $saved = [Management.Automation.PSSerializer]::Deserialize($properties.AutomationShiftOverrideBackup)
            if ($saved.Exists) {
                $null = New-ItemProperty $key IgnoreShiftOverride -Value $saved.Value -PropertyType $saved.Kind -Force
            } else { Remove-ItemProperty $key IgnoreShiftOverride -ErrorAction SilentlyContinue }
            Remove-ItemProperty $key AutomationShiftOverrideBackup
        }
        if ((Get-ItemProperty $key).PSObject.Properties['AutomationOwnsAutoLogon']) {
            Set-ItemProperty $key AutoAdminLogon '0'
            if ((Get-ItemProperty $key).PSObject.Properties['DefaultPassword']) {
                Remove-ItemProperty $key DefaultPassword
            }
            Remove-ItemProperty $key AutomationOwnsAutoLogon
        }
    }
}

function Set-GuestShiftAccessibility($session, [string]$sid) {
    Invoke-Command -Session $session -ArgumentList $sid -ScriptBlock {
        param($sid)
        $ErrorActionPreference = 'Stop'
        if ($sid -notmatch '^S-1-5-21-[0-9-]+$') { throw 'Expected the disposable guest account SID.' }
        $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        if ((Get-ItemProperty $key).PSObject.Properties['AutomationStickyKeysBackup']) { return }
        $path = "Registry::HKEY_USERS\$sid\Control Panel\Accessibility\StickyKeys"
        if (-not (Test-Path -LiteralPath $path)) { throw 'The guest accessibility profile must be loaded before holding Shift.' }
        $exists = [bool](Get-ItemProperty $path).PSObject.Properties['Flags']
        $saved = @{ Path=$path; Exists=$exists; Value=$null; Kind='String' }
        $flags = 510 # Windows' disabled Sticky Keys default, with its shortcut enabled.
        if ($exists) {
            $registryKey = Get-Item $path
            $saved.Value = $registryKey.GetValue('Flags', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $saved.Kind = $registryKey.GetValueKind('Flags').ToString()
            $flags = [int]::Parse([string]$saved.Value, [Globalization.CultureInfo]::InvariantCulture)
        }
        # Preserve an accessibility feature that is already enabled. Otherwise
        # suppress only its hotkey and confirmation while injecting key edges.
        if (($flags -band 1) -ne 0) { return }
        Set-ItemProperty $key AutomationStickyKeysBackup ([Management.Automation.PSSerializer]::Serialize($saved)) -Type String
        Set-ItemProperty $path Flags ([string]($flags -band (-bnot 12))) -Type String
    }
}

function Switch-GuestDesktop($session, [guid]$id, [pscredential]$admin, [pscredential]$user, [string]$sid, [string]$shellProcess = 'explorer.exe', [bool]$holdShift = $false) {
    $failure = $null
    $refreshWorker = $null
    try {
        if ($holdShift) {
            Set-GuestShiftAccessibility $session $sid
            $null = Set-GuestShiftState $id $true
            $refreshWorker = Start-GuestShiftRefresh $id
        }
        Switch-GuestDesktopCore $session $id $admin $user $sid $shellProcess $holdShift $refreshWorker
    } catch {
        $failure = $_
        throw
    } finally {
        if ($holdShift) {
            $cleanup = [Collections.Generic.List[string]]::new()
            if ($refreshWorker) {
                try { Stop-GuestShiftRefresh $refreshWorker }
                catch { $cleanup.Add($_.Exception.Message) }
            }
            try { $null = Set-GuestShiftState $id $false }
            catch { $cleanup.Add($_.Exception.Message) }
            if ($cleanup.Count) {
                $detail = $cleanup -join '; '
                if ($failure) { throw [InvalidOperationException]::new("$($failure.Exception.Message) Shift cleanup also failed: $detail", $failure.Exception) }
                throw "Shift cleanup failed: $detail"
            }
        }
    }
}

function Start-GuestShiftRefresh([guid]$id) {
    # PowerShell Direct and guest WMI can block while Windows starts. Keep
    # sending fresh keyboard edges independently of those connections.
    $state = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in 'Get-VirtualComputer','Invoke-VirtualMethod','Set-GuestShiftState') {
        $state.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name, (Get-Item "Function:$name").Definition))
    }
    $runspace = [runspacefactory]::CreateRunspace($state)
    $pipeline = [powershell]::Create()
    $stop = [Threading.ManualResetEventSlim]::new($false)
    try {
        $runspace.Open()
        $pipeline.Runspace = $runspace
        $null = $pipeline.AddScript({
            param($id, $stop)
            $ErrorActionPreference = 'Stop'
            do {
                $null = Set-GuestShiftState $id $true $true $true
                # The guest's shortcut is temporarily suppressed: Windows can
                # recognize five Shift presses even with these spaced edges.
            } while (-not $stop.Wait(2000))
        }).AddArgument($id).AddArgument($stop)
        $pending = $pipeline.BeginInvoke()
        [pscustomobject]@{ Pipeline=$pipeline; Runspace=$runspace; Stop=$stop; Pending=$pending }
    } catch {
        $pipeline.Dispose(); $runspace.Dispose(); $stop.Dispose()
        throw
    }
}

function Stop-GuestShiftRefresh($worker) {
    try {
        $worker.Stop.Set()
        $null = $worker.Pipeline.EndInvoke($worker.Pending)
        if ($worker.Pipeline.HadErrors) { throw $worker.Pipeline.Streams.Error[0] }
    } finally {
        $worker.Pipeline.Dispose(); $worker.Runspace.Dispose(); $worker.Stop.Dispose()
    }
}

function Set-GuestShiftState([guid]$id, [bool]$down, [bool]$allowReset = $false, [bool]$refresh = $false) {
    try {
        # Reacquire after reboot; never reuse an instance from the previous boot.
        $computer = Get-VirtualComputer $id
        if (-not $computer) {
            if ($allowReset) { return $false }
            throw 'The target VM computer is unavailable for keyboard input.'
        }
        $keyboard = Get-CimAssociatedInstance -InputObject $computer -ResultClassName Msvm_Keyboard
        if (-not $keyboard) {
            if ($allowReset) { return $false }
            throw 'The target VM keyboard is unavailable for keyboard input.'
        }
        $state = Invoke-VirtualMethod $keyboard IsKeyPressed @{ keyCode = [uint32]0xA0 }
        # Windows resets keyboard state during boot independently of Hyper-V's
        # IsKeyPressed state. A new edge is needed even when the host still
        # reports Shift held. Ordinary sign-ins never take this input path.
        if ($refresh -and $down -and [bool]$state.keyState) {
            $null = Invoke-VirtualMethod $keyboard ReleaseKey @{ keyCode = [uint32]0xA0 }
        }
        if (($refresh -and $down) -or [bool]$state.keyState -ne $down) {
            $method = if ($down) { 'PressKey' } else { 'ReleaseKey' }
            $null = Invoke-VirtualMethod $keyboard $method @{ keyCode = [uint32]0xA0 }
        }
        return $true
    } catch {
        # Invalid state is transient while the VM resets. It cannot count as a
        # held key or a stable desktop, and all other failures remain fatal.
        if ($allowReset -and $_.Exception.Data['HyperVReturnValue'] -eq 32775) { return $false }
        throw
    }
}

function Switch-GuestDesktopCore($session, [guid]$id, [pscredential]$admin, [pscredential]$user, [string]$sid, [string]$shellProcess, [bool]$holdShift, $refreshWorker = $null) {
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        $previousBoot = Invoke-Command -Session $session -ScriptBlock {
            (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('o')
        }
        Invoke-Command -Session $session -ArgumentList $user.UserName,$user.Password,$holdShift -ScriptBlock {
            param($name,$secret,$holdShift)
            $ErrorActionPreference = 'Stop'
            $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
            if ($holdShift) {
                $properties = Get-ItemProperty $key
                if (-not $properties.PSObject.Properties['AutomationShiftOverrideBackup']) {
                    $exists = [bool]$properties.PSObject.Properties['IgnoreShiftOverride']
                    $saved = @{ Exists=$exists; Value=$null; Kind='String' }
                    if ($exists) {
                        $registryKey = Get-Item $key
                        $saved.Value = $registryKey.GetValue('IgnoreShiftOverride', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                        $saved.Kind = $registryKey.GetValueKind('IgnoreShiftOverride').ToString()
                    }
                    Set-ItemProperty $key AutomationShiftOverrideBackup ([Management.Automation.PSSerializer]::Serialize($saved)) -Type String
                }
                Set-ItemProperty $key IgnoreShiftOverride '1' -Type String
            }
            Set-ItemProperty $key AutomationOwnsAutoLogon 1 -Type DWord
            Set-ItemProperty $key DefaultUserName $name
            Set-ItemProperty $key DefaultDomainName $env:COMPUTERNAME
            Set-ItemProperty $key DefaultPassword ([pscredential]::new($name,$secret).GetNetworkCredential().Password)
            Set-ItemProperty $key AutoAdminLogon '1'
            & shutdown.exe /r /t 2 /f | Out-Null
            if ($LASTEXITCODE) { throw "Cannot restart the fixture (shutdown exit $LASTEXITCODE)." }
        }
        Remove-PSSession -Session $session
        Start-Sleep -Seconds 8
        $session = $null
        $handedOff = $false
        try {
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $observedBoot = $null
            $lastError = $null
            $quiet = $null
            while ($timer.Elapsed.TotalMinutes -lt 8) {
                if ($refreshWorker -and $refreshWorker.Pending.IsCompleted) {
                    # Propagate input failure rather than waiting eight minutes
                    # and misreporting a keyboard failure as a desktop timeout.
                    if ($refreshWorker.Pipeline.Streams.Error.Count) { throw $refreshWorker.Pipeline.Streams.Error[0] }
                    throw 'The Shift refresh worker stopped before sign-in completed.'
                }
                if (-not $session -or $session.State -ne 'Opened') {
                    if ($session) { Remove-PSSession -Session $session -ErrorAction SilentlyContinue }
                    $session = Open-GuestSession $id $admin
                }
                try {
                    $state = Invoke-Command -Session $session -ScriptBlock {
                        [pscustomobject]@{
                            Boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('o')
                            Oobe = [bool](Get-Process CloudExperienceHostBroker -ErrorAction SilentlyContinue)
                        }
                    }
                    if ($state.Boot -ne $previousBoot) {
                        if ($observedBoot -and $observedBoot -ne $state.Boot) { break }
                        $observedBoot = $state.Boot
                        if (-not $state.Oobe -and (Get-GuestDesktop $session $sid $shellProcess)) {
                            if (-not $quiet) { $quiet = [Diagnostics.Stopwatch]::StartNew() }
                            if ($quiet.Elapsed.TotalSeconds -ge 45) {
                                Clear-GuestAutoLogon $session
                                $handedOff = $true
                                return $session
                            }
                        } else { $quiet = $null }
                    }
                } catch {
                    # Until the guest has come back from the restart it may still be shutting down, and its
                    # WMI then answers "Access is denied" over a session that still reads as Opened.
                    if ($observedBoot -and $session.State -eq 'Opened') { throw }
                    $lastError = $_.Exception.Message
                    Remove-PSSession -Session $session -ErrorAction SilentlyContinue
                    $session = $null
                }
                Start-Sleep -Seconds 3
            }
            if ($attempt -eq 0 -and $session -and $session.State -eq 'Opened') {
                $handedOff = $true
                continue
            }
            $detail = if ($observedBoot) { '' } elseif ($lastError) { " The guest did not come back from its restart (last error: $lastError)." } else { ' The guest did not come back from its restart.' }
            throw "Guest account '$($user.UserName)' did not reach a stable desktop.$detail"
        } finally {
            if (-not $handedOff -and $session) { Remove-PSSession -Session $session -ErrorAction SilentlyContinue }
        }
    }
}

function Copy-GuestEvidence($session, [string]$root, [string]$account, [string]$destination) {
    # A step that timed out can leave its installer running with msi.log still open for writing.
    # Copy-Item refuses such a file and would lose the whole folder, so stage a copy that reads with
    # shared access first, and report each file that still cannot be read instead of stopping.
    $skipped = @(Invoke-Command -Session $session -ArgumentList $root,$account -ScriptBlock {
        param($root,$account)
        $ErrorActionPreference = 'Stop'
        $source = "$root\output\$account"
        $stage = "$root\collect\$account"
        if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
        $null = New-Item -ItemType Directory -Path $stage -Force
        foreach ($file in Get-ChildItem -LiteralPath $source -Recurse -File -Force) {
            $target = Join-Path $stage $file.FullName.Substring($source.Length).TrimStart('\')
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force
            try {
                $reader = [IO.File]::Open($file.FullName,'Open','Read','ReadWrite, Delete')
                try {
                    $writer = [IO.File]::Create($target)
                    try { $reader.CopyTo($writer) } finally { $writer.Dispose() }
                } finally { $reader.Dispose() }
            } catch { "$($file.FullName): $($_.Exception.Message)" }
        }
    })
    Copy-Item -FromSession $session -LiteralPath "$root\collect\$account" -Destination $destination -Recurse
    $skipped
}

function Start-GuestTask($session, [string]$name, [string]$account, [string]$level, [string]$command, [int]$limit, [string[]]$elevatedAccount = @()) {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    Invoke-Command -Session $session -ArgumentList $name,$account,$level,$encoded,$limit,$elevatedAccount -ScriptBlock {
        param($name,$account,$level,$encoded,$limit,$elevatedAccount)
        $ErrorActionPreference = 'Stop'
        # Windows Terminal is the default console host, and right after a sign-in it can still be registering for the user.
        # A task started then never gets its console, so the step script never runs; the classic console host has no such wait.
        $conhost = '{B23D10C0-E52E-411E-9D5B-C09FDF709C7D}'
        foreach ($user in @($account) + @($elevatedAccount)) {
            $sid = (Get-LocalUser -Name $user).SID.Value
            $hive = "HKU\$sid"
            $loaded = $false
            if (-not (Test-Path -LiteralPath "Registry::HKEY_USERS\$sid")) {
                $userProfile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'"
                # An account that has never signed in gets the setting from its first sign-in's own profile copy.
                if (-not $userProfile) { continue }
                $hive = "HKU\SZA-$sid"
                $null = & reg.exe load $hive "$($userProfile.LocalPath)\NTUSER.DAT" 2>&1
                if ($LASTEXITCODE) { throw "The registry of $user could not be loaded to set its console host." }
                $loaded = $true
            }
            try {
                foreach ($value in 'DelegationConsole','DelegationTerminal') {
                    $null = & reg.exe add "$hive\Console\%%Startup" /v $value /t REG_SZ /d $conhost /f 2>&1
                    if ($LASTEXITCODE) { throw "The console host of $user could not be set." }
                }
            } finally {
                if ($loaded) {
                    $null = & reg.exe unload $hive 2>&1
                    if ($LASTEXITCODE) { throw "The registry of $user could not be unloaded after setting its console host." }
                }
            }
        }
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $encoded"
        $principal = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$account" -LogonType Interactive -RunLevel $level
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds $limit) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Settings $settings | Out-Null
        Start-ScheduledTask -TaskName $name
    }
}

function Stop-GuestTask($session, [string]$name) {
    Invoke-Command -Session $session -ArgumentList $name -ScriptBlock {
        param($name)
        $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        if (-not $task) { return }
        if ($task.State -in 'Running','Queued') { Stop-ScheduledTask -InputObject $task -ErrorAction Stop }
        Unregister-ScheduledTask -InputObject $task -Confirm:$false -ErrorAction Stop
    }
}

function Get-GuestStepState($session, [string]$task, [int]$desktop, [string]$output) {
    Invoke-Command -Session $session -ArgumentList $task,$desktop,$output -ScriptBlock {
        param($task,$desktop,$output)
        $ErrorActionPreference = 'Stop'
        $t = Get-ScheduledTask -TaskName $task
        $info = Get-ScheduledTaskInfo -InputObject $t
        $prompts = @(Get-CimInstance Win32_Process -Filter "Name='consent.exe' AND SessionId=$desktop" | ForEach-Object {
            $process = $_
            # A prompt that is starting or closing has no readable path for a moment; look again before refusing it.
            for ($try = 0; $process -and -not $process.ExecutablePath -and $try -lt 10; $try++) {
                Start-Sleep -Milliseconds 200
                $process = Get-CimInstance Win32_Process -Filter "ProcessId=$($_.ProcessId) AND Name='consent.exe'" |
                    Where-Object { $_.CreationDate -eq $process.CreationDate }
            }
            if (-not $process) { return }
            if ($process.ExecutablePath -ne "$env:SystemRoot\System32\consent.exe") { throw 'The elevation prompt process could not be verified.' }
            "$($process.ProcessId):$($process.CreationDate.ToUniversalTime().Ticks)"
        })
        [pscustomobject]@{
            Done = $t.State -notin 'Running','Queued' -and $info.LastTaskResult -notin 267009,267011
            State = "$($t.State)"; Code = $info.LastTaskResult; Prompts = $prompts; Ready = Test-Path -LiteralPath "$output\ready"
            StartMenuReady = Test-Path -LiteralPath "$output\start-open"
            SearchReady = Test-Path -LiteralPath "$output\search-open"
            SearchEmpty = Test-Path -LiteralPath "$output\search-empty"
        }
    }
}

function Save-GuestStepDiagnostics($session, [string]$output, [string]$account, [int]$desktop, [int]$seconds, [string]$path) {
    # The checkpoint is restored by the next run, so a step that timed out leaves no other trace of what the guest was doing.
    # This can be published as evidence: command lines are limited to the hosts of a step, and no script or module logging is read.
    Invoke-Command -Session $session -ArgumentList $output,$account,$desktop,$seconds -ScriptBlock {
        param($output,$account,$desktop,$seconds)
        $since = (Get-Date).AddSeconds(-$seconds)
        $hosts = 'powershell.exe','conhost.exe','OpenConsole.exe','WindowsTerminal.exe'
        $processes = @(Get-CimInstance Win32_Process -Filter "SessionId=$desktop" | ForEach-Object {
            $item = [ordered]@{
                Id = $_.ProcessId; Parent = $_.ParentProcessId; Name = $_.Name; Started = "$($_.CreationDate)"
                CpuSeconds = [math]::Round(($_.KernelModeTime + $_.UserModeTime) / 1e7, 1)
            }
            if ($_.Name -in $hosts) {
                $item.CommandLine = $_.CommandLine
                $process = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
                if ($process) {
                    $item.Waits = @($process.Threads | ForEach-Object { "$($_.ThreadState)/$(if ($_.ThreadState -eq 'Wait') { $_.WaitReason })" } | Group-Object | ForEach-Object { "$($_.Name) x$($_.Count)" })
                    try { $item.Modules = @($process.Modules | ForEach-Object { $_.ModuleName }) } catch { $item.Modules = @("Unreadable: $($_.Exception.Message)") }
                }
            }
            [pscustomobject]$item
        })
        $events = foreach ($log in 'Application','System','Windows PowerShell','Microsoft-Windows-PowerShell/Operational','Microsoft-Windows-TaskScheduler/Operational','Microsoft-Windows-AppXDeploymentServer/Operational','Microsoft-Windows-Windows Defender/Operational') {
            Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $since } -MaxEvents 60 -ErrorAction SilentlyContinue |
                Where-Object { $_.Id -notin 4103,4104 } | ForEach-Object {
                    $message = "$($_.Message)"
                    [pscustomobject]@{ Time = "$($_.TimeCreated)"; Log = $log; Id = $_.Id; Level = "$($_.LevelDisplayName)"; Message = $message.Substring(0, [math]::Min(400, $message.Length)) }
                }
        }
        $sid = (Get-LocalUser -Name $account -ErrorAction SilentlyContinue).SID.Value
        $console = Get-ItemProperty -LiteralPath "Registry::HKEY_USERS\$sid\Console\%%Startup" -ErrorAction SilentlyContinue
        [pscustomobject]@{
            Captured = "$(Get-Date)"
            ConsoleHost = [pscustomobject]@{ DelegationConsole = $console.DelegationConsole; DelegationTerminal = $console.DelegationTerminal }
            Output = @(Get-ChildItem -LiteralPath $output -Force -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Length = $_.Length; Written = "$($_.LastWriteTime)" } })
            Processes = $processes
            Events = @($events)
        }
    } | Select-Object * -ExcludeProperty PSComputerName,RunspaceId,PSShowComputerName | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
}

function Get-VirtualComputer([guid]$id) {
    Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_ComputerSystem -Filter "Name='$id'"
}

function Invoke-VirtualMethod($target, [string]$method, [hashtable]$arguments) {
    $result = Invoke-CimMethod -InputObject $target -MethodName $method -Arguments $arguments
    if ($result.ReturnValue -ne 0) {
        $failure = [InvalidOperationException]::new("Hyper-V $method returned $($result.ReturnValue).")
        $failure.Data['HyperVReturnValue'] = [uint32]$result.ReturnValue
        throw $failure
    }
    $result
}

function Send-VirtualKeys($vm, [uint32[]]$keys) {
    $keyboard = Get-CimAssociatedInstance -InputObject $vm -ResultClassName Msvm_Keyboard
    $pressed = [Collections.Generic.List[uint32]]::new()
    try {
        foreach ($key in $keys) {
            $null = Invoke-VirtualMethod $keyboard PressKey @{ keyCode = $key }
            $pressed.Add($key)
        }
    } finally {
        for ($i = $pressed.Count - 1; $i -ge 0; $i--) {
            $null = Invoke-VirtualMethod $keyboard ReleaseKey @{ keyCode = $pressed[$i] }
        }
    }
}

function Send-VirtualText($vm, [string]$value) {
    if ($value -notmatch '^[\x20-\x7e]+$') { throw 'Virtual keyboard text must use printable ASCII.' }
    $keyboard = Get-CimAssociatedInstance -InputObject $vm -ResultClassName Msvm_Keyboard
    $null = Invoke-VirtualMethod $keyboard TypeText @{ asciiText = $value }
}

function Get-ThumbnailPixelOffset([byte[]]$bytes, [int]$width, [int]$height) {
    # CIM returns the thumbnail as an octet string: a 4-byte big-endian length that counts
    # itself, then the RGB565 pixels. Accept a bare pixel buffer too.
    $pixelLength = $width * 2 * $height
    if (-not $width -or -not $height -or -not $bytes) { throw 'Hyper-V returned an invalid screenshot.' }
    if ($bytes.Length -eq $pixelLength) { return 0 }
    $prefix = ([long]$bytes[0] -shl 24) + ([long]$bytes[1] -shl 16) + ([long]$bytes[2] -shl 8) + [long]$bytes[3]
    if ($bytes.Length -eq $pixelLength + 4 -and $prefix -eq $bytes.Length) { return 4 }
    throw "Hyper-V returned an invalid screenshot ($($bytes.Length) bytes for ${width}x$height)."
}

function Save-VirtualScreen($vm, [string]$path) {
    Add-Type -AssemblyName System.Drawing
    $settings = Get-CimAssociatedInstance -InputObject $vm -ResultClassName Msvm_VirtualSystemSettingData |
        Where-Object VirtualSystemType -eq 'Microsoft:Hyper-V:System:Realized'
    $video = Get-CimAssociatedInstance -InputObject $vm -ResultClassName Msvm_VideoHead | Select-Object -First 1
    $width = [uint16]$video.CurrentHorizontalResolution
    $height = [uint16]$video.CurrentVerticalResolution
    $service = Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemManagementService
    $shot = Invoke-VirtualMethod $service GetVirtualSystemThumbnailImage @{ TargetSystem = $settings; WidthPixels = $width; HeightPixels = $height }
    $bytes = [byte[]]$shot.ImageData
    $rowLength = [int]$width * 2
    $offset = Get-ThumbnailPixelOffset $bytes $width $height
    $bitmap = [Drawing.Bitmap]::new($width,$height,[Drawing.Imaging.PixelFormat]::Format16bppRgb565)
    try {
        $locked = $bitmap.LockBits([Drawing.Rectangle]::new(0,0,$width,$height),'WriteOnly',$bitmap.PixelFormat)
        try {
            for ($row = 0; $row -lt $height; $row++) {
                [Runtime.InteropServices.Marshal]::Copy($bytes,$offset+$row*$rowLength,[IntPtr]::Add($locked.Scan0,$row*$locked.Stride),$rowLength)
            }
        } finally { $bitmap.UnlockBits($locked) }
        $bitmap.Save($path,[Drawing.Imaging.ImageFormat]::Png)
    } finally { $bitmap.Dispose() }
}

function Send-PromptAnswer($vm, [string]$answer, [pscredential]$admin) {
    switch ($answer) {
        'Yes' { Send-VirtualKeys $vm @(0x25); Start-Sleep -Milliseconds 400; Send-VirtualKeys $vm @(0x0D) }
        'No' { Send-VirtualKeys $vm @(0x0D) }
        'Cancel' { Send-VirtualKeys $vm @(0x1B) }
        'Credential' {
            Send-VirtualText $vm ($admin.GetNetworkCredential().Password)
            Start-Sleep -Milliseconds 500
            Send-VirtualKeys $vm @(0x0D)
        }
        default { throw "Unknown prompt answer '$answer'." }
    }
}

function Show-BackgroundPrompt($session, $vm, [string]$task, [string]$root, [string]$output, [string]$account, [int]$desktop, [int]$ordinal, [int]$waitSeconds = 40) {
    # Keys must never go to whatever window is in front: a background prompt that cannot be raised fails the step instead.
    foreach ($attempt in 1..2) {
        $result = "$output\prompt-$ordinal-raise-$attempt.json"
        Invoke-Command -Session $session -ArgumentList $result -ScriptBlock {
            param($p) if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction Stop }
        }
        $point = $null
        try {
            Start-GuestTask $session $task $account Limited "& '$root\input\guest\Find-PromptButton.ps1' -OutputPath '$result' -Desktop $desktop" ($waitSeconds + 10)
            $timer = [Diagnostics.Stopwatch]::StartNew()
            do {
                $point = Invoke-Command -Session $session -ArgumentList $result -ScriptBlock {
                    param($p) if (Test-Path -LiteralPath $p) { Get-Content -LiteralPath $p -Raw | ConvertFrom-Json }
                }
                if ($point) { break }
                Start-Sleep -Milliseconds 400
            } while ($timer.Elapsed.TotalSeconds -lt $waitSeconds)
        } finally { Stop-GuestTask $session $task }
        if (-not $point) { throw "The search for elevation prompt $ordinal did not report within $waitSeconds seconds." }
        if ($point.PSObject.Properties['Error'] -and $point.Error) { throw "The search for elevation prompt $ordinal failed: $($point.Error)" }
        if ($point.Secure -or -not $point.Background) { return }
        if ($attempt -eq 2) { throw "Elevation prompt $ordinal stayed behind other windows after its taskbar button was clicked." }
        if (-not ($point.Found -and $point.Stable)) { throw "Elevation prompt $ordinal opened behind other windows and its taskbar button was not found at a settled position." }
        $mouse = Get-CimAssociatedInstance -InputObject $vm -ResultClassName Msvm_SyntheticMouse
        $null = Invoke-VirtualMethod $mouse SetAbsolutePosition @{ horizontalPosition = [int]$point.X; verticalPosition = [int]$point.Y }
        $null = Invoke-VirtualMethod $mouse ClickButton @{ buttonIndex = [uint32]1 }
        Start-Sleep -Seconds 2
    }
}

function Wait-PromptFrame($session, $vm, [string]$task, [int]$desktop, [string]$output, [string]$prompt, [string]$path) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $previous = $null
    do {
        $state = Get-GuestStepState $session $task $desktop $output
        if (@($state.Prompts).Count -ne 1 -or $state.Prompts[0] -ne $prompt) { throw 'The elevation prompt changed before input could be sent.' }
        Save-VirtualScreen $vm $path
        $hash = (Get-FileHash -LiteralPath $path).Hash
        if ($hash -eq $previous) { return }
        $previous = $hash
        Start-Sleep -Milliseconds 450
    } while ($timer.Elapsed.TotalSeconds -lt 10)
    throw 'The elevation prompt did not reach a stable screen.'
}

function Invoke-ScenarioStep($session, [guid]$id, [string]$root, [string]$directory, $step, $account, $administrator, [int]$desktop, [pscredential]$admin, [System.Collections.IDictionary]$variables = @{}) {
    $name = "SZA-$(Split-Path -Leaf $root)-$($step.Id)"
    $output = "$root\output\$($step.Account)\$($step.Id)"
    $expectedSid = if ($step.Account -eq 'Standard' -and $step.Integrity -eq 'Elevated') { $administrator.Sid } else { $account.Sid }
    $data = $step | Select-Object * -ExcludeProperty Script
    $data | Add-Member Hook ([bool]$step.Script)
    $data | Add-Member ExpectedSid $expectedSid
    $data | Add-Member Desktop $desktop
    $data | Add-Member Variables $variables
    $json = $data | ConvertTo-Json -Depth 100 -Compress -WarningAction Stop
    Invoke-Command -Session $session -ArgumentList $root,$output,$step.Id,$json -ScriptBlock {
        param($root,$output,$id,$json)
        $ErrorActionPreference = 'Stop'
        $null = New-Item -ItemType Directory -Path $output -Force
        $json | Set-Content -LiteralPath "$root\input\$id.json" -Encoding UTF8
    }
    $hostEvidence = Join-Path $directory "host-evidence/$($step.Id)"
    $null = New-Item -ItemType Directory -Path $hostEvidence -Force
    $prompts = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new()
    $result = [ordered]@{ Id = $step.Id; Account = $step.Account; Status = 'Failed'; FailureKind = 'Infrastructure'; TaskExitCode = $null; Guest = $null; Wizard = $null; Prompts = $null; Error = $null }
    $virtual = Get-VirtualComputer $id
    $command = "& '$root\input\guest\Invoke-VmStep.ps1' -Root '$root' -StepId '$($step.Id)' -OutputPath '$output'; " + 'exit $LASTEXITCODE'
    $level = 'Limited'
    $elevatedAccount = @()
    if ($step.Integrity -eq 'Elevated') {
        if ($step.Account -eq 'Administrator') { $level = 'Highest' }
        else {
            $elevatedAccount = @($administrator.Name)
            $inner = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
            $command = '$p = Start-Process powershell.exe -ArgumentList "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand <payload>" -WindowStyle Hidden -Verb RunAs -PassThru -ErrorAction Stop; $p.WaitForExit(); exit $p.ExitCode'
            $command = $command.Replace('<payload>',$inner)
        }
    }
    try {
        $initial = Invoke-Command -Session $session -ArgumentList $desktop -ScriptBlock {
            param($n) @(Get-CimInstance Win32_Process -Filter "Name='consent.exe' AND SessionId=$n").Count
        }
        if ($initial) { throw 'The fixture already has an elevation prompt.' }
        if ($step.WizardButtons.Count) {
            $wizardCommand = "& '$root\input\guest\Invoke-MsiWizard.ps1' -StepData '$root\input\$($step.Id).json' -OutputPath '$output'; " + 'exit $LASTEXITCODE'
            Start-GuestTask $session "$name-wizard" $account.Name $level $wizardCommand ($step.TimeoutSeconds + 15)
        }
        if ($step.LaunchSearch) {
            $watchCommand = "& '$root\input\guest\Watch-StartMenu.ps1' -OutputPath '$output' -Desktop $desktop -TimeoutSeconds $($step.TimeoutSeconds) -StepData '$root\input\$($step.Id).json'"
            Start-GuestTask $session "$name-start" $account.Name Limited $watchCommand ($step.TimeoutSeconds + 15)
        }
        Start-GuestTask $session $name $account.Name $level $command ($step.TimeoutSeconds + 15) $elevatedAccount
        $state = $null
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $completed = $null
        $launched = -not $step.LaunchSearch
        $launchPhase = 'Ready'
        $searchAttempts = 0
        $searchTimer = [Diagnostics.Stopwatch]::new()
        $settled = $false
        $wizardCheck = [Diagnostics.Stopwatch]::StartNew()
        while ($timer.Elapsed.TotalSeconds -lt $step.TimeoutSeconds) {
            $state = Get-GuestStepState $session $name $desktop $output
            if ($step.WizardButtons.Count -and $wizardCheck.Elapsed.TotalSeconds -ge 2) {
                # A wizard that gave up leaves its installer waiting on a page nobody will answer.
                $wizardCheck.Restart()
                $wizardFault = Invoke-Command -Session $session -ArgumentList $output -ScriptBlock {
                    param($path) $file = "$path\wizard.json"
                    if (Test-Path -LiteralPath $file) { $wizard = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json; if ($wizard.Status -ne 'Passed') { "$($wizard.Error)" } }
                }
                if ($wizardFault) { throw "MSI wizard control task failed. $wizardFault" }
            }
            $active = @($state.Prompts)
            if ($active.Count -gt 1) { throw 'Multiple simultaneous elevation prompts have ambiguous focus.' }
            if ($active.Count -eq 1 -and $seen.Add($active[0])) {
                $decision = Get-PromptDecision $step.PromptAnswers $prompts.Count
                $ordinal = $prompts.Count + 1
                $prompts.Add([ordered]@{ Ordinal = $ordinal; Answer = $decision.Answer; Expected = $decision.Expected })
                Show-BackgroundPrompt $session $virtual "$name-prompt" $root $output $account.Name $desktop $ordinal
                Wait-PromptFrame $session $virtual $name $desktop $output $active[0] (Join-Path $hostEvidence "prompt-$ordinal.png")
                Send-PromptAnswer $virtual $decision.Answer $admin
                if (-not $decision.Expected) { $result.FailureKind = 'PromptMismatch'; throw "Unexpected elevation prompt $ordinal was cancelled." }
                continue
            }
            if ($active.Count -eq 0 -and -not $launched -and $state.Ready -and -not $state.Done) {
                switch ($launchPhase) {
                    'Ready' {
                        $searchAttempts++
                        Invoke-Command -Session $session -ArgumentList $output -ScriptBlock {
                            param($path)
                            Remove-Item -LiteralPath "$path\start-open","$path\search-open","$path\search-empty" -Force -ErrorAction SilentlyContinue
                            New-Item -ItemType File -Path "$path\watch-start" -Force | Out-Null
                        }
                        Send-VirtualKeys $virtual @(0x11,0x1B)
                        $launchPhase = 'Start'
                    }
                    'Start' {
                        if ($state.StartMenuReady) {
                            Send-VirtualText $virtual $step.LaunchSearch
                            $launchPhase = 'Search'
                        }
                    }
                    'Search' {
                        if ($state.SearchReady -and -not $searchTimer.IsRunning) { $searchTimer.Restart() }
                        if ($state.SearchEmpty) {
                            # A shortcut installed moments ago can be missing from the search index; close the pane and search again.
                            if ($searchAttempts -ge 5) { throw "Start search found no result for '$($step.LaunchSearch)' after $searchAttempts attempts." }
                            Send-VirtualKeys $virtual @(0x1B)
                            Invoke-Command -Session $session -ArgumentList $output -ScriptBlock {
                                param($path) Remove-Item -LiteralPath "$path\watch-start","$path\start-open","$path\search-open","$path\search-empty" -Force -ErrorAction SilentlyContinue
                            }
                            $searchTimer.Restart()
                            $launchPhase = 'Retry'
                        } elseif ($state.SearchReady -and $searchTimer.Elapsed.TotalSeconds -ge $StartSearchSettleSeconds) {
                            Send-VirtualKeys $virtual @(0x0D)
                            $launched = $true
                        }
                    }
                    'Retry' {
                        if ($searchTimer.Elapsed.TotalSeconds -ge $StartSearchRetrySeconds) { $searchTimer.Reset(); $launchPhase = 'Ready' }
                    }
                }
            }
            if ($active.Count -eq 0 -and $state.Done) {
                $result.TaskExitCode = $state.Code
                if (-not $completed) { $completed = [Diagnostics.Stopwatch]::StartNew() }
                $wait = if ($prompts.Count -eq $step.PromptAnswers.Count) { 2 } else { $step.PromptWaitSeconds }
                if ($completed.Elapsed.TotalSeconds -ge $wait) { $settled = $true; break }
            }
            Start-Sleep -Milliseconds 350
        }
        if (-not $settled) {
            try { Save-GuestStepDiagnostics $session $output $account.Name $desktop ([int]$timer.Elapsed.TotalSeconds + 60) (Join-Path $hostEvidence 'timeout.json') }
            catch { $result.DiagnosticsError = $_.Exception.Message }
            if (-not $launched) { throw "Start-menu launch timed out in the '$launchPhase' phase." }
            $detail = if ($state) {
                $started = if ($state.Ready) { 'yes' } else { 'no' }
                " Task state: $($state.State); last result: 0x$('{0:X}' -f [uint32]$state.Code); step script started: $started."
            }
            throw "The interactive step timed out.$detail"
        }
        if (-not $launched) { throw 'The task ended before its Start search ran.' }
        if ($prompts.Count -ne $step.PromptAnswers.Count) {
            $result.FailureKind = 'PromptMismatch'
            throw "Expected $($step.PromptAnswers.Count) prompts, observed $($prompts.Count)."
        }
        $result.Guest = Invoke-Command -Session $session -ArgumentList $output -ScriptBlock {
            param($path) Get-Content -LiteralPath "$path\result.json" -Raw -ErrorAction Stop | ConvertFrom-Json
        }
        if ($result.TaskExitCode -ne 0 -or $result.Guest.Status -ne 'Passed') {
            $result.FailureKind = if ($result.Guest.PSObject.Properties['AssertionFailed'] -and $result.Guest.AssertionFailed) { 'Assertion' } else { 'GuestFailure' }
            throw "Guest action failed. Task exit: $($result.TaskExitCode). $($result.Guest.Error)"
        }
        if ($step.WizardButtons.Count) {
            $wizardState = Get-GuestStepState $session "$name-wizard" $desktop $output
            $result.Wizard = Invoke-Command -Session $session -ArgumentList $output -ScriptBlock {
                param($path) Get-Content -LiteralPath "$path\wizard.json" -Raw -ErrorAction Stop | ConvertFrom-Json
            }
            if (-not $wizardState.Done -or $wizardState.Code -ne 0 -or $result.Wizard.Status -ne 'Passed') {
                throw "MSI wizard control task failed. $($result.Wizard.Error)"
            }
        }
        $result.Status = 'Passed'
        $result.FailureKind = $null
    } catch {
        $result.Error = $_.Exception.Message
        $result.ErrorDetail = [ordered]@{
            ExceptionType = $_.Exception.GetType().FullName
            FullyQualifiedErrorId = $_.FullyQualifiedErrorId
            ScriptStackTrace = $_.ScriptStackTrace
            PositionMessage = $_.InvocationInfo.PositionMessage
        }
        try { Save-VirtualScreen $virtual (Join-Path $hostEvidence 'failure.png') }
        catch { $result.ScreenshotError = $_.Exception.Message }
    } finally {
        $result.Prompts = @($prompts.ToArray())
        try {
            try { Stop-GuestTask $session $name }
            finally {
                try { if ($step.WizardButtons.Count) { Stop-GuestTask $session "$name-wizard" } }
                finally { if ($step.LaunchSearch) { Stop-GuestTask $session "$name-start" } }
            }
        }
        catch {
            $result.Status = 'Failed'
            if (-not $result.FailureKind) { $result.FailureKind = 'Infrastructure' }
            $result.CleanupError = $_.Exception.Message
        }
        Write-Output ([pscustomobject]$result)
    }
}
