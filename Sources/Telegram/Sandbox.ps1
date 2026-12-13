using namespace System.Collections

function Get-TgSandbox {
    param([IDictionary] $Config, [DateTimeOffset] $Now)
    if ($Config.Telegram.Mode -ne 'Sandbox') { throw 'This command needs the sandbox.' }
    return Get-TgContext $Config Bot $Now
}

function Get-ClipTelegramSandbox {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    Invoke-TgLocked (Get-TgSandbox $Config $Now) {
        param($bot)
        @{ Messages = @($bot.State.Messages.Values | Sort-Object MessageId) }
    }
}

function Add-ClipTelegramUpdate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [long] $MessageId,
        [Parameter(Mandatory, ParameterSetName = 'Tap')] [string] $Data,
        [Parameter(Mandatory, ParameterSetName = 'Reply')] [string] $Text,
        [long] $SenderId,
        [long] $ChatId,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'

    $sandbox = Get-TgSandbox $Config $Now
    if (!$PSBoundParameters.ContainsKey('SenderId')) { $SenderId = $sandbox.Owner }
    if (!$PSBoundParameters.ContainsKey('ChatId')) { $ChatId = $sandbox.Owner }
    Invoke-TgLocked $sandbox {
        param($bot)
        $next = [long]$bot.State.Offset + 1
        $chat = @{ id = $ChatId; type = 'private' }
        $from = @{ id = $SenderId }
        $message = @{ message_id = $MessageId; chat = $chat }
        $update = @{ update_id = $next }
        if ($Data) {
            $update.callback_query = @{ id = "tap$next"; from = $from; message = $message; data = $Data }
        }
        else {
            $update.message = @{ from = $from; chat = $chat; reply_to_message = $message; text = $Text }
        }
        $bot.State.Offset = $next
        $bot.State.Deferred += $update
        Save-TgState $bot
        @{ UpdateId = $next }
    }
}

function Invoke-TgApi {
    param([IDictionary] $Context, [string] $Method, [IDictionary] $Body, [string] $UploadPath, [string] $Kind)
    if ($Context.Live) {
        return Invoke-ClipBotApi -Config $Context.Config -Method $Method -Body $Body -UploadPath $UploadPath
    }

    $responder = $Context.Options.Responder
    if ($null -ne $responder) {
        if ($responder -isnot [scriptblock]) { throw 'Provide a local responder as a script block.' }
        $response = & $responder $Method $Body $UploadPath
        if ($null -ne $response) { return $response }
    }

    if ($Method -eq 'answerCallbackQuery') { return @{ ok = $true; result = $true } }
    $senderRole = $Context.Role
    $messageKind = $Kind
    Invoke-TgLocked (Get-TgSandbox $Context.Config $Context.Now) {
        param($bot)
        if ($Method -eq 'getUpdates') {
            $bot.State.Deferred = @($bot.State.Deferred | Where-Object {
                $_.update_id -ge $Body.offset -and
                    (!$_.ReadAt -or ($bot.Now - [DateTimeOffset]$_.ReadAt).TotalDays -le 1)
            })
            $batch = @($bot.State.Deferred | Select-Object -First $Body.limit)
            foreach ($update in $batch) {
                if (!$update.ReadAt) { $update.ReadAt = $bot.At }
            }
            Save-TgState $bot
            return @{ ok = $true; result = $batch }
        }

        $id = $bot.State.Messages.Count + 1
        $result = @{ message_id = $id; chat = @{ id = $Body.chat_id } }
        $text = $Body.text
        if ($Method -eq 'sendVideo') {
            $text = $Body.caption
            $fileId = if ($UploadPath) { "video_$id" } else { $Body.video }
            $result.video = @{ file_id = $fileId }
        }
        $buttons = foreach ($row in $Body.reply_markup.inline_keyboard) {
            foreach ($button in $row) { @{ Text = $button.text; Data = $button.callback_data } }
        }
        $bot.State.Messages["$id"] = @{
            MessageId = $id
            Role = $senderRole
            Kind = $messageKind
            ChatId = $Body.chat_id
            Text = $text
            FileId = $result.video.file_id
            Upload = [bool]$UploadPath
            Buttons = @($buttons)
        }
        Save-TgState $bot
        @{ ok = $true; result = $result }
    }
}
