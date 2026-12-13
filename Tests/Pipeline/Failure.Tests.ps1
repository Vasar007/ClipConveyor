#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. "$PSScriptRoot/Fixture.ps1"

$case = New-RunFixture
try {
    $case.Config.Test.Repair = $true
    $source = Add-RunInput $case
    $status = Invoke-RunFixture $case -File $source
    if ($status.Status -ne 'Failed' -or $status.Reason -ne 'IntakeUnverified' -or
        !$case.Config.Test.Calls.Contains("Repair $source") -or $case.Config.Test.Calls.Contains('Import')) {
        throw 'An uncertain intake needs a report before any new import.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $source = Add-RunInput $case
    $case.Config.Test.Crash = 'Charged'
    $result = Invoke-RunFixture $case
    $log = Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Pipeline" -Filter '*.jsonl' | Get-Content
    $judge = @($log | ConvertFrom-Json | Where-Object Step -EQ Judge)
    if ($result.Status -ne 'Failed' -or $judge.Count -ne 1 -or $judge[0].Result -ne 'Failed' -or
        $judge[0].CostUsd -ne 0.37 -or $judge[0].InputTokens -ne 137 -or $judge[0].OutputTokens -ne 21 -or
        $log -match 'Private|Payload|\.mp4') {
        throw 'A rejected paid answer must log the charge and tokens without the payload.'
    }
    $case.Config.Test.Crash = ''
    $repeat = Invoke-RunFixture $case
    if ($repeat.Pending -ne 1 -or $case.Config.Test.Calls.Contains('Judge')) {
        throw 'A scheduled run cannot repeat an interrupted paid request on its own.'
    }
    $next = Invoke-RunFixture $case -File $source
    if ($next.Status -ne 'Complete' -or $next.Processed -ne 1) {
        throw 'The operator must be able to retry a paid request after inspection.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $null = Add-RunInput $case
    $null = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $test = $case.Config.Test
    $test.Snapshot.Raws = @(@{ Id = $raw.Id; RawDecision = 'Remove'; Candidates = @(Get-TestDrop $raw) })
    $null = Invoke-RunFixture $case
    $test.UncertainRecycle = $true
    $uncertain = Invoke-RunFixture $case
    if ($uncertain.Status -ne 'Failed' -or $uncertain.Reason -ne 'RecycleUnverified' -or
        $uncertain.Alert -ne 'Sent' -or !$test.Calls.Contains('Recycle')) {
        throw 'An uncertain result from the Recycle Bin needs a failure report.'
    }
    $again = Invoke-RunFixture $case
    if ($again.Pending -ne 1 -or $test.Calls.Contains('Recycle') -or (Read-RunRecord $case).Status -eq 'Recycled') {
        throw 'Do not assume success or issue a second destructive call after an uncertain result.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $null = Add-RunInput $case
    $case.Config.Test.Crash = 'SaveAnswer'
    $failed = Invoke-RunFixture $case
    $rows = Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Pipeline" -Filter '*.jsonl' |
        Get-Content | ConvertFrom-Json
    $charge = @($rows | Where-Object Step -EQ Judge)
    if ($failed.Status -ne 'Failed' -or $charge.Count -ne 1 -or $charge[0].CostUsd -ne 0.5 -or
        $charge[0].InputTokens -ne 130 -or $charge[0].OutputTokens -ne 50) {
        throw 'A state write failure cannot erase a known model charge.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $null = Add-RunInput $case
    $first = Invoke-RunFixture $case
    $case.Config.Test.Crash = 'Sync'
    $failed = Invoke-RunFixture $case
    Import-Module "$($case.Root.FullName)/test checkout/Sources/Pipeline/Pipeline.psm1" -Scope Local
    $report = Get-ClipUsageReport -Config $case.Config
    if ($first.Pending -ne 1 -or $failed.Status -ne 'Failed' -or $null -ne $failed.Pending -or $report.Pending -ne 1) {
        throw 'A failed sync cannot erase the last known pending count.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $null = Invoke-RunFixture $case
    $log = Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Pipeline" -Filter '*.jsonl'
    [IO.File]::AppendAllText($log.FullName, 'unknown bytes')
    $failed = Invoke-RunFixture $case
    if ($failed.Status -ne 'Failed' -or $failed.Reason -ne 'UsageUnavailable' -or
        @($case.Config.Test.Calls -like 'Alert *').Count -ne 1 -or
        ![IO.File]::ReadAllText($log.FullName).EndsWith('unknown bytes')) {
        throw 'A damaged log needs a failed report and one alert. Preserve unknown bytes.'
    }
}
finally { Clear-RunFixture $case }

Write-Output 'Failure tests passed.'
