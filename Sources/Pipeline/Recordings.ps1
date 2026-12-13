using namespace System.Collections
using namespace System.IO

function Test-ClipScope {
    param([IDictionary] $Run, [IDictionary] $Raw)

    if (!$Run.Scope.Count) { return $true }
    $source = $Raw['SourcePath'] ?? $Raw.Path
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if ($Run.Scope['File']) {
        return [string]::Equals($source, [Path]::GetFullPath($Run.Scope.File), $comparison)
    }
    return [string]::Equals([Path]::GetDirectoryName($source), $Run.Scope.Folder, $comparison)
}

function Merge-ClipFolderMap {
    param([IDictionary] $Run, [IDictionary] $Snapshot, [switch] $Preview)

    $settings = $Run.Config.Recordings
    $accepted = @()
    foreach ($row in $Snapshot.Folders) {
        if ($row.Decision -eq 'Pending') { continue }
        $folder = $row.Folder
        $game = $row['Game'] ?? $folder
        if (!$game) { $game = $folder }
        foreach ($name in $folder, $game) {
            if ($name -isnot [string] -or !$name.Trim() -or $name -match '[\x00-\x1f<>:"/\\|?*]|[. ]$') {
                throw 'A folder decision needs one safe name.'
            }
        }
        $accepted += @{ Folder = $folder; Game = $game; Decision = $row.Decision }
        # A past Take cannot override a newer exclusion in the private file.
        if ($row.Decision -eq 'Take' -and $settings.Skip -contains $folder) { continue }
        $settings.Allow = @($settings.Allow | Where-Object { $_ -ne $folder })
        $settings.Skip = @($settings.Skip | Where-Object { $_ -ne $folder })
        if ($row.Decision -eq 'Take') {
            $settings.Allow += $folder
            $settings.GameMap[$folder] = $game
            if (!$Preview) { $null = Initialize-ClipTaste -Game $game -Config $Run.Config }
        }
        elseif ($row.Decision -eq 'Skip') { $settings.Skip += $folder }
        else { throw 'Unknown recorder folder decision.' }
    }
    if (!$Preview) { Write-ClipState (Join-Path $Run.Root 'folders.json') $accepted }
}

function Get-ClipPreview {
    param([IDictionary] $Config, [IDictionary] $Scope)

    $select = @{ Config = $Config; Scope = $Scope }
    foreach ($raw in (Get-ClipRecord -Config $Config)) {
        if (!(Test-ClipScope $select $raw)) { continue }
        $action = @{ Status = 'Skipped'; Action = 'None' }
        if ($raw['RestoreHold']) { $action.Status = 'Held' }
        elseif ($raw['RecycleHold']) { $action.Status = 'Unverified' }
        elseif ($raw['Flow'] -eq 'Review' -and !$raw['Transfer'] -and $raw.Status -ne 'Recycled') {
            $action = Invoke-ClipCleanup -Config $Config -Id $raw.Id -DryRun
        }
        @{
            Path = $raw.Path
            Status = $raw.Status
            RawDecision = $raw.RawDecision
            Cleanup = $action.Status
            Action = $action['Action']
        }
    }
}

function Read-ClipRegister {
    param([IDictionary] $Run, [IDictionary] $Snapshot)

    $Run.Records = @{}
    $Run.Seen = [Collections.Generic.HashSet[string]]::new()
    $Run.Daily = @{}
    $Run.Reserved = [Collections.Generic.List[string]]::new()
    $Run.Long = @{}
    foreach ($gate in $Snapshot.Long) { $Run.Long[$gate.Id] = $gate.Decision }
    foreach ($raw in (Get-ClipRecord -Config $Run.Config)) {
        $null = $Run.Seen.Add($raw.Id)
        foreach ($candidate in $raw.Candidates) {
            if ($candidate.SharePath) { $Run.Reserved.Add($candidate.SharePath) }
            if ($candidate.TrimPath) { $Run.Reserved.Add($candidate.TrimPath) }
        }
        if ($raw['JudgeAt'] -and ([DateTimeOffset]$raw.JudgeAt).LocalDateTime.Date -eq [datetime]::Today) {
            $Run.Daily[$raw.Game]++
        }
        if ($raw['RestoreHold'] -or !(Test-ClipScope $Run $raw)) { continue }
        if ($raw['Flow'] -and $raw.Flow -ne $Run.Flow) { continue }
        if ($Run.Flow -eq 'Review' -and !$raw['Transfer'] -and $Run.Reviews.ContainsKey($raw.Id)) {
            $before = ConvertTo-Json -InputObject $raw -Compress -Depth 20
            Merge-ClipDecision $raw $Run.Reviews[$raw.Id]
            if ($before -cne (ConvertTo-Json -InputObject $raw -Compress -Depth 20)) {
                $null = Save-ClipRecord -Config $Run.Config -Record $raw
            }
        }
        $Run.Records[$raw.Id] = $raw
    }
}

