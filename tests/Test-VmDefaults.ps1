#requires -Version 7.6
# Checks how the VM scripts read vm.defaults.json, with fake Hyper-V cmdlets that only log their calls.
# Everything runs from a scratch copy of the scripts under the temp directory; no VM is touched. A run
# stops either at the elevation check or at the fake Get-VM, which finds no VM, so each case holds
# whether or not the shell is elevated.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "automation-check-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $scratch
# A copy of the scripts, so each case can write its own vm.defaults.json beside them.
$automation = New-Item -ItemType Directory -Path (Join-Path $scratch 'automation')
foreach ($name in 'Invoke-VmScenario.ps1', 'Test-VmFixture.ps1', 'New-VmFixture.ps1', 'vm.defaults.json') {
    Copy-Item -LiteralPath (Join-Path $root $name) -Destination $automation
}
foreach ($folder in 'internal', 'guest', 'examples') {
    Copy-Item -LiteralPath (Join-Path $root $folder) -Destination $automation -Recurse
}
$defaults = Join-Path $automation 'vm.defaults.json'
$committedDefaults = Get-Content -LiteralPath $defaults -Raw
$stubs = New-Item -ItemType Directory -Path (Join-Path $scratch 'stubs')

# Hyper-V cmdlets that append each call to hyperv.txt under STUB_LOG. Get-VM finds no VM.
Set-Content -LiteralPath (Join-Path $stubs 'FakeHyperV.psm1') -Value @'
function Write-StubCall([string]$Name, $Arguments) {
    Add-Content -LiteralPath (Join-Path $env:STUB_LOG 'hyperv.txt') -Value "$Name $($Arguments -join ' ')"
}
foreach ($name in 'Get-VM', 'Get-VMSnapshot', 'Restore-VMSnapshot', 'Start-VM', 'Stop-VM', 'Checkpoint-VM', 'New-VM',
    'Remove-VM', 'Get-VMSwitch', 'Set-VMProcessor', 'Set-VMMemory', 'Add-VMDvdDrive', 'Get-DiskImage', 'Mount-DiskImage') {
    $null = New-Item -Path "Function:script:$name" -Value ([scriptblock]::Create("Write-StubCall '$name' `$args"))
}
Export-ModuleMember -Function *
'@
# Runs a script with options read from a JSON file. A credential option holds the user name.
Set-Content -LiteralPath (Join-Path $stubs 'Invoke-Stubbed.ps1') -Value @'
param([string]$Script, [string]$OptionsPath)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'FakeHyperV.psm1')
$options = Get-Content -LiteralPath $OptionsPath -Raw | ConvertFrom-Json -AsHashtable
foreach ($name in 'AdminCredential', 'StandardCredential') {
    if ($options.ContainsKey($name)) {
        $options[$name] = [pscredential]::new($options[$name], (ConvertTo-SecureString 'not-a-secret' -AsPlainText -Force))
    }
}
# The message alone, so a long one is not wrapped to the console width.
try { & $Script @options }
catch { [Console]::Error.WriteLine("ERROR: $($_.Exception.Message)"); exit 1 }
'@

function New-Folder([string]$Name) {
    $path = Join-Path $scratch "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Path $path | Out-Null
    $path
}

# An app folder with a one-step administrator scenario at windows-vm.json.
function New-App {
    $app = New-Folder 'app'
    Copy-Item -LiteralPath (Join-Path $root 'examples' 'smoke.ps1') -Destination $app
    $scenario = [ordered]@{
        SchemaVersion = 1; Name = 'Defaults check'
        Steps = @([ordered]@{ Id = 'admin-desktop'; Account = 'Administrator'; Action = 'Script'; Script = 'smoke.ps1' })
    }
    ConvertTo-Json -InputObject $scenario -Depth 5 | Set-Content -LiteralPath (Join-Path $app 'windows-vm.json')
    $app
}

