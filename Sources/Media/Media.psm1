#Requires -Version 7.4
using namespace System.Collections
using namespace System.Globalization
using namespace System.IO

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-MediaPath {
    param([string] $Path)

    if (-not [Path]::IsPathFullyQualified($Path)) {
        throw 'Use an absolute file system path.'
    }
    return [Path]::GetFullPath($Path)
}

function Invoke-MediaTool {
    param([string] $Tool, [string[]] $Arguments, [IDictionary] $Config)

    $exe = [string] $Config.Setup.Tools[$Tool]
    if ($exe -match '^[a-zA-Z0-9_.-]+$') {
        $exe = (Get-Command -Name $exe -CommandType Application -TotalCount 1).Source
    }
    if (-not [Path]::IsPathFullyQualified($exe) -or ($IsWindows -and $exe -notlike '*.exe')) {
        throw "Set $Tool to an executable name or absolute path."
    }

    $process = [Diagnostics.Process]::new()
    $start = $process.StartInfo
    $start.FileName = $exe
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    foreach ($item in $Arguments) { $start.ArgumentList.Add($item) }
    $timeout = [int] $Config.Media.TimeoutSeconds
    if ($timeout -le 0) { throw 'Set a positive media timeout.' }

    $started = $false
    try {
        $started = $process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if ($Tool -eq 'FFmpeg' -and -not $process.HasExited) {
            try {
                $process.PriorityClass = 'BelowNormal'
            }
            catch [InvalidOperationException] {
                if (-not $process.HasExited) { throw }
            }
        }
        if (-not $process.WaitForExit($timeout * 1000)) { throw "$Tool timed out." }
        $output = $stdout.GetAwaiter().GetResult()
        $errors = $stderr.GetAwaiter().GetResult()
        # Tool diagnostics can contain private paths and recording names.
        if ($process.ExitCode -ne 0) {
            throw [InvalidDataException]::new("$Tool failed with exit code $($process.ExitCode).")
        }
        if ($Tool -eq 'FFmpeg' -and $errors) {
            throw [InvalidDataException]::new('FFmpeg reported a media error.')
        }
        if ($Tool -eq 'FFprobe') { return $output | ConvertFrom-Json -AsHashtable }
    }
    finally {
        if ($started -and -not $process.HasExited) {
            $process.Kill($true)
            $process.WaitForExit()
        }
        $process.Dispose()
    }
}

function Read-MediaInfo {
    param([string] $Path, [IDictionary] $Config)

    $file = Get-MediaPath $Path
    if (-not [File]::Exists($file)) { throw [InvalidDataException]::new('The video file is missing.') }
    $fields = 'stream=codec_type,codec_name,codec_tag_string,width,height,start_time,duration,sample_aspect_ratio' +
        ':stream_disposition=attached_pic:format=duration,start_time'
    $probe = Invoke-MediaTool FFprobe @(
        '-v', 'error', '-protocol_whitelist', 'file', '-f', 'mov',
        '-show_entries', $fields, '-of', 'json', '-i', $file
    ) $Config
    $video = $probe.streams | Where-Object { $_.codec_type -eq 'video' -and -not $_.disposition.attached_pic } |
        Select-Object -First 1
    $audio = @($probe.streams | Where-Object codec_type -EQ 'audio')
    if (-not $video -or $video.width -le 0 -or $video.height -le 0) {
        throw [InvalidDataException]::new('The file has no video stream.')
    }
    $origin = [double] $probe.format['start_time']
    $firstPicture = [double] ($video['start_time'] ?? $origin)
    $duration = [double] ($video['duration'] ?? $probe.format['duration'])
    if (-not [double]::IsFinite($duration) -or $duration -le 0) {
        throw [InvalidDataException]::new('The video duration is invalid.')
    }
    # Clip times start at the beginning of the recording, even when audio comes first.
    if ($null -ne $video['duration']) {
        $duration += [Math]::Max(0.0, $firstPicture - $origin)
    }
    return @{
        Duration = $duration
        Width = [int] $video.width
        Height = [int] $video.height
        VideoCodec = $video.codec_name
        AudioTracks = $audio.Count
        AudioCodecs = @($audio | ForEach-Object { $_.codec_name })
        VideoTag = $video.codec_tag_string
        PixelAspect = $video['sample_aspect_ratio']
        StartTime = $origin
        VideoStart = $firstPicture
        ContainerDuration = [double] $probe.format['duration']
    }
}

