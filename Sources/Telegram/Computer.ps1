using namespace System.Collections
using namespace System.IO

function Invoke-TgExchange {
    param([IDictionary] $Pc, [string] $Operation, [IDictionary] $Data = @{})
    $request = @{
        Version = 1
        Route = $Pc.Route
        Operation = $Operation
        Data = $Data
    }
    if ($Pc.Remote) {
        $result = Invoke-ClipSshExchange -Config $Pc.Config -Request $request
    }
    else {
        $result = Invoke-TgReceiver $Pc.Config $request $Pc.Now
    }
    if ($result -isnot [IDictionary] -or !$result.Status) { throw 'Missing service receipt.' }
    return $result
}

function Sync-TgReceipt {
    param([IDictionary] $Pc, [IDictionary] $Card)
    if ($Card.Bound) { return }
    $receipt = @{
        Key = $Card.Key
        MessageId = $Card.MessageId
        FileId = $Card.FileId
        SentAt = $Card.SentAt
    }
    $reply = Invoke-TgExchange $Pc Bind $receipt
    if ($reply.Status -ne 'Bound') { throw 'The service did not bind the message.' }
    $Card.Bound = $true
    Save-TgState $Pc
}

function Sync-ClipTelegram {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    Invoke-TgLocked (Get-TgContext $Config PC $Now) {
        param($pc)
        foreach ($card in $pc.State.Messages.Values) {
            if ($card.Kind -in 'Folder','Long','Review' -and $card.Status -eq 'Sent') {
                Sync-TgReceipt $pc $card
            }
        }
        $snapshot = Invoke-TgExchange $pc Sync
        if ($snapshot.Status -ne 'Synced') { throw 'Could not read the decisions.' }
        $snapshot
    }
}

function Send-TgQuestion {
    param([IDictionary] $Pc, [IDictionary] $Data, [string] $Text, [string] $Path)
    $subject = switch ($Data.Kind) {
        Folder { $Data.Folder.ToUpperInvariant() }
        Long { $Data.Id }
        Review { "$($Data.Raw.Id)/$($Data.Id)" }
    }
    $card = Get-TgMessage $Pc $Data.Kind $subject
    # Bind an earlier send before a retry can change the terms on the service.
    if ($card.Status -eq 'Uncertain') { throw 'Resolve the unknown Telegram send before retrying.' }
    if ($card.Status -eq 'Sent') { Sync-TgReceipt $Pc $card }
    $reply = Invoke-TgExchange $Pc Prepare $Data
    if ($reply.Status -eq 'Ready') {
        if ($reply.Subject -cne $card.Subject -or $card.Status -eq 'Sent') { throw 'Question receipt mismatch.' }
        Send-TgMessage $Pc $card $Text -UploadPath $Path
        Sync-TgReceipt $Pc $card
        $reply.Status = $card.Status
        $reply.MessageId = $card.MessageId
        $reply.FileId = $card.FileId
    }
    return $reply
}

function Request-ClipFolder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [string] $Folder,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    if (!(Test-TgName $Folder)) { throw 'Provide one safe folder name.' }
    Invoke-TgLocked (Get-TgContext $Config PC $Now) {
        param($pc)
        $question = "Take recordings from ${Folder}? Reply with a library name before you tap Take."
        Send-TgQuestion $pc @{ Kind = 'Folder'; Folder = $Folder } $question
    }
}

function Request-ClipProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [Parameter(Mandatory)] [double] $CostUsd,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    Assert-TgId $Raw.Id
    $duration = [double]$Raw.Duration
    if (![double]::IsFinite($duration) -or $duration -le 0 -or $Config.Telegram.LongSeconds -le 0) {
        throw 'Provide a positive recording length and limit.'
    }
    if ($duration -le $Config.Telegram.LongSeconds) { return @{ Id = $Raw.Id; Decision = 'Process' } }
    $data = @{
        Kind = 'Long'
        Id = $Raw.Id
        Game = $Raw.Game
        Duration = $duration
        Size = [long]$Raw.Size
        CostUsd = $CostUsd
    }
    Invoke-TgLocked (Get-TgContext $Config PC $Now) {
        param($pc)
        $question = "Process $($Raw.Game)? $duration s, $($Raw.Size) bytes. Estimated cost: $CostUsd USD."
        Send-TgQuestion $pc $data $question
    }
}

function Get-TgRawData {
    param([IDictionary] $Raw)
    $candidates = foreach ($clip in $Raw.Candidates) {
        @{
            Id = $clip.Id
            Start = $clip.Start
            End = $clip.End
            Caption = $clip.Caption
            Tags = @($clip.Tags)
        }
    }
    return @{
        Id = $Raw.Id
        Name = [Path]::GetFileName($Raw.Path)
        Game = $Raw.Game
        Candidates = @($candidates)
        Backlog = $Raw.Backlog -eq $true
    }
}

function Send-ClipReview {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [Parameter(Mandatory)] [IDictionary] $Candidate,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    $clip = Get-TgCandidate $Raw $Candidate.Id
    if ($clip.SharePath -cne $Candidate.SharePath) { throw 'The review file does not match the candidate.' }
    $path = $clip.SharePath
    Assert-TgFile $path (Join-Path $Config.Setup.Paths.Work 'Media')
    $size = [FileInfo]::new($path).Length
    if ($size -ge 50000000) { throw 'The share copy must be smaller than 50 MB.' }
    $data = @{
        Kind = 'Review'
        Raw = Get-TgRawData $Raw
        Id = $Candidate.Id
        Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        Size = $size
    }
    Invoke-TgLocked (Get-TgContext $Config PC $Now) {
        param($pc)
        Send-TgQuestion $pc $data (Format-ClipCaption $Config $clip) $path
    }
}

function Request-ClipRawDecision {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    $pc = Get-TgContext $Config PC $Now
    Invoke-TgExchange $pc Prompt (Get-TgRawData $Raw)
}

function Add-ClipPost {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [Parameter(Mandatory)] [IDictionary] $Candidate,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    if ($Candidate.Decision -cne 'Post') { throw 'Only an approved clip can enter the queue.' }
    Assert-TgFile $Candidate.TrimPath $Config.Setup.Paths.Library
    Assert-TgFile $Candidate.SharePath (Join-Path $Config.Setup.Paths.Work 'Media')
    if ([Path]::GetFullPath($Candidate.TrimPath) -eq [Path]::GetFullPath($Raw.Path)) {
        throw 'The recording cannot serve as its own trim.'
    }
    $pc = Get-TgContext $Config PC $Now
    $data = @{ RawId = $Raw.Id; Id = $Candidate.Id }
    $reply = Invoke-TgExchange $pc Queue $data
    if ($reply.WantsFile) {
        if ([FileInfo]::new($Candidate.SharePath).Length -ne $reply.Size) { throw 'The share size changed.' }
        $data.Content = [File]::ReadAllBytes($Candidate.SharePath)
        $reply = Invoke-TgExchange $pc Stock $data
    }
    return $reply
}

function Close-ClipReview {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )
    $ErrorActionPreference = 'Stop'
    $pc = Get-TgContext $Config PC $Now
    $items = foreach ($clip in $Raw.Candidates) { @{ Id = $clip.Id; Decision = $clip.Decision } }
    Invoke-TgExchange $pc Expire @{ RawId = $Raw.Id; RawDecision = $Raw.RawDecision; Candidates = @($items) }
}