function Request-ClipPermission {
    param([IDictionary] $Run, [IDictionary] $Raw)

    $changed = !$Raw.Duration
    if (!$Raw.Duration) {
        $info = Invoke-ClipStep $Run Probe {
            Assert-ClipRecording $Run $Raw
            $probe = Get-ClipMediaInfo -Path $Raw.Path -Config $Run.Config
            Assert-ClipRecording $Run $Raw
            return $probe
        } $Raw
        $Raw.Duration = $info.Duration
    }

    $decision = $Run.Long[$Raw.Id]
    if (!$Raw['ProcessLongSeconds'] -and $Raw.Duration -gt $Run.Config.Telegram.LongSeconds) {
        $Raw.ProcessLongSeconds = $Run.Config.Telegram.LongSeconds
        $changed = $true
    }
    if ($changed) { $null = Save-ClipRecord -Config $Run.Config -Record $Raw }

    if (!$decision -or $decision -eq 'Pending') {
        # The service saves Pending before delivery. Only the sender knows whether to retry.
        $request = $Run.Config
        if ($Raw['ProcessLongSeconds']) {
            $request = @{} + $Run.Config
            $request.Telegram = @{} + $Run.Config.Telegram
            $request.Telegram.LongSeconds = $Raw.ProcessLongSeconds
        }
        elseif ($decision -eq 'Pending' -or $Raw.Status -eq 'AwaitingProcess') {
            $Run.Report.Reason = 'DecisionUnavailable'
            throw 'The original length limit is missing from this pending approval.'
        }
        $gate = Invoke-ClipStep $Run Process {
            Request-ClipProcess -Raw $Raw -Config $request -CostUsd $Run.Config.Judge.MaxBudgetUsd
        } $Raw
        if ($gate.Id -cne $Raw.Id) { throw 'The permission belongs to another recording.' }
        $decision = $gate.Decision
    }
    switch ($decision) {
        'Process' { return $true }
        'Pending' {
            if (!$gate['MessageId']) { throw 'The length question has no delivery receipt.' }
            $Raw.Status = 'AwaitingProcess'
            $Raw.ProcessMessageId = $gate.MessageId
        }
        'Skip' { $Raw.Status = 'Skipped' }
        default { throw 'The recording needs a valid decision.' }
    }
    $null = Save-ClipRecord -Config $Run.Config -Record $Raw
    return $false
}

function Assert-ClipRecording {
    param([IDictionary] $Run, [IDictionary] $Raw)

    if ((Get-ClipFingerprint -Config $Run.Config -Path $Raw.Path) -cne $Raw.Id) {
        $Run.Report.Reason = 'RecordingChanged'
        throw 'The recording changed after intake.'
    }
}

