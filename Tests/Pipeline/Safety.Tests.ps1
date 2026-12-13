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
    $test.Block = 'Unavailable'
    $unknown = Invoke-RunFixture $case
    if ($unknown.Status -ne 'Failed' -or $unknown.Reason -ne 'Unavailable' -or $test.Calls.Contains('Import')) {
        throw 'An unavailable guard must fail the run before any intake.'
    }
    $test.Block = 'Disk'
    $test.Repair = $true
    $blocked = Invoke-RunFixture $case -File $source
    if ($blocked.Status -ne 'Paused' -or $blocked.Reason -ne 'Disk' -or
        ($test.Calls -join ',') -ne 'Sync,Guard,Alert Disk') {
        throw 'Low space must stop a pending intake repair and send one alert.'
    }
    $repeat = Invoke-RunFixture $case -File $source
    if ($repeat.Reason -ne 'Disk' -or $test.Calls.Contains('Alert Disk')) {
        throw 'A continuous disk pause must not repeat the same notice.'
    }
    [IO.File]::WriteAllText("$($case.Config.Setup.Paths.Work)/Pipeline/last-run.json", '{')
    $damaged = Invoke-RunFixture $case -File $source
    if ($damaged.Alert -ne 'Sent' -or @($test.Calls -eq 'Alert Disk').Count -ne 1) {
        throw 'A damaged previous receipt cannot prove that the disk notice reached its recipient.'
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
        Id = $raw.Id; Candidates = @(
            @{ Id = $first.Id; Decision = 'Post'; Actor = 'Job' }
            @{ Id = $raw.Candidates[1].Id; Decision = 'Pending' }
        )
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
    $stamp = (Read-RunRecord $case).JudgeAt
    $test.Block = 'Cpu'
    $test.After = 'Prepared'
    $pause = Invoke-RunFixture $case -File $source
    $record = Read-RunRecord $case
    $test.Block = ''
    $next = Invoke-RunFixture $case
    if ($pause.Status -ne 'Paused' -or $pause.Processed -or $record.Status -ne 'OverBudget' -or
        $record.JudgeAt -ne $stamp -or $next.Processed -or $test.Calls.Contains('Judge')) {
        throw 'A paused manual retry must leave the daily budget hold in place.'
    }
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
    $idle = Invoke-RunFixture $case -File $source
    if ($idle.Notified -or $test.Calls.Contains('Trim')) { throw 'A completed manual cut needs no new toast.' }
    Rename-Item -LiteralPath $source -NewName 'stored.bin'
    $test.Block = 'Process'
    $paused = Invoke-RunFixture $case -File $source
    if ($paused.Status -ne 'Paused' -or $paused.Reason -ne 'Process') {
        throw 'A game must also pause the digest check of a completed manual trim.'
    }
    $test.Block = ''
    $trim = $raw.Candidates[0].TrimPath
    $outside = Join-Path $case.Root.FullName 'outside.mp4'
    [IO.File]::Copy($trim, $outside)
    Import-Module "$($case.Root.FullName)/test checkout/Sources/Recordings/Recordings.psm1" -Scope Local
    $raw.Candidates[0].TrimPath = $outside
    $null = Save-ClipRecord -Config $case.Config -Record $raw
    $refused = Invoke-RunFixture $case -File $source
    if ($refused.Status -ne 'Failed' -or ![IO.File]::Exists($outside)) {
        throw 'The manual trim path must stay in the library even if the digest matches.'
    }
    $raw.Candidates[0].TrimPath = $trim
    $null = Save-ClipRecord -Config $case.Config -Record $raw
    [IO.File]::WriteAllText($trim, 'Trim 10 unrelated')
    $changed = Invoke-RunFixture $case -File $source
    if ($changed.Status -ne 'Failed' -or $changed.Reason -ne 'OutputUnverified' -or
        [IO.File]::ReadAllText($trim) -ne 'Trim 10 unrelated') {
        throw 'Manual replay must preserve and report an unexpected replacement.'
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

$case = New-RunFixture
try {
    $null = Add-RunInput $case
    $test = $case.Config.Test
    $test.Crash = 'PublishProof'
    $failed = Invoke-RunFixture $case
    $candidate = (Read-RunRecord $case).Candidates[0]
    if ($failed.Status -ne 'Failed' -or !$test.Calls.Contains('Share') -or
        [IO.File]::Exists($candidate.SharePath) -or [IO.File]::Exists($candidate.ShareStage)) {
        throw 'A failed digest save must prevent publication.'
    }
    $test.Crash = 'Share'
    $interrupted = Invoke-RunFixture $case
    $candidate = (Read-RunRecord $case).Candidates[0]
    if ($interrupted.Status -ne 'Failed' -or !$candidate.ShareHash -or ![IO.File]::Exists($candidate.ShareStage)) {
        throw 'A visible stage needs a saved digest even if the writer never returns.'
    }
    [IO.File]::WriteAllText($candidate.ShareStage, 'Share 7 unrelated')
    $test.Crash = ''
    $blocked = Invoke-RunFixture $case
    if ($blocked.Status -ne 'Failed' -or @($test.Calls -like 'Review *').Count -or
        [IO.File]::ReadAllText($candidate.ShareStage) -ne 'Share 7 unrelated') {
        throw 'Never adopt an unrelated replacement at a pending stage path.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $null = Add-RunInput $case
    $test = $case.Config.Test
    $null = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $share = $raw.Candidates[0].SharePath
    $test.Snapshot.Raws = @(@{
        Id = $raw.Id; RawDecision = $null
        Candidates = @(
            @{ Id = $raw.Candidates[0].Id; Decision = 'Drop'; Actor = 'Owner' }
            @{ Id = $raw.Candidates[1].Id; Decision = 'Pending' }
        )
    })
    $test.SwapOnDiscard = $true
    $failed = Invoke-RunFixture $case
    if ($failed.Status -ne 'Failed' -or [IO.File]::ReadAllText($share) -ne 'replacement') {
        throw 'Disposal must preserve a replacement that arrives during the ownership test.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $test = $case.Config.Test
    $null = Add-RunInput $case
    $test.Block = 'Process'
    $test.After = 'Share'
    $null = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $test.Snapshot.Raws = @(@{
        Id = $raw.Id; Candidates = @(
            @{ Id = $raw.Candidates[0].Id; Decision = 'Post'; Actor = 'Owner' }
            @{ Id = $raw.Candidates[1].Id; Decision = 'Pending' }
        )
    })
    $test.Block = ''
    $invalid = Invoke-RunFixture $case
    if ($invalid.Status -ne 'Failed' -or $test.Calls.Contains('Trim') -or @($test.Calls -like 'Queue *').Count) {
        throw 'A Post needs a review message for the candidate.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $null = Add-RunInput $case
    $test = $case.Config.Test
    $test.InvalidOutput = 'Share'
    $bad = Invoke-RunFixture $case
    $record = Read-RunRecord $case
    $files = @(Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Media" -Filter 'stage-*.mp4')
    if ($bad.Status -ne 'Failed' -or $files.Count -ne 1 -or $record.Candidates[0].ShareStage -or
        @($test.Calls -like 'Review *').Count) {
        throw 'A bad stage must leave the plan and stay out of review.'
    }
    $test.InvalidOutput = ''
    $retry = Invoke-RunFixture $case
    if ($retry.Status -ne 'Complete' -or ![IO.File]::Exists($files[0].FullName) -or
        @($test.Calls -like 'Review *').Count -ne 2) {
        throw 'A valid replacement must use a new stage and preserve the rejected file.'
    }
}
finally { Clear-RunFixture $case }

Write-Output 'Safety tests passed.'
