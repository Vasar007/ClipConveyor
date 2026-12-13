#Requires -Version 7.4
using namespace System.IO

$ErrorActionPreference = 'Stop'
$moduleRoot = Join-Path $PSScriptRoot '../../Sources/Media'
$module = Import-Module (Join-Path $moduleRoot 'Media.psm1') -Force -PassThru

function Assert-Rejection {
    param([string] $Command, [hashtable] $Parameters, [string] $Reason, [switch] $FailAfterWrite)

    $failure = & pwsh -NoLogo -NoProfile -NonInteractive -Command {
        param($modulePath, $name, $call, $failAfterWrite)
        $ErrorActionPreference = 'Stop'
        $mediaModule = Import-Module $modulePath -PassThru
        if ($failAfterWrite) {
            $call.BeforePublish = { throw 'The callback ran before validation.' }
            & $mediaModule {
                function script:Read-CheckedOutput {
                    if (-not [IO.File]::Exists($args[0])) { throw 'No temporary file to test.' }
                    throw [IO.InvalidDataException]::new('Forced failure after the write.')
                }
            }
        }
        & $name @call
    } -Args $module.Path, $Command, $Parameters, $FailAfterWrite.IsPresent 2>&1
    if ($LASTEXITCODE -eq 0 -or "$failure" -notlike "*$Reason*") {
        throw "$Command must fail with '$Reason'. Got $failure"
    }
}

function Assert-WriterGuard {
    param([DirectoryInfo] $Folder, [ValidateSet('New-ClipShare', 'New-ClipTrim')] [string] $Writer)

    $guardWriter = @'
$mediaModule = Import-Module -Name ([Console]::ReadLine()) -PassThru
$work = [Console]::ReadLine()
$command = [Console]::ReadLine()
& $mediaModule {
    function script:Read-MediaInfo {
        [IO.File]::WriteAllText($args[1].Marker, 'Unexpected probe')
        exit 42
    }
}
$config = @{ Setup = @{ Paths = @{ Work = $work } }; Marker = Join-Path $work 'probe.txt' }
$inputRaw = @{ Path = Join-Path $work 'input.mp4'; Game = 'Test' }
$wrongFolder = if ($command -eq 'New-ClipTrim') { Join-Path $work 'Media' } else { $work }
& $command -Raw $inputRaw -Candidate @{ Start = 0; End = 1 } -Config $config `
    -OutputPath (Join-Path $wrongFolder 'misplaced.mp4') -ErrorAction SilentlyContinue
'@
    $guardFailure = $module.Path, $folder.FullName, $Writer | & pwsh -NoLogo -NoProfile -NonInteractive -Command $guardWriter 2>&1
    if ($LASTEXITCODE -eq 0 -or [File]::Exists((Join-Path $folder.FullName 'probe.txt')) -or
        "$guardFailure" -notlike '*output directory*') {
        throw "A caller bypassed the output directory guard in $Writer."
    }
}

function Assert-DelayedVideo {
    param([string] $Folder, [hashtable] $Config)

    $path = Join-Path $Folder 'delayed.mp4'
    & ffmpeg -nostdin -v error -n -f lavfi -i 'testsrc2=s=160x90:r=50:d=2' `
        -f lavfi -i 'sine=r=48000:d=2' -vf 'setpts=PTS+15' -fps_mode:v passthrough `
        -c:v libx264 -threads:v 2 -preset veryfast -bf 0 -g 25 -c:a aac -threads:a 1 -output_ts_offset 1 $path
    if ($LASTEXITCODE -ne 0) { throw 'FFmpeg failed to offset the first video frame.' }
    $timing = & ffprobe -v error -select_streams V:0 -show_entries stream=start_time:format=start_time -of json -i $path |
        ConvertFrom-Json
    $origin = [double] $timing.format.start_time
    if ($LASTEXITCODE -ne 0 -or $origin -le 0 -or [double] $timing.streams[0].start_time -le $origin) {
        throw 'The test needs a nonzero start time with audio before video.'
    }

    $expected = 2 + [double] $timing.streams[0].start_time - $origin
    if ([Math]::Abs((Get-ClipMediaInfo $path $Config).Duration - $expected) -gt 0.001) {
        throw 'The recording duration must include the lead before the first picture.'
    }
    $recording = @{ Path = $path; Game = 'Test'; SavedAt = '2001-02-03T04:05:06Z' }
    foreach ($start in 0.0, 0.05) {
        $interval = @{ Start = $start; End = $start + 1 }
        $cut = New-ClipTrim $recording $interval $Config
        $share = New-ClipShare $recording $interval $Config
        if (-not (Test-ClipOutput $cut.Path 1 $Config -Kind Trim) -or
            -not (Test-ClipOutput $share.Path 1 $Config -Kind Share)) {
            throw 'Both outputs must keep the first picture and the leading audio.'
        }
    }
}

function Assert-UnevenTiming {
    param([string] $Folder, [hashtable] $Config)

    $path = Join-Path $Folder 'uneven.mp4'
    $timing = "settb=1/1000,setpts='PTS+if(eq(mod(N,10),2),28,0)'"
    & ffmpeg -nostdin -v error -n -f lavfi -i 'testsrc2=s=160x90:r=30:d=3' `
        -vf $timing -fps_mode:v vfr -enc_time_base:v 1:1000 -c:v libx264 -preset veryfast -threads:v 2 -g 12 $path
    if ($LASTEXITCODE -ne 0) { throw 'FFmpeg failed to generate uneven frame times.' }
    $cut = New-ClipTrim -Raw @{ Path = $path } -Candidate @{ Start = 0; End = 2 } -Config $Config
    if (-not (Test-ClipOutput $cut.Path 2 $Config -Kind Trim)) {
        throw 'Recovery rejected valid frames with distinct timestamps.'
    }
}