function Invoke-ClipDetection {
    param([IDictionary] $Run, [IDictionary] $Raw)

    $config = $Run.Config
    $options = $config.Pipeline
    if ($Raw.Status -eq 'Judging' -and !$options.OfflineResult -and !$Run.Scope['File']) { return }
    $today = $Raw['JudgeAt'] -and ([DateTimeOffset]$Raw.JudgeAt).LocalDateTime.Date -eq [datetime]::Today
    if ($today -and $Raw.Status -eq 'OverBudget' -and !$Run.Scope['File']) { return }
    if (!$today -and $options.DailyGameLimit -and $Run.Daily[$Raw.Game] -ge $options.DailyGameLimit) {
        return
    }
    if ($Raw['ProcessMessageId'] -and $Raw.Status -eq 'AwaitingProcess' -and $Run.Long[$Raw.Id] -eq 'Pending') {
        return
    }
    if (!(Test-ClipAllowance $Run $Raw.Id)) { return }
    if (!(Test-ClipCapacity $Run $Raw)) { return }
    if (!(Request-ClipPermission $Run $Raw)) { return }
    if (!(Test-ClipCapacity $Run $Raw -Notify)) { return }
    Assert-ClipRecording $Run $Raw
    if (!$today) { $Run.Daily[$Raw.Game]++ }
    $Run.Report.Processed++
    $previousAttempt = $Raw['JudgeAt']
    $previousStatus = $Raw.Status
    $Raw.JudgeAt = [DateTimeOffset]::Now.ToString('o')
    $Raw.Status = 'Judging'
    $null = Save-ClipRecord -Config $config -Record $Raw
    $knownUsage = @{}
    $result = Invoke-ClipStep $Run Judge {
        if ($options.OfflineResult) {
            $json = [File]::ReadAllText($options.OfflineResult)
            $answer = ConvertFrom-ClipJudgeResult -Json $json -Config $config -Raw $Raw
        }
        else {
            $answer = Invoke-ClipJudge -Config $config -Raw $Raw -Guard {
                $ErrorActionPreference = 'Stop'
                $allowed = $false
                try {
                    $allowed = Test-ClipCapacity $Run $Raw -Notify
                    return $allowed
                }
                finally {
                    # Every judge guard runs before the model. Preserve any earlier budget or retry hold.
                    if (!$allowed) {
                        $Run.Report.Processed--
                        if (!$today) { $Run.Daily[$Raw.Game]-- }
                        foreach ($key in 'CostUsd', 'InputTokens', 'OutputTokens') { $knownUsage[$key] = 0 }
                        $Raw.Status = $previousStatus
                        $Raw.JudgeAt = $previousAttempt
                        $null = Save-ClipRecord -Config $config -Record $Raw
                    }
                }
            }
        }
        foreach ($key in 'CostUsd', 'InputTokens', 'OutputTokens') {
            $knownUsage[$key] = $answer[$key]
        }
        if ($answer.Status -notin 'Ready', 'NothingFound', 'OverBudget' -or
            ($answer.Status -eq 'Ready') -ne ($answer.Candidates.Count -gt 0)) {
            throw 'The judge returned an invalid state.'
        }
        $ids = @{}
        $Raw.Candidates = @(foreach ($item in $answer.Candidates) {
            if ($item.Id -cnotmatch '^[A-Za-z0-9_-]+$' -or $ids.ContainsKey($item.Id) -or
                $item.Game -cne $Raw.Game -or $item.Start -lt 0 -or
                $item.End -le $item.Start -or $item.End -gt $Raw.Duration) {
                throw 'The judge returned an invalid candidate.'
            }
            $ids[$item.Id] = $true
            @{
                Id = $item.Id
                Game = $Raw.Game
                Start = $item.Start
                End = $item.End
                Reason = $item.Reason
                Score = $item.Score
                Caption = $item.Caption
                Tags = $item.Tags
                Decision = 'Pending'
                Actor = $null
                SharePath = $null
                TrimPath = $null
            }
        })
        $Raw.Status = $answer.Status
        $Raw.OverTokenBudget = $answer.OverTokenBudget
        $null = Save-ClipRecord -Config $config -Record $Raw
        return $answer
    } $Raw -Metrics $knownUsage
    if ($result.Status -eq 'Paused') { return }
    if ($result.OverTokenBudget) { $Run.Report.OverTokenBudget++ }
    if ($result.Status -eq 'OverBudget') {
        $Run.Stop = $true
        $Run.Report.Status = 'Paused'
        $Run.Report.Reason = 'OverBudget'
    }
}

function Invoke-ClipBatch {
    param([IDictionary] $Run, [IDictionary] $Raw)

    if ($Run.Flow -ne 'Trim' -and !$Raw.CandidatesAt) {
        foreach ($candidate in $Raw.Candidates) {
            Confirm-ClipOutput $Run $Raw $candidate Share
            if ($Run.Stop) { return }
        }
        $Raw.CandidatesAt = [DateTimeOffset]::Now.ToString('o')
        $Raw.Status = $Run.Flow
        $null = Save-ClipRecord -Config $Run.Config -Record $Raw
    }
    if ($Run.Flow -eq 'Review') {
        Invoke-ClipReview $Run $Raw
        return
    }
    foreach ($candidate in $Raw.Candidates) {
        if ($Run.Flow -eq 'Manual') {
            if ($candidate.Id -cnotin $Run.Config.Pipeline.ApprovedIds) { continue }
            if ($candidate['TrimHash'] -and !$candidate['TrimStage'] -and [File]::Exists($candidate.TrimPath)) {
                if (!(Test-ClipCapacity $Run $Raw)) { return }
                Assert-ClipOutputPath $Run $candidate.TrimPath Trim
                if ((Get-FileHash -LiteralPath $candidate.TrimPath -Algorithm SHA256).Hash -ne $candidate.TrimHash) {
                    $Run.Report.Reason = 'OutputUnverified'
                    throw 'The manual trim changed. Keep the replacement for inspection.'
                }
                continue
            }
            $candidate.Decision = 'Post'
            $candidate.Actor = 'Owner'
        }
        Confirm-ClipOutput $Run $Raw $candidate Trim
        if ($Run.Stop) { return }
    }
    if ($Run.Flow -eq 'Trim') { $Raw.Status = 'Trimmed' }
    $null = Save-ClipRecord -Config $Run.Config -Record $Raw
}

