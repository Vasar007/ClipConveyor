#requires -Version 7.4

$ErrorActionPreference = 'Stop'
$judge = Join-Path $PSScriptRoot '../../Sources/Judge'
Import-Module (Join-Path $judge 'Judge.psm1')
$config = @{ Judge = Get-Content -LiteralPath (Join-Path $judge 'Defaults.json') -Raw | ConvertFrom-Json -AsHashtable }
$raw = @{ Id = 'sample-a'; Game = 'Demo'; Duration = 200.25 }
$script:passed = 0

function Assert-Result($Condition, [string]$Case) {
    if ($Condition -isnot [bool] -or !$Condition) {
        throw "Candidates. Failed: 1, Passed: $script:passed, Total: $($script:passed + 1). $Case"
    }
    $script:passed++
}

function Assert-InvalidResult([string]$Case, [string]$Json, $Settings = $config) {
    $emitted = 0
    $reason = $null
    try {
        ConvertFrom-ClipJudgeResult -Json $Json -Raw $raw -Config $Settings *>&1 |
            ForEach-Object { $emitted++ }
    }
    catch {
        $reason = $_.Exception.Message
    }
    $rejected = [string]::Equals($reason, 'Invalid judge result.') -and $emitted -eq 0
    Assert-Result $rejected "Expected a clean rejection for $Case."
}

function ConvertTo-Answer([array]$Items) {
    ConvertTo-Json -InputObject @{ Candidates = $Items } -Compress -Depth 6
}

$before = ConvertTo-Json @($raw, $config) -Depth 8
$empty = ConvertFrom-ClipJudgeResult -Json '{"Candidates":[]}' -Raw $raw -Config $config
Assert-Result ($empty.Status -ceq 'NothingFound' -and $empty.Candidates -is [array] -and
    $empty.Candidates.Count -eq 0) 'An empty answer must return an empty array.'

$clip = @{
    Start = 2.25; End = 10.25; Score = 0.75
    Reason = 'Late goal'; Game = 'Demo'; Caption = 'A tie'; Tags = @('goal')
}
$json = ConvertTo-Answer $clip
$ready = ConvertFrom-ClipJudgeResult -Json $json -Raw $raw -Config $config
Assert-Result ($ready.Status -ceq 'Ready' -and $ready.Candidates -is [array] -and
    $ready.Candidates.Count -eq 1) 'A single candidate must stay in an array.'
foreach ($result in $empty, $ready) {
    Assert-Result ($result -is [hashtable] -and $result.OverTokenBudget -is [bool] -and
        !$result.OverTokenBudget) 'The result must be one hashtable with a false budget flag.'
    foreach ($field in 'CostUsd', 'InputTokens', 'OutputTokens') {
        Assert-Result ($result[$field] -is [ValueType] -and $result[$field] -isnot [bool] -and
            $result[$field] -eq 0) "An offline answer must report zero for $field."
    }
}
$item = $ready.Candidates[0]
foreach ($field in $clip.Keys) {
    Assert-Result ((ConvertTo-Json -InputObject $item[$field]) -ceq
        (ConvertTo-Json -InputObject $clip[$field])) "The candidate must preserve $field."
}
Assert-Result ($item.Decision -ceq 'Pending') 'A new candidate needs a decision.'
foreach ($field in 'Actor', 'SharePath', 'TrimPath') {
    Assert-Result ($item.Contains($field) -and $null -eq $item[$field]) "A new candidate must have a null $field."
}
Assert-Result ($item.Id -is [string] -and $item.Id -cmatch '\A[0-9a-fA-F]{1,32}\z') 'Expected a short hex ID.'

$first = $clip.Clone()
$first.Start = 0
$first.End = 5
$first.Score = 0
$first.Tags = @()
$last = $clip.Clone()
$last.Start = 80.25
$last.End = $raw.Duration
$last.Score = 1
$unicodeTag = "`u{00e9}clair`u{0663}"
$rareLetter = [char]::ConvertFromUtf32(0x20000)
$last.Tags = @('goal_2', $unicodeTag, $rareLetter)
$last.Caption = 'Finish #1'
$pair = ConvertTo-Answer @($first, $last)
$original = $raw + @{ Path = 'original.mp4' }
$bounds = ConvertFrom-ClipJudgeResult -Json $pair -Raw $original -Config $config
$short = $bounds.Candidates | Where-Object Start -EQ 0
$long = $bounds.Candidates | Where-Object End -EQ 200.25
Assert-Result ($bounds.Candidates.Count -eq 2 -and $short.End -eq 5 -and $short.Score -eq 0 -and
    $short.Tags -is [array] -and $short.Tags.Count -eq 0) 'The minimum length and zero score are valid.'
