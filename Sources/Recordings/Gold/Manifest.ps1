function Assert-GoldClip {
    param($Clip)

    if ($Clip -isnot [Collections.IDictionary] -or $Clip.psbase.Count -ne 2 -or
        ($Clip.Start -isnot [long] -and $Clip.Start -isnot [double]) -or
        ($Clip.End -isnot [long] -and $Clip.End -isnot [double]) -or
        $Clip.Start -lt 0 -or $Clip.End -le $Clip.Start) {
        throw 'Invalid gold clip. Use numbers with a nonnegative start and a later end.'
    }
}

function Assert-GoldManifest {
    param($Manifest)

    if ($Manifest -isnot [Collections.IDictionary] -or $Manifest.Version -isnot [long] -or
        $Manifest.Version -ne 1 -or $Manifest.Entries -isnot [array]) {
        throw 'Invalid gold manifest. Use version 1 with an array of entries.'
    }
    if (!$Manifest.Entries.Length) {
        if ($Manifest.psbase.Count -ne 3 -or $Manifest.AcknowledgedEmpty -isnot [bool] -or
            !$Manifest.AcknowledgedEmpty) {
            throw 'The empty gold manifest lacks an explicit acknowledgment.'
        }
        return
    }
    if ($Manifest.psbase.Count -ne 2) { throw 'Unexpected field in the gold manifest.' }

    $ids = @{}
    $keys = @{}
    foreach ($entry in $Manifest.Entries) {
        if ($entry -isnot [Collections.IDictionary] -or $entry.psbase.Count -ne 6 -or
            $entry.Id -isnot [string] -or $entry.Id -cnotmatch '^g[0-9a-f]{16}\z' -or
            $entry.Size -isnot [long] -or $entry.Size -le 0 -or
            $entry.Fingerprint -isnot [string] -or $entry.Fingerprint -cnotmatch "^$($entry.Size)-[0-9a-f]{64}\z" -or
            $entry.Sha256 -isnot [string] -or $entry.Sha256 -cnotmatch '^[0-9a-fA-F]{64}\z' -or
            $entry.Clips -isnot [array] -or !$entry.Clips.Length) {
            throw 'Invalid gold entry. Each entry needs an ID, a size, both hashes and clips.'
        }
        Assert-RecordingName -Name $entry.Game
        if ($ids.ContainsKey($entry.Id) -or $keys.ContainsKey($entry.Fingerprint)) {
            throw 'Duplicate ID or fingerprint in the gold manifest.'
        }
        $ids[$entry.Id] = $true
        $keys[$entry.Fingerprint] = $true

        foreach ($clip in $entry.Clips) { Assert-GoldClip $clip }
    }
}

function Read-ClipGoldManifest {
    param([Collections.IDictionary]$Config)

    $path = $Config.Setup.Paths.GoldManifest
    Assert-RecordingPath -Path $path
    if (![IO.File]::Exists($path)) { throw 'Gold manifest missing. Run New-ClipGoldManifest first.' }
    $manifest = Read-RecordingJson -Path $path
    Assert-GoldManifest $manifest
    return $manifest
}

function Test-RecordingProtected {
    param([Collections.IDictionary]$Config, [string]$Id)

    $manifest = Read-ClipGoldManifest -Config $Config
    foreach ($entry in $manifest.Entries) {
        if ($entry.Fingerprint -ceq $Id) { return $true }
    }
    return $false
}

function Get-GoldSource {
    param([string]$RawListPath, [string]$GoldPath)

    Assert-RecordingPath -Path $RawListPath
    $comparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
    $sources = [Collections.Specialized.OrderedDictionary]::new($comparer)
    $paths = [IO.File]::ReadAllLines($RawListPath, [Text.UTF8Encoding]::new($false, $true))
    foreach ($line in $paths) {
        Assert-RecordingPath -Path $line
        $path = [IO.Path]::GetFullPath($line)
        if (![IO.File]::Exists($path)) { throw 'A file in the raw list is missing.' }
        if ($sources.Contains($path)) { throw 'Duplicate path in the raw list.' }
        $sources.Add($path, @{ Game = $null; Clips = [Collections.Generic.List[object]]::new() })
    }

    $rows = Read-RecordingJson -Path $GoldPath
    if ($rows -isnot [array] -or !$rows.Length) { throw 'Supply a nonempty array of gold clips.' }
    foreach ($row in $rows) {
        if ($row -isnot [Collections.IDictionary]) { throw 'Each gold clip must be an object.' }
        Assert-RecordingPath -Path $row.raw
        $source = $sources[[IO.Path]::GetFullPath($row.raw)]
        if (!$source) { throw 'A gold clip names a file outside the raw list.' }
        Assert-RecordingName -Name $row.game
        if ($source.Game -and $source.Game -cne $row.game) {
            throw 'Gold clips for the same file must name the same game.'
        }
        $clip = @{ Start = $row.start; End = $row.end }
        Assert-GoldClip $clip
        $source.Game = $row.game
        $source.Clips.Add($clip)
    }
    foreach ($source in $sources.Values) {
        if (!$source.Clips.Count) { throw 'A file in the raw list has no gold clips.' }
    }
    return $sources
}

