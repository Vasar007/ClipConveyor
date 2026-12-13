#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    New-ClipGoldManifest -Config $config -AcknowledgeEmpty
    $expected = @{
        partial = 'unfinished copy changed'
        target = 'final copy differs'
        source = 'source changed'
    }
    foreach ($case in 'partial', 'target', 'source', 'complete') {
        $path = [IO.Path]::Combine($paths.Library, "$case.mp4")
        $bytes = [byte[]]::new(2MB + 1)
        $bytes[0] = [byte]$case[0]
        if ($case -eq 'complete') { $bytes[1] = 1 }
        [IO.File]::WriteAllBytes($path, $bytes)
        $raw = Register-ClipRecording -Config $config -Path $path -Game Arena -SavedAt '2040-04-12T08:30:00+02:00'
        $raw.RawDecision = 'Archive'
        & (Get-Module Recordings) {
            param($settings, $file, $keepHash)
            Initialize-RecordingTransfer $settings $file 'Archive' 'Move'
            if ($keepHash) {
                $file.Transfer.Hash = Get-RecordingHash $file.Path
                Write-RecordingState $settings $file
            }
        } $config $raw ($case -ne 'complete')

        $stage = $raw.Transfer.Target
        if ($case -in 'partial', 'complete') {
            $stage = [IO.Path]::Combine($paths.Archive, ".clip-$($raw.Transfer.Token).part")
        }
        [IO.File]::Copy($path, $stage)
        if ($case -eq 'complete') {
            $done = Invoke-ClipCleanup -Config $config -Id $raw.Id
            Assert-Recording ($done.Status -eq 'Archived' -and ![IO.File]::Exists($stage) -and
                [IO.File]::Exists($done.Record.Path)) 'A valid stopped copy left an orphan.'
            continue
        }

        # This byte is outside both fingerprint samples.
        $bytes[1MB] = 1
        $damaged = if ($case -eq 'source') { $path } else { $stage }
        [IO.File]::WriteAllBytes($damaged, $bytes)
        Assert-RecordingError { Invoke-ClipCleanup -Config $config -Id $raw.Id } $expected[$case]
        Assert-Recording ([IO.File]::Exists($path) -and [IO.File]::Exists($stage)) 'A bad hash changed the surviving files.'
    }
}
finally { Remove-RecordingFixture $config }

'Copy recovery tests passed.'
