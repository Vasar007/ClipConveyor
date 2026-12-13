using namespace System.Collections

function ConvertFrom-TgUpdate {
    param([IDictionary] $Service, [IDictionary] $Update)
    $query = $Update.callback_query
    $key = $action = $text = $fileId = $null
    if ($query) {
        $message = $query.message
        $author = $query.from
        $target = $message.message_id
        if ($query.data -isnot [string] -or $query.data -cnotmatch '\A([a-f0-9]{24})\.([A-Za-z]+)\z') { return }
        $key = $Matches[1]
        $action = $Matches[2]
        if ($message.video.file_id -is [string] -and $message.video.file_id -cmatch '\A[a-zA-Z0-9_-]{1,2048}\z') {
            $fileId = $message.video.file_id
        }
    }
    else {
        $message = $Update.message
        $author = $message.from
        $target = $message.reply_to_message.message_id
        if ($message.text -isnot [string] -or !$message.text.Trim() -or
            $message.reply_to_message.chat.id -ne $Service.Owner) { return }
        $text = $message.text.Trim()
    }
    if ($author.id -isnot [long] -or $author.id -ne $Service.Owner -or $author.is_bot -or
        $message.chat.id -isnot [long] -or $message.chat.id -ne $Service.Owner -or
        $message.chat.type -cne 'private' -or $target -isnot [long] -or $target -le 0) { return }

    # Never keep the sender object, account fields or the whole update.
    return @{
        Id = $Update.update_id
        MessageId = $target
        Key = $key
        Action = $action
        FileId = $fileId
        Text = $text
        Time = $Service.At
    }
}

function Test-TgCaptionOpen {
    param([IDictionary] $Service, [IDictionary] $Clip)
    if ($Clip.Decision -eq 'Pending') { return $true }
    if ($Clip.Decision -ne 'Post') { return $false }
    $item = $Service.State.Queue[$Clip.Key]
    return !$item -or $Service.State.Messages[$item.Publication].Status -eq 'Ready'
}

function Invoke-TgReply {
    param([IDictionary] $Service, [IDictionary] $Card, [string] $Text)
    if ($Card.Kind -eq 'Folder') {
        if ($Card.Decision -eq 'Pending' -and (Test-TgName $Text)) { $Card.Game = $Text }
        return
    }
    if ($Card.Kind -notin 'Review','Reason','Caption' -or $Card.Answered) { return }
    $raw = Get-TgRaw $Service $Card.RawId
    $clip = Get-TgCandidate $raw $Card.Id
    if ($clip.Decision -eq 'Expired') { return }
    switch ($Card.Kind) {
        Review {
            if ($Text -ceq '/raw') {
                if (!$raw.Expired) { $raw.Prompt = $true }
                return
            }
            $parsed = ConvertFrom-ClipComment $Text
            if ($parsed.Comment) { $clip.Comments += $parsed.Comment }
            foreach ($tag in $parsed.Tags) {
                if ($tag -notin $clip.OwnerTags) { $clip.OwnerTags += $tag }
            }
        }
        Reason {
            if ($clip.Decision -eq 'Drop' -and !$clip.DropReason) { $clip.DropReason = $Text }
            $Card.Answered = $true
        }
        Caption {
            if ($clip.CaptionKey -ceq $Card.Key -and (Test-TgCaptionOpen $Service $clip)) {
                $clip.Caption = $Text
                $clip.CaptionKey = $null
                $Card.Answered = $true
            }
        }
    }
}

