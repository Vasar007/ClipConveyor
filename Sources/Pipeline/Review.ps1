using namespace System.Collections

function Receive-ClipSnapshot {
    param([IDictionary] $Run)

    $snapshot = Invoke-ClipStep $Run Sync { Sync-ClipTelegram -Config $Run.Config }
    if ($snapshot.Status -ne 'Synced') { throw 'The service did not return current decisions.' }
    $Run.Reviews = @{}
    foreach ($row in $snapshot.Raws) {
        $Run.Reviews.Add($row.Id, $row)
    }
    $Run.PendingStock.Clear()
    foreach ($entry in $snapshot.Queue) {
        if (!$entry.Stocked) { $null = $Run.PendingStock.Add("$($entry.RawId)/$($entry.Id)") }
    }
    Write-ClipTapUsage -Config $Run.Config -Role PC -Events $snapshot.Events
    return $snapshot
}

function Test-ClipCandidateSet {
    param([IDictionary] $Raw, [IDictionary] $Review)

    if (!$Review -or $Review['Candidates'] -isnot [array] -or
        $Review.Candidates.Count -ne $Raw.Candidates.Count) { return $false }
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($row in $Review.Candidates) {
        if ($row.Id -isnot [string] -or !$ids.Add($row.Id)) { return $false }
    }
    foreach ($clip in $Raw.Candidates) {
        if (!$ids.Remove($clip.Id)) { return $false }
    }
    return $true
}

function Assert-ClipDecision {
    param([IDictionary] $Run, [IDictionary] $Raw, [IDictionary] $Candidate)

    $review = $Run.Reviews[$Raw.Id]
    if ($review -and (Test-ClipCandidateSet $Raw $review)) {
        $match = $review.Candidates | Where-Object Id -CEQ $Candidate.Id
        if ($match.Decision -ceq $Candidate.Decision) { return }
        if ($match.Decision -eq 'Pending' -and $Candidate.Decision -eq 'Drop' -and
            $Raw.RawDecision -and $Raw.RawDecision -eq $review.RawDecision) { return }
    }
    $Run.Report.Reason = 'DecisionUnavailable'
    throw 'The service did not confirm the candidate decision.'
}

function Merge-ClipDecision {
    param([IDictionary] $Raw, [IDictionary] $Review)

    if (!(Test-ClipCandidateSet $Raw $Review)) { throw 'The service returned a different review set.' }
    $choice = $Review['RawDecision']
    if ($choice) {
        if ($choice -notin 'Keep', 'Remove', 'Archive' -or ($Raw.RawDecision -and $Raw.RawDecision -ne $choice)) {
            throw 'The recording decisions disagree.'
        }
        $Raw.RawDecision = $choice
        $Raw.RawActor = 'Owner'
    }
    foreach ($candidate in $Raw.Candidates) {
        $matchesById = @($Review.Candidates | Where-Object Id -CEQ $candidate.Id)
        if ($matchesById.Count) {
            $remote = $matchesById[0]
            $decision = $remote.Decision
            if ($decision -notin 'Pending', 'Post', 'Drop', 'Expired' -or
                ($candidate.Decision -ne 'Pending' -and $candidate.Decision -ne $decision)) {
                throw 'The candidate decisions disagree.'
            }
            if ($decision -eq 'Post' -and ($remote.Actor -ne 'Owner' -or
                (!$candidate['MessageId'] -and !$remote['MessageId']))) {
                throw 'The post has no owner approval on a review message.'
            }
            $candidate.Decision = $decision
            foreach ($key in 'Actor', 'Caption', 'Tags', 'OwnerTags', 'Comments', 'DropReason', 'MessageId', 'FileId') {
                if ($null -ne $remote[$key]) { $candidate[$key] = $remote[$key] }
            }
        }
        if ($choice -and $candidate.Decision -eq 'Pending') {
            $candidate.Decision = 'Drop'
            $candidate.Actor = 'Owner'
            $candidate.DropReason = 'raw decision'
        }
        if ($candidate.Decision -eq 'Expired') { $candidate.Actor = 'Job' }
    }
}

function Submit-ClipPost {
    param([IDictionary] $Run, [IDictionary] $Raw, [IDictionary] $Candidate)

    if ($Candidate.Decision -ne 'Post' -or $Candidate.Actor -ne 'Owner') {
        throw 'Only an approved candidate can enter the queue.'
    }
    Assert-ClipDecision $Run $Raw $Candidate
    if (!(Test-ClipSavedOutput $Run $Candidate Share $Raw) -or !(Test-ClipSavedOutput $Run $Candidate Trim $Raw)) {
        if ($Run.Stop) { return }
        $Run.Report.Reason = 'OutputUnverified'
        throw 'The posting queue needs a valid share copy and trim.'
    }
    $receipt = Invoke-ClipStep $Run Queue {
        Add-ClipPost -Config $Run.Config -Raw $Raw -Candidate $Candidate
    } $Raw $Candidate
    if ($receipt.Status -notin 'Queued', 'Posted' -or $receipt.Id -cne $Candidate.Id) {
        throw 'The queue did not return a receipt for this clip.'
    }
    $Candidate.QueueStatus = $receipt.Status
    $Candidate.Stocked = $receipt.Stocked
    $key = "$($Raw.Id)/$($Candidate.Id)"
    if ($receipt.Status -eq 'Queued' -and !$receipt.Stocked) { $null = $Run.PendingStock.Add($key) }
    else { $null = $Run.PendingStock.Remove($key) }
    $null = Save-ClipRecord -Config $Run.Config -Record $Raw
}

