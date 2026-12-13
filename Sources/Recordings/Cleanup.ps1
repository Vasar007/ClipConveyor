function Test-RecordingAge {
    param($Date, $Days)

    if (($Days -isnot [int] -and $Days -isnot [long]) -or $Days -lt 1) {
        throw 'Use a positive whole number of days.'
    }
    $age = [DateTimeOffset]::UtcNow - (ConvertTo-RecordingDate $Date)
    return $age.TotalDays -ge $Days
}

function Get-RecordingAction {
    param($Config, $Record)

    $rules = $Config.Recordings
    if ($rules.RemovalEnabled -isnot [bool] -or $rules.RetentionEnabled -isnot [bool]) {
        throw 'Use Boolean values for the removal and retention switches.'
    }
    if ($Record.Location -in 'Quarantine', 'ArchiveQuarantine') {
        if ($rules.RemovalEnabled -and (Test-RecordingAge $Record.QuarantinedAt $rules.QuarantineDays)) {
            return 'Recycle'
        }
        return 'None'
    }

    if ($Record.Location -notin 'Library', 'Archive' -or $Record.RawDecision -eq 'Keep') { return 'None' }
    if ($Record.RawDecision -eq 'Remove') {
        if ($rules.RemovalEnabled) { return 'Quarantine' }
        return 'None'
    }
    if ($Record.Location -eq 'Archive') { return 'None' }
    if ($Record.RawDecision -eq 'Archive') { return 'Archive' }
    if (!$rules.RetentionEnabled -or !$Record.CandidatesAt -or !$Record.Candidates.Count -or
        $Record.Candidates.Decision -contains 'Post' -or
        !(Test-RecordingAge $Record.CandidatesAt $rules.RetentionDays)) {
        return 'None'
    }
    if ($Config.Setup.Paths.Archive) { return 'Archive' }
    if ($rules.RemovalEnabled) { return 'Quarantine' }
    return 'None'
}

function Test-RecordingOutput {
    param($Path, $Root, $RawPath)

    if (!$Path) { return $false }
    Assert-RecordingPath $Path -Root $Root
    if ([IO.Path]::GetRelativePath($RawPath, $Path) -eq '.') { return $false }
    $file = [IO.FileInfo]::new($Path)
    return $file.Exists -and $file.Length -gt 0
}

function Test-RecordingApproval {
    param($Config, $Record, [scriptblock]$VerifyOutput)

    $paths = $Config.Setup.Paths
    foreach ($candidate in $Record.Candidates) {
        if ($candidate.Decision -ne 'Post') { continue }
        if (!$VerifyOutput -or !(Test-RecordingNumber $candidate.Start) -or !(Test-RecordingNumber $candidate.End) -or
            $candidate.Start -lt 0 -or $candidate.End -le $candidate.Start -or $candidate.End -gt $Record.Duration -or
            !(Test-RecordingOutput $candidate.SharePath $paths.Work $Record.Path) -or
            !(Test-RecordingOutput $candidate.TrimPath $paths.Library $Record.Path) -or
            [IO.Path]::GetRelativePath($candidate.SharePath, $candidate.TrimPath) -eq '.') {
            return $false
        }
        $valid = & $VerifyOutput $candidate
        if ($valid -isnot [bool] -or !$valid) { return $false }
    }
    return $true
}

function Close-RecordingCandidate {
    param($Config, $Record, [scriptblock]$Expire)

    $pending = @($Record.Candidates | Where-Object Decision -EQ 'Pending')
    if (!$pending.Count) { return $true }
    if ($Record.RawDecision -or !$Expire) { return $false }
    foreach ($candidate in $pending) {
        if (!(Test-RecordingOutput $candidate.SharePath $Config.Setup.Paths.Work $Record.Path)) {
            return $false
        }
    }

    # The service must reject new taps before the PC can release the raw file.
    $closed = & $Expire $Record
    if ($closed -isnot [bool] -or !$closed) { return $false }
    foreach ($candidate in $pending) {
        $candidate.Decision = 'Expired'
        $candidate.Actor = 'Job'
    }
    Write-RecordingState $Config $Record
    return $true
}

function Invoke-RecordingRecycle {
    param([string]$Path)

    if (!$IsWindows -or ![Environment]::UserInteractive -or
        [Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0 -or
        $Path.StartsWith('\\') -or [IO.DriveInfo]::new($Path).DriveType -ne 'Fixed') {
        return $false
    }

    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($Path, 'OnlyErrorDialogs', 'SendToRecycleBin', 'ThrowException')
    return $true
}

function Invoke-ClipCleanup {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [Parameter(Mandatory)][string]$Id,
        [scriptblock]$VerifyOutput,
        [scriptblock]$Expire,
        [switch]$DryRun,
        [switch]$Interactive
    )

    $record = Get-ClipRecord -Config $Config -Id $Id
    if (!$record) { throw 'Unknown recording key.' }
    foreach ($candidate in $record.Candidates) {
        if ($candidate -isnot [Collections.IDictionary] -or $candidate.Decision -isnot [string] -or
            $candidate.Decision -cnotmatch '\A(Pending|Drop|Post|Expired)\z') {
            throw 'Invalid candidate decision.'
        }
    }
    $action = Get-RecordingAction $Config $record
    $result = @{ Status = 'Skipped'; Record = $record; Action = $action }
    if ($action -eq 'None') { return $result }
    if (Test-RecordingProtected -Config $Config -Id $record.Id) {
        $result.Status = 'Protected'
        return $result
    }
    if ($record.RawDecision -and $record.Candidates.Decision -contains 'Pending') {
        $result.Status = 'Pending'
        return $result
    }
    if ($DryRun -or !$PSCmdlet.ShouldProcess($record.Id, $action)) {
        $result.Status = 'Planned'
        return $result
    }

    $paths = $Config.Setup.Paths
    if (($action -eq 'Archive' -or $record.Location -eq 'Archive') -and ![IO.Directory]::Exists($paths.Archive)) {
        $result.Status = 'Unavailable'
        return $result
    }
    if ($action -eq 'Recycle' -and (!$Interactive -or $record.Location -eq 'ArchiveQuarantine')) {
        $result.Status = 'Pending'
        return $result
    }
    Assert-RecordingPath $record.Path -Root $paths[$record.Location]
    Assert-RecordingFolder ([IO.Path]::GetDirectoryName($record.Path))
    if (!$record.Transfer -or [IO.File]::Exists($record.Path)) {
        Assert-RecordingContent $Config $record $record.Path
    }
    if (!(Test-RecordingApproval $Config $record $VerifyOutput)) {
        $result.Status = 'Unverified'
        return $result
    }

    if ($action -eq 'Recycle') {
        $result.Status = 'Pending'
        if ((Get-RecordingSample $record.Path) -and (Invoke-RecordingRecycle $record.Path)) {
            $record.Location = 'Recycled'
            $record.Status = 'Recycled'
            Write-RecordingState $Config $record
            Write-RecordingEvent $Config $record $action 'Move' 0
            $result.Status = 'Recycled'
        }
        return $result
    }

    if (!$record.Transfer) {
        $null = Get-RecordingTarget $Config $record $action 0
        if (!(Close-RecordingCandidate $Config $record $Expire)) {
            $result.Status = 'Pending'
            return $result
        }
        Initialize-RecordingTransfer $Config $record $action 'Move'
    }
    $record = Complete-RecordingTransfer $Config $record $action
    $result.Status = $record.Status
    return $result
}