function Invoke-TgTap {
    param([IDictionary] $Service, [IDictionary] $Card, [IDictionary] $Tap)
    $action = $Tap.Action
    if ($Tap.Key -cne $Card.Key -or $action -cnotin $Card.Actions) { return }
    $length = 0
    switch ($Card.Kind) {
        { $_ -in 'Folder','Long' } {
            if ($Card.Decision -ne 'Pending') { return }
            $Card.Decision = $action
            $length = [double]$Card.Duration
        }
        Batch {
            if ($Card.Answered) { return }
            foreach ($id in $Card.Members) {
                $item = $Service.State.Messages[$id]
                if ($item.Decision -eq 'Pending') { $item.Decision = 'Process' }
            }
            $Card.Answered = $true
        }
        Review {
            $raw = Get-TgRaw $Service $Card.RawId
            $clip = Get-TgCandidate $raw $Card.Id
            if ($raw.Expired) { return }
            $length = $clip.End - $clip.Start
            if ($action -eq 'Caption') {
                if ($clip.CaptionKey -or !(Test-TgCaptionOpen $Service $clip)) { return }
                $prompt = Get-TgMessage $Service Caption "$($Card.Key)/$($Tap.Id)"
                $prompt.RawId = $raw.Id
                $prompt.Id = $clip.Id
                $clip.CaptionKey = $prompt.Key
            }
            else {
                if ($clip.Decision -ne 'Pending' -or $raw.RawDecision) { return }
                $clip.Decision = $action
                $clip.Actor = 'Owner'
                $clip.DecidedAt = $Tap.Time
                $clip.Sequence = $Service.State.Events.Count
                if ($action -eq 'Drop') {
                    $prompt = Get-TgMessage $Service Reason $Card.Key
                    $prompt.RawId = $raw.Id
                    $prompt.Id = $clip.Id
                }
            }
        }
        Raw {
            $raw = Get-TgRaw $Service $Card.RawId
            if ($raw.RawDecision -or $raw.Expired) { return }
            if ($action -eq 'Remove' -and !(Test-TgRemovalEnabled $Service.Config)) { return }
            $raw.RawDecision = $action
            foreach ($clip in $raw.Candidates) {
                if ($clip.Decision -eq 'Pending') {
                    $clip.Decision = 'Drop'
                    $clip.Actor = 'Owner'
                    $clip.DecidedAt = $Tap.Time
                    $clip.DropReason = 'raw decision'
                }
            }
        }
        default { return }
    }
    $delay = ([DateTimeOffset]$Tap.Time - [DateTimeOffset]$Card.SentAt).TotalSeconds
    $Service.State.Events += @{
        Id = "tap-$($Service.State.Events.Count + 1)"
        Time = $Tap.Time
        Kind = $action
        Game = $Card.Game
        DelaySeconds = [Math]::Max(0.0, $delay)
        LengthSeconds = $length
    }
}

function Invoke-TgInput {
    param([IDictionary] $Service, [IDictionary] $Item, [IDictionary] $Waiting)
    if ($Item.Key) {
        $question = $Service.State.Messages[$Item.Key]
        if (!$question -or $Item.Action -cnotin $question.Actions) { return $true }
        if ($question.Status -eq 'Sent' -and $question.MessageId -ne $Item.MessageId) { return $true }
        if ($Item.Action -eq 'Remove' -and !(Test-TgRemovalEnabled $Service.Config)) { return $true }
        if ($Item.Action -ceq 'Caption') {
            $queued = $Service.State.Queue[$Item.Key]
            if ($queued -and $Service.State.Messages[$queued.Publication].Status -eq 'Uncertain') { return $false }
        }
        if ($question.RawId -and $Waiting.Contains($question.RawId)) { return $false }
    }
    $awaiting = $false
    foreach ($card in $Service.State.Messages.Values) {
        if ($card.Kind -eq 'Post') { continue }
        if ($card.Status -ne 'Sent') {
            if (($card.Kind -in 'Folder','Long','Review' -or $card.Status -eq 'Uncertain') -and
                (!$Item.Key -or $Item.Key -ceq $card.Key)) {
                $awaiting = $true
            }
            continue
        }
        if ($card.MessageId -ne $Item.MessageId) { continue }
        if ($Item.Key) { Invoke-TgTap $Service $card $Item }
        else { Invoke-TgReply $Service $card $Item.Text }
        return $true
    }
    # The PC can still be saving the receipt for a tap that just arrived.
    if ($awaiting -and $Item.Key -and $question.RawId) { $Waiting[$question.RawId] = $true }
    return !$awaiting
}

