#Requires -Version 7.4

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$source = "$PSScriptRoot/../../Sources/Pipeline/Usage.ps1"
. $source

function Assert-UsageRejection {
    param([string] $Work, [string] $Message)

    $failure = & "$PSHOME/pwsh" -NoLogo -NoProfile -NonInteractive -Command {
        param($scriptPath, $workPath)
        . $scriptPath
        $settings = @{ Setup = @{ Paths = @{ Work = $workPath } } }
        Write-ClipUsage -Config $settings -Role PC -Step Run -Result Complete
    } -Args $source, $Work 2>&1
    if ($LASTEXITCODE -eq 0 -or "$failure" -notlike "*$Message*") {
        throw "The writer did not reject the unsafe path. Expected $Message."
    }
}

$root = [IO.Directory]::CreateTempSubdirectory('clip-usage-')
$work = [IO.Path]::Combine($root.FullName, 'work')
$folder = [IO.Path]::Combine($work, 'Pipeline')
$config = @{ Setup = @{ Paths = @{ Work = $work } }; Judge = @{ MaxBudgetUsd = 1.75 } }
try {
    $empty = Get-ClipUsageReport -Config $config
    $service = Get-ClipUsageReport -Config @{ Setup = $config.Setup }
    Write-ClipTapUsage -Config $config -Role Service -Events @()
    if ($empty -isnot [hashtable] -or $empty.LongEstimateUsd -ne 1.75 -or
        $null -ne $service.LongEstimateUsd -or [IO.Directory]::Exists($work)) {
        throw 'An empty report must give the judge estimate without a write.'
    }

    $candidate = @{ Id = 'private-clip'; Start = 3.5; End = 23.75; Caption = 'private-caption' }
    $raw = @{
        Id = 'private-raw'
        Game = 'private-game'
        Size = 6000000000
        Candidates = @($candidate)
        Path = 'private-path'
        Transcript = 'private-speech'
    }
    $metrics = @{
        InputTokens = 145
        OutputTokens = 63
        CostUsd = 0.23
        OverTokenBudget = $true
        Extra = 'private-extra'
    }
    $common = @{ Config = $config; Role = 'PC'; Raw = $raw }
    $output = Write-ClipUsage @common -Step Judge -Result Ready -Metrics $metrics -Seconds 2.5
    if ($null -ne $output) { throw 'The step writer returned a value.' }
    $file = [IO.Directory]::GetFiles($folder, '*.jsonl')[0]
    $first = [IO.File]::ReadAllText($file)
    $judge = ConvertFrom-Json -InputObject $first -AsHashtable
    $game = 'B471A09783973D760B905548BAEA7385CBCBD6795702462332B7888EDAC16419'
    if ($judge.Game -cne $game -or $judge.RawId -notmatch '^[A-F0-9]{64}$' -or
        $judge.Size -ne 6000000000 -or $judge.InputTokens -ne 145 -or $judge.OutputTokens -ne 63 -or
        -not $judge.OverTokenBudget -or $first -notmatch 'T[0-9:.]+[+-][0-9]{2}:[0-9]{2}"') {
        throw 'The log lost the game key, raw key, byte size, token counts, budget flag or time zone.'
    }

    $raw.Candidates = @()
    Write-ClipUsage @common -Step Share -Result Post -Candidate $candidate -Metrics @{ Size = 575 } -Seconds 1
    $share = ConvertFrom-Json -InputObject ([IO.File]::ReadAllLines($file)[1]) -AsHashtable
    if ($share.LengthSeconds -ne 20.25 -or $share.Size -ne 575 -or $share.CandidateId -notmatch '^[A-F0-9]{64}$') {
        throw 'The share needs its own size, clip duration and candidate key.'
    }
    Write-ClipUsage @common -Step Share -Result Ready -Metrics @{ CostUsd = 0.17 } -Seconds 1.75
    Write-ClipUsage -Config $config -Role PC -Step Judge -Result NothingFound -Raw @{ Id = 'private-second' }
    Write-ClipUsage -Config $config -Role PC -Step Run -Result Paused -Metrics @{ Pending = 5 }

    $earlier = ConvertFrom-Json -InputObject $first -AsHashtable
    $earlier.Time = [DateTimeOffset]::Parse('2001-03-15T12:00:00').ToString('o')
    $earlier.CostUsd = 0.06
    $earlier.Candidates = 0
    $march = [IO.Path]::Combine($folder, 'usage-2001-03.jsonl')
    [IO.File]::WriteAllText($march, (ConvertTo-Json -InputObject $earlier -Compress))

    $post = @{
        Id = 'private-post'
        Kind = 'Post'
        Game = $raw.Game
        Time = '2001-02-01T00:45:00+05:00'
        DelaySeconds = 12.5
        LengthSeconds = 20.25
        Text = 'private-text'
    }
    $drop = $post.Clone()
    $drop.Id = 'private-drop'
    $drop.Kind = 'Drop'
    $drop.Time = '2001-01-30T06:00:00+00:00'
    $drop.LengthSeconds = 32
    $other = $post.Clone()
    $other.Id = 'private-other'
    $other.Game = 'private-other-game'
    $unknown = $post.Clone()
    $unknown.Id = 'private-unknown'
    $unknown.Kind = 'private-action'
    $output = Write-ClipTapUsage -Config $config -Role Service -Events @($post, $post)
    if ($null -ne $output) { throw 'The tap writer returned a value.' }
    $snapshot = @($post, $drop, $other, $unknown)
    Write-ClipTapUsage -Config $config -Role PC -Events $snapshot
    Write-ClipTapUsage -Config $config -Role PC -Events $snapshot
    $february = [IO.Path]::Combine($folder, 'usage-2001-02.jsonl')
    $taps = [IO.File]::ReadAllLines($february)
    $tap = ConvertFrom-Json -InputObject $taps[0] -AsHashtable
    if ($taps.Count -ne 3 -or $tap.EventId -notmatch '^[A-F0-9]{64}$' -or
        $tap.Role -ne 'Service' -or $tap.DelaySeconds -ne 12.5 -or $tap.LengthSeconds -ne 20.25) {
        throw 'A repeat tap changed the monthly count or the original event.'
    }
    foreach ($path in [IO.Directory]::GetFiles($folder)) {
        if ([IO.File]::ReadAllText($path) -match 'private-') { throw 'The usage log leaked private text.' }
    }

    $report = Get-ClipUsageReport -Config $config
    $rates = $report.Games[$game]
    if ($report.Games.Count -ne 2 -or $rates.Post -ne 1 -or $rates.Drop -ne 1 -or $rates.PostRate -ne 0.5) {
        throw 'The Post rate must count each Post or Drop tap once per game.'
    }
    if ($report.ClipLengths.Count -ne 2 -or $report.ClipLengths['20.25'].Count -ne 2 -or
        $report.ClipLengths['32'].Share -ne (1 / 3)) {
        throw 'The clip length distribution must use only decisions.'
    }
    $day = $judge.Time.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
    $record = $report.Raws[$judge.RawId]
    if ($report.Raws.Count -ne 2 -or $record.Candidates -ne 1 -or $record.CostUsd -ne 0.46D -or
        $report.CostByDay[$day] -ne 0.40D -or $report.CostByDay['2001-03-15'] -ne 0.06D -or
        $report.StageSeconds.Share -ne 2.75 -or $report.Pending -ne 5) {
        throw 'The report lost a candidate count, cost, duration or pending count.'
    }

    $partial = '{"Time":"2001-02'
    [IO.File]::AppendAllText($february, $partial)
    $report = Get-ClipUsageReport -Config $config
    if ($report.Games[$game].Post -ne 1 -or -not [IO.File]::ReadAllText($february).EndsWith($partial)) {
        throw 'The report must ignore an incomplete last row without a write.'
    }
    $late = $post.Clone()
    $late.Id = 'private-late'
    Write-ClipTapUsage -Config $config -Role PC -Events @($post, $late)
    $repaired = [IO.File]::ReadAllLines($february)
    if ($repaired.Count -ne 4 -or (ConvertFrom-Json -InputObject $repaired[-1]).Result -ne 'Post') {
        throw 'A new tap must replace only the incomplete row.'
    }
    [IO.File]::WriteAllText($file, [IO.File]::ReadAllText($file).TrimEnd())
    Write-ClipUsage -Config $config -Role PC -Step Run -Result Complete -Metrics @{ Pending = 0 }
    $report = Get-ClipUsageReport -Config $config
    if ($report.Pending -ne 0 -or $report.Games[$game].Post -ne 2 -or [IO.File]::ReadAllLines($file).Count -ne 6) {
        throw 'A complete row without a newline must survive the next run. The latest run sets the backlog.'
    }

    Write-ClipUsage @common -Step Judge -Result Failed
    Write-ClipUsage @common -Step Judge -Result Failed -Metrics @{ InputTokens = 0; OutputTokens = 0; CostUsd = 0 }
    Write-ClipUsage @common -Step Judge -Result Failed -Metrics @{ InputTokens = 20; CostUsd = 0.03 }
    $failed = @([IO.File]::ReadAllLines($file) | ConvertFrom-Json | Where-Object Result -EQ Failed)
    if ($null -ne $failed[0].CostUsd -or $null -ne $failed[0].InputTokens -or
        $null -ne $failed[0].OutputTokens -or $failed[1].CostUsd -ne 0 -or
        $failed[1].OutputTokens -ne 0 -or $failed[2].CostUsd -ne 0.03 -or
        $failed[2].InputTokens -ne 20 -or $null -ne $failed[2].OutputTokens) {
        throw 'Missing usage must stay distinct from a reported zero and a partial charge.'
    }
    $report = Get-ClipUsageReport -Config $config
    if ($report.IncompleteUsage -ne 2 -or $report.CostByDay[$day] -ne 0.43D) {
        throw 'The report must flag incomplete usage and total known charges only.'
    }

    $writer = [IO.File]::Open($file, 'Open', 'ReadWrite', 'Read')
    try {
        $concurrent = Get-ClipUsageReport -Config $config
        if ($concurrent.IncompleteUsage -ne 2) { throw 'The report missed rows during a concurrent append.' }
    }
    finally { $writer.Dispose() }

    $target = [IO.Path]::Combine($root.FullName, 'unrelated')
    [IO.File]::WriteAllText($target, "keep`n")
    $linkedWork = [IO.Path]::Combine($root.FullName, 'linked')
    $null = [IO.Directory]::CreateDirectory("$linkedWork/Pipeline")
    $linkedFile = [IO.Path]::Combine($linkedWork, 'Pipeline', [IO.Path]::GetFileName($file))
    $null = New-Item -ItemType HardLink -Path $linkedFile -Target $target
    Assert-UsageRejection $linkedWork 'regular file'
    if ([IO.File]::ReadAllText($target) -cne "keep`n") { throw 'The writer changed a linked file.' }
    $aliasPath = [IO.Path]::Combine($root.FullName, 'alias')
    $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $linkType -Path $aliasPath -Target $work
    Assert-UsageRejection $aliasPath 'real directories'
    Write-Output 'Usage tests passed.'
}
finally {
    $temp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
    if ($root.Parent.FullName -eq $temp -and $root.Name.StartsWith('clip-usage-')) {
        Remove-Item -LiteralPath $root.FullName -Recurse -Force
    }
}
