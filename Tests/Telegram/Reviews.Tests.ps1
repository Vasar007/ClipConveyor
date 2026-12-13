#requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$source = Join-Path $PSScriptRoot '../../Sources/Telegram'
Import-Module (Join-Path $source 'Telegram.psm1')
$options = Get-Content -Raw -LiteralPath (Join-Path $source 'Defaults.json') | ConvertFrom-Json -AsHashtable
if ($options.Mode -cne 'Sandbox') { throw 'These tests require the sandbox.' }

function Get-Question {
    param([string] $Kind, [int] $Count = 1)
    $messages = @((Get-ClipTelegramSandbox @call).Messages | Where-Object Kind -CEQ $Kind)
    if ($messages.Count -ne $Count) { throw "Expected $Count $Kind messages. Got $($messages.Count)." }
    if ($Count) { return $messages[-1] }
}

function Get-ButtonData {
    param($Message, [string] $Label)
    $buttons = @($Message.Buttons | Where-Object Text -CEQ $Label)
    if ($buttons.Count -ne 1 -or !$buttons[0].Data) { throw "Expected one $Label button." }
    return $buttons[0].Data
}

function Add-Tap {
    param($Message, [string] $Label)
    $data = Get-ButtonData $Message $Label
    $null = Add-ClipTelegramUpdate @call -MessageId $Message.MessageId -Data $data
}

function Add-Reply {
    param($Message, [string] $Text)
    $null = Add-ClipTelegramUpdate @call -MessageId $Message.MessageId -Text $Text
}

function Get-ReviewData {
    param([string] $Id)
    $clips = foreach ($number in 1, 2) {
        @{
            Id = "$Id$number"
            Game = 'Relay'
            SharePath = Join-Path $paths.Work "Media/$Id$number.mp4"
            Start = $number * 10
            End = $number * 10 + 5
            Caption = "Round $number"
            Tags = @('Race')
        }
    }
    return @{ Id = $Id; Game = 'Relay'; Path = Join-Path $paths.Library "$Id.mp4"; Candidates = $clips }
}

