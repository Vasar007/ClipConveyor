using namespace System.Collections
using namespace System.IO

function Get-TgQueue {
    param([IDictionary] $Service)
    $state = $Service.State
    $pending = $state.Queue.Values | Where-Object { $state.Messages[$_.Publication].Status -ne 'Sent' }
    switch ($Service.Options.QueueOrder) {
        NewFirst { $pending | Sort-Object Backlog, ApprovedAt, Sequence, Key }
        OldestFirst { $pending | Sort-Object ApprovedAt, Sequence, Key }
        default { throw 'Set the queue order to NewFirst or OldestFirst.' }
    }
}

function Get-TgStock {
    param([IDictionary] $Service)
    $root = Get-TgDirectory $Service.Directory @('Stock')
    $files = [DirectoryInfo]::new($root).GetFiles()
    $bytes = 0L
    foreach ($file in $files) { $bytes += $file.Length }
    $first = Get-TgQueue $Service | Where-Object { !$_.Stocked } | Select-Object -First 1
    $space = [long]$Service.Options.StockBytes - $bytes
    $full = $files.Count -ge $Service.Options.StockClips -or $space -le 0 -or $space -lt $first.Size
    return @{ Full = $full; Next = $first.Key; Root = $root }
}

function Get-TgStockPath {
    param([IDictionary] $Service, [IDictionary] $Item)
    if ($Item.Key -cnotmatch '\A[a-f0-9]{24}\z' -or
        $Item.Key -cne (Get-TgKey "Review/$($Item.RawId)/$($Item.Id)")) { throw 'Invalid stock key.' }
    $root = Get-TgDirectory $Service.Directory @('Stock')
    return [Path]::Combine($root, "$($Item.Key).mp4")
}

function Assert-TgStock {
    param([string] $Path, [IDictionary] $Item)
    Assert-TgFile $Path ([Path]::GetDirectoryName($Path))
    if ([FileInfo]::new($Path).Length -ne $Item.Size -or
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -cne $Item.Hash) {
        throw 'The cached video changed. Inspect it before retrying.'
    }
}

function Sync-TgStock {
    param([IDictionary] $Service)
    foreach ($item in $Service.State.Queue.Values) {
        if (!$item.Stocked -and !$item.Writing) { continue }
        $sent = $Service.State.Messages[$item.Publication].Status -eq 'Sent'
        $path = Get-TgStockPath $Service $item
        if ($item.Writing -or $sent -or ![File]::Exists($path)) {
            $exists = [File]::Exists($path)
            if ($exists) {
                Assert-TgStock $path $item
                if ($sent) { [File]::Delete($path) }
            }
            $item.Stocked = $exists -and !$sent
            $item.Writing = $false
            Save-TgState $Service
        }
    }
}

function Write-TgStock {
    param([IDictionary] $Service, [IDictionary] $Item, [string] $Content)
    $path = Get-TgStockPath $Service $Item
    if ([File]::Exists($path)) { throw 'A file already occupies the stock path.' }
    if ($Content.Length -ne 4 * [Math]::Ceiling($Item.Size / 3)) { throw 'Invalid upload length.' }
    $bytes = [Convert]::FromBase64String($Content)
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    if ($bytes.Length -ne $Item.Size -or $hash -cne $Item.Hash) { throw 'The upload differs from the review.' }

    $item.Writing = $true
    Save-TgState $Service
    # A partial upload must still count against both stock limits.
    $temp = [Path]::Combine([Path]::GetDirectoryName($path), [Path]::GetRandomFileName() + '.part')
    $stream = [File]::Open($temp, 'CreateNew', 'Write', 'None')
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    }
    finally { $stream.Dispose() }
    [File]::Move($temp, $path)
    $item.Writing = $false
    $item.Stocked = $true
    Save-TgState $Service
}

function Add-TgQueueItem {
    param([IDictionary] $Service, [IDictionary] $Data, [switch] $Upload)
    $raw = Get-TgRaw $Service $Data.RawId
    $clip = Get-TgCandidate $raw $Data.Id
    $review = $Service.State.Messages[$clip.Key]
    if ($clip.Decision -cne 'Post' -or $review.Status -ne 'Sent' -or !$clip.FileId) {
        throw 'The service needs a Post tap for this clip.'
    }
    Sync-TgStock $Service
    $item = $Service.State.Queue[$review.Key]
    if (!$item) {
        if ($Upload) { throw 'Register the clip before sending its file.' }
        $post = Get-TgMessage $Service Post $review.Subject
        $item = @{
            Key = $review.Key
            Publication = $post.Key
            RawId = $raw.Id
            Id = $clip.Id
            Backlog = $raw.Backlog
            ApprovedAt = $clip.DecidedAt
            Sequence = $clip.Sequence
            Stocked = $false
            Size = $review.Size
            Hash = $review.Hash
        }
        $Service.State.Queue[$item.Key] = $item
        Save-TgState $Service
    }

    $status = 'Queued'
    $stock = Get-TgStock $Service
    $wanted = !$stock.Full -and $stock.Next -ceq $item.Key
    if ($Service.State.Messages[$item.Publication].Status -eq 'Sent') { $status = 'Posted' }
    elseif ($Upload -and $wanted) {
        Write-TgStock $Service $item $Data.Content
        $wanted = $false
    }
    return @{ Status = $status; Id = $item.Id; Stocked = $item.Stocked; WantsFile = $wanted; Size = $item.Size }
}
