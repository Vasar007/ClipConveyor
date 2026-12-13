#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. "$PSScriptRoot/Fixture.ps1"

function Invoke-TestCommand {
    param([string[]] $Options, [switch] $ExpectError)

    $text = & "$PSHOME/pwsh" -NoLogo -NoProfile -File $case.Script -ConfigPath $privateFile @Options 2>&1
    if (($LASTEXITCODE -ne 0) -ne $ExpectError.IsPresent) {
        throw "Unexpected exit code $LASTEXITCODE for $Options. $text"
    }
    return $text -join ' '
}

$case = New-RunFixture
$previousModule = $env:CLIP_TEST_MODULE
try {
    $file = Add-RunInput $case 'one [test]'
    $config = $case.Config
    $privateFile = Join-Path $case.Root.FullName 'local.json'
    $work = $config.Setup.Paths.Work
    $config.Setup.Preset = 'PCOnly'
    $config.Setup.StageMap = @{ Poller = 'PC'; Post = 'PC' }
    [IO.File]::WriteAllText($privateFile, (ConvertTo-Json $config -Depth 8))

    # There is no caller catch in the child process. The guard must still terminate.
    foreach ($preference in 'Ignore', 'SilentlyContinue') {
        $env:CLIP_TEST_MODULE = "$($case.Root.FullName)/test checkout/Sources/Pipeline/Pipeline.psm1"
        $command = 'Import-Module $env:CLIP_TEST_MODULE; Get-ClipUsageReport -Config @{Setup=@{Paths=@{Work="relative"}}} -ErrorAction ' + $preference
        $invalid = & "$PSHOME/pwsh" -NoLogo -NoProfile -NonInteractive -Command $command 2>&1
        if ($LASTEXITCODE -eq 0 -or "$invalid" -notmatch 'absolute work path') {
            throw "A report must reject a relative work path under $preference."
        }
        $blocked = & "$PSHOME/pwsh" -NoLogo -NoProfile -NonInteractive -Command {
            param($entry, $settings, $action)
            $project = Split-Path -Parent $entry
            Import-Module "$project/Sources/Setup/Setup.psm1" -Scope Local
            Import-Module "$project/Sources/Pipeline/Pipeline.psm1" -Scope Local
            $data = Get-ClipConfiguration -ConfigPath $settings
            $data.Setup.LocalTarget = 'Service'
            Invoke-ClipPipeline -Config $data -Role PC -ErrorAction $action
        } -Args $case.Script, $privateFile, $preference 2>&1
        if ($LASTEXITCODE -eq 0 -or "$blocked" -notmatch 'local target' -or [IO.Directory]::Exists($work)) {
            throw "The role guard must reject a PC job without a write under $preference."
        }
    }

    $preview = Invoke-TestCommand @('-Role', 'PC', '-DryRun', '-File', $file)
    $null = Invoke-TestCommand @('-Role', 'Service') -ExpectError
    $null = Invoke-TestCommand @('-Role', 'PC', '-File', $file, '-Folder', 'Arena') -ExpectError
    $null = Invoke-TestCommand @('-Role', 'PC', '-File', $privateFile) -ExpectError
    if ($preview -notmatch 'DryRun' -or [IO.Directory]::Exists($work)) {
        throw 'A preview or rejected command must not create state.'
    }

    $directory = [IO.Directory]::CreateDirectory((Join-Path $work 'Pipeline'))
    $lock = [IO.File]::Open((Join-Path $directory.FullName 'run.lock'), 'CreateNew', 'ReadWrite', 'None')
    try {
        $busy = Invoke-TestCommand @('-Role', 'PC')
        if ($busy -notmatch 'Busy' -or (Read-RunRecord $case)) {
            throw 'A concurrent process crossed the target lock.'
        }
    }
    finally { $lock.Dispose() }

    $config.Test.Crash = 'Sync'
    [IO.File]::WriteAllText($privateFile, (ConvertTo-Json $config -Depth 8))
    $errorText = Invoke-TestCommand @('-Role', 'PC') -ExpectError
    $report = Get-Content -LiteralPath "$work/Pipeline/last-run.json" -Raw | ConvertFrom-Json
    if ($errorText -match 'Private transport error' -or $report.Step -ne 'Sync' -or
        $report.Status -ne 'Failed' -or $report.Alert -ne 'Sent') {
        throw 'The command must report a failed stage without exposing transport details.'
    }
    $config.Test.Crash = ''
    [IO.File]::WriteAllText($privateFile, (ConvertTo-Json $config -Depth 8))
    $success = Invoke-TestCommand @('-Role', 'PC', '-File', $file)
    $report = Get-Content -LiteralPath "$work/Pipeline/last-run.json" -Raw | ConvertFrom-Json
    if ($success -notmatch 'Complete' -or $report.Posted -ne 1 -or $report.Pending -ne 1 -or
        $report.Processed -ne 1 -or !(Read-RunRecord $case)) {
        throw 'A fresh PCOnly run must release the old lock, poll locally and reload the configuration.'
    }
    $before = [IO.File]::ReadAllText("$work/Pipeline/last-run.json")
    $summary = Invoke-TestCommand @('-Role', 'PC', '-Report')
    if ($summary -notmatch 'StageSeconds' -or $before -cne [IO.File]::ReadAllText("$work/Pipeline/last-run.json")) {
        throw 'A report must read the local log without starting a job.'
    }
    $config.Telegram.Mode = 'Live'
    [IO.File]::WriteAllText($privateFile, (ConvertTo-Json $config -Depth 8))
    $null = Invoke-TestCommand @('-Role', 'PC') -ExpectError
    if ($before -cne [IO.File]::ReadAllText("$work/Pipeline/last-run.json")) {
        throw 'Live mode must not consume sandbox state.'
    }
}
finally {
    $env:CLIP_TEST_MODULE = $previousModule
    Clear-RunFixture $case
}

