#requires -Version 7.4
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

function Get-AudioWindows {
    param([string] $Path, [int] $Track)

    # Ignore AAC padding beyond 60 seconds. Sample away from gain changes.
    $filters = @(
        'atrim=end_sample=2880000'
        'asetnsamples=n=4800'
        'astats=metadata=1:reset=1:measure_overall=none:measure_perchannel=RMS_level+Zero_crossings'
        'ametadata=mode=print:file=-'
    ) -join ','
    $stats = & ffmpeg -nostdin -v error -xerror -threads 1 -filter_threads 1 -i $Path `
        -map "0:a:$Track" -af $filters -threads 1 -f null -
    $levels = $stats -match 'RMS_level=' -replace '^.*='
    $crossings = $stats -match 'Zero_crossings=' -replace '^.*='
    if ($levels.Count -ne 600 -or $crossings.Count -ne 600) {
        throw "Expected 600 audio windows for track $Track."
    }
    $middle = 0..119 | ForEach-Object { 5 * $_ + 2 }
    return @{ Level = [double[]] $levels[$middle]; Crossings = [double[]] $crossings[$middle] }
}

$folder = [IO.Directory]::CreateTempSubdirectory('sample-')
$path = Join-Path $folder.FullName 'test [game & mic].mp4'
try {
    & "$PSScriptRoot/New-Sample.ps1" -OutputPath $path

    $info = & ffprobe -v error -show_streams -of json -i $path | ConvertFrom-Json
    $video = $info.streams[0]
    if (($info.streams.codec_name -join ',') -ne 'h264,aac,aac' -or
        $video.width -ne 1280 -or $video.height -ne 720 -or $video.r_frame_rate -ne '30/1') {
        throw 'Expected 720p H.264 at 30 fps followed by two AAC tracks.'
    }
    foreach ($stream in $info.streams) {
        if ([Math]::Abs([double] $stream.duration - 60) -gt (1 / 30)) {
            throw "Expected stream $($stream.index) to last 60 seconds."
        }
        if ($stream.codec_type -eq 'audio' -and ($stream.sample_rate -ne '48000' -or $stream.channels -ne 1)) {
            throw 'Expected mono audio at 48 kHz.'
        }
    }

    $videoData = & ffprobe -v error -select_streams v -show_entries packet=pts_time,flags -of json -i $path |
        ConvertFrom-Json
    $keys = @($videoData.packets | Where-Object flags -Like 'K*')
    if ($videoData.packets.Count -ne 1800 -or $keys.Count -ne 120) {
        throw 'Expected 1,800 frames and 120 keyframes.'
    }

    $filter = "select='eq(mod(n,15),7)',scale=64:36,signalstats,metadata=print:key=lavfi.signalstats.YAVG:file=-"
    $stats = & ffmpeg -nostdin -v error -xerror -threads 2 -filter_threads 1 -i $path `
        -map 0:v:0 -vf $filter -threads 1 -f null -
    $brightness = [double[]] ($stats -match 'YAVG=' -replace '^.*=')
    $game = Get-AudioWindows -Path $path -Track 0
    $mic = Get-AudioWindows -Path $path -Track 1
    foreach ($values in $brightness, $game.Level, $game.Crossings, $mic.Level, $mic.Crossings) {
        if ($values.Count -ne 120) {
            throw "Expected 120 measurements per signal. Got $($values.Count)."
        }
    }

    for ($i = 0; $i -lt 120; $i++) {
        $time = $i / 2
        if ([double] $keys[$i].pts_time -ne $time) {
            throw "Expected a keyframe at $time s."
        }
        $highlight = ($time -ge 20 -and $time -lt 23) -or ($time -ge 45 -and $time -lt 48)
        $expectedBrightness = if ($highlight) { 213 } else { 126 }
        $expectedTone = if ($highlight) { -21 } else { -47 }
        $expectedNoise = if ($time -ge 21 -and $time -lt 22) { -22 } else { -40 }
        if ([Math]::Abs($brightness[$i] - $expectedBrightness) -gt 5) {
            throw "Unexpected brightness at $time s. Got $($brightness[$i])."
        }
        # A 220 Hz tone crosses zero about 44 times in 100 ms.
        if ([Math]::Abs($game.Level[$i] - $expectedTone) -gt 2 -or [Math]::Abs($game.Crossings[$i] - 44) -gt 2) {
            throw "Expected a 220 Hz tone near $expectedTone dB at $time s. Got $($game.Level[$i]) dB and $($game.Crossings[$i]) zero crossings."
        }
        if ([Math]::Abs($mic.Level[$i] - $expectedNoise) -gt 5 -or $mic.Crossings[$i] -lt 200) {
            throw "Expected microphone noise near $expectedNoise dB at $time s. Got $($mic.Level[$i]) dB and $($mic.Crossings[$i]) zero crossings."
        }
    }
    'PASS Sample video, half-second keyframes, flashes, game tone and microphone burst.'
}
finally {
    [IO.File]::Delete($path)
    $folder.Delete()
}
