#requires -Version 7.4

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '../../Sources/Judge'
$module = Import-Module (Join-Path $root 'Judge.psm1') -PassThru
$script:passed = 0

function Assert-Budget($Condition, [string] $Case) {
    if ($Condition -isnot [bool] -or !$Condition) {
        throw "Budget. Failed: 1, Passed: $script:passed, Total: $($script:passed + 1). $Case"
    }
    $script:passed++
}

function Assert-Failure([scriptblock] $Action, [string] $Reason) {
    $message = $null
    try { $null = & $Action }
    catch { $message = $_.Exception.Message }
    Assert-Budget ($message -like $Reason) "Expected a failure. $Reason"
}

function Invoke-Answer($Reply, [int] $Code = 0) {
    $double.Output = if ($Reply -is [string]) { $Reply } else { ConvertTo-Json $Reply -Depth 6 -Compress }
    $double.Code = $Code
    Invoke-ClipJudge -Raw $raw -Config $config
}

function Get-Charge {
    $path = Join-Path $config.Setup.Paths.Work 'Judge/usage'
    Get-ChildItem -LiteralPath $path -File -Recurse -Filter '*.json' | ForEach-Object {
        [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json -AsHashtable
    }
}

$temp = [IO.Directory]::CreateTempSubdirectory('clip-budget-')
try {
    $config = @{
        Setup = @{
            Tools = @{ Claude = 'unused-test-program' }
            Paths = @{ Work = $temp.FullName; Taste = $temp.FullName }
        }
        Judge = Get-Content -LiteralPath (Join-Path $root 'Defaults.json') -Raw | ConvertFrom-Json -AsHashtable
    }
    $raw = @{ Path = Join-Path $temp.FullName 'stub.mp4'; Id = 'sample'; Duration = 10; Game = 'Sample' }
    $double = @{ Calls = 0; Preparations = 0; Output = ''; Code = 0 }
    & $module {
        param($State)
        $script:stub = $State
        function script:Invoke-JudgeEvidencePreparation {
            $script:stub.Preparations++
            return @{ Duration = 10 }
        }
        function script:Get-JudgeMessage { return 'input' }
        function script:Invoke-JudgeProcess {
            param ($Arguments)
            $script:stub.Calls++
            $script:stub.Limit = $Arguments[[array]::IndexOf($Arguments, '--max-budget-usd') + 1]
            return @{ ExitCode = $script:stub.Code; StdOut = $script:stub.Output }
        }
    } $double

    $ok = @{
        type = 'result'; subtype = 'success'; is_error = $false
        num_turns = 2; total_cost_usd = 0.21
        usage = @{ input_tokens = 20; output_tokens = 11 }
        structured_output = @{ Candidates = @() }
    }
    $config.Judge.TokenBudget = 30
    $config.Judge.DailyBudgetUsd = 0.3
    $config.Judge.MaxBudgetUsd = 0.25
    $first = Invoke-Answer $ok
    Assert-Budget ($first.Status -ceq 'NothingFound' -and !$first.Candidates.Count -and $first.OverTokenBudget -and
        $double.Limit -ceq '0.25') 'The token warning must allow a successful empty answer.'
    $limit = $ok.Clone()
    $limit.subtype = 'error_max_budget_usd'
    $limit.is_error = $true
    $limit.Remove('structured_output')
    $limit.total_cost_usd = 0.11
    $limit.usage = @{ input_tokens = 0; output_tokens = 0 }
    $capped = Invoke-Answer $limit 1
    Assert-Budget ($double.Limit -ceq '0.09' -and $capped.Status -ceq 'OverBudget' -and
        !$capped.Candidates.Count -and $capped.CostUsd -eq 0.11d -and !$capped.InputTokens) 'Cap at the daily remainder and count an overshoot.'
    $held = Invoke-Answer $ok
    Assert-Budget ($held.Status -ceq 'OverBudget' -and !$held.CostUsd -and
        $double.Calls -eq 2 -and $double.Preparations -eq 2) 'Hold later recordings before preparation.'
    $charges = @(Get-Charge)
    Assert-Budget ($charges.Count -eq 2 -and ($charges.CostUsd | Measure-Object -Sum).Sum -eq 0.32 -and
        'OverBudget' -cin $charges.Status) 'Retain the reported charges, even for zero tokens.'

    $config.Setup.Paths.Work = Join-Path $temp.FullName 'new'
    $old = [IO.Directory]::CreateDirectory((Join-Path $config.Setup.Paths.Work 'Judge/usage/2000-01-01'))
    [IO.File]::WriteAllText((Join-Path $old.FullName 'old.json'), '{"CostUsd":20}')
    $config.Judge.DailyBudgetUsd = 3
    $turn = $limit.Clone()
    $turn.subtype = 'error_max_turns'
    $turn.total_cost_usd = 0.02
    $turn.num_turns = $config.Judge.MaxTurns
    $stopped = Invoke-Answer $turn 1
    Assert-Budget ($stopped.Status -ceq 'OverBudget' -and !$stopped.Candidates.Count -and
        $stopped.CostUsd -eq 0.02d -and $double.Limit -ceq '0.25') 'Count turn stops and exclude charges from other days.'
    $late = $ok.Clone()
    $late.num_turns = $config.Judge.MaxTurns + 1
    Assert-Budget ((Invoke-Answer $late).Status -ceq 'OverBudget') 'Do not accept an answer over the turn limit.'
    $expensive = $ok.Clone()
    $expensive.total_cost_usd = 1.25
    Assert-Budget ((Invoke-Answer $expensive).Status -ceq 'OverBudget') 'Do not accept an answer over the spending limit.'
    $bad = $ok.Clone()
    $bad.structured_output = @{ Candidates = 'wrong' }
    Assert-Failure { Invoke-Answer $bad } 'Invalid judge result.'
    Assert-Failure { Invoke-Answer $ok 1 } 'The judge did not return a successful structured answer.'
    $bad.Remove('structured_output')
    $bad.result = '{"Candidates":[]}'
    Assert-Failure { Invoke-Answer $bad } 'The judge did not return a successful structured answer.'
    $failed = @(Get-Charge | Where-Object Status -EQ Failed)
    Assert-Budget ($failed.Count -eq 3 -and ($failed.CostUsd | Measure-Object -Sum).Sum -eq 0.63) 'Record usage on failures.'

    $config.Setup.Paths.Work = Join-Path $temp.FullName 'interrupted'
    $config.Judge.DailyBudgetUsd = 1
    $negative = $ok.Clone()
    $negative.total_cost_usd = -1
    Assert-Failure { Invoke-Answer $negative } 'Invalid judge response or usage.*'
    Assert-Failure { Invoke-Answer 'unreadable' } 'Invalid judge response or usage.*'
    Assert-Failure { Invoke-Answer '{"type":"system"}' } 'No judge response.*'
    $line = ConvertTo-Json $ok -Depth 6 -Compress
    Assert-Failure { Invoke-Answer ($line + [Environment]::NewLine + $line) } 'Invalid judge response or usage.*'
    $reservations = @(Get-Charge | Where-Object Status -EQ Reserved)
    Assert-Budget ($reservations.Count -eq 4 -and ($reservations.CostUsd | Measure-Object -Sum).Sum -eq 1 -and
        (Invoke-Answer $ok).Status -ceq 'OverBudget') 'Do not reclaim a reservation after an unreadable reply.'
    $entry = Get-ChildItem -LiteralPath $config.Setup.Paths.Work -Recurse -Filter '*.json' | Select-Object -First 1
    [IO.File]::WriteAllText($entry.FullName, '{"CostUsd":-1}')
    Assert-Failure { Invoke-Answer $ok } 'Cannot read the daily judge ledger.*'

    $config.Setup.Paths.Work = Join-Path $temp.FullName 'duplicates'
    $repeated = $line.Replace('"input_tokens":20', '"input_tokens":20,"input_tokens":0')
    Assert-Failure { Invoke-Answer $repeated } 'Invalid judge response or usage.*'
    $other = $line.Replace('"total_cost_usd":0.21', '"total_cost_usd":0.21,"total_cost_usd":0')
    Assert-Failure { Invoke-Answer $other } 'Invalid judge response or usage.*'

    $config.Setup.Paths.Work = Join-Path $temp.FullName 'off'
    $folder = [IO.Directory]::CreateDirectory((Join-Path $config.Setup.Paths.Work 'Judge'))
    $lock = [IO.File]::Open((Join-Path $folder.FullName 'usage.lock'), 'CreateNew', 'ReadWrite', 'None')
    try { Assert-Failure { Invoke-Answer $ok } 'The judge ledger is busy or unavailable.' }
    finally { $lock.Dispose() }
    $config.Judge.MaxBudgetUsd = 0
    $before = $double.Calls
    Assert-Budget ((Invoke-Answer $ok).Status -ceq 'OverBudget' -and $before -eq $double.Calls) 'Zero disables the call.'
    $config.Judge.MaxTurns = 0
    Assert-Failure { Invoke-Answer $ok } 'Invalid numeric input for the judge.'
}
finally {
    if ($temp.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        $temp.Name.StartsWith('clip-budget-')) {
        [IO.Directory]::Delete($temp.FullName, $true)
    }
}
"Budget. Failed: 0, Passed: $script:passed, Total: $script:passed"