foreach ($layout in 'PCOnly', 'Split', 'Service') {
    $case = New-RunFixture -Service:($layout -eq 'Service')
    try {
        $config = $case.Config
        $privateFile = Join-Path $case.Root.FullName 'sender.json'
        if ($layout -eq 'PCOnly') {
            $config.Setup.Preset = 'PCOnly'
            $config.Setup.StageMap = @{ Poller = 'PC'; Post = 'PC' }
        }
        # Only the test modules see this mode. They check command resolution without reading a secret.
        $config.Telegram.Mode = 'Live'
        $config.Test.CheckSender = $true
        [IO.File]::WriteAllText($privateFile, (ConvertTo-Json $config -Depth 8))
        $role = $config.Setup.LocalTarget
        $output = & "$PSHOME/pwsh" -NoLogo -NoProfile -NonInteractive -Command {
            param($entry, $settings, $target)
            $ErrorActionPreference = 'Stop'
            function Get-ClipBotToken { throw 'Ambient command selected.' }
            $prior = (Get-Command Get-ClipBotToken).ScriptBlock
            foreach ($pass in 1, 2) {
                $result = & $entry -ConfigPath $settings -Role $target
                if ($result.Status -ne 'Complete' -or (Get-Command Get-ClipBotToken).ScriptBlock -ne $prior) {
                    throw "Call $pass changed the caller or failed."
                }
            }
            'Local sender passed.'
        } -Args $case.Script, $privateFile, $role 2>&1
        if ($LASTEXITCODE -or "$output" -notmatch 'Local sender passed') {
            throw "Repeated $layout script calls must see the sibling command without replacing the caller."
        }
        $fresh = Invoke-TestCommand @('-Role', $role)
        if ($fresh -notmatch 'Complete') { throw "The $layout file command must use the sibling module." }
    }
    finally { Clear-RunFixture $case }
}

Write-Output 'Runner tests passed.'
