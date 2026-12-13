using namespace System.Collections

function Get-TgRaw {
    param([IDictionary] $Service, [string] $RawId)
    Assert-TgId $RawId
    $raw = $Service.State.Raws["raw-$RawId"]
    if (!$raw -or $raw.Id -cne $RawId) { throw 'Unknown recording.' }
    return $raw
}

function Get-TgCandidate {
    param([IDictionary] $Raw, [string] $Id)
    Assert-TgId $Id
    foreach ($clip in $Raw.Candidates) {
        if ($clip.Id -ceq $Id) { return $clip }
    }
    throw 'Unknown candidate.'
}

function Register-TgRaw {
    param([IDictionary] $Service, [IDictionary] $Data)
    Assert-TgId $Data.Id
    if (!(Test-TgName $Data.Game) -or $Data.Name -isnot [string] -or
        $Data.Name -match '[\p{Cc}/\\]' -or !$Data.Name -or $Data.Candidates -isnot [array]) {
        throw 'Invalid review data.'
    }
    $ids = @{}
    $candidates = foreach ($item in $Data.Candidates) {
        Assert-TgId $item.Id
        $start = [double]$item.Start
        $end = [double]$item.End
        if ($ids.ContainsKey($item.Id) -or $null -eq $item.Start -or ![double]::IsFinite($start) -or
            ![double]::IsFinite($end) -or $start -lt 0 -or $end -le $start -or
            $item.Caption -isnot [string] -or $item.Tags -isnot [array]) {
            throw 'Invalid candidate data.'
        }
        $ids[$item.Id] = $true
        foreach ($tag in $item.Tags) {
            if ($tag -isnot [string]) { throw 'Invalid candidate tag.' }
        }
        @{
            Id = $item.Id
            Start = $start
            End = $end
            Game = $Data.Game
            Decision = 'Pending'
            Actor = $null
            Caption = $item.Caption
            Tags = $item.Tags
            Comments = @()
            OwnerTags = @()
            DropReason = $null
            MessageId = $null
            FileId = $null
        }
    }

    $key = "raw-$($Data.Id)"
    $raw = $Service.State.Raws[$key]
    if (!$raw) {
        $raw = @{
            Id = $Data.Id
            Name = $Data.Name
            Game = $Data.Game
            Backlog = $Data.Backlog -eq $true
            Candidates = @($candidates)
            RawDecision = $null
        }
        $Service.State.Raws[$key] = $raw
    }
    else {
        if ($raw.Id -cne $Data.Id -or $raw.Game -cne $Data.Game -or
            $raw.Candidates.Count -ne $Data.Candidates.Count) { throw 'The review set changed.' }
        foreach ($candidate in $candidates) {
            $saved = Get-TgCandidate $raw $candidate.Id
            if ($saved.Start -ne $candidate.Start -or $saved.End -ne $candidate.End) {
                throw 'The review times changed.'
            }
        }
    }
    return $raw
}

function Register-TgQuestion {
    param([IDictionary] $Service, [IDictionary] $Data)
    if ($Data.Kind -isnot [string]) { throw 'Invalid question type.' }
    switch -CaseSensitive ($Data.Kind) {
        Folder {
            if (!(Test-TgName $Data.Folder)) { throw 'Invalid folder name.' }
            $card = Get-TgMessage $Service Folder $Data.Folder.ToUpperInvariant()
            if (!$card.Folder) {
                $card.Folder = $Data.Folder
                $card.Game = $Data.Folder
                $card.Decision = 'Pending'
            }
        }
        Long {
            Assert-TgId $Data.Id
            if (!(Test-TgName $Data.Game) -or $Data.Duration -le 0 -or $Data.Size -le 0 -or
                ![double]::IsFinite($Data.CostUsd) -or $Data.CostUsd -lt 0) { throw 'Invalid approval data.' }
            $card = Get-TgMessage $Service Long $Data.Id
            if ($card.Status -eq 'Ready') {
                $card.Id = $Data.Id
                $card.Game = $Data.Game
                $card.Duration = $Data.Duration
                $card.Size = $Data.Size
                $card.CostUsd = $Data.CostUsd
                $card.Decision = 'Pending'
            }
        }
        Review {
            $raw = Register-TgRaw $Service $Data.Raw
            $clip = Get-TgCandidate $raw $Data.Id
            if ($Data.Hash -cnotmatch '\A[A-F0-9]{64}\z' -or $Data.Size -le 0 -or $Data.Size -ge 50000000) {
                throw 'Invalid review file details.'
            }
            if ($clip.Decision -ne 'Pending') {
                return @{ Status = 'Closed'; Decision = $clip.Decision; Id = $clip.Id }
            }
            $card = Get-TgMessage $Service Review "$($raw.Id)/$($clip.Id)"
            if ($card.Hash -and $card.Hash -cne $Data.Hash) { throw 'The review file changed.' }
            if ($card.Status -eq 'Ready') {
                $current = Get-TgCandidate $Data.Raw $clip.Id
                $clip.Caption = $current.Caption
                $clip.Tags = $current.Tags
            }
            $card.Id = $clip.Id
            $card.RawId = $raw.Id
            $card.Game = $raw.Game
            $card.Hash = $Data.Hash
            $card.Size = $Data.Size
            $clip.Key = $card.Key
        }
        default { throw 'Unknown question.' }
    }
    Save-TgState $Service
    return @{
        Status = $card.Status
        Subject = $card.Subject
        Folder = $card.Folder
        Game = $card.Game
        Id = $card.Id
        Decision = $card.Decision
        MessageId = $card.MessageId
        FileId = $card.FileId
    }
}

