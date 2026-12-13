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
}
finally { Remove-RecordingFixture $config }

'Recycle tests passed.'
