function Import-ClipRecording {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [Parameter(Mandatory)][Collections.IDictionary]$Recording,
        [ValidateSet('Copy', 'Move')][string]$Mode = $Config.Recordings.IntakeMode
    )

    if ($Recording.Status -ne 'Ready' -or $Mode -notin 'Copy', 'Move') {
        throw 'Use a ready recording and a valid intake mode.'
    }
    $info = Get-RecordingInfo -Config $Config -Path $Recording.Path
    if (!$info -or $info.Game -cne $Recording.Game -or $info.SavedAt -cne $Recording.SavedAt) {
        throw 'Scan the approved folder again before intake.'
    }
    $sample = Get-RecordingSample $info.Path
    if (!$sample -or $sample.Size -ne $Recording.Size -or $sample.LastWriteTicks -ne $Recording.LastWriteTicks) {
        return @{ Status = 'Busy'; Record = $null }
    }

    $id = Get-ClipFingerprint -Config $Config -Path $info.Path
    $existing = Get-ClipRecord -Config $Config -Id $id
    if ($existing) { return @{ Status = 'Duplicate'; Record = $existing } }
    if ($Mode -eq 'Move' -and (Test-RecordingProtected -Config $Config -Id $id)) {
        return @{ Status = 'Protected'; Record = $null }
    }
    if (!$PSCmdlet.ShouldProcess($id, "$Mode the recording into the library")) { return }

    $record = Initialize-Recording $id $info.Path $info.Game $info.SavedAt 'Recorder'
    $record.SourcePath = $record.Path
    $record.Status = 'Importing'
    Initialize-RecordingTransfer $Config $record 'Intake' $Mode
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

    foreach ($record in Get-ClipRecord -Config $Config) {
        if ($record.Transfer.Action -ne 'Intake') { continue }
        if ($record.SourcePath -cne $record.Path) { throw 'The original recorder path changed.' }
        if (!(Test-RecordingScope -Config $Config -Path $record.SourcePath -File $File -Folder $Folder)) { continue }
        if ($Guard) {
            $allowed = & $Guard $record
            if ($allowed -isnot [bool] -or !$allowed) { break }
        }
        if ($record.Transfer.Mode -eq 'Move' -and (Test-RecordingProtected -Config $Config -Id $record.Id)) {
            @{ Status = 'Protected'; Record = $null }
            continue
        }
        if ([IO.File]::Exists($record.Path) -and !(Get-RecordingSample $record.Path)) {
            @{ Status = 'Busy'; Record = $null }
            continue
        }
        if ($PSCmdlet.ShouldProcess($record.Id, 'Resume intake')) {
            $repaired = Complete-RecordingTransfer $Config $record 'Intake'
            @{ Status = 'Imported'; Record = $repaired }
        }
    }
}
