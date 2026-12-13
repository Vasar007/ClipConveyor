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
    if ($Record.RawDecision -eq 'Keep' -or $Record.RestoreHold) { return 'None' }
    if ($Record.Location -in 'Quarantine', 'ArchiveQuarantine') {
        if ($Record.RawDecision -eq 'Archive') { return 'None' }
        if ($rules.RemovalEnabled -and (Test-RecordingAge $Record.QuarantinedAt $rules.QuarantineDays)) {
            return 'Recycle'
        }
        return 'None'
    }

    if ($Record.Location -notin 'Library', 'Archive') { return 'None' }
    if ($Record.RawDecision -eq 'Remove') {
        if ($rules.RemovalEnabled) { return 'Quarantine' }
        return 'None'
    }
    if ($Record.Location -eq 'Archive') { return 'None' }
    if ($Record.RawDecision -eq 'Archive') { return 'Archive' }
    if (!$rules.RetentionEnabled -or !$Record.CandidatesAt -or !$Record.Candidates.Count -or
        $Record.Candidates.Decision -contains 'Post') {
        return 'None'
    }
    if (!(Test-RecordingAge $Record.CandidatesAt $rules.RetentionDays)) {
        # A new age can delay a move. It cannot undo one that already finished.
        if (!$Record.Transfer) { return 'None' }
        Assert-RecordingPath $Record.Path -Root $Config.Setup.Paths.Library
        if ([IO.File]::Exists($Record.Path)) { return 'None' }
    }
    if ($Record.Transfer.Action -eq 'Archive' -or (!$Record.Transfer -and $Config.Setup.Paths.Archive)) { return 'Archive' }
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
    if ($Record.RawDecision) { return !$pending.Count }
    if (!$Expire) { return $false }
    foreach ($candidate in $pending) {
        if (!(Test-RecordingOutput $candidate.SharePath $Config.Setup.Paths.Work $Record.Path)) {
            return $false
        }
    }

    # Even an all-Drop batch can race a new raw decision on the service.
    $closed = & $Expire $Record
    if ($closed -isnot [bool] -or !$closed) { return $false }
    foreach ($candidate in $pending) {
        $candidate.Decision = 'Expired'
        $candidate.Actor = 'Job'
    }
    # The caller saves these decisions together with the transfer intent.
    return $true
}

function Invoke-RecordingRecycle {
    param([string]$Path)

    if (!$IsWindows -or ![Environment]::UserInteractive -or
        [Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0 -or
        [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA' -or
        $Path.StartsWith('\\') -or [IO.DriveInfo]::new($Path).DriveType -ne 'Fixed') {
        return $false
    }

    Assert-RecordingPath $Path
    if (!('ClipConveyor.Recordings.WindowsBin' -as [type])) {
        Add-Type -LiteralPath "$PSScriptRoot/WindowsBin.cs"
    }
    return [ClipConveyor.Recordings.WindowsBin]::TryRecycle($Path)
}

function Complete-RecordingRecycle {
    param($Config, $Record)

    if (!(Get-RecordingSample $Record.Path)) { return 'Pending' }
    if (!$Record.RecycleIntent) {
        $Record.RecycleIntent = [guid]::NewGuid().ToString('N')
        Write-RecordingState $Config $Record
    }

    # Recheck the file after the duration probe and before the bin call.
    Assert-RecordingContent $Config $Record $Record.Path
    if (Test-RecordingProtected -Config $Config -Id $Record.Id) { return 'Protected' }
    $receipt = Invoke-RecordingRecycle $Record.Path
    if ($receipt -isnot [bool] -or !$receipt) {
        if (![IO.File]::Exists($Record.Path)) { return 'Unverified' }
        $Record.Remove('RecycleIntent')
        Write-RecordingState $Config $Record
        return 'Pending'
    }
    if ([IO.File]::Exists($Record.Path)) { return 'Unverified' }
    Write-RecordingEvent $Config $Record 'Recycle' 'Move' 0 $Record.RecycleIntent
    Complete-RecycleState $Config $Record
}

function Complete-RecycleState {
    param($Config, $Record)

    $Record.Remove('RecycleIntent')
    $Record.Location = 'Recycled'
    $Record.Status = 'Recycled'
    Write-RecordingState $Config $Record
    return 'Recycled'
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

    $ErrorActionPreference = 'Stop'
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
    $file = [IO.FileInfo]::new($record.Path)
    if ($record.RecycleIntent -and $action -eq 'Recycle' -and
        (Test-RecordingEvent (Get-RecordingLog $Config) $record 'Recycle' 'Move' $record.RecycleIntent)) {
        $result.Status = if ($file.Exists) { 'Unverified' } else { Complete-RecycleState $Config $record }
        return $result
    }
    if (!$file.Exists) {
        if (!$record.Transfer -or ![IO.File]::Exists((Resolve-RecordingTarget $Config $record $action))) {
            $result.Status = if ($record.RecycleIntent) { 'Unverified' } else { 'Unavailable' }
            return $result
        }
    }
    else {
        if (!$file.Length) {
            $result.Status = 'Unavailable'
            return $result
        }
        if (!(Get-RecordingSample $record.Path)) {
            $result.Status = 'Pending'
            return $result
        }
        Assert-RecordingContent $Config $record $record.Path
    }
    if (!(Test-RecordingApproval $Config $record $VerifyOutput)) {
        $result.Status = 'Unverified'
        return $result
    }

    if ($action -eq 'Recycle') {
        $result.Status = Complete-RecordingRecycle $Config $record
        return $result
    }

    if (!$record.Transfer) {
        $destination = Get-RecordingTarget $Config $record $action 0
        if ($action -eq 'Quarantine') {
            Assert-QuarantineVolume $record.Path ([IO.Path]::GetDirectoryName($destination))
        }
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
