# Host-only simulation: never touches a real VM or interactive desktop.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../internal/SessionTransition.ps1')
$scratchTransition = Join-Path ([IO.Path]::GetTempPath()) ('transition-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $scratchTransition
try {
    & {
        function Invoke-Command { param($Session,$ArgumentList,$ScriptBlock)
            if ($ScriptBlock.ToString() -like '*transition-ready.json*') { return $script:intent }
            if ($ScriptBlock.ToString() -like '*transition-click.json*') { return [pscustomobject]@{Action=$(if($script:case -eq 'WrongReceipt') {'Shutdown'} else {$script:intent.Action});TriggeredUtc=$script:triggered} }
            $script:released++
            $script:triggered=[datetimeoffset]::UtcNow.ToString('o')
        }
        function Get-GuestTransitionState {
            $script:reads++
            [pscustomobject]@{ Boot= $(if ($script:reads -gt 1 -and $script:case -in 'Restart','SignOutReboot') {'new'} else {'old'})
                LogonExists=($script:case -ne 'AbsentLogon' -and ($script:reads -eq 1 -or $script:case -notin 'SignOut','WrongReceipt'))
                TerminalLogoff=$(if ($script:reads -gt 1 -and $script:case -in 'SignOut','RetainedLogon','WrongReceipt') {
                    [pscustomobject]@{EventId=23;SessionId=1;Sid='SID';Utc=[datetimeoffset]::UtcNow.ToString('o')}
                } else {$null}) }
        }
        function Get-VM { [pscustomobject]@{State=$(if ($script:released -and $script:case -eq 'Shutdown' -and -not $script:started) {'Off'} else {'Running'})} }
        function Start-VM { param([Parameter(Mandatory)]$VM)
            if ($script:case -ne 'Shutdown') { throw 'Host must never start/restart a VM to qualify sign-out or restart.' }
            $script:started++
        }
        function Open-GuestSession { $script:opened++; [pscustomobject]@{State='Opened'} }
        function Remove-PSSession {}
        function Start-Sleep { throw 'Unexpected wait in deterministic transition case.' }
        foreach ($case in 'SignOut','RetainedLogon','Restart','Shutdown','Stale','WrongSid','WrongAction','AbsentLogon','MissingTerminalSession','Timeout','SignOutReboot','WrongReceipt') {
            $script:case=$case; $script:reads=0; $script:released=0; $script:started=0; $script:opened=0
            $action = if ($case -in 'SignOut','Restart','Shutdown') {$case} else {'SignOut'}
            $script:intent=[pscustomobject]@{Action=$action;Identity=[pscustomobject]@{sid='SID';logon='1234';boot='old';terminalSession=1};Prepared=[datetimeoffset]::UtcNow.ToString('o')}
            if ($case -eq 'MissingTerminalSession') {$script:intent.Identity.PSObject.Properties.Remove('terminalSession')}
            if ($case -eq 'Stale') {$script:intent.Prepared=[datetimeoffset]::UtcNow.AddHours(-1).ToString('o')}
            if ($case -eq 'WrongSid') {$script:intent.Identity.sid='OTHER'}
            if ($case -eq 'WrongAction') {$script:intent.Action='Shutdown'}
            $timeout = if ($case -eq 'Timeout') {0} else {5}
            $failed=$false
            try { $null=Complete-GuestSessionEnd ([pscustomobject]@{State='Opened'}) 'vm' 'cred' 'guest/output' $scratchTransition $action 'SID' $timeout }
            catch {$failed=$true; $errorMessage=$_.Exception.Message}
            if ($case -in 'SignOut','RetainedLogon','Restart','Shutdown') {
                if ($failed) {throw "$case failed: $errorMessage"}
                $proof=Get-Content (Join-Path $scratchTransition 'session-transition.json') -Raw | ConvertFrom-Json
                if ($proof.Status -ne 'Passed' -or $script:released -ne 1) {throw "$case did not record qualified proof"}
                if ($case -eq 'Shutdown' -and ($script:started -ne 1 -or $script:opened -ne 1)) {throw 'Shutdown must start only after Off and reconnect for evidence.'}
            } elseif (-not $failed) {throw "$case was accepted"}
            if ($case -eq 'WrongReceipt' -and $errorMessage -ne 'Transition lacks a matching action receipt after host release.') {throw "Wrong receipt accepted the wrong failure: $errorMessage"}
            if ($case -eq 'Timeout' -and $errorMessage -notlike '*not observed within*') {throw "Timeout did not exercise the observation deadline: $errorMessage"}
            if ($case -eq 'SignOutReboot' -and $errorMessage -ne 'Sign out rebooted the VM.') {throw "Sign out accepted the wrong failure: $errorMessage"}
            if ($case -in 'Stale','WrongSid','WrongAction','AbsentLogon','MissingTerminalSession' -and $script:released) {throw "$case released the action before validating it"}
        }
    }
    & {
        # Exercise the actual guest XML/account/time filter, not the state mock above.
        function Invoke-Command { param($Session,$ArgumentList,$ScriptBlock)
            $transported = [Management.Automation.PSSerializer]::Deserialize(
                [Management.Automation.PSSerializer]::Serialize($ArgumentList))
            & $ScriptBlock @transported
        }
        function Get-CimInstance { [pscustomobject]@{LastBootUpTime=[datetime]::UtcNow} }
        function Get-WinEvent { param($FilterHashtable,$ErrorAction)
            if ($FilterHashtable.Id -ne 23) {throw 'Expected native successful-logoff event 23.'}
            $event=[pscustomobject]@{Id=23;RecordId=42;TimeCreated=$script:eventTime;Xml=$script:eventXml}
            $event | Add-Member -MemberType ScriptMethod -Name ToXml -Value { $this.Xml } -PassThru
        }
        $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
        $sid=$identity.User.Value
        $account=[Security.SecurityElement]::Escape($identity.Name)
        $released=[datetimeoffset]::UtcNow
        foreach ($case in 'Matching','OtherSession','OtherAccount','BeforeRelease') {
            $sessionId=if($case -eq 'OtherSession'){2}else{1}
            $user=if($case -eq 'OtherAccount'){'NT AUTHORITY\SYSTEM'}else{$account}
            $script:eventTime=if($case -eq 'BeforeRelease'){$released.UtcDateTime.AddSeconds(-1)}else{$released.UtcDateTime.AddSeconds(1)}
            $script:eventXml="<Event><UserData><EventXML xmlns='Event_NS'><User>$user</User><SessionID>$sessionId</SessionID></EventXML></UserData></Event>"
            $state=Get-GuestTransitionState $null '1234' 1 $sid $released
            if ([bool]$state.TerminalLogoff -ne ($case -eq 'Matching')) {throw "Native logoff event filter accepted wrong result: $case"}
        }
    }
    Write-Host 'Session transition checks passed.'
} finally { Remove-Item -LiteralPath $scratchTransition -Recurse -Force }
