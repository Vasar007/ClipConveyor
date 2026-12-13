function Test-MissingIntake {
    param($Config, $Record)

    if ($Record.Transfer.Action -ne 'Intake') { return $false }
    Assert-RecordingPath $Record.Path -Root $Config.Setup.Paths.Recorder
    Assert-RecordingPath $Record.Transfer.Target -Root $Config.Setup.Paths.Library
    return ![IO.Path]::Exists($Record.Path) -and ![IO.Path]::Exists($Record.Transfer.Target)
}

function Import-ClipRecording {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [Parameter(Mandatory)][Collections.IDictionary]$Recording,
        [ValidateSet('Copy', 'Move')][string]$Mode = $Config.Recordings.IntakeMode
    )

    $ErrorActionPreference = 'Stop'
    if ($Recording.Status -ne 'Ready' -or $Mode -notmatch '\A(Copy|Move)\z') {
        throw 'Use a ready recording and a valid intake mode.'
    }
    $Mode = if ($Mode -eq 'Copy') { 'Copy' } else { 'Move' }
    $info = Get-RecordingInfo -Config $Config -Path $Recording.Path
    if (!$info -or !$info.Game.Equals($Recording.Game, [StringComparison]::Ordinal) -or
        !$info.SavedAt.Equals($Recording.SavedAt, [StringComparison]::Ordinal)) {
        throw 'Scan the approved folder again before intake.'
    }
    $sample = Get-RecordingSample $info.Path
    if (!$sample -or $sample.Size -ne $Recording.Size -or $sample.LastWriteTicks -ne $Recording.LastWriteTicks) {
        return @{ Status = 'Busy'; Record = $null }
    }

    $id = Get-ClipFingerprint -Config $Config -Path $info.Path
    $existing = Get-ClipRecord -Config $Config -Id $id
    if ($existing -and (!(Test-MissingIntake $Config $existing) -or $existing.Status -ne 'Importing' -or
        $existing.Candidates.Count -or $existing.RawDecision -or ![IO.Directory]::Exists($Config.Setup.Paths.Library))) {
        return @{ Status = 'Duplicate'; Record = $existing }
    }
    if ($Mode -eq 'Move' -and (Test-RecordingProtected -Config $Config -Id $id)) {
        return @{ Status = 'Protected'; Record = $null }
    }
    if (!$PSCmdlet.ShouldProcess($id, "$Mode the recording into the library")) { return }

    $record = Initialize-Recording $id $info.Path $info.Game $info.SavedAt 'Recorder'
    $record.SourcePath = $record.Path
    $record.IntakeDay = $info.Day
    $record.Status = 'Importing'
    Initialize-RecordingTransfer $Config $record 'Intake' $Mode -Restart:($null -ne $existing)
    $record = Complete-RecordingTransfer $Config $record 'Intake'
    return @{ Status = 'Imported'; Record = $record }
}

function Repair-ClipIntake {
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Folder')]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [Parameter(ParameterSetName = 'File')][ValidateNotNullOrEmpty()][string]$File,
        [Parameter(ParameterSetName = 'Folder')][ValidateNotNullOrEmpty()][string]$Folder,
        [scriptblock]$Guard
    )

    $ErrorActionPreference = 'Stop'
    foreach ($record in Get-ClipRecord -Config $Config) {
        if ($record.Transfer.Action -ne 'Intake') { continue }
        if (![string]::Equals($record.SourcePath, $record.Path, 'Ordinal')) { throw 'The original recorder path changed.' }
        if (!(Test-RecordingScope -Config $Config -Path $record.SourcePath -File $File -Folder $Folder)) { continue }
        $child = [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($record.SourcePath))
        if ((Get-RecordingAccess $Config.Recordings $child) -ne 'Allow') {
            @{ Status = 'Busy'; Reason = 'Approval'; Record = $null }
            continue
        }
        if ($Guard) {
            $allowed = & $Guard $record
            if ($allowed -isnot [bool] -or !$allowed) { break }
        }
        if ($record.Transfer.Mode -eq 'Move' -and (Test-RecordingProtected -Config $Config -Id $record.Id)) {
            @{ Status = 'Protected'; Record = $null }
            continue
        }
        if (Test-MissingIntake $Config $record) {
            @{ Status = 'Busy'; Reason = 'Missing'; Record = $null }
            continue
        }
        if ([IO.File]::Exists($record.Path)) {
            if (!(Get-RecordingSample $record.Path)) {
                @{ Status = 'Busy'; Record = $null }
                continue
            }
            if ((Get-ClipFingerprint -Config $Config -Path $record.Path) -cne $record.Id) {
                @{ Status = 'Busy'; Reason = 'Changed'; Record = $null }
                continue
            }
        }
        if ($PSCmdlet.ShouldProcess($record.Id, 'Resume intake')) {
            $repaired = Complete-RecordingTransfer $Config $record 'Intake'
            @{ Status = 'Imported'; Record = $repaired }
        }
    }
}
