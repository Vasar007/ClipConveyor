function Assert-TestSender {
    param($Config)

    if (!$Config.Test.CheckSender) { return }
    $module = (Get-Command Get-ClipBotToken -ErrorAction Stop).Module
    $expected = [IO.Path]::GetFullPath("$PSScriptRoot/../Setup/Setup.psm1")
    if ($module.Path -ne $expected) { throw 'The sender did not resolve its sibling module.' }
}

function Sync-ClipTelegram {
    param($Config)

    Assert-TestSender $Config
    $Config.Test.Calls.Add('Sync')
    if ($Config.Test.Crash -eq 'Sync') { throw 'Private transport error.' }
    return $Config.Test.Snapshot
}

function Request-ClipFolder {
    param($Config, $Folder)

    $Config.Test.Calls.Add("Ask $Folder")
    return @{ Decision = 'Pending'; Folder = $Folder }
}

function Request-ClipProcess {
    param($Config, $Raw, $CostUsd)

    if ($Raw.Duration -le $Config.Telegram.LongSeconds) { return @{ Decision = 'Process'; Id = $Raw.Id } }
    $Config.Test.Calls.Add("Long $CostUsd")
    return @{ Decision = 'Pending'; Id = $Raw.Id; MessageId = $Config.Test.Calls.Count }
}

function Send-ClipReview {
    param($Config, $Raw, $Candidate)

    if (!$Raw.CandidatesAt -or ![IO.File]::Exists($Candidate.SharePath)) { throw 'No review file.' }
    $Config.Test.Calls.Add("Review $($Candidate.Id)")
    if ($Config.Test.CloseSecond -and $Candidate.Id -eq $Raw.Candidates[1].Id) {
        $Config.Test.Snapshot.Raws = @(@{
            Id = $Raw.Id; RawDecision = 'Keep'
            Candidates = @($Raw.Candidates | ForEach-Object {
                @{ Id = $_.Id; Decision = 'Drop'; Actor = 'Owner'; DropReason = 'raw decision' }
            })
        })
        return @{ Status = 'Closed'; Id = $Candidate.Id; Decision = 'Drop' }
    }
    return @{ Status = 'Sent'; MessageId = $Config.Test.Calls.Count; FileId = "file-$($Candidate.Id)" }
}

function Add-ClipPost {
    param($Config, $Raw, $Candidate)

    $Config.Test.Calls.Add("Queue $($Candidate.Id)")
    if ($Candidate.Id -notin $Raw.Candidates.Id) { throw 'Wrong recording in the queue.' }
    if ($Config.Test.Crash -eq 'Queue') { throw 'Private queue error.' }
    return @{ Id = $Candidate.Id; Status = 'Queued'; Stocked = !$Config.Test.HoldStock }
}

function Close-ClipReview {
    param($Config, $Raw)

    $Config.Test.Calls.Add('Expire')
    if ($Config.Test.Conflict) { return @{ Status = 'Conflict' } }
    if ($Config.Test.ExpiryOverride) {
        return @{ Status = 'Expired'; Candidates = $Config.Test.ExpiryOverride }
    }
    return @{ Status = 'Expired'; Candidates = @($Raw.Candidates | ForEach-Object {
        @{ Id = $_.Id; Decision = if ($_.Decision -eq 'Pending') { 'Expired' } else { $_.Decision } }
    }) }
}

function Invoke-ClipTelegramService {
    param($Config, [scriptblock] $SaveEvents)

    Assert-TestSender $Config
    $Config.Test.Calls.Add('Poll')
    if ($SaveEvents -and $Config.Test.Snapshot.Events.Count) { $null = & $SaveEvents $Config.Test.Snapshot.Events }
    return @{ Status = 'Complete'; Posted = 1; Events = $Config.Test.Snapshot.Events }
}

function Send-ClipFailure {
    param($Config, $RunId, $Role, $Reason)

    if (!$RunId -or $Role -ne $Config.Setup.LocalTarget) { throw 'Wrong failure notice.' }
    $Config.Test.Calls.Add("Alert $Reason")
    if ($Config.Test.SuppressReceipt) { throw 'Private delivery error.' }
    return @{ Status = 'Sent' }
}
