#requires -Version 7.4
. (Join-Path $PSScriptRoot 'Samples.ps1')

$root = [IO.Directory]::CreateTempSubdirectory('clip-replay-')
try {
    $config = Get-TestConfig $root.FullName
    $clock = [DateTimeOffset]'2031-06-02T06:00:00Z'
    $call = @{ Config = $config; Now = $clock }
    $options = $config.Telegram
    $options.Responder = {
        param($method, $body)
        if ($method -eq 'sendMessage' -and $body.text.StartsWith('Take ')) {
            $data = $body.reply_markup.inline_keyboard[0][0].callback_data
            $null = Add-ClipTelegramUpdate @call -MessageId 31 -Data $data
            $null = Invoke-ClipTelegramService @call
            return @{ ok = $true; result = @{ message_id = 31; chat = @{ id = 1 } } }
        }
    }.GetNewClosure()
    $question = Request-ClipFolder @call -Folder 'Arena'
    if ($question.Decision -cne 'Pending') { throw 'A tap ran without a registered message.' }
    $options.Remove('Responder')
    $null = Invoke-ClipTelegramService @call
    $snapshot = Sync-ClipTelegram @call
    if ($snapshot.Folders[0].Decision -cne 'Take' -or $snapshot.Events.Count -ne 1) {
        throw 'A tap between the send and the receipt went missing.'
    }

    $raw = Initialize-TestRaw $config restart
    $review = Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[0]
    $message = Get-TestMessage $config Review
    $button = ($message.Buttons | Where-Object Text -EQ Post).Data
    if ($button.Length -gt 64 -or $button -notmatch '^[a-z0-9]+\.Post$') { throw 'Invalid callback data.' }
    $chat = @{ type = 'private'; id = 1L }
    $target = @{ message_id = [long]$review.MessageId; chat = $chat }
    $wire = @{
        Items = @(
            @{ update_id = 300L; message = @{
                from = @{ id = 1L }; chat = $chat; reply_to_message = $target; text = 'First'
            } }
            @{ update_id = 301L; callback_query = @{
                id = 'a'; from = @{ id = 1L }; message = $target; data = $button.Replace('.Post', '.Remove')
            } }
            @{ update_id = 302L; callback_query = @{
                id = 'bot'; from = @{ id = 1L; is_bot = $true }; message = $target; data = $button
            } }
            @{ update_id = 303L; callback_query = @{
                id = 'group'; from = @{ id = 1L }; data = $button
                message = @{ message_id = $target.message_id; chat = @{ id = 1L; type = 'group' } }
            } }
        )
        Offset = 0
    }
    $options.Responder = {
        param($method, $body)
        if ($method -eq 'getUpdates') {
            $wire.Offset = $body.offset
            return @{ ok = $true; result = $wire.Items }
        }
    }.GetNewClosure()
    $null = Invoke-ClipTelegramService @call
    $null = Invoke-ClipTelegramService @call
    $saved = (Sync-ClipTelegram @call).Raws[0].Candidates[0]
    if ($wire.Offset -ne 304 -or ($saved.Comments -join ',') -cne 'First' -or $saved.Decision -ne 'Pending') {
        throw 'A repeated update duplicated a label or changed the decision.'
    }

    $call.Now = $clock.AddDays(8)
    $wire.Items = @(@{ update_id = 4L; callback_query = @{
        id = 'b'; from = @{ id = 1L }; message = $target; data = $button
    } })
    $null = Invoke-ClipTelegramService @call
    $result = Sync-ClipTelegram @call
    if ($wire.Offset -ne 0 -or $result.Raws[0].Candidates[0].Decision -ne 'Post') {
        throw 'A new range of update IDs after a quiet week lost the tap.'
    }

    $options.Remove('Responder')
    $call.Now = $call.Now.AddDays(2)
    $null = Add-ClipTelegramUpdate @call -MessageId $review.MessageId -Text 'Second'
    $null = Invoke-ClipTelegramService @call
    $call.Now = $call.Now.AddDays(2)
    $null = Invoke-ClipTelegramService @call
    $saved = (Sync-ClipTelegram @call).Raws[0].Candidates[0]
    if (($saved.Comments -join ',') -cne 'First,Second') {
        throw 'A sandbox restart delivered an old reply twice.'
    }
    $config = Get-TestConfig (Join-Path $root 'Order')
    $call.Config = $config
    $pair = Initialize-TestRaw $config pair
    $pair.Candidates += (Initialize-TestRaw $config pending).Candidates[0]
    $receipt = Send-ClipReview @call -Raw $pair -Candidate $pair.Candidates[0]
    $null = Add-ClipTelegramUpdate @call -MessageId $receipt.MessageId -Text '/raw'
    $null = Invoke-ClipTelegramService @call
    $prompt = Get-TestMessage $config Raw
    $config.Telegram.Responder = {
        param($method, $body)
        if ($method -eq 'sendVideo') {
            $data = ($body.reply_markup.inline_keyboard[0] | Where-Object text -EQ Post).callback_data
            $null = Add-ClipTelegramUpdate @call -MessageId 31 -Data $data
            Add-TestTap $config $prompt 'Remove raw'
            $null = Invoke-ClipTelegramService @call
            return @{ ok = $true; result = @{
                chat = @{ id = 1L }; message_id = 31L; video = @{ file_id = 'accepted' }
            } }
        }
    }.GetNewClosure()
    $null = Send-ClipReview @call -Raw $pair -Candidate $pair.Candidates[1]
    $before = Sync-ClipTelegram @call
    if ($before.Raws[0].RawDecision -or $before.Events.Count) { throw 'Remove overtook a waiting Post.' }
    $null = Invoke-ClipTelegramService @call
    $after = Sync-ClipTelegram @call
    if ($after.Raws[0].RawDecision -cne 'Remove' -or
        ($after.Raws[0].Candidates.Decision -join ',') -cne 'Drop,Post' -or
        ($after.Events.Kind -join ',') -cne 'Post,Remove') {
        throw 'Delayed receipts lost the order of the recording decisions.'
    }
    'Early delivery and replay tests passed.'
}
finally {
    if ($root.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
        Remove-Item -LiteralPath $root.FullName -Recurse -Force
    }
}
