# A hook first prepares an independent interactive task and returns. Only after
# its normal, validated result is collected does the host release that task.
# No host reboot is permitted while qualifying the application's own action.
function Get-GuestTransitionState($Session, [string]$Logon) {
    Invoke-Command -Session $Session -ArgumentList $Logon -ScriptBlock {
        param($logon)
        [pscustomobject]@{
            Boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
            LogonExists = [bool](Get-CimInstance Win32_LogonSession -Filter "LogonId='$logon'")
        }
    }
}

function Complete-GuestSessionEnd($Session, $VmId, $Credential, [string]$OutputPath,
    [string]$HostEvidence, [string]$Action, [string]$Sid, [int]$TimeoutSeconds = 240) {
    $intent = Invoke-Command -Session $Session -ArgumentList $OutputPath -ScriptBlock {
        param($path)
        $ErrorActionPreference = 'Stop'
        if (Test-Path -LiteralPath "$path/transition-go") { throw 'Transition was already released.' }
        Get-Content -LiteralPath "$path/transition-ready.json" -Raw | ConvertFrom-Json
    }
    if ($Action -cnotin 'SignOut','Restart','Shutdown' -or $intent.Action -cne $Action -or
        $intent.Identity.sid -ne $Sid -or $intent.Identity.logon -notmatch '^\d+$' -or
        [datetimeoffset]$intent.Prepared -lt [datetimeoffset]::UtcNow.AddMinutes(-5) -or
        [datetimeoffset]$intent.Prepared -gt [datetimeoffset]::UtcNow.AddSeconds(5)) {
        throw 'Session transition intent does not match the current step/account or is stale.'
    }
    $baseline = Get-GuestTransitionState $Session $intent.Identity.logon
    if (-not $baseline.LogonExists -or $baseline.Boot -ne $intent.Identity.boot -or
        (Get-VM -Id $VmId).State -ne 'Running') { throw 'Session transition baseline is no longer current.' }
    $proof = [ordered]@{ Action=$Action; Sid=$Sid; Logon=$intent.Identity.logon; BootBefore=$baseline.Boot
        Released=[datetimeoffset]::UtcNow.ToString('o'); Status='Failed'; Observed=$null; Error=$null }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        Invoke-Command -Session $Session -ArgumentList $OutputPath -ScriptBlock {
            param($path) [IO.File]::WriteAllText("$path/transition-go", [datetimeoffset]::UtcNow.ToString('o'))
        }
        while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
            $state = (Get-VM -Id $VmId).State
            if ($Action -eq 'Shutdown' -and $state -eq 'Off') {
                # Starting it is recovery only, after the requested power-off is proved.
                $proof.Observed = 'VM Off'
                Start-VM -VM (Get-VM -Id $VmId) | Out-Null
                Remove-PSSession -Session $Session -ErrorAction SilentlyContinue
                $Session = Open-GuestSession $VmId $Credential
                $proof.Status = 'Passed'
                break
            }
            if ($state -eq 'Running') {
                try {
                    if ($Session.State -ne 'Opened') {
                        Remove-PSSession -Session $Session -ErrorAction SilentlyContinue
                        $Session = Open-GuestSession $VmId $Credential -TimeoutSeconds 10
                    }
                    $current = Get-GuestTransitionState $Session $intent.Identity.logon
                    if ($Action -eq 'Restart' -and $current.Boot -ne $baseline.Boot) {
                        $proof.Observed = $current.Boot; $proof.Status='Passed'; break
                    }
                    if ($Action -eq 'SignOut') {
                        if ($current.Boot -ne $baseline.Boot) { throw 'Sign out rebooted the VM.' }
                        if (-not $current.LogonExists) { $proof.Observed='Original logon session ended without reboot'; $proof.Status='Passed'; break }
                    }
                } catch {
                    if ($_.Exception.Message -eq 'Sign out rebooted the VM.') { throw }
                    # PowerShell Direct naturally disconnects during shutdown/restart.
                }
            }
            Start-Sleep -Seconds 2
        }
        if ($proof.Status -ne 'Passed') { throw "Application $Action was not observed within $TimeoutSeconds seconds." }
        $receipt=Invoke-Command -Session $Session -ArgumentList $OutputPath -ScriptBlock {
            param($path) Get-Content -LiteralPath "$path/transition-click.json" -Raw -ErrorAction Stop | ConvertFrom-Json
        }
        if ($receipt.Action -cne $Action -or [datetimeoffset]$receipt.TriggeredUtc -lt [datetimeoffset]$proof.Released -or
            [datetimeoffset]$receipt.TriggeredUtc -gt [datetimeoffset]::UtcNow.AddSeconds(5)) {
            $proof.Status='Failed'; throw 'Transition lacks a matching action receipt after host release.'
        }
        $proof['Trigger']=$receipt
    } catch { $proof.Status='Failed'; $proof.Error=$_.Exception.Message; throw }
    finally {
        $proof | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $HostEvidence 'session-transition.json')
        # Preserve evidence even when a failed transition left the guest powered off.
        if ((Get-VM -Id $VmId).State -eq 'Off') { Start-VM -VM (Get-VM -Id $VmId) | Out-Null }
    }
    $Session
}