function Sync-ClipStock {
    param([IDictionary] $Run, [IDictionary] $Snapshot)

    foreach ($entry in $Snapshot.Queue) {
        $raw = $Run.Records[$entry.RawId]
        if (!$raw -or $raw['Flow'] -ne 'Review' -or $raw['Transfer']) { continue }
        $candidate = @($raw.Candidates | Where-Object Id -CEQ $entry.Id)
        if ($candidate.Count -ne 1 -or $candidate[0].Decision -ne 'Post') {
            throw 'A queue entry does not match an approved candidate.'
        }
        $clip = $candidate[0]
        if ($entry.Stocked -or $Snapshot.StockFull) {
            if (!$clip['QueueStatus'] -or $clip['Stocked'] -ne $entry.Stocked) {
                $clip.QueueStatus = 'Queued'
                $clip.Stocked = $entry.Stocked
                $null = Save-ClipRecord -Config $Run.Config -Record $raw
            }
            continue
        }
        Submit-ClipPost $Run $raw $clip
        if ($Run.Stop) { return }
    }
}

function Test-ClipMoveDecision {
    param([IDictionary] $Raw, [IDictionary] $Review)

    if (!(Test-ClipCandidateSet $Raw $Review) -or $Review['RawDecision'] -ne $Raw.RawDecision) {
        return $false
    }
    if (!$Raw['Transfer']) { return $true }
    if (!$Raw.RawDecision -and ($Review['Expired'] -isnot [bool] -or !$Review.Expired)) { return $false }

    # Recordings cannot merge a snapshot into a pending transfer.
    foreach ($clip in $Raw.Candidates) {
        $current = $Review.Candidates | Where-Object Id -CEQ $clip.Id
        if ($current.Decision -cne $clip.Decision -or $clip.Decision -eq 'Pending') { return $false }
        if ($clip.Decision -eq 'Post' -and (!$Raw.RawDecision -or $current.Actor -ne 'Owner')) { return $false }
    }
    return $true
}