function New-ClipGoldManifest {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [string]$RawListPath,
        [string]$GoldPath,
        [switch]$AcknowledgeEmpty
    )

    $ErrorActionPreference = 'Stop'
    $target = $Config.Setup.Paths.GoldManifest
    Assert-RecordingPath -Path $target
    if ([IO.File]::Exists($target)) { throw 'The gold manifest already exists.' }
    $manifest = @{ Version = 1L; Entries = @() }
    if ($AcknowledgeEmpty) {
        if ($PSBoundParameters.ContainsKey('RawListPath') -or $PSBoundParameters.ContainsKey('GoldPath')) {
            throw 'Use -AcknowledgeEmpty without input files.'
        }
        $manifest.AcknowledgedEmpty = $true
    }
    else {
        if (!$RawListPath -or !$GoldPath) {
            throw 'Supply both input files or use -AcknowledgeEmpty.'
        }
        $sources = Get-GoldSource -RawListPath $RawListPath -GoldPath $GoldPath
        $manifest.Entries = @(
            foreach ($path in $sources.Keys) {
                $source = $sources[$path]
                $sha256 = Get-RecordingHash -Path $path
                @{
                    Id          = 'g' + $sha256.Substring(0, 16)
                    Game        = $source.Game
                    Size        = [IO.FileInfo]::new($path).Length
                    Fingerprint = Get-ClipFingerprint -Config $Config -Path $path
                    Sha256      = $sha256
                    Clips       = $source.Clips.ToArray()
                }
            }
        )
    }
    Assert-GoldManifest $manifest
    if ($PSCmdlet.ShouldProcess('gold manifest', 'Create')) {
        Write-RecordingJson -Path $target -Value $manifest -CreateOnly
    }
}

function Test-ClipGoldManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [switch]$Full
    )

    $ErrorActionPreference = 'Stop'
    $manifest = Read-ClipGoldManifest -Config $Config
    $pending = @{}
    $sizes = @{}
    $found = [Collections.Generic.List[object]]::new()
    foreach ($entry in $manifest.Entries) {
        $pending[$entry.Fingerprint] = $entry
        $sizes[$entry.Size] = $true
    }

    $paths = $Config.Setup.Paths
    foreach ($root in $paths.Library, $paths.Archive) {
        if (!$pending.Count) { break }
        if (!$root) { continue }
        Assert-RecordingPath -Path $root
        if (![IO.Directory]::Exists($root)) { continue }
        $files = Get-ChildItem -LiteralPath $root -File -Force -Recurse -Attributes !ReparsePoint
        foreach ($file in $files) {
            if (!$pending.Count) { break }
            if (!$sizes.ContainsKey($file.Length)) { continue }
            Assert-RecordingPath -Path $file.FullName -Root $root
            $key = Get-ClipFingerprint -Config $Config -Path $file.FullName
            $entry = $pending[$key]
            if (!$entry -or ($Full -and (Get-RecordingHash -Path $file.FullName) -ine $entry.Sha256)) {
                continue
            }
            $entry.Path = $file.FullName
            $found.Add($entry)
            $pending.Remove($key)
        }
    }
    return @{
        Valid   = $pending.Count -eq 0
        Found   = $found.ToArray()
        Missing = @(foreach ($entry in $pending.Values) { $entry.Id })
    }
}

function Remove-ClipGoldEntry {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [Parameter(Mandatory)][string]$Id,
        [switch]$AcknowledgeEmpty
    )

    $ErrorActionPreference = 'Stop'
    $manifest = Read-ClipGoldManifest -Config $Config
    $keep = @($manifest.Entries | Where-Object { !$_.Id.Equals($Id) })
    if ($keep.Length -eq $manifest.Entries.Length) { throw 'Unknown gold entry ID.' }
    if (!$keep.Length) {
        if (!$AcknowledgeEmpty) { throw 'Use -AcknowledgeEmpty to remove the last gold entry.' }
        $manifest.AcknowledgedEmpty = $true
    }
    $manifest.Entries = $keep
    if ($PSCmdlet.ShouldProcess($Id, 'Remove gold protection')) {
        Write-RecordingJson -Path $Config.Setup.Paths.GoldManifest -Value $manifest
    }
}
