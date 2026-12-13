#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. "$PSScriptRoot/Fixture.ps1"

$case = New-RunFixture
try {
    $test = $case.Config.Test
    $first = Add-RunInput $case 'one' 'New game'
    $null = Add-RunInput $case 'two' 'Other game'
    $preview = Invoke-RunFixture $case -File $first -DryRun
    if ($preview.Status -ne 'DryRun' -or $preview.Inputs.Count -ne 1 -or
        $preview.Inputs[0].Folder -ne 'New game' -or $test.Calls.Count -or
        [IO.Directory]::Exists($case.Config.Setup.Paths.Work)) {
        throw 'A file preview must list only the requested input without a write or an external call.'
    }

    $pending = Invoke-RunFixture $case -Folder 'New game'
    if ($pending.Status -ne 'Complete' -or $pending.Pending -ne 1 -or
        ($test.Calls -join ',') -ne 'Sync,Ask New game') {
        throw 'A new folder needs one approval before intake.'
    }
    $test.Snapshot.Folders = @(
        @{ Folder = 'New game'; Game = 'Arena'; Decision = 'Take' }
        @{ Folder = 'Other game'; Game = ''; Decision = 'Skip' }
    )
    $test.Duration = 331
    $waiting = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    if ($waiting.Status -ne 'Complete' -or $waiting.Pending -ne 1 -or $waiting.Processed -ne 0 -or
        $raw.Game -ne 'Arena' -or $raw.Status -ne 'AwaitingProcess' -or $test.Calls.Contains('Judge') -or
        !$test.Calls.Contains('Taste Arena') -or !$test.Calls.Contains('Long 1.75') -or
        $case.Config.Recordings.Allow -contains 'New game') {
        throw 'Take must apply the name for this run. A long recording must wait with its estimate.'
    }
    $test.Snapshot.Long = @(@{ Id = $raw.Id; Decision = 'Pending' })
    $local = Invoke-RunFixture $case -DryRun
    if ($local.Inputs.Count -ne 1 -or $local.Inputs[0].Game -ne 'Arena' -or $test.Calls.Count) {
        throw 'A preview must apply the saved folder decisions without contacting the service.'
    }
    $again = Invoke-RunFixture $case
    if ($again.Pending -ne 1 -or $test.Calls.Contains('Long 1.75') -or $test.Calls.Contains('Judge')) {
        throw 'An open length approval must not start work or send another question.'
    }

    $test.Snapshot.Long[0].Decision = 'Process'
    $ready = Invoke-RunFixture $case -File $first
    $raw = Read-RunRecord $case
    if ($ready.Status -ne 'Complete' -or $ready.Processed -ne 1 -or $ready.Pending -ne 1 -or
        $ready.OverTokenBudget -ne 1 -or !$raw.CandidatesAt -or $raw.Candidates.Count -ne 2 -or
        @($test.Calls -like 'Review *').Count -ne 2 -or @($test.Calls -eq 'Notify').Count -ne 1 -or
        $test.Calls.Contains('Trim') -or $test.Calls.Contains('Poll')) {
        throw 'An approved recording needs one notification and two reviews. Count the recording once.'
    }
    foreach ($clip in $raw.Candidates) {
        if ($clip.Decision -ne 'Pending' -or !$clip.MessageId -or $clip.TrimPath -or
            ![IO.File]::Exists($clip.SharePath)) {
            throw 'The model cannot approve its own candidate.'
        }
    }

    $another = Add-RunInput $case 'shorter'
    $test.Duration = 400
    $second = Invoke-RunFixture $case -File $another
    $record = Read-RunRecord $case | Where-Object SourcePath -EQ $another
    if ($second.Pending -ne 1 -or $record.Status -ne 'AwaitingProcess') {
        throw 'The file scope must exclude the earlier recording.'
    }
    $test.Snapshot.Long += @{ Id = $record.Id; Decision = 'Skip' }
    $completedFolder = [IO.Path]::GetDirectoryName($another) + [IO.Path]::DirectorySeparatorChar
    $skipped = Invoke-RunFixture $case -Folder $completedFolder
    $record = Read-RunRecord $case | Where-Object SourcePath -EQ $another
    if ($skipped.Pending -ne 0 -or $record.Status -ne 'Skipped' -or $test.Calls.Contains('Judge')) {
        throw 'A skipped recording must leave the pending count without judging.'
    }
    $null = Add-RunInput $case 'last'
    $relative = Invoke-RunFixture $case -Folder ('Arena' + [IO.Path]::DirectorySeparatorChar)
    if ($relative.Status -ne 'Complete' -or !$test.Calls.Contains('Import')) {
        throw 'A relative folder with a trailing separator must reach discovery.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $test = $case.Config.Test
    $test.JudgeStatus = 'NothingFound'
    $case.Config.Pipeline.MaxFilesPerRun = 1
    $null = Add-RunInput $case 'one'
    $null = Add-RunInput $case 'two'
    $first = Invoke-RunFixture $case
    if ($first.Processed -ne 1 -or $first.Pending -ne 1 -or @($test.Calls -eq 'Judge').Count -ne 1) {
        throw 'The run limit must hold the second recording.'
    }
    $case.Config.Pipeline.DailyGameLimit = 1
    $next = Invoke-RunFixture $case
    if ($next.Pending -ne 1 -or $next.Processed -or $test.Calls.Contains('Judge')) {
        throw 'The daily game limit must survive a restart and exclude duplicates.'
    }
    $case.Config.Pipeline.DailyGameLimit = 2
    $last = Invoke-RunFixture $case
    $records = @(Read-RunRecord $case)
    if ($last.Processed -ne 1 -or $last.Pending -or $records.Count -ne 2 -or
        @($records | Where-Object Status -EQ 'NothingFound').Count -ne 2 -or
        $test.Calls.Contains('Share') -or $test.Calls.Contains('Move')) {
        throw 'A changed limit must release the waiting file and preserve recordings with no candidates.'
    }
    $null = Add-RunInput $case 'renamed' -Content 'one'
    $repeat = Invoke-RunFixture $case
    if ($repeat.Processed -or $repeat.Pending -or $repeat.Notified -or
        $test.Calls.Contains('Judge') -or $test.Calls.Contains('Import')) {
        throw 'A renamed duplicate must not cause another intake or model call.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture -Service
try {
    $test = $case.Config.Test
    $test.Snapshot.Events = @(@{
        Id = 'event'; Game = 'Arena'; Kind = 'Post'; Time = [DateTimeOffset]::Now.ToString('o')
        DelaySeconds = 12; LengthSeconds = 30
    })
    $pass = Invoke-RunFixture $case
    if ($pass.Status -ne 'Complete' -or $pass.Posted -ne 1 -or ($test.Calls -join ',') -ne 'Poll') {
        throw 'The service must poll and post with no PC modules.'
    }
    $rows = Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Pipeline" -Filter '*.jsonl' |
        Get-Content | ConvertFrom-Json
    if (@($rows | Where-Object Step -EQ 'Tap').Count -ne 1) { throw 'The service lost the tap.' }
}
finally { Clear-RunFixture $case }

Write-Output 'Workflow tests passed.'
