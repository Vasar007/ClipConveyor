#requires -Version 7.4
param([string] $Probe, [ValidatePattern('\Aclip-integrity-[a-zA-Z0-9._-]+\z')] [string] $Folder)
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
    $config = Get-TestConfig (Join-Path ([IO.Path]::GetTempPath()) $Folder)
    $call = @{ Config = $config; Now = $start }
    if ($Probe -in 'Upload','Cleanup','Retry') {
        if ($Probe -eq 'Upload') {
            $config.Telegram.Responder = {
                param($method, $body, $path)
                if ($method -eq 'sendVideo' -and !$path -and $body.chat_id -lt 0) {
                    @{ ok = $false; error_code = 400; InvalidFileId = $true }
                }
            }
        }
        $call.Now = if ($Probe -eq 'Retry') { $start.AddHours(9) } else { $start.AddHours(1) }
        Invoke-ClipTelegramService @call
        return
    }
    if ($Probe -in 'WorkLink','StateLink','LockLink') {
        Get-ClipTelegramPending @call -Role PC
        return
    }
    if ($Probe -eq 'Lost') {
        $config.Telegram.Responder = { throw 'Simulated lost folder receipt.' }
        Request-ClipFolder @call -Folder Second
        return
    }
    if ($Probe -eq 'Duplicate') {
        $key = (Get-ClipTelegramPending @call -Role PC).Pending[0].Key
        $id = (Get-TestMessage $config Folder).MessageId
        $ErrorActionPreference = 'Continue'
        Resolve-ClipTelegramSend @call -Role PC -Key $key -Outcome Sent -MessageId $id -ErrorAction Ignore
        return
    }

    $raw = Initialize-TestRaw $config sample
    $clip = $raw.Candidates[0]
    if ($Probe -in 'MissingTrim','OutsideTrim','RawTrim') {
        $null = Send-ClipReview @call -Raw $raw -Candidate $clip
        Add-TestTap $config (Get-TestMessage $config Review) Post
        $null = Invoke-ClipTelegramService @call
        $clip.Decision = (Sync-ClipTelegram @call).Raws[0].Candidates[0].Decision
        switch ($Probe) {
            MissingTrim { $clip.TrimPath = Join-Path $config.Setup.Paths.Library 'absent.mp4' }
            OutsideTrim { $clip.TrimPath = $clip.SharePath }
            RawTrim {
                [IO.File]::WriteAllText($raw.Path, 'recording')
                $clip.TrimPath = $raw.Path
            }
        }
        Add-ClipPost @call -Raw $raw -Candidate $clip
        return
    }
    switch ($Probe) {
        ShareLink { $clip.SharePath = Join-Path $config.Setup.Paths.Work 'Media/link/video.mp4' }
        Oversize {
            $stream = [IO.File]::OpenWrite($clip.SharePath)
            try { $stream.SetLength(50000000) }
            finally { $stream.Dispose() }
        }
        ChangedBytes {
            $null = Send-ClipReview @call -Raw $raw -Candidate $clip
            [IO.File]::WriteAllText($clip.SharePath, 'SHARE-sample')
        }
        ChangedTimes {
            $null = Send-ClipReview @call -Raw $raw -Candidate $clip
            $clip.End++
        }
    }
    Send-ClipReview @call -Raw $raw -Candidate $clip
    return
}

function Assert-Stock {
    param($Call, [string] $Case)
    $raw = Initialize-TestRaw $Call.Config sample
    if (!(Submit-TestReview $Call $raw).Stocked) { throw 'The test clip did not reach the stock.' }
    $service = Join-Path $Call.Config.Telegram.ServiceWork 'Telegram/Sandbox/Service'
    $file = Join-Path $service 'state.json'
    $state = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
    $item = @($state.Queue.Values)[0]
    $files = @(Get-ChildItem -LiteralPath (Join-Path $service 'Stock') -File)
    if ($files.Count -ne 1 -or $files[0].Name -cne "$($item.Key).mp4") { throw 'Expected one cached clip.' }
    $path = $files[0].FullName
    if ($Case -in 'Writing','Missing') {
        # A crash can occur on either side of the final move.
        $item.Stocked = $false
        $item.Writing = $true
        [IO.File]::WriteAllText($file, (ConvertTo-Json $state -Depth 30 -Compress -WarningAction Stop))
        [IO.File]::SetLastWriteTimeUtc($path, $start.UtcDateTime)
        if ($Case -eq 'Missing') { [IO.File]::Delete($path) }
        $queue = (Sync-ClipTelegram @Call).Queue
        $saved = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
        if ($queue.Count -ne 1 -or $queue[0].Stocked -ne ($Case -eq 'Writing') -or $saved.Queue[$item.Key].Writing) {
            throw "The $Case probe did not recover the interrupted write."
        }
        $retry = Add-ClipPost @Call -Raw $raw -Candidate $raw.Candidates[0]
        if (!$retry.Stocked -or [IO.File]::ReadAllText($path) -cne 'share-sample' -or
            ($Case -eq 'Writing' -and [IO.File]::GetLastWriteTimeUtc($path) -ne $start.UtcDateTime)) {
            throw 'The retry lost or replaced the cached file.'
        }
        return
    }

    [IO.File]::WriteAllText($path, 'SHARE-sample')
    Assert-Refusal $Case 'cached video changed'
    $saved = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
    $post = $saved.Messages[$item.Publication]
    if ($Case -eq 'Upload') {
        if (!$post.InvalidFileId -or (Get-TestMessage $Call.Config Post)) {
            throw 'The service did not stop after the file ID failed.'
        }
    }
    else {
        Assert-Refusal Retry 'cached video changed'
        $messages = @(Get-TestMessage $Call.Config Post)
        $review = Get-TestMessage $Call.Config Review
        if ($post.Status -ne 'Sent' -or $messages.Count -ne 1 -or $messages[0].Upload -or
            $messages[0].MessageId -ne $post.MessageId -or $messages[0].FileId -cne $review.FileId) {
            throw 'The service lost or repeated the post after cleanup failed.'
        }
    }
    if ([IO.File]::ReadAllText($path) -cne 'SHARE-sample') { throw 'The service replaced the changed file.' }
}

