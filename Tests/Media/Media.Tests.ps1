#Requires -Version 7.4
using namespace System.IO

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$moduleRoot = Join-Path $PSScriptRoot '../../Sources/Media'
Import-Module (Join-Path $moduleRoot 'Media.psm1') -Force

function New-TestRecording {
    [CmdletBinding(SupportsShouldProcess)]
    param([string] $Path, [string] $Codec, [string] $Shape, [int] $Tracks, [string] $Sound, [string] $PixelAspect)

    if (-not $PSCmdlet.ShouldProcess('Temporary video', 'Generate test signals')) { return }
    $pattern = "testsrc2=s=$($Shape):r=30:d=4"
    if ($PixelAspect) { $pattern += ",setsar=$PixelAspect" }
    $options = @(
        '-nostdin', '-v', 'error', '-n', '-filter_complex_threads', '1'
        '-f', 'lavfi', '-i', $pattern
    )
    $maps = @('-map', '0:v')
    for ($i = 1; $i -le $Tracks; $i++) {
        $audio = switch ($Sound) {
            'Silence' { 'anullsrc=r=48000:cl=mono:d=4' }
            'Noise' { "anoisesrc=seed=$($i):r=48000:d=4:amplitude=0.1" }
            default {
                if ($i -eq 1) { "sine=f=440:r=48000:d=4,volume='lt(t,2)':eval=frame" }
                else { "sine=f=880:r=48000:d=4,volume='gte(t,2)':eval=frame" }
            }
        }
        $options += @('-f', 'lavfi', '-i', $audio)
        $maps += @('-map', "$($i):a")
    }
    $options += $maps
    if ($Codec -eq 'hevc') {
        $options += @('-c:v', 'libx265', '-x265-params', 'pools=2:frame-threads=1:log-level=error:keyint=15:scenecut=0')
    }
    else { $options += @('-c:v', 'libx264', '-g', '15', '-sc_threshold', '0') }
    if ($Tracks) { $options += @('-c:a', 'aac', '-threads:a', '1') }
    & ffmpeg @options -threads:v 2 -preset veryfast -movflags +faststart $Path
}

