#requires -Version 7.4

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '../../Sources/Judge'
$module = Import-Module (Join-Path $root 'Judge.psm1') -PassThru
$script:passed = 0

function Assert-Guidance($Condition, [string] $Case) {
    if ($Condition -isnot [bool] -or !$Condition) {
        throw "Guidance. Failed: 1, Passed: $script:passed, Total: $($script:passed + 1). $Case"
    }
    $script:passed++
}

function Assert-Refused([scriptblock] $Action, [string] $Reason) {
    $message = $null
    try { $null = & $Action }
    catch { $message = $_.Exception.Message }
    Assert-Guidance ($message -ceq $Reason) "Expected the judge to refuse this input. $Reason"
}

$temp = [IO.Directory]::CreateTempSubdirectory('clip-guidance-')
try {
    $taste = Join-Path $temp.FullName 'game choices [test]'
    $config = @{
        Setup = @{ Paths = @{ Taste = $taste } }
        Judge = Get-Content -LiteralPath (Join-Path $root 'Defaults.json') -Raw | ConvertFrom-Json -AsHashtable
    }
    $empty = & $module { param($c) Get-JudgeTaste 'Demo' $c } $config
    Assert-Guidance ($empty -ceq '' -and ![IO.Directory]::Exists($taste)) 'A read before Take must use the general rules.'
    $name = 'Game [2]'
    $created = Initialize-ClipTaste -Game $name -Config $config
    Assert-Guidance ($created.Created -and $created.Path -ceq (Join-Path $taste 'Game [2].md')) 'Take must create guidance.'
    $initial = [IO.File]::ReadAllText($created.Path)
    Assert-Guidance ($initial -match '\A# Guidance\s+## Learned\s*\z') 'Start both parts empty.'
    [IO.File]::WriteAllText($created.Path, 'Prefer a close finish.')
    $again = Initialize-ClipTaste -Game $name -Config $config
    $read = & $module { param($n, $c) Get-JudgeTaste $n $c } $name $config
    Assert-Guidance (!$again.Created -and $read -ceq 'Prefer a close finish.') 'Another Take must preserve guidance.'
    $config.Judge.MaxTasteBytes = 3
    Assert-Refused { & $module { param($n, $c) Get-JudgeTaste $n $c } $name $config } 'The game guidance exceeds the size limit.'

    foreach ($unsafe in '../escape', '..\escape', 'C:link', 'bad|name', 'NUL', 'com1.foo', 'a.', 'game ', '..',
        ('Game' + [char]0x202e), ('Game' + [char]0x061c)) {
        Assert-Refused { Initialize-ClipTaste -Game $unsafe -Config $config } 'Use one safe library name for the game.'
    }
    $private = Join-Path $temp.FullName 'private'
    $null = [IO.Directory]::CreateDirectory($private)
    [IO.File]::WriteAllText((Join-Path $private '.git'), 'worktree')
    $config.Setup.Paths.Taste = Join-Path $private 'nested/taste'
    Assert-Refused { Initialize-ClipTaste -Game Demo -Config $config } 'Keep judge data outside Git.'
    $link = Join-Path $temp.FullName 'link'
    $target = $temp.CreateSubdirectory('target')
    $null = New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path $link -Target $target.FullName
    try {
        $config.Setup.Paths.Taste = $link
        Assert-Refused { Initialize-ClipTaste -Game Demo -Config $config } 'The judge cannot use linked files or folders.'
    }
    finally { Remove-Item -LiteralPath $link -Force }
    $config.Setup.Paths.Taste = 'relative'
    Assert-Refused { Initialize-ClipTaste -Game Demo -Config $config } 'Use an absolute local path for the judge.'
    Assert-Guidance (![IO.File]::Exists((Join-Path $temp.FullName 'escape.md'))) 'A game name must stay in the taste folder.'
}
finally {
    if ($temp.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        $temp.Name.StartsWith('clip-guidance-')) {
        [IO.Directory]::Delete($temp.FullName, $true)
    }
}
"Guidance. Failed: 0, Passed: $script:passed, Total: $script:passed"