function Get-ClipMediaInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [IDictionary] $Config
    )

    $ErrorActionPreference = 'Stop'
    $info = Read-MediaInfo $Path $Config
    return @{
        Duration = $info.Duration
        Width = $info.Width
        Height = $info.Height
        VideoCodec = $info.VideoCodec
        AudioTracks = $info.AudioTracks
    }
}

function Get-MediaDirectory {
    param([string] $Kind, [IDictionary] $Raw, [IDictionary] $Config)

    if ($Kind -eq 'Trim') { return [Path]::GetDirectoryName((Get-MediaPath $Raw.Path)) }
    return [Path]::Combine((Get-MediaPath $Config.Setup.Paths.Work), 'Media')
}

function Get-ClipOutputPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateSet('Share', 'Trim')] [string] $Kind,
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [Parameter(Mandatory)] [IDictionary] $Candidate,
        [Parameter(Mandatory)] [IDictionary] $Config,
        [string[]] $ReservedPaths = @()
    )

    $ErrorActionPreference = 'Stop'
    $directory = Get-MediaDirectory $Kind $Raw $Config
    $name = if ($Kind -eq 'Share') { $Config.Media.ShareName } else { $Config.Media.TrimName }
    if ($name.Contains('{time}')) {
        if ($Raw.SavedAt -isnot [DateTimeOffset] -and
            ($Raw.SavedAt -isnot [string] -or $Raw.SavedAt -notmatch '(Z|[+-]\d\d:\d\d)$')) {
            throw 'Supply the saved time as an ISO timestamp with an offset.'
        }
        $saved = [DateTimeOffset] $Raw.SavedAt
        $name = $name.Replace('{time}', $saved.ToString('HHmm_dd_MM_yyyy', [CultureInfo]::InvariantCulture))
    }
    $name = $name.Replace('{name}', [Path]::GetFileNameWithoutExtension($Raw.Path))
    if ($name -match '[\x00-\x1f<>:"/\\|?*]' -or $name -notmatch '^.+\.mp4$') {
        throw 'Set a simple MP4 file name for each output.'
    }

    $stem = [Path]::GetFileNameWithoutExtension($name)
    $path = [Path]::Combine($directory, $name)
    $pending = @($ReservedPaths) + @($Candidate['SharePath'], $Candidate['TrimPath'])
    $reserved = foreach ($item in $pending) {
        if ($item) { Get-MediaPath $item }
    }
    for ($i = 1; [Path]::Exists($path) -or $path -in $reserved; $i++) {
        $path = [Path]::Combine($directory, "$($stem)_$i.mp4")
    }
    return @{ Path = $path }
}

function Get-MediaInterval {
    param([IDictionary] $Candidate, [double] $Duration)

    foreach ($key in 'Start', 'End') {
        $value = $Candidate[$key]
        if ($value -isnot [int] -and $value -isnot [long] -and $value -isnot [double] -and
            $value -isnot [decimal] -and $value -isnot [single]) {
            throw 'The clip times must be numbers.'
        }
        if (-not [double]::IsFinite($value)) { throw 'The clip times must be finite.' }
    }
    $start = [double] $Candidate.Start
    $end = [double] $Candidate.End
    if ($start -lt 0 -or $end -le $start -or $end -gt $Duration) {
        throw 'The clip must start and end inside the video.'
    }
    return @{
        Start = $start
        Length = $end - $start
        Seek = $start.ToString('0.######', [CultureInfo]::InvariantCulture)
        Time = ($end - $start).ToString('0.######', [CultureInfo]::InvariantCulture)
    }
}