function Assert-LinkGuard {
    param($Config, [string] $Case)
    $work = $Config.Setup.Paths.Work
    $outside = Join-Path $root.FullName 'Outside'
    $null = [IO.Directory]::CreateDirectory($outside)
    $target = Join-Path $outside 'video.mp4'
    $content = 'external'
    if ($Case -notin 'StateLink','LockLink') { [IO.File]::WriteAllText($target, $content) }
    $type = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    switch ($Case) {
        ShareLink {
            $null = New-Item -ItemType $type -Path (Join-Path $work 'Media/link') -Target $outside
            Assert-Refusal $Case 'video path contains a link'
            if (Get-TestMessage $Config Review) { throw 'A linked video reached the review.' }
        }
        WorkLink {
            $null = New-Item -ItemType $type -Path (Join-Path $work 'Telegram') -Target $outside
            Assert-Refusal $Case 'work folder contains a link'
        }
        LockLink {
            $area = Join-Path $work 'Telegram/Sandbox/PC'
            [void][IO.Directory]::CreateDirectory($area)
            [void][IO.File]::CreateSymbolicLink((Join-Path $area 'state.lock'), $target)
            Assert-Refusal $Case 'lock file is a link'
            if ([IO.Directory]::GetFileSystemEntries($outside).Count) { throw 'The lock created an outside file.' }
            return
        }
        StateLink {
            $null = Request-ClipFolder -Config $Config -Folder First
            $file = Join-Path $work 'Telegram/Sandbox/PC/state.json'
            $target = Join-Path $outside 'state.json'
            $content = [IO.File]::ReadAllText($file)
            [IO.File]::Move($file, $target)
            $null = New-Item -ItemType SymbolicLink -Path $file -Target $target
            Assert-Refusal $Case 'state file is a link'
        }
    }
    if ([IO.Directory]::GetFileSystemEntries($outside).Count -ne 1 -or [IO.File]::ReadAllText($target) -cne $content) {
        throw 'A link let the service change the outside folder.'
    }
}

$cases = 'Writing','Missing','Upload','Cleanup','ShareLink','WorkLink','MissingTrim','OutsideTrim',
    'RawTrim','Oversize','ChangedBytes','ChangedTimes','Duplicate'
if ($IsLinux) { $cases += 'StateLink','LockLink' }
foreach ($case in $cases) {
    $root = [IO.Directory]::CreateTempSubdirectory('clip-integrity-')
    try {
        $config = Get-TestConfig $root.FullName
        $call = @{ Config = $config; Now = $start }
        switch ($case) {
            { $_ -in 'Writing','Missing','Upload','Cleanup' } { Assert-Stock $call $case }
            { $_ -like '*Link' } { Assert-LinkGuard $config $case }
            { $_ -like '*Trim' } {
                $expected = if ($case -eq 'RawTrim') { 'its own trim' } else { 'configured folder' }
                Assert-Refusal $case $expected
                if ((Sync-ClipTelegram @call).Queue.Count) { throw 'An invalid trim entered the queue.' }
            }
            Oversize {
                Assert-Refusal $case 'smaller than 50 MB'
                if (Get-TestMessage $config Review) { throw 'The PC sent an oversized review.' }
            }
            ChangedBytes { Assert-Refusal $case 'review file changed' }
            ChangedTimes { Assert-Refusal $case 'review times changed' }
            Duplicate {
                $null = Request-ClipFolder @call -Folder First
                Assert-Refusal Lost 'Simulated lost folder receipt'
                Assert-Refusal Duplicate 'Message ID already in use'
                if ((Get-ClipTelegramPending @call -Role PC).Pending.Count -ne 1) {
                    throw 'A duplicate receipt cleared the unresolved send.'
                }
            }
        }
    }
    finally {
        if ($root.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
            Remove-Item -LiteralPath $root.FullName -Recurse -Force
        }
    }
}
'Stock recovery, link and review integrity tests passed.'
