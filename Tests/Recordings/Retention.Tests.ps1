#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    New-ClipGoldManifest -Config $config -AcknowledgeEmpty
    $record = Add-FixtureRecord $config 'old'
    $id = $record.Id
    $ago = [DateTimeOffset]::UtcNow.AddDays(-2).ToString('o')
    $record.Candidates = @(@{ Id = 'p'; Decision = 'Pending' }, @{ Id = 'd'; Decision = 'Drop'; Actor = 'Owner' })
    $record.CandidatesAt = $ago
    $null = Save-ClipRecord -Config $config -Record $record
    $young = Invoke-ClipCleanup -Config $config -Id $id -Expire { throw 'Too early.' }
    Assert-Recording ($young.Status -eq 'Skipped') 'The default age must keep recent candidates.'
    $config.Recordings.RetentionDays = 1
    $empty = Add-FixtureRecord $config 'no-moments'
    $empty.CandidatesAt = $ago
    $null = Save-ClipRecord -Config $config -Record $empty
    $ignored = Invoke-ClipCleanup -Config $config -Id $empty.Id
    Assert-Recording ($ignored.Status -eq 'Skipped' -and [IO.File]::Exists($empty.Path)) 'A batch date alone cannot start retention.'
    $uncut = Invoke-ClipCleanup -Config $config -Id $id -Expire { throw 'No share copy.' }
    Assert-Recording ($uncut.Status -eq 'Pending') 'An unfinished batch cannot expire.'

    $record.Candidates[0].SharePath = Write-FixtureFile "$($paths.Work)/Media/review.mp4" 'review'
    $record.CandidatesAt = $null
    $null = Save-ClipRecord -Config $config -Record $record
    $waiting = Invoke-ClipCleanup -Config $config -Id $id
    Assert-Recording ($waiting.Status -eq 'Skipped') 'A share without a batch date cannot expire.'
    $record.CandidatesAt = $ago
    $record.RawDecision = 'Keep'
    $null = Save-ClipRecord -Config $config -Record $record
    $keep = Invoke-ClipCleanup -Config $config -Id $id
    Assert-Recording ($keep.Status -eq 'Skipped') 'Retention ignored Keep.'
    $record.RawDecision = $null
    $record.Candidates[1].Decision = 'Post'
    $null = Save-ClipRecord -Config $config -Record $record
    $posted = Invoke-ClipCleanup -Config $config -Id $id
    Assert-Recording ($posted.Status -eq 'Skipped') 'A Post must prevent retention.'
    $record.Candidates[1].Decision = 'Drop'
    $null = Save-ClipRecord -Config $config -Record $record
    $config.Recordings.RetentionEnabled = $false
    $off = Invoke-ClipCleanup -Config $config -Id $id -Expire { throw 'Disabled.' }
    Assert-Recording ($off.Status -eq 'Skipped') 'Retention ignored its switch.'
    $config.Recordings.RetentionEnabled = $true
    $archive = $paths.Archive
    $paths.Archive = "$archive/offline"
    $offline = Invoke-ClipCleanup -Config $config -Id $id -Expire { throw 'Offline.' }
    Assert-Recording ($offline.Status -eq 'Unavailable') 'A configured offline archive cannot fall back to quarantine.'
    $paths.Archive = $archive

    foreach ($expire in @($null, { $false }, { 'true' })) {
        $blocked = Invoke-ClipCleanup -Config $config -Id $id -Expire $expire
        $still = Get-ClipRecord -Config $config -Id $id
        Assert-Recording ($blocked.Status -eq 'Pending' -and $still.Candidates[0].Decision -eq 'Pending' -and
            [IO.File]::Exists($record.Path)) 'A missing or stale response closed a review.'
    }

    $preview = Invoke-ClipCleanup -Config $config -Id $id -DryRun -Expire { throw 'Preview sent an update.' }
    Assert-Recording ($preview.Status -eq 'Planned') 'The preview omitted a due recording.'
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $key)
            function Complete-RecordingTransfer { throw 'Stop after expiry.' }
            Invoke-ClipCleanup -Config $settings -Id $key -Expire {
                param($current)
                return $current.Candidates[0].Decision -eq 'Pending' -and [IO.File]::Exists($current.Path)
            }
        } $config $id
    } 'Stop after expiry'
    $closed = Get-ClipRecord -Config $config -Id $id
    Assert-Recording ($closed.Transfer.Action -eq 'Archive' -and
        $closed.Candidates[0].Decision -eq 'Expired' -and $closed.Candidates[1].Decision -eq 'Drop' -and
        [IO.File]::Exists($record.Path)) 'The decision must reach disk before the file moves.'
    $config.Recordings.RetentionDays = 30
    $delayed = Invoke-ClipCleanup -Config $config -Id $id -Expire { throw 'Duplicate expiry.' }
    Assert-Recording ($delayed.Status -eq 'Skipped' -and [IO.File]::Exists($record.Path)) 'A longer age must still hold a file that has not moved.'
    $config.Recordings.RetentionDays = 1
    $paths.Archive = ''
    $paused = Invoke-ClipCleanup -Config $config -Id $id -Expire { throw 'Duplicate expiry.' }
    Assert-Recording ($paused.Status -eq 'Unavailable' -and [IO.File]::Exists($record.Path)) 'A pending archive changed to quarantine.'
    $paths.Archive = $archive
    $done = Invoke-ClipCleanup -Config $config -Id $id -Expire { throw 'Duplicate expiry.' }
    Assert-Recording ($done.Status -eq 'Archived' -and [IO.File]::Exists($done.Record.Path)) 'Retention did not resume after expiry.'

    $moved = Add-FixtureRecord $config 'moved'
    $moved.CandidatesAt = $ago
    $moved.Candidates = @(@{ Id = 'done'; Decision = 'Drop' })
    $null = Save-ClipRecord -Config $config -Record $moved
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $key)
            function Write-RecordingEvent { throw 'Before archive log.' }
            Invoke-ClipCleanup -Config $settings -Id $key -Expire { $true }
        } $config $moved.Id
    } 'Before archive log'
    $config.Recordings.RetentionDays = 30
    $recovered = Invoke-ClipCleanup -Config $config -Id $moved.Id -Expire { throw 'Already authorized.' }
    Assert-Recording ($recovered.Status -eq 'Archived' -and !$recovered.Record.Transfer -and
        [IO.File]::ReadAllText($recovered.Record.Path) -ceq 'moved') 'A new age left a completed archive move pending.'
    $config.Recordings.RetentionDays = 1

    $paths.Archive = ''
    $volume = Add-FixtureRecord $config 'volume'
    $volume.CandidatesAt = $ago
    $volume.Candidates = @(@{ Id = 'open'; Decision = 'Pending'; SharePath = $record.Candidates[0].SharePath })
    $null = Save-ClipRecord -Config $config -Record $volume
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $key)
            function Test-RecordingVolume { return $false }
            Invoke-ClipCleanup -Config $settings -Id $key -Expire { throw 'Expiry ran too soon.' }
        } $config $volume.Id
    } 'same volume'
    Assert-Recording ((Get-ClipRecord -Config $config -Id $volume.Id).Candidates[0].Decision -eq 'Pending') 'A wrong volume closed a review.'
    $dropped = Add-FixtureRecord $config 'dropped'
    $dropped.CandidatesAt = $ago
    $dropped.Candidates = @(@{ Id = 'd'; Decision = 'Drop' })
    $null = Save-ClipRecord -Config $config -Record $dropped
    $config.Recordings.RemovalEnabled = $false
    $disabled = Invoke-ClipCleanup -Config $config -Id $dropped.Id
    Assert-Recording ($disabled.Status -eq 'Skipped' -and [IO.File]::Exists($dropped.Path)) 'Retention bypassed the removal switch.'
    $config.Recordings.RemovalEnabled = $true
    $noProof = Invoke-ClipCleanup -Config $config -Id $dropped.Id
    Assert-Recording ($noProof.Status -eq 'Pending' -and [IO.File]::Exists($dropped.Path)) 'An all-Drop batch bypassed the service.'
    $calls = [Collections.Generic.List[string]]::new()
    $held = Invoke-ClipCleanup -Config $config -Id $dropped.Id -Expire {
        param($item)
        $calls.Add($item.Id)
        return $true
    }
    Assert-Recording ($calls.Count -eq 1 -and $calls[0] -eq $dropped.Id -and
        $held.Record.Candidates[0].Decision -eq 'Drop') 'Each retention move needs one service decision. Keep prior Drops.'
    Assert-Recording ($held.Status -eq 'Quarantined' -and [IO.File]::Exists($held.Record.Path)) 'Without an archive, retention must use quarantine.'

    $expired = Add-FixtureRecord $config 'expired'
    $expired.CandidatesAt = $ago
    $expired.Candidates = @(@{ Id = 'e'; Decision = 'Expired' })
    $null = Save-ClipRecord -Config $config -Record $expired
    $refused = Invoke-ClipCleanup -Config $config -Id $expired.Id -Expire {
        param($item)
        $calls.Add($item.Id)
        return $false
    }
    Assert-Recording ($calls.Count -eq 2 -and $calls[1] -eq $expired.Id -and $refused.Status -eq 'Pending' -and
        [IO.File]::Exists($expired.Path)) 'Local expiry cannot overrule a newer choice.'
}
finally { Remove-RecordingFixture $config }

'Retention tests passed.'