function Invoke-ClipItem {
    param([IDictionary] $Run, [IDictionary] $Raw)

    if ($Raw.Status -in 'Skipped', 'Trimmed', 'Importing' -or $Raw['RecycleHold']) { return }
    if ($Raw.Status -eq 'NothingFound' -and !$Raw.RawDecision) { return }
    if ($Raw['Transfer'] -or $Raw.Status -in 'NothingFound', 'Quarantined', 'Archived', 'Recycled') {
        if (!$Raw['Transfer']) {
            foreach ($candidate in $Raw.Candidates) { Remove-ClipReviewCopy $Run $Raw $candidate }
        }
        Invoke-ClipDisposition $Run $Raw
        return
    }
    if ($Raw.Status -in 'Imported', 'AwaitingProcess', 'OverBudget', 'Judging') {
        $Raw.Flow = $Run.Flow
        Invoke-ClipDetection $Run $Raw
    }
    if ($Run.Stop) { return }
    if ($Raw.Status -in 'Ready', 'Review', 'Manual') {
        Invoke-ClipBatch $Run $Raw
    }
}

function Test-ClipAllowance {
    param([IDictionary] $Run, [string] $Id)

    if ($Run.Started.Contains($Id)) { return $true }
    if ($Run.Started.Count -ge $Run.Config.Pipeline.MaxFilesPerRun) { return $false }
    return $Run.Started.Add($Id)
}

function Invoke-ClipComputer {
    param([IDictionary] $Run, [IDictionary] $Snapshot)

    $config = $Run.Config
    $scope = $Run.Scope
    $Run.Report.Step = 'Folders'
    Merge-ClipFolderMap $Run $Snapshot
    $Run.Started = [Collections.Generic.HashSet[string]]::new()
    $repairGuard = {
        param($record)
        if (!(Test-ClipAllowance $Run $record.Id)) { return $false }
        return Test-ClipCapacity $Run $record -Notify
    }
    $repairs = @(Invoke-ClipStep $Run Repair {
        Repair-ClipIntake -Config $config -Guard $repairGuard @scope
    })
    $Run.Report.Step = 'Register'
    Read-ClipRegister $Run $Snapshot
    $Run.RegisterReady = $true
    foreach ($repair in $repairs) {
        if ($repair.Status -eq 'Busy' -and $repair['Reason']) {
            $Run.Report.Status = 'Failed'
            $Run.Report.Step = 'Repair'
            $Run.Report.Reason = 'IntakeUnverified'
            $Run.Report.Failed++
            return
        }
    }
    if ($Run.Stop) { return }
    if ($Run.Flow -eq 'Review') { Sync-ClipStock $Run $Snapshot }
    foreach ($raw in @($Run.Records.Values)) {
        if ($Run.Stop) { return }
        Invoke-ClipItem $Run $raw
    }
    if ($Run.Stop) { return }

    $files = @(Invoke-ClipStep $Run Scan { Find-ClipRecording -Config $config @scope })
    $Run.Report.Pending += @($files | Where-Object Status -EQ Approval).Count
    foreach ($recording in $files) {
        if ($recording.Status -eq 'Approval') {
            $null = Invoke-ClipStep $Run Folder {
                Request-ClipFolder -Config $config -Folder $recording.Folder
            }
            continue
        }
        if ($recording.Status -ne 'Ready') { continue }
        if (!(Test-ClipCapacity $Run)) {
            $Run.BlockedSource = $recording
            return
        }
        $id = Get-ClipFingerprint -Config $config -Path $recording.Path
        if (!$Run.Seen.Add($id)) { continue }
        $daily = $config.Pipeline.DailyGameLimit
        if (($daily -and $Run.Daily[$recording.Game] -ge $daily) -or !(Test-ClipAllowance $Run $id)) {
            $Run.Report.Pending++
            continue
        }
        # Intake can save a transfer and then fail before returning the record.
        $Run.Report.Pending++
        Show-ClipStart $Run $recording
        $imported = Invoke-ClipStep $Run Intake {
            $mode = if ($Run.Flow -eq 'Review') { $config.Recordings.IntakeMode } else { 'Copy' }
            Import-ClipRecording -Recording $recording -Config $config -Mode $mode
        } $recording
        if ($imported.Status -in 'Busy', 'Protected') { continue }
        $Run.Report.Pending--
        if ($imported.Status -ne 'Imported') { continue }
        $raw = $imported.Record
        $Run.Records[$raw.Id] = $raw
        Invoke-ClipItem $Run $raw
        if ($Run.Stop) { return }
    }
}
