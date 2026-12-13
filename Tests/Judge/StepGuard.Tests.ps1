#requires -Version 7.4

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '../../Sources/Judge'
$module = Import-Module (Join-Path $root 'Judge.psm1') -PassThru
$config = @{
    Judge = Get-Content -LiteralPath (Join-Path $root 'Defaults.json') -Raw | ConvertFrom-Json -AsHashtable
    Setup = @{ Tools = @{ FFmpeg = 'pwsh'; FFprobe = 'pwsh'; Claude = 'pwsh' } }
}
$config.Judge.Evidence.ZoomSeconds = 2
$state = @{ Starts = [Collections.Generic.List[string]]::new(); Checks = 0; Permit = 0 }
& $module {
    param($State)
    $script:fixture = $State
    function script:Invoke-JudgeProcess {
        param ($Role, $Arguments, $Directory, $InputLine)
        # The trace counts heavy launches. FFprobe only reads metadata.
        if ($Role -eq 'FFprobe') {
            $video = @{ codec_type = 'video'; duration = '12'; disposition = @{ attached_pic = 0 } }
            $audio = @{ codec_type = 'audio' }
            $probe = @{ streams = @($video, $audio, $audio) }
            return @{ ExitCode = 0; StdOut = ConvertTo-Json $probe -Depth 4 }
        }
        $stdout = ''
        if ($Role -eq 'Claude') {
            $step = 'Model'
            $script:fixture.Message = $InputLine
            $script:fixture.Arguments = $Arguments
            $stdout = '{"type":"result","subtype":"success","num_turns":2,"total_cost_usd":0.21,"is_error":false,"usage":{"input_tokens":11,"output_tokens":4},"structured_output":{"Candidates":[]}}'
        }
        elseif ($Role -ne 'FFmpeg') { throw 'Unexpected program in the judge test.' }
        elseif ($Arguments[-1] -eq 'proxy.mp4') { $step = 'Proxy' }
        elseif ($Arguments[-1] -eq '-') {
            $step = if ('0:a:0' -in $Arguments) { 'Game' } else { 'Mic' }
            $levels = foreach ($second in 0..11) {
                $level = if ($second -in 1, 4, 7) { -5 } else { -70 }
                "lavfi.astats.Overall.RMS_level=$level"
            }
            $stdout = $levels -join [Environment]::NewLine
        }
        else {
            $name = $Arguments[-1].Replace('%d', '1')
            if ($name -notmatch '^(Overview|Zoom)-\d+-1\.jpg$') { throw 'Unexpected sheet name.' }
            [IO.File]::WriteAllBytes((Join-Path $Directory $name), [byte[]](255, 216, 255, 217))
            $step = $name.Replace('-1.jpg', '')
        }
        $script:fixture.Starts.Add($step)
        @{ ExitCode = 0; StdOut = $stdout }
    }
} $state

$script:passed = 0
$steps = @('Proxy', 'Game', 'Mic', 'Overview-0', 'Zoom-0', 'Zoom-1', 'Zoom-2', 'Zoom-3', 'Model')
$gate = {
    if ($args.Count) { throw 'The guard received arguments.' }
    $state.Checks++
    $state.Starts.Count -lt $state.Permit
}.GetNewClosure()

function Assert-Step($Condition, [string] $Case) {
    if ($Condition -isnot [bool] -or !$Condition) {
        throw "Step guard. Failed: 1, Passed: $script:passed, Total: $($script:passed + 1). $Case"
    }
    $script:passed++
}

function Assert-Refusal([scriptblock] $Guard, [int] $Permit = 0, [switch] $Fault) {
    $state.Starts.Clear()
    $state.Checks = 0
    $state.Permit = $Permit
    $failure = $null
    $emitted = 0
    try {
        Invoke-ClipJudge -Raw $raw -Config $config -Guard $Guard |
            ForEach-Object { $emitted++ }
    }
    catch { $failure = $_.Exception }
    if ($Fault) {
        Assert-Step ($failure -is [IO.InvalidDataException] -and
            $failure.Message -ceq 'Guard error.') 'Propagate the original guard error.'
    }
    else {
        Assert-Step ($failure -is [OperationCanceledException] -and
            $failure.Message -ceq 'Judge work is paused.') "Expected a neutral cancellation before $($steps[$Permit])."
    }
    $expected = @($steps | Select-Object -First $Permit)
    Assert-Step (!$emitted -and ($state.Starts -join ',') -ceq ($expected -join ',')) "Do not start $($steps[$Permit]) after refusal."
    $files = @(Get-ChildItem -LiteralPath $config.Setup.Paths.Work -Recurse -File -Filter '*.json')
    Assert-Step (!$files.Count) 'A refusal must not reserve a charge.'
    $runs = @(Get-ChildItem -LiteralPath $config.Setup.Paths.Work -Recurse -Filter 'run-*')
    Assert-Step (!$runs.Count) 'A refusal must clean its evidence and marker.'
}

$temp = [IO.Directory]::CreateTempSubdirectory('clip-step-guard-')
try {
    $config.Setup.Paths = @{ Work = $temp.FullName; Taste = $temp.FullName }
    $raw = @{ Id = 'sample'; Duration = 12; Game = 'Sample'; Path = Join-Path $temp.FullName 'copy.mp4' }
    foreach ($permit in 0..($steps.Count - 1)) {
        Assert-Refusal $gate $permit
        Assert-Step ($state.Checks -eq $permit + 1) "Call the guard once before $($steps[$permit])."
    }
    foreach ($bad in { }, { $null }, { 1 }, { 'true' }, { @{ Allowed = $true } }, { $true; $true }, { ,@($true) }) {
        Assert-Refusal $bad
    }
    Assert-Refusal $null
    $fault = {
        if ($state.Starts.Count -eq $state.Permit) { throw [IO.InvalidDataException]::new('Guard error.') }
        $true
    }.GetNewClosure()
    Assert-Refusal $fault 1 -Fault
    Assert-Refusal $fault ($steps.Count - 1) -Fault

    $state.Starts.Clear()
    $state.Checks = 0
    $state.Permit = $steps.Count
    $allowed = Invoke-ClipJudge -Raw $raw -Config $config -Guard $gate
    Assert-Step ($state.Checks -eq $steps.Count -and ($state.Starts -join ',') -ceq ($steps -join ',')) 'Guard every launch.'
    Assert-Step ($allowed.Status -ceq 'NothingFound' -and $allowed.CostUsd -eq 0.21d) 'Return the model result and charge.'
    $message = $state.Message
    $options = $state.Arguments -join [char]0
    $state.Starts.Clear()
    $config.Judge.Guard = 'Not a callback'
    $plain = Invoke-ClipJudge -Raw $raw -Config $config
    Assert-Step (($state.Starts -join ',') -ceq ($steps -join ',') -and $plain.Status -ceq $allowed.Status -and
        $plain.CostUsd -eq $allowed.CostUsd -and $plain.InputTokens -eq 11 -and $plain.OutputTokens -eq 4) 'Ignore guard text in configuration.'
    Assert-Step ($state.Message -ceq $message -and ($state.Arguments -join [char]0) -ceq $options) 'The guard must not change the message or CLI options.'
}
finally {
    if ($temp.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        $temp.Name.StartsWith('clip-step-guard-')) {
        [IO.Directory]::Delete($temp.FullName, $true)
    }
}
"Step guard. Failed: 0, Passed: $script:passed, Total: $script:passed"
