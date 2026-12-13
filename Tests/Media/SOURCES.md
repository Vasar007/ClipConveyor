# Media test sources

The offline tests generate their input. The public clip is optional.
Keep all video and audio files out of Git.

## Generated recording

[New-Sample.ps1](New-Sample.ps1) uses FFmpeg test patterns, a sine wave and
seeded pink noise. The 60-second recording has two flashes, a game tone and
a short burst of microphone noise. It needs no external recording.

## Public clip

[The NASA animation page](https://svs.gsfc.nasa.gov/20140/) lists the view
from inside Lambert crater in *LRO Spacecraft Animations*.
Credit goes to NASA/Goddard Space Flight Center Conceptual Image Lab.

- [Download the original MP4](https://svs.gsfc.nasa.gov/vis/a020000/a020100/a020140/a010265_LRO_lambert_720p.mp4).
- The source file is `a010265_LRO_lambert_720p.mp4` (5,806,769 bytes).
- The SHA-256 digest of the original file is
  `20949962de890cf8d83b60a0716ff3086cc0efab30ad5f93c10984448a97f25a`.

The [NASA studio reuse policy](https://svs.gsfc.nasa.gov/help/) places
the visuals in the public domain unless the page states an exception.
The source page lists no such exception for this clip. The sample uses only
the first five seconds of video. It omits the silent audio track.
Follow [NASA media guidelines](https://www.nasa.gov/nasa-brand-center/images-and-media/).
Use the credit above and avoid any suggestion of endorsement.

Run [Get-PublicSample.ps1](Get-PublicSample.ps1) to fetch the clip.
The default cache is `.samples/Media` under the repository root.
Use `-CacheDirectory` with an absolute path for another location.
The script compares the original file with the digest before each cut.
If the digest differs, it stops and names the source file.
Use an empty cache folder for each new cut.
