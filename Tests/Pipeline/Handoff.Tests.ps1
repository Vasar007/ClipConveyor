#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. "$PSScriptRoot/Fixture.ps1"

foreach ($delivery in 'Sent', 'NotSent', 'Uncertain') {
    $case = New-RunFixture -RealModule Telegram
    try {
        $config = $case.Config
        $modules = Join-Path $case.Root.FullName 'test checkout/Sources'
        Import-Module "$modules/Telegram/Telegram.psm1" -Scope Local
        $config.Telegram.ServiceWork = Join-Path $case.Root.FullName 'Service'
        $config.Telegram.LongSeconds = 5
        $config.Test.JudgeStatus = 'NothingFound'
        $null = Add-RunInput $case
        $attempts = [Collections.Generic.List[string]]::new()
        $config.Telegram.Responder = {
            param($Method, $Body)
            if ($Method -ne 'sendMessage' -or $Body.text -notlike 'Process *') { return }
            $attempts.Add($Body.text)
            if ($attempts.Count -ne 1) { return }
            if ($delivery -eq 'NotSent') { return @{ ok = $false; NotSent = $true } }
            if ($delivery -eq 'Uncertain') { throw 'The sender lost the receipt.' }
        }.GetNewClosure()

        $first = Invoke-RunFixture $case
        $snapshot = Sync-ClipTelegram -Config $config
        $expected = if ($delivery -eq 'Sent') { 'Complete' } else { 'Failed' }
        if ($first.Status -ne $expected -or $first.Pending -ne 1 -or $first.Processed -or
            $attempts.Count -ne 1 -or $snapshot.Long[0].Decision -ne 'Pending') {
            throw "The $delivery case needs one pending long recording before recovery."
        }

        $config.Telegram.LongSeconds = 330
        if ($delivery -eq 'Uncertain') {
            $held = Invoke-RunFixture $case
            $items = (Get-ClipTelegramPending -Config $config -Role PC).Pending
            if ($held.Status -ne 'Failed' -or $held.Processed -or $attempts.Count -ne 1 -or
                $items.Count -ne 1 -or $items[0].Kind -ne 'Long') {
                throw 'An unknown delivery must stay on hold until the operator checks it.'
            }
            $null = Resolve-ClipTelegramSend -Config $config -Role PC -Key $items[0].Key -Outcome NotSent
        }

        $retry = Invoke-RunFixture $case
        $config.Test.Block = 'Process'
        $paused = Invoke-RunFixture $case
        Import-Module "$modules/Pipeline/Pipeline.psm1" -Scope Local
        if ($paused.Status -ne 'Paused' -or $paused.Pending -ne 1 -or
            (Get-ClipUsageReport -Config $config).Pending -ne 1) {
            throw 'The guard must count a waiting recording and its recorder copy once.'
        }
        if ($delivery -eq 'Sent') {
            $null = Add-RunInput $case -Content 'different length'
            $replaced = Invoke-RunFixture $case
            if ($replaced.Status -ne 'Paused' -or $replaced.Pending -ne 2 -or
                (Get-ClipUsageReport -Config $config).Pending -ne 2) {
                throw 'A different size at the same path means a second recording awaits work.'
            }
            $null = Add-RunInput $case
        }
        $config.Test.Block = ''
        $idle = Invoke-RunFixture $case
        $messages = @((Get-ClipTelegramSandbox -Config $config).Messages | Where-Object Kind -EQ Long)
        $expectedAttempts = if ($delivery -eq 'Sent') { 1 } else { 2 }
        if ($retry.Status -ne 'Complete' -or $idle.Status -ne 'Complete' -or $retry.Processed -or
            $idle.Processed -or $retry.Pending -ne 1 -or $idle.Pending -ne 1 -or $messages.Count -ne 1 -or
            $attempts.Count -ne $expectedAttempts -or $config.Telegram.LongSeconds -ne 330 -or
            (Read-RunRecord $case).Status -ne 'AwaitingProcess') {
            throw "The $delivery retry must leave one visible prompt despite a higher limit."
        }
        $button = $messages[0].Buttons | Where-Object Text -EQ Process
        $null = Add-ClipTelegramUpdate -Config $config -MessageId $messages[0].MessageId -Data $button.Data
        $null = Invoke-ClipTelegramService -Config $config
        $config.Telegram.LongSeconds = 4
        $done = Invoke-RunFixture $case
        if ($done.Status -ne 'Complete' -or $done.Processed -ne 1 -or $done.Pending -or
            @($config.Test.Calls -eq 'Judge').Count -ne 1 -or $attempts.Count -ne $expectedAttempts) {
            throw 'The original approval must release one attempt despite a lower limit.'
        }
    }
    finally { Clear-RunFixture $case }
}