function Assert-PublishStep {
    param([string] $Command, [string] $Directory, [hashtable] $Parameters)

    foreach ($scenario in 'Success', 'Abort', 'Conflict') {
        $target = Join-Path $Directory "$Command-$scenario.mp4"
        $trace = "$target.digest"
        $request = @{ Target = $target; Trace = $trace; Mode = $scenario }
        $failure = & pwsh -NoLogo -NoProfile -NonInteractive -Command {
            param($modulePath, $name, $call, $request)
            $ErrorActionPreference = 'Stop'
            Import-Module $modulePath
            $callback = {
                param($file)
                if (-not [IO.Path]::IsPathFullyQualified($file) -or [IO.File]::Exists($request.Target)) {
                    throw 'The callback needs an absolute path before the move.'
                }
                [IO.File]::AppendAllText($request.Trace, (Get-FileHash -LiteralPath $file).Hash)
                if ($request.Mode -eq 'Abort') { throw 'Could not save intent.' }
                if ($request.Mode -eq 'Conflict') { [IO.File]::WriteAllText($request.Target, 'another writer') }
                'Ignore callback output'
            }.GetNewClosure()
            $result = & $name @call -OutputPath $request.Target -BeforePublish $callback
            if ($result -isnot [hashtable] -or $result.Path -cne $request.Target) { throw 'Unexpected result.' }
        } -Args $module.Path, $Command, $Parameters, $request 2>&1
        $status = $LASTEXITCODE
        if (-not [File]::Exists($trace) -or [File]::ReadAllText($trace) -notmatch '^[0-9A-F]{64}$') {
            throw "$Command must call BeforePublish exactly once. Got $failure"
        }
        if ($scenario -eq 'Success' -and ($status -ne 0 -or
            (Get-FileHash -LiteralPath $target).Hash -ne [File]::ReadAllText($trace))) {
            throw "$Command did not publish the file that the callback read. Got $failure"
        }
        if ($scenario -eq 'Abort' -and ($status -eq 0 -or [File]::Exists($target) -or
            "$failure" -notlike '*Could not save intent*')) {
            throw "$Command ignored a callback failure."
        }
        if ($scenario -eq 'Conflict' -and ($status -eq 0 -or [File]::ReadAllText($target) -cne 'another writer')) {
            throw "$Command replaced a competing file."
        }
    }
}

