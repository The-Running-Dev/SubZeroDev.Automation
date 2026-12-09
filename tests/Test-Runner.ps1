#requires -Version 7.6
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'internal/Scenario.ps1')
. (Join-Path $root 'internal/HyperV.ps1')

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

    $valid = & (Join-Path $root 'Invoke-VmScenario.ps1') -ScenarioPath (Join-Path $root 'examples/smoke.psd1') -ValidateOnly
    Assert ($valid.StepIds.Count -eq 2) 'The public validation command did not return both smoke steps.'

    $badPath = Join-Path $scratch 'invalid.psd1'
    "@{ SchemaVersion = 1; Name = 'test'; Steps = @(@{ Id = 'x'; Account = 'Standard'; Integrity = 'Elevated'; Action = 'Script' }) }" |
        Set-Content -LiteralPath $badPath
    $fault = try { Read-Scenario $badPath; $null } catch { $_.Exception.Message }
    Assert ("$fault" -like '*Credential as its first prompt answer*') 'An elevated standard step without a credentials prompt was accepted.'

    function Invoke-Command {
        param($Session, $ArgumentList, $ScriptBlock)
        if ($ScriptBlock.ToString().Contains('ConvertFrom-Json')) {
            [pscustomobject]@{ Status = $script:guestStatus; Error = if ($script:guestStatus -eq 'Failed') { 'MSI exit 1603' } }
        }
    }
    function Get-VirtualComputer { 'vm' }
    function Start-GuestTask {}
    function Stop-GuestTask {}
    function Show-BackgroundPrompt {}
    function Save-VirtualScreen {}
    function Start-Sleep {}
    function Send-PromptAnswer { param($vm,$answer,$credential) $script:sent.Add($answer) }
    function Get-GuestStepState {
        $script:poll++
        $prompt = switch ($script:testMode) {
            'extra' { if ($script:poll -le 2) { 'a' } elseif ($script:poll -le 4) { 'b' } }
            'unexpected' { 'a' }
            default { }
        }
        [pscustomobject]@{ Done = -not $prompt; Code = $script:taskExit; Prompts = @($prompt | Where-Object { $_ }); Ready = $true }
    }
    $account = [pscustomobject]@{ Sid = 'test'; Name = 'test' }
    $step = [pscustomobject]@{
        Id = 'test'; Script = $null; Account = 'Administrator'; Integrity = 'Limited'; WizardButtons = @()
        LaunchSearch = $null; TimeoutSeconds = 5; PromptWaitSeconds = 0; PromptAnswers = @('Yes')
    }
    foreach ($case in 'missing','unexpected','extra','msi-failed','passed') {
        $script:testMode = $case
        $script:poll = 0
        $script:sent = [Collections.Generic.List[string]]::new()
        $script:guestStatus = if ($case -eq 'msi-failed') { 'Failed' } else { 'Passed' }
        $script:taskExit = if ($case -eq 'msi-failed') { 1 } else { 0 }
        $step.PromptAnswers = @(if ($case -in 'missing','extra') { 'Yes' })
        $result = Invoke-ScenarioStep 'test' ([guid]::Empty) (Join-Path $scratch 'guest') $scratch $step $account $account 1 $null
        if ($case -eq 'passed') {
            Assert ($result.Status -eq 'Passed') 'The valid step did not pass.'
        } else {
            Assert ($result.Status -eq 'Failed') "The $case step incorrectly passed."
        }
        if ($case -eq 'missing') { Assert ($result.Error -like '*Expected 1 prompts, observed 0*') 'Missing prompt was misreported.' }
        if ($case -eq 'unexpected') { Assert (($script:sent -join ',') -eq 'Cancel') 'Unexpected prompt did not get Cancel.' }
        if ($case -eq 'extra') { Assert (($script:sent -join ',') -eq 'Yes,Cancel') 'The runner repeated a positive answer.' }
        if ($case -eq 'msi-failed') { Assert ($result.Error -like '*MSI exit 1603*') 'MSI failure was not reported.' }
    }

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
Write-Host 'Scenario validation, prompt handling, native failure handling and archive checks passed.'
