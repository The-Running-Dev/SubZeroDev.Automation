#requires -Version 5.1
param(
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$StepId,
    [Parameter(Mandatory)][string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$result = [ordered]@{
    StepId = $StepId; Status = 'Failed'; NativeExitCode = $null; Error = $null
    AccountSid = $null; SessionId = $null; Elevated = $null; Observations = $null; AssertionFailed = $false
}
$transcribing = $false
try {
    $step = Get-Content -LiteralPath "$Root\input\$StepId.json" -Raw | ConvertFrom-Json
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $result.AccountSid = $identity.User.Value
        $result.Elevated = [Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally { $identity.Dispose() }
    $result.SessionId = (Get-Process -Id $PID).SessionId
    if ($result.SessionId -ne $step.Desktop -or $result.SessionId -eq 0 -or $result.AccountSid -ne $step.ExpectedSid -or $result.Elevated -ne ($step.Integrity -eq 'Elevated')) {
        throw 'The worker received an unexpected user, desktop session, or token.'
    }

    Start-Transcript -LiteralPath (Join-Path $OutputPath 'worker.log') | Out-Null
    $transcribing = $true
    $packageRoot = "$Root\input\packages"
    $context = [pscustomobject]@{
        Step = $step; OutputPath = $OutputPath; PackagesDirectory = $packageRoot
        Variables = $step.Variables
        PackagePath = if ($step.Package) { Join-Path $packageRoot $step.Package }
    }
    if ($step.Action -in 'UninstallMsi','AssertMsi') {
        . (Join-Path $PSScriptRoot 'WindowsInstaller.ps1')
        $productCode = if ($step.ProductCode) { $step.ProductCode } else { Get-MsiProductCode $context.PackagePath }
    }
    $nativeExit = 0
    $null = New-Item -ItemType File -Path (Join-Path $OutputPath 'ready')
    switch ($step.Action) {
        'InstallMsi' {
            $line = '/i "{0}" /l*v "{1}" {2}' -f $context.PackagePath,(Join-Path $OutputPath 'msi.log'),$step.Arguments
            $process = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList $line -PassThru
            $process.WaitForExit()
            $nativeExit = $process.ExitCode
        }
        'UninstallMsi' {
            $line = '/x {0} /l*v "{1}" {2}' -f $productCode,(Join-Path $OutputPath 'msi.log'),$step.Arguments
            $process = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList $line -PassThru
            $process.WaitForExit()
            $nativeExit = $process.ExitCode
        }
        'RunPackage' {
            $options = @{ FilePath = $context.PackagePath; PassThru = $true }
            if ($step.Arguments) { $options.ArgumentList = $step.Arguments }
            $process = Start-Process @options
            $process.WaitForExit()
            $nativeExit = $process.ExitCode
        }
        'ApplyUpdate' {
            . (Join-Path $PSScriptRoot 'Velopack.ps1')
            $result.Observations = [ordered]@{}
            $nativeExit = Invoke-ApplyUpdate $step $context.PackagePath (Join-Path $OutputPath 'velopack.log') $result.Observations
        }
        'AssertMsi' {
            $products = @(Get-InstalledMsi $productCode)
            $observed = @($products | ForEach-Object Context)
            $result.Observations = @{ ProductCode = $productCode; Contexts = $observed }
            if ($step.Context -eq 'Absent') {
                if ($observed.Count) {
                    $result.AssertionFailed = $true
                    throw "Product $productCode is present in context(s): $($observed -join ', ')."
                }
            } elseif ($observed.Count -ne 1 -or $observed[0] -ne $step.Context) {
                $result.AssertionFailed = $true
                throw "Expected $($step.Context) context for $productCode, observed: $($observed -join ', ')."
            }
            if ($step.InstallPath) {
                $path = [Environment]::ExpandEnvironmentVariables($step.InstallPath)
                $present = Test-Path -LiteralPath $path
                $result.Observations.Path = $path
                $result.Observations.PathPresent = $present
                if ($present -ne ($step.Context -ne 'Absent')) {
                    $result.AssertionFailed = $true
                    throw "Unexpected install path state at '$path'."
                }
            }
        }
    }
    $result.NativeExitCode = $nativeExit
    if ($step.Action -in 'InstallMsi','UninstallMsi','RunPackage','ApplyUpdate' -and $nativeExit -notin @($step.ExpectedExitCodes)) {
        $result.AssertionFailed = $true
        throw "Expected native exit code $($step.ExpectedExitCodes -join ' or '), got $nativeExit."
    }
    if ($step.Action -eq 'ApplyUpdate') {
        $failure = Get-ApplyUpdateFailure $step $result.Observations
        if ($failure) {
            $result.AssertionFailed = $true
            throw $failure
        }
    }
    if ($step.PSObject.Properties['Assertions'] -and $step.Assertions.Count) {
        . (Join-Path $PSScriptRoot 'StateAssertions.ps1')
        $timer = [Diagnostics.Stopwatch]::StartNew()
        do {
            $checks = @(foreach ($check in $step.Assertions) { Measure-GuestAssertion $check $step.Desktop })
            $failed = @($checks | Where-Object { -not $_.Passed })
            if (-not $failed.Count -or $timer.Elapsed.TotalSeconds -ge $step.AssertionWaitSeconds) { break }
            Start-Sleep -Milliseconds 250
        } while ($true)
        $result.Assertions = $checks
        if ($failed.Count) {
            $result.AssertionFailed = -not $failed[0].Error
            throw "State assertion failed: $($failed[0].Type) '$($failed[0].Target)'. See the assertion results."
        }
    }
    if ($step.Hook) {
        . (Join-Path $PSScriptRoot 'Desktop.ps1')
        $observations = @(& (Join-Path $PSScriptRoot "$StepId.hook.ps1") -Context $context)
        if ($observations.Count) { $result.HookObservations = $observations }
    }
    $result.Status = 'Passed'
} catch { $result.Error = $_.Exception.Message }
finally {
    if ($transcribing) { Stop-Transcript | Out-Null }
    $temp = Join-Path $OutputPath 'result.partial'
    $result | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $temp -Encoding UTF8
    Move-Item -LiteralPath $temp -Destination (Join-Path $OutputPath 'result.json')
}
if ($result.Status -eq 'Passed') { exit 0 }
exit 1
