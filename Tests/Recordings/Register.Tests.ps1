#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $first = Add-FixtureRecord $config 'first'
    $second = Add-FixtureRecord $config 'other'
    Assert-Recording ($first.Id -cne $second.Id) 'Different bytes of equal length must give different keys.'
    $content = [byte[]]::new(3MB)
    $edgePath = Join-Path $paths.Library 'edge.mp4'
    [IO.File]::WriteAllBytes($edgePath, $content)
    $key = Get-ClipFingerprint -Config $config -Path $edgePath
    $content[-1] = 1
    [IO.File]::WriteAllBytes($edgePath, $content)
    $last = Get-ClipFingerprint -Config $config -Path $edgePath
    $content[0] = 1
    [IO.File]::WriteAllBytes($edgePath, $content)
    $both = Get-ClipFingerprint -Config $config -Path $edgePath
    Assert-Recording ($key -ne $last -and $both -ne $last) 'The key must include both ends.'

    $first.Status = 'Reviewed'
    $first.Duration = 14.5
    $first.CandidatesAt = '2040-04-12T06:35:12.1234567Z'
    $first.Candidates = @(@{ Id = 'one'; Actor = 'Owner'; Decision = 'Drop'; Tags = @('single'); Notes = @() })
    $first.RawDecision = 'Keep'
    $first.Extra = @{ Active = $true; Attempts = 2; Label = $null }
    $saved = Save-ClipRecord -Config $config -Record $first
    Assert-Recording ($saved -is [hashtable]) 'Save must return one record.'
    $extraPath = Write-FixtureFile "$($paths.Library)/duplicate.mp4" 'first'
    $duplicate = Register-ClipRecording -Config $config -Path $extraPath -Game Arena -SavedAt $first.SavedAt
    Assert-Recording ($duplicate.Path -ceq $first.Path) 'A second copy took over a valid library path.'
    $new = [IO.Path]::GetFullPath("$($paths.Library)/renamed.mp4")
    [IO.File]::Move($first.Path, $new)
    [IO.File]::WriteAllText($first.Path, 'reuse')
    $same = Register-ClipRecording -Config $config -Path $new -Game Arena -SavedAt $first.SavedAt
    Assert-Recording ($same.Id -ceq $first.Id -and $same.Path -ceq $new) 'A rename must keep the original key.'
    $read = Get-ClipRecord -Config $config -Id $same.Id
    Assert-Recording ($read.Path -ceq $new -and $read.Status -eq 'Reviewed' -and $read.RawDecision -eq 'Keep') 'The rename lost the review.'
    Assert-Recording ($read.StartedAt -ceq '2040-04-12T08:29:45.5000000+02:00' -and $read.CandidatesAt -ceq $first.CandidatesAt) 'The save time marks the end.'
    Assert-Recording ($read.Candidates -is [array] -and $read.Candidates.Count -eq 1 -and $read.Candidates[0].Actor -eq 'Owner' -and
        $read.Candidates[0].Tags -is [array] -and $read.Candidates[0].Notes.Length -eq 0 -and
        $read.Extra.Active -and $read.Extra.Contains('Label')) 'The register lost decision data or extra fields.'
    Assert-Recording (@(Get-ClipRecord -Config $config).Count -eq 2) 'A rename created a second record.'
    Assert-RecordingError { Save-ClipRecord -Config $config -Record $first } 'location'
    foreach ($badChoice in @(('Rem' + [char]0xAD + 'ove'), $false, 0, 'Unknown')) {
        $read.RawDecision = $badChoice
        Assert-RecordingError { Save-ClipRecord -Config $config -Record $read } 'decision|fields'
    }
    $read.RawDecision = 'Keep'
    Assert-Recording ([IO.File]::ReadAllText($first.Path) -ceq 'reuse') 'Registration must preserve replacement content.'
    Assert-RecordingError { Get-ClipRecord -Config $config -Id '../outside' } 'key'
    Assert-RecordingError { Register-ClipRecording -Config $config -Path $new -Game '../unsafe' -SavedAt $first.SavedAt } 'safe'
    Assert-RecordingError { Register-ClipRecording -Config $config -Path $new -Game Arena -SavedAt '2040-04-12T08:30:00' } 'offset'
    $wrong = Write-FixtureFile "$($paths.Library)-other/sibling.mp4" 'sibling'
    Assert-RecordingError { Register-ClipRecording -Config $config -Path $wrong -Game Arena -SavedAt $first.SavedAt } 'inside'

    $read.Duration = [double]::NaN
    Assert-RecordingError { Save-ClipRecord -Config $config -Record $read } 'fields'
    $good = Get-ClipRecord -Config $config -Id $first.Id
    Assert-Recording ($good.Duration -eq 14.5) 'An invalid update replaced good state.'
    $good.Extra = ConvertFrom-Json '{"Tag":"one","tag":"two"}' -AsHashtable
    Assert-RecordingError { Save-ClipRecord -Config $config -Record $good } 'Duplicate'
    $good = Get-ClipRecord -Config $config -Id $first.Id
    Assert-Recording ($good.Extra.Active) 'A case collision overwrote readable state.'
    $state = [IO.Path]::Combine($paths.Work, 'Recordings', "$($first.Id).json")
    $good.Location = 'Lib' + [char]0xAD + 'rary'
    [IO.File]::WriteAllText($state, (ConvertTo-Json -InputObject $good -Depth 10))
    Assert-RecordingError { Get-ClipRecord -Config $config -Id $first.Id } 'fields'
    $good.Location = 'Library'
    $good.RawDecision = 'Rem' + [char]0xAD + 'ove'
    [IO.File]::WriteAllText($state, (ConvertTo-Json -InputObject $good -Depth 10))
    Assert-RecordingError { Get-ClipRecord -Config $config -Id $first.Id } 'decision|fields'
    [IO.File]::WriteAllText($state, '{"Id":"x","id":"y"}')
    Assert-RecordingError { Get-ClipRecord -Config $config -Id $first.Id } 'Duplicate'
}
finally { Remove-RecordingFixture $config }

'Register tests passed.'
