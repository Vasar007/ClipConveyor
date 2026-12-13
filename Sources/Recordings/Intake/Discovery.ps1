function Resolve-RecordingDirectory {
    param([Collections.IDictionary]$Config, [string]$File, [string]$Folder)

    $root = $Config.Setup.Paths.Recorder
    if ($File) {
        Assert-RecordingPath -Path $File -Root $root
        $full = [IO.Path]::GetFullPath($File)
        Assert-RecordingName ([IO.Path]::GetFileName($full))
        $directory = [IO.Path]::GetDirectoryName($full)
    }
    else {
        if (![IO.Path]::IsPathFullyQualified($Folder)) {
            Assert-RecordingName $Folder
            $Folder = [IO.Path]::Combine($root, $Folder)
        }
        Assert-RecordingPath -Path $Folder -Root $root
        $directory = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Folder))
    }
    Assert-RecordingName ([IO.Path]::GetRelativePath($root, $directory))
    return $directory
}

function Test-RecordingScope {
    [OutputType([bool])]
    param([Collections.IDictionary]$Config, [string]$Path, [string]$File, [string]$Folder)

    $directory = Resolve-RecordingDirectory -Config $Config -File $Path
    if (!$File -and !$Folder) { return $true }
    if ($File -and $Folder) { throw 'Choose one file or one folder.' }

    $target = Resolve-RecordingDirectory -Config $Config -File $File -Folder $Folder
    if ($File) { return [IO.Path]::GetRelativePath($Path, $File) -eq '.' }
    return [IO.Path]::GetRelativePath($directory, $target) -eq '.'
}

function Get-RecordingAccess {
    param($Rules, [string]$Folder)

    foreach ($name in $Rules.Skip) {
        if ([string]::Equals($name, $Folder, 'OrdinalIgnoreCase')) { return 'Skip' }
    }
    foreach ($name in $Rules.Allow) {
        if ([string]::Equals($name, $Folder, 'OrdinalIgnoreCase')) { return 'Allow' }
    }
    return 'Approval'
}

function Get-RecordingInfo {
    param([Collections.IDictionary]$Config, [string]$Path)

    $directory = Resolve-RecordingDirectory -Config $Config -File $Path
    $folder = [IO.Path]::GetFileName($directory)
    $rules = $Config.Recordings
    if ((Get-RecordingAccess $rules $folder) -ne 'Allow') { return }
    $match = [regex]::Match(
        [IO.Path]::GetFileName($Path),
        $rules.NamePattern,
        'IgnoreCase, CultureInvariant',
        [timespan]::FromSeconds(1)
    )
    if (!$match.Success -or !$match.Groups['saved'].Success) { return }

    $culture = [cultureinfo]::InvariantCulture
    $saved = [datetimeoffset]::MinValue
    if (![datetimeoffset]::TryParseExact($match.Groups['saved'].Value, $rules.SaveTimeFormat, $culture, 'AssumeLocal', [ref]$saved) -or
        [TimeZoneInfo]::Local.IsInvalidTime($saved.DateTime)) { return }

    $day = $saved.Date
    if ($saved.Hour -lt $rules.CutoffHour) {
        if ($day -eq [datetime]::MinValue) { return }
        $day = $day.AddDays(-1)
    }
    $map = [hashtable]::new($rules.GameMap, [StringComparer]::OrdinalIgnoreCase)
    $game = if ($map.ContainsKey($folder)) { $map[$folder] } else { $folder }
    Assert-RecordingName $game
    return @{
        Path = [IO.Path]::GetFullPath($Path)
        Folder = $folder
        Game = $game
        SavedAt = $saved.ToString('o', $culture)
        Day = $day.ToString('yyyy/MM/dd', $culture)
    }
}

function Get-RecordingSample {
    param([string]$Path)

    Assert-RecordingPath $Path
    try { $stream = [IO.File]::Open($Path, 'Open', 'Read', 'None') }
    catch [IO.IOException], [UnauthorizedAccessException] {
        # The recorder can still hold the file or move it between scans.
        return
    }
    try {
        if (!$stream.Length) { return }
        return @{
            Size = $stream.Length
            LastWriteTicks = [IO.File]::GetLastWriteTimeUtc($stream.SafeFileHandle).Ticks
        }
    }
    finally { $stream.Dispose() }
}

function Find-ClipRecording {
    [CmdletBinding(DefaultParameterSetName = 'Folder')]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [Parameter(ParameterSetName = 'File')][ValidateNotNullOrEmpty()][string]$File,
        [Parameter(ParameterSetName = 'Folder')][ValidateNotNullOrEmpty()][string]$Folder
    )

    $ErrorActionPreference = 'Stop'
    $root = $Config.Setup.Paths.Recorder
    $directories = if ($File -or $Folder) {
        $path = Resolve-RecordingDirectory -Config $Config -File $File -Folder $Folder
        [IO.DirectoryInfo]::new($path)
    }
    else {
        Assert-RecordingPath $root
        [IO.DirectoryInfo]::new($root).EnumerateDirectories()
    }

    $pending = [Collections.Generic.List[hashtable]]::new()
    foreach ($directory in $directories) {
        if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint -or !$directory.Exists) { continue }
        $access = Get-RecordingAccess $Config.Recordings $directory.Name
        if ($access -eq 'Skip') { continue }
        Assert-RecordingName $directory.Name
        if ($access -eq 'Approval') {
            @{ Status = 'Approval'; Folder = $directory.Name }
            continue
        }

        $files = if ($File) { [IO.FileInfo]::new($File) } else { $directory.EnumerateFiles() }
        foreach ($item in $files) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint -or !$item.Exists) { continue }
            $metadata = Get-RecordingInfo -Config $Config -Path $item.FullName
            if (!$metadata) { continue }
            $sample = Get-RecordingSample $item.FullName
            if ($sample) { $pending.Add($metadata + $sample) }
        }
    }

    if (!$pending.Count) { return }
    Start-Sleep -Seconds $Config.Recordings.StabilitySeconds
    foreach ($candidate in $pending) {
        $sample = Get-RecordingSample $candidate.Path
        if ($sample -and $sample.Size -eq $candidate.Size -and $sample.LastWriteTicks -eq $candidate.LastWriteTicks) {
            $candidate.Status = 'Ready'
            $candidate
        }
    }
}