Assert-Result ($long.Start -eq 80.25 -and $long.Score -eq 1 -and $long.Tags -is [array] -and
    ($long.Tags -join ',') -ceq "goal_2,$unicodeTag,$rareLetter" -and
    $long.Caption -ceq 'Finish #1') 'Allow Unicode letters and plain number signs.'

Assert-Result ($short.Id -cne $long.Id) 'Different intervals need different IDs.'
$renamed = $raw + @{ Path = 'renamed.mp4' }
$reversed = ConvertFrom-ClipJudgeResult -Json (ConvertTo-Answer @($last, $first)) -Raw $renamed -Config $config
foreach ($candidate in $bounds.Candidates) {
    $match = $reversed.Candidates | Where-Object Start -EQ $candidate.Start
    Assert-Result ($candidate.Id -ceq $match.Id) 'Order and path must not affect IDs.'
}
$reworded = $json.Replace('A tie', 'We tied').Replace('2.25', '2.250')
$same = ConvertFrom-ClipJudgeResult -Json $reworded -Raw $raw -Config $config
Assert-Result ($same.Candidates[0].Id -ceq $item.Id) 'Caption and number formatting must not affect IDs.'
$other = $raw.Clone()
$other.Id = 'sample-b'
$separate = ConvertFrom-ClipJudgeResult -Json $json -Raw $other -Config $config
Assert-Result ($item.Id -cne $separate.Candidates[0].Id) 'Different recordings need different IDs.'
foreach ($edge in 'Start', 'End') {
    $shifted = $clip.Clone()
    $shifted[$edge] += 0.125
    $changed = ConvertFrom-ClipJudgeResult -Json (ConvertTo-Answer $shifted) -Raw $raw -Config $config
    Assert-Result ($item.Id -cne $changed.Candidates[0].Id) "The ID must depend on $edge."
}

$badAnswers = [ordered]@{
    'empty input' = ''
    'malformed JSON' = '{"Candidates":['
    'trailing text' = "$json extra"
    'multiple objects' = "$json$json"
    'trailing comma' = '{"Candidates":[],}'
    'comment' = '{"Candidates":/*none*/[]}'
    'root array' = "[$json]"
    'root null' = 'null'
    'missing array' = '{}'
    'null array' = '{"Candidates":null}'
    'scalar instead of an array' = '{"Candidates":"none"}'
    'single object' = '{"Candidates":' + (ConvertTo-Json $clip -Compress) + '}'
    'wrong case' = '{"candidates":[]}'
    'duplicate key' = '{"Candidates":[],"Candidates":[]}'
    'extra key' = '{"Candidates":[],"Status":"Ready"}'
    'null item' = '{"Candidates":[null]}'
    'nested item' = '{"Candidates":[[]]}'
    'scalar item' = '{"Candidates":[1]}'
    'extra field' = ConvertTo-Answer ($clip + @{ Decision = 'Approved' })
}
foreach ($case in $badAnswers.Keys) {
    Assert-InvalidResult $case $badAnswers[$case]
}

