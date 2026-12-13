#requires -Version 7.4
param([string] $Probe, [ValidatePattern('^clip-retry-[a-zA-Z0-9._-]+$')] [string] $Folder)
. (Join-Path $PSScriptRoot 'Samples.ps1')

function Assert-Refusal {
    param([string] $Case, [string] $Expected)
    $result = & pwsh -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -Probe $Case -Folder $root.Name 2>&1
    if (!$LASTEXITCODE -or ($result -join ' ') -notmatch [regex]::Escape($Expected)) {
        throw "The $Case probe did not fail as expected."
    }
}

$start = [DateTimeOffset]'2031-02-01T07:00:00Z'
if ($Probe) {
    $area = Join-Path ([IO.Path]::GetTempPath()) $Folder
    if ($Probe -eq 'UnknownEdit') { $area = Join-Path $area 'Edit' }
    $config = Get-TestConfig $area
    $call = @{ Config = $config; Now = $start }
    switch ($Probe) {
        Limit {
            $config.Telegram.Responder = {
                @{ ok = $false; error_code = 429; parameters = @{ retry_after = 20 } }
            }
            Request-ClipFolder @call -Folder 'Board'
        }
        Early {
            $call.Now = $start.AddSeconds(19)
            Request-ClipFolder @call -Folder 'Board'
        }
        Timeout {
            $config.Telegram.Responder = { throw 'Simulated lost reply.' }
            Request-ClipFolder @call -Folder 'Sim'
        }
        Repeat { Request-ClipFolder @call -Folder 'Sim' }
        Collision {
            $raw = Initialize-TestRaw $config unknown
            $raw.Candidates[0].Decision = 'Post'
            Add-ClipPost @call -Raw $raw -Candidate $raw.Candidates[0]
        }
        LostReview {
            $raw = Initialize-TestRaw $config unknown
            $config.Telegram.Responder = { throw 'Simulated lost video receipt.' }
            Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[0]
        }
        InvalidName { Request-ClipFolder @call -Folder '../unsafe' }
        { $_ -in 'UnknownPost','UnknownEdit' } {
            $config.Telegram.Responder = {
                param($method, $body)
                if ($method -eq 'sendVideo' -and $body.chat_id -lt 0) { throw 'Simulated lost reply.' }
            }
            $call.Now = $start.AddHours(1)
            Invoke-ClipTelegramService @call
        }
        BadShare {
            $raw = Initialize-TestRaw $config out
            $raw.Candidates[0].SharePath = $raw.Candidates[0].TrimPath
            Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[0]
        }
        Forged {
            $raw = Initialize-TestRaw $config denied
            $raw.Candidates[0].Decision = 'Post'
            Add-ClipPost @call -Raw $raw -Candidate $raw.Candidates[0]
        }
        Changed {
            $raw = Initialize-TestRaw $config altered
            $raw.Candidates[0].Decision = 'Post'
            [IO.File]::WriteAllText($raw.Candidates[0].SharePath, 'SHARE-altered')
            Add-ClipPost @call -Raw $raw -Candidate $raw.Candidates[0]
        }
    }
    return
}

