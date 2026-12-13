using namespace System.Collections

function Send-TgPrompt {
    param([IDictionary] $Service)
    foreach ($card in $Service.State.Messages.Values) {
        if ($card.Kind -notin 'Caption','Reason' -or $card.Status -ne 'Ready') { continue }
        $raw = Get-TgRaw $Service $card.RawId
        $clip = Get-TgCandidate $raw $card.Id
        if ($clip.Decision -eq 'Expired') { continue }
        if ($card.Kind -eq 'Caption') {
            if (!(Test-TgCaptionOpen $Service $clip)) { continue }
            $text = "Reply here with the replacement caption for $($clip.Id)."
        }
        else { $text = "Why did you drop $($clip.Id)? Reply here to save the reason." }
        Send-TgMessage $Service $card $text
    }
    foreach ($raw in $Service.State.Raws.Values) {
        if ($raw.RawDecision -or $raw.Expired) { continue }
        $open = @($raw.Candidates | Where-Object Decision -eq Pending)
        if (!$raw.Prompt -and ($open.Count -or !$raw.Candidates.Count)) { continue }
        $prompt = Get-TgMessage $Service Raw $raw.Id
        if ($prompt.Status -ne 'Ready') { continue }
        $prompt.RawId = $raw.Id
        $prompt.Game = $raw.Game
        $prompt.Actions = @(Get-TgAction Raw $Service.Config)
        $times = foreach ($clip in $raw.Candidates) { "$($clip.Start)-$($clip.End) s" }
        $text = "Recording $($raw.Name). $($times -join ', ')"
        if ($open.Count) { $text += ' A choice drops all pending clips from this recording.' }
        Send-TgMessage $Service $prompt $text
    }
}

function Send-TgBatch {
    param([IDictionary] $Service, [string] $Day)
    $state = $Service.State
    if ($state.BatchDay -ne $Day) {
        $items = @($state.Messages.Values | Where-Object {
            $_.Kind -eq 'Long' -and $_.Status -eq 'Sent' -and $_.Decision -eq 'Pending'
        } | Sort-Object SentAt, Key)
        if (!$items.Count) { return }
        $state.BatchDay = $Day
        $state.Batch = @()
        $page = 0
        foreach ($item in $items) {
            $line = "$($item.Game) ($($item.Id)), $($item.Duration) s, $($item.Size) bytes, $($item.CostUsd) USD."
            $line = [Environment]::NewLine + $line
            if (!$page -or $card.Text.Length + $line.Length -gt 4096) {
                $page++
                $card = Get-TgMessage $Service Batch "$Day/$page"
                $card.Text = 'Process all pending recordings on this list?'
                $card.Members = @()
                $state.Batch += $card.Key
            }
            $card.Text += $line
            $card.Members += $item.Key
        }
        Save-TgState $Service
    }
    foreach ($key in $state.Batch) {
        $card = $state.Messages[$key]
        if ($card.Status -eq 'Ready') { Send-TgMessage $Service $card $card.Text }
    }
}

function Send-TgReminder {
    param([IDictionary] $Service)
    $count = 0
    $notice = $null
    $due = foreach ($raw in $Service.State.Raws.Values) {
        foreach ($clip in $raw.Candidates) {
            if ($clip.Decision -ne 'Pending' -or !$clip.SentAt) { continue }
            $count++
            if ($clip.Reminder) {
                $prior = $Service.State.Messages[$clip.Reminder]
                if ($prior.Status -ne 'Ready') { continue }
                if (!$notice -or $prior.RetryAt -gt $notice.RetryAt) { $notice = $prior }
                $clip
                continue
            }
            $age = ($Service.Now - [DateTimeOffset]$clip.SentAt).TotalDays
            if ($age -ge $Service.Options.ReminderDays) { $clip }
        }
    }
    if (!$due) { return }
    if (!$notice) {
        $subject = Get-TgKey (($due.Key | Sort-Object) -join '/')
        $notice = Get-TgMessage $Service Reminder $subject
    }
    foreach ($clip in $due) { $clip.Reminder = $notice.Key }
    Save-TgState $Service
    Send-TgMessage $Service $notice "Clips waiting for a decision: $count."
}

function Send-TgReport {
    param([IDictionary] $Service)
    $state = $Service.State
    if (!$state.ReportAt) {
        $state.ReportAt = $Service.At
        Save-TgState $Service
    }
    elseif (($Service.Now - [DateTimeOffset]$state.ReportAt).TotalDays -ge 7) {
        $card = Get-TgMessage $Service Report $state.ReportAt
        $count = @(Get-TgQueue $Service).Count
        if ($card.Status -eq 'Ready') { Send-TgMessage $Service $card "Approved clips in the queue: $count." }
        if ($card.Status -eq 'Sent') {
            $state.ReportAt = $card.SentAt
            Save-TgState $Service
        }
    }
}
