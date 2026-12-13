#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. "$PSScriptRoot/Fixture.ps1"

$case = New-RunFixture
try {
    $test = $case.Config.Test
    $source = Add-RunInput $case
    $test.ForgedPath = $source
    $test.Crash = 'Share'
    $failed = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $planned = $raw.Candidates[0].SharePath
    if ($failed.Status -ne 'Failed' -or $failed.Step -ne 'Share' -or $failed.Alert -ne 'Sent' -or
        $raw.CandidatesAt -or $planned -eq $source -or ![IO.File]::Exists($raw.Candidates[0].ShareStage)) {
        throw 'An interrupted share needs a saved plan and one failure notice.'
    }

    # This file even has the right duration. The runner must preserve it.
    [IO.File]::WriteAllText($planned, 'Share 7 unrelated')
    $test.Crash = ''
    $resumed = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $post = $raw.Candidates[0]
    $drop = $raw.Candidates[1]
    if ($resumed.Status -ne 'Complete' -or $resumed.Pending -ne 1 -or $test.Calls.Contains('Judge') -or
        @($test.Calls -eq 'Share').Count -ne 1 -or $post.SharePath -eq $planned -or
        $post.SharePath -eq $drop.SharePath -or [IO.File]::ReadAllText($planned) -ne 'Share 7 unrelated') {
        throw 'A restart must recover the first share without adopting the unrelated file.'
    }

    $test.Snapshot.Raws = @(@{
        Id = $raw.Id; RawDecision = $null
        Candidates = @(
            @{
                Id = $drop.Id; Decision = 'Drop'; Actor = 'Owner'; SharePath = $source
                DropReason = 'A private reply'; Comments = @('A private note')
            }
            @{
                Id = $post.Id; Decision = 'Post'; Actor = 'Owner'; Caption = 'A new caption'
                OwnerTags = @('tag'); TrimPath = $source; End = 59
            }
        )
    })
    $test.Crash = 'Trim'
    $failed = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    if ($failed.Status -ne 'Failed' -or $failed.Step -ne 'Trim' -or
        $raw.Candidates[0].Decision -ne 'Post' -or $raw.Candidates[1].Decision -ne 'Drop' -or
        $raw.Candidates[0].TrimPath -eq $source -or $raw.Candidates[0].End -ne 17 -or
        @($test.Calls -like 'Queue *').Count -or ![IO.File]::Exists($raw.Candidates[0].TrimStage)) {
        throw 'Save the decisions before a cut. Ignore paths and times from a message.'
    }

    $test.Crash = 'Queue'
    $failed = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $trim = $raw.Candidates[0].TrimPath
    if ($failed.Status -ne 'Failed' -or $failed.Step -ne 'Queue' -or $test.Calls.Contains('Trim') -or
        !$raw.Candidates[0].TrimHash -or ![IO.File]::Exists($trim)) {
        throw 'A queue failure must leave the recovered trim ready to submit.'
    }
    $test.Crash = ''
    $pass = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    if ($pass.Status -ne 'Complete' -or $pass.Pending -or $test.Calls.Contains('Trim') -or
        @($test.Calls -like 'Queue *').Count -ne 1 -or $raw.Candidates[0].QueueStatus -ne 'Queued' -or
        $raw.Candidates[0].Caption -ne 'A new caption' -or $raw.Candidates[0].OwnerTags[0] -ne 'tag' -or
        $raw.Candidates[1].DropReason -ne 'A private reply' -or $raw.Candidates[1].Comments[0] -ne 'A private note' -or
        $raw.Candidates[1].TrimPath -or [IO.File]::Exists($drop.SharePath) -or
        ![IO.File]::Exists($trim) -or ![IO.File]::Exists($post.SharePath) -or
        [IO.File]::ReadAllText($source) -ne 'first') {
        throw 'Retry only the queue. Drop must remove only its own share and save its labels.'
    }

    $test.Snapshot.Queue = @(@{ RawId = $raw.Id; Id = $post.Id; Stocked = $false })
    $test.Snapshot.StockFull = $true
    $repeat = Invoke-RunFixture $case
    if ($repeat.Status -ne 'Complete' -or $repeat.Pending -ne 1 -or
        @($test.Calls -match '^(Queue|Review|Trim|Share|Judge)').Count) {
        throw 'A repeated decision or a full stock must not create another output or queue entry.'
    }
    $scope = Invoke-RunFixture $case -Folder 'Another'
    Import-Module "$($case.Root.FullName)/test checkout/Sources/Pipeline/Pipeline.psm1" -Scope Local
    $summary = Get-ClipUsageReport -Config $case.Config
    if ($scope.Pending -or $summary.Pending -ne 1) {
        throw 'A folder run must not erase the last full count from the report.'
    }
    $test.Snapshot.StockFull = $false
    $test.Block = 'Process'
    $pause = Invoke-RunFixture $case
    if ($pause.Status -ne 'Paused' -or $pause.Pending -ne 1) { throw 'A pause lost the pending upload.' }
    $test.Block = ''
    $test.Crash = 'Queue'
    $failure = Invoke-RunFixture $case
    if ($failure.Status -ne 'Failed' -or $failure.Pending -ne 1 -or
        (Get-ClipUsageReport -Config $case.Config).Pending -ne 1) {
        throw 'A failed stock transfer must remain pending in the report.'
    }
    $test.Crash = ''
    $next = Invoke-RunFixture $case
    if ($next.Status -ne 'Complete' -or $next.Pending -or
        @($test.Calls -like 'Queue *').Count -ne 1 -or $test.Calls.Contains('Trim')) {
        throw 'An open stock slot must retry the missing file without another trim.'
    }

    $test.Snapshot.Queue[0].Stocked = $true
    $test.Snapshot.Raws[0].RawDecision = 'Remove'
    [IO.File]::WriteAllText($trim, 'Trim 7 replacement')
    $invalid = Invoke-RunFixture $case
    if ($invalid.Status -ne 'Failed' -or $test.Calls.Contains('Move') -or ![IO.File]::Exists($raw.Path)) {
        throw 'A replaced trim must block removal even if the duration is correct.'
    }
    $public = Get-ChildItem -LiteralPath "$($case.Config.Setup.Paths.Work)/Pipeline" -Filter '*.json*' |
        Get-Content -Raw
    if ($public -match 'private|new caption|first\.mp4|\.DVR|Simulated interruption') {
        throw 'A run report or usage log includes private content.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $test = $case.Config.Test
    $null = Add-RunInput $case
    $null = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $test.Expire = $true
    $test.Conflict = $true
    $preview = Invoke-RunFixture $case -File $raw.SourcePath -DryRun
    if ($preview.Registered.Count -ne 1 -or $preview.Registered[0].Cleanup -ne 'Planned' -or
        $test.Calls.Count -or ![IO.File]::Exists($raw.Candidates[0].SharePath)) {
        throw 'A preview must list the local retention plan without an expiry call or file change.'
    }
    $conflict = Invoke-RunFixture $case
    if ($conflict.Pending -ne 1 -or !$test.Calls.Contains('Expire') -or $test.Calls.Contains('Move') -or
        ![IO.File]::Exists($raw.Candidates[0].SharePath)) {
        throw 'A conflicting tap must hold the recording and its review copies.'
    }
    $test.Conflict = $false
    $test.ExpiryOverride = @(
        @{ Id = $raw.Candidates[0].Id; Decision = 'Expired' }
        @{ Id = 'wrong'; Decision = 'Expired' }
    )
    $mismatch = Invoke-RunFixture $case
    if (!$mismatch.Pending -or $test.Calls.Contains('Move')) { throw 'Expiry needs the same candidate IDs.' }
    $test.ExpiryOverride[1] = @{ Id = $raw.Candidates[1].Id; Decision = 'Pending' }
    $open = Invoke-RunFixture $case
    if (!$open.Pending -or $test.Calls.Contains('Move')) { throw 'An open decision must block expiry.' }
    $test.ExpiryOverride = @()
    $test.Crash = 'Expiry'
    $interrupted = Invoke-RunFixture $case
    if ($interrupted.Status -ne 'Failed' -or $test.Calls.Contains('Move') -or
        !(Test-Path -LiteralPath $raw.Candidates[0].SharePath)) {
        throw 'A crash before expiry persistence must leave the file ready for recovery.'
    }
    $test.Crash = ''
    $expired = Invoke-RunFixture $case
    $current = Read-RunRecord $case
    if ($expired.Status -ne 'Complete' -or $expired.Pending -or $current.Status -ne 'Quarantined' -or
        $test.Calls.IndexOf('Expire') -lt 0 -or $test.Calls.IndexOf('Expire') -ge $test.Calls.IndexOf('Move') -or
        @($current.Candidates | Where-Object Decision -EQ 'Expired').Count -ne 2 -or
        [IO.File]::Exists($raw.Candidates[0].SharePath) -or [IO.File]::Exists($raw.Candidates[1].SharePath)) {
        throw 'Retention needs a successful expiry before the move and must clear both generated shares.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $test = $case.Config.Test
    $null = Add-RunInput $case
    $null = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $test.Snapshot.Raws = @(@{ Id = $raw.Id; RawDecision = 'Archive'; Candidates = @(Get-TestDrop $raw) })
    $test.ArchiveOffline = $true
    $offline = Invoke-RunFixture $case
    $current = Read-RunRecord $case
    if ($offline.Status -ne 'Failed' -or $offline.Pending -ne 1 -or
        !$test.Calls.Contains('Alert ArchiveUnavailable') -or $test.Calls.Contains('Move') -or
        @($current.Candidates | Where-Object DropReason -EQ 'raw decision').Count -ne 2 -or
        $current.Candidates.Decision -contains 'Pending') {
        throw 'An early decision must close open reviews. An offline archive must leave the move pending.'
    }
    $test.ArchiveOffline = $false
    $test.Snapshot.Raws = @()
    $missing = Invoke-RunFixture $case
    if (!$missing.Pending -or $test.Calls.Contains('Move')) {
        throw 'An archive needs a current service record.'
    }
    $test.Snapshot.Raws = @(@{ Id = $raw.Id; RawDecision = $null; Candidates = @(Get-TestDrop $raw) })
    $empty = Invoke-RunFixture $case
    if (!$empty.Pending -or $test.Calls.Contains('Move')) {
        throw 'An empty raw decision cannot authorize the cached move.'
    }
    $test.Snapshot.Raws[0].RawDecision = 'Archive'
    $retried = Invoke-RunFixture $case
    if ($retried.Status -ne 'Complete' -or $retried.Pending -or (Read-RunRecord $case).Status -ne 'Archived') {
        throw 'An archive retry must complete once the target is available.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $test = $case.Config.Test
    $test.CloseSecond = $true
    $null = Add-RunInput $case
    $closed = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    if ($closed.Status -ne 'Complete' -or $closed.Pending -or $closed.Alert -ne 'None' -or
        @($test.Calls -eq 'Sync').Count -ne 2 -or $raw.RawDecision -ne 'Keep' -or
        @($raw.Candidates | Where-Object Decision -EQ 'Drop').Count -ne 2 -or
        @($raw.Candidates | Where-Object SharePath).Count -or $test.Calls.Contains('Trim')) {
        throw 'An early Keep during review must close the batch without a failure or another send.'
    }
}
finally { Clear-RunFixture $case }

$case = New-RunFixture
try {
    $source = Add-RunInput $case
    $null = Invoke-RunFixture $case
    $raw = Read-RunRecord $case
    $raw.RestoreHold = $true
    Import-Module "$($case.Root.FullName)/test checkout/Sources/Recordings/Recordings.psm1" -Scope Local
    $null = Save-ClipRecord -Config $case.Config -Record $raw
    $case.Config.Test.Snapshot.Raws = @(@{ Id = $raw.Id; RawDecision = 'Remove'; Candidates = @(Get-TestDrop $raw) })
    $protected = Invoke-RunFixture $case -File $source
    if ($protected.Status -ne 'Complete' -or $case.Config.Test.Calls.Contains('Move') -or
        (Read-RunRecord $case).RawDecision -or ![IO.File]::Exists($raw.Candidates[0].SharePath)) {
        throw 'A stale choice must not affect a recording on a restore hold.'
    }
}
finally { Clear-RunFixture $case }

Write-Output 'Recovery tests passed.'