# Runs Script from the app folder. Defaults is written to vm.defaults.json; $null leaves no file there.
function Invoke-Stubbed {
    param([string]$Script, [string]$App, [Collections.IDictionary]$Options, $Defaults)
    if ($null -eq $Defaults) { Remove-Item -LiteralPath $script:defaults -ErrorAction SilentlyContinue }
    elseif ($Defaults -is [string]) { Set-Content -LiteralPath $script:defaults -Value $Defaults }
    else { ConvertTo-Json -InputObject $Defaults | Set-Content -LiteralPath $script:defaults }
    $log = New-Folder 'log'
    $optionsPath = Join-Path $log 'options.json'
    ConvertTo-Json -InputObject $Options | Set-Content -LiteralPath $optionsPath
    $env:STUB_LOG = $log
    try {
        $output = pwsh -NoProfile -NonInteractive -WorkingDirectory $App -File (Join-Path $stubs 'Invoke-Stubbed.ps1') `
            -Script (Join-Path $automation $Script) -OptionsPath $optionsPath 2>&1
        $calls = Join-Path $log 'hyperv.txt'
        [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Output   = ($output | Out-String)
            Calls    = (Test-Path -LiteralPath $calls) ? @(Get-Content -LiteralPath $calls) : @()
        }
    }
    finally { Remove-Item Env:STUB_LOG }
}

# Checks a refusal: a non-zero exit, the expected message, no Hyper-V call and no results folder.
function Assert-Refused($Result, [string]$Pattern, [string]$App, [string]$Case) {
    Assert ($Result.ExitCode -ne 0) "$Case was not refused: $($Result.Output)"
    Assert ($Result.Output -match $Pattern) "$Case was refused for another reason: $($Result.Output)"
    Assert ($Result.Calls.Count -eq 0) "$Case called Hyper-V: $($Result.Calls -join '; ')"
    Assert (-not (Test-Path -LiteralPath (Join-Path $App 'vm-results'))) "$Case created a results folder."
}

# A run goes no further than the elevation check or the fake Get-VM: nothing is restored or started.
function Assert-Stopped($Result, [string]$App, [string]$Case) {
    Assert ($Result.ExitCode -ne 0) "$Case did not stop: $($Result.Output)"
    Assert ($Result.Output -match 'must be elevated|exact name of a single VM') "$Case stopped for another reason: $($Result.Output)"
    Assert (-not ($Result.Calls -match '^(Restore-VMSnapshot|Start-VM|New-VM|Checkpoint-VM)')) "$Case changed a VM: $($Result.Calls -join '; ')"
}

$runOptions = @{ AdminCredential = 'TestAdmin'; DisposableVm = $true }
$checks = 0
try {
    # An unknown top-level scenario field is an error, even in validation mode.
    $app = New-App
    $path = Join-Path $app 'windows-vm.json'
    $scenario = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
    $scenario['Stepz'] = @()
    ConvertTo-Json -InputObject $scenario -Depth 5 | Set-Content -LiteralPath $path
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app @{ ValidateOnly = $true } $committedDefaults
    Assert-Refused $result "unknown field 'Stepz'" $app 'An unknown scenario field'
    $checks++

    # A misspelled field name in another case is an unknown field too.
    $app = New-App
    $path = Join-Path $app 'windows-vm.json'
    $text = (Get-Content -LiteralPath $path -Raw).Replace('"Name"', '"name"')
    Set-Content -LiteralPath $path -Value $text
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app @{ ValidateOnly = $true } $committedDefaults
    Assert-Refused $result "unknown field 'name'" $app 'A wrongly cased scenario field'
    $checks++

    # Validation needs no VM settings and leaves Hyper-V alone.
    $app = New-App
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app @{ ValidateOnly = $true } $null
    Assert ($result.ExitCode -eq 0 -and $result.Output -match 'Defaults check') "Validation failed: $($result.Output)"
    Assert ($result.Calls.Count -eq 0) 'Validation called Hyper-V.'
    $checks++

    # With no -VMName and no VMName in vm.defaults.json, a run is refused before anything else.
    $app = New-App
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app $runOptions $null
    Assert-Refused $result 'No VM name\. Pass -VMName, or set VMName in .*vm\.defaults\.json' $app 'A run without a VM name'
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app (@{ Preflight = $true; AdminCredential = 'TestAdmin' }) $committedDefaults
    Assert-Refused $result 'No VM name' $app 'A preflight without a VM name'
    $checks++

    # vm.defaults.json supplies the VM, the checkpoint and the results folder, relative to the app folder.
    $app = New-App
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app $runOptions @{ SchemaVersion = 1; VMName = 'DefaultVm'; Checkpoint = 'base'; ResultsDirectory = 'evidence' }
    Assert ($result.Output -match [regex]::Escape("VM 'DefaultVm', checkpoint 'base', results under $(Join-Path $app 'evidence')")) "The defaults were not used: $($result.Output)"
    Assert-Stopped $result $app 'A run from the defaults'
    $checks++

    # A parameter wins over vm.defaults.json.
    $app = New-App
    $options = $runOptions + @{ VMName = 'ParamVm'; Checkpoint = 'other'; ResultsDirectory = 'param-results' }
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app $options @{ SchemaVersion = 1; VMName = 'DefaultVm'; Checkpoint = 'base'; ResultsDirectory = 'evidence' }
    Assert ($result.Output -match [regex]::Escape("VM 'ParamVm', checkpoint 'other', results under $(Join-Path $app 'param-results')")) "The parameters did not win: $($result.Output)"
    Assert-Stopped $result $app 'A run with parameters'
    $checks++

    # Without either, the checkpoint is clean and the results go to vm-results; ~ is the home folder.
    $app = New-App
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app ($runOptions + @{ VMName = 'ParamVm' }) $null
    Assert ($result.Output -match [regex]::Escape("checkpoint 'clean', results under $(Join-Path $app 'vm-results')")) "The built-in defaults were not used: $($result.Output)"
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app ($runOptions + @{ VMName = 'ParamVm' }) @{ SchemaVersion = 1; ResultsDirectory = '~/vm-evidence' }
    Assert ($result.Output -match [regex]::Escape("results under $(Join-Path $HOME 'vm-evidence')")) "~ was not expanded: $($result.Output)"
    $checks++

    # The committed vm.defaults.json is valid and names the clean checkpoint.
    $app = New-App
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app (@{ Preflight = $true; AdminCredential = 'TestAdmin'; VMName = 'ParamVm' }) $committedDefaults
    Assert ($result.Output -match "VM 'ParamVm', checkpoint 'clean'") "The committed defaults were not read: $($result.Output)"
    Assert-Stopped $result $app 'A preflight from the committed defaults'
    $checks++

    # A broken vm.defaults.json is refused with the file and the field named, before any VM call.
    $app = New-App
    $cases = @(
        @{ Defaults = '{ "SchemaVersion": 1, "VmName": "Typo" }'; Pattern = "vm\.defaults\.json has an unknown field 'VmName'\. Known fields: SchemaVersion, VMName" }
        @{ Defaults = @{ SchemaVersion = 1; Password = 'x' }; Pattern = "unknown field 'Password'" }
        @{ Defaults = @{ SchemaVersion = '1'; VMName = 'DefaultVm' }; Pattern = 'vm\.defaults\.json needs "SchemaVersion": 1' }
        @{ Defaults = @{ SchemaVersion = 1; VMName = '' }; Pattern = 'vm\.defaults\.json: VMName must be a non-empty string' }
        @{ Defaults = @{ SchemaVersion = 1; Checkpoint = 5 }; Pattern = 'Checkpoint must be a non-empty string' }
        @{ Defaults = '{ "SchemaVersion": 1, '; Pattern = 'vm\.defaults\.json is not valid JSON' }
    )
    foreach ($case in $cases) {
        $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app ($runOptions + @{ VMName = 'ParamVm' }) $case.Defaults
        Assert-Refused $result $case.Pattern $app "Defaults $($case.Pattern)"
    }
    $checks++

    # Settings never weaken a refusal: a run still needs -DisposableVm.
    $app = New-App
    $result = Invoke-Stubbed 'Invoke-VmScenario.ps1' $app @{ AdminCredential = 'TestAdmin'; DisposableVm = $false } @{ SchemaVersion = 1; VMName = 'DefaultVm' }
    Assert-Refused $result 'Use -DisposableVm for a run' $app 'A run without -DisposableVm'
    $checks++

    # Test-VmFixture reads the same settings and hands them to the runner.
    $fixtureOptions = @{ AdminCredential = 'TestAdmin'; StandardCredential = 'TestUser'; DisposableVm = $true }
    $app = New-App
    $result = Invoke-Stubbed 'Test-VmFixture.ps1' $app $fixtureOptions $null
    Assert-Refused $result 'No VM name\. Pass -VMName, or set VMName in .*vm\.defaults\.json' $app 'Qualification without a VM name'
    $result = Invoke-Stubbed 'Test-VmFixture.ps1' $app $fixtureOptions @{ SchemaVersion = 1; VMName = 'DefaultVm'; Checkpoint = 'base'; ResultsDirectory = 'evidence' }
    Assert ($result.Output -match [regex]::Escape("Qualifying VM 'DefaultVm' from checkpoint 'base', evidence under $(Join-Path $app 'evidence')")) "Qualification did not use the defaults: $($result.Output)"
    Assert ($result.Output -match "VM 'DefaultVm', checkpoint 'base'") "Qualification did not pass the defaults to the runner: $($result.Output)"
    Assert-Stopped $result $app 'Qualification from the defaults'
    Assert (-not (Test-Path -LiteralPath (Join-Path $app 'evidence'))) 'Qualification created its evidence folder before the preflight passed.'
    $result = Invoke-Stubbed 'Test-VmFixture.ps1' $app ($fixtureOptions + @{ VMName = 'ParamVm'; Checkpoint = 'other' }) @{ SchemaVersion = 1; VMName = 'DefaultVm'; Checkpoint = 'base' }
    Assert ($result.Output -match "Qualifying VM 'ParamVm' from checkpoint 'other'") "Qualification parameters did not win: $($result.Output)"
    Assert-Stopped $result $app 'Qualification with parameters'
    $checks++

    # Qualification still requires -DisposableVm, and a broken defaults file stops it before any VM call.
    $app = New-App
    $result = Invoke-Stubbed 'Test-VmFixture.ps1' $app (@{ AdminCredential = 'TestAdmin'; StandardCredential = 'TestUser'; DisposableVm = $false; VMName = 'ParamVm' }) $committedDefaults
    Assert-Refused $result 'requires -DisposableVm' $app 'Qualification without -DisposableVm'
    $result = Invoke-Stubbed 'Test-VmFixture.ps1' $app ($fixtureOptions + @{ VMName = 'ParamVm' }) @{ SchemaVersion = 1; Checkpoints = 'base' }
    Assert-Refused $result "unknown field 'Checkpoints'" $app 'Qualification with a broken defaults file'
    $checks++

    # New-VmFixture takes its build settings from vm.defaults.json; paths are relative to the current folder.
    # -WhatIf keeps an elevated run from building anything once its checks pass.
    $newOptions = @{ VMName = 'NewFixture01'; AdminCredential = 'TestAdmin'; StandardCredential = 'TestUser'; WhatIf = $true }
    $buildDefaults = @{
        SchemaVersion = 1; IsoPath = 'images/win11.iso'; FixtureDirectory = 'fixtures'; Edition = 'Windows 11 Enterprise'
        Checkpoint = 'base'; MemoryGiB = 16; DiskGiB = 128; Processors = 8
    }
    $app = New-App
    $null = New-Item -ItemType Directory -Path (Join-Path $app 'images'), (Join-Path $app 'fixtures')
    Set-Content -LiteralPath (Join-Path $app 'images' 'win11.iso') -Value 'not an image'
    $result = Invoke-Stubbed 'New-VmFixture.ps1' $app $newOptions $buildDefaults
    $expected = "Fixture 'NewFixture01' in $(Join-Path $app 'fixtures') from $(Join-Path $app 'images' 'win11.iso'), " +
        "edition 'Windows 11 Enterprise', checkpoint 'base', 16 GiB memory, 128 GiB disk, 8 processors, no network switch"
    Assert ($result.Output -match [regex]::Escape($expected)) "The fixture did not use the defaults: $($result.Output)"
    Assert ($result.Output -match 'from an elevated Windows Hyper-V host|What if:') "The fixture check stopped for another reason: $($result.Output)"
    Assert (-not ($result.Calls -match '^(New-VM|Mount-DiskImage|Checkpoint-VM)')) "The fixture check changed Hyper-V: $($result.Calls -join '; ')"
    Assert (-not (Test-Path -LiteralPath (Join-Path $app 'fixtures' 'NewFixture01'))) 'The fixture check created the fixture folder.'
    $checks++

    # Parameters win over vm.defaults.json, and the built-in sizes apply when neither sets them.
    $options = $newOptions + @{ MemoryGiB = 32; Edition = 'Windows 11 Pro'; SwitchName = 'Lab' }
    $result = Invoke-Stubbed 'New-VmFixture.ps1' $app $options $buildDefaults
    Assert ($result.Output -match "edition 'Windows 11 Pro', checkpoint 'base', 32 GiB memory, 128 GiB disk, 8 processors, switch 'Lab'") "The fixture parameters did not win: $($result.Output)"
    $result = Invoke-Stubbed 'New-VmFixture.ps1' $app $newOptions @{ SchemaVersion = 1; IsoPath = 'images/win11.iso'; FixtureDirectory = 'fixtures' }
    Assert ($result.Output -match "edition 'Windows 11 Pro', checkpoint 'clean', 8 GiB memory, 96 GiB disk, 4 processors") "The built-in fixture settings were not used: $($result.Output)"
    Assert (-not (Test-Path -LiteralPath (Join-Path $app 'fixtures' 'NewFixture01'))) 'The fixture check created the fixture folder.'
    $checks++

    # Missing paths and out-of-range sizes are refused before any Hyper-V call.
    $app = New-App
    $cases = @(
        @{ Defaults = $null; Pattern = 'No ISO\. Pass -IsoPath, or set IsoPath in .*vm\.defaults\.json' }
        @{ Defaults = @{ SchemaVersion = 1; IsoPath = 'win11.iso' }; Pattern = 'No fixture folder\. Pass -FixtureDirectory' }
        @{ Defaults = @{ SchemaVersion = 1; IsoPath = 'win11.iso'; FixtureDirectory = '.'; MemoryGiB = 2 }; Pattern = 'MemoryGiB must be a whole number from 4 to 64' }
        @{ Defaults = @{ SchemaVersion = 1; IsoPath = 'win11.iso'; FixtureDirectory = '.'; DiskGiB = '96' }; Pattern = 'DiskGiB must be a whole number from 64 to 512' }
        @{ Defaults = @{ SchemaVersion = 1; IsoPath = 'win11.iso'; FixtureDirectory = '.'; Processors = 4.5 }; Pattern = 'Processors must be a whole number' }
        @{ Defaults = @{ SchemaVersion = 1; IsoPath = 'win11.iso'; FixtureDirectory = '.'; AdminPassword = 'x' }; Pattern = "unknown field 'AdminPassword'" }
    )
    foreach ($case in $cases) {
        $result = Invoke-Stubbed 'New-VmFixture.ps1' $app $newOptions $case.Defaults
        Assert-Refused $result $case.Pattern $app "Fixture defaults $($case.Pattern)"
    }
    $checks++

    Write-Host "VM defaults checks passed ($checks cases)."
}
finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
# The last refused run leaves a non-zero LASTEXITCODE, which a pwsh -Command host would report as failure.
exit 0
