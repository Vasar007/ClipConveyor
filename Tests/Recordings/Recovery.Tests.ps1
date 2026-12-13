#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $config.Recordings.Allow = @('Arena')
    $config.Recordings.StabilitySeconds = 0
    New-ClipGoldManifest -Config $config -AcknowledgeEmpty
    $folder = [IO.Path]::Combine($paths.Recorder, 'Arena')
    $source = Write-FixtureFile "$folder/Arena 2041.02.01 - 10.00.00.01.DVR.mp4" 'first'
    $ready = Find-ClipRecording -Config $config -File $source
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $file)
            function Test-RecordingVolume { return $false }
            function Write-RecordingCopy { throw 'Target full.' }
            Import-ClipRecording -Config $settings -Recording $file
        } $config $ready
    } 'Target full'
    $pending = Get-ClipRecord -Config $config
    Assert-RecordingError { Save-ClipRecord -Config $config -Record $pending } 'pending transfer'
    Assert-Recording ($pending.Transfer.Action -eq 'Intake' -and !$pending.Transfer.Rename -and
        [IO.File]::Exists($source) -and ![IO.File]::Exists($pending.Transfer.Target)) 'A full target lost the source or intent.'

    $calls = [Collections.Generic.List[string]]::new()
    $guard = { param($entry) $calls.Add($entry.SourcePath); return $false }
    $none = @(Repair-ClipIntake -Config $config -Folder 'Other' -Guard $guard)
    Assert-Recording (!$none.Count -and !$calls.Count) 'A scoped repair touched a different folder.'
    $none = @(Repair-ClipIntake -Config $config -File $source -Guard $guard)
    Assert-Recording (!$none.Count -and $calls.Count -eq 1 -and $calls[0] -ceq $source -and
        [IO.File]::Exists($source)) 'Repair ignored the guard.'
    $hold = [IO.File]::OpenRead($source)
    try { $busy = Repair-ClipIntake -Config $config -File $source }
    finally { $hold.Dispose() }
    Assert-Recording ($busy.Status -eq 'Busy' -and [IO.File]::Exists($source)) 'Repair moved a locked file.'
    $repaired = Repair-ClipIntake -Config $config -Folder $folder -Guard { $true }
    Assert-Recording ($repaired.Status -eq 'Imported' -and ![IO.File]::Exists($source) -and
        [IO.File]::ReadAllText($repaired.Record.Path) -ceq 'first') 'The verified copy did not resume.'

    $next = Write-FixtureFile "$folder/Arena 2041.02.01 - 10.00.00.02.DVR.mp4" 'second'
    $ready = Find-ClipRecording -Config $config -File $next
    $id = Get-ClipFingerprint -Config $config -Path $next
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $file)
            $writeState = Get-Command Write-RecordingState
            function Write-RecordingState {
                param($Config, $Record, [switch]$CreateOnly)
                if (!$Record.Transfer) { throw 'Stop after rename.' }
                & $writeState $Config $Record -CreateOnly:$CreateOnly
            }
            Import-ClipRecording -Config $settings -Recording $file
        } $config $ready
    } 'Stop after rename'
    $pending = Get-ClipRecord -Config $config -Id $id
    Assert-Recording (![IO.File]::Exists($next) -and [IO.File]::Exists($pending.Transfer.Target)) 'The test must stop after the rename.'
    $config.Recordings.GameMap = @{ Arena = 'Later' }
    $config.Recordings.CutoffHour = 12
    $done = Repair-ClipIntake -Config $config -File $next
    Assert-Recording ($done.Record.Path -ceq $pending.Transfer.Target -and !$done.Record.Transfer -and
        $done.Record.SourcePath -ceq $next) 'Repair ignored a missing original.'
    Assert-Recording (@(Repair-ClipIntake -Config $config).Count -eq 0) 'A repeated repair did work twice.'

    $record = $done.Record
    $stamp = [DateTime]::UtcNow.Date.AddDays(-50)
    [IO.File]::SetLastWriteTimeUtc($record.Path, $stamp)
    $record.RawDecision = 'Archive'
    $null = Save-ClipRecord -Config $config -Record $record
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $key)
            $readHash = Get-Command Get-RecordingHash
            function Get-RecordingHash {
                param($Path)
                if ($Path.EndsWith('.part')) { return 'mismatch' }
                & $readHash -Path $Path
            }
            Invoke-ClipCleanup -Config $settings -Id $key
        } $config $id
    } 'copy differs'
    $state = Get-ClipRecord -Config $config -Id $id
    $target = $state.Transfer.Target
    Assert-Recording (![IO.File]::Exists($target) -and [IO.File]::Exists($state.Path)) 'A failed compare published a copy or removed the original.'

    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $key, $publishedFile)
            Assert-RecordingPath $publishedFile -Root $settings.Setup.Paths.Archive
            $readHash = Get-Command Get-RecordingHash
            function Get-RecordingHash {
                param($Path)
                if ($Path -ceq $publishedFile) { throw 'Stop before source removal.' }
                & $readHash -Path $Path
            }
            Invoke-ClipCleanup -Config $settings -Id $key
        } $config $id $target
    } 'Stop before source removal'
    Assert-Recording ([IO.File]::Exists($target) -and [IO.File]::Exists($state.Path)) 'The source disappeared before the final compare.'
    $completed = Invoke-ClipCleanup -Config $config -Id $id
    Assert-Recording ([IO.File]::GetLastWriteTimeUtc($target) -eq $stamp) 'The copy reset the recording age.'
    Assert-Recording ($completed.Status -eq 'Archived' -and $completed.Record.Path -ceq $target -and
        ![IO.File]::Exists($state.Path) -and [IO.File]::ReadAllText($target) -ceq 'second') 'Repair lost the source or wrote a second archive copy.'
}
finally { Remove-RecordingFixture $config }

'Recovery tests passed.'
