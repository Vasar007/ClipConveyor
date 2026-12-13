#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"
Protect-FixtureBin

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $rules = $config.Recordings
    New-ClipGoldManifest -Config $config -AcknowledgeEmpty

    $record = Add-FixtureRecord $config 'review'
    $id = $record.Id
    $record.Duration = 40
    $record.RawDecision = 'Remove'
    $record.Candidates = @(
        @{ Id = 'a'; Decision = 'Post'; Start = 4; End = 11 }
        @{ Id = 'b'; Decision = 'Pending'; Start = 12; End = 24 }
    )
    $null = Save-ClipRecord -Config $config -Record $record
    $early = Invoke-ClipCleanup -Config $config -Id $id
    Assert-Recording ($early.Status -eq 'Pending') 'A raw choice cannot bypass an open candidate.'
    $record.Candidates[1].Decision = 'Drop'
    $record.Candidates[1].DropReason = 'raw decision'
    $null = Save-ClipRecord -Config $config -Record $record
    $missing = Invoke-ClipCleanup -Config $config -Id $id -VerifyOutput { $true }
    Assert-Recording ($missing.Status -eq 'Unverified') 'An approved clip needs both outputs.'
    $post = $record.Candidates[0]
    $post.SharePath = Write-FixtureFile "$($paths.Work)/Media/share.mp4" 'share'
    $post.TrimPath = Write-FixtureFile "$($paths.Library)/Arena/2040/04/12/trim.mp4" 'trim'
    $null = Save-ClipRecord -Config $config -Record $record
    foreach ($probe in @($null, { $false }, { 'true' }, { $true; $true })) {
        $blocked = Invoke-ClipCleanup -Config $config -Id $id -VerifyOutput $probe
        Assert-Recording ($blocked.Status -eq 'Unverified' -and [IO.File]::Exists($record.Path)) 'Missing or invalid duration proof allowed removal.'
    }

    $trim = $post.TrimPath
    $post.TrimPath = $record.Path
    $null = Save-ClipRecord -Config $config -Record $record
    $same = Invoke-ClipCleanup -Config $config -Id $id -VerifyOutput { $true }
    Assert-Recording ($same.Status -eq 'Unverified') 'The raw file cannot stand in for its trim.'
    $post.TrimPath = $trim
    $post.End = 41
    $null = Save-ClipRecord -Config $config -Record $record
    $outside = Invoke-ClipCleanup -Config $config -Id $id -VerifyOutput { $true }
    Assert-Recording ($outside.Status -eq 'Unverified') 'Approval accepted an interval beyond the recording.'
    $post.End = 11
    $null = Save-ClipRecord -Config $config -Record $record
    $player = [IO.File]::OpenRead($record.Path)
    try { $busy = Invoke-ClipCleanup -Config $config -Id $id -VerifyOutput { throw 'File busy.' } }
    finally { $player.Dispose() }
    Assert-Recording ($busy.Status -eq 'Pending' -and !(Get-ClipRecord -Config $config -Id $id).Transfer) 'A locked raw file started a move.'

    $rules.RemovalEnabled = $false
    $disabled = Invoke-ClipCleanup -Config $config -Id $id -VerifyOutput { $true }
    Assert-Recording ($disabled.Status -eq 'Skipped') 'Removal ignored its switch.'
    $rules.RemovalEnabled = $true
    $removed = Invoke-ClipCleanup -Config $config -Id $id -VerifyOutput {
        param($item)
        return $item.Id -eq 'a' -and $item.End - $item.Start -eq 7
    }
    $held = $removed.Record
    Assert-Recording ($removed.Status -eq 'Quarantined' -and [IO.Path]::GetDirectoryName($held.Path) -eq $paths.Quarantine -and
        [IO.File]::Exists($held.Path) -and ![IO.File]::Exists($record.Path)) 'An approved removal must move only the raw file to quarantine.'
    Assert-Recording ([IO.File]::Exists($post.SharePath) -and [IO.File]::Exists($post.TrimPath)) 'Cleanup deleted an approved output.'

    $rules.QuarantineDays = 1
    $young = Invoke-ClipCleanup -Config $config -Id $id -VerifyOutput { $true }
    Assert-Recording ($young.Status -eq 'Skipped' -and [IO.File]::Exists($held.Path)) 'Recycle used the recording date instead of the quarantine date.'
    & (Get-Module Recordings) {
        param($settings, $file)
        $file.QuarantinedAt = [DateTimeOffset]::UtcNow.AddDays(-2).ToString('o')
        Write-RecordingState $settings $file
    } $config $held

    $held.RawDecision = 'Keep'
    $null = Save-ClipRecord -Config $config -Record $held
    $keep = Invoke-ClipCleanup -Config $config -Id $id -DryRun
    Assert-Recording ($keep.Status -eq 'Skipped') 'A later Keep must stop recycling.'
    $held.RawDecision = 'Remove'
    $null = Save-ClipRecord -Config $config -Record $held
    $rules.RemovalEnabled = $false
    $off = Invoke-ClipCleanup -Config $config -Id $id -Interactive -VerifyOutput { $true }
    Assert-Recording ($off.Status -eq 'Skipped') 'The removal switch must stop recycling.'
    $rules.RemovalEnabled = $true
    $bin = [IO.Path]::Combine($paths.Work, 'recycled')
    $results = @(& (Get-Module Recordings) {
        param($settings, $key, $binPath)
        Assert-RecordingPath $binPath -Root $settings.Setup.Paths.Work
        function Invoke-RecordingRecycle {
            param($Path)
            [IO.File]::Move($Path, $binPath)
            return $true
        }
        if ((Get-Command Invoke-RecordingRecycle).ScriptBlock.File -cne $PSCommandPath) { throw 'Missing test double.' }
        Invoke-ClipCleanup -Config $settings -Id $key -VerifyOutput { $true }
        Invoke-ClipCleanup -Config $settings -Id $key -Interactive -VerifyOutput { $true }
    } $config $id $bin)
    Assert-Recording ($results[0].Status -eq 'Pending' -and $results[1].Status -eq 'Recycled' -and
        [IO.File]::ReadAllText($bin) -ceq 'review') 'Only an interactive pass can recycle an old recording.'

    $blank = Add-FixtureRecord $config 'empty'
    $idle = Invoke-ClipCleanup -Config $config -Id $blank.Id
    Assert-Recording ($idle.Status -eq 'Skipped') 'A recording with no candidate must wait.'
    $blank.RawDecision = 'Archive'
    $null = Save-ClipRecord -Config $config -Record $blank
    $dry = Invoke-ClipCleanup -Config $config -Id $blank.Id -DryRun
    Assert-Recording ($dry.Status -eq 'Planned' -and $dry.Action -eq 'Archive' -and [IO.File]::Exists($blank.Path) -and
        ![IO.Directory]::GetFileSystemEntries($paths.Archive).Length) 'The preview wrote to the archive.'
    $archive = $paths.Archive
    $paths.Archive = "$archive/offline"
    $offline = Invoke-ClipCleanup -Config $config -Id $blank.Id
    Assert-Recording ($offline.Status -eq 'Unavailable' -and [IO.File]::Exists($blank.Path) -and
        ![IO.Directory]::Exists($paths.Archive)) 'An offline archive must leave the recording in place.'
    $paths.Archive = $archive
    $taken = Write-FixtureFile "$archive/Arena/2040/04/12/empty.mp4" 'existing'
    $archived = Invoke-ClipCleanup -Config $config -Id $blank.Id
    $path = [IO.Path]::GetFullPath("$archive/Arena/2040/04/12/empty_1.mp4")
    Assert-Recording ($archived.Status -eq 'Archived' -and $archived.Record.Path -ceq $path -and
        [IO.File]::ReadAllText($path) -ceq 'empty' -and [IO.File]::ReadAllText($taken) -ceq 'existing') 'Archive lost the layout or overwrote a file.'
    $archived.Record.RawDecision = 'Remove'
    $null = Save-ClipRecord -Config $config -Record $archived.Record
    $held = Invoke-ClipCleanup -Config $config -Id $blank.Id
    Assert-Recording ($held.Record.Location -eq 'ArchiveQuarantine' -and
        [IO.Path]::GetDirectoryName($held.Record.Path) -eq [IO.Path]::Combine($archive, '.quarantine')) 'An archived file left its volume.'
    & (Get-Module Recordings) {
        param($settings, $file)
        $file.QuarantinedAt = [DateTimeOffset]::UtcNow.AddDays(-2).ToString('o')
        Write-RecordingState $settings $file
    } $config $held.Record
    $remote = Invoke-ClipCleanup -Config $config -Id $blank.Id -Interactive
    Assert-Recording ($remote.Status -eq 'Pending' -and [IO.File]::Exists($held.Record.Path)) 'Remote recycling must wait.'
}
finally { Remove-RecordingFixture $config }

'Cleanup tests passed.'
