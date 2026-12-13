#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    New-ClipGoldManifest -Config $config -AcknowledgeEmpty
    foreach ($point in 'before', 'after') {
        $raw = Add-FixtureRecord $config $point
        $raw.RawDecision = 'Archive'
        $null = Save-ClipRecord -Config $config -Record $raw
        Assert-RecordingError {
            & (Get-Module Recordings) {
                param($settings, $key, $stop)
                $append = Get-Command Write-RecordingEvent
                $afterAppend = $stop -eq 'after'
                function Write-RecordingEvent {
                    if ($afterAppend) { & $append @args }
                    throw 'Interrupt log.'
                }
                Invoke-ClipCleanup -Config $settings -Id $key
            } $config $raw.Id $point
        } 'Interrupt log'
        $null = Invoke-ClipCleanup -Config $config -Id $raw.Id
        $logs = @(Get-Content -LiteralPath "$($paths.Work)/Recordings/moves.jsonl" |
            ConvertFrom-Json | Where-Object Id -EQ $raw.Id)
        $saved = Get-ClipRecord -Config $config -Id $raw.Id
        Assert-Recording ($logs.Count -eq 1 -and $logs[0].Action -eq 'Archive' -and
            $saved.Status -eq 'Archived' -and [IO.File]::Exists($saved.Path)) 'A restart lost or duplicated a move event.'
    }

    $config.Recordings.Allow = @('Arena')
    $config.Recordings.StabilitySeconds = 0
    $unfinished = foreach ($n in 1, 2) {
        $source = Write-FixtureFile "$($paths.Recorder)/Arena/Arena 2041.02.01 - 15.00.00.0$n.DVR.mp4" "piece$n"
        $key = Get-ClipFingerprint -Config $config -Path $source
        $ready = Find-ClipRecording -Config $config -File $source
        Assert-RecordingError {
            & (Get-Module Recordings) {
                param($settings, $file)
                function Write-RecordingEvent { throw 'Before intake log.' }
                Import-ClipRecording -Config $settings -Recording $file
            } $config $ready
        } 'Before intake log'
        Get-ClipRecord -Config $config -Id $key
    }
    $log = Join-Path $paths.Work 'Recordings/moves.jsonl'
    [IO.File]::AppendAllText($log, '{"Operation":"' + $unfinished[0].Transfer.Token + '","Id":')
    $batch = @(Repair-ClipIntake -Config $config)
    $last = @(Get-Content -LiteralPath $log -Tail 2 | ConvertFrom-Json)
    Assert-Recording ($batch.Count -eq 2 -and $batch.Status -notcontains 'Busy' -and
        $last.Id -contains $unfinished[0].Id -and $last.Id -contains $unfinished[1].Id) 'A cut log line blocked the next move.'

    $record = Add-FixtureRecord $config 'disconnect'
    $record.RawDecision = 'Archive'
    $null = Save-ClipRecord -Config $config -Record $record
    $mark = @{ Attempted = $false }
    $target = [IO.Path]::GetFullPath("$($paths.Archive)/Arena/2040/04/12/disconnect.mp4")
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $key, $destination, $probe)
            $probe.Target = $destination
            $hashFile = Get-Command Get-RecordingHash
            function Get-RecordingHash {
                param($Path)
                if ($Path -ceq $probe.Original -and [IO.File]::Exists($probe.Target)) {
                    $probe.Attempted = $true
                    [IO.File]::Move($probe.Target, $probe.Target + '.held')
                }
                & $hashFile $Path
            }
            $probe.Original = (Get-ClipRecord -Config $settings -Id $key).Path
            Invoke-ClipCleanup -Config $settings -Id $key
        } $config $record.Id $target $mark
    } '"Move"|"OpenRead"|changed|differs|lost its destination'
    Assert-Recording ($mark.Attempted -and [IO.File]::ReadAllText($record.Path) -ceq 'disconnect') 'The source disappeared when the archive changed.'

    $swap = Add-FixtureRecord $config 'swap'
    $swap.RawDecision = 'Archive'
    $null = Save-ClipRecord -Config $config -Record $swap
    $hook = @{ Original = $swap.Path; Attempted = $false }
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $key, $loader)
            $swapProbe = $loader
            $hashFile = Get-Command Get-RecordingHash
            function Get-RecordingHash {
                param($Path)
                $hash = & $hashFile $Path
                if ($Path -cne $swapProbe.Original -and !$Path.EndsWith('.part')) {
                    $swapProbe.Attempted = $true
                    [IO.File]::Move($swapProbe.Original, $swapProbe.Original + '.saved')
                    [IO.File]::WriteAllText($swapProbe.Original, 'replacement')
                }
                return $hash
            }
            Invoke-ClipCleanup -Config $settings -Id $key
        } $config $swap.Id $hook
    } '"Move"|changed|differs'
    Assert-Recording ($hook.Attempted -and [IO.File]::Exists($swap.Path)) 'The final compare removed a replacement.'
}
finally { Remove-RecordingFixture $config }

'Interruption tests passed.'
