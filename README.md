# ClipConveyor

[![CI](https://github.com/Vasar007/ClipConveyor/actions/workflows/ci.yml/badge.svg)](https://github.com/Vasar007/ClipConveyor/actions/workflows/ci.yml)

ClipConveyor is a PowerShell prototype for game highlights.
The PC finds moments in recordings and sends short review copies to a bot.
Tap Post to keep a full-quality cut and queue a clip for a private channel.
Tap Drop to discard just the review copy.

Live selection requires a Claude Code login. The judge sends prepared
still images, numeric audio levels and game guidance to Claude Code.
It never sends raw audio or the full recording.

## Try it offline

Install PowerShell 7.4 or later and put FFmpeg and ffprobe on your PATH.
From the root of the checkout, run this command on Windows or Linux.

```powershell
pwsh -NoLogo -NoProfile -File ./Examples/Invoke-ClipDemo.ps1 -Split
```

The demo generates a recording. Sandbox mode simulates Telegram only.
A saved judge answer prevents model calls. The demo needs no account,
token or scheduler. The PC and the service use
separate temporary folders on the same machine.

Expect `Posted = 1` in the sandbox. Open `SharePath` and `TrimPath`
to watch the approved clip. The demo also makes sure that the dropped
copy is gone and the original has the same SHA-256 hash.
It leaves the files under `Root` for inspection.
After inspection, remove only that generated folder.
To try the PC alone, omit `-Split`.

If the table shortens long paths, use the [PowerShell example](Docs/Pipeline.md#try-the-two-roles)
to save the result of a new run in `$demo`. Enter `$demo.SharePath` and
`$demo.TrimPath` separately to see the full paths.

## Set up your own run

1. Read the [runner guide](Docs/Pipeline.md). Start with copies in a new
   work folder outside Git. Keep the demo separate from live data.
2. Copy the [example](Examples/ClipConveyor.example.json) to a private
   `ClipConveyor.local.json` outside Git. Replace the paths. The example
   needs a saved answer. The [judge guide](Docs/Judge.md) gives its format.
3. Choose `PCOnly` or `Split` in the [setup guide](Docs/Setup.md).
   For a split deployment, use one private file on each host.
4. For live review, [connect the bot](Docs/Pipeline.md#connect-telegram).
   Only the host that reads updates can discover chat IDs.
   If the IDs are unclear, stop before any send or schedule.
   Use the [Telegram guide](Docs/Telegram.md) before you start any schedule.
5. [Preview the run](Docs/Pipeline.md#preview-and-run) and test one copy.
   For the first live run, start with an empty allow list.
   Configure the process guard first.
   An enabled empty process list fails a live PC run.
   In split mode, run the service and then the PC after each tap or reply.
   At the next slot, run the poster twice and look for one post.
   Only after the trial, enable moves or schedules.

The [recordings guide](Docs/Recordings.md) covers protected originals,
quarantine and the archive. The [media guide](Docs/Media.md) covers
codecs, wide frames and output names.

## Run the tests

Install Git and the tools from [Try it offline](#try-it-offline).
Run the suite from the root of your clone. It uses synthetic data and
needs no credentials.

```powershell
pwsh -NoLogo -NoProfile -File ./Tools/Test-Project.ps1
```

The summary counts test files. A successful run reports `Failed: 0` and
exits with code 0. If a file fails or the runner finds no tests, it exits
with a nonzero code.

## Project layout

Each area keeps its code and tests under the same name.

```text
ClipConveyor/
├── *.ps1                       Commands for users
├── Sources/<Area>/             PowerShell code and defaults
├── Tests/<Area>/               Standalone tests
├── Docs/                       Feature guides
├── Examples/                   Offline demo and sample configuration
├── Tools/                      Test runner and Git checks
└── .claude/skills/clip-judge/  Skill for finding highlights
```

See [Contributing](CONTRIBUTING.md) for the Git hook and test rules.
Read the [security policy](SECURITY.md) before you share a report.
The [Apache License 2.0](LICENSE) applies to this project.
