# ClipConveyor - Judge

The judge proposes moments from a recording. Only a valid answer can
reach review. The module never cuts a clip or changes the recording.

- [Run the judge](#run-the-judge)
- [Understand the evidence](#understand-the-evidence)
- [Read an offline answer](#read-an-offline-answer)
- [Set limits](#set-limits)
- [Score private copies](#score-private-copies)
- [Run the tests](#run-the-tests)

## Run the judge

Use PowerShell 7.4 or later. A live run needs FFmpeg with libx264,
FFprobe and a current Claude Code CLI with the normal login.
Use trusted programs in `Setup.Tools.FFmpeg`, `FFprobe` and `Claude`.
On Windows, point to the executable if a program name selects a batch file.
Use absolute local paths for `Setup.Paths.Work` and `Setup.Paths.Taste`.
Keep both folders private and outside Git.

The examples use the repository root in `$repo` and the merged
configuration dictionary in `$config`. The pipeline approves a game
and any long recording before the judge runs. For a test, use a copy.
Pass its fingerprint, absolute path and duration in seconds.

```powershell
Import-Module (Join-Path $repo 'Sources/Judge/Judge.psm1')
$raw = @{
    Id = $fingerprint
    Game = 'Demo'
    Path = $copyPath
    Duration = $seconds
}
$answer = Invoke-ClipJudge -Raw $raw -Config $config
```

To pause between steps, pass a trusted script block with `-Guard`.
FFprobe reads the recording metadata first. The judge calls the block
with no arguments before each FFmpeg process and before the final
budget lookup for the model. Return only the Boolean `$true` to continue.
Any other result raises `OperationCanceledException`. This includes
no output and an explicit `-Guard $null`.

The judge propagates errors from the guard. A refusal starts no model
and reserves no money. It leaves a running program alone.
Omit the parameter to run without the guard.
Do not put the script block in JSON.

A live call sends images and text to Claude. The images can contain
private screen text. Use only material that you can share.

```mermaid
flowchart TD
    A["Approved recording"] --> B{"Budget left?"}
    B -->|No| C[OverBudget]
    B -->|Yes| D["Prepare samples and reserve the call limit"]
    D --> E{"Judge result"}
    E -->|Limit reached| C
    E -->|Invalid or failed| F["Throw and keep the recording"]
    E -->|Valid and empty| G[NothingFound]
    E -->|Valid proposals| H[Ready]
```

| Outcome | Pipeline action |
| --- | --- |
| `Ready` | Review the candidates. |
| `NothingFound` | Keep the recording with no candidates. |
| `OverBudget` | Keep the recording and send one notice. |
| Exception | Report the failure and make no cut. |

The result includes `Candidates`, `CostUsd`, `InputTokens`,
`OutputTokens` and `OverTokenBudget`. The pipeline owns the state,
usage events and notices.
If the video exceeds the approved duration, the judge stops before
encoding or sending images. Refresh the recording and its approval.
If the video is shorter, the judge uses the video duration.
Times start at the beginning of the recording. The end includes
any delay before the first video frame. Without a stream duration,
the judge uses the format duration or a shorter Matroska video end.

## Understand the evidence

On Take, call `Initialize-ClipTaste -Game $raw.Game -Config $config`.
The command creates `<game>.md` in the taste folder.
It returns `Created` and `Path` and preserves an existing file.
Write game preferences in the guidance section. Leave the learned
section empty. The general instructions apply without a file.

FFmpeg makes a silent proxy and pads the image to keep its shape.
The overview samples a frame every three seconds. The interval grows
for long files to keep the overview within `Evidence.MaxOverviewSheets`.
Each zoom sheet holds a grid of four by four frames of 640 by 360 pixels.
The judge sees the final 40 seconds and up to three earlier microphone
peaks. The last window contributes no score to the earlier peaks.
A recording of 40 seconds or less gets one zoom sheet.

`Evidence.GameTrack` and `Evidence.MicTrack` select audio streams
by position, starting at zero. The defaults are 0 and 1.
Each second gets a separate root mean square level for each stream.
A missing stream leaves its column empty.

The runner sends one message with JPEG sheets, timing, numeric levels,
game guidance and selection rules. It sends no audio, transcript,
proxy, library path or recording ID. The runner reads the
[skill](../.claude/skills/clip-judge/SKILL.md) as the system prompt.
It starts the CLI in an empty folder with built-in tools and MCP
servers disabled. The CLI flags enforce these limits. The skill header
prevents direct invocation. The runner excludes local instructions.
Managed policies can still apply. The CLI must support `--restricted`
and `--permission-prompts none`. A tool failure stops the run.
The runner never retries with broader permissions.

The judge marks its own temporary folders under `Work/Judge`.
If a locked file prevents cleanup, the judge warns and keeps the result.
The next run retries cleanup under the ledger lock.

## Read an offline answer

Use the same validator on a saved answer. This call needs only
`Id`, `Game` and `Duration` from `$raw`. It makes no model call,
reads no media and reports zero usage.

```powershell
$answer = ConvertFrom-ClipJudgeResult -Raw $raw -Config $config -Json $json
```

Use these exact field names. Times are seconds from the recording start.
An empty `Candidates` array is valid.

```json
{
  "Candidates": [
    {
      "Start": 0,
      "End": 25,
      "Score": 0.8,
      "Reason": "A late comeback",
      "Game": "Demo",
      "Caption": "The last point",
      "Tags": ["comeback"]
    }
  ]
}
```

The score ranges from zero to one. Use numbers that fit a decimal
without rounding. The game must match exactly. Leave hashtags, links
and mentions out of the caption.
Tags contain letters, decimal digits and underscores, with at least
one letter. Omit the hash sign. The entire answer fails on a bad
field, a repeated interval or a cut outside the recording.
The judge adds a short ID from the fingerprint and times.
It sets `Decision` to `Pending` and leaves `Actor`, `SharePath`
and `TrimPath` empty.

## Set limits

Override [Judge defaults](../Sources/Judge/Defaults.json) under
`Judge` in the private configuration. The values below are starting
points. Measure the actual cost and turn count before raising them.

| Key | Default | Effect |
| --- | --- | --- |
| `Model` | `sonnet` | Use the default CLI effort. |
| `CaptionLanguage` | Russian | Choose the caption language. |
| `TargetCandidates`, `MaxCandidates` | 3, 7 | Aim for three. Reject more than seven. |
| `PreferredMinSeconds`, `PreferredMaxSeconds` | 20, 60 | Prefer short clips. |
| `MinSeconds`, `MaxSeconds` | 5, 120 | Reject lengths outside these bounds. |
| `MaxBudgetUsd`, `DailyBudgetUsd` | 2, 24 | Use the smaller of the call limit and the daily remainder. |
| `MaxTurns` | 4 | Stop at the turn limit. |
| `TokenBudget` | 40000 | Flag total tokens above this value. |
| `ToolTimeoutSeconds` | 600 | Limit waits for a child program. |

The [CLI budget](https://code.claude.com/docs/en/cli-reference)
uses an estimate. A response can take the cost past the limit.
Leave room for that response. A capped call can report zero tokens
and a positive cost. Input counts include reported cache usage.

At or above the price limit, the judge returns `OverBudget` without clips.
The ledger under `Work/Judge/usage` uses UTC days and one file per call.
A lock keeps concurrent calls from spending the same allowance.
The judge reserves the limit before launch. It records the actual
estimate even for an invalid answer. If usage is unknown, the
reservation stays in force. Do not remove it to retry the same day.
Set either spending limit to zero to hold new calls.
If a paid call fails with known usage, read `CostUsd`, `InputTokens`
and `OutputTokens` from `$_.Exception.Data` in the catch block.
Keep zero counts. Missing keys mean that the usage is unknown.

## Score private copies

Keep the scorer, manifest, mapping, copies and predictions outside
Git. First make sure that every reference file matches the manifest.
If a file is missing or changed, stop before any model call.

Use the same neutral keys in the private mapping and in `$copies`.
Each value in `$copies` is a raw dictionary for an approved copy.
Keep the reference intervals out of the model input. Use the same
work folder for all calls so the daily limit applies.

```powershell
$predictions = @{}
foreach ($key in $copies.Keys) {
    $result = Invoke-ClipJudge -Raw $copies[$key] -Config $config
    if ($result.Status -notin 'Ready', 'NothingFound') {
        throw 'Stop the batch. A result is incomplete.'
    }
    $predictions[$key] = @(foreach ($clip in $result.Candidates) {
        @{ start = $clip.Start; end = $clip.End }
    })
}
ConvertTo-Json -InputObject $predictions -Depth 5 |
    Out-File -LiteralPath $predictionPath -Encoding utf8NoBOM -NoClobber
```

Point `$scorer` at the fixed `score.py`. Supply the private reference
file, mapping and folder of blind samples. Use the same mapping for
each comparison. Keep the thresholds unchanged. Compare recall before
a detector change goes live.

```powershell
python3 -B $scorer --gold $gold --mapping $mapping --blind $blind `
    --predictions $predictionPath
if ($LASTEXITCODE) { throw 'Scoring failed.' }
```

## Run the tests

Run each [test](../Tests/Judge) in a fresh PowerShell process.
The media tests need FFmpeg with libx264 and FFprobe.
Tests generate their own inputs and use a local CLI double.
They require no login, model calls or downloaded media.

```powershell
$tests = Join-Path $repo 'Tests/Judge'
foreach ($file in Get-ChildItem -LiteralPath $tests -Filter '*.Tests.ps1') {
    pwsh -NoLogo -NoProfile -File $file.FullName
    if ($LASTEXITCODE) { throw "Failed test $($file.Name)" }
}
```
