#Requires -Version 7.4
using namespace System.IO

$ErrorActionPreference = 'Stop'
$moduleRoot = Join-Path $PSScriptRoot '../../Sources/Media'
$module = Import-Module (Join-Path $moduleRoot 'Media.psm1') -Force -PassThru

function Assert-Rejection {
    param([string] $Command, [hashtable] $Parameters, [string] $Reason)

    $failure = & pwsh -NoLogo -NoProfile -NonInteractive -Command {
        param($modulePath, $name, $call)
        $ErrorActionPreference = 'Stop'
        Import-Module $modulePath
        & $name @call
    } -Args $module.Path, $Command, $Parameters 2>&1
    if ($LASTEXITCODE -eq 0 -or "$failure" -notlike "*$Reason*") {
        throw "$Command must fail with '$Reason'. Got $failure"
    }
}

$folder = [Directory]::CreateTempSubdirectory('media-safety-')
try {
    $source = Join-Path $folder.FullName 'source [1] & (test).mp4'
    & ffmpeg -nostdin -v error -n -f lavfi -i 'testsrc2=s=420x180:r=30:d=4' `
        -f lavfi -i 'sine=f=440:r=48000:d=4' -map 0:v -map 1:a -c:v libx264 -preset veryfast `
        -threads:v 2 -g 60 -sc_threshold 0 -c:a aac -threads:a 1 -movflags +faststart $source
    if ($LASTEXITCODE -ne 0) { throw 'FFmpeg failed to make the input for the safety tests.' }
    $original = (Get-FileHash -LiteralPath $source).Hash
    $media = Get-Content -Raw -LiteralPath (Join-Path $moduleRoot 'Defaults.json') | ConvertFrom-Json -AsHashtable
    $media.ShareName = 'review-{time}.mp4'
    $media.TrimName = 'kept-{name}.mp4'
    $media.AspectLimit = 2.5
    $media.MaxBytes = 1000000
    $config = @{
        Setup = @{ Paths = @{ Work = $folder.FullName }; Tools = @{ FFmpeg = 'ffmpeg'; FFprobe = 'ffprobe' } }
        Media = $media
    }
    $raw = @{ Path = $source; Game = 'Test'; SavedAt = '2001-02-03T04:05:06-03:00' }
    $candidate = @{ Start = 0.25; End = 3.25; Caption = '../other.mp4' }
    $call = @{ Raw = $raw; Candidate = $candidate; Config = $config }
    $directory = Join-Path $folder.FullName 'Media'
    $chosen = (Get-ClipOutputPath -Kind share @call).Path
    $cutPath = (Get-ClipOutputPath -Kind Trim @call).Path
    $reserved = (Get-ClipOutputPath -Kind Share @call -ReservedPaths @($chosen)).Path
    if ($chosen -cne (Join-Path $directory 'review-0405_03_02_2001.mp4') -or
        $reserved -cne (Join-Path $directory 'review-0405_03_02_2001_1.mp4') -or
        $cutPath -cne (Join-Path $folder.FullName 'kept-source [1] & (test).mp4') -or [Path]::Exists($directory)) {
        throw 'Path selection must honor templates and reservations without writing files.'
    }

    $stage = Join-Path $directory "stage-$([Guid]::NewGuid()).mp4"
    $record = & $module {
        param($parameters, $outputPath)
        $attempts = [Collections.Generic.List[long]]::new()
        $writer = (Get-Command Write-MediaFile).ScriptBlock
        function Write-MediaFile {
            $options = $args[4]
            $attempts.Add($options[$options.IndexOf('-b:v') + 1])
            if ($attempts.Count -eq 1) {
                # Model a first encode at the exact byte limit. Run FFmpeg for the retry.
                $file = [File]::Create($args[1])
                try { $file.SetLength(1000000) } finally { $file.Dispose() }
            }
            else { & $writer @args }
        }
        $video = New-ClipShare @parameters -OutputPath $outputPath
        return @{ Share = $video; Rates = $attempts }
    } $call $stage
    $share = $record.Share
    $rates = $record.Rates

    if ($rates.Count -lt 2 -or $rates[0] -ne 2538666 -or $rates[1] -ge $rates[0] -or
        $share.Path -cne $stage -or $share.Size -ge 1000000 -or (Get-ClipMediaInfo $stage $config).Width -ne 420) {
        throw 'A three second share must reserve the audio bitrate and retry at a lower rate.'
    }
    [File]::Move($stage, $chosen)
    $trim = New-ClipTrim @call -OutputPath $cutPath
    $saved = (Get-FileHash -LiteralPath $chosen).Hash
    $kept = (Get-FileHash -LiteralPath $cutPath).Hash
    $nextCut = (Get-ClipOutputPath -Kind Trim @call).Path
    if ($nextCut -cne (Join-Path $folder.FullName 'kept-source [1] & (test)_1.mp4') -or
        $trim.Path -cne $cutPath -or -not (Test-ClipOutput $cutPath 3 $config -Kind Trim) -or
        -not (Test-ClipOutput $chosen 3 $config -Kind Share) -or (Test-ClipOutput $chosen 9 $config) -or
        (Test-ClipOutput $stage 3 $config)) {
        throw 'A restart must identify valid, missing and mistimed output files.'
    }

    Assert-Rejection New-ClipShare ($call + @{ OutputPath = $chosen }) 'already exists'
    Assert-Rejection New-ClipTrim ($call + @{ OutputPath = $cutPath }) 'already exists'
    Assert-Rejection New-ClipTrim ($call + @{ OutputPath = $source }) 'already exists'
    Assert-Rejection New-ClipShare ($call + @{ OutputPath = $nextCut }) 'output directory'
    $media.ShareName = '../escape.mp4'
    Assert-Rejection Get-ClipOutputPath ($call + @{ Kind = 'Share' }) 'simple MP4'
    $media.ShareName = 'review-{time}.mp4'

    $candidate.Start = 1.25
    Assert-Rejection New-ClipTrim $call 'No keyframe'
    $candidate.Start = '0.5 -i other'
    Assert-Rejection New-ClipShare $call 'must be numbers'
    $candidate.Start = -0.5
    Assert-Rejection New-ClipTrim $call 'inside the video'
    $candidate.Start = 0.25
    $candidate.End = 4.5
    Assert-Rejection New-ClipShare $call 'inside the video'
    $candidate.End = 3.25
    $config.Setup.Tools.FFmpeg = 'ffprobe'
    Assert-Rejection New-ClipShare $call 'FFmpeg failed with exit code'
    $config.Setup.Tools.FFmpeg = 'ffmpeg'

    if ((Get-FileHash -LiteralPath $source).Hash -ne $original -or
        (Get-FileHash -LiteralPath $chosen).Hash -ne $saved -or
        (Get-FileHash -LiteralPath $cutPath).Hash -ne $kept -or
        @(Get-ChildItem -LiteralPath $folder.FullName -Recurse -File -Force).Count -ne 3) {
        throw 'A failed operation damaged a file or left a partial output.'
    }

    $damaged = Join-Path $directory 'truncated.mp4'
    [File]::Copy($chosen, $damaged)
    $stream = [File]::OpenWrite($damaged)
    try { $stream.SetLength([long] ($share.Size / 2)) } finally { $stream.Dispose() }
    $header = Get-ClipMediaInfo $damaged $config
    if ($header.Duration -ne $share.Duration -or (Test-ClipOutput $damaged 3 $config -Kind Share)) {
        throw 'The decoder must reject a truncated share even with a complete index.'
    }
    'PASS Size retry, recovery, collisions, bad inputs, process failure and damaged video.'
}
finally {
    if ($folder.Parent.FullName -eq [Path]::TrimEndingDirectorySeparator([Path]::GetTempPath())) {
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force
    }
}
