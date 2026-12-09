function Measure-GuestAssertion($Check, [int]$Desktop) {
    $path = if ($Check.PSObject.Properties['Path']) { [Environment]::ExpandEnvironmentVariables($Check.Path) }
    $label = if ($path) { $path } else { $Check.Name }
    $expected = if ($Check.PSObject.Properties['Value']) { $Check.Value } else { $Check.State }
    $observed = $null
    $match = $false
    $errorText = $null
    try {
        switch ($Check.Type) {
            'File' {
                $observed = if (Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop) { 'Present' } else { 'Absent' }
                $match = $observed -ceq $expected
            }
            'FileVersion' {
                $observed = (Get-Item -LiteralPath $path -ErrorAction Stop).VersionInfo.FileVersion
                $match = $null -ne $observed -and $observed -ceq $expected
            }
            'RegistryValue' {
                $label = "$path [$($Check.Name)]"
                $item = Get-Item -LiteralPath $path -ErrorAction Stop
                $observed = $item.GetValue($Check.Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                if ($expected -is [string]) { $match = $observed -is [string] -and $observed -ceq $expected }
                else { $match = ($observed -is [int] -or $observed -is [long]) -and $observed -eq $expected }
            }
            'Service' {
                $service = Get-Service -ErrorAction Stop | Where-Object Name -eq $Check.Name
                $observed = if ($service) { [string]$service.Status } else { 'Absent' }
                $match = $observed -ceq $expected
            }
            'Process' {
                $processes = @(Get-Process -Name $Check.Name -ErrorAction SilentlyContinue | Where-Object {
                    $_.ProcessName -eq $Check.Name -and $_.SessionId -eq $Desktop
                })
                $observed = if (@($processes | Where-Object MainWindowHandle -ne 0).Count) { 'Window' }
                    elseif ($processes.Count) { 'Present' } else { 'Absent' }
                $match = $observed -ceq $expected -or ($expected -eq 'Present' -and $observed -eq 'Window')
            }
        }
    } catch { $errorText = $_.Exception.Message }
    [pscustomobject]@{ Type = $Check.Type; Target = $label; Expected = $expected; Actual = $observed; Passed = $match; Error = $errorText }
}