# A script block passed to pwsh adds error handling that can mask a caller's preference.
$guardCommand = @'
Import-Module -Name ([Console]::ReadLine())
$cfg = @{ Setup = @{ Paths = @{ Work = [IO.Path]::GetTempPath() } }; Media = @{ ShareName = '../escape.mp4' } }
Get-ClipOutputPath -Kind Share -Config $cfg -Raw @{Path='input.mp4'} -Candidate @{} -ErrorAction Ignore
'@
$failure = $module.Path | & pwsh -NoLogo -NoProfile -NonInteractive -Command $guardCommand 2>&1
if ($LASTEXITCODE -eq 0 -or "$failure" -notlike '*simple MP4*') {
    throw 'The caller disabled the file name guard.'
}

$folder = [Directory]::CreateTempSubdirectory('media-safety-')
try {
    Assert-WriterGuard $folder New-ClipShare
    Assert-WriterGuard $folder New-ClipTrim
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
    $aliasPath = [Path]::Combine($directory, '.', [Path]::GetFileName($chosen)).Replace('\', '/')
    $pending = $candidate + @{ TrimPath = [Path]::Combine($folder.FullName, '.', [Path]::GetFileName($cutPath)) }
    $held = Get-ClipOutputPath -Kind Trim -Raw $raw -Config $config -Candidate $pending
    if ((Get-ClipOutputPath -Kind Share @call -ReservedPaths $aliasPath).Path -cne $reserved -or
        $held.Path -cne (Join-Path $folder.FullName 'kept-source [1] & (test)_1.mp4')) {
        throw 'A second spelling bypassed a path reservation.'
    }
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

    if ((Test-ClipOutput $chosen 1 $config -Kind Share) -or (Test-ClipOutput $cutPath 2 $config -Kind Trim)) {
        throw 'Recovery accepted a file that runs too long.'
    }
    $media.Codec = 'hevc'
    if (Test-ClipOutput $chosen 3 $config -Kind Share) { throw 'Recovery ignored the share codec.' }
    $media.Codec = 'h264'
    $media.MaxBytes = $share.Size
    if (Test-ClipOutput $chosen 3 $config -Kind Share) { throw 'Recovery ignored the size limit.' }
    $media.MaxBytes = 1000000

    Assert-Rejection New-ClipTrim ($call + @{ OutputPath = $nextCut }) 'Forced failure after the write' -FailAfterWrite
    Assert-Rejection New-ClipShare ($call + @{ OutputPath = $chosen }) 'already exists'
    Assert-Rejection New-ClipTrim ($call + @{ OutputPath = $cutPath }) 'already exists'
    Assert-Rejection New-ClipTrim ($call + @{ OutputPath = $source }) 'already exists'
    Assert-Rejection New-ClipShare ($call + @{ OutputPath = $nextCut }) 'output directory'
    $media.ShareName = '../escape.mp4'
    Assert-Rejection Get-ClipOutputPath ($call + @{ Kind = 'Share' }) 'simple MP4'
    $media.ShareName = 'review-{time}.mp4'

    $localTime = @{ Path = $source; SavedAt = [DateTime]::new(2001, 2, 3) }
    $invalid = @{ Kind = 'Share'; Raw = $localTime; Candidate = $candidate; Config = $config }
    Assert-Rejection Get-ClipOutputPath $invalid 'offset'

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
    Assert-DelayedVideo $folder.FullName $config
    Assert-UnevenTiming $folder.FullName $config
    Assert-PublishStep New-ClipShare $directory $call
    Assert-PublishStep New-ClipTrim $folder.FullName $call
    if ((Get-FileHash -LiteralPath $source).Hash -ne $original -or
        (Get-ChildItem -LiteralPath $folder.FullName -Recurse -Force -Filter '*.partial')) {
        throw 'Publication changed the input or left a temporary file.'
    }
    'PASS Size retry, recovery, collisions, failures, damaged video, timing and publication.'
}
finally {
    if ($folder.Parent.FullName -eq [Path]::TrimEndingDirectorySeparator([Path]::GetTempPath())) {
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force
    }
}
