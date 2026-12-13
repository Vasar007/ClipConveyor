#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $config.Recordings.Allow = @('Arena')
    $config.Recordings.StabilitySeconds = 0
    $folder = [IO.Path]::Combine($paths.Recorder, 'Arena')
    $first = Write-FixtureFile "$folder/Arena 2041.02.01 - 11.00.00.00.DVR.mp4" 'first'
    $second = Write-FixtureFile "$folder/Arena 2041.02.01 - 12.00.00.00.DVR.mp4" 'second'
    $third = Write-FixtureFile "$folder/Arena 2041.02.01 - 13.00.00.00.DVR.mp4" 'reference'
    $changed = Write-FixtureFile "$folder/Arena 2041.02.01 - 14.00.00.00.DVR.mp4" 'changed'
    New-ClipGoldManifest -Config $config -AcknowledgeEmpty
    foreach ($item in Find-ClipRecording -Config $config) {
        Assert-RecordingError {
            & (Get-Module Recordings) {
                param($settings, $file)
                function Complete-RecordingTransfer { throw 'Stop at intent.' }
                Import-ClipRecording -Config $settings -Recording $file
            } $config $item
        } 'Stop at intent'
    }

    $calls = [Collections.Generic.List[string]]::new()
    $none = @(Repair-ClipIntake -Config $config -Guard {
        param($entry)
        $calls.Add($entry.Id)
        return $false
    })
    Assert-Recording (!$none.Count -and $calls.Count -eq 1) 'Guard refusal must stop the batch.'

    $config.Recordings.Skip = @('Arena')
    $skip = Repair-ClipIntake -Config $config -File $second
    Assert-Recording ($skip.Status -eq 'Busy' -and [IO.File]::Exists($second)) 'Repair ignored a new Skip.'
    $config.Recordings.Skip = @()
    $fileList = Write-FixtureFile "$($paths.Work)/files.txt" $third
    $clip = @{ raw = $third; game = 'Arena'; start = 1; end = 7 }
    $gold = Write-FixtureFile "$($paths.Work)/gold.json" (ConvertTo-Json -InputObject @($clip))
    $paths.GoldManifest = [IO.Path]::Combine($paths.Work, 'protected.json')
    New-ClipGoldManifest -Config $config -RawListPath $fileList -GoldPath $gold

    $renamed = [IO.Path]::Combine($folder, 'Arena 2041.02.01 - 11.05.00.00.DVR.mp4')
    [IO.File]::Move($first, $renamed)
    [IO.File]::WriteAllText($changed, 'replace')
    $secondKey = Get-ClipFingerprint -Config $config -Path $second
    $collision = (Get-ClipRecord -Config $config -Id $secondKey).Transfer.Target
    $null = Write-FixtureFile $collision 'another file'
    $repairs = @(Repair-ClipIntake -Config $config)
    $ok = @($repairs | Where-Object Status -EQ 'Imported')
    Assert-Recording ($repairs.Count -eq 4 -and $ok.Count -eq 1 -and $ok[0].Record.Id -eq $secondKey -and
        $repairs.Reason -contains 'Missing') 'A missing input stalled other repairs.'
    Assert-Recording ($repairs.Reason -contains 'Changed' -and [IO.File]::ReadAllText($changed) -ceq 'replace') 'A changed source stopped the queue.'
    Assert-Recording ($repairs.Status -contains 'Protected' -and [IO.File]::Exists($third)) 'Repair ignored new protection.'
    Assert-Recording ([IO.File]::ReadAllText($collision) -ceq 'another file' -and
        [IO.File]::ReadAllText($ok[0].Record.Path) -ceq 'second') 'Repair overwrote a file at a taken name.'
    $ready = Find-ClipRecording -Config $config -File $renamed
    $new = Import-ClipRecording -Config $config -Recording $ready
    Assert-Recording ($new.Status -eq 'Imported' -and $new.Record.SourcePath -ceq $renamed -and
        [IO.File]::ReadAllText($new.Record.Path) -ceq 'first') 'A missing pending source blocked a renamed recording.'

    $restored = $new.Record
    $restored.RawDecision = 'Remove'
    $null = Save-ClipRecord -Config $config -Record $restored
    $entry = (Invoke-ClipCleanup -Config $config -Id $restored.Id).Record
    [IO.File]::Move($entry.Path, $restored.Path)
    $back = Register-ClipRecording -Config $config -Path $restored.Path -Game $restored.Game -SavedAt $restored.SavedAt
    $held = Invoke-ClipCleanup -Config $config -Id $back.Id
    Assert-Recording ($back.Path -ceq $restored.Path -and $back.Location -eq 'Library' -and $held.Status -eq 'Skipped' -and
        [IO.File]::Exists($restored.Path)) 'A stale choice acted on a restored file.'

    $fromArchive = Add-FixtureRecord $config 'backup'
    $fromArchive.RawDecision = 'Archive'
    $null = Save-ClipRecord -Config $config -Record $fromArchive
    $inArchive = (Invoke-ClipCleanup -Config $config -Id $fromArchive.Id).Record
    $inArchive.RawDecision = 'Remove'
    $null = Save-ClipRecord -Config $config -Record $inArchive
    $remote = (Invoke-ClipCleanup -Config $config -Id $inArchive.Id).Record
    [IO.File]::Move($remote.Path, $fromArchive.Path)
    $request = @{ Config = $config; Path = $fromArchive.Path; Game = $fromArchive.Game; SavedAt = $fromArchive.SavedAt }
    $archive = $paths.Archive
    $paths.Archive = Join-Path $archive 'offline'
    Assert-RecordingError { Register-ClipRecording @request } 'archive'
    $paths.Archive = $archive
    $returned = Register-ClipRecording @request
    $safe = Invoke-ClipCleanup -Config $config -Id $returned.Id
    Assert-Recording ($safe.Status -eq 'Skipped' -and $safe.Record.Location -eq 'Library' -and $safe.Record.RestoreHold -and
        $safe.Record.Path -ceq $fromArchive.Path -and [IO.File]::Exists($fromArchive.Path)) 'A restore from the archive lost the file or hold.'

    $gone = Add-FixtureRecord $config 'gone'
    $gone.RawDecision = 'Archive'
    $null = Save-ClipRecord -Config $config -Record $gone
    [IO.File]::Delete($gone.Path)
    $loss = Invoke-ClipCleanup -Config $config -Id $gone.Id
    Assert-Recording ($loss.Status -eq 'Unavailable') 'A missing raw file must give a reportable result.'
    [IO.File]::WriteAllText($gone.Path, '')
    $empty = Invoke-ClipCleanup -Config $config -Id $gone.Id
    Assert-Recording ($empty.Status -eq 'Unavailable') 'An empty file is more than a temporary lock.'

    $waiting = Add-FixtureRecord $config 'waiting'
    $waiting.RawDecision = 'Archive'
    & (Get-Module Recordings) {
        param($settings, $file)
        Initialize-RecordingTransfer $settings $file 'Archive' 'Move'
    } $config $waiting
    $aside = $waiting.Path + '.aside'
    [IO.File]::Move($waiting.Path, $aside)
    $absent = Invoke-ClipCleanup -Config $config -Id $waiting.Id
    Assert-Recording ($absent.Status -eq 'Unavailable' -and $absent.Record.Transfer.Action -eq 'Archive') 'A missing pair lost the saved transfer.'
    [IO.File]::Move($aside, $waiting.Path)
    $resumed = Invoke-ClipCleanup -Config $config -Id $waiting.Id
    Assert-Recording ($resumed.Status -eq 'Archived' -and [IO.File]::Exists($resumed.Record.Path)) 'A restored source did not resume.'
}
finally { Remove-RecordingFixture $config }

'Repair tests passed.'