$badFields = [ordered]@{
    Start = '"2.25"', 'false', '[2.25]', '-0.01', '1e999', '-1e-29'
    End = '"10.25"', 'true', '[10.25]', '2', '7.249', '122.251', '1e999'
    Score = '"0.75"', 'true', '[0.75]', '-0.01', '1.01', '1e999', 'NaN', 'Infinity',
        '-1e-29', '1.00000000000000000000000000001'
    Caption = '""', '"  "', '42', '["goal"]', ('"' + ('c' * 513) + '"'),
        '"Late goal #extra!"', ('"#' + $rareLetter + '"'), '"A\nB"', '"A\u202EB"',
        '"Goal @example"', '"Visit https://example.invalid"', '"A\u2028B"',
        '"See example.gg/team"', '"Watch example.invalid/team"', '"A\u061CB"', '"\u200B"'
    Reason = '""', '"\t"', 'false', '["goal"]', ('"' + ('r' * 513) + '"'), '"A\nB"', '"A\u2066B"'
    Game = '"Other"', '"demo"', '["Demo"]', '42'
    Tags = '"goal"', '[null]', '[3]', '[["goal"]]', '[""]', '["#goal"]', '["42_"]',
        '["a b"]', '["goal!"]', '["goal\n"]', '["a","b","c","d","e","f"]', ('["' + ('a' * 257) + '"]')
}
foreach ($field in $badFields.Keys) {
    $missing = $clip.Clone()
    $missing.Remove($field)
    Assert-InvalidResult "missing $field" (ConvertTo-Answer $missing)
    $key = '"' + $field + '":'
    $pairText = $key + (ConvertTo-Json -InputObject $clip[$field] -Compress)
    Assert-InvalidResult "lowercase $field" ($json.Replace($key, $key.ToLowerInvariant()))
    Assert-InvalidResult "duplicate $field" ($json.Replace($pairText, "$pairText,$pairText"))
    $index = 0
    foreach ($value in @('null') + $badFields[$field]) {
        Assert-InvalidResult "$field case $index" ($json.Replace($pairText, $key + $value))
        $index++
    }
}

$joined = $clip.Clone()
$joined.Caption = [char]::ConvertFromUtf32(0x1F469) + [char]0x200D + [char]::ConvertFromUtf32(0x1F4BB)
$emoji = ConvertFrom-ClipJudgeResult -Json (ConvertTo-Answer $joined) -Raw $raw -Config $config
Assert-Result ($emoji.Candidates[0].Caption -ceq $joined.Caption) 'Keep a joiner inside a visible emoji.'

$outside = $last.Clone()
$outside.Start = 100
$outside.End = 200.26
Assert-InvalidResult 'a second candidate beyond the duration' (ConvertTo-Answer @($clip, $outside))
$duplicate = $clip.Clone()
$duplicate.Caption = 'Another caption'
Assert-InvalidResult 'a repeated interval' (ConvertTo-Answer @($clip, $duplicate))

$many = foreach ($number in 0..7) {
    $next = $clip.Clone()
    $next.Start += 12 * $number
    $next.End += 12 * $number
    $next
}
$limit = ConvertFrom-ClipJudgeResult -Json (ConvertTo-Answer $many[0..6]) -Raw $raw -Config $config
Assert-Result ($limit.Candidates.Count -eq 7) 'The target must allow seven candidates.'
Assert-InvalidResult 'eight candidates' (ConvertTo-Answer $many)
$custom = @{ Judge = $config.Judge.Clone() }
$custom.Judge.MaxCandidates = 4
$custom.Judge.MinSeconds = 6.125
$custom.Judge.MaxSeconds = 110.125
Assert-InvalidResult 'the custom count' (ConvertTo-Answer $many[0..4]) $custom
Assert-InvalidResult 'the custom minimum' (ConvertTo-Answer $first) $custom
Assert-InvalidResult 'the custom maximum' (ConvertTo-Answer $last) $custom
$many[0].End = $many[0].Start + 6.125
$many[3].End = $many[3].Start + 110.125
$allowed = ConvertFrom-ClipJudgeResult -Json (ConvertTo-Answer $many[0..3]) -Raw $raw -Config $custom
Assert-Result ($allowed.Candidates.Count -eq 4) 'The custom limits include their endpoints.'
$tenths = $clip.Clone()
$tenths.Start = 0.1
$tenths.End = 6.3
$custom.Judge.MaxSeconds = 6.2
$customRaw = $raw.Clone()
$customRaw.Duration = 6.3
$exact = ConvertFrom-ClipJudgeResult -Json (ConvertTo-Answer $tenths) -Raw $customRaw -Config $custom
Assert-Result ($exact.Candidates[0].End -eq 6.3d) 'Decimal video and length limits include the exact endpoint.'
Assert-Result ((ConvertTo-Json @($raw, $config) -Depth 8) -ceq $before) 'The inputs must stay unchanged.'

"Candidates. Failed: 0, Passed: $script:passed, Total: $script:passed"
