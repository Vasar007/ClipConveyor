#requires -Version 7.4
. (Join-Path $PSScriptRoot 'Samples.ps1')

$root = [IO.Directory]::CreateTempSubdirectory('clip-post-')
try {
    $config = Get-TestConfig $root.FullName
    $options = $config.Telegram
    $options.StockClips = 1
    $options.StockBytes = 128
    $options.TimeZone = 'America/New_York'
    $options.PostsPerDay = 2
    $options.GameTags['Relay Test'] = @{ Full = 'Relay'; Short = 'RT'; Tags = @('team') }
    $options.CommonTags = @('all')
    $options.MaxTags = 6
    $call = @{ Config = $config; Now = [DateTimeOffset]'2031-02-01T11:00:00Z' }

    $old = Initialize-TestRaw $config old -Backlog
    $first = Submit-TestReview $call $old
    if ($first.Status -ne 'Queued' -or !$first.Stocked) { throw 'The first approval did not reach the stock.' }
    $call.Now = $call.Now.AddMinutes(1)
    $new = Initialize-TestRaw $config new
    $second = Submit-TestReview $call $new
    $call.Now = $call.Now.AddMinutes(1)
    $last = Initialize-TestRaw $config last
    $third = Submit-TestReview $call $last
    $state = Sync-ClipTelegram @call
    if (!$state.StockFull -or $second.Stocked -or $third.Stocked -or
        ($state.Queue.Id -join ',') -cne 'cnew,clast,cold') {
        throw 'A full stock blocked approvals, changed the order or took another file.'
    }
    if (Get-TestMessage $config Post) { throw 'The service posted between slots.' }
    $cached = @(Get-TestMessage $config Review)[0]
    Add-TestTap $config $cached Caption
    $null = Invoke-ClipTelegramService @call
    $prompt = Get-TestMessage $config Caption
    if (!$prompt) { throw 'The queued clip lost its Caption button.' }
    $null = Add-ClipTelegramUpdate @call -MessageId $prompt.MessageId -Text 'New finish'
    $null = Add-ClipTelegramUpdate @call -MessageId $cached.MessageId -Text 'Great #speed'
    $review = @(Get-TestMessage $config Review)[1]
    $null = Add-ClipTelegramUpdate @call -MessageId $review.MessageId -Text 'Keep this #finish'
    $call.Now = [DateTimeOffset]'2031-02-01T13:00:00Z'
    $firstSlot = Invoke-ClipTelegramService @call
    $repeat = Invoke-ClipTelegramService @call
    $messages = @(Get-TestMessage $config Post)
    if ($firstSlot.Posted.Id -ne 'cnew' -or $repeat.Posted -or $messages.Count -ne 1 -or
        $messages[0].Upload -or $messages[0].FileId -cne $review.FileId -or
        $messages[0].Role -cne 'Service' -or $messages[0].ChatId -ne -1 -or
        $messages[0].Text -cne ("#Relay #RT #all #team #race #finish" + [char]10 + 'Round new')) {
        throw 'The first local slot must reuse the review with fresh tags exactly once.'
    }
    $retry = Add-ClipPost @call -Raw $new -Candidate $new.Candidates[0]
    if ($retry.Status -ne 'Posted' -or $retry.Stocked) { throw 'A repeated approval resurrected the post.' }

    $options.Responder = {
        param($method, $body, $path)
        if ($method -eq 'sendVideo' -and !$path -and $body.chat_id -lt 0) {
            @{ ok = $false; error_code = 400; InvalidFileId = $true }
        }
    }
    $call.Now = [DateTimeOffset]'2031-02-01T21:00:00Z'
    $work = $config.Setup.Paths.Work
    $config.Setup.Paths.Work = $null
    $offline = Invoke-ClipTelegramService @call
    $config.Setup.Paths.Work = $work
    $messages = @(Get-TestMessage $config Post)
    $stock = Join-Path $options.ServiceWork 'Telegram/Sandbox/Service/Stock'
    if ($offline.Posted.Id -ne 'cold' -or $messages.Count -ne 2 -or !$messages[-1].Upload -or
        $messages[-1].Text -cne ("#Relay #RT #all #team #race #speed" + [char]10 + 'New finish') -or
        @(Get-TestMessage $config Missing).Count -ne 1 -or @(Get-ChildItem -LiteralPath $stock).Count) {
        throw 'The service must report a missing file, upload the next clip and clear its cache.'
    }
    if (![IO.File]::Exists($old.Candidates[0].SharePath)) { throw 'The service touched the PC video.' }
    $options.StockBytes = 9
    $tooBig = Add-ClipPost @call -Raw $last -Candidate $last.Candidates[0]
    if ($tooBig.Stocked -or !(Sync-ClipTelegram @call).StockFull) { throw 'The byte cap let a large file through.' }
    $options.StockBytes = 10
    $refill = Add-ClipPost @call -Raw $last -Candidate $last.Candidates[0]
    if (!$refill.Stocked -or @(Get-ChildItem -LiteralPath $stock).Count -ne 1) {
        throw 'A queued file did not fill the available space.'
    }

    $options.Slots += '20:00'
    $call.Now = [DateTimeOffset]'2031-02-02T01:00:00Z'
    if ((Invoke-ClipTelegramService @call).Posted) { throw 'The daily cap reset at UTC midnight.' }
    $call.Now = [DateTimeOffset]'2031-02-02T05:00:00Z'
    if ((Invoke-ClipTelegramService @call).Posted.Id -cne 'clast') { throw 'The daily cap did not reset locally.' }
    $snapshot = Sync-ClipTelegram @call
    if ($snapshot.Queue.Count -or $snapshot.StockFull -or @(Get-TestMessage $config Post).Count -ne 3) {
        throw 'The queue retained a posted item.'
    }

    $options.Remove('Responder')
    $call.Now = $call.Now.AddHours(1)
    foreach ($id in 'four','five') {
        $raw = Initialize-TestRaw $config $id
        $null = Submit-TestReview $call $raw
        $call.Now = $call.Now.AddMinutes(1)
    }
    $call.Now = $call.Now.AddDays(8)
    $null = Invoke-ClipTelegramService @call
    $null = Invoke-ClipTelegramService @call
    if (@(Get-TestMessage $config Post).Count -ne 4 -or @(Get-TestMessage $config Report).Count -ne 1) {
        throw 'The service replayed missed slots or duplicated the weekly report.'
    }

    $options.Slots = @('02:30')
    $call.Now = [DateTimeOffset]'2031-03-09T06:00:00Z'
    $null = Invoke-ClipTelegramService @call
    $null = Submit-TestReview $call (Initialize-TestRaw $config spring)
    $call.Now = [DateTimeOffset]'2031-03-09T07:01:00Z'
    if ((Invoke-ClipTelegramService @call).Posted) { throw 'A skipped clock hour created a slot.' }
    $options.Slots = @('01:30')
    $options.PostsPerDay = 4
    $call.Now = [DateTimeOffset]'2031-11-02T04:05:00Z'
    $null = Invoke-ClipTelegramService @call
    foreach ($id in 'autumn','winter') {
        $null = Submit-TestReview $call (Initialize-TestRaw $config $id)
    }
    $call.Now = [DateTimeOffset]'2031-11-02T05:30:00Z'
    if (!(Invoke-ClipTelegramService @call).Posted) { throw 'The first local slot was lost.' }
    $call.Now = $call.Now.AddHours(1)
    if ((Invoke-ClipTelegramService @call).Posted) { throw 'A repeated clock hour reused the same slot.' }
    $config = Get-TestConfig (Join-Path $root 'NoMidnight')
    $config.Telegram.Slots = @('08:00','16:00')
    $config.Telegram.PostsPerDay = 1
    $call = @{ Config = $config; Now = [DateTimeOffset]'2031-02-01T07:00:00Z' }
    foreach ($id in 'a','b','c') {
        $null = Submit-TestReview $call (Initialize-TestRaw $config $id)
        $call.Now = $call.Now.AddMinutes(1)
    }
    $call.Now = [DateTimeOffset]'2031-02-01T08:00:00Z'
    foreach ($id in 'ca','cb') {
        if ((Invoke-ClipTelegramService @call).Posted.Id -cne $id) { throw 'Missed the morning slot.' }
        $call.Now = $call.Now.AddHours(8)
        if ((Invoke-ClipTelegramService @call).Posted) { throw 'The daily cap allowed a second post.' }
        $call.Now = $call.Now.AddHours(8)
        if ((Invoke-ClipTelegramService @call).Posted) { throw 'The blocked slot moved to midnight.' }
        $call.Now = $call.Now.AddHours(8)
    }
    $last = @(Get-TestMessage $config Review)[-1]
    Add-TestTap $config $last Caption
    if ((Invoke-ClipTelegramService @call).Posted) { throw 'Posting ignored an open caption prompt.' }
    $caption = Get-TestMessage $config Caption
    $null = Add-ClipTelegramUpdate @call -MessageId $caption.MessageId -Text 'Final edit'
    $call.Now = $call.Now.AddMinutes(1)
    if ((Invoke-ClipTelegramService @call).Posted.Id -cne 'cc' -or
        !(Get-TestMessage $config Post | Where-Object Text -Match 'Final edit')) {
        throw 'A pending edit missed the free slot or posted the old draft.'
    }
    'Posting, stock and time zone tests passed.'
}
finally {
    if ($root.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
        Remove-Item -LiteralPath $root.FullName -Recurse -Force
    }
}