function Invoke-ClipDisposition {
    param([IDictionary] $Run, [IDictionary] $Raw)

    $config = $Run.Config
    $recycle = $Raw.Status -eq 'Quarantined'
    $move = $Raw.RawDecision -in 'Remove', 'Archive'
    $retain = !$Raw.RawDecision -and $Raw.CandidatesAt -and $Raw.Candidates.Count -and $config.Recordings.RetentionEnabled -and
        $Raw.Candidates.Decision -notcontains 'Post'
    if (!$move -and !$retain -and !$recycle) { return }
    if ($Raw.Status -in 'Archived', 'Recycled') { return }
    # A saved choice cannot start a move after the service loses that choice.
    $finishing = $Raw['Transfer'] -and ![IO.File]::Exists($Raw.Path)
    if (($move -or $Raw['Transfer']) -and !$finishing) {
        $remote = $Run.Reviews[$Raw.Id]
        if (!(Test-ClipMoveDecision $Raw $remote)) {
            $Run.Report.Status = 'Failed'
            $Run.Report.Step = 'Sync'
            $Run.Report.Reason = 'DecisionUnavailable'
            $Run.Report.Failed++
            $Run.Stop = $true
            return
        }
    }
    $preview = Invoke-ClipCleanup -Config $config -Id $Raw.Id -DryRun
    if ($preview.Status -in 'Skipped', 'Protected', 'Pending') { return }
    if ($preview.Status -notin 'Planned', 'Unverified', 'Unavailable') { throw 'Unknown cleanup plan.' }
    $null = $Run.PendingCleanup.Add($Raw.Id)

    $callbacks = @{
        VerifyOutput = {
            param($clip)
            return (Test-ClipSavedOutput $Run $clip Share $Raw) -and (Test-ClipSavedOutput $Run $clip Trim $Raw)
        }
        Expire = {
            param($record)
            $answer = Invoke-ClipStep $Run Expire {
                Close-ClipReview -Config $Run.Config -Raw $record
            } $record
            if ($answer.Status -ne 'Expired' -or !(Test-ClipCandidateSet $record $answer)) { return $false }
            foreach ($item in $record.Candidates) {
                $rows = @($answer.Candidates | Where-Object Id -CEQ $item.Id)
                $expected = if ($item.Decision -eq 'Pending') { 'Expired' } else { $item.Decision }
                if ($rows.Count -ne 1 -or $rows[0].Decision -cne $expected) { return $false }
            }
            Merge-ClipDecision $record $answer
            $Run.Reviews[$record.Id] = $answer
            return !$record.RawDecision -and $record.Candidates.Decision -notcontains 'Post'
        }
        Interactive = $IsWindows -and [Environment]::UserInteractive -and
            ([Diagnostics.Process]::GetCurrentProcess().SessionId -gt 0)
    }
    $action = $preview
    if ($preview.Status -eq 'Planned') {
        if (!(Test-ClipCapacity $Run $Raw -Notify:(!$recycle -or $callbacks.Interactive))) { return }
        $action = Invoke-ClipStep $Run Cleanup {
            Invoke-ClipCleanup -Config $config -Id $Raw.Id @callbacks
        } $Raw
        if ($Run.Stop) { return }
    }
    if ($action.Status -eq 'Unverified' -and ($recycle -or $action['Action'] -eq 'Recycle')) {
        $current = $action.Record
        $current.RecycleHold = $true
        $Run.Records[$Raw.Id] = Save-ClipRecord -Config $config -Record $current
        $Run.Report.Status = 'Failed'
        $Run.Report.Failed++
        $Run.Report.Reason = 'RecycleUnverified'
        $Run.Report.Step = 'Cleanup'
        $Run.Stop = $true
        return
    }
    if ($action.Status -in 'Unavailable', 'Unverified') {
        $reason = 'RecordingUnavailable'
        $archive = $config.Setup.Paths['Archive']
        if ($action.Status -eq 'Unverified') { $reason = 'OutputUnverified' }
        elseif (($action['Action'] -eq 'Archive' -or $Raw.RawDecision -eq 'Archive') -and
            ![IO.Directory]::Exists($archive) -and [IO.File]::Exists($Raw.Path)) {
            Assert-ClipRecording $Run $Raw
            # Only a known destination outage can wait until after other recordings.
            if ($archive -and !$Raw['Transfer']) {
                $Run.ArchiveFailures++
                return
            }
            $reason = 'ArchiveUnavailable'
        }
        $Run.Report.Status = 'Failed'
        $Run.Report.Failed++
        $Run.Report.Step = 'Cleanup'
        $Run.Report.Reason = $reason
        $Run.Stop = $true
        return
    }
    if ($action.Status -ne 'Pending') { $null = $Run.PendingCleanup.Remove($Raw.Id) }
    if ($action['Record']) {
        $current = $action.Record
        $Run.Records[$Raw.Id] = $current
        foreach ($candidate in $current.Candidates) {
            Remove-ClipReviewCopy $Run $current $candidate
        }
    }
}

function Send-ClipBatchReview {
    param([IDictionary] $Run, [IDictionary] $Raw)

    foreach ($candidate in $Raw.Candidates) {
        if ($candidate.Decision -ne 'Pending' -or $candidate['MessageId']) { continue }
        if (!(Test-ClipSavedOutput $Run $candidate Share $Raw)) {
            if ($Run.Stop) { return }
            $Run.Report.Reason = 'OutputUnverified'
            throw 'The review needs a valid share copy.'
        }
        $receipt = Invoke-ClipStep $Run Review {
            Send-ClipReview -Config $Run.Config -Raw $Raw -Candidate $candidate
        } $Raw $candidate
        if ($receipt.Status -eq 'Closed') {
            $null = Receive-ClipSnapshot $Run
            Merge-ClipDecision $Raw $Run.Reviews[$Raw.Id]
            if ($candidate.Decision -eq 'Pending') { throw 'The service did not close the review.' }
        }
        else {
            if ($receipt.Status -ne 'Sent' -or !$receipt.MessageId -or !$receipt.FileId) {
                throw 'The review has no receipt.'
            }
            $candidate.MessageId = $receipt.MessageId
            $candidate.FileId = $receipt.FileId
        }
        $null = Save-ClipRecord -Config $Run.Config -Record $Raw
    }
}

function Invoke-ClipReview {
    param([IDictionary] $Run, [IDictionary] $Raw)

    Send-ClipBatchReview $Run $Raw
    if ($Run.Stop) { return }
    foreach ($candidate in $Raw.Candidates) {
        if ($candidate.Decision -in 'Drop', 'Expired') {
            Remove-ClipReviewCopy $Run $Raw $candidate
            if ($Run.Stop) { return }
            continue
        }
        if ($candidate.Decision -eq 'Post' -and !$candidate['QueueStatus']) {
            Assert-ClipDecision $Run $Raw $candidate
            if (!(Test-ClipSavedOutput $Run $candidate Share $Raw)) {
                if ($Run.Stop) { return }
                $Run.Report.Reason = 'OutputUnverified'
                throw 'The approved share changed.'
            }
            Confirm-ClipOutput $Run $Raw $candidate Trim
            if ($Run.Stop) { return }
            Submit-ClipPost $Run $Raw $candidate
            if ($Run.Stop) { return }
        }
    }
    Invoke-ClipDisposition $Run $Raw
}