function Register-TgReceipt {
    param([IDictionary] $Service, [IDictionary] $Data)
    $card = $Service.State.Messages[$Data.Key]
    if ($card.Kind -notin 'Folder','Long','Review' -or $card.Key -cne $Data.Key) {
        throw 'Unknown question.'
    }
    if ($card.Status -eq 'Sent') {
        if ($card.MessageId -ne $Data.MessageId -or $card.FileId -cne $Data.FileId) {
            throw 'The receipt conflicts with a previous message.'
        }
    }
    else {
        $card.AttemptAt = ([DateTimeOffset]$Data.SentAt).ToUniversalTime().ToString('o')
        if ($card.Kind -eq 'Review') {
            $raw = Get-TgRaw $Service $card.RawId
            $clip = Get-TgCandidate $raw $card.Id
            $clip.MessageId = [long]$Data.MessageId
            $clip.FileId = $Data.FileId
            $clip.SentAt = $card.AttemptAt
        }
        Complete-TgMessage $Service $card $Data.MessageId $Data.FileId
    }
    return @{ Status = 'Bound' }
}

function Get-TgSnapshot {
    param([IDictionary] $Service)
    Sync-TgStock $Service
    $folders = @()
    $long = @()
    foreach ($card in $Service.State.Messages.Values) {
        if ($card.Kind -eq 'Folder') {
            $folders += @{ Folder = $card.Folder; Game = $card.Game; Decision = $card.Decision }
        }
        if ($card.Kind -eq 'Long') { $long += @{ Id = $card.Id; Decision = $card.Decision } }
    }
    $stock = Get-TgStock $Service
    $queue = foreach ($item in Get-TgQueue $Service) {
        @{ RawId = $item.RawId; Id = $item.Id; Stocked = $item.Stocked }
    }
    return @{
        Status = 'Synced'
        Folders = $folders
        Long = $long
        Raws = @($Service.State.Raws.Values)
        Queue = @($queue)
        StockFull = $stock.Full
        Events = $Service.State.Events
    }
}

function Invoke-TgReceiver {
    param([IDictionary] $Config, [IDictionary] $Request, [DateTimeOffset] $Now)
    $service = Get-TgContext $Config Service $Now
    if (($Request.Version -isnot [int] -and $Request.Version -isnot [long]) -or $Request.Version -ne 1 -or
        $Request.Route -isnot [string] -or $Request.Route -cne $service.Route -or
        $Request.Operation -isnot [string] -or $Request.Data -isnot [IDictionary]) {
        throw 'Invalid service request.'
    }
    Invoke-TgLocked $service {
        param($server)
        $payload = $Request.Data
        switch -CaseSensitive ($Request.Operation) {
            Sync { Get-TgSnapshot $server }
            Prepare { Register-TgQuestion $server $payload }
            Bind { Register-TgReceipt $server $payload }
            Prompt {
                $raw = Register-TgRaw $server $payload
                $raw.Prompt = $true
                Save-TgState $server
                @{ Status = 'Registered'; Id = $raw.Id }
            }
            Queue { Add-TgQueueItem $server $payload }
            Stock { Add-TgQueueItem $server $payload -Upload }
            Expire { Close-TgRaw $server $payload }
            default { throw 'Unsupported service operation.' }
        }
    }
}
