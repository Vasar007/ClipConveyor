#requires -Version 7.4
param(
    [ValidateSet('Ignore','SilentlyContinue','Mixed','BadVersion','BadRoute','WrongHost','BadStateScope',
        'BadStateVersion','InvalidChat','Scope','Busy','Discovery','Long','LostLong','RetryLong',
        'Lost','Removal','Reminder','Staggered','SilentFolder','SilentLong','SilentPost','SilentExpiry')]
    [string] $Probe,
    [ValidatePattern('\Aclip-fault-[a-zA-Z0-9._-]+\z')] [string] $Folder
)
. (Join-Path $PSScriptRoot 'Samples.ps1')

function Assert-Fault {
    param([string] $Case, [string] $Expected)
    $result = & pwsh -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -Probe $Case -Folder $root.Name 2>&1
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
    if ($Probe -eq 'SilentFolder') {
        $null = Request-ClipFolder @call -Folder 'First'
        $config.Telegram.OwnerId = 99
        $ErrorActionPreference = 'Continue'
        Request-ClipFolder @call -Folder 'Second' -ErrorAction Ignore
        return
    }
    if ($Probe -eq 'SilentLong') {
        $long.Id = '../invalid'
        $ErrorActionPreference = 'Continue'
        Request-ClipProcess @call -Raw $long -CostUsd 1 -ErrorAction SilentlyContinue
        return
    }
    if ($Probe -in 'SilentPost','SilentExpiry') {
        $raw = Initialize-TestRaw $config sample
        $clip = $raw.Candidates[0]
        $null = Send-ClipReview @call -Raw $raw -Candidate $clip
        if ($Probe -eq 'SilentPost') {
            Add-TestTap $config (Get-TestMessage $config Review) Post
            $null = Invoke-ClipTelegramService @call
            $clip.Decision = 'Post'
            $clip.TrimPath = Join-Path $config.Setup.Paths.Library 'absent.mp4'
            $ErrorActionPreference = 'Continue'
            Add-ClipPost @call -Raw $raw -Candidate $clip -ErrorAction Ignore
        }
        else {
            $config.Telegram.Responder = { throw 'Simulated polling failure.' }
            $ErrorActionPreference = 'Continue'
            Close-ClipReview @call -Raw $raw -ErrorAction SilentlyContinue
        }
        return
    }
    if ($Probe -eq 'InvalidChat') {
        $config.Telegram.Responder = { @{ ok = $true; result = @{ message_id = 31; chat = @{ id = @() } } } }
        Request-ClipFolder @call -Folder 'Arena'
        return
    }
    if ($Probe -in 'BadStateScope','BadStateVersion') {
        $null = Request-ClipFolder @call -Folder 'Arena'
        $path = Join-Path $config.Telegram.ServiceWork 'Telegram/Sandbox/Service/state.json'
        $state = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        if ($Probe -eq 'BadStateScope') { $state.Scope = @() } else { $state.Version = @() }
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
    $null = & pwsh -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -Probe unknown -Folder $root.Name 2>&1
    if (!$LASTEXITCODE -or (Test-Path -LiteralPath (Join-Path $root 'unknown'))) {
        throw 'An unknown probe created a fixture.'
    }
    foreach ($option in 'Ignore','SilentlyContinue') {
        Assert-Fault $option 'configured folder'
        $config = Get-TestConfig (Join-Path $root $option)
        if ((Get-ClipTelegramSandbox -Config $config).Messages.Count) {
            throw 'The caller bypassed the share path guard.'
        }
    }
    Assert-Fault SilentFolder 'does not match'
    Assert-Fault SilentLong 'Invalid clip identifier'
    Assert-Fault SilentPost 'configured folder'
    Assert-Fault SilentExpiry 'Simulated polling failure'
    $folderCase = Get-TestConfig (Join-Path $root 'SilentFolder')
    $longCase = Get-TestConfig (Join-Path $root 'SilentLong')
    $postCase = Get-TestConfig (Join-Path $root 'SilentPost')
    $expiryCase = Get-TestConfig (Join-Path $root 'SilentExpiry')
    if (@(Get-TestMessage $folderCase Folder).Count -ne 1 -or (Get-TestMessage $longCase Long) -or
        (Sync-ClipTelegram -Config $postCase).Queue.Count -or
        (Sync-ClipTelegram -Config $expiryCase).Raws[0].Candidates[0].Decision -ne 'Pending') {
        throw 'A silent caller bypassed the folder, queue or expiry guard.'
    }
    foreach ($case in 'Mixed','BadRoute','BadVersion') { Assert-Fault $case 'Invalid service request' }
    Assert-Fault WrongHost 'assigned host'
    Assert-Fault Scope 'does not match'
    Assert-Fault BadStateScope 'does not match'
    Assert-Fault BadStateVersion 'does not match'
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
    $config = Get-TestConfig (Join-Path $root 'Staggered')
    $call = @{ Config = $config; Now = $start }
    foreach ($id in 'retry','later') {
        $raw = Initialize-TestRaw $config $id
        $null = Send-ClipReview @call -Raw $raw -Candidate $raw.Candidates[0]
        $call.Now = $call.Now.AddDays(1)
    }
    Assert-Fault Staggered 'HTTP 429'
    $call.Now = $start.AddDays(4)
    $null = Invoke-ClipTelegramService @call
    $notices = @(Get-TestMessage $config Reminder)
    if ($notices.Count -ne 1 -or $notices[0].Text -notmatch '\b2\b') {
        throw 'Staggered reminders did not combine into one current count.'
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
    Add-TestTap $config $prompt 'Remove raw'
    $null = Invoke-ClipTelegramService @call
    if ((Sync-ClipTelegram @call).Raws[0].RawDecision) { throw 'An absent switch accepted an old Remove tap.' }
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