function Get-VideoPacket {
    param([string] $Path, [string] $Interval, [IDictionary] $Config)

    $result = Invoke-MediaTool FFprobe @(
        '-v', 'error', '-protocol_whitelist', 'file', '-f', 'mov',
        '-select_streams', 'V:0', '-read_intervals', $Interval,
        '-show_packets', '-show_data_hash', 'sha256', '-show_entries', 'packet=pts_time,flags,data_hash',
        '-of', 'json', '-i', $Path
    ) $Config
    return $result.packets
}

function Get-CutStart {
    param([string] $Path, [double] $Start, [IDictionary] $Info, [IDictionary] $Config)

    $limit = [double] $Config.Media.KeyframeTolerance
    if ($limit -lt 0 -or $limit -gt 0.5) { throw 'Set the keyframe limit between 0 and 0.5 seconds.' }
    $origin = $Info.StartTime
    # Audio can begin before the first picture. Keep that audio for a cut from zero.
    $target = [Math]::Max($Start + $origin, $Info.VideoStart)
    # A seek can land on a later presentation time when the codec reorders frames.
    $from = [Math]::Max($origin, $target - $limit)
    $window = [string]::Format([CultureInfo]::InvariantCulture, '{0:0.######}%{1:0.######}', $from, ($target + 0.5))
    $key = Get-VideoPacket $Path $window $Config |
        Where-Object { $_.flags -like 'K*' -and [double] $_.pts_time -le $target } |
        Select-Object -Last 1
    if (-not $key -or ($target - [double] $key.pts_time) -gt ($limit + 0.000001)) {
        throw 'No keyframe lies within the allowed time before the clip. Choose a different start.'
    }
    return @{ Start = [Math]::Min($Start, [double] $key.pts_time - $origin); Hash = $key.data_hash }
}

function Get-ShareFrame {
    param([IDictionary] $Info, [string] $Game, [IDictionary] $Media)

    $pixelWidth = 1.0
    $pixelHeight = 1.0
    if ($Info.PixelAspect -match '^([1-9]\d*):([1-9]\d*)$') {
        $pixelWidth = [double] $Matches[1]
        $pixelHeight = [double] $Matches[2]
    }
    $ratio = ($Info.Width * $pixelWidth) / ($Info.Height * $pixelHeight)
    $limit = [double] $Media.AspectLimit
    if (-not [double]::IsFinite($limit) -or $limit -lt (16 / 9)) {
        throw 'Set the aspect limit to at least 16:9.'
    }
    if ($ratio -le $limit) {
        return @{ Width = $Info.Width; Height = $Info.Height; Filter = $null }
    }

    $gameKey = $Media.GameRules.psbase.Keys | Where-Object { $_ -eq $Game } | Select-Object -First 1
    $rule = if ($gameKey) { $Media.GameRules[$gameKey] } else { $Media.WideFrame }
    if ($rule.Action -eq 'Scale') {
        $width = [int] ($rule['Width'] ?? $Media.WideFrame.Width)
        if ($width -le 0 -or $width % 2) { throw 'Use a positive even width for the share video.' }
        $height = 2 * [Math]::Max(1.0, [Math]::Floor($width * $Info.Height / $Info.Width / 2 + 0.5))
        return @{ Width = $width; Height = $height; Filter = "scale=$($width):$height" }
    }
    if ($rule.Action -eq 'Crop') {
        # A floating point error just below an even width can drop two columns.
        $width = 2 * [Math]::Floor($Info.Height * $limit * $pixelHeight / $pixelWidth / 2 + 0.000001)
        return @{ Width = $width; Height = $Info.Height; Filter = "crop=$($width):$($Info.Height)" }
    }
    throw 'Set the wide frame action to Scale or Crop.'
}

