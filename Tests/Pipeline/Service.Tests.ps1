#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. "$PSScriptRoot/Fixture.ps1"
$project = [IO.Path]::GetFullPath("$PSScriptRoot/../..")
Import-Module "$project/Sources/Setup/Setup.psm1" -Scope Local
Import-Module "$project/Sources/Telegram/Telegram.psm1" -Scope Local
$pipeline = Import-Module "$project/Sources/Pipeline/Pipeline.psm1" -Scope Local -PassThru

function Add-TestSkip {
    param($Config, $Folder)

    $question = Request-ClipFolder -Config $Config -Folder $Folder
    $message = (Get-ClipTelegramSandbox -Config $Config).Messages | Where-Object MessageId -EQ $question.MessageId
    $button = $message.Buttons | Where-Object Text -EQ Skip
    $null = Add-ClipTelegramUpdate -Config $Config -MessageId $question.MessageId -Data $button.Data
}

function Read-TestTap {
    param($Work)

    Get-ChildItem -LiteralPath "$Work/Pipeline" -Filter '*.jsonl' |
        Get-Content | ConvertFrom-Json | Where-Object Step -EQ Tap
}

$folder = [IO.Directory]::CreateTempSubdirectory('clip-run-')
try {
    $work = Join-Path $folder.FullName 'Service'
    $file = Join-Path $folder.FullName 'service.json'
    @{
        Setup = @{ Preset = 'Split'; LocalTarget = 'Service'; Paths = @{ Work = $work } }
        Telegram = @{ Mode = 'Sandbox' }
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $file
    $plan = & "$project/Setup-ClipConveyor.ps1" -ConfigPath $file
    $preview = & "$project/Invoke-ClipConveyor.ps1" -ConfigPath $file -Role Service -DryRun
    if ($plan.Status -ne 'Preview' -or $plan.RequiredTools.Count -or $preview.Status -ne 'DryRun' -or
        [IO.Directory]::Exists($work)) {
        throw 'A service preview must require no tools and create no work folder.'
    }
    $config = Get-ClipConfiguration -ConfigPath $file
    if ($config.Telegram.Mode -ne 'Sandbox') { throw 'Use the sandbox for the service test.' }
    Add-TestSkip $config 'First'
    $usage = [IO.Directory]::CreateDirectory((Join-Path $work 'Pipeline'))
    $log = Join-Path $usage.FullName "usage-$([DateTimeOffset]::Now.ToString('yyyy-MM')).jsonl"
    $lock = [IO.File]::Open($log, 'CreateNew', 'ReadWrite', 'None')
    try { $failed = Invoke-ClipPipeline -Config $config -Role Service }
    finally { $lock.Dispose() }
    if ($failed.Status -ne 'Failed' -or $failed.Reason -ne 'UsageUnavailable' -or
        (Sync-ClipTelegram -Config $config).Events.Count -ne 1) {
        throw 'The tap must reach the service even while the usage log is unavailable.'
    }
    $recovered = Invoke-ClipPipeline -Config $config -Role Service
    $idle = Invoke-ClipPipeline -Config $config -Role Service
    $rows = @(Read-TestTap $work)
    if ($recovered.Status -ne 'Complete' -or $idle.Status -ne 'Complete' -or
        $rows.Count -ne 1 -or $rows[0].Result -ne 'Skip' -or $rows[0].Role -ne 'Service') {
        throw 'The retry must recover one tap from the blocked log without a duplicate.'
    }

    Add-TestSkip $config 'Second'
    Add-TestSkip $config 'Third'
    $partial = {
        param($events)
        $ErrorActionPreference = 'Stop'
        if ($events.Count -ne 2) { throw 'The service must offer only the two new taps.' }
        & $pipeline {
            param($settings, $one)
            Write-ClipTapUsage -Config $settings -Role Service -Events @($one)
        } $config $events[0]
        throw 'Stop after the first row.'
    }
    try {
        $null = Invoke-ClipTelegramService -Config $config -SaveEvents $partial -ErrorAction Ignore
        throw 'The service accepted a partial batch.'
    }
    catch {
        if ($_.Exception.Message -ne 'Stop after the first row.') { throw }
    }
    if (@(Read-TestTap $work).Count -ne 2) { throw 'The first row of the batch must be on disk.' }
    $retry = Invoke-ClipPipeline -Config $config -Role Service
    $last = Invoke-ClipTelegramService -Config $config -SaveEvents { throw 'An idle poll must not replay old taps.' }
    $rows = @(Read-TestTap $work)
    if ($retry.Status -ne 'Complete' -or $last.Events.Count -or $rows.Count -ne 3 -or
        @($rows.EventId | Sort-Object -Unique).Count -ne 3 -or (Sync-ClipTelegram -Config $config).Events.Count -ne 3) {
        throw 'A partial write must replay only missing rows and keep the full PC history.'
    }
}
finally { Clear-RunFixture @{ Root = $folder } }

Write-Output 'Service tests passed.'