$case = New-RunFixture -RealModule Telegram
try {
    $config = $case.Config
    $modules = Join-Path $case.Root.FullName 'test checkout/Sources'
    Import-Module "$modules/Pipeline/Pipeline.psm1" -Scope Local
    Import-Module "$modules/Telegram/Telegram.psm1" -Scope Local
    $null = Add-RunInput $case 'one' 'North'
    $null = Add-RunInput $case 'two' 'South'
    $config.Telegram.Responder = {
        param($Method, $Body)
        if ($Method -eq 'sendMessage' -and $Body.text -like 'Take *') {
            return @{ ok = $false; NotSent = $true }
        }
    }
    $failure = Invoke-RunFixture $case
    if ($failure.Status -ne 'Failed' -or $failure.Step -ne 'Folder' -or $failure.Pending -ne 2 -or
        (Get-ClipUsageReport -Config $config).Pending -ne 2) {
        throw 'A refused folder question must leave both discovered folders in the count.'
    }
    $config.Telegram.Remove('Responder')
    $retry = Invoke-RunFixture $case
    $idle = Invoke-RunFixture $case
    $questions = @((Get-ClipTelegramSandbox -Config $config).Messages | Where-Object Kind -EQ Folder)
    if ($retry.Status -ne 'Complete' -or $idle.Pending -ne 2 -or $questions.Count -ne 2) {
        throw 'Each folder needs one visible question after recovery.'
    }
}
finally { Clear-RunFixture $case }

