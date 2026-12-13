#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $random = [Random]::new(103)
    & (Get-Module Recordings) {
        param($directory, $generator, $mustThrow)
        foreach ($index in 1..16) {
            $name = "set [$index]-$($generator.Next())"
            $inside = [IO.Path]::Combine($directory, $name, 'file.bin')
            Assert-RecordingPath $inside -Root $directory
            $sibling = [IO.Path]::Combine($directory + $name, 'file.bin')
            $escape = [IO.Path]::Combine($directory, '..', $name)
            & $mustThrow { Assert-RecordingPath $sibling -Root $directory } 'inside'
            & $mustThrow { Assert-RecordingPath $escape -Root $directory } 'relative'
        }
        & $mustThrow { Assert-RecordingPath ('\??\' + $directory) } 'absolute'
    } $paths.Work $random ${function:Assert-RecordingError}

    New-ClipGoldManifest -Config $config -AcknowledgeEmpty
    foreach ($operation in 'state', 'json', 'hash', 'event') {
        foreach ($side in 'before', 'after') {
            $raw = Add-FixtureRecord $config "$operation-$side"
            $raw.RawDecision = 'Archive'
            $null = Save-ClipRecord -Config $config -Record $raw
            $digest = (Get-FileHash -LiteralPath $raw.Path).Hash
            $point = "$operation-$side"
            Assert-RecordingError {
                & (Get-Module Recordings) {
                    param($settings, $key, $breakPoint)
                    $savedCommands = @{}
                    foreach ($name in 'Write-RecordingJson', 'Write-RecordingState', 'Get-RecordingHash', 'Write-RecordingEvent') {
                        $savedCommands[$name] = Get-Command $name
                    }
                    $stopAt = $breakPoint
                    function Write-RecordingJson {
                        param($Path, $Value, [switch]$CreateOnly)
                        if ($stopAt -eq 'json-before') { throw 'Stop point.' }
                        & $savedCommands['Write-RecordingJson'] $Path $Value -CreateOnly:$CreateOnly
                        if ($stopAt -eq 'json-after') { throw 'Stop point.' }
                    }
                    function Write-RecordingState {
                        param($Config, $Record, [switch]$CreateOnly)
                        if ($stopAt -eq 'state-before') { throw 'Stop point.' }
                        & $savedCommands['Write-RecordingState'] $Config $Record -CreateOnly:$CreateOnly
                        if ($stopAt -eq 'state-after') { throw 'Stop point.' }
                    }
                    function Get-RecordingHash {
                        if ($stopAt -eq 'hash-before') { throw 'Stop point.' }
                        & $savedCommands['Get-RecordingHash'] @args
                        if ($stopAt -eq 'hash-after') { throw 'Stop point.' }
                    }
                    function Write-RecordingEvent {
                        if ($stopAt -eq 'event-before') { throw 'Stop point.' }
                        & $savedCommands['Write-RecordingEvent'] @args
                        if ($stopAt -eq 'event-after') { throw 'Stop point.' }
                    }
                    Invoke-ClipCleanup -Config $settings -Id $key
                } $config $raw.Id $point
            } 'Stop point'

            $target = [IO.Path]::Combine($paths.Archive, 'Arena', '2040', '04', '12', "$point.mp4")
            $survivor = if ([IO.File]::Exists($raw.Path)) { $raw.Path } else { $target }
            Assert-Recording ((Get-FileHash -LiteralPath $survivor).Hash -eq $digest) "Lost bytes at $point."
            $done = Invoke-ClipCleanup -Config $config -Id $raw.Id
            $rows = @(Get-Content -LiteralPath "$($paths.Work)/Recordings/moves.jsonl" |
                ConvertFrom-Json | Where-Object Id -EQ $raw.Id)
            Assert-Recording ($done.Status -eq 'Archived' -and !$done.Record.Transfer -and $rows.Count -eq 1 -and
                ![IO.File]::Exists($raw.Path) -and (Get-FileHash -LiteralPath $target).Hash -eq $digest) "Recovery failed at $point."
        }
    }
    $partials = @(Get-ChildItem -LiteralPath $paths.Archive -Filter '*.part' -File -Force -Recurse)
    Assert-Recording (!$partials.Count) 'A recoverable error left a partial copy.'
}
finally { Remove-RecordingFixture $config }

'Path and restart properties passed.'
