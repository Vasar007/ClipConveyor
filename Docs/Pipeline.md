# Run ClipConveyor

- [Try the two roles](#try-the-two-roles)
- [Choose a layout](#choose-a-layout)
- [Test a Linux service offline](#test-a-linux-service-offline)
- [Prepare a private configuration](#prepare-a-private-configuration)
- [Preview and run](#preview-and-run)
- [Choose cuts by hand](#choose-cuts-by-hand)
- [Connect Telegram](#connect-telegram)
- [Read the report](#read-the-report)
- [Recover a run](#recover-a-run)

The PC owns the recordings. A share is a small video for review.
A trim is a full-quality cut that stays in the library.
Only an owner approval can put a clip in the posting queue.

```mermaid
flowchart TD
    File["New recording"] --> Folder{"Folder approved?"}
    Folder -->|No| Take["Wait for Take or skip the folder"]
    Folder -->|Yes| Import["Import and measure"]
    Import --> Length{"Long recording?"}
    Length -->|Yes| Process["Wait for Process or Skip"]
    Process -->|Process| Judge["Find candidates"]
    Length -->|No| Judge
    Judge -->|None| Keep["Keep the recording"]
    Judge -->|Candidates| Share["Make review copies"]
    Share --> Choice{"Owner decision"}
    Choice -->|Post| Cut["Cut a trim and queue the share"]
    Choice -->|Drop| Drop["Discard this share"]
    Cut --> Slot["Post in a scheduled slot"]
```

## Try the two roles

From the checkout root, use PowerShell 7.4 or later with FFmpeg and ffprobe.
Run the demo on one Windows or Linux computer.

```powershell
$demo = & ./Examples/Invoke-ClipDemo.ps1 -Split
$demo
```

The demo uses a generated recording, a saved judge answer and a local
simulation of Telegram. It creates two private configuration files.
You can inspect them at `$demo.ConfigPath` and `$demo.ServiceConfigPath`.
The demo never connects to a bot or a model.

1. The PC prepares two shares and sends both to the local review chat.
2. The demo selects Post for one and Drop for the other.
3. The service reads the decisions. The next PC pass cuts the approved
   clip and puts a copy in the service stock.
4. The demo advances the sandbox to a later slot. One clip posts.
   A second pass in the same slot adds no post.

Expect `Posted` to equal `1`. Play `$demo.SharePath` and `$demo.TrimPath`.
The dropped share must be absent. The original keeps its SHA-256 hash.
The demo leaves its temporary folder at `$demo.Root` so you can inspect it.
After inspection, remove only that folder. Omit `-Split` for a PC-only demo.

## Choose a layout

A poller reads button taps and replies. Each bot needs one poller.

| Setup.Preset | Setup.LocalTarget | Job |
| --- | --- | --- |
| `PCOnly` | `PC` | Run everything on the PC. Reviews and posts wait while it is off. |
| `Split` | `PC` | Import recordings, send reviews, apply decisions and supply approved clips. |
| `Split` | `Service` | Read updates, send reminders, store approved clips and post them. |

For a split installation, use a Windows PC and a Linux service host.
The service needs PowerShell and its own work folder. It needs no media
tools or model login. The sandbox can use `Telegram.ServiceWork` to simulate
the service on the same machine. Live split mode uses SSH from the PC.

## Test a Linux service offline

Use an isolated account or a temporary environment with no network access.
From the checkout root, start `pwsh -NoLogo -NoProfile`.
Keep the system temporary folder outside Git.
The run needs the two root commands and the Setup, Pipeline and Telegram
folders under `Sources`. It sets no schedule and needs no credentials.

```powershell
$ErrorActionPreference = 'Stop'
$root = [IO.Directory]::CreateTempSubdirectory('service-only-').FullName
$file = Join-Path $root 'Service.local.json'
$work = Join-Path $root 'State'
@{
    Setup = @{
        Preset = 'Split'
        LocalTarget = 'Service'
        Paths = @{ Work = $work }
        Tools = @{
            FFmpeg = 'missing-FFmpeg'
            FFprobe = 'missing-ffprobe'
            Claude = 'missing-judge'
            Ssh = 'missing-ssh'
        }
    }
    Telegram = @{ Mode = 'Sandbox' }
} | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath $file

$plan = & ./Setup-ClipConveyor.ps1 -ConfigPath $file
$run = @{ ConfigPath = $file; Role = 'Service' }
$dry = & ./Invoke-ClipConveyor.ps1 @run -DryRun
if ($plan.Status -ne 'Preview' -or $plan.RequiredTools.Count -or
    $dry.Status -ne 'DryRun' -or (Test-Path -LiteralPath $work)) {
    throw 'The preview must need no tools and write no work files.'
}

$pass = & ./Invoke-ClipConveyor.ps1 @run
$report = & ./Invoke-ClipConveyor.ps1 @run -Report
if ($pass.Status -ne 'Complete' -or $pass.Posted -or
    !$report.StageSeconds.ContainsKey('Service') -or
    (Test-Path -LiteralPath (Join-Path $work 'Media'))) {
    throw 'The isolated service failed its first pass.'
}
$pass
$root
```

Expect `Role = Service`, `Status = Complete` and zero posts.
The final line gives the new test folder. Inspect `State/Pipeline`
there. After the trial, remove only that generated folder.
For a demo with real media tools, use [the two roles](#try-the-two-roles).

## Prepare a private configuration

Use one private file per host. [Setup](Setup.md) merges each file with the
area defaults on each run. Keep all working data outside Git.
Use new work folders for live data, manual trials and the sandbox.

1. Copy the [example](../Examples/ClipConveyor.example.json) to
   `ClipConveyor.local.json` outside the checkout.
2. Replace the sample paths with absolute paths on the local host.
   Use copies and `Recordings.IntakeMode = Copy` for a trial.
3. Give `Pipeline.OfflineResult` the absolute path of a
   [saved answer](Judge.md). Its game and times must fit the input.
4. Keep `Telegram.Mode = Sandbox` for an offline trial.
   An empty `OfflineResult` starts the configured judge, even in the sandbox.
5. For unattended work, set the process list and resource limits in
   [Setup](Setup.md). The example disables the resource floors and toast.
6. Before moves, removal or retention, prepare the protection manifest
   in [Recordings](Recordings.md). A missing or invalid manifest blocks moves.

[Pipeline defaults](../Sources/Pipeline/Defaults.json) control these choices.

| Key under Pipeline | Default | Effect |
| --- | --- | --- |
| `Convert` | `true` | Make share copies. If false, use a file or folder to cut all valid candidates without reviews. |
| `MaxFilesPerRun` | `10` | Limit new intake, repair and detection work per run. |
| `DailyGameLimit` | `0` | Limit recordings per game per local day. Zero disables this limit. |
| `OfflineResult` | Empty | Use the model. A saved answer replaces model calls in the sandbox. |
| `ManualReview` | `false` | In a sandbox, let a local approval list select trims. |
| `ApprovedIds` | Empty array | In manual review, cut only these candidate IDs. |

[Media](Media.md) owns output names, the size limit and frame rules.
[Judge](Judge.md) owns spending caps, caption language and candidate limits.
[Telegram](Telegram.md) owns `LongSeconds`, the queue, stock and slots.

## Preview and run

In PowerShell, set `$file` to the absolute path of your private file.
Use the demo file for a safe preview.

```powershell
$file = $demo.ConfigPath
./Setup-ClipConveyor.ps1 -ConfigPath $file
./Invoke-ClipConveyor.ps1 -ConfigPath $file -Role PC -DryRun
```

The runner preview reads the local input scope and the last folder decisions.
It cannot see new taps. Its count covers the inputs in `Inputs`.
Inspect `Registered` for saved files and possible cleanup actions.
The preview writes no state, sends no messages and starts no judge or media tool.
An active job needs current decisions before a move.
Use `-File` with an absolute recorder path or `-Folder` with one recorder
subfolder name or its absolute path. A file selection also matches the
saved source path after a move.
These selectors limit PC work on recordings. In `PCOnly`, a normal pass
also handles updates and posting slots for the bot.

```powershell
./Invoke-ClipConveyor.ps1 -ConfigPath $file -Role PC -File $demo.OriginalPath -DryRun
./Invoke-ClipConveyor.ps1 -ConfigPath $file -Role PC -Folder Demo -DryRun
```

Before you omit `-DryRun`, review the intake mode and the removal switches.
By default, intake moves files. Retention and removal are on.
For the split demo, repeat the normal passes with these commands.

```powershell
./Invoke-ClipConveyor.ps1 -ConfigPath $demo.ServiceConfigPath -Role Service
./Invoke-ClipConveyor.ps1 -ConfigPath $file -Role PC
```

The PC reads the latest decisions before work. Take admits a folder.
An entry in `Recordings.Skip` blocks new intake and repair even after Take.
A long file waits for Process or Skip. The prompt uses the judge cap as
an estimate. The last response can take the cost over the cap.
An open question keeps its original length limit across retries.
Changing the limit cannot approve a pending recording.
The duration includes a delay before the first video frame.
The runner keeps the measured seconds without rounding.
The PC tests the guard before each recording and encode.
One notification marks the start of heavy work.
The media writer tests capacity again before an encode retry.
During preparation and before the model call, the judge also tests it.
If the guard asks for a pause there, the next free run resumes the work.

After Post, the PC makes the trim before it adds the share to the queue.
If stock is full, the PC keeps the file and retries in queue order.
New recordings can still proceed. A Drop removes only the generated share.
A raw decision concerns the original recording. An early decision closes
each open review as a Drop. Without a decision, the recording stays
unless [retention](Recordings.md) applies. The PC must close open reviews
on the service before a retention move.

## Choose cuts by hand

Use a fresh sandbox and a saved judge answer with at least one candidate.
Put a short copy in a recorder folder on the `Recordings.Allow` list.
The [example](../Examples/ClipConveyor.example.json) allows `Demo`.
Set `Pipeline.ManualReview` to `true` and start with an empty `ApprovedIds` array.
Run the PC once.
Inspect the shares and list their IDs in a private terminal.

```powershell
Import-Module ./Sources/Setup/Setup.psm1
Import-Module ./Sources/Recordings/Recordings.psm1
$config = Get-ClipConfiguration -ConfigPath $file
Get-ClipRecord -Config $config | ForEach-Object {
    $_.Candidates | Select-Object Id, SharePath, TrimPath
}
```

Copy the selected IDs into `Pipeline.ApprovedIds` and rerun the PC.
Manual review and cuts without conversion always copy new inputs.
Manual review sends no clip to the posting queue. For cuts without shares,
set `Convert` to `false` and use `-File` or `-Folder` on new inputs.

## Connect Telegram

Complete the offline trial first. These steps use a real account and channel.
Keep the bot token out of files, command history and transcripts.

1. [Create a bot with BotFather](https://core.telegram.org/bots/tutorial).
   Create a private channel. Give the bot permission to post as an administrator.
2. Start a private chat with the bot. Send a message to it.
   Create a new post in the channel yourself.
3. On the poller host, create a fresh private file. Set `Telegram.Mode` to
   `Live` and set `Setup.Paths.Work`. Choose the layout and local target above.
   Leave both IDs unset for this first step.
4. Before scheduling, stop any other poller and remove any webhook for
   this bot. Follow [Telegram setup](Telegram.md) for
   [update discovery](https://core.telegram.org/bots/api#getupdates).
5. In a private terminal, point `$file` at that file. Run the next commands
   once on the poller host. Enter the token only at the secure prompt.

```powershell
./Setup-ClipConveyor.ps1 -ConfigPath $file -StoreToken -Apply
Import-Module ./Sources/Setup/Setup.psm1
Import-Module ./Sources/Telegram/Telegram.psm1
$config = Get-ClipConfiguration -ConfigPath $file
Find-ClipTelegramChat -Config $config
```

Choose the owner and channel by hand. If either ID is unclear, stop.
Send no clip and install no schedule until you identify both destinations.
Put the positive owner ID in
`Telegram.OwnerId` and the negative channel ID in `Telegram.ChannelId`
on both hosts. Keep the signs. The private chat uses the owner ID.
For split mode, finish [SSH setup](Telegram.md) and set
`Telegram.SshTarget` on the PC. Use the same removal policy on both hosts.
Complete the PC paths and model setup. Clear `Pipeline.OfflineResult`.
Keep manual review off.

For the first live run, use a separate recorder folder on the PC.
Keep `Recordings.Allow`, `Recordings.Skip` and `Recordings.GameMap` empty.
Set `IntakeMode` to `Copy`. Turn off removal and retention for the trial.
Put one valid copy under the configured recorder root. For example, use
`Recorder/Arena/Arena 2026.01.02 - 00.41.04.01.DVR.mp4`.
List the actual games and heavy programs in `Setup.Guard.Processes`.
Alternatively, explicitly set `Setup.Guard.Enabled` to `false`.
An enabled guard with an empty list fails a live PC job with `Unavailable`.

On each host, set `$file` to that host's private file.
Preview [setup](Setup.md) first. Use `-StoreToken` with `-Apply` on a second
sender that still needs its token.

```powershell
./Setup-ClipConveyor.ps1 -ConfigPath $file
./Setup-ClipConveyor.ps1 -ConfigPath $file -Apply
```

Before you install a schedule, each pass needs a manual command.
Use the local file on each host. Run the service command only in `Split`.

```powershell
./Invoke-ClipConveyor.ps1 -ConfigPath $file -Role Service
./Invoke-ClipConveyor.ps1 -ConfigPath $file -Role PC
```

1. Run the PC command first. Tap Take for the test folder.
2. In `Split`, after every tap or reply, run the service and then the PC.
   In `PCOnly`, run the PC after every tap or reply.
3. If the bot asks about the length, tap Process. Repeat the passes.
4. If `Get-ClipRecord` shows `NothingFound`, use a copy of a different recording.
   After a review arrives, follow the [live trial](Telegram.md#first-live-trial)
   to test a reply and an approved Post. Inspect the trim and the queue.
5. At the next slot, run the service manually. In `PCOnly`, run the PC.
   Repeat the same command in the same slot.
   Make sure that only one post appears in the private channel.
6. Only after a successful trial, install the schedule on each host.

```powershell
./Setup-ClipConveyor.ps1 -ConfigPath $file -Schedule Install -Apply
```

## Read the report

```powershell
./Invoke-ClipConveyor.ps1 -ConfigPath $file -Role PC -Report |
    ConvertTo-Json -Depth 6
```

Each active run writes `Pipeline/last-run.json` under the work folder.
`Processed` counts detection attempts. A guard stop before the model
keeps the previous state and adds no attempt. `Pending` counts known recordings
that still need a decision or work, once per recording. This includes
interrupted intake, planned retention moves and missing stock transfers.
Each unknown folder adds one.
An optional raw decision alone adds nothing. Each file or folder run
reports its own count. The usage summary keeps the last full count.
A guard stop can leave more input outside the current scan.
During a pause, the count matches a recorder copy by path and size.
The next free pass reads the fingerprint.

Monthly `Pipeline/usage-yyyy-MM.jsonl` files hold one JSON object per step.
The report groups costs by day and recording. It also gives step times,
candidate counts, Post rates and the share of each clip length.
A Post rate is the fraction of Post taps among Post and Drop taps.
The log replaces game names and IDs with SHA-256 digests.
It excludes paths, captions, comments, transcripts and exception text.
If `IncompleteUsage` is positive, some failed calls lack cost or token data.
The totals include only known charges. A null value means unknown.
Keep the register private. It holds the actual files and decisions.

To find a game in a report, use its exact library name in a private terminal.

```powershell
$report = & ./Invoke-ClipConveyor.ps1 -ConfigPath $file -Role PC -Report
$name = [Text.Encoding]::UTF8.GetBytes('Arena')
$key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($name))
$report.Games[$key]
```

## Recover a run

| Result | Next step |
| --- | --- |
| `Busy` | Let the other run finish. A closed lock file is harmless. Never remove the lock during a run. |
| `Paused` | Read `Reason`. Wait for the game to close, free space or restore resources. Then repeat the job. |
| `Unavailable` | Fix the live process list or resource readings. The guard stops the run. A new job can retry after the fix. |
| `RecordingChanged` | Compare the library file with the registered source. Restore the original before you repeat the probe. |
| `OverBudget` | Inspect the [judge budget](Judge.md). The next day permits another attempt. Use `-File` for a deliberate earlier retry. |
| `Failed` | Read `Step`, `Reason` and `Alert` in the local report. The command exits with an error. |
| `ArchiveUnavailable` | Keep the source in place. Check the archive path and restore access. Other inputs can proceed during a known destination outage. |
| `IntakeUnverified` | Inspect the folder approval and both transfer paths. Preserve changed files. If both copies are missing, restore the original from a backup. |
| `RecordingUnavailable` | Restore access to the recording. Keep the state until you can locate the file. |
| `OutputUnverified` | Restore the approved outputs. The PC must prove both files before a move. |
| `DecisionUnavailable` | Preserve both registers. Restore the matching service decisions and sync again. A conflict stops the batch. |
| `UsageUnavailable` | Inspect the permissions, available space and last line of the usage log. Preserve the file before any repair. |
| `RecycleUnverified` | Inspect the original, quarantine and Recycle Bin. The PC holds this recording for review. Do not retry removal. |

Before a saved move can continue, both sides must agree on each clip
and on the raw decision. For retention, the service must also report expiry.
Keep the source and any copy in place. Use `-File` for other recordings
while you compare the PC and service state with your backups.
If an older pending question lacks the saved length limit, answer it
or restore the earlier limit before the next PC run.

If a model call stopped in `Judging`, inspect its budget entry first.
A file run can retry that recording. The runner keeps known charges
even for a rejected response. An offline retry never starts a model.

If a service run fails, check the channel before you retry a post.
If the usage log fails, the report can miss a sent post.
If a send has no receipt, inspect the chat or channel first.
A tap during recovery still counts. Tap Post only to approve publication.
Use [Telegram recovery](Telegram.md#recover-a-send) on the sending host.
Do not reset the bot state to force a retry. If the alert itself failed,
the report shows `Alert = Failed`.

After a manual restore, follow [Recordings](Recordings.md) to register
the new location. A restore hold blocks old decisions and automatic moves.
If expiry stopped before the local save, run the PC again.
Only the same set of closed candidates permits a retention move.

For an interrupted output, rerun with the same work folder.
The PC saves the planned path and digest before the media writer publishes
the file. It leaves occupied names alone. Keep any disputed temporary file
for inspection. A Drop isolates its share and compares the digest again.
If the approved share or trim changed, restore it from a trusted copy.
Do not remove the register, change a digest or delete a source file to
make the run pass.

## See also

- [Setup and schedules](Setup.md)
- [Recording safety](Recordings.md)
- [Project tests](../README.md#run-the-tests)
