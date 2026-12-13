# Media

- [Review and cut](#review-and-cut)
- [Try a generated recording](#try-a-generated-recording)
- [Configuration](#configuration)
- [Recovery and failures](#recovery-and-failures)
- [Test sources](#test-sources)

## Review and cut

The [Media module](../Sources/Media/Media.psm1) reads local MP4 recordings.
It makes both outputs from the original recording. A share is a small
review video. A trim is a cut that keeps the original video and audio packets.

```mermaid
flowchart TD
    A["Recording"] --> B["New-ClipShare"]
    B --> C{"Review"}
    C -->|Post| D["New-ClipTrim"]
    A -->|Source| D
    C -->|Drop| E["No trim"]
    D --> F["Keep the cut"]
```

1. Call `Get-ClipMediaInfo -Path $path -Config $config` to read the recording.
   It returns `Duration` in seconds, `Width`, `Height`, `VideoCodec` and the
   `AudioTracks` count.
   The duration runs from the recording start to the video end.
   If audio begins first, the duration includes that lead.
   If the video track lacks a duration, Media uses the container duration.
2. Call `New-ClipShare` before review. It gives each audio track equal
   weight in one AAC mix. This reduces the risk of clipping. A quiet
   microphone still takes its share of the mix. Media encodes a single
   track as AAC without mixing. Video without audio gets no new track.
   The MP4 index precedes the video data.
3. After Post, call `New-ClipTrim`. For a manual cut, call it directly.
   The caller controls approval and removes a dropped share.
   Media keeps the source and all previous outputs.

## Try a generated recording

Use PowerShell 7.4 or later and FFmpeg with ffprobe, libx264 and AAC.
The Linux tests passed with FFmpeg 8.0.1. The decode test needs
`-fps_mode:v passthrough` and `-enc_time_base:v demux`.
For HEVC software encoding, include libx265. Run from the repository root.
This example creates files in a new temporary directory and prints its path.

```powershell
Import-Module ./Sources/Media/Media.psm1
$work = [IO.Directory]::CreateTempSubdirectory().FullName
$work
$config = @{
    Setup = @{
        Paths = @{ Work = $work }
        Tools = @{ FFmpeg = 'ffmpeg'; FFprobe = 'ffprobe' }
    }
    Media = Get-Content -Raw ./Sources/Media/Defaults.json | ConvertFrom-Json -AsHashtable
}
$raw = @{
    Path = Join-Path $work 'sample.mp4'
    Game = 'Example'
    SavedAt = [DateTimeOffset]::Now.ToString('o')
}
& ./Tests/Media/New-Sample.ps1 -OutputPath $raw.Path
$clip = @{ Start = 19.25; End = 24 }
$share = New-ClipShare -Raw $raw -Candidate $clip -Config $config
$trim = New-ClipTrim -Raw $raw -Candidate $clip -Config $config
$share, $trim
```

Both commands return one hashtable with `Path`, `Duration` in seconds and
`Size` in bytes. Use absolute paths and numeric times from the start of
the recording. Use the game and save time from the recording register.
Keep `SavedAt` as an ISO timestamp with its original offset or as a
`DateTimeOffset`. For names with `{time}`, Media rejects a `DateTime`.
`ConvertFrom-Json` can turn an ISO string into that type.

Both writers accept a trusted `-Guard` script block in code. The writer
calls it without arguments before each cut or encode, including each retry.
Set `$ErrorActionPreference = 'Stop'` inside the guard to stop on errors.
Return only Boolean `$true` to allow a write. Any other result or no result
raises `System.OperationCanceledException`. A thrown guard error propagates.
After a refusal, the writer skips publication and the `BeforePublish`
callback. An explicit `-Guard $null` refuses the write.
Omit `-Guard` to run without this restriction.

## Configuration

Setup loads the [defaults](../Sources/Media/Defaults.json) under `Media`.
Set `Setup.Tools.FFmpeg` and `Setup.Tools.FFprobe` to executable names or
absolute paths. Put private overrides outside the repository.

| Key | Effect |
| --- | --- |
| `Codec` | Choose `h264` or `hevc`. HEVC shares use the `hvc1` tag. |
| `Encoder` | Use `Software` for the CPU or `NVENC` for a compatible NVIDIA GPU. |
| `MaxBytes` | Each share must be smaller than this limit. The default is 48,000,000 bytes. The maximum setting is 50,000,000 bytes. |
| `VideoBitrate`, `AudioBitrate` | The default rates are 5,000,000 and 128,000 bits per second. |
| `EncodeAttempts` | Limit the number of attempts. Each size retry lowers the video rate. |
| `Threads`, `TimeoutSeconds` | Set the thread count for video processing and the time limit for each tool call. |
| `AspectLimit` | Set the width to height ratio above which the wide frame rule applies. The minimum is 16:9. |
| `WideFrame`, `GameRules` | Choose the default rule and overrides by game. |
| `ShareName`, `TrimName` | Use `{time}` for the save time and `{name}` for the source name without its extension. |
| `DurationTolerance` | Allow 0.12 seconds by default for rounding at frame boundaries. |
| `KeyframeTolerance`, `TrimEndTolerance` | Allow up to 0.5 seconds of earlier video and 0.25 seconds by default for reordered frames at the end. |

The share rate uses the smaller of the video rate and the available
bits per second. Media divides the size limit in bits by the clip duration
and subtracts the audio rate. The encoder retries an oversized share.
If no attempt fits, the command fails.

A 16:9 or narrower picture keeps its dimensions. Wider pictures use
the game rule or the default. `Scale` keeps the full picture at the chosen
even width, 2560 by default. `Crop` keeps the center at the ratio limit.
This example overrides the rules for two games.

```json
{
  "Media": {
    "GameRules": {
      "Example": { "Action": "Crop" },
      "Another": { "Action": "Scale", "Width": 1920 }
    }
  }
}
```

## Recovery and failures

Shares go to `Media` under `Setup.Paths.Work`. Trims go beside the library
copy of the recording. A collision adds `_1`, `_2` and so on before
the extension. It never advances the minute.

1. Hold the target lock. Call `Get-ClipOutputPath` with `-Raw`, `-Candidate`,
   `-Config` and `-Kind Share` or `-Kind Trim`. Pass other pending names in
   `-ReservedPaths`. The command returns `Path` without creating a file.
2. Save the path before the write. Pass it to the writer as `-OutputPath`.
   A unique staging name in the same directory also works.
   To save a digest before the move, pass a trusted `-BeforePublish`
   script block. Each writer calls it once after the temporary output
   passes the decode and format tests. It receives the absolute temporary
   path as its only argument. Read the file without changing it.
   Set `$ErrorActionPreference = 'Stop'` inside the script block.
   Save the digest and the intended destination. To abort, throw an error.
   Media ignores the return value and never replaces an existing file.
   A power loss can leave a `.clip-<guid>.partial` file in that directory.
   Never use a partial file as a completed clip.
3. On restart, compare the saved digest and call `Test-ClipOutput` with
   `-Path`, `-ExpectedDuration`, `-Config` and the same `-Kind`.
   Use `End - Start` for the expected duration.
   The result is a Boolean. If the digest is missing or differs, reject the file.
   A duration match alone cannot identify the clip.

A keyframe is a picture that starts a decoding sequence.
Media compares the first copied packet with the source keyframe.
If no preceding keyframe fits the limit, choose another clip start.
If a writer fails, it throws an error and leaves existing files intact.

## Test sources

The [sample guide](../Tests/Media/SOURCES.md) describes the generated
signals and the optional public clip. The tests need no network or GPU.
Run each `Tests/Media/*.Tests.ps1` file with `pwsh -NoLogo -NoProfile -File`.
