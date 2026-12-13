#Requires -Version 7.4
[CmdletBinding()]
param([switch] $Split)

$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
foreach ($module in 'Setup', 'Recordings', 'Media', 'Telegram') {
    Import-Module -Name "$project/Sources/$module/$module.psm1" -Scope Local
}

function Invoke-DemoPass {
    param([string] $Role, [string] $Path)

    $result = & "$project/Invoke-ClipConveyor.ps1" -Role $Role -ConfigPath $Path
    if ($result -isnot [System.Collections.IDictionary] -or $result.Status -ne 'Complete') {
        throw "The $Role run stopped with status $($result.Status). Read the local run report."
    }
}

# A custom temporary folder can point into a checkout.
$temp = [IO.Path]::GetTempPath()
if ($temp -match '^[\\/]{2}') {
    throw 'Set the temporary folder to a local path.'
}
for ($dir = [IO.DirectoryInfo]::new($temp); $null -ne $dir; $dir = $dir.Parent) {
    if ($dir.FullName -eq $project -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        (Test-Path -LiteralPath (Join-Path $dir.FullName '.git'))) {
        throw 'Use a temporary folder outside Git with no links in its path.'
    }
}
$root = [IO.Directory]::CreateTempSubdirectory('ClipDemo-').FullName
$configPath = Join-Path $root 'ClipConveyor.local.json'
$servicePath = $configPath
$answerPath = Join-Path $root 'Answer.json'
$paths = @{}
foreach ($name in 'Work', 'Recorder', 'Library', 'Quarantine', 'Taste') {
    $paths[$name] = [IO.Directory]::CreateDirectory((Join-Path $root $name)).FullName
}
$paths.GoldManifest = Join-Path $root 'Gold.json'

# Keep the demo independent of edits to the example configuration.
$settings = @{
    Setup = @{
        Preset = 'PCOnly'
        LocalTarget = 'PC'
        Paths = $paths
        Guard = @{ Processes = @(); MaxCpuPercent = 0; MinFreeMemoryMB = 0; MinFreeDiskGB = 0 }
        Notification = @{ Enabled = $false }
    }
    Media = @{ Encoder = 'Software' }
    Recordings = @{
        Allow = @('Demo')
        GameMap = @{ Demo = 'Demo' }
        IntakeMode = 'Copy'
        StabilitySeconds = 1
        RemovalEnabled = $false
        RetentionEnabled = $false
    }
    Telegram = @{ Mode = 'Sandbox' }
    Pipeline = @{ Convert = $true; OfflineResult = $answerPath }
}
if ($Split) {
    $servicePath = Join-Path $root 'Service.local.json'
    $serviceWork = [IO.Directory]::CreateDirectory((Join-Path $root 'Service')).FullName
    $settings.Setup.Preset = 'Split'
    $settings.Telegram.ServiceWork = $serviceWork
    @{
        Setup = @{ Preset = 'Split'; LocalTarget = 'Service'; Paths = @{ Work = $serviceWork } }
        Telegram = $settings.Telegram
        Recordings = @{ RemovalEnabled = $false }
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $servicePath
}
$settings | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath
@{
    Candidates = @(
        @{
            Start = 0; End = 24; Score = 0.9; Game = 'Demo'
            Reason = 'Opening sequence'; Caption = 'The first round'; Tags = @('opening')
        }
        @{
            Start = 30; End = 54; Score = 0.8; Game = 'Demo'
            Reason = 'Closing sequence'; Caption = 'The last round'; Tags = @('finish')
        }
    )
} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $answerPath

$config = Get-ClipConfiguration -ConfigPath $configPath
$folder = [IO.Directory]::CreateDirectory((Join-Path $paths.Recorder 'Demo'))
$original = Join-Path $folder.FullName 'Demo 2026.01.15 - 12.30.00.00.DVR.mp4'
$null = & "$project/Tests/Media/New-Sample.ps1" -OutputPath $original
$hash = (Get-FileHash -LiteralPath $original -Algorithm SHA256).Hash

Invoke-DemoPass PC $configPath
$records = @(Get-ClipRecord -Config $config)
if ($records.Count -ne 1 -or $records[0].Candidates.Count -ne 2) {
    throw 'The demo expected one recording with two clips.'
}
$shares = @{}
foreach ($clip in $records[0].Candidates) {
    if ($clip.TrimPath -or $shares.ContainsValue($clip.SharePath)) {
        throw 'Each clip needs its own review copy and no trim before a decision.'
    }
    $duration = $clip.End - $clip.Start
    if (-not (Test-ClipOutput -Config $config -Kind Share -Path $clip.SharePath -ExpectedDuration $duration)) {
        throw 'The demo could not read a valid review copy.'
    }
    $shares[$clip.Id] = $clip.SharePath
}

$sandbox = Get-ClipTelegramSandbox -Config $config
$reviews = @($sandbox.Messages | Where-Object {
    $_.Buttons.Text -contains 'Post' -and $_.Buttons.Text -contains 'Drop'
})
if ($reviews.Count -ne 2) {
    throw 'The sandbox did not receive two review messages.'
}
$choices = 'Post', 'Drop'
for ($i = 0; $i -lt $choices.Count; $i++) {
    $message = $reviews[$i]
    $button = $message.Buttons | Where-Object Text -eq $choices[$i]
    $null = Add-ClipTelegramUpdate -Config $config -MessageId $message.MessageId -Data $button.Data
}

if ($Split) { Invoke-DemoPass Service $servicePath }
Invoke-DemoPass PC $configPath
$record = Get-ClipRecord -Config $config -Id $records[0].Id
$post = @($record.Candidates | Where-Object Decision -eq 'Post')
$drop = @($record.Candidates | Where-Object Decision -eq 'Drop')
if ($post.Count -ne 1 -or $drop.Count -ne 1) {
    throw 'The recording needs one Post and one Drop decision.'
}
$trim = $post[0].TrimPath
$duration = $post[0].End - $post[0].Start
if (-not (Test-ClipOutput -Config $config -Kind Trim -Path $trim -ExpectedDuration $duration)) {
    throw 'The approved clip has no valid trim.'
}
if ($drop[0].TrimPath -or (Test-Path -LiteralPath $shares[$drop[0].Id])) {
    throw 'A file remains for the dropped clip.'
}
if ((Get-FileHash -LiteralPath $original -Algorithm SHA256).Hash -ne $hash) {
    throw 'The original recording changed.'
}

$queue = (Sync-ClipTelegram -Config $config).Queue
if ($queue.Count -ne 1 -or $queue[0].Id -ne $post[0].Id -or !$queue[0].Stocked) {
    throw 'The sandbox needs one approved clip in stock.'
}

# Simulate a later posting slot without a timer or a change to the system clock.
$service = Get-ClipConfiguration -ConfigPath $servicePath
$slot = [DateTimeOffset]::UtcNow.AddDays(1)
$published = Invoke-ClipTelegramService -Config $service -Now $slot
$repeat = Invoke-ClipTelegramService -Config $service -Now $slot
if ($published.Posted.Id -ne $post[0].Id -or $repeat.Posted) {
    throw 'The sandbox must post the approved clip once.'
}

[ordered]@{
    Root = $root
    ConfigPath = $configPath
    ServiceConfigPath = $servicePath
    Posted = 1
    OriginalPath = $original
    OriginalSha256 = $hash
    SharePath = $post[0].SharePath
    TrimPath = $trim
    RemovedSharePath = $shares[$drop[0].Id]
}
