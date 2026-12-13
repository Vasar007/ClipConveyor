#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. "$PSScriptRoot/Fixture.ps1"

$case = New-RunFixture
try {
    $source = Add-RunInput $case
    $test = $case.Config.Test
    $test.Duration = 410.125
    $test.Block = 'Process'
    $test.After = 'Import'
    $stopped = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    if ($stopped.Status -ne 'Paused' -or $raw.Duration) { throw 'The pause must precede the probe.' }

    $test.Block = ''
    $test.Duration = 30
    [IO.File]::WriteAllText($raw.Path, 'substitute')
    $bad = Invoke-RunFixture $case
    if ($bad.Status -ne 'Failed' -or (Read-RunRecord $case).Duration -or $test.Calls.Contains('Probe')) {
        throw 'A replacement must not supply a duration for the registered recording.'
    }
    [IO.File]::Copy($source, $raw.Path, $true)
    $test.ChangeAtProbe = $true
    $changed = Invoke-RunFixture $case
    if ($changed.Status -ne 'Failed' -or (Read-RunRecord $case).Duration -or $test.Calls.Contains('Judge')) {
        throw 'A recording that changes during the probe must not bypass the length gate.'
    }
    [IO.File]::Copy($source, $raw.Path, $true)
    $test.ChangeAtProbe = $false
    $test.Duration = 410.125
    $waiting = Invoke-RunFixture $case
    if ($waiting.Pending -ne 1 -or (Read-RunRecord $case).Duration -ne 410.125 -or
        !$test.Calls.Contains('Long 1.75') -or $test.Calls.Contains('Judge')) {
        throw 'After a restore the original duration must reach the long recording gate.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $test = $case.Config.Test
    $null = Add-RunInput $case
    $null = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $first = $raw.Candidates[0]
    $last = $raw.Candidates[1]
    $batch = @{
        Id = $raw.Id; RawDecision = 'Remove'
        Candidates = @(
            @{ Id = $first.Id; Decision = 'Drop'; Actor = 'Owner' }
            @{ Id = 'another'; Decision = 'Post'; Actor = 'Owner'; MessageId = $last.MessageId }
        )
    }
    $test.Snapshot.Raws = @($batch)
    $wrong = Invoke-RunFixture $case
    $saved = Read-RunRecord $case
    if ($wrong.Status -ne 'Failed' -or $test.Calls.Contains('Move') -or $test.Calls.Contains('Trim') -or
        $saved.RawDecision -or ![IO.File]::Exists($first.SharePath) -or ![IO.File]::Exists($last.SharePath)) {
        throw 'A changed candidate ID must block the whole raw decision before a write or removal.'
    }
    $batch.Candidates = @($batch.Candidates[0])
    $incomplete = Invoke-RunFixture $case
    if ($incomplete.Status -ne 'Failed' -or (Read-RunRecord $case).RawDecision -or $test.Calls.Contains('Move')) {
        throw 'A partial candidate list must not authorize a recording move.'
    }
    $batch.RawDecision = $null
    $batch.Candidates += @{ Id = $last.Id; Decision = 'Post'; Actor = 'Owner'; MessageId = $last.MessageId }
    $test.Block = 'Process'
    $held = Invoke-RunFixture $case
    if ($held.Status -ne 'Paused' -or (Read-RunRecord $case).Candidates[1].Decision -ne 'Post') {
        throw 'Persist the tap even while a guard blocks local work.'
    }
    $test.Block = ''
    $test.Snapshot.Raws = @()
    $missing = Invoke-RunFixture $case
    if ($missing.Status -ne 'Failed' -or !$missing.Pending -or $test.Calls.Contains('Trim') -or
        @($test.Calls -like 'Queue *').Count -or ![IO.File]::Exists($first.SharePath)) {
        throw 'A missing batch must not start a cached Post or remove a cached Drop.'
    }

    $test.Snapshot.Raws = @($batch)
    $test.Block = 'Process'
    $test.After = 'Trim'
    $paused = Invoke-RunFixture $case
    if ($paused.Status -ne 'Paused' -or @($test.Calls -like 'Queue *').Count -or
        $test.Calls.LastIndexOf('Validate') -gt $test.Calls.IndexOf('Trim')) {
        throw 'A new guard after the trim must prevent another decode or upload.'
    }
    $test.Block = ''
    $test.HoldStock = $true
    $pass = Invoke-RunFixture $case
    if ($pass.Status -ne 'Complete' -or $pass.Pending -ne 1 -or $test.Calls.Contains('Trim') -or
        @($test.Calls -like 'Queue *').Count -ne 1 -or [IO.File]::Exists($first.SharePath)) {
        throw 'Current decisions must release only the remaining work.'
    }
    $folder = $case.Config.Setup.Paths.Work
    $events = Get-ChildItem -LiteralPath "$folder/Pipeline" -Filter '*.jsonl' | Get-Content | ConvertFrom-Json
    $handled = @($events | Where-Object { $_.Step -in 'Review', 'Queue', 'Discard' -and $_.Result -ne 'Paused' })
    $bytes = [IO.FileInfo]::new($last.SharePath).Length
    if ($handled.Count -lt 4 -or @($handled | Where-Object Size -NE $bytes).Count) {
        throw 'Review, queue and discard must give the size of the share.'
    }
    $test.Block = 'Process'
    $test.After = ''
    $test.Snapshot.Queue = @(@{ RawId = $raw.Id; Id = $last.Id; Stocked = $true })
    Rename-Item -LiteralPath $raw.SourcePath -NewName 'restored.bin'
    $idle = Invoke-RunFixture $case -File $raw.SourcePath
    if ($idle.Status -ne 'Complete' -or $test.Calls.Contains('Notify')) {
        throw 'A completed review cannot pause an idle run.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $source = Add-RunInput $case
    $case.Config.Recordings.IntakeMode = 'Move'
    $test = $case.Config.Test
    $test.AllowMove = $true
    $null = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    if ([IO.File]::Exists($source) -or ![IO.File]::Exists($raw.Path)) {
        throw 'The review workflow must pass the configured intake mode.'
    }
    $test.Snapshot.Raws = @(@{ Id = $raw.Id; RawDecision = $null; Candidates = @(Get-TestDrop $raw) })
    $test.Block = 'Process'
    $paused = Invoke-RunFixture $case
    if ($paused.Status -ne 'Paused' -or $paused.Pending -ne 1 -or
        ![IO.File]::Exists($raw.Candidates[0].SharePath) -or ![IO.File]::Exists($raw.Candidates[1].SharePath)) {
        throw 'Two pending discards must count as one recording during a pause.'
    }
    $test.Block = ''
    $test.Expire = $true
    $test.Protected = $true
    $protected = Invoke-RunFixture $case -File $source
    if ($protected.Status -ne 'Complete' -or $protected.Pending -or
        $test.Calls.Contains('Expire') -or $test.Calls.Contains('Move')) {
        throw 'A protected recording cannot start retention.'
    }
    $test.Protected = $false
    $test.Conflict = $true
    $blocked = Invoke-RunFixture $case
    if (!$test.Calls.Contains('Expire') -or $test.Calls.Contains('Move') -or $blocked.Status -ne 'Complete') {
        throw 'A late tap must block retention even after all clips received Drop.'
    }
    $test.Conflict = $false
    $expired = Invoke-RunFixture $case
    $after = Read-RunRecord $case
    if ($expired.Status -ne 'Complete' -or @($test.Calls -eq 'Expire').Count -ne 1 -or
        @($test.Calls -eq 'Move').Count -ne 1 -or @($after.Candidates | Where-Object Decision -EQ 'Drop').Count -ne 2) {
        throw 'An exact all-Drop receipt permits one move without erasing the original decisions.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $null = Add-RunInput $case
    $null = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $raw.RawDecision = 'Archive'
    $target = Join-Path $case.Root.FullName 'completed-transfer'
    $raw.Transfer = @{ Action = 'Archive'; Target = $target }
    foreach ($candidate in $raw.Candidates) {
        $candidate.Decision = 'Drop'
        $candidate.SharePath = $null
    }
    Import-Module "$($case.Root.FullName)/test checkout/Sources/Recordings/Recordings.psm1" -Scope Local
    $null = Save-ClipRecord -Config $case.Config -Record $raw
    $result = Invoke-RunFixture $case
    if ($result.Reason -ne 'DecisionUnavailable' -or $case.Config.Test.Calls.Contains('Move')) {
        throw 'A transfer plan alone cannot authorize an archive move while the source still exists.'
    }
    $test = $case.Config.Test
    $remote = @(Get-TestDrop $raw)
    $remote[0].Decision = 'Post'
    $remote[0].MessageId = $raw.Candidates[0].MessageId
    $test.Snapshot.Raws = @(@{ Id = $raw.Id; RawDecision = 'Archive'; Candidates = $remote })
    $conflict = Invoke-RunFixture $case
    if ($conflict.Reason -ne 'DecisionUnavailable' -or $test.Calls.Contains('Move') -or ![IO.File]::Exists($raw.Path)) {
        throw 'Matching IDs with a conflicting Post must not authorize the old transfer.'
    }
    $test.Snapshot.Raws = @()
    [IO.File]::Move($raw.Path, $target)
    $finished = Invoke-RunFixture $case
    if ($finished.Status -ne 'Complete' -or (Read-RunRecord $case).Status -ne 'Archived' -or
        ![IO.File]::Exists($target)) {
        throw 'The target of a completed move must allow the last state write.'
    }
}
finally { Clear-RunFixture $case }

foreach ($action in 'Archive', 'Quarantine') {
    $case = New-RunFixture
    try {
        $null = Add-RunInput $case
        $null = Invoke-RunFixture $case
        $test = $case.Config.Test
        $raw = Read-RunRecord $case
        $raw.Transfer = @{ Action = $action; Target = (Join-Path $case.Root.FullName 'destination') }
        if ($action -eq 'Archive') { $raw.RawDecision = 'Archive' }
        else { $test.Expire = $true }
        foreach ($candidate in $raw.Candidates) {
            $candidate.Decision = 'Drop'
            $candidate.SharePath = $null
        }
        Import-Module "$($case.Root.FullName)/test checkout/Sources/Recordings/Recordings.psm1" -Scope Local
        $remote = @{ Id = $raw.Id; RawDecision = $raw.RawDecision; Candidates = @(Get-TestDrop $raw) }
        $test.Snapshot.Raws = @($remote)
        if ($action -eq 'Archive') {
            foreach ($decision in 'Pending', 'Post') {
                $raw.Candidates[0].Decision = $remote.Candidates[0].Decision = $decision
                $remote.Candidates[0].Actor = 'Job'
                $null = Save-ClipRecord -Config $case.Config -Record $raw
                $denied = Invoke-RunFixture $case
                if ($denied.Reason -ne 'DecisionUnavailable' -or $test.Calls.Contains('Move')) {
                    throw "A $decision without owner approval cannot authorize a saved archive move."
                }
            }
            $raw.Candidates[0].Decision = $remote.Candidates[0].Decision = 'Drop'
            $remote.Candidates[0].Actor = 'Owner'
            $null = Save-ClipRecord -Config $case.Config -Record $raw
            $case.Config.Setup.Paths.Archive = Join-Path $case.Root.FullName 'offline'
            $next = Add-RunInput $case 'next'
            $test.ArchiveOffline = $true
            $offline = Invoke-RunFixture $case
            if ($offline.Reason -ne 'ArchiveUnavailable' -or $offline.Pending -ne 1 -or
                $test.Calls.Contains('Import') -or $test.Calls.Contains('Move')) {
                throw 'An interrupted archive transfer must stop intake while the destination is missing.'
            }
            $test.ArchiveOffline = $false
            $test.JudgeStatus = 'NothingFound'
        }
        else {
            $null = Save-ClipRecord -Config $case.Config -Record $raw
            foreach ($proof in $null, $false, 1, 'true') {
                if ($null -ne $proof) { $remote.Expired = $proof }
                $denied = Invoke-RunFixture $case
                if ($denied.Reason -ne 'DecisionUnavailable' -or $test.Calls.Contains('Move') -or
                    ![IO.File]::Exists($raw.Path)) {
                    throw 'A saved retention move needs a Boolean expiry receipt from the service.'
                }
            }
            $remote.Expired = $true
        }
        $resumed = Invoke-RunFixture $case
        $expected = if ($action -eq 'Archive') { 'Archived' } else { 'Quarantined' }
        $original = Get-ClipRecord -Config $case.Config -Id $raw.Id
        if ($resumed.Status -ne 'Complete' -or $resumed.Pending -or @($test.Calls -eq 'Move').Count -ne 1 -or
            $test.Calls.Contains('Expire') -or $original.Status -ne $expected) {
            throw "Matching decisions must allow one saved $action transfer."
        }
        if ($action -eq 'Archive') {
            $later = Read-RunRecord $case | Where-Object SourcePath -EQ $next
            if ($later.Status -ne 'NothingFound') { throw 'The retry must also release new intake.' }
        }
    }
    finally { Clear-RunFixture $case }
}

Write-Output 'Authority tests passed.'