function Get-FrameHash {
    param([string] $Path, [double] $Start)

    & ffmpeg -nostdin -v error -xerror -abort_on empty_output -threads 2 -ss $Start -i $Path `
        -map 0:V:0 -frames:v 1 -threads 1 -f hash -hash sha256 -
}

function Get-PacketList {
    param([string] $Path)

    $data = & ffprobe -v error -show_packets -show_data_hash sha256 -show_entries packet=stream_index,data_hash -of json -i $Path |
        ConvertFrom-Json
    return $data.packets
}

function Assert-StreamCopy {
    param([string] $Source, [string] $Cut, [int] $Tracks)

    # A seek to 1.49 can land on the next HEVC keyframe at 1.50.
    $expected = Get-FrameHash $Source 1
    $first = Get-FrameHash $Cut 0
    if ($expected -notmatch '^SHA256=[0-9a-f]{64}$' -or $first -ne $expected) {
        throw 'The first decoded picture differs from the preceding source keyframe.'
    }

    $before = Get-PacketList $Source
    $after = Get-PacketList $Cut
    foreach ($index in 0..$Tracks) {
        $original = @($before | Where-Object stream_index -EQ $index | ForEach-Object data_hash) -join ','
        $kept = @($after | Where-Object stream_index -EQ $index | ForEach-Object data_hash) -join ','
        if (-not $kept -or -not $original.Contains($kept)) {
            throw "Stream $index does not contain consecutive source packets."
        }
    }
}

function Assert-AudioMix {
    param([string] $Path)

    $filter = 'asetnsamples=n=4800,astats=metadata=1:reset=1:measure_overall=none:measure_perchannel=Zero_crossings,ametadata=mode=print:file=-'
    $stats = & ffmpeg -nostdin -v error -xerror -threads 1 -i $Path -map 0:a:0 -af $filter -threads 1 -f null -
    $counts = [int[]] ($stats -match 'Zero_crossings=' -replace '^.*=')
    # The first track ends and the second starts 0.51 seconds into the share.
    if ($counts.Count -lt 8 -or [Math]::Abs($counts[3] - 88) -gt 3 -or [Math]::Abs($counts[7] - 176) -gt 3) {
        throw 'The share must contain both tones at their original times.'
    }
}

function Assert-Share {
    param([hashtable] $Share, [string] $Shape, [string] $Codec, [int] $Tracks)

    $probe = & ffprobe -v error -show_streams -of json -i $Share.Path | ConvertFrom-Json
    $video = $probe.streams[0]
    if ("$($video.width)x$($video.height)" -ne $Shape -or $video.codec_name -ne $Codec -or
        ($Codec -eq 'hevc' -and $video.codec_tag_string -ne 'hvc1')) {
        throw "Expected a $Shape $Codec share. Got $($video.width)x$($video.height) $($video.codec_name)."
    }
    if ($probe.streams.Count -ne 1 + [Math]::Min(1, $Tracks) -or ($Tracks -and $probe.streams[1].codec_name -ne 'aac')) {
        throw 'Unexpected share audio layout.'
    }
    if ($Share.Size -ne [FileInfo]::new($Share.Path).Length -or $Share.Size -ge 48000000 -or
        [Math]::Abs($Share.Duration - 2.01) -gt 0.05) {
        throw 'The share size or duration is wrong.'
    }
    $bytes = [Text.Encoding]::ASCII.GetString([File]::ReadAllBytes($Share.Path))
    if ($bytes.IndexOf('moov') -lt 0 -or $bytes.IndexOf('moov') -ge $bytes.IndexOf('mdat')) {
        throw 'The share index must precede the media data.'
    }
}

$folder = [Directory]::CreateTempSubdirectory('media-test-')
try {
    $settings = Get-Content -Raw -LiteralPath (Join-Path $moduleRoot 'Defaults.json') | ConvertFrom-Json -AsHashtable
    $config = @{
        Setup = @{ Paths = @{ Work = $folder.FullName }; Tools = @{ FFmpeg = 'ffmpeg'; FFprobe = 'ffprobe' } }
        Media = $settings
    }
    $settings.GameRules = '{"Keys":{"Action":"Scale"},"Center":{"Action":"Crop"},"Small":{"Action":"Scale","Width":224}}' |
        ConvertFrom-Json -AsHashtable
    $candidate = @{ Start = 1.49; End = 3.5; Game = '../untrusted' }
    $shapes = @(
        @{ Source = '320x180'; Game = 'center'; Share = '320x180' }
        @{ Source = '420x180'; Game = 'Small'; Share = '224x96' }
        @{ Source = '640x180'; Game = 'center'; Share = '320x180' }
    )
    $cases = foreach ($codec in 'h264', 'hevc') {
        foreach ($shape in $shapes) { $shape + @{ Codec = $codec; Tracks = 2; Sound = 'Tones' } }
    }
    $cases += @(
        @{ Codec = 'h264'; Source = '512x144'; Game = 'Default'; Share = '2560x720'; Tracks = 0 }
        @{ Codec = 'hevc'; Source = '160x200'; Game = 'Small'; Share = '160x200'; Tracks = 1; Sound = 'Noise' }
        @{ Codec = 'h264'; Source = '240x180'; Game = 'Center'; Share = '240x180'; Tracks = 2; Sound = 'Silence' }
        @{ Codec = 'h264'; Source = '352x160'; Game = 'Small'; Share = '224x102'; Tracks = 3; Sound = 'Noise' }
        @{ Codec = 'h264'; Source = '704x480'; Game = 'Center'; Share = '704x480'; Tracks = 0; PixelAspect = '40/33' }
        @{ Codec = 'h264'; Source = '848x480'; Game = 'Center'; Share = '720x480'; Tracks = 0; PixelAspect = '32/27' }
    )

    $index = 0
    foreach ($case in $cases) {
        $path = Join-Path $folder.FullName "-test [a] & b ($index).mp4"
        New-TestRecording $path $case.Codec $case.Source $case.Tracks $case.Sound $case.PixelAspect
        $original = (Get-FileHash -LiteralPath $path).Hash
        $raw = @{ Path = $path; Game = $case.Game; SavedAt = '2001-02-03T01:04:05+07:00' }
        $inputInfo = Get-ClipMediaInfo -Path $path -Config $config
        if ($inputInfo -isnot [hashtable] -or $inputInfo.VideoCodec -ne $case.Codec -or
            $inputInfo.AudioTracks -ne $case.Tracks -or [Math]::Abs($inputInfo.Duration - 4) -gt 0.01 -or
            "$($inputInfo.Width)x$($inputInfo.Height)" -ne $case.Source) {
            throw 'The probe does not match the generated input.'
        }

        $expectedCodec = if ($index -eq 1) { 'hevc' } else { 'h264' }
        if ($index -gt 0) { $settings.Codec = $expectedCodec }
        $share = New-ClipShare -Raw $raw -Candidate $candidate -Config $config
        $suffix = if ($index) { "_$index" } else { '' }
        if ([Path]::GetFileName($share.Path) -cne "Converted_0104_03_02_2001$suffix.mp4") {
            throw 'The share name lost the original minute or the collision suffix.'
        }
        Assert-Share $share $case.Share $expectedCodec $case.Tracks
        if ($case.Sound -eq 'Tones') { Assert-AudioMix $share.Path }

        $cut = New-ClipTrim -Raw $raw -Candidate $candidate -Config $config
        Assert-StreamCopy $path $cut.Path $case.Tracks
        if ([Path]::GetFileName($cut.Path) -cne "Trimmed $([Path]::GetFileName($path))" -or
            $cut.Size -ne [FileInfo]::new($cut.Path).Length -or $cut.Duration -lt 2.49 -or $cut.Duration -gt 2.75) {
            throw 'The cut name, size or duration is wrong.'
        }
        if ((Get-FileHash -LiteralPath $path).Hash -ne $original) { throw 'A writer changed the recording.' }
        $index++
    }
    "PASS $index recordings, mixed audio, frame rules, first decoded frames and packet hashes."
}
finally {
    if ($folder.Parent.FullName -eq [Path]::TrimEndingDirectorySeparator([Path]::GetTempPath())) {
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force
    }
}
