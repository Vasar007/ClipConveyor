#requires -Version 7.4
$ErrorActionPreference = 'Stop'
$judge = Join-Path $PSScriptRoot '../../Sources/Judge'
$module = Import-Module (Join-Path $judge 'Judge.psm1') -PassThru
$tools = @{ FFmpeg = (Get-Command ffmpeg).Source; FFprobe = (Get-Command ffprobe).Source }
$config = @{
    Setup = @{ Tools = $tools }
    Judge = Get-Content -LiteralPath (Join-Path $judge 'Defaults.json') -Raw | ConvertFrom-Json -AsHashtable
}
$config.Judge.Evidence = @{
    ProxyWidth = 320; ProxyHeight = 180; ProxyFps = 4
    OverviewWidth = 128; OverviewHeight = 72; OverviewSeconds = 1
    OverviewColumns = 2; OverviewRows = 2; MaxOverviewSheets = 2
    ZoomWidth = 160; ZoomHeight = 90; ZoomSeconds = 4; ZoomGrid = 2
    MicWindows = 3; GameTrack = 0; MicTrack = 1; Threads = 1
}
$script:passed = 0

function Assert-Evidence($Condition, [string]$Case) {
    if ($Condition -isnot [bool] -or !$Condition) {
        throw "Evidence. Failed: 1, Passed: $script:passed, Total: $($script:passed + 1). $Case"
    }
    $script:passed++
}

function Invoke-TestMedia([string]$Executable, [string[]]$Arguments) {
    $result = & $module {
        param($Tool, $Options, $Folder)
        Invoke-JudgeProcess -Executable $Tool -Arguments $Options -Directory $Folder -TimeoutSeconds 60
    } $Executable $Arguments $temp.FullName
    if ($result.ExitCode -ne 0) { throw 'The test media command failed.' }
    $result.StdOut
}

function Invoke-TestRecording([string]$Source, [string]$Folder) {
    $directory = New-Item -ItemType Directory -Path (Join-Path $temp.FullName $Folder)
    & $module {
        param($Raw, $Settings, $Work)
        Invoke-JudgeEvidencePreparation -Raw $Raw -Config $Settings -Directory $Work
    } @{ Path = $Source; Duration = 30 } $config $directory.FullName
}

function Get-TestStream([string]$Path) {
    $json = Invoke-TestMedia $tools.FFprobe @('-v', 'error', '-protocol_whitelist', 'file',
        '-show_entries', 'stream=codec_type,codec_name,width,height', '-of', 'json', '-i', $Path)
    ($json | ConvertFrom-Json).streams
}

function Invoke-ProbeCase([double]$Approved, [string]$Probed) {
    $record = @{ Duration = $Approved; Path = Join-Path $temp.FullName 'copy.mp4' } | ConvertTo-Json | ConvertFrom-Json -AsHashtable
    $stubs = @{ Judge = $config.Judge; Setup = @{ Tools = @{ FFprobe = 'unused' } } }
    & $module {
        param($Raw, $Settings, $DurationText, $Check, $Work)
        $Check.Video = @{ codec_type = 'video'; duration = $DurationText; disposition = @{ attached_pic = 0 } }
        function Invoke-JudgeProcess {
            @{ ExitCode = 0; StdOut = ConvertTo-Json @{ streams = @($Check.Video) } -Depth 4 }
        }
        function Invoke-JudgeFFmpeg { $Check.Calls++ }
        function Invoke-JudgeSheet { param($Run, $Kind, $Start) @{ Kind = $Kind; Start = $Start; Duration = $Run.Duration } }
        Invoke-JudgeEvidencePreparation $Raw $Settings $Work
    } $record $stubs $Probed $track $temp.FullName
}