foreach ($operation in 'Intake', 'Retention', 'Skip', 'NoDestination') {
    $case = New-RunFixture -RealModule Recordings
    try {
        $config = $case.Config
        $modules = Join-Path $case.Root.FullName 'test checkout/Sources'
        Import-Module "$modules/Recordings/Recordings.psm1" -Scope Local
        Import-Module "$modules/Pipeline/Pipeline.psm1" -Scope Local
        $config.Recordings.Allow = @('Arena')
        $config.Recordings.StabilitySeconds = 0
        $config.Recordings.IntakeMode = 'Copy'
        $paths = $config.Setup.Paths
        $paths.GoldManifest = Join-Path $case.Root.FullName 'Manifest.json'
        $paths.Archive = Join-Path $case.Root.FullName 'Archive'
        $paths.Quarantine = Join-Path $case.Root.FullName 'Quarantine'
        $null = New-ClipGoldManifest -Config $config -AcknowledgeEmpty
        $source = Add-RunInput $case 'Arena 2031.01.02 - 03.04.01.00.DVR' -Content 'synthetic input'
        $hash = (Get-FileHash -LiteralPath $source).Hash
        $test = $config.Test
        $test.JudgeStatus = 'NothingFound'

        if ($operation -eq 'Skip') {
            $config.Recordings.IntakeMode = 'Move'
            $config.Recordings.Allow = @()
            $test.Snapshot.Folders = @(@{ Folder = 'Arena'; Game = 'Arena'; Decision = 'Take' })
            $test.Block = 'Process'
            $paused = Invoke-RunFixture $case
            $test.Block = ''
            $config.Recordings.Skip = @('ARENA')
            $preview = Invoke-RunFixture $case -DryRun
            $skip = Invoke-RunFixture $case
            if ($paused.Status -ne 'Paused' -or $preview.Inputs.Count -or $skip.Status -ne 'Complete' -or
                $skip.Processed -or $test.Calls.Contains('Taste Arena') -or ![IO.File]::Exists($source)) {
                throw 'A local Skip must override an earlier Take in the preview and the next intake.'
            }
            $config.Recordings.Skip = @()
            $next = Invoke-RunFixture $case
            if ($next.Processed -ne 1 -or [IO.File]::Exists($source)) {
                throw 'Removing the local Skip must allow the earlier Take again.'
            }
            continue
        }

        if ($operation -eq 'Intake') {
            $test.Snapshot.Folders = @(@{ Folder = 'Arena'; Game = 'Arena'; Decision = 'Take' })
            $store = [IO.Directory]::CreateDirectory((Join-Path $paths.Work 'Recordings'))
            $lock = [IO.File]::Open((Join-Path $store.FullName 'moves.jsonl'), 'CreateNew', 'ReadWrite', 'None')
            try { $failed = Invoke-RunFixture $case }
            finally { $lock.Dispose() }
            $record = Get-ClipRecord -Config $config
            if ($failed.Step -ne 'Intake' -or $record.Status -ne 'Importing' -or
                $record.Transfer.Action -ne 'Intake' -or ![IO.File]::Exists($record.Transfer.Target)) {
                throw 'The journal lock must interrupt intake after the copy.'
            }
            $report = Get-ClipUsageReport -Config $config
            $config.Recordings.Skip = @('Arena')
            $blocked = Invoke-RunFixture $case
            if ($blocked.Reason -ne 'IntakeUnverified' -or $blocked.Pending -ne 1 -or
                (Get-ClipRecord -Config $config).Status -ne 'Importing') {
                throw 'A local Skip must also hold an interrupted intake with both files present.'
            }
            $config.Recordings.Skip = @()
            $expected = 'NothingFound'
        }
        else {
            $test.JudgeStatus = 'Ready'
            $null = Invoke-RunFixture $case
            $record = Get-ClipRecord -Config $config
            $record.CandidatesAt = [DateTimeOffset]::UtcNow.AddDays(-40).ToString('o')
            $null = Save-ClipRecord -Config $config -Record $record
            $test.Snapshot.Raws = @(@{ Id = $record.Id; RawDecision = $null; Candidates = @(Get-TestDrop $record) })
            $nextSource = Add-RunInput $case 'Arena 2031.01.02 - 03.14.01.00.DVR' -Content 'second input'
            $test.JudgeStatus = 'NothingFound'
            if ($operation -eq 'NoDestination') {
                $paths.Archive = ''
                $test.Snapshot.Raws[0].RawDecision = 'Archive'
                $unset = Invoke-RunFixture $case
                if ($unset.Status -ne 'Failed' -or $unset.Reason -ne 'ArchiveUnavailable' -or $unset.Processed -or
                    $unset.Pending -ne 1 -or ![IO.File]::Exists($record.Path)) {
                    throw 'An archive request without a configured destination must stop the run.'
                }
                continue
            }
            $failed = Invoke-RunFixture $case
            $report = Get-ClipUsageReport -Config $config
            if ($failed.Reason -ne 'ArchiveUnavailable' -or ![IO.File]::Exists($record.Path) -or
                $test.Calls.Contains('Expire')) {
                throw 'Retention needs an available archive before expiry or movement.'
            }
            $nextId = Get-ClipFingerprint -Config $config -Path $nextSource
            if ($failed.Processed -ne 1 -or $failed.Alert -ne 'Sent' -or
                @($test.Calls -eq 'Alert ArchiveUnavailable').Count -ne 1 -or
                (Get-ClipRecord -Config $config -Id $nextId).Status -ne 'NothingFound') {
                throw 'An unavailable archive must report one failure and let new intake continue.'
            }
            $null = Add-RunInput $case 'Arena 2031.01.02 - 03.24.01.00.DVR' -Content 'third input'
            $held = Join-Path $case.Root.FullName 'held.bin'
            [IO.File]::Move($record.Path, $held)
            [IO.File]::WriteAllText($record.Path, 'replacement')
            $changed = Invoke-RunFixture $case
            if ($changed.Status -ne 'Failed' -or $changed.Reason -ne 'RecordingChanged' -or
                $changed.Processed -or [IO.File]::ReadAllText($record.Path) -ne 'replacement') {
                throw 'An archive outage cannot hide a changed source or allow further intake.'
            }
            [IO.File]::Move($record.Path, (Join-Path $case.Root.FullName 'replacement.bin'))
            $missing = Invoke-RunFixture $case
            if ($missing.Status -ne 'Failed' -or $missing.Processed -or $test.Calls.Contains('Judge')) {
                throw 'An unavailable source must still stop new intake.'
            }
            $null = [IO.Directory]::CreateDirectory($paths.Archive)
            $online = Invoke-RunFixture $case
            if ($online.Reason -ne 'RecordingUnavailable' -or !$test.Calls.Contains('Alert Failed') -or
                $online.Processed -or $online.Pending -ne 1) {
                throw 'A missing recording must not trigger the notice that its source stayed in place.'
            }
            [IO.File]::Move($held, $record.Path)
            $expected = 'Archived'
        }
        if ($failed.Status -ne 'Failed' -or $failed.Pending -ne 1 -or $report.Pending -ne 1 -or
            (Get-FileHash -LiteralPath $source).Hash -ne $hash) {
            throw "The $operation failure must count one pending transfer and keep the source."
        }
        $retry = Invoke-RunFixture $case
        $final = Get-ClipRecord -Config $config -Id $record.Id
        if ($retry.Status -ne 'Complete' -or $retry.Pending -or (Get-ClipUsageReport -Config $config).Pending -or
            $final.Status -ne $expected -or $final['Transfer'] -or (Get-FileHash -LiteralPath $final.Path).Hash -ne $hash) {
            throw "The $operation retry must finish once, keep the content and clear the count."
        }
    }
    finally { Clear-RunFixture $case }
}

Write-Output 'Handoff tests passed.'