function Receive-TgUpdate {
    param([IDictionary] $Service)
    $state = $Service.State
    # Telegram drops updates after a day and can restart numbering after a quiet week.
    if ($state.LastUpdateAt -and ($Service.Now - [DateTimeOffset]$state.LastUpdateAt).TotalDays -gt 1) {
        $state.Offset = 0
    }
    $body = @{ offset = $state.Offset; limit = 100; timeout = 0; allowed_updates = @('message','callback_query') }
    $reply = Invoke-TgApi $Service getUpdates $body
    if (!$reply.ok -or $reply.result -isnot [array]) { throw 'Telegram polling failed.' }
    $held = @()
    $waiting = @{}
    foreach ($pending in $state.Deferred) {
        if (!(Invoke-TgInput $Service $pending $waiting)) { $held += $pending }
    }
    $answers = @()
    foreach ($update in $reply.result) {
        if ($update.update_id -isnot [long] -or $update.update_id -lt $state.Offset) { continue }
        $state.LastUpdateAt = $Service.At
        $item = ConvertFrom-TgUpdate $Service $update
        if ($item -and !(Invoke-TgInput $Service $item $waiting)) { $held += $item }
        if ($update.callback_query.id) { $answers += $update.callback_query.id }
        $state.Offset = [long]$update.update_id + 1
    }
    $state.Deferred = $held
    Save-TgState $Service

    # An expired callback can no longer display an answer. Its decision is durable.
    foreach ($query in $answers) {
        $answer = Invoke-TgApi $Service answerCallbackQuery @{ callback_query_id = $query }
        if (!$answer.ok -and $answer.error_code -ne 400) { throw 'Telegram could not acknowledge the tap.' }
    }
    return $reply.result.Count -lt $body.limit
}

function Close-TgRaw {
    param([IDictionary] $Service, [IDictionary] $Data)
    if ($Data.RawId -isnot [string]) { return @{ Status = 'Conflict'; Candidates = @() } }
    $raw = Get-TgRaw $Service $Data.RawId
    $conflict = @{ Status = 'Conflict'; Candidates = $raw.Candidates }
    if ($null -ne $Data.RawDecision -and ($Data.RawDecision -isnot [string] -or $Data.RawDecision.Length)) {
        return $conflict
    }
    if ($raw.RawDecision -or !$raw.Candidates.Count -or
        $Data.Candidates -isnot [array] -or $Data.Candidates.Count -ne $raw.Candidates.Count) { return $conflict }

    # Drain pending taps on the service under the same lock as the expiry.
    if (!$raw.Expired -and (!(Receive-TgUpdate $Service) -or $raw.RawDecision)) { return $conflict }
    $prompt = $Service.State.Messages[(Get-TgKey "Raw/$($raw.Id)")]
    if ($prompt.Status -eq 'Uncertain') { return $conflict }
    foreach ($tap in $Service.State.Deferred) {
        if ($tap.Key -and $Service.State.Messages[$tap.Key].RawId -ceq $raw.Id) { return $conflict }
    }
    foreach ($clip in $raw.Candidates) {
        $matchesById = @($Data.Candidates | Where-Object {
            $_.Id -is [string] -and [string]::Equals($_.Id, $clip.Id, [StringComparison]::Ordinal)
        })
        if ($matchesById.Count -ne 1 -or !$clip.MessageId -or $clip.Decision -eq 'Post') { return $conflict }
        $local = $matchesById[0].Decision
        if ($local -isnot [string]) { return $conflict }
        if ($raw.Expired -and $clip.Decision -eq 'Expired' -and $local.Equals('Pending')) { continue }
        if (!$local.Equals($clip.Decision)) { return $conflict }
    }
    if ($raw.Expired) { return @{ Status = 'Expired'; Candidates = $raw.Candidates } }
    foreach ($clip in $raw.Candidates) {
        if ($clip.Decision -eq 'Pending') {
            $clip.Decision = 'Expired'
            $clip.Comments = @()
            $clip.OwnerTags = @()
        }
    }
    $raw.Expired = $true
    Save-TgState $Service
    return @{ Status = 'Expired'; Candidates = $raw.Candidates }
}