function Get-ShareArgument {
    param([IDictionary] $Info, [IDictionary] $Frame, [IDictionary] $Media)

    if ($Media.Codec -notin 'h264', 'hevc') { throw 'Choose h264 or hevc for the share video.' }
    if ($Media.Encoder -eq 'Software') {
        $codec = if ($Media.Codec -eq 'hevc') { 'libx265' } else { 'libx264' }
        $options = @('-c:v', $codec, '-preset', 'veryfast')
        if ($codec -eq 'libx265') {
            $options += @('-x265-params', "pools=$($Media.Threads):frame-threads=1:log-level=error")
        }
    }
    elseif ($Media.Encoder -eq 'NVENC') {
        $codec = if ($Media.Codec -eq 'hevc') { 'hevc_nvenc' } else { 'h264_nvenc' }
        $options = @('-c:v', $codec)
    }
    else { throw 'Choose Software or NVENC for the encoder.' }

    if ($Media.Codec -eq 'hevc') { $options += @('-tag:v', 'hvc1') }
    if ($Frame.Filter) { $options += @('-vf', $Frame.Filter) }
    if ($Info.AudioTracks -gt 1) {
        $labels = (0..($Info.AudioTracks - 1) | ForEach-Object { "[0:a:$_]" }) -join ''
        $options += @('-filter_complex', "$($labels)amix=inputs=$($Info.AudioTracks):duration=longest[mix]", '-map', '[mix]')
    }
    elseif ($Info.AudioTracks -eq 1) { $options += @('-map', '0:a:0') }
    if ($Info.AudioTracks) {
        $options += @('-c:a', 'aac', '-b:a', [int] $Media.AudioBitrate, '-threads:a', '1')
    }
    return $options + @('-pix_fmt', 'yuv420p', '-threads:v', [int] $Media.Threads)
}

function Write-MediaFile {
    param(
        [string] $Source, [string] $Target, [string] $Seek, [string] $Time,
        [string[]] $Options, [IDictionary] $Config, [double] $VideoDelay
    )

    $threads = [int] $Config.Media.Threads
    if ($threads -le 0) { throw 'Set a positive number of media threads.' }
    $arguments = @(
        '-nostdin', '-hide_banner', '-v', 'error', '-n', '-filter_threads', $threads,
        '-filter_complex_threads', $threads, '-threads', $threads
    )
    # Input seeking can skip audio before the first picture, even on a seek to zero.
    $seconds = [double] $Seek
    if ($seconds -gt 0) {
        if ($seconds -ge $VideoDelay) { $arguments += @('-ss', $Seek) }
        elseif ($Options -contains 'copy') { $arguments += @('-itsoffset', "-$Seek") }
        else { $Options = @('-ss', $Seek) + $Options }
    }
    $arguments += @(
        '-protocol_whitelist', 'file', '-f', 'mov', '-i', $Source,
        '-t', $Time, '-map', '0:V:0', '-map_metadata', '-1', '-map_chapters', '-1'
    ) + $Options + @('-movflags', '+faststart', '-f', 'mp4', $Target)
    Invoke-MediaTool FFmpeg $arguments $Config
}

function Assert-MediaGuard {
    param([scriptblock] $Guard)

    if ($null -ne $Guard) {
        $allowed = & $Guard
        if ($allowed -is [bool] -and $allowed) { return }
    }
    throw [OperationCanceledException]::new('Media work was paused.')
}

function Write-ShareFile {
    param(
        [IDictionary] $Raw, [string] $Target, [IDictionary] $Info,
        [IDictionary] $Interval, [IDictionary] $Frame, [IDictionary] $Config, [scriptblock] $Guard
    )

    $media = $Config.Media
    $maximum = [long] $media.MaxBytes
    if ($maximum -le 0 -or $maximum -gt 50000000) { throw 'Set the share size limit to at most 50 MB.' }
    $audio = if ($Info.AudioTracks) { [int] $media.AudioBitrate } else { 0 }
    $budget = [Math]::Floor($maximum * 8 / $Interval.Length - $audio)
    $rate = [Math]::Min([double] $media.VideoBitrate, $budget)
    $options = Get-ShareArgument $Info $Frame $media

    for ($attempt = 1; $attempt -le $media.EncodeAttempts; $attempt++) {
        if ($rate -le 0) { throw 'The size limit leaves no room for video.' }
        $encode = $options + @('-b:v', [long] $rate, '-maxrate:v', [long] $rate, '-bufsize:v', [long] ($rate * 2))
        Assert-MediaGuard $Guard
        Write-MediaFile $Raw.Path $Target $Interval.Seek $Interval.Time $encode $Config ($Info.VideoStart - $Info.StartTime)
        $size = [FileInfo]::new($Target).Length
        if ($size -lt $maximum) { return }
        [File]::Delete($Target)
        $rate = [Math]::Floor($rate * $maximum / $size * 0.85)
    }
    throw 'The share video still exceeds the size limit.'
}

