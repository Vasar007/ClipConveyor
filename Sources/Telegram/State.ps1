using namespace System.Collections
using namespace System.IO

function Get-TgKey {
    param([string] $Text)
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))
    return [Convert]::ToHexString($hash, 0, 12).ToLowerInvariant()
}

function Test-TgName {
    param($Name)
    return $Name -is [string] -and $Name.Length -le 200 -and
        $Name -match '\S' -and $Name -notmatch '[\\/:*?"<>|\p{Cc}]|[. ]$|^ |^(con|prn|aux|nul|com\d|lpt\d)(\.|$)'
}

function Assert-TgId {
    param($Value)
    if ($Value -isnot [string] -or $Value -cnotmatch '\A[a-zA-Z0-9_-]{1,128}\z') {
        throw 'Invalid clip identifier.'
    }
}

function Assert-TgFile {
    param([string] $Path, [string] $Root)
    if (![Path]::IsPathFullyQualified($Root) -or ![Path]::IsPathFullyQualified($Path)) {
        throw 'Provide absolute video paths.'
    }
    $base = [Path]::GetFullPath($Root)
    $file = [FileInfo]::new($Path)
    $relative = [Path]::GetRelativePath($base, $file.FullName)
    if ([Path]::IsPathRooted($relative) -or $relative -match '^\.\.([/\\]|$)|:' -or
        $file.Extension -ne '.mp4' -or !$file.Exists -or $file.Length -le 0) {
        throw 'The video must be a nonempty MP4 in the configured folder.'
    }
    $item = $file
    while ($null -ne $item) {
        if ($item.Attributes -band [FileAttributes]::ReparsePoint) { throw 'A video path contains a link.' }
        if ($item -is [FileInfo]) { $item = $item.Directory }
        else { $item = $item.Parent }
    }
}

function Get-TgDirectory {
    param([string] $Root, [string[]] $Parts)
    if (![Path]::IsPathFullyQualified($Root)) { throw 'Provide an absolute work folder.' }
    $path = [Path]::GetFullPath($Root)
    foreach ($part in @('') + $Parts) {
        $path = [Path]::Combine($path, $part)
        $folder = [Directory]::CreateDirectory($path)
        if ($folder.Attributes -band [FileAttributes]::ReparsePoint) { throw 'The work folder contains a link.' }
    }
    return $path
}

function Get-TgContext {
    param([IDictionary] $Config, [string] $Role, [DateTimeOffset] $Now)

    $options = $Config.Telegram
    $Role = switch ($Role) {
        PC { 'PC' }
        Service { 'Service' }
        Bot { 'Bot' }
        default { throw 'Unknown sender role.' }
    }
    if ($options.Mode -notin 'Live', 'Sandbox') { throw 'Set the Telegram mode to Sandbox or Live.' }
    $live = $options.Mode -eq 'Live'
    $owner = [long]$options.OwnerId
    $channel = [long]$options.ChannelId
    if (!$live) {
        if (!$owner) { $owner = 1 }
        if (!$channel) { $channel = -1 }
    }
    if ($owner -le 0 -or $channel -ge 0) { throw 'Provide the owner and private channel IDs.' }
    $work = $Config.Setup.Paths.Work
    if ($live -and $Config.Setup.Preset -notin 'PCOnly','Split') { throw 'Unknown host layout.' }
    $split = $live -and $Config.Setup.Preset -eq 'Split'
    if ($split -and $Role -ne $Config.Setup.LocalTarget) { throw 'Run this command on the assigned host.' }
    if (!$live -and $Role -ne 'PC' -and $options.ServiceWork) { $work = $options.ServiceWork }
    $mode = if ($live) { 'Live' } else { 'Sandbox' }
    $directory = Get-TgDirectory $work @('Telegram', $mode, $Role)
    return @{
        Config = $Config
        Options = $options
        Role = $Role
        Live = $live
        Remote = $split -and $Role -eq 'PC'
        Owner = $owner
        Channel = $channel
        Directory = $directory
        File = [Path]::Combine($directory, 'state.json')
        Now = $Now
        At = $Now.ToUniversalTime().ToString('o')
        Scope = Get-TgKey "$mode/$Role/$owner/$channel"
        Route = Get-TgKey "$mode/$owner/$channel"
    }
}

function Save-TgState {
    param([IDictionary] $Context)
    $json = ConvertTo-Json -InputObject $Context.State -Depth 30 -Compress -WarningAction Stop
    $temporary = [Path]::Combine($Context.Directory, [Path]::GetRandomFileName())
    $stream = [File]::Open($temporary, 'CreateNew', 'Write', 'None')
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($json)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    }
    finally { $stream.Dispose() }
    [File]::Move($temporary, $Context.File, $true)
}

function Open-TgLock {
    param([string] $Folder, [double] $TimeoutSeconds)
    if (![double]::IsFinite($TimeoutSeconds) -or $TimeoutSeconds -lt 0) { throw 'Invalid state lock timeout.' }
    $path = [Path]::Combine($Folder, 'state.lock')
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $file = [FileInfo]::new($path)
        if ($file.LinkTarget -or ($file.Exists -and ($file.Attributes -band [FileAttributes]::ReparsePoint))) {
            throw 'The Telegram lock file is a link.'
        }
        # Never create a target through a broken link. A competing writer can win creation.
        $mode = if ($file.Exists) { [FileMode]::Open } else { [FileMode]::CreateNew }
        try { return [File]::Open($path, $mode, 'ReadWrite', 'None') }
        catch [IOException] {
            if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                throw 'Could not lock Telegram state. Retry later.'
            }
            [Threading.Thread]::Sleep(50)
        }
    }
}

function Invoke-TgLocked {
    param([IDictionary] $Context, [scriptblock] $Operation)
    $lock = Open-TgLock $Context.Directory $Context.Options.LockTimeoutSeconds
    try {
        if ([File]::Exists($Context.File)) {
            if ([File]::GetAttributes($Context.File) -band [FileAttributes]::ReparsePoint) {
                throw 'The state file is a link.'
            }
            $Context.State = ConvertFrom-ClipWireJson -Json ([File]::ReadAllText($Context.File))
            if ($Context.State.Scope -isnot [string] -or $Context.State.Scope -cne $Context.Scope -or
                $Context.State.Version -isnot [long] -or $Context.State.Version -ne 1 -or
                $Context.State.Messages -isnot [IDictionary]) {
                throw 'The Telegram state does not match this host and chat.'
            }
        }
        else {
            $Context.State = @{
                Scope = $Context.Scope
                Version = 1
                Messages = @{}
                Raws = @{}
                Queue = @{}
                Events = @()
                Offset = 0
                Deferred = @()
                Notices = @{}
            }
        }
        & $Operation $Context
    }
    finally { $lock.Dispose() }
}

function Get-TgLocalTime {
    param([IDictionary] $Context)
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($Context.Options.TimeZone)
    return [TimeZoneInfo]::ConvertTime($Context.Now, $zone)
}
