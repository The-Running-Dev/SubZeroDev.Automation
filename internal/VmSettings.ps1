# Host settings for the VM scripts. vm.defaults.json beside the scripts describes the Hyper-V host;
# a parameter passed on the command line always wins over it, and it wins over the built-in default.
# Credentials never go in it.
. (Join-Path $PSScriptRoot 'Settings.ps1')

$vmDefaultsPath = Join-Path (Split-Path $PSScriptRoot) 'vm.defaults.json'
$vmDefaultFields = @('SchemaVersion', 'VMName', 'Checkpoint', 'ResultsDirectory')

# Reads and checks vm.defaults.json. Returns only the fields it sets; a missing file sets none.
function Read-VmDefault([string]$Path = $vmDefaultsPath) {
    $values = @{}
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $values }
    $data = Read-JsonFile $Path $vmDefaultFields
    foreach ($name in $vmDefaultFields | Where-Object { $_ -ne 'SchemaVersion' -and $data.Contains($_) }) {
        $values[$name] = Get-Setting $data $name $Path
    }
    $values
}

# The value of one setting: the parameter when it was passed, else vm.defaults.json, else BuiltIn.
function Get-VmSetting([Collections.IDictionary]$Bound, [Collections.IDictionary]$Defaults, [string]$Name, $BuiltIn) {
    if ($Name -in $Bound.Keys) { return $Bound[$Name] }
    if ($Defaults.Contains($Name)) { return $Defaults[$Name] }
    $BuiltIn
}
