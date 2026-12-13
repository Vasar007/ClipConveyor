using namespace System.Collections

function Find-ClipTelegramChat {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [IDictionary] $Config)
    $ErrorActionPreference = 'Stop'

    if ($Config.Telegram.Mode -ne 'Live' -or $Config.Setup.Preset -notin 'Split','PCOnly' -or
        ($Config.Setup.Preset -eq 'Split' -and $Config.Setup.LocalTarget -ne 'Service')) {
        throw 'Run discovery only on the live polling host.'
    }
    $folder = Get-TgDirectory $Config.Setup.Paths.Work @('Telegram', 'Live', 'Service')
    $lock = Open-TgLock $folder $Config.Telegram.LockTimeoutSeconds
    try {
        # With no offset the poller can still read these updates.
        $reply = Invoke-ClipBotApi -Config $Config -Method getUpdates -Body @{ limit = 100; timeout = 0 }
        if (!$reply.ok) { throw 'Telegram discovery failed.' }
        $seen = [Collections.Generic.HashSet[long]]::new()
        foreach ($update in $reply.result) {
            $chat = $update.message.chat
            $author = $update.message.from
            $channel = $update.channel_post.chat
            if ($chat.type -ceq 'private' -and $chat.id -is [long] -and $chat.id -gt 0 -and
                $author.id -eq $chat.id -and $author.is_bot -eq $false -and $seen.Add($chat.id)) {
                @{ Role = 'Owner'; Id = $chat.id }
            }
            if ($channel.type -ceq 'channel' -and $channel.id -is [long] -and $channel.id -lt 0 -and
                !$channel.username -and !$channel.active_usernames -and $seen.Add($channel.id)) {
                @{ Role = 'Channel'; Id = $channel.id }
            }
        }
    }
    finally { $lock.Dispose() }
}

function Test-TgRemovalEnabled {
    param([IDictionary] $Config)
    return $Config.Recordings.RemovalEnabled -is [bool] -and $Config.Recordings.RemovalEnabled
}

function Get-TgAction {
    param([string] $Kind, [IDictionary] $Config)
    switch ($Kind) {
        Folder { 'Take'; 'Skip' }
        Long { 'Process'; 'Skip' }
        Batch { 'ProcessAll' }
        Review { 'Post'; 'Drop'; 'Caption' }
        Raw {
            if (Test-TgRemovalEnabled $Config) { 'Remove' }
            'Archive'; 'Keep'
        }
    }
}

function Get-TgButton {
    param([IDictionary] $Card)
    foreach ($action in $Card.Actions) {
        $label = switch ($action) {
            ProcessAll { 'Process all' }
            { $_ -in 'Remove', 'Archive', 'Keep' } { "$action raw" }
            default { $action }
        }
        @{ text = $label; callback_data = "$($Card.Key).$action" }
    }
}

function Get-TgMessage {
    param([IDictionary] $Context, [string] $Kind, [string] $Subject)
    $key = Get-TgKey "$Kind/$Subject"
    $card = $Context.State.Messages[$key]
    if (!$card) {
        $card = @{
            Key = $key
            Kind = $Kind
            Subject = $Subject
            Status = 'Ready'
            Actions = @(Get-TgAction $Kind $Context.Config)
        }
        $Context.State.Messages[$key] = $card
    }
    elseif ($card.Kind -cne $Kind -or $card.Subject -cne $Subject) { throw 'Message ID conflict.' }
    return $card
}

function Complete-TgMessage {
    param([IDictionary] $Context, [IDictionary] $Card, [long] $MessageId, [string] $FileId)
    if ($MessageId -lt 0 -or ($Card.Kind -ne 'Post' -and !$MessageId)) { throw 'Missing message ID.' }
    if ($Card.Kind -eq 'Review' -and $FileId -cnotmatch '\A[a-zA-Z0-9_-]{1,2048}\z') {
        throw 'Missing review file ID.'
    }
    if ($Card.Kind -ne 'Post') {
        foreach ($other in $Context.State.Messages.Values) {
            if ($other.Kind -ne 'Post' -and $other.MessageId -eq $MessageId -and $other.Key -cne $Card.Key) {
                throw 'Message ID already in use.'
            }
        }
    }
    $Card.Status = 'Sent'
    $Card.MessageId = $MessageId
    $Card.FileId = $FileId
    $Card.SentAt = $Card.AttemptAt
    Save-TgState $Context
}

