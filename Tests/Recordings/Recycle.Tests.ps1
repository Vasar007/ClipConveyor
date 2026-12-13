#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"
Protect-FixtureBin

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $gold = Add-FixtureRecord $config 'protected'
    $rawList = Write-FixtureFile "$($paths.Work)/raw.txt" $gold.Path
    $row = @{ raw = $gold.Path; game = $gold.Game; start = 1; end = 5 }
    $labels = Write-FixtureFile "$($paths.Work)/labels.json" (ConvertTo-Json -InputObject @($row))
    New-ClipGoldManifest -Config $config -RawListPath $rawList -GoldPath $labels

    $raw = Add-FixtureRecord $config 'swap'
    $raw.Duration = 12
    $raw.RawDecision = 'Remove'
    $raw.Candidates = @(@{
        Decision = 'Post'
        Start = 2
        End = 10
        SharePath = Write-FixtureFile "$($paths.Work)/Media/share.mp4" 'share'
        TrimPath = Write-FixtureFile "$($paths.Library)/trim.mp4" 'trim'
    })
    $null = Save-ClipRecord -Config $config -Record $raw
    $held = (Invoke-ClipCleanup -Config $config -Id $raw.Id -VerifyOutput { $true }).Record
    & (Get-Module Recordings) {
        param($settings, $file)
        $file.QuarantinedAt = [DateTimeOffset]::UtcNow.AddDays(-20).ToString('o')
        Write-RecordingState $settings $file
    } $config $held

    $held.RawDecision = 'Archive'
    $null = Save-ClipRecord -Config $config -Record $held
    $archive = Invoke-ClipCleanup -Config $config -Id $raw.Id -Interactive -VerifyOutput { $true }
    Assert-Recording ($archive.Status -eq 'Skipped') 'An Archive choice must block the bin.'
    $held.RawDecision = 'Remove'
    $null = Save-ClipRecord -Config $config -Record $held

    $previous = $paths.GoldManifest
    $alternate = Join-Path $paths.Work 'late-protection.json'
    $row.raw = $held.Path
    $null = Write-FixtureFile $rawList $held.Path
    $null = Write-FixtureFile $labels (ConvertTo-Json -InputObject @($row))
    $paths.GoldManifest = $alternate
    New-ClipGoldManifest -Config $config -RawListPath $rawList -GoldPath $labels
    $paths.GoldManifest = $previous
    $watch = @{ NewManifest = $alternate; Calls = 0 }
    $protected = & (Get-Module Recordings) {
        param($settings, $key, $switchState)
        $late = $switchState
        function Invoke-RecordingRecycle {
            $late.Calls++
            return $false
        }
        if ((Get-Command Invoke-RecordingRecycle).ScriptBlock.File -cne $PSCommandPath) { throw 'Missing test double.' }
        Invoke-ClipCleanup -Config $settings -Id $key -Interactive -VerifyOutput {
            $settings.Setup.Paths.GoldManifest = $late.NewManifest
            return $true
        }
    } $config $raw.Id $watch
    $paths.GoldManifest = $previous
    Assert-Recording ($protected.Status -eq 'Protected' -and !$watch.Calls -and
        [IO.File]::Exists($held.Path)) 'Protection added during the probe must prevent recycling.'

    $attempt = @{ Path = $held.Path; Replacement = $gold.Path; BinCalls = 0 }
    $cancelled = & (Get-Module Recordings) {
        param($settings, $key)
        function Invoke-RecordingRecycle { return $false }
        if ((Get-Command Invoke-RecordingRecycle).ScriptBlock.File -cne $PSCommandPath) { throw 'Missing test double.' }
        Invoke-ClipCleanup -Config $settings -Id $key -Interactive -VerifyOutput { $true }
    } $config $raw.Id
    Assert-Recording ($cancelled.Status -eq 'Pending' -and [IO.File]::Exists($held.Path)) 'Cancellation counted as a recycle.'
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $key, $probe)
            Assert-RecordingPath $probe.Path -Root $settings.Setup.Paths.Quarantine
            function Invoke-RecordingRecycle {
                $probe.BinCalls++
                return $true
            }
            if ((Get-Command Invoke-RecordingRecycle).ScriptBlock.File -cne $PSCommandPath) { throw 'Missing test double.' }
            Invoke-ClipCleanup -Config $settings -Id $key -Interactive -VerifyOutput {
                [IO.File]::Copy($probe.Replacement, $probe.Path, $true)
                return $true
            }
        } $config $raw.Id $attempt
    } 'changed'
    Assert-Recording ($attempt.BinCalls -eq 0 -and [IO.File]::ReadAllText($held.Path) -ceq 'protected') 'A protected replacement reached the bin.'

    [IO.File]::WriteAllText($held.Path, 'swap')
    foreach ($phase in 'before', 'after') {
        Assert-RecordingError {
            & (Get-Module Recordings) {
                param($settings, $key, $step)
                $moveToBin = $step -eq 'after'
                function Invoke-RecordingRecycle {
                    param($Path)
                    if ($moveToBin) { [IO.File]::Move($Path, $Path + '.held') }
                    throw 'Interrupt recycle.'
                }
                if ((Get-Command Invoke-RecordingRecycle).ScriptBlock.File -cne $PSCommandPath) { throw 'Missing test double.' }
                Invoke-ClipCleanup -Config $settings -Id $key -Interactive -VerifyOutput { $true }
            } $config $raw.Id $phase
        } 'Interrupt recycle'
    }
    $retry = & (Get-Module Recordings) {
        param($settings, $key)
        function Invoke-RecordingRecycle { throw 'Duplicate bin call.' }
        if ((Get-Command Invoke-RecordingRecycle).ScriptBlock.File -cne $PSCommandPath) { throw 'Missing test double.' }
        Invoke-ClipCleanup -Config $settings -Id $key -Interactive -VerifyOutput { $true }
    } $config $raw.Id
    Assert-Recording ($retry.Status -eq 'Unverified' -and [IO.File]::ReadAllText($held.Path + '.held') -ceq 'swap') 'The retry assumed a recycle result.'

    foreach ($fault in 'still-present', 'no-receipt', 'state-failure') {
        $extra = Add-FixtureRecord $config $fault
        $extra.RawDecision = 'Remove'
        $null = Save-ClipRecord -Config $config -Record $extra
        $aged = (Invoke-ClipCleanup -Config $config -Id $extra.Id).Record
        & (Get-Module Recordings) {
            param($settings, $file)
            $file.QuarantinedAt = [DateTimeOffset]::UtcNow.AddDays(-20).ToString('o')
            Write-RecordingState $settings $file
        } $config $aged
        $run = {
            & (Get-Module Recordings) {
                param($settings, $key, $injected)
                $faultAt = $injected
                $persist = Get-Command Write-RecordingState
                function Write-RecordingState {
                    param($Config, $Record)
                    if ($faultAt -eq 'state-failure' -and $Record.Location -eq 'Recycled') { throw 'Final state failed.' }
                    & $persist $Config $Record
                }
                function Invoke-RecordingRecycle {
                    param($Path)
                    if ($faultAt -ne 'still-present') { [IO.File]::Move($Path, $Path + '.held') }
                    return $faultAt -ne 'no-receipt'
                }
                if ((Get-Command Invoke-RecordingRecycle).ScriptBlock.File -cne $PSCommandPath) { throw 'Missing test double.' }
                Invoke-ClipCleanup -Config $settings -Id $key -Interactive
            } $config $extra.Id $fault
        }
        if ($fault -ne 'state-failure') {
            $unknown = & $run
            $events = @(Get-Content -LiteralPath "$($paths.Work)/Recordings/moves.jsonl" |
                ConvertFrom-Json | Where-Object { $_.Id -eq $extra.Id -and $_.Action -eq 'Recycle' })
            Assert-Recording ($unknown.Status -eq 'Unverified' -and !$events.Count -and
                [IO.File]::Exists($aged.Path) -eq ($fault -eq 'still-present')) "Conflicting receipt accepted at $fault."
            continue
        }

        Assert-RecordingError -Action $run -Pattern 'Final state failed'
        $eventLog = Join-Path $paths.Work 'Recordings/moves.jsonl'
        $logText = [IO.File]::ReadAllText($eventLog)
        $intent = (Get-ClipRecord -Config $config -Id $extra.Id).RecycleIntent
        [IO.File]::WriteAllText($eventLog, '{"Operation":"' + $intent + '","Id":')
        $cut = Invoke-ClipCleanup -Config $config -Id $extra.Id -Interactive
        Assert-Recording ($cut.Status -eq 'Unverified') 'A cut log line cannot prove a recycle.'
        [IO.File]::WriteAllText($eventLog, $logText.Replace($extra.Id, $gold.Id))
        $wrong = Invoke-ClipCleanup -Config $config -Id $extra.Id -Interactive
        Assert-Recording ($wrong.Status -eq 'Unverified') 'A receipt for another recording allowed completion.'
        [IO.File]::WriteAllText($eventLog, $logText)
        [IO.File]::Copy($aged.Path + '.held', $aged.Path)
        $present = Invoke-ClipCleanup -Config $config -Id $extra.Id -Interactive
        Assert-Recording ($present.Status -eq 'Unverified' -and [IO.File]::Exists($aged.Path)) 'A receipt ignored a restored file.'
        [IO.File]::Delete($aged.Path)
        $done = Invoke-ClipCleanup -Config $config -Id $extra.Id -Interactive
        $again = Invoke-ClipCleanup -Config $config -Id $extra.Id -Interactive
        $events = @(Get-Content -LiteralPath "$($paths.Work)/Recordings/moves.jsonl" |
            ConvertFrom-Json | Where-Object { $_.Id -eq $extra.Id -and $_.Action -eq 'Recycle' })
        Assert-Recording ($done.Status -eq 'Recycled' -and $again.Status -eq 'Skipped' -and $events.Count -eq 1) 'The logged bin receipt did not recover once.'
    }
}
finally { Remove-RecordingFixture $config }

'Recycle tests passed.'
