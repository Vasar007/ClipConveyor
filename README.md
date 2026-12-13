# ClipConveyor

ClipConveyor is a PowerShell prototype for game highlights. The goal is to
find moments in a recording, prepare clips for review and schedule only
approved clips for a private Telegram channel.

You can run the repository tests and scan Git history for media files.
The full workflow from recording to publication is still in development.

## Run the tests

On Windows or Linux, install Git and PowerShell 7.4 or later (`pwsh`).
For media tests, install FFmpeg with `ffprobe`. Make sure that the commands
are on your `PATH`.

From the root of your clone, run the test suite. You need no recordings or
credentials.

```powershell
pwsh -NoProfile -File ./Tools/Test-Project.ps1
```

The summary counts test files. A successful run reports `Failed: 0` and
exits with code 0. If a file fails or the runner finds no tests, it exits
with a nonzero code.

## Project layout

The project reserves these paths as features take shape. Each area keeps
its code and tests under the same name.

```text
ClipConveyor/
├── *.ps1                       Commands for users
├── Sources/<Area>/             PowerShell code
├── Tests/<Area>/               Standalone tests
├── Docs/                       Feature guides
├── Tools/                      Test runner and Git checks
└── .claude/skills/clip-judge/  Skill for finding highlights
```

See [Contributing](CONTRIBUTING.md) for the Git hook and test rules.
Read the [security policy](SECURITY.md) before you share a report.
The [Apache License 2.0](LICENSE) applies to this project.
