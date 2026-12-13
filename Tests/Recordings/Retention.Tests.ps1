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
            function Initialize-RecordingTransfer { throw 'Stop after expiry.' }
            Invoke-ClipCleanup -Config $settings -Id $key -Expire {
                param($current)
                return $current.Candidates[0].Decision -eq 'Pending' -and [IO.File]::Exists($current.Path)
            }
        } $config $id
    } 'Stop after expiry'
    $closed = Get-ClipRecord -Config $config -Id $id
    Assert-Recording ($closed.Candidates[0].Decision -eq 'Expired' -and $closed.Candidates[1].Decision -eq 'Drop' -and
        [IO.File]::Exists($record.Path)) 'The decision must reach disk before the file moves.'
    $done = Invoke-ClipCleanup -Config $config -Id $id -Expire { throw 'Duplicate expiry.' }
    Assert-Recording ($done.Status -eq 'Archived' -and [IO.File]::Exists($done.Record.Path)) 'Retention did not resume after expiry.'

    $paths.Archive = ''
    $dropped = Add-FixtureRecord $config 'dropped'
    $dropped.CandidatesAt = $ago
    $dropped.Candidates = @(@{ Id = 'd'; Decision = 'Drop' })
    $null = Save-ClipRecord -Config $config -Record $dropped
    $held = Invoke-ClipCleanup -Config $config -Id $dropped.Id
    Assert-Recording ($held.Status -eq 'Quarantined' -and [IO.File]::Exists($held.Record.Path)) 'Without an archive, retention must use quarantine.'
}
finally { Remove-RecordingFixture $config }

'Retention tests passed.'