function Test-MediaIndex {
    param([string] $Path)

    # Read MP4 box headers only. A payload can itself contain the text "moov".
    $reader = [BinaryReader]::new([File]::OpenRead($Path))
    try {
        $file = $reader.BaseStream
        while ($file.Position + 8 -le $file.Length) {
            $offset = $file.Position
            $size = [Net.IPAddress]::NetworkToHostOrder($reader.ReadInt32())
            $type = [Text.Encoding]::ASCII.GetString($reader.ReadBytes(4))
            if ($type -eq 'moov') { return $true }
            if ($type -eq 'mdat' -or $size -lt 8) { return $false }
            $file.Position = $offset + $size
        }
        return $false
    }
    finally { $reader.Dispose() }
}

function Read-CheckedOutput {
    param([string] $Path, [double] $Duration, [string] $Kind, [IDictionary] $Config, [double] $Lead)

    $info = Read-MediaInfo $Path $Config
    $media = $Config.Media
    $tail = if ($Kind -eq 'Share') { $media.DurationTolerance } else { $media.TrimEndTolerance }
    $delta = $info.Duration - $Duration
    if (-not [double]::IsFinite($Duration) -or $Duration -le 0 -or
        $delta -lt -$media.DurationTolerance -or $delta -gt ($Lead + $tail) -or
        $info.ContainerDuration -gt ($Duration + $Lead + $tail)) {
        throw [InvalidDataException]::new('The output duration does not match the clip.')
    }
    if ($Kind -eq 'Share') {
        if ([FileInfo]::new($Path).Length -ge $media.MaxBytes -or $info.VideoCodec -ne $media.Codec -or
            ($info.VideoCodec -eq 'hevc' -and $info.VideoTag -ne 'hvc1') -or
            $info.AudioTracks -gt 1 -or ($info.AudioTracks -and $info.AudioCodecs[0] -ne 'aac') -or
            -not (Test-MediaIndex $Path)) {
            throw [InvalidDataException]::new('The share file fails the size or format rules.')
        }
    }

    # Decode past the index. Keep the input time base so uneven frame times stay distinct.
    Invoke-MediaTool FFmpeg @(
        '-nostdin', '-v', 'error', '-xerror', '-abort_on', 'empty_output+empty_output_stream',
        '-threads', [int] $media.Threads, '-filter_threads', '1', '-err_detect', 'explode',
        '-protocol_whitelist', 'file', '-f', 'mov', '-i', $Path,
        '-map', '0:V:0', '-map', '0:a?', '-threads', '1',
        '-fps_mode:v', 'passthrough', '-enc_time_base:v', 'demux', '-f', 'null', '-'
    ) $Config
    return $info
}

function Test-ClipOutput {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [double] $ExpectedDuration,
        [Parameter(Mandatory)] [IDictionary] $Config,
        [ValidateSet('Share', 'Trim')] [string] $Kind
    )

    $ErrorActionPreference = 'Stop'
    $lead = if ($Kind -eq 'Share') { 0.0 } else { [double] $Config.Media.KeyframeTolerance }
    try {
        $null = Read-CheckedOutput $Path $ExpectedDuration $Kind $Config $lead
        return $true
    }
    catch [InvalidDataException] { return $false }
}

function Write-TrimFile {
    param(
        [IDictionary] $Raw, [string] $Target, [IDictionary] $Info,
        [IDictionary] $Interval, [IDictionary] $Config, [scriptblock] $Guard
    )

    $key = Get-CutStart $Raw.Path $Interval.Start $Info $Config
    $length = $Interval.Length + ($Interval.Start - $key.Start)
    $seek = $key.Start.ToString('0.######', [CultureInfo]::InvariantCulture)
    $time = $length.ToString('0.######', [CultureInfo]::InvariantCulture)
    Assert-MediaGuard $Guard
    Write-MediaFile $Raw.Path $Target $seek $time @('-map', '0:a?', '-c', 'copy') $Config ($Info.VideoStart - $Info.StartTime)
    $first = Get-VideoPacket $Target '%+#1' $Config
    if ($first.flags -notlike 'K*' -or $first.data_hash -ne $key.Hash) {
        throw 'The cut does not start with the selected keyframe.'
    }
    return $length
}

