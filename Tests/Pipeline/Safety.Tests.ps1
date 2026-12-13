#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. "$PSScriptRoot/Fixture.ps1"

$case = New-RunFixture
try {
    $source = Add-RunInput $case
    $test = $case.Config.Test
    $test.Crash = 'Sync'
    $test.SuppressReceipt = $true
    $failure = Invoke-RunFixture $case
    if ($failure.Status -ne 'Failed' -or $failure.Alert -ne 'Failed' -or
        ($test.Calls -join ',') -ne 'Sync,Alert Failed' -or (Read-RunRecord $case)) {
        throw 'Stop before intake on a sync error. A failed alert must remain visible.'
    }
    $test.Crash = ''
    $test.SuppressReceipt = $false
    $test.Block = 'Disk'
    $test.Repair = $true
    $blocked = Invoke-RunFixture $case -File $source
    if ($blocked.Status -ne 'Paused' -or $blocked.Reason -ne 'Disk' -or
        ($test.Calls -join ',') -ne 'Sync,Guard,Alert Disk') {
        throw 'Low space must stop a pending intake repair and send one alert.'
    }

    $test.Repair = $false
    $test.Block = 'Process'
    $test.After = 'Share'
    $paused = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    if ($paused.Status -ne 'Paused' -or $paused.Reason -ne 'Process' -or $paused.Pending -ne 1 -or
        @($test.Calls -eq 'Share').Count -ne 1 -or !$raw.Candidates[0].ShareHash -or
        $raw.Candidates[1].SharePath -or $raw.CandidatesAt -or @($test.Calls -like 'Review *').Count) {
        throw 'If play starts between encodes, save only the first share and withhold the batch.'
    }
    $test.Block = ''
    $resumed = Invoke-RunFixture $case
    if ($resumed.Status -ne 'Complete' -or $test.Calls.Contains('Judge') -or
        @($test.Calls -eq 'Share').Count -ne 1 -or @($test.Calls -like 'Review *').Count -ne 2) {
        throw 'Resume the unfinished encode without repeating detection or the completed encode.'
    }
    $raw = Read-RunRecord $case
    $first = $raw.Candidates[0]
    $test.Snapshot.Raws = @(@{
        Id = $raw.Id; Candidates = @(@{ Id = $first.Id; Decision = 'Post'; Actor = 'Job' })
    })
    $forged = Invoke-RunFixture $case
    if ($forged.Status -ne 'Failed' -or $test.Calls.Contains('Trim') -or @($test.Calls -like 'Queue *').Count) {
        throw 'An automatic decision cannot approve a clip in the review workflow.'
    }
    $test.Snapshot.Raws[0].Candidates[0] = @{ Id = $first.Id; Decision = 'Drop'; Actor = 'Owner' }
    [IO.File]::WriteAllText($first.SharePath, 'Share 7 unrelated')
    $replacement = Invoke-RunFixture $case
    if ($replacement.Status -ne 'Failed' -or [IO.File]::ReadAllText($first.SharePath) -ne 'Share 7 unrelated') {
        throw 'A Drop must not delete an unrelated file at the old share path.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $test = $case.Config.Test
    $source = Add-RunInput $case
    $test.JudgeStatus = 'OverBudget'
    $low = Invoke-RunFixture $case
    if ($low.Status -ne 'Paused' -or $low.Pending -ne 1 -or (Read-RunRecord $case).Status -ne 'OverBudget' -or
        @($test.Calls -like 'Alert OverBudget').Count -ne 1 -or $test.Calls.Contains('Share')) {
        throw 'A capped run must keep the recording, stop before conversion and send one notice.'
    }
    $wait = Invoke-RunFixture $case
    if ($wait.Processed -or $wait.Pending -ne 1 -or $test.Calls.Contains('Judge') -or
        @($test.Calls -like 'Alert *').Count) {
        throw 'A scheduled repeat must not spend again or repeat the budget notice on the same day.'
    }
    $test.JudgeStatus = 'Ready'
    $retry = Invoke-RunFixture $case -File $source
    if ($retry.Status -ne 'Complete' -or $retry.Processed -ne 1 -or !$test.Calls.Contains('Share')) {
        throw 'The operator must be able to retry one recording after a budget change.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $source = Add-RunInput $case
    $test = $case.Config.Test
    $settings = $case.Config.Pipeline
    $settings.ManualReview = $true
    $case.Config.Recordings.IntakeMode = 'Move'
    $settings.OfflineResult = Join-Path $case.Root.FullName 'answer.json'
    $missing = Invoke-RunFixture $case
    if ($missing.Status -ne 'Failed' -or $test.Calls.Contains('Judge')) {
        throw 'A missing saved answer must never trigger a model call.'
    }
    [IO.File]::WriteAllText($settings.OfflineResult, '{"Candidates":[{"Game":"Wrong"}]}')
    $invalid = Invoke-RunFixture $case
    if ($invalid.Status -ne 'Failed' -or !$test.Calls.Contains('Offline') -or
        $test.Calls.Contains('Share') -or $test.Calls.Contains('Judge')) {
        throw 'The offline path must reject a bad answer before any encode.'
    }
    $approved = @{
        Id = 'approved'; Game = 'Arena'; Start = 1; End = 11; Score = 0.8
        Reason = 'Example'; Caption = 'Test'; Tags = @()
    }
    $other = $approved.Clone()
    $other.Id = 'other'
    $settings.ApprovedIds = @('approved')
    $answer = @{ Candidates = @($approved, $other) }
    [IO.File]::WriteAllText($settings.OfflineResult, (ConvertTo-Json $answer -Depth 6))
    $ready = Invoke-RunFixture $case -File $source
    $raw = Read-RunRecord $case
    if ($ready.Status -ne 'Complete' -or $raw.Candidates[0].Actor -ne 'Owner' -or
        !$raw.Candidates[0].TrimPath -or $raw.Candidates[1].TrimPath -or
        @($test.Calls -eq 'Share').Count -ne 2 -or @($test.Calls -eq 'Trim').Count -ne 1 -or
        @($test.Calls -match '^(Review|Queue|Judge)').Count) {
        throw 'Manual approvals must create only the selected trim, with no review or publication.'
    }

    $emptyFile = Add-RunInput $case 'quiet'
    [IO.File]::WriteAllText($settings.OfflineResult, '{"Candidates":[]}')
    $empty = Invoke-RunFixture $case -File $emptyFile
    $saved = Read-RunRecord $case | Where-Object SourcePath -EQ $emptyFile
    if ($empty.Status -ne 'Complete' -or $saved.Status -ne 'NothingFound' -or
        ![IO.File]::Exists($saved.Path) -or @($test.Calls -match '^(Share|Trim|Review|Judge)').Count) {
        throw 'A valid empty answer must keep the original and make no outputs.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $source = Add-RunInput $case
    $case.Config.Pipeline.Convert = $false
    $case.Config.Recordings.IntakeMode = 'Move'
    $cut = Invoke-RunFixture $case -File $source
    $calls = $case.Config.Test.Calls
    if ($cut.Status -ne 'Complete' -or $cut.Pending -or @($calls -eq 'Trim').Count -ne 2 -or
        @($calls -match '^(Share|Review|Queue)').Count -or (Read-RunRecord $case).Status -ne 'Trimmed') {
        throw 'Without conversion a manual run must cut every valid segment and send no reviews.'
    }
}
finally { Clear-RunFixture $case }

Write-Output 'Safety tests passed.'