$temp = [IO.Directory]::CreateTempSubdirectory('clip-judge-evidence-')
try {
    $track = @{ Calls = 0 }
    $failure = $null
    try { $null = Invoke-ProbeCase 300 '600' }
    catch { $failure = $_.Exception.Message }
    Assert-Evidence ($failure -like 'The video exceeds its approved duration.*' -and !$track.Calls) 'Block stale durations before an encode.'
    $restored = Invoke-ProbeCase 300.033333 '300.033333'
    Assert-Evidence ($restored.Duration -eq 300.033333 -and $track.Calls -eq 1) 'Accept a precise duration after a JSON round trip.'

    $peaks = [double[]]::new(200)
    $peaks[39] = 1
    $peaks[79] = 2
    $peaks[119] = 3
    $peaks[199] = 4
    $starts = & $module { param($Mic) Get-JudgeZoomStart $Mic 200 40 3 } $peaks
    Assert-Evidence (($starts -join ',') -ceq '80,40,0,160') 'A peak in the tail must not consume another zoom slot.'
    $peaks = [double[]]::new(80)
    $peaks[78] = 1
    $starts = & $module { param($Mic) Get-JudgeZoomStart $Mic 80 40 3 } $peaks
    Assert-Evidence (($starts -join ',') -ceq '40') 'An isolated late peak needs only the tail.'
    $peaks = [double[]]::new(50)
    $peaks[5] = 2
    $starts = & $module { param($Mic) Get-JudgeZoomStart $Mic 50 40 3 } $peaks
    Assert-Evidence (($starts -join ',') -ceq '0,10') 'Keep an earlier peak even if the sheets overlap.'

    # Gray changes each second. White bars mark the edges of the wide picture.
    $source = Join-Path $temp.FullName 'wide [sample].mkv'
    $video = "nullsrc=s=320x90:r=4:d=24,geq=lum='if(between(X,20,299),40+8*floor(T),235)':cb=128:cr=128"
    # The game track outlasts the video. The video sets the time limit.
    $game = 'aevalsrc=0.01*sin(880*PI*t):s=8000:d=25'
    $mic = "aevalsrc='sin(440*PI*t)*(0.1*between(t,2,6)+0.6*between(t,9,13)+0.2*between(t,15,18))':s=8000:d=24"
    $common = @('-nostdin', '-n', '-v', 'error', '-filter_threads', '1', '-threads', '1', '-protocol_whitelist', 'file')
    $null = Invoke-TestMedia $tools.FFmpeg ($common + @('-f', 'lavfi', '-i', $video, '-f', 'lavfi', '-i', $game,
        '-f', 'lavfi', '-i', $mic, '-map', '0:v', '-map', '1:a', '-map', '2:a', '-threads', '1',
        '-c:v', 'ffv1', '-c:a', 'pcm_s16le', $source))

    $hash = (Get-FileHash -LiteralPath $source).Hash
    $result = Invoke-TestRecording $source 'long'
    Assert-Evidence ((Get-FileHash -LiteralPath $source).Hash -eq $hash) 'The recording changed.'
    Assert-Evidence ($result.Duration -eq 24) 'Use the actual duration of the video.'
    $proxy = @(Get-TestStream (Join-Path $temp.FullName 'long/proxy.mp4'))
    Assert-Evidence ($proxy.Count -eq 1 -and $proxy[0].codec_type -eq 'video' -and
        $proxy[0].width -eq 320 -and $proxy[0].height -eq 180) 'The proxy must have only the target video stream.'

    $levels = $result.Levels | ConvertFrom-Csv
    Assert-Evidence ($levels.Count -eq 24 -and $levels[23].second -eq '23' -and
        [math]::Abs([double]$levels[9].game_dbfs + 43) -lt 0.2 -and
        [math]::Abs([double]$levels[9].mic_dbfs + 7.4) -lt 0.2 -and
        [double]$levels[8].mic_dbfs -lt -80) 'Keep game and microphone levels separate and align them by second.'

    $overview = @($result.Sheets | Where-Object Kind -EQ Overview)
    $zoom = @($result.Sheets | Where-Object Kind -EQ Zoom)
    Assert-Evidence ($overview.Count -eq 2 -and $overview[1].Start -eq 12 -and $overview[1].Step -eq 3) 'Fit the whole clip into the overview limit.'
    Assert-Evidence (($zoom.Start -join ',') -eq '9,2,14,20' -and $zoom[0].Step -eq 1) 'Rank separate peaks, prefer the earlier tie and keep the tail.'
    foreach ($sheet in @($overview[1], $zoom[0])) {
        $size = if ($sheet.Kind -eq 'Overview') { 128 } else { 160 }
        $stream = Get-TestStream $sheet.Path
        Assert-Evidence ($stream.codec_name -eq 'mjpeg' -and $stream.width -eq 2 * $size -and
            $stream.height -eq 2 * $size * 9 / 16 -and $sheet.Rows -eq 2 -and $sheet.Columns -eq 2) "Wrong $($sheet.Kind) grid."

        $file = Join-Path $temp.FullName "$($sheet.Kind).gray"
        $null = Invoke-TestMedia $tools.FFmpeg ($common + @('-i', $sheet.Path, '-pix_fmt', 'gray',
            '-threads', '1', '-f', 'rawvideo', $file))
        $pixels = [IO.File]::ReadAllBytes($file)
        $center = $stream.width * ($stream.height / 4) + $size / 2
        Assert-Evidence ($pixels[$center - $size / 2 + 3] -gt 220 -and $pixels[$center + $size / 2 - 3] -gt 220 -and
            $pixels[$size / 2] -lt 10) "The $($sheet.Kind) must keep both edges and pad the wide frame."
        $last = $center + $size + $stream.width * $stream.height / 2
        $second = $sheet.Start + 3 * $sheet.Step
        $expected = (40 + 8 * $second - 16) * 255 / 219
        Assert-Evidence ([math]::Abs($pixels[$last] - $expected) -lt 5) "The last $($sheet.Kind) frame has the wrong time."
    }

    $single = Join-Path $temp.FullName 'single.mkv'
    $null = Invoke-TestMedia $tools.FFmpeg ($common + @('-i', $source, '-map', '0:v', '-map', '0:a:1',
        '-t', '13.25', '-c:v', 'copy', '-c:a', 'pcm_s16le', $single))
    $config.Judge.Evidence.GameTrack = 1
    $config.Judge.Evidence.MicTrack = 0
    $one = Invoke-TestRecording $single 'single'
    $oneTrack = $one.Levels | ConvertFrom-Csv
    Assert-Evidence ($oneTrack[9].game_dbfs -ceq '' -and [double]$oneTrack[9].mic_dbfs -lt -7) 'Leave the missing game track empty.'
    $tail = @($one.Sheets | Where-Object Kind -EQ Zoom)
    Assert-Evidence ($tail.Count -eq 1 -and $tail[0].Start -eq 9.25) 'Do not repeat a peak in the last window.'

    $short = Join-Path $temp.FullName 'short.mkv'
    $null = Invoke-TestMedia $tools.FFmpeg ($common + @('-i', $source, '-map', '0:v', '-t', '0.75', '-c', 'copy', $short))
    $brief = Invoke-TestRecording $short 'short'
    Assert-Evidence ($brief.Levels -eq "second,game_dbfs,mic_dbfs`n0,," -and $brief.Sheets.Count -eq 2 -and
        $brief.Sheets[1].Kind -eq 'Zoom' -and $brief.Sheets[1].Start -eq 0) 'Keep one tail and empty levels for a short clip without audio.'
}
finally {
    $tempRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
    if ($temp.Parent.FullName -eq $tempRoot -and $temp.Name.StartsWith('clip-judge-evidence-')) {
        Remove-Item -LiteralPath $temp.FullName -Recurse -Force
    }
}
"Evidence. Failed: 0, Passed: $script:passed, Total: $script:passed"
