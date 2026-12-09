function Get-ScenarioTarget([string]$name, [string]$checkpoint) {
    foreach ($command in 'Get-VM','Get-VMSnapshot','Restore-VMSnapshot','Start-VM','New-PSSession') {
        Get-Command $command -ErrorAction Stop | Out-Null
    }
    if (-not (Get-Command New-PSSession).Parameters.ContainsKey('VMId')) { throw 'PowerShell Direct is unavailable.' }
    $vm = Get-VM -Name $name
    if (@($vm).Count -ne 1 -or $vm.Name -ne $name) { throw 'Supply the exact name of a single VM.' }
    $snapshot = Get-VMSnapshot -VM $vm -Name $checkpoint
    if (@($snapshot).Count -ne 1 -or $snapshot.Name -ne $checkpoint) { throw 'Supply the exact name of a single checkpoint.' }
    [pscustomobject]@{ VM = $vm; Snapshot = $snapshot }
}

function Get-GuestFixture($session, [string]$admin, [string]$standard, [bool]$requireProfiles = $true) {
    Invoke-Command -Session $session -ArgumentList $admin,$standard,$requireProfiles -ScriptBlock {
        param($admin,$standard,$requireProfiles)
        $ErrorActionPreference = 'Stop'
        if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -lt 1) {
            throw 'The guest PowerShell Direct endpoint must use Windows PowerShell 5.1.'
        }
        $logon = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        if ($logon.AutoAdminLogon -eq '1' -or $logon.PSObject.Properties['DefaultPassword']) {
            throw 'The fixture has automatic sign-in or a saved Winlogon password.'
        }
        $uac = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
        if ($uac.EnableLUA -ne 1 -or $uac.PromptOnSecureDesktop -ne 1 -or $uac.ConsentPromptBehaviorAdmin -ne 5 -or $uac.ConsentPromptBehaviorUser -ne 3) {
            throw 'The fixture requires the default Windows UAC prompts on the secure desktop.'
        }
        $adminGroup = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
        $admins = @(Get-LocalGroupMember -SID $adminGroup | ForEach-Object { $_.SID.Value })
        $profiles = @(Get-CimInstance Win32_UserProfile)
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        try { $connectionSid = $identity.User.Value } finally { $identity.Dispose() }
        $accounts = @{}
        foreach ($role in 'Administrator','Standard') {
            $name = if ($role -eq 'Administrator') { $admin } else { $standard }
            if (-not $name) { continue }
            $user = Get-LocalUser -Name $name
            if (-not $user.Enabled -or $user.SID.Value.EndsWith('-500')) { throw "Invalid fixture account '$name'." }
            if (($admins -contains $user.SID.Value) -ne ($role -eq 'Administrator')) {
                throw "Fixture account '$name' has the wrong Administrators group membership."
            }
            if ($role -eq 'Administrator' -and $user.SID.Value -ne $connectionSid) {
                throw 'PowerShell Direct connected as a different user from the local fixture administrator.'
            }
            $profile = $profiles | Where-Object SID -eq $user.SID.Value | Select-Object -First 1
            $initialized = $profile -and (Test-Path -LiteralPath (Join-Path $profile.LocalPath 'AppData\Local\Microsoft\Windows\Explorer'))
            if ($requireProfiles -and -not $initialized) { throw "Fixture account '$name' must complete its first desktop sign-in." }
            $accounts[$role] = @{ Name = $user.Name; Sid = $user.SID.Value; DesktopProfileReady = [bool]$initialized }
        }
        if (-not ('AutomationConsole' -as [type])) {
            Add-Type @'
using System.Runtime.InteropServices;
public static class AutomationConsole {
    [DllImport("kernel32.dll")] public static extern uint WTSGetActiveConsoleSessionId();
}
'@
        }
        $console = [AutomationConsole]::WTSGetActiveConsoleSessionId()
        $shells = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe' AND SessionId>0")
        if (@($shells | Where-Object SessionId -ne $console).Count) { throw 'A non-console desktop is signed in. Sign it out before using the fixture.' }
        $os = Get-CimInstance Win32_OperatingSystem
        $version = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        [pscustomobject]@{
            Computer = $env:COMPUTERNAME; Caption = $os.Caption; Build = "$($os.BuildNumber).$($version.UBR)"
            PowerShell = "$($PSVersionTable.PSVersion)"; Accounts = $accounts
            ConsoleSessionId = if ($console -ne [uint32]::MaxValue) { $console }
        }
    }
}

function Confirm-GuestLogon($session, [pscredential]$credential) {
    Invoke-Command -Session $session -ArgumentList $credential.UserName,$credential.Password -ScriptBlock {
        param($name,$secret)
        $ErrorActionPreference = 'Stop'
        if (-not ('AutomationLogon' -as [type])) {
            Add-Type @'
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class AutomationLogon {
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool LogonUser(string user, string domain, string password, int logonType, int provider, out SafeFileHandle token);
}
'@
        }
        $token = $null
        $password = [pscredential]::new($name,$secret).GetNetworkCredential().Password
        if (-not [AutomationLogon]::LogonUser($name,$env:COMPUTERNAME,$password,2,0,[ref]$token)) {
            $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            if ($token) { $token.Dispose() }
            throw "Interactive logon verification for '$name' failed with Windows error $code."
        }
        $token.Dispose()
    }
}
