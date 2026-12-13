function Assert-RecordingName {
    param($Name)

    if ($Name -isnot [string] -or [string]::IsNullOrWhiteSpace($Name) -or
        $Name -match '[\x00-\x1f<>:"/\\|?*]|[. ]\z' -or
        $Name -match '^(CON|PRN|AUX|NUL|(?:COM|LPT)[1-9\u00b9\u00b2\u00b3]) *(?:\.|$)') {
        throw 'Use a safe single name for a recording or folder.'
    }
}

function Assert-RecordingPath {
    param($Path, $Root)

    if ($Path -isnot [string] -or ![IO.Path]::IsPathFullyQualified($Path) -or
        $Path -match '^[\\/](?:[\\/][?.]|\?\?)[\\/]|(?:^|[\\/])\.{1,2}(?:[\\/]|$)' -or
        (!$IsWindows -and $Path -match '\\|^//')) {
        throw 'Use an absolute path without device names or relative segments.'
    }

    $full = [IO.Path]::GetFullPath($Path)
    if ($PSBoundParameters.ContainsKey('Root')) {
        Assert-RecordingPath -Path $Root
        $relative = [IO.Path]::GetRelativePath($Root, $full)
        if ([IO.Path]::IsPathRooted($relative) -or $relative -match '^\.\.(?:[\\/]|$)|^\.$') {
            throw 'The path must be inside the configured folder.'
        }
    }

    $current = [IO.Path]::GetPathRoot($full)
    foreach ($segment in $full.Substring($current.Length).Split([IO.Path]::DirectorySeparatorChar)) {
        if (!$segment) { continue }
        Assert-RecordingName $segment
        $current = [IO.Path]::Combine($current, $segment)
        $item = [IO.FileInfo]::new($current)
        if ($null -ne $item.LinkTarget -or
            ($item.Attributes -ne -1 -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw 'The path crosses a link or a mount point.'
        }
    }
}

function Assert-RecordingFolder {
    param([string]$Path)

    # A nested repository or an offline mount can appear after setup.
    $folder = [IO.DirectoryInfo]::new($Path)
    while ($folder) {
        $directory = $folder.FullName
        if ($folder.Name -eq '.git' -or [IO.Path]::Exists([IO.Path]::Combine($directory, '.git')) -or
            ([IO.File]::Exists([IO.Path]::Combine($directory, 'HEAD')) -and
             [IO.Directory]::Exists([IO.Path]::Combine($directory, 'objects')) -and
             [IO.Directory]::Exists([IO.Path]::Combine($directory, 'refs')))) {
            throw 'Keep recordings and work files outside Git repositories.'
        }
        $folder = $folder.Parent
    }
}

# Keep ISO dates as strings in PowerShell 7.4. Reject ambiguous field names.
function ConvertFrom-RecordingElement {
    param([System.Text.Json.JsonElement]$Element)

    switch ($Element.ValueKind) {
        'Object' {
            $result = @{}
            foreach ($pair in $Element.EnumerateObject()) {
                if ($result.ContainsKey($pair.Name)) { throw 'Duplicate field in recording data.' }
                $result[$pair.Name] = ConvertFrom-RecordingElement $pair.Value
            }
            return $result
        }
        'Array' {
            $items = [Collections.Generic.List[object]]::new()
            foreach ($item in $Element.EnumerateArray()) {
                $items.Add((ConvertFrom-RecordingElement $item))
            }
            return ,$items.ToArray()
        }
        'String' { return $Element.GetString() }
        'Number' {
            [long]$integer = 0
            if ($Element.TryGetInt64([ref]$integer)) { return $integer }
            $number = $Element.GetDouble()
            if (![double]::IsFinite($number)) { throw 'The number is out of range.' }
            return $number
        }
        'True' { return $true }
        'False' { return $false }
        'Null' { return $null }
        default { throw 'Unknown JSON value.' }
    }
}

function Read-RecordingJson {
    param([string]$Path)

    Assert-RecordingPath $Path
    $json = [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false, $true))
    ConvertFrom-RecordingJson $json
}

function ConvertFrom-RecordingJson {
    param([string]$Json)

    $document = [System.Text.Json.JsonDocument]::Parse($Json)
    try { ConvertFrom-RecordingElement $document.RootElement }
    finally { $document.Dispose() }
}

function Write-RecordingJson {
    param([string]$Path, $Value, [switch]$CreateOnly)

    Assert-RecordingPath $Path
    $json = ConvertTo-Json -InputObject $Value -Depth 64 -Compress -WarningAction Stop
    $folder = [IO.Path]::GetDirectoryName($Path)
    $null = [IO.Directory]::CreateDirectory($folder)
    $temporary = [IO.Path]::Combine($folder, [IO.Path]::GetRandomFileName())
    $stream = [IO.File]::Open($temporary, 'CreateNew', 'Write', 'None')
    try {
        try {
            $data = [Text.Encoding]::UTF8.GetBytes($json)
            $stream.Write($data, 0, $data.Length)
            $stream.Flush($true)
        }
        finally { $stream.Dispose() }
        # A case-sensitive caller can supply keys that differ only by case.
        $null = Read-RecordingJson $temporary
        [IO.File]::Move($temporary, $Path, !$CreateOnly)
    }
    finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Get-RecordingHash {
    param([string]$Path)

    Assert-RecordingPath $Path
    $stream = [IO.File]::OpenRead($Path)
    try {
        $hash = [Security.Cryptography.SHA256]::HashData($stream)
        return [Convert]::ToHexString($hash).ToLowerInvariant()
    }
    finally { $stream.Dispose() }
}

function Get-ClipFingerprint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][Collections.IDictionary]$Config
    )

    $ErrorActionPreference = 'Stop'
    Assert-RecordingPath $Path
    $manifest = $Config.Setup.Paths.GoldManifest
    if ($manifest -and [IO.Path]::GetFullPath($Path) -eq [IO.Path]::GetFullPath($manifest)) {
        throw 'The protection manifest cannot be a recording.'
    }
    $stream = [IO.File]::OpenRead($Path)
    try {
        $size = $stream.Length
        if (!$size) { throw 'The recording is empty.' }
        # The edge size is part of the stored key format.
        $first = [int][Math]::Min($size, 1MB)
        $last = [int][Math]::Min(($size - $first), 1MB)
        $edges = [byte[]]::new($first + $last)
        $stream.ReadExactly($edges, 0, $first)
        $stream.Position = $size - $last
        $stream.ReadExactly($edges, $first, $last)
        $hash = [Security.Cryptography.SHA256]::HashData($edges)
        return "$size-$([Convert]::ToHexString($hash).ToLowerInvariant())"
    }
    finally { $stream.Dispose() }
}
