#requires -Version 7.4
. (Join-Path $PSScriptRoot 'Samples.ps1')

$root = [IO.Directory]::CreateTempSubdirectory('clip-expiry-')
try {
    $config = Get-TestConfig $root.FullName
    $call = @{ Config = $config; Now = [DateTimeOffset]'2031-04-04T15:00:00Z' }
    $start = $call.Now
    $open = Initialize-TestRaw $config open
    $late = Initialize-TestRaw $config late
    $held = Initialize-TestRaw $config held
    foreach ($raw in $open, $late, $held) {
        $null = Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[0]
    }
    $reviews = @(Get-TestMessage $config Review)
    $null = Add-ClipTelegramUpdate @call -MessageId $reviews[0].MessageId -Text 'Maybe #second'
    $null = Add-ClipTelegramUpdate @call -MessageId $reviews[2].MessageId -Text '/raw'
    $call.Now = $start.AddDays(3).AddSeconds(-1)
    $null = Invoke-ClipTelegramService @call
    if (Get-TestMessage $config Reminder) { throw 'The reminder came too early.' }
    $call.Now = $start.AddDays(3)
    $null = Invoke-ClipTelegramService @call
    if (@(Get-TestMessage $config Reminder).Count -ne 1) { throw 'The first reminder came too late.' }
    $call.Now = $start.AddDays(6)
    $null = Invoke-ClipTelegramService @call
    $reminder = @(Get-TestMessage $config Reminder)
    if ($reminder.Count -ne 1 -or $reminder[0].Text -notmatch '\b3\b' -or
        $reminder[0].Role -cne 'Service' -or @(Get-TestMessage $config Review).Count -ne 3) {
        throw 'Expected a single reminder with the count and no video.'
    }

    $call.Now = $start.AddDays(30)
    Add-TestTap $config $reviews[1] Post
    Add-TestTap $config (Get-TestMessage $config Raw) 'Keep raw'
    if ((Close-ClipReview @call -Raw $late).Status -ne 'Conflict' -or
        (Close-ClipReview @call -Raw $held).Status -ne 'Conflict') {
        throw 'Expiry overtook a waiting Post or Keep tap.'
    }
    $expired = Close-ClipReview @call -Raw $open
    $repeat = Close-ClipReview @call -Raw $open
    if ($expired.Status -cne 'Expired' -or $repeat.Status -cne 'Expired' -or
        $expired.Candidates[0].Decision -cne 'Expired' -or $expired.Candidates[0].Actor -or
        $expired.Candidates[0].OwnerTags.Count -or $expired.Candidates[0].Comments.Count) {
        throw 'Expiry lost its receipt or kept labels for an undecided candidate.'
    }
    $changed = $open.Clone()
    $changed.Candidates = @(@{ Id = 'other'; Decision = 'Pending' })
    if ((Close-ClipReview @call -Raw $changed).Status -ne 'Conflict') {
        throw 'A receipt authorized a different candidate set.'
    }
    $changed.Candidates[0].Id = $open.Candidates[0].Id + [char]0
    if ((Close-ClipReview @call -Raw $changed).Status -ne 'Conflict') {
        throw 'A malformed ID reused a receipt.'
    }
    $changed.Candidates[0] = @{ Id = $open.Candidates[0].Id; Decision = 'Pending' }
    $changed.RawDecision = @()
    if ((Close-ClipReview @call -Raw $changed).Status -ne 'Conflict') {
        throw 'A malformed recording decision reused a receipt.'
    }
    $changed.RawDecision = 'Keep'
    if ((Close-ClipReview @call -Raw $changed).Status -ne 'Conflict') {
        throw 'A receipt overrode a local recording choice.'
    }
    $changed.RawDecision = $null
    $changed.Candidates[0].Decision = 'Pending' + [char]0
    if ((Close-ClipReview @call -Raw $changed).Status -ne 'Conflict') {
        throw 'A malformed decision reused a receipt.'
    }
    $changed.Candidates[0].Decision = 'Post'
    if ((Close-ClipReview @call -Raw $changed).Status -ne 'Conflict') {
        throw 'A receipt overrode a local Post.'
    }
    Add-TestTap $config $reviews[0] Post
    $null = Add-ClipTelegramUpdate @call -MessageId $reviews[0].MessageId -Text 'Ignore this #tag'
    $service = Invoke-ClipTelegramService @call
    $events = $service.Events
    if (($events.Kind -join ',') -cne 'Post,Keep' -or $events[0].LengthSeconds -ne 10 -or
        $events[0].DelaySeconds -ne (30 * 86400) -or $events[0].Game -ne 'Relay Test' -or
        (Invoke-ClipTelegramService @call).Events.Count) {
        throw 'The service lost, duplicated or mislabeled a tap during expiry.'
    }
    $snapshot = Sync-ClipTelegram @call
    $closed = $snapshot.Raws | Where-Object Id -CEQ open
    if ($closed.Candidates[0].Decision -cne 'Expired' -or $closed.Candidates[0].Comments.Count -or
        ($snapshot.Raws | Where-Object Id -CEQ late).Candidates[0].Decision -cne 'Post' -or
        ($snapshot.Raws | Where-Object Id -CEQ held).RawDecision -cne 'Keep' -or
        ($snapshot.Events.Id -join ',') -cne ($events.Id -join ',')) {
        throw 'The PC did not receive the authoritative decisions and event IDs.'
    }
    if (($snapshot.Events | ConvertTo-Json) -match 'Maybe|\.mp4|/raw|Round |OwnerId|ChannelId|MessageId') {
        throw 'A tap event contains private data.'
    }

    $empty = Initialize-TestRaw $config empty
    $empty.Candidates = @()
    $null = Request-ClipRawDecision @call -Raw $empty
    $null = Invoke-ClipTelegramService @call
    $question = @(Get-TestMessage $config Raw) | Where-Object Text -Match 'raw-empty\.mp4'
    Add-TestTap $config $question 'Remove raw'
    $null = Invoke-ClipTelegramService @call
    $saved = (Sync-ClipTelegram @call).Raws | Where-Object Id -CEQ empty
    if ($saved.RawDecision -cne 'Remove' -or $saved.Candidates.Count) {
        throw 'An empty recording lost its explicit decision.'
    }

    $stale = Initialize-TestRaw $config stale
    $receipt = Send-ClipReview @call -Raw $stale -Candidate $stale.Candidates[0]
    $message = Get-TestMessage $config Review | Where-Object MessageId -EQ $receipt.MessageId
    Add-TestTap $config $message Drop
    $call.Now = $call.Now.AddDays(30)
    if ((Close-ClipReview @call -Raw $stale).Status -ne 'Conflict') {
        throw 'Expiry discarded a Drop before the PC received it.'
    }
    $stale.Candidates[0].Decision = 'Drop'
    if ((Close-ClipReview @call -Raw $stale).Status -ne 'Expired') {
        throw 'A Drop alone must not block retention after sync.'
    }
    $null = Invoke-ClipTelegramService @call
    $reason = Get-TestMessage $config Reason
    if (!$reason) { throw 'Retention lost the reason prompt for a Drop.' }
    $null = Add-ClipTelegramUpdate @call -MessageId $reason.MessageId -Text 'Too early'
    $null = Add-ClipTelegramUpdate @call -MessageId $receipt.MessageId -Text 'Later #better'
    $null = Invoke-ClipTelegramService @call
    $saved = ((Sync-ClipTelegram @call).Raws | Where-Object Id -CEQ stale).Candidates[0]
    if ($saved.Decision -ne 'Drop' -or $saved.DropReason -cne 'Too early' -or
        $saved.Comments[0] -cne 'Later' -or $saved.OwnerTags[0] -cne 'better') {
        throw 'Retention discarded labels for a dropped candidate.'
    }

    $partial = Initialize-TestRaw $config partial
    $partial.Candidates += (Initialize-TestRaw $config unseen).Candidates[0]
    $null = Send-ClipReview @call -Raw $partial -Candidate $partial.Candidates[0]
    $call.Now = $call.Now.AddDays(30)
    if ((Close-ClipReview @call -Raw $partial).Status -ne 'Conflict') {
        throw 'A recording with an unseen candidate became eligible for retention.'
    }
    $numeric = Initialize-TestRaw $config '123'
    $null = Send-ClipReview @call -Raw $numeric -Candidate $numeric.Candidates[0]
    $call.Now = $call.Now.AddDays(30)
    if ((Close-ClipReview @call -Raw $numeric).Status -ne 'Expired') { throw 'A valid string ID was refused.' }
    $numeric.Id = @('123')
    if ((Close-ClipReview @call -Raw $numeric).Status -ne 'Conflict') { throw 'An array reused a raw receipt.' }
    $numeric.Id = 123L
    if ((Close-ClipReview @call -Raw $numeric).Status -ne 'Conflict') { throw 'A number reused a raw receipt.' }
    'Expiry, reminders and event tests passed.'
}
finally {
    if ($root.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
        Remove-Item -LiteralPath $root.FullName -Recurse -Force
    }
}
