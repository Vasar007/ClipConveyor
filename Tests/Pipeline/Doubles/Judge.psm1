function Initialize-ClipTaste {
    param($Config, $Game)

    $Config.Test.Calls.Add("Taste $Game")
    return @{ Created = $true }
}

function Invoke-ClipJudge {
    param($Config, $Raw, [scriptblock] $Guard)

    $run = $Config.Test
    $run.Calls.Add('Prepared')
    if ($Guard) {
        try { $allowed = & $Guard }
        catch {
            if ($run.Crash -eq 'Wrapped') { throw [OperationCanceledException]::new('Guard error') }
            throw
        }
        if ($allowed -isnot [bool] -or !$allowed) {
            if ($run.Crash -eq 'Other') { throw 'A separate tool failed.' }
            throw [OperationCanceledException]::new('The model must wait.')
        }
    }
    if ($run.Crash -eq 'Canceled') {
        $fault = [OperationCanceledException]::new('Unexpected cancellation')
        $fault.Data['CostUsd'] = 0.13
        throw $fault
    }
    $Config.Test.Calls.Add('Judge')
    if ($Config.Test.Crash -eq 'Charged') {
        $errorDetail = [InvalidOperationException]::new('Private response text')
        $errorDetail.Data['CostUsd'] = 0.37
        $errorDetail.Data['InputTokens'] = 137
        $errorDetail.Data['OutputTokens'] = 21
        $errorDetail.Data['Payload'] = 'Private model content'
        throw $errorDetail
    }
    $status = $Config.Test.JudgeStatus ?? 'Ready'
    $clips = @(if ($status -eq 'Ready') {
        foreach ($index in 1..2) {
            @{
                Id = "$($Raw.Id.Substring(0, 8))$index"
                Game = $Raw.Game
                Start = $index * 10; End = $index * 10 + 7
                Reason = 'Private reason'; Score = 0.9; Tags = @('test'); Caption = 'Private draft'
                SharePath = $Config.Test.ForgedPath; Decision = 'Post'
            }
        }
    })
    return @{
        Status = $status; Candidates = $clips; CostUsd = 0.5
        InputTokens = 130; OutputTokens = 50; OverTokenBudget = $true
    }
}

function ConvertFrom-ClipJudgeResult {
    param($Config, $Raw, $Json)

    $Config.Test.Calls.Add('Offline')
    $payload = ConvertFrom-Json -InputObject $Json -AsHashtable
    if (!$payload.Candidates.Count) {
        return @{ Status = 'NothingFound'; Candidates = @(); OverTokenBudget = $false }
    }
    if ($payload.Candidates.Game -notcontains $Raw.Game) {
        throw 'The saved answer does not match the game.'
    }
    return @{ Status = 'Ready'; Candidates = $payload.Candidates; OverTokenBudget = $false }
}