function Send-TgMessage {
    param(
        [IDictionary] $Context,
        [IDictionary] $Card,
        [string] $Text,
        [string] $UploadPath,
        [string] $Video
    )

    if ($Card.Status -eq 'Sent') { return }
    if ($Card.Status -eq 'Uncertain') { throw 'Resolve the unknown Telegram send before retrying.' }
    if ($Card.RetryAt -and $Context.Now -lt [DateTimeOffset]$Card.RetryAt) {
        throw 'Telegram limited this send. Retry later.'
    }
    $method = 'sendMessage'
    $body = @{ chat_id = $Context.Owner }
    if ($Card.Kind -eq 'Post') { $body.chat_id = $Context.Channel }
    if ($Video -or $UploadPath) {
        $method = 'sendVideo'
        $body.caption = $Text
        $body.supports_streaming = $true
        if ($Video) { $body.video = $Video }
    }
    else { $body.text = $Text }
    if ($Card.Actions.Count) { $body.reply_markup = @{ inline_keyboard = ,@(Get-TgButton $Card) } }

    # Persist the intent before the request. A crash here requires reconciliation.
    $Card.Status = 'Uncertain'
    $Card.AttemptAt = $Context.At
    Save-TgState $Context
    $response = Invoke-TgApi $Context $method $body $UploadPath $Card.Kind
    if ($response.NotSent -is [bool] -and $response.NotSent) {
        $Card.Status = 'Ready'
        Save-TgState $Context
        throw 'Telegram request did not start. Check the local configuration.'
    }
    if ($response.ok -isnot [bool]) { throw 'Unknown Telegram response.' }
    if ($response.ok) {
        $result = $response.result
        if ($null -eq $result.message_id -or ($result.chat.id -isnot [long] -and $result.chat.id -isnot [int]) -or
            $result.chat.id -ne $body.chat_id) {
            throw 'Telegram did not return a receipt for the expected chat.'
        }
        Complete-TgMessage $Context $Card $result.message_id $result.video.file_id
        return
    }

    $code = [int]$response.error_code
    if ($code -lt 400 -or $code -ge 500) { throw 'Unknown Telegram send outcome.' }
    $Card.Status = 'Ready'
    if ($code -eq 429) {
        $seconds = [Math]::Max(1, [int]$response.parameters.retry_after)
        $Card.RetryAt = $Context.Now.AddSeconds($seconds).ToUniversalTime().ToString('o')
    }
    if ($Video -and $code -eq 400 -and $response.InvalidFileId -eq $true) {
        $Card.InvalidFileId = $true
        Save-TgState $Context
        return
    }
    Save-TgState $Context
    throw "Telegram rejected the request (HTTP $code)."
}

function Send-ClipFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [string] $RunId,
        [Parameter(Mandatory)] [ValidateSet('PC','Service')] [string] $Role,
        [ValidateSet('Failed','Disk','OverBudget','ArchiveUnavailable')] [string] $Reason = 'Failed',
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    $messages = @{
        Failed = 'The run failed.'
        Disk = 'The run stopped because disk space is low.'
        OverBudget = 'The judge reached its spending limit.'
        ArchiveUnavailable = 'The archive is unavailable. The recording stayed in place.'
    }
    $failureId = Get-TgKey $RunId
    $text = "$Role. $($messages[$Reason])"
    Invoke-TgLocked (Get-TgContext $Config $Role $Now) {
        param($ctx)
        $card = Get-TgMessage $ctx Failure $failureId
        Send-TgMessage $ctx $card $text
        @{ Status = $card.Status; MessageId = $card.MessageId }
    }
}

function Get-ClipTelegramPending {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [ValidateSet('PC','Service')] [string] $Role,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    Invoke-TgLocked (Get-TgContext $Config $Role $Now) {
        param($ctx)
        $pending = foreach ($card in $ctx.State.Messages.Values) {
            if ($card.Status -eq 'Uncertain') {
                @{ Key = $card.Key; Kind = $card.Kind; Subject = $card.Subject; Time = $card.AttemptAt }
            }
        }
        $unbound = foreach ($tap in $ctx.State.Deferred) {
            if (!$tap.Key) { continue }
            $card = $ctx.State.Messages[$tap.Key]
            if ($card -and $card.Status -ne 'Sent' -and $tap.Action -cin $card.Actions) {
                @{ Key = $tap.Key; Kind = $card.Kind; MessageId = $tap.MessageId; FileId = $tap.FileId }
            }
        }
        @{ Pending = @($pending); Unbound = @($unbound) }
    }
}

function Resolve-ClipTelegramSend {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [ValidateSet('PC','Service')] [string] $Role,
        [Parameter(Mandatory)] [string] $Key,
        [Parameter(Mandatory)] [ValidateSet('Sent','NotSent')] [string] $Outcome,
        [long] $MessageId,
        [string] $FileId,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    if ($Outcome -eq 'Sent' -and $MessageId -le 0) { throw 'Provide the message ID from the chat.' }
    $receipt = @{ Key = $Key; Outcome = $Outcome; MessageId = $MessageId; FileId = $FileId }
    Invoke-TgLocked (Get-TgContext $Config $Role $Now) {
        param($ctx)
        $card = $ctx.State.Messages[$receipt.Key]
        if ($card.Status -ne 'Uncertain') { throw 'Select an unresolved send.' }
        if ($receipt.Outcome -eq 'Sent') {
            Complete-TgMessage $ctx $card $receipt.MessageId $receipt.FileId
        }
        else {
            $card.Status = 'Ready'
            Save-TgState $ctx
        }
        @{ Status = $card.Status }
    }
}