function Write-ClipOutput {
    param(
        [string] $Kind, [IDictionary] $Raw, [IDictionary] $Candidate,
        [IDictionary] $Config, [string] $OutputPath, [scriptblock] $BeforePublish, [scriptblock] $Guard
    )

    $directory = Get-MediaDirectory $Kind $Raw $Config
    if (-not $OutputPath) {
        $OutputPath = (Get-ClipOutputPath -Kind $Kind -Raw $Raw -Candidate $Candidate -Config $Config).Path
    }
    $path = Get-MediaPath $OutputPath
    if ([Path]::GetDirectoryName($path) -cne $directory -or [Path]::GetExtension($path) -ne '.mp4' -or
        [Path]::GetFileName($path) -match '[\x00-\x1f<>:"/\\|?*]') {
        throw 'Choose an MP4 file in the output directory.'
    }
    if ([Path]::Exists($path)) { throw 'The clip path already exists. Choose a new path.' }

    $source = Read-MediaInfo $Raw.Path $Config
    $interval = Get-MediaInterval $Candidate $source.Duration
    $null = [Directory]::CreateDirectory($directory)
    $temporary = [Path]::Combine($directory, ".clip-$([Guid]::NewGuid().ToString('N')).partial")
    try {
        if ($Kind -eq 'Share') {
            $frame = Get-ShareFrame $source $Raw.Game $Config.Media
            Write-ShareFile $Raw $temporary $source $interval $frame $Config $Guard
            $result = Read-CheckedOutput $temporary $interval.Length $Kind $Config 0
            if ($result.Width -ne $frame.Width -or $result.Height -ne $frame.Height -or
                $result.AudioTracks -ne [Math]::Min(1, $source.AudioTracks)) {
                throw 'The share video has the wrong frame size or audio track count.'
            }
        }
        else {
            $length = Write-TrimFile $Raw $temporary $source $interval $Config $Guard
            $result = Read-CheckedOutput $temporary $length $Kind $Config 0
            if ($result.VideoCodec -ne $source.VideoCodec -or $result.Width -ne $source.Width -or
                $result.Height -ne $source.Height -or ($result.AudioCodecs -join ',') -ne ($source.AudioCodecs -join ',')) {
                throw 'The cut lost a track or changed its format.'
            }
        }

        $size = [FileInfo]::new($temporary).Length
        if ($BeforePublish) { $null = & $BeforePublish $temporary }
        [File]::Move($temporary, $path, $false)
        return @{ Path = $path; Duration = $result.Duration; Size = $size }
    }
    finally { [File]::Delete($temporary) }
}

function New-ClipShare {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [Parameter(Mandatory)] [IDictionary] $Candidate,
        [Parameter(Mandatory)] [IDictionary] $Config,
        [string] $OutputPath,
        [scriptblock] $BeforePublish,
        [scriptblock] $Guard = { $true }
    )

    $ErrorActionPreference = 'Stop'
    if ($PSCmdlet.ShouldProcess('Review video', 'Encode the clip')) {
        Write-ClipOutput Share $Raw $Candidate $Config $OutputPath $BeforePublish $Guard
    }
}

function New-ClipTrim {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [Parameter(Mandatory)] [IDictionary] $Candidate,
        [Parameter(Mandatory)] [IDictionary] $Config,
        [string] $OutputPath,
        [scriptblock] $BeforePublish,
        [scriptblock] $Guard = { $true }
    )

    $ErrorActionPreference = 'Stop'
    if ($PSCmdlet.ShouldProcess('Approved clip', 'Copy the video and audio tracks')) {
        Write-ClipOutput Trim $Raw $Candidate $Config $OutputPath $BeforePublish $Guard
    }
}

Export-ModuleMember -Function Get-ClipMediaInfo, Get-ClipOutputPath, New-ClipShare, New-ClipTrim, Test-ClipOutput
