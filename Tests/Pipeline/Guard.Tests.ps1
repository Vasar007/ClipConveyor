#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. "$PSScriptRoot/Fixture.ps1"

$case = New-RunFixture
try {
    $null = Add-RunInput $case
    $test = $case.Config.Test
    $test.After = 'Prepared'
    $test.Block = 'Cpu'
    $paused = Invoke-RunFixture $case
    $record = Read-RunRecord $case
    if ($paused.Status -ne 'Paused' -or $paused.Reason -ne 'Cpu' -or $paused.Failed -or
        $paused.Pending -ne 1 -or $paused.Alert -ne 'None' -or !$test.Calls.Contains('Prepared') -or
        $paused.Processed -or $test.Calls.Contains('Judge') -or $record.Status -ne 'Imported' -or
        $record['JudgeAt']) {
        throw 'A CPU pause after preparation must stop before the model and allow a scheduled retry.'
    }
    $rows = Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Pipeline" -Filter '*.jsonl' |
        Get-Content | ConvertFrom-Json
    $attempt = @($rows | Where-Object Step -EQ Judge)
    if ($attempt.Count -ne 1 -or $attempt[0].Result -ne 'Paused' -or $attempt[0].CostUsd -ne 0) {
        throw 'A pause before the model must record one paused step and no charge.'
    }
    $test.Block = ''
    $resumed = Invoke-RunFixture $case
    if ($resumed.Status -ne 'Complete' -or @($test.Calls -eq 'Judge').Count -ne 1 -or
        @($test.Calls -eq 'Notify').Count -ne 1 -or @($test.Calls -like 'Review *').Count -ne 2) {
        throw 'The next normal run must call the judge once and deliver both reviews.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $null = Add-RunInput $case
    $test = $case.Config.Test
    $test.Retry = 'Share'
    $test.After = 'Share retry'
    $test.Block = 'Disk'
    $paused = Invoke-RunFixture $case
    $plan = (Read-RunRecord $case).Candidates[0]
    if ($paused.Status -ne 'Paused' -or $paused.Reason -ne 'Disk' -or $paused.Pending -ne 1 -or
        !$plan.ShareStage -or !$plan.SharePath -or $test.Calls.Contains('Share') -or
        @($test.Calls -eq 'Alert Disk').Count -ne 1) {
        throw 'A disk pause must stop the second encode attempt and keep the output plan.'
    }
    $test.Block = ''
    $resumed = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    if ($resumed.Status -ne 'Complete' -or $test.Calls.Contains('Judge') -or
        $raw.Candidates[0].SharePath -ne $plan.SharePath -or ![IO.File]::Exists($plan.SharePath)) {
        throw 'A resumed share must use its reserved name without another judge call.'
    }

    $batch = @(Get-TestDrop $raw)
    $batch[0].Decision = 'Post'
    $batch[0].MessageId = $raw.Candidates[0].MessageId
    $test.Snapshot.Raws = @(@{ Id = $raw.Id; RawDecision = $null; Candidates = $batch })
    $test.After = 'Trim start'
    $test.Block = 'Memory'
    $paused = Invoke-RunFixture $case
    $trim = (Read-RunRecord $case).Candidates[0].TrimPath
    if ($paused.Status -ne 'Paused' -or $paused.Reason -ne 'Memory' -or $paused.Failed -or
        !$trim -or [IO.File]::Exists($trim) -or @($test.Calls -like 'Queue *').Count) {
        throw 'A memory pause inside the trim must preserve the plan without a queue entry.'
    }
    $test.Block = ''
    $resumed = Invoke-RunFixture $case
    if ($resumed.Status -ne 'Complete' -or ![IO.File]::Exists($trim) -or
        @($test.Calls -like 'Queue *').Count -ne 1) {
        throw 'The next free pass must complete the original trim and queue it once.'
    }
    $rows = Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Pipeline" -Filter '*.jsonl' |
        Get-Content | ConvertFrom-Json
    $held = @($rows | Where-Object { $_.Step -in 'Share', 'Trim' -and $_.Result -eq 'Paused' })
    if ($held.Count -ne 2) { throw 'Usage must distinguish both paused writer calls from failures.' }
}
finally { Clear-RunFixture $case }

foreach ($cause in 'Unavailable', 'Wrapped', 'Canceled', 'Other') {
    $case = New-RunFixture
    try {
        $source = Add-RunInput $case
        $test = $case.Config.Test
        $test.After = 'Prepared'
        $test.Block = switch ($cause) {
            'Unavailable' { 'Unavailable' }
            'Wrapped' { 'Unavailable' }
            'Canceled' { '' }
            'Other' { 'Process' }
        }
        if ($cause -ne 'Unavailable') { $test.Crash = $cause }
        $result = Invoke-RunFixture $case
        if ($result.Status -ne 'Failed' -or $result.Alert -ne 'Sent' -or $test.Calls.Contains('Share')) {
            throw "The $cause case must remain visible as a failure."
        }
        if ($cause -in 'Unavailable', 'Wrapped') {
            $record = Read-RunRecord $case
            if ($result.Reason -ne 'Unavailable' -or $result.Processed -or $record['JudgeAt'] -or
                $record.Status -ne 'Imported' -or $test.Calls.Contains('Judge')) {
                throw 'A guard read error must keep the original state and report the failure.'
            }
            $lines = Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Pipeline" -Filter '*.jsonl' |
                Get-Content | ConvertFrom-Json
            $failure = $lines | Where-Object Step -EQ Judge
            if ($failure.Result -ne 'Failed' -or $failure.CostUsd -ne 0 -or
                $failure.InputTokens -ne 0 -or $failure.OutputTokens -ne 0) {
                throw 'A guard failure before the model has a known zero charge.'
            }
            $test.Block = ''
            $retry = Invoke-RunFixture $case
            if ($retry.Status -ne 'Complete' -or $retry.Processed -ne 1 -or
                @($test.Calls -eq 'Judge').Count -ne 1) {
                throw 'A clear guard must allow one automatic retry after a read error.'
            }
        }
        elseif ($cause -eq 'Canceled') {
            $lines = Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Pipeline" -Filter '*.jsonl' |
                Get-Content | ConvertFrom-Json
            $answer = $lines | Where-Object Step -EQ Judge
            if ($answer.CostUsd -ne 0.13 -or $answer.Result -ne 'Failed') {
                throw 'An unexpected model cancellation must retain the known charge.'
            }
            $test.Crash = ''
            $test.Block = 'Cpu'
            $pause = Invoke-RunFixture $case -File $source
            $test.Block = ''
            $next = Invoke-RunFixture $case
            if ($pause.Status -ne 'Paused' -or $next.Status -ne 'Complete' -or $next.Pending -ne 1 -or
                $test.Calls.Contains('Judge') -or (Read-RunRecord $case).Status -ne 'Judging') {
                throw 'A pause on a manual retry must keep an uncertain model call on hold.'
            }
        }
    }
    finally { Clear-RunFixture $case }
}

Write-Output 'Guard tests passed.'