$root = [IO.Directory]::CreateTempSubdirectory('clip-reviews-')
try {
    $paths = @{ Work = Join-Path $root 'Work'; Library = Join-Path $root 'Library' }
    $null = New-Item -ItemType Directory -Path (Join-Path $paths.Work 'Media'), $paths.Library
    $options.ServiceWork = Join-Path $root 'Service'
    $options.OwnerId = 42
    $config = @{ Setup = @{ Paths = $paths }; Telegram = $options; Recordings = @{ RemovalEnabled = $true } }
    $call = @{ Config = $config; Now = [DateTimeOffset]'2030-01-02T12:00:00Z' }

    $pending = Request-ClipFolder @call -Folder 'RaceDemo'
    if ($pending.Decision -cne 'Pending') { throw 'An unknown folder needs approval.' }
    $take = Get-Question Folder
    if (!$take.Text.Contains('RaceDemo?')) { throw 'The Take question does not identify the folder.' }
    Add-Reply $take 'Relay'
    $null = Invoke-ClipTelegramService @call
    if ((Request-ClipFolder @call -Folder 'RaceDemo').Decision -cne 'Pending') {
        throw 'A library name alone allowed the folder.'
    }
    $null = Request-ClipFolder @call -Folder 'Desktop'
    $skip = Get-Question Folder 2
    Add-Tap $take Take
    Add-Tap $skip Skip
    $null = Invoke-ClipTelegramService @call
    Add-Tap $take Skip
    Add-Tap $skip Take
    $null = Invoke-ClipTelegramService @call
    $accepted = Request-ClipFolder @call -Folder 'RaceDemo'
    $ignored = Request-ClipFolder @call -Folder 'Desktop'
    if ($accepted.Decision -cne 'Take' -or $accepted.Game -cne 'Relay' -or $ignored.Decision -cne 'Skip') {
        throw 'A folder lost its name or decision after a second tap.'
    }
    $null = Get-Question Folder 2

    $record = @{ Id = 'short'; Duration = 330; Game = 'Relay'; Size = 65432 }
    if ((Request-ClipProcess @call -Raw $record -CostUsd 0.12).Decision -cne 'Process') {
        throw 'A recording at the limit needs no approval.'
    }
    Get-Question Long 0
    $record.Duration = 331
    foreach ($id in 'one', 'two', 'three', 'four') {
        $record.Id = $id
        $record.Game = "Relay $id"
        $result = Request-ClipProcess @call -Raw $record -CostUsd 0.12
        if ($result.Decision -cne 'Pending') { throw 'A long recording needs approval.' }
    }
    $long = @((Get-ClipTelegramSandbox @call).Messages | Where-Object Kind -CEQ Long)
    if ($long.Count -ne 4 -or !$long[0].Text.Contains('Relay one?') -or $long[0].Text -notmatch '331' -or
        $long[0].Text -notmatch '65432' -or $long[0].Text -notmatch '0\.12 USD') {
        throw 'Each long recording needs one question with the game, length, size and cost.'
    }
    Add-Tap $long[0] Process
    Add-Tap $long[1] Skip
    $null = Invoke-ClipTelegramService @call
    $rows = (Sync-ClipTelegram @call).Long
    if (($rows | Where-Object Id -CEQ one).Decision -cne 'Process' -or
        ($rows | Where-Object Id -CEQ two).Decision -cne 'Skip') { throw 'The service lost an individual decision.' }
    $batch = Get-Question Batch
    if ($batch.Text -notmatch 'Relay three' -or $batch.Text -notmatch 'Relay four' -or
        $batch.Text -match 'Relay (one|two)') { throw 'The daily list must show only the pending recordings.' }
    $record.Id = 'later'
    $record.Game = 'Relay later'
    $null = Request-ClipProcess @call -Raw $record -CostUsd 0.12
    Add-Tap $batch 'Process all'
    $null = Invoke-ClipTelegramService @call
    $null = Get-Question Batch
    $rows = (Sync-ClipTelegram @call).Long
    foreach ($id in 'one', 'two', 'three', 'four', 'later') {
        $expected = switch ($id) { two { 'Skip' } later { 'Pending' } default { 'Process' } }
        $row = $rows | Where-Object Id -CEQ $id
        if ($row.Decision -cne $expected) { throw "Expected $expected for recording $id." }
    }
    $call.Now = $call.Now.AddDays(1)
    $null = Invoke-ClipTelegramService @call
    $next = Get-Question Batch 2
    if ($next.Text -notmatch 'Relay later' -or $next.Text -match 'Relay (three|four)') {
        throw 'The next daily list must include only the new recording.'
    }

    $raw = Get-ReviewData 'main'
    $early = Get-ReviewData 'early'
    foreach ($clip in $raw.Candidates + $early.Candidates) {
        [IO.File]::WriteAllText($clip.SharePath, $clip.Id)
    }
    $first = Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[0]
    $again = Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[0]
    $review = Get-Question Review
    if ($first.Status -cne 'Sent' -or $review.Role -cne 'PC' -or $review.Text -cnotmatch 'Round 1' -or
        !$first.FileId -or $first.FileId -cne $again.FileId -or $first.MessageId -ne $review.MessageId -or
        $first.MessageId -ne $again.MessageId) { throw 'The review did not reuse its video receipt.' }
    $null = Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[1]
    $other = Get-Question Review 2
    $post = Get-ButtonData $review Post
    $null = Add-ClipTelegramUpdate @call -MessageId $review.MessageId -Data $post -SenderId 43
    $null = Add-ClipTelegramUpdate @call -MessageId $review.MessageId -Data $post -ChatId 43
    $null = Add-ClipTelegramUpdate @call -MessageId $other.MessageId -Data $post
    $null = Add-ClipTelegramUpdate @call -MessageId $review.MessageId -Data "$post.extra"
    $null = Invoke-ClipTelegramService @call
    $clips = (Sync-ClipTelegram @call).Raws[0].Candidates
    if (($clips.Decision -join ',') -cne 'Pending,Pending') { throw 'The service accepted an invalid tap.' }

    Add-Tap $review Caption
    $null = Invoke-ClipTelegramService @call
    $prompt = Get-Question Caption
    Add-Reply $review 'Close race #Finish'
    $null = Invoke-ClipTelegramService @call
    $clip = (Sync-ClipTelegram @call).Raws[0].Candidates | Where-Object Id -CEQ main1
    if ($clip.Caption -cne 'Round 1' -or ($clip.Comments -join ',') -cne 'Close race' -or
        ($clip.OwnerTags -join ',') -cne 'Finish') { throw 'The comment changed the draft or lost its tag.' }

    Add-Reply $prompt 'Last lap'
    Add-Tap $review Post
    Add-Reply $review 'Great pass #Sprint'
    $work = $paths.Work
    $paths.Work = $null
    $null = Invoke-ClipTelegramService @call
    $paths.Work = $work
    Get-Question Raw 0
    $clip = (Sync-ClipTelegram @call).Raws[0].Candidates | Where-Object Id -CEQ main1
    if ($clip.Decision -cne 'Post' -or $clip.Actor -cne 'Owner' -or $clip.Caption -cne 'Last lap' -or
        ($clip.Comments -join ',') -cne 'Close race,Great pass' -or ($clip.OwnerTags -join ',') -cne 'Finish,Sprint') {
        throw 'The service lost the approval, caption or comments while the PC was offline.'
    }

    Add-Tap $other Drop
    $null = Invoke-ClipTelegramService @call
    $reason = Get-Question Reason
    if (!$reason.Text.Contains('main2?')) { throw 'The reason prompt does not identify the clip.' }
    Add-Reply $reason 'Too slow'
    $question = Get-Question Raw
    if ($question.Text -notmatch 'main\.mp4' -or $question.Text -notmatch '10-15 s' -or
        $question.Text -notmatch '20-25 s') { throw 'The recording prompt lost the name or a time range.' }
    $null = Get-ButtonData $question 'Remove raw'
    $null = Get-ButtonData $question 'Archive raw'
    Add-Tap $question 'Keep raw'
    $null = Invoke-ClipTelegramService @call
    $saved = (Sync-ClipTelegram @call).Raws[0]
    $dropped = $saved.Candidates | Where-Object Id -CEQ main2
    if ($saved.RawDecision -cne 'Keep' -or $dropped.Decision -cne 'Drop' -or
        $dropped.Actor -cne 'Owner' -or $dropped.DropReason -cne 'Too slow') {
        throw 'The last review lost its Drop reason or the decision to keep the recording.'
    }

    $config.Recordings.RemovalEnabled = $false
    $null = Send-ClipReview @call -Raw $early -Candidate $early.Candidates[0]
    $open = Get-Question Review 3
    Add-Reply $open '/raw'
    $null = Invoke-ClipTelegramService @call
    $question = Get-Question Raw 2
    if ($question.Buttons.Text -contains 'Remove raw') { throw 'The service offered removal with removal off.' }
    Add-Tap $question 'Archive raw'
    $null = Invoke-ClipTelegramService @call
    Add-Tap $open Post
    $null = Invoke-ClipTelegramService @call
    $saved = (Sync-ClipTelegram @call).Raws | Where-Object Id -CEQ early
    if ($saved.RawDecision -cne 'Archive' -or ($saved.Candidates.Decision -join ',') -cne 'Drop,Drop' -or
        ($saved.Candidates.DropReason -join ',') -cne 'raw decision,raw decision') {
        throw 'The early decision must close both the sent and unsent candidates.'
    }
    $call.Now = $call.Now.AddDays(1)
    $options.ServiceWork = Join-Path $root 'Pages'
    $paths.Work = Join-Path $root 'BatchPC'
    $ids = foreach ($number in 1..21) {
        $id = "$number".PadLeft(64, 'x')
        $record = @{ Id = $id; Game = 'R' * 91; Duration = 334; Size = 12345678 }
        $null = Request-ClipProcess @call -Raw $record -CostUsd 0.1
        $id
    }
    $null = Invoke-ClipTelegramService @call
    $pages = @((Get-ClipTelegramSandbox @call).Messages | Where-Object Kind -CEQ Batch)
    foreach ($page in $pages) {
        if ($page.Text.Length -gt 4096) { throw 'A daily approval page exceeded the Telegram limit.' }
    }
    foreach ($id in $ids) {
        if ([regex]::Matches(($pages.Text -join ' '), $id).Count -ne 1) {
            throw 'A long recording appeared twice or not at all.'
        }
    }
    'Review and approval tests passed.'
}
finally {
    if ($root.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
        Remove-Item -LiteralPath $root.FullName -Recurse -Force
    }
}
