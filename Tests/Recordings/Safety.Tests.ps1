#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $record = Add-FixtureRecord $config 'reference'
    $id = $record.Id
    $record.RawDecision = 'Remove'
    $null = Save-ClipRecord -Config $config -Record $record
    Assert-RecordingError { Invoke-ClipCleanup -Config $config -Id $id } 'manifest'
    $null = Write-FixtureFile $paths.GoldManifest '{"Version":1,"Entries":[]}'
    Assert-RecordingError { Invoke-ClipCleanup -Config $config -Id $id } 'acknowledgment'
    [IO.File]::Delete($paths.GoldManifest)
    $rawList = Write-FixtureFile "$($paths.Work)/files.txt" $record.Path
    $row = @{ raw = $record.Path; game = $record.Game; start = 2; end = 5 }
    $gold = Write-FixtureFile "$($paths.Work)/clips.json" (ConvertTo-Json -InputObject @($row))
    New-ClipGoldManifest -Config $config -RawListPath $rawList -GoldPath $gold
    $protected = Invoke-ClipCleanup -Config $config -Id $id
    Assert-Recording ($protected.Status -eq 'Protected' -and [IO.File]::Exists($record.Path)) 'A raw decision moved a protected file.'

    $config.Recordings.Allow = @('Arena')
    $config.Recordings.StabilitySeconds = 0
    $copy = Write-FixtureFile "$($paths.Recorder)/Arena/Arena 2041.02.01 - 01.01.01.00.DVR.mp4" 'reference'
    $isolated = New-RecordingFixture
    try {
        $isolated.Recordings = $config.Recordings
        $isolated.Setup.Paths.Recorder = $paths.Recorder
        $isolated.Setup.Paths.GoldManifest = $paths.GoldManifest
        $item = Find-ClipRecording -Config $isolated -File $copy
        $guard = Import-ClipRecording -Config $isolated -Recording $item
        Assert-Recording ($guard.Status -eq 'Protected' -and [IO.File]::Exists($copy)) 'A renamed protected file moved during intake.'
    }
    finally { Remove-RecordingFixture $isolated }

    $record.RawDecision = $null
    $record.Candidates = @(@{ Decision = 'Pending'; SharePath = Write-FixtureFile "$($paths.Work)/Media/share.mp4" 'share' })
    $record.CandidatesAt = [DateTimeOffset]::UtcNow.AddDays(-31).ToString('o')
    $null = Save-ClipRecord -Config $config -Record $record
    $keep = Invoke-ClipCleanup -Config $config -Id $id -Expire { throw 'A protected file cannot expire.' }
    Assert-Recording ($keep.Status -eq 'Protected') 'Retention ignored protection.'

    $unrelated = Add-FixtureRecord $config 'target'
    $unrelated.RawDecision = 'Remove'
    $null = Save-ClipRecord -Config $config -Record $unrelated
    $quarantine = $paths.Quarantine
    $paths.Quarantine = $paths.Library
    Assert-RecordingError { Invoke-ClipCleanup -Config $config -Id $unrelated.Id } 'separate'
    $paths.Quarantine = $quarantine
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $key)
            function Test-RecordingVolume { return $false }
            Invoke-ClipCleanup -Config $settings -Id $key
        } $config $unrelated.Id
    } 'same volume'
    Assert-Recording ([IO.File]::Exists($unrelated.Path)) 'Quarantine crossed a volume.'
    $link = [IO.Path]::Combine($paths.Work, 'redirect')
    $kind = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $kind -Path $link -Target $paths.Archive
    try {
        $paths.Quarantine = [IO.Path]::Combine($link, 'unexpected')
        Assert-RecordingError { Invoke-ClipCleanup -Config $config -Id $unrelated.Id } 'link'
        Assert-Recording (![IO.Directory]::Exists("$($paths.Archive)/unexpected")) 'Cleanup followed a link.'
    }
    finally {
        $paths.Quarantine = $quarantine
        Remove-Item -LiteralPath $link -Force
    }

    [IO.File]::WriteAllText($unrelated.Path, 'change')
    Assert-RecordingError { Invoke-ClipCleanup -Config $config -Id $unrelated.Id } 'changed'
    Assert-Recording ([IO.File]::ReadAllText($unrelated.Path) -ceq 'change') 'A stale decision moved replacement content.'
    $other = Add-FixtureRecord $config 'other'
    $other.RawDecision = 'Archive'
    $null = Save-ClipRecord -Config $config -Record $other
    $gitFile = Write-FixtureFile "$($paths.Archive)/Arena/.git" 'gitdir: unavailable'
    Assert-RecordingError { Invoke-ClipCleanup -Config $config -Id $other.Id } 'Git'
    Assert-Recording ([IO.File]::Exists($other.Path)) 'A nested worktree received a recording.'
    [IO.File]::Delete($gitFile)
    foreach ($subdirectory in 'objects', 'refs') {
        $null = [IO.Directory]::CreateDirectory("$($paths.Archive)/Arena/$subdirectory")
    }
    $head = Write-FixtureFile "$($paths.Archive)/Arena/HEAD" 'ref: refs/heads/example'
    Assert-RecordingError { Invoke-ClipCleanup -Config $config -Id $other.Id } 'Git'
    Assert-Recording ([IO.File]::Exists($other.Path)) 'A bare repository received a recording.'
    [IO.File]::Delete($head)
    [IO.File]::WriteAllText($paths.GoldManifest, '{"Version":1,"Entries":[{}]}')
    Assert-RecordingError { Invoke-ClipCleanup -Config $config -Id $other.Id } 'Invalid gold'
    Assert-Recording ([IO.File]::Exists($other.Path)) 'Archive ignored damage to the manifest.'
}
finally { Remove-RecordingFixture $config }

'Safety tests passed.'