$root = [IO.Directory]::CreateTempSubdirectory('clip-retry-')
try {
    $config = Get-TestConfig $root.FullName
    $call = @{ Config = $config; Now = $start }
    Assert-Refusal InvalidName 'safe folder name'
    Assert-Refusal BadShare 'configured folder'
    Assert-Refusal Limit 'HTTP 429'
    Assert-Refusal Early 'Retry later'
    if ((Get-ClipTelegramSandbox @call).Messages.Count) { throw 'A rejected send ran too soon.' }
    $call.Now = $start.AddSeconds(20)
    $null = Request-ClipFolder @call -Folder 'Board'
    Assert-Refusal Timeout 'Simulated lost reply'
    Assert-Refusal Repeat 'unknown Telegram send'
    $pending = (Get-ClipTelegramPending @call -Role PC).Pending
    if ($pending.Count -ne 1 -or $pending[0].Kind -ne 'Folder') { throw 'A PC send lost its hold.' }
    $null = Resolve-ClipTelegramSend @call -Role PC -Key $pending[0].Key -Outcome NotSent
    $null = Request-ClipFolder @call -Folder 'Sim'
    if (@(Get-TestMessage $config Folder).Count -ne 2) { throw 'The operator could not retry a missed send.' }

    $denied = Initialize-TestRaw $config denied
    $null = Send-ClipReview @call -Raw $denied -Candidate $denied.Candidates[0]
    Assert-Refusal Forged 'needs a Post tap'
    $altered = Initialize-TestRaw $config altered
    $null = Send-ClipReview @call -Raw $altered -Candidate $altered.Candidates[0]
    Add-TestTap $config @(Get-TestMessage $config Review)[-1] Post
    $null = Invoke-ClipTelegramService @call
    Assert-Refusal Changed 'differs from the review'
    $raw = Initialize-TestRaw $config altered
    $raw.Candidates[0].Decision = 'Post'
    $item = Add-ClipPost @call -Raw $raw -Candidate $raw.Candidates[0]
    if (!$item.Stocked) { throw 'Could not refill a rejected upload.' }

    Assert-Refusal UnknownPost 'Simulated lost reply'
    $call.Now = $start.AddHours(1)
    Add-TestTap $config @(Get-TestMessage $config Review)[-1] Caption
    $null = Invoke-ClipTelegramService @call
    $call.Now = $start.AddHours(9)
    $null = Invoke-ClipTelegramService @call
    $pending = (Get-ClipTelegramPending @call -Role Service).Pending
    if ($pending.Count -ne 1 -or $pending[0].Kind -ne 'Post' -or (Get-TestMessage $config Post)) {
        throw 'A lost response led to another post.'
    }
    $null = Resolve-ClipTelegramSend @call -Role Service -Key $pending[0].Key -Outcome Sent -MessageId 9
    $null = Invoke-ClipTelegramService @call
    if ((Get-TestMessage $config Caption) -or (Get-TestMessage $config Post)) {
        throw 'A completed post reopened an edit or repeated the delivery.'
    }
    $receipt = Add-ClipPost @call -Raw $raw -Candidate $raw.Candidates[0]
    if ($receipt.Status -ne 'Posted' -or $receipt.Stocked -or (Get-ClipTelegramPending @call -Role Service).Pending.Count) {
        throw 'A reconciled send did not free its slot in the stock.'
    }
    foreach ($reason in 'Disk','OverBudget','ArchiveUnavailable','Failed') {
        $null = Send-ClipFailure @call -RunId "run-$reason" -Role PC -Reason $reason
        $null = Send-ClipFailure @call -RunId "run-$reason" -Role PC -Reason $reason
    }
    $failures = @(Get-TestMessage $config Failure)
    if ($failures.Count -ne 4 -or @($failures.Text | Sort-Object -Unique).Count -ne 4 -or
        ($failures.Text -join '') -match 'run-') { throw 'A failure notice repeated or leaked its run ID.' }
    Assert-Refusal LostReview 'Simulated lost video receipt'
    $lost = (Get-ClipTelegramPending @call -Role PC).Pending[0]
    $tap = @{
        id = 'reply'
        from = @{ id = 1L }
        data = "$($lost.Key).Post"
        message = @{
            message_id = 123L
            chat = @{ id = 1L; type = 'private' }
            video = @{ file_id = 'accepted' }
        }
    }
    $config.Telegram.Responder = {
        param($method)
        if ($method -eq 'getUpdates') {
            @{ ok = $true; result = @(@{ update_id = 200L; callback_query = $tap }) }
        }
    }.GetNewClosure()
    $null = Invoke-ClipTelegramService @call
    $unbound = (Get-ClipTelegramPending @call -Role Service).Unbound
    if ($unbound.Count -ne 1) { throw 'The service did not retain the unbound tap.' }
    $hint = $unbound[0]
    $held = (Sync-ClipTelegram @call).Raws | Where-Object Id -CEQ unknown
    if ($hint.Key -cne $lost.Key -or $hint.MessageId -ne 123 -or $hint.FileId -cne 'accepted' -or
        $held.Candidates[0].Decision -ne 'Pending') { throw 'An unbound tap needs an operator decision.' }
    $null = Resolve-ClipTelegramSend @call -Role PC -Key $lost.Key -Outcome Sent -MessageId $hint.MessageId -FileId $hint.FileId
    $null = Sync-ClipTelegram @call
    $null = Invoke-ClipTelegramService @call
    $restored = (Sync-ClipTelegram @call).Raws | Where-Object Id -CEQ unknown
    if ($restored.Candidates[0].Decision -ne 'Post') { throw 'The service lost the reconciled review.' }
    $prior = Join-Path $config.Telegram.ServiceWork "Telegram/Sandbox/Service/Stock/$($lost.Key).mp4"
    [IO.File]::WriteAllText($prior, 'previous output')
    Assert-Refusal Collision 'already occupies the stock path'
    $call.Now = $call.Now.AddDays(1)
    $null = Invoke-ClipTelegramService @call
    if ([IO.File]::ReadAllText($prior) -cne 'previous output') {
        throw 'A prior file was overwritten or deleted.'
    }
    $config = Get-TestConfig (Join-Path $root 'Edit')
    $call = @{ Config = $config; Now = $start }
    $null = Submit-TestReview $call (Initialize-TestRaw $config edit)
    Assert-Refusal UnknownEdit 'Simulated lost reply'
    $call.Now = $start.AddMinutes(61)
    Add-TestTap $config (Get-TestMessage $config Review) Caption
    $null = Invoke-ClipTelegramService @call
    $post = (Get-ClipTelegramPending @call -Role Service).Pending[0]
    if (Get-TestMessage $config Caption) { throw 'A post with no receipt allowed an edit too soon.' }
    $null = Resolve-ClipTelegramSend @call -Role Service -Key $post.Key -Outcome NotSent
    $call.Now = $call.Now.AddMinutes(1)
    $null = Invoke-ClipTelegramService @call
    $prompts = @(Get-TestMessage $config Caption)
    if ($prompts.Count -ne 1 -or (Get-TestMessage $config Post)) {
        throw 'A held caption tap did not survive reconciliation.'
    }
    $null = Add-ClipTelegramUpdate @call -MessageId $prompts[0].MessageId -Text 'Corrected draft'
    $null = Invoke-ClipTelegramService @call
    $null = Invoke-ClipTelegramService @call
    $posts = @(Get-TestMessage $config Post)
    if ($posts.Count -ne 1 -or $posts[0].Text -notmatch 'Corrected draft') {
        throw 'The post did not use the recovered caption exactly once.'
    }
    'Send recovery and rejection tests passed.'
}
finally {
    if ($root.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
        Remove-Item -LiteralPath $root.FullName -Recurse -Force
    }
}
