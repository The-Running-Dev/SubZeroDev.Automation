Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
using System.Text;

public static class AutomationMsi
{
    [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern uint MsiEnumProductsExW(string product, string user, uint context, uint index,
        StringBuilder foundProduct, out uint foundContext, StringBuilder foundUser, ref uint foundUserSize);

    [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern uint MsiGetProductInfoExW(string product, string user, uint context, string property,
        StringBuilder value, ref uint valueSize);
}
'@

function Get-MsiProductCode([string]$path) {
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $database = $installer.GetType().InvokeMember('OpenDatabase','InvokeMethod',$null,$installer,@($path,0))
    $query = 'SELECT `Value` FROM `Property` WHERE `Property` = ''ProductCode'''
    $view = $database.GetType().InvokeMember('OpenView','InvokeMethod',$null,$database,@($query))
    try {
        $null = $view.GetType().InvokeMember('Execute','InvokeMethod',$null,$view,$null)
        $row = $view.GetType().InvokeMember('Fetch','InvokeMethod',$null,$view,$null)
        if (-not $row) { throw 'The input MSI has no ProductCode.' }
        $value = $row.GetType().InvokeMember('StringData','GetProperty',$null,$row,@(1))
        if ($value -notmatch '^\{[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\}$') { throw 'The input MSI has an invalid ProductCode.' }
        $value
    } finally { $null = $view.GetType().InvokeMember('Close','InvokeMethod',$null,$view,$null) }
}

function Get-InstalledMsi([string]$productCode) {
    # Enumerate the interactive account plus machine context.
    for ($index = 0; ; $index++) {
        $found = [Text.StringBuilder]::new(39)
        $sid = [Text.StringBuilder]::new(256)
        $capacity = [uint32]$sid.Capacity
        $context = [uint32]0
        $code = [AutomationMsi]::MsiEnumProductsExW($productCode, [NullString]::Value, 7, $index, $found, [ref]$context, $sid, [ref]$capacity)
        if ($code -eq 259) { break }
        if ($code -ne 0) { throw "MsiEnumProductsExW returned $code." }
        $user = if ($context -eq 4) { [NullString]::Value } else { $sid.ToString() }
        $state = [Text.StringBuilder]::new(16)
        $stateCapacity = [uint32]$state.Capacity
        # ProductState also distinguishes advertised products from installed ones.
        $code = [AutomationMsi]::MsiGetProductInfoExW($found.ToString(), $user, $context, 'State', $state, [ref]$stateCapacity)
        if ($code -ne 0) { throw "MsiGetProductInfoExW returned $code." }
        if ($state.ToString() -eq '5') {
            [pscustomobject]@{ ProductCode = $found.ToString(); Context = if ($context -eq 4) { 'Machine' } else { 'User' }; UserSid = $user }
        }
    }
}
