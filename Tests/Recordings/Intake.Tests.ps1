#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $config.Recordings.Allow = @('Event')
    $config.Recordings.GameMap = @{ Event = 'Arena' }
    $config.Recordings.StabilitySeconds = 0

    $folder = "$($paths.Recorder)/Event"
    $name = 'Event 2041.01.01 - 01.40.05.01.DVR.mp4'
    $source = Write-FixtureFile "$folder/$name" 'original'
    $item = Find-ClipRecording -Config $config
    $before = (Get-FileHash -LiteralPath $source).Hash
    Assert-RecordingError { Import-ClipRecording -Config $config -Recording $item } 'manifest'
    Assert-Recording ([IO.File]::Exists($source)) 'Move needs explicit protection.'

    $day = "$($paths.Library)/Arena/2040/12/31"
    $taken = Write-FixtureFile "$day/$name" 'prior output'
    $result = Import-ClipRecording -Config $config -Recording $item -Mode Copy
    $record = $result.Record
    $expected = [IO.Path]::GetFullPath("$day/Event 2041.01.01 - 01.40.05.01.DVR_1.mp4")
    Assert-Recording ($result.Status -eq 'Imported' -and $record.Path -ceq $expected) 'Intake chose a wrong game, day or suffix.'
    Assert-Recording ([IO.File]::ReadAllText($taken) -ceq 'prior output') 'Intake replaced an existing file.'
    Assert-Recording ((Get-FileHash -LiteralPath $source).Hash -eq $before -and
        (Get-FileHash -LiteralPath $expected).Hash -eq $before) 'Copy mode changed the source or the copy.'
    $record.Status = 'Reviewed'
    $null = Save-ClipRecord -Config $config -Record $record
    $new = [IO.Path]::GetFullPath("$folder/Event 2041.01.01 - 03.00.00.00.DVR.mp4")
    [IO.File]::Move($source, $new)
    $again = Find-ClipRecording -Config $config -File $new
    $duplicate = Import-ClipRecording -Config $config -Recording $again -Mode Copy
    Assert-Recording ($duplicate.Status -eq 'Duplicate' -and $duplicate.Record.Status -eq 'Reviewed') 'A renamed input triggered another cut.'

    New-ClipGoldManifest -Config $config -AcknowledgeEmpty
    [IO.File]::AppendAllText($new, 'changed')
    $busy = Import-ClipRecording -Config $config -Recording $again
    Assert-Recording ($busy.Status -eq 'Busy' -and [IO.File]::Exists($new)) 'A stale scan allowed movement.'
    $ready = Find-ClipRecording -Config $config -File $new
    $lock = [IO.File]::Open($new, 'Open', 'ReadWrite', 'None')
    try { $busy = Import-ClipRecording -Config $config -Recording $ready }
    finally { $lock.Dispose() }
    Assert-Recording ($busy.Status -eq 'Busy') 'A new lock after the scan must stop intake.'
    $config.Recordings.Skip = @('Event')
    Assert-RecordingError { Import-ClipRecording -Config $config -Recording $ready } 'approved'
    $config.Recordings.Skip = @()
    $moved = Import-ClipRecording -Config $config -Recording $ready
    $next = [IO.Path]::GetFullPath("$($paths.Library)/Arena/2041/01/01/$([IO.Path]::GetFileName($new))")
    Assert-Recording ($moved.Record.Path -ceq $next -and $moved.Record.SourcePath -ceq $new -and
        ![IO.File]::Exists($new) -and [IO.File]::ReadAllText($next) -ceq 'originalchanged') 'Move lost data or the source path.'
    $events = @(Get-Content -LiteralPath "$($paths.Work)/Recordings/moves.jsonl" | ConvertFrom-Json)
    Assert-Recording ($events.Count -eq 2 -and $events[0].Suffix -eq 1 -and $events[1].Mode -eq 'Move') 'The log lost a move or a collision.'
}
finally { Remove-RecordingFixture $config }

'Intake tests passed.'
