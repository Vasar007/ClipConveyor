#requires -Version 7.4
param (
    [ValidateSet('Taste', 'Judge', 'Offline')] [string] $Probe,
    [ValidateSet('SilentlyContinue', 'Ignore')] [string] $Mode
)

$root = Join-Path $PSScriptRoot '../../Sources/Judge'
$module = Import-Module (Join-Path $root 'Judge.psm1') -PassThru -ErrorAction Stop
$config = @{
    Judge = Get-Content -LiteralPath (Join-Path $root 'Defaults.json') -Raw | ConvertFrom-Json -AsHashtable
    Setup = @{ Tools = @{ Claude = 'pwsh'; FFmpeg = 'pwsh'; FFprobe = 'pwsh' } }
}
$raw = @{ Id = 'sample'; Duration = 10; Game = 'Sample'; Path = 'relative.mp4' }

# A caller catch or a caller preference can hide the effect of the common parameter.
if ($Probe) {
    $dir = [IO.DirectoryInfo]::new([Environment]::CurrentDirectory)
    if (!$dir.Name.StartsWith('clip-guards-') -or
        $dir.Parent.FullName -ne [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
        throw 'Run child probes only in a temporary test folder.'
    }
    $config.Setup.Paths = @{ Work = $dir.FullName; Taste = Join-Path $dir.FullName 'taste' }
    & $module {
        function script:Invoke-JudgeEvidencePreparation {
            $marker = Join-Path ([Environment]::CurrentDirectory) 'encoder.started'
            [IO.File]::Open($marker, 'CreateNew').Dispose()
            throw 'Reached the encoder.'
        }
    }
    Write-Output 'Armed'
    switch ($Probe) {
        Taste { Initialize-ClipTaste -Game '../invalid' -Config $config -ErrorAction $Mode }
        Judge { Invoke-ClipJudge -Raw $raw -Config $config -ErrorAction $Mode }
        Offline {
            $raw.Id = ''
            ConvertFrom-ClipJudgeResult -Json '{"Candidates":[]}' -Raw $raw -Config $config -ErrorAction $Mode
        }
    }
    exit 0
}

$ErrorActionPreference = 'Stop'
$script:passed = 0

function Assert-Guard($Condition, [string] $Case) {
    if ($Condition -isnot [bool] -or !$Condition) {
        throw "Guards. Failed: 1, Passed: $script:passed, Total: $($script:passed + 1). $Case"
    }
    $script:passed++
}

function Assert-Refusal([string] $Reason) {
    $message = $null
    try { $null = Invoke-ClipJudge -Raw $raw -Config $config }
    catch { $message = $_.Exception.Message }
    Assert-Guard ($message -ceq $Reason) "Expected a refusal. $Reason"
}

$temp = [IO.Directory]::CreateTempSubdirectory('clip-guards-')
try {
    foreach ($action in 'Taste', 'Judge', 'Offline') {
        foreach ($preference in 'SilentlyContinue', 'Ignore') {
            $child = & $module {
                param($File, $Directory, $Action, $Preference)
                $options = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $File,
                    '-Probe', $Action, '-Mode', $Preference)
                Invoke-JudgeProcess -Executable pwsh -Directory $Directory -Arguments $options -TimeoutSeconds 30
            } $PSCommandPath $temp.FullName $action $preference
            Assert-Guard ($child.ExitCode -ne 0 -and $child.StdOut.Trim() -ceq 'Armed' -and
                ![IO.File]::Exists((Join-Path $temp.FullName 'invalid.md')) -and
                ![IO.File]::Exists((Join-Path $temp.FullName 'encoder.started'))) "The $action guard failed with $preference."
        }
    }

    $config.Judge.MaxBudgetUsd = 0
    $raw.Path = Join-Path $temp.FullName 'copy.mp4'
    $git = $temp.CreateSubdirectory('worktree')
    [IO.File]::WriteAllText((Join-Path $git.FullName '.git'), 'worktree')
    $config.Setup.Paths = @{ Work = Join-Path $git.FullName 'nested/area'; Taste = $temp.FullName }
    Assert-Refusal 'Keep judge data outside Git.'

    $clone = $temp.CreateSubdirectory('clone')
    $null = $clone.CreateSubdirectory('.git')
    $config.Setup.Paths.Work = Join-Path $clone.FullName 'nested/area'
    Assert-Refusal 'Keep judge data outside Git.'

    $target = $temp.CreateSubdirectory('target')
    $aliasPath = Join-Path $temp.FullName 'linked'
    $null = New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path $aliasPath -Target $target.FullName
    try {
        $config.Setup.Paths.Work = $aliasPath
        Assert-Refusal 'The judge cannot use linked files or folders.'
        $config.Setup.Paths.Work = $temp.FullName
        $raw.Path = Join-Path $aliasPath 'input.mp4'
        Assert-Refusal 'The judge cannot use linked files or folders.'
    }
    finally { Remove-Item -LiteralPath $aliasPath -Force }

    $raw.Path = Join-Path $temp.FullName 'copy.mp4'
    $judge = $temp.CreateSubdirectory('Judge')
    $name = 'run-' + [guid]::NewGuid().ToString('N')
    $unowned = $judge.CreateSubdirectory($name)
    $keep = Join-Path $unowned.FullName 'keep'
    [IO.File]::WriteAllText($keep, 'unrelated')
    $null = Invoke-ClipJudge -Raw $raw -Config $config
    Assert-Guard ([IO.File]::Exists($keep)) 'Do not delete a folder based on its name.'
    [IO.File]::WriteAllText("$($unowned.FullName).pending", 'run-' + [guid]::NewGuid().ToString('N'))
    $null = Invoke-ClipJudge -Raw $raw -Config $config
    Assert-Guard ([IO.File]::Exists($keep)) 'The marker must match the folder.'

    $stale = $judge.CreateSubdirectory('run-' + [guid]::NewGuid().ToString('N'))
    $claim = "$($stale.FullName).pending"
    [IO.File]::WriteAllText($claim, $stale.Name)
    [IO.File]::WriteAllText((Join-Path $stale.FullName 'Zoom-0-1.jpg'), 'fixture')
    $null = Invoke-ClipJudge -Raw $raw -Config $config
    Assert-Guard (![IO.Directory]::Exists($stale.FullName) -and ![IO.File]::Exists($claim) -and
        [IO.File]::Exists($keep)) 'Remove only evidence with a matching ownership marker.'

    $config.Judge.ToolTimeoutSeconds = 4294968
    Assert-Refusal 'The program timeout exceeds the timer range.'
    if ($IsWindows) {
        $config.Judge.ToolTimeoutSeconds = 60
        $config.Judge.MaxBudgetUsd = 1
        $config.Setup.Tools.Claude = Join-Path $temp.FullName 'shim.cmd'
        [IO.File]::Open($config.Setup.Tools.Claude, 'CreateNew').Dispose()
        Assert-Refusal 'Use a native executable or a PowerShell script for the judge.'
    }
}
finally {
    if ($temp.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        $temp.Name.StartsWith('clip-guards-')) {
        [IO.Directory]::Delete($temp.FullName, $true)
    }
}
"Guards. Failed: 0, Passed: $script:passed, Total: $script:passed"
