#requires -Version 7.4
param([string] $Probe, [ValidatePattern('^clip-fault-[a-zA-Z0-9._-]+$')] [string] $Folder)
. (Join-Path $PSScriptRoot 'Samples.ps1')

function Assert-Fault {
    param([string] $Case, [string] $Expected)
    $result = & pwsh -NoLogo -NoProfile -File $PSCommandPath -Probe $Case -Folder $root.Name 2>&1
    if (!$LASTEXITCODE -or ($result -join ' ') -notmatch [regex]::Escape($Expected)) {
        throw "The $Case probe did not fail as expected."
    }
}

$start = [DateTimeOffset]'2031-02-01T07:00:00Z'
$long = @{ Id = 'long'; Game = 'Relay Test'; Duration = 350; Size = 9218 }
if ($Probe) {
    $fixture = Join-Path ([IO.Path]::GetTempPath()) $Folder
    $config = Get-TestConfig (Join-Path $fixture $Probe)
    $call = @{ Config = $config; Now = $start }
    if ($Probe -in 'LostLong','RetryLong') {
        $config = Get-TestConfig (Join-Path $fixture 'LostLong')
        $config.Telegram.Responder = { throw 'Lost cost receipt.' }
        $cost = if ($Probe -eq 'LostLong') { 0.1 } else { 1.4 }
        Request-ClipProcess -Config $config -Raw $long -CostUsd $cost -Now $start
        return
    }
    if ($Probe -in 'Ignore','SilentlyContinue') {
        $raw = Initialize-TestRaw $config outside
        $raw.Candidates[0].SharePath = $raw.Candidates[0].TrimPath
        $ErrorActionPreference = 'Continue'
        Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[0] -ErrorAction $Probe
        return
    }
    if ($Probe -eq 'InvalidChat') {
        $config.Telegram.Responder = { @{ ok = $true; result = @{ message_id = 31; chat = @{ id = @() } } } }
        Request-ClipFolder @call -Folder 'Arena'
        return
    }
    if ($Probe -eq 'InvalidState') {
        $null = Request-ClipFolder @call -Folder 'Arena'
        $path = Join-Path $config.Telegram.ServiceWork 'Telegram/Sandbox/Service/state.json'
        $state = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        $state.Scope = @()
        $state.Version = @()
        $state | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path
        Sync-ClipTelegram @call
        return
    }
    if ($Probe -eq 'Scope') {
        $null = Request-ClipFolder @call -Folder 'Arena'
        $config.Telegram.OwnerId = 99
        Sync-ClipTelegram @call
        return
    }
    if ($Probe -eq 'Busy') {
        $config.Telegram.LockTimeoutSeconds = 0.1
        $null = Sync-ClipTelegram @call
        $path = Join-Path $config.Telegram.ServiceWork 'Telegram/Sandbox/Service/state.lock'
        $held = [IO.File]::Open($path, 'Open', 'ReadWrite', 'None')
        try { Sync-ClipTelegram @call }
        finally { $held.Dispose() }
        return
    }
    if ($Probe -eq 'Discovery') {
        $config.Setup.Preset = 'PCOnly'
        Find-ClipTelegramChat -Config $config
        return
    }
    if ($Probe -in 'Mixed','BadVersion','BadRoute','WrongHost') {
        $config.Setup.Preset = 'Split'
        $config.Setup.LocalTarget = 'Service'
        $client = Get-TestConfig (Join-Path $fixture 'Client')
        $client.Telegram.OwnerId = 1L
        $client.Telegram.ChannelId = -1L
        $client.Telegram.Mode = 'Live'
        $client.Setup.Preset = 'Split'
        $client.Setup.LocalTarget = 'PC'
        $client.Setup.Tools = @{ Ssh = 'unused' }
        if ($Probe -eq 'WrongHost') {
            $client.Setup.LocalTarget = 'Service'
            Sync-ClipTelegram -Config $client
            return
        }
        $module = Get-Module Telegram
        & $module {
            param($offline, $online, $kind)
            function Invoke-ClipSshExchange {
                param($Config, $Request)
                if ($Config.Telegram.Mode -ne 'Live') { throw 'Expected a live request.' }
                Invoke-TgReceiver $offline $Request ([DateTimeOffset]::UtcNow)
            }
            if ($kind -eq 'Mixed') { Sync-ClipTelegram -Config $online; return }
            $context = Get-TgContext $offline PC ([DateTimeOffset]::UtcNow)
            $request = @{ Version = 1; Route = $context.Route; Operation = 'Sync'; Data = @{} }
            if ($kind -eq 'BadVersion') { $request.Version = @() } else { $request.Route = @() }
            Invoke-TgReceiver $offline $request ([DateTimeOffset]::UtcNow)
        } $config $client $Probe
        return
    }
    $config.Telegram.Responder = {
        param($method)
        if ($method -eq 'sendMessage') {
            if ($Probe -eq 'Lost') { throw 'Simulated lost raw prompt.' }
            @{ ok = $false; error_code = 429; parameters = @{ retry_after = 10 } }
        }
    }.GetNewClosure()
    if ($Probe -eq 'Long') { Request-ClipProcess @call -Raw $long -CostUsd 0.1 }
    else {
        $call.Now = $start.AddDays(3)
        Invoke-ClipTelegramService @call
    }
    return
}

