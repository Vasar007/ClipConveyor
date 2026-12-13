using namespace System.Collections

function Get-TgSlot {
    param([IDictionary] $Service, [DateTimeOffset] $Local)
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($Service.Options.TimeZone)
    $slots = @($Service.Options.Slots | Sort-Object -Descending -Unique)
    foreach ($slot in $slots) {
        if ($slot -isnot [string] -or $slot -notmatch '\A([01]\d|2[0-3]):[0-5]\d\z') {
            throw 'Use HH:mm for each posting slot.'
        }
    }
    foreach ($date in $Local.Date, $Local.Date.AddDays(-1)) {
        foreach ($slot in $slots) {
            $time = $date.Add([TimeSpan]::ParseExact($slot, 'hh\:mm', [cultureinfo]::InvariantCulture))
            if ($time -le $Local.DateTime -and !$zone.IsInvalidTime($time)) {
                return $time.ToString('yyyy-MM-dd/HH:mm', [cultureinfo]::InvariantCulture)
            }
        }
    }
}

function Send-TgPost {
    param([IDictionary] $Service, [DateTimeOffset] $Local)
    $state = $Service.State
    $slot = Get-TgSlot $Service $Local
    if (!$slot -or $Service.Options.PostsPerDay -le 0) { return }
    $day = $Local.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
    $used = 0
    foreach ($card in $state.Messages.Values) {
        if ($card.Kind -ne 'Post' -or $card.Status -eq 'Ready') { continue }
        if ($card.Slot -eq $slot) { return }
        if ($card.Day -eq $day) { $used++ }
    }
    if ($used -ge $Service.Options.PostsPerDay) {
        $state.EmptySlot = $slot
        Save-TgState $Service
        return
    }
    if ($state.EmptySlot -eq $slot -and $slot -ne $Local.ToString('yyyy-MM-dd/HH:mm', [cultureinfo]::InvariantCulture)) {
        return
    }

    $editing = $false
    $pendingEdits = @{}
    foreach ($tap in $state.Deferred) {
        if ($tap.Action -ceq 'Caption') { $pendingEdits[$tap.Key] = $true }
    }
    foreach ($item in Get-TgQueue $Service) {
        $post = $state.Messages[$item.Publication]
        if ($post.Status -ne 'Ready') { continue }
        $raw = Get-TgRaw $Service $item.RawId
        $clip = Get-TgCandidate $raw $item.Id
        if ($clip.Decision -cne 'Post' -or !$clip.FileId) { throw 'The queue lacks approval.' }
        if ($clip.CaptionKey -or $pendingEdits[$item.Key]) { $editing = $true; continue }
        $post.Slot = $slot
        $post.Day = $day
        $caption = Format-ClipCaption $Service.Config $clip
        if (!$post.InvalidFileId) { Send-TgMessage $Service $post $caption -Video $clip.FileId }
        if ($post.Status -ne 'Sent') {
            if (!$item.Stocked) {
                $warning = Get-TgMessage $Service Missing $item.Key
                if ($warning.Status -eq 'Ready') {
                    Send-TgMessage $Service $warning "Clip $($item.Id) needs a file from the PC. Trying the next clip."
                }
                continue
            }
            $path = Get-TgStockPath $Service $item
            Assert-TgStock $path $item
            Send-TgMessage $Service $post $caption -UploadPath $path
        }
        Sync-TgStock $Service
        return @{ Id = $item.Id; RawId = $item.RawId; MessageId = $post.MessageId }
    }
    if (!$editing) {
        $state.EmptySlot = $slot
        Save-TgState $Service
    }
}

function Invoke-ClipTelegramService {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow,
        [scriptblock] $SaveEvents
    )
    $ErrorActionPreference = 'Stop'
    $context = Get-TgContext $Config Service $Now
    $context.SaveEvents = $SaveEvents
    Invoke-TgLocked $context {
        param($service)
        $local = Get-TgLocalTime $service
        $day = $local.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
        $drained = Receive-TgUpdate $service
        Sync-TgStock $service
        Send-TgPrompt $service
        Send-TgBatch $service $day
        Send-TgReminder $service
        $posted = if ($drained) { Send-TgPost $service $local }
        Send-TgReport $service

        $state = $service.State
        $events = @()
        if ($state.Events.Count -gt [int]$state.ReportedEvents) {
            $events = @($state.Events | Select-Object -Skip ([int]$state.ReportedEvents))
            # A failed log write must leave this batch available on the next poll.
            if ($service.SaveEvents) { $null = & $service.SaveEvents $events }
        }
        $state.ReportedEvents = $state.Events.Count
        Save-TgState $service
        @{ Status = 'Complete'; Posted = $posted; Events = $events }
    }
}
