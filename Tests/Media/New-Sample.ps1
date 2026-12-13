<#
.SYNOPSIS
Makes a 60-second H.264 recording with two audio tracks.
.PARAMETER OutputPath
Choose a new MP4 file in an existing folder.
#>
#requires -Version 7.4
param(
    [Parameter(Mandatory)]
    [string] $OutputPath
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$destination = [IO.Path]::GetFullPath($OutputPath, $PWD.ProviderPath)
if (Test-Path -LiteralPath $destination) {
    throw 'The output path already exists. Choose a new file name.'
}

$highlights = 'between(t,20,23)+between(t,45,48)'
$filters = @(
    "testsrc2=size=1280x720:rate=30:duration=60,drawbox=x=0:y=0:w=iw:h=ih:color=white@0.8:t=fill:enable='$highlights'[video]"
    "sine=frequency=220:sample_rate=48000:duration=60,volume='if($highlights,1.0,0.05)':eval=frame[game]"
    "anoisesrc=color=pink:amplitude=0.05:seed=42:sample_rate=48000:duration=60,volume='if(between(t,21,22),8,1)':eval=frame[mic]"
) -join ';'

$partial = Join-Path ([IO.Path]::GetDirectoryName($destination)) ([IO.Path]::GetRandomFileName())
try {
    $arguments = @(
        '-nostdin', '-hide_banner', '-loglevel', 'error', '-xerror', '-n'
        '-filter_complex_threads', '1', '-filter_complex', $filters
        '-map', '[video]', '-map', '[game]', '-map', '[mic]'
        '-c:v', 'libx264', '-threads:v', '2', '-preset', 'veryfast', '-g', '15', '-sc_threshold', '0'
        '-c:a', 'aac', '-threads:a', '1', '-movflags', '+faststart', '-f', 'mp4', $partial
    )
    & ffmpeg @arguments
    [IO.File]::Move($partial, $destination)
}
finally {
    [IO.File]::Delete($partial)
}