$root = [IO.Directory]::CreateTempSubdirectory('clip-fault-')
try {
    foreach ($option in 'Ignore','SilentlyContinue') {
        Assert-Fault $option 'configured folder'
        $config = Get-TestConfig (Join-Path $root $option)
        if ((Get-ClipTelegramSandbox -Config $config).Messages.Count) {
            throw 'The caller bypassed the share path guard.'
        }
    }
    foreach ($case in 'Mixed','BadRoute','BadVersion') { Assert-Fault $case 'Invalid service request' }
    Assert-Fault WrongHost 'assigned host'
    Assert-Fault Scope 'does not match'
    Assert-Fault InvalidState 'does not match'
    Assert-Fault InvalidChat 'expected chat'
    Assert-Fault Busy 'Could not lock Telegram state'
    Assert-Fault Discovery 'live polling host'

    $config = Get-TestConfig (Join-Path $root 'Long')
    $call = @{ Config = $config; Now = $start.AddMinutes(1) }
    Assert-Fault Long 'HTTP 429'
    $null = Request-ClipProcess @call -Raw $long -CostUsd 1.4
    $null = Invoke-ClipTelegramService @call
    foreach ($kind in 'Long','Batch') {
        if (!(Get-TestMessage $config $kind).Text.Contains('1.4 USD')) { throw 'Stale approval cost.' }
    }

    $config = Get-TestConfig (Join-Path $root 'LostLong')
    $call.Config = $config
    Assert-Fault LostLong 'Lost cost receipt'
    Assert-Fault RetryLong 'unknown Telegram send'
    $lost = (Get-ClipTelegramPending @call -Role PC).Pending[0]
    $null = Resolve-ClipTelegramSend @call -Role PC -Key $lost.Key -Outcome Sent -MessageId 31
    $null = Sync-ClipTelegram @call
    $null = Invoke-ClipTelegramService @call
    if (!(Get-TestMessage $config Batch).Text.Contains('0.1 USD')) {
        throw 'A retry changed the price on a sent question.'
    }

    foreach ($case in 'Lost','Removal','Reminder') {
        $config = Get-TestConfig (Join-Path $root $case)
        $call = @{ Config = $config; Now = $start }
        $raw = Initialize-TestRaw $config sample
        $receipt = Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[0]
        if ($case -ne 'Reminder') {
            $null = Add-ClipTelegramUpdate @call -MessageId $receipt.MessageId -Text '/raw'
        }
        $call.Now = $start.AddDays(3).AddMinutes(1)
        if ($case -eq 'Lost') {
            Assert-Fault $case 'Simulated lost raw prompt.'
            $lost = (Get-ClipTelegramPending @call -Role Service).Pending[0]
            $null = Add-ClipTelegramUpdate @call -MessageId 53 -Data "$($lost.Key).Keep"
            $call.Now = $start.AddDays(30)
            if ((Close-ClipReview @call -Raw $raw).Status -ne 'Conflict') {
                throw 'Expiry overtook a Keep tap on an unresolved prompt.'
            }
            $null = Resolve-ClipTelegramSend @call -Role Service -Key $lost.Key -Outcome Sent -MessageId 53
            if ((Close-ClipReview @call -Raw $raw).Status -ne 'Conflict' -or
                (Sync-ClipTelegram @call).Raws[0].RawDecision -ne 'Keep') {
                throw 'The reconciled recording lost the Keep tap.'
            }
        }
        elseif ($case -eq 'Removal') {
            Assert-Fault $case 'HTTP 429'
            $config.Recordings.RemovalEnabled = $false
            $null = Invoke-ClipTelegramService @call
            $message = Get-TestMessage $config Raw
            if ($message.Buttons.Text -contains 'Remove raw') { throw 'The retry offered a disabled action.' }
        }
        else {
            Assert-Fault $case 'HTTP 429'
            Add-TestTap $config (Get-TestMessage $config Review) Post
            $null = Invoke-ClipTelegramService @call
            if (Get-TestMessage $config Reminder) { throw 'The retry counted a closed review.' }
        }
    }
    $config = Get-TestConfig (Join-Path $root 'Switch')
    $call.Config = $config
    $raw = Initialize-TestRaw $config switch
    $raw.Candidates = @()
    $null = Request-ClipRawDecision @call -Raw $raw
    $null = Invoke-ClipTelegramService @call
    $prompt = Get-TestMessage $config Raw
    $config.Recordings.RemovalEnabled = $false
    Add-TestTap $config $prompt 'Remove raw'
    $null = Invoke-ClipTelegramService @call
    if ((Sync-ClipTelegram @call).Raws[0].RawDecision) { throw 'An old button bypassed the removal switch.' }
    $config.Remove('Recordings')
    $other = Initialize-TestRaw $config unset
    $other.Candidates = @()
    $null = Request-ClipRawDecision @call -Raw $other
    $null = Invoke-ClipTelegramService @call
    if (@(Get-TestMessage $config Raw)[-1].Buttons.Text -contains 'Remove raw') {
        throw 'An absent switch offered a destructive action.'
    }
    'Caller preferences, route binding and retries passed.'
}
finally {
    if ($root.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
        Remove-Item -LiteralPath $root.FullName -Recurse -Force
    }
}
