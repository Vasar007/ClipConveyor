# ClipConveyor setup

Start with a private configuration and copies of recordings.
Setup previews changes by default. It runs only on the current computer.

- [Choose the hosts](#choose-the-hosts)
- [Prepare the PC](#prepare-the-pc)
- [Preview and apply](#preview-and-apply)
- [Prepare the service](#prepare-the-service)
- [Set limits for heavy work](#set-limits-for-heavy-work)
- [Connect Telegram later](#connect-telegram-later)
- [Install or remove a schedule](#install-or-remove-a-schedule)
- [Edit a stage map](#edit-a-stage-map)
- [Troubleshooting](#troubleshooting)

## Choose the hosts

The poller reads button taps and other updates. Only one host can poll.
In both layouts the PC reads recordings, sends reviews and cuts approved clips.

```mermaid
flowchart TD
    Start["PC prepares reviews"] --> Choice{"Setup.Preset"}
    Choice -->|PCOnly| PC["PC polls and posts"]
    Choice -->|Split| Service["Linux service polls and posts"]
    Service -->|Decisions| Run["PC resumes on its next run"]
    PC -->|Decisions| Run
```

| Preset | Local target | Work on this host |
| --- | --- | --- |
| `PCOnly` | `PC` | Process files, poll and post in one run. |
| `Split` | `PC` | Process files and exchange decisions and approved clips with the service. |
| `Split` | `Service` | Poll, keep the queue and send posts while the PC is off. |

Use PowerShell 7.4 or later on both hosts.
Run the examples from the root of a trusted copy of the project.
The scheduled commands use absolute paths and start without a profile.
You can prepare a manual trial on either system. Scheduled PC jobs require
Windows. Scheduled service jobs require Linux and the complete runner.

## Prepare the PC

1. Install FFmpeg and FFprobe on the Windows PC.
2. Create an empty recorder folder for a trial with disposable copies.
3. Save the private file outside Git. Restrict its permissions to your account.
4. Start with `Telegram.Mode` set to `Sandbox`. The sandbox needs no token.
5. For a test without a model, set `Pipeline.OfflineResult` to an existing
   answer file. Use its absolute path.

This partial example covers only `Setup`. Replace the paths and the example
process names. Keep the other areas in the same private file.
Use the [runner instructions](../README.md) for a complete trial.

```json
{
  "Setup": {
    "Preset": "PCOnly",
    "LocalTarget": "PC",
    "Paths": {
      "Work": "C:/ClipLab/Work",
      "Recorder": "C:/ClipLab/Inbox",
      "Library": "C:/ClipLab/Library",
      "Quarantine": "C:/ClipLab/Quarantine",
      "Taste": "C:/ClipLab/Taste",
      "GoldManifest": "C:/ClipLab/protected.json"
    },
    "Guard": {
      "Processes": ["C:/Games/Example/Game.exe", "BuildTool.exe"],
      "MaxCpuPercent": 85,
      "MinFreeMemoryMB": 2048,
      "MinFreeDiskGB": 100
    },
    "Notification": { "Enabled": true },
    "Schedule": { "PCMinutes": 120 }
  }
}
```

The loader reads each area from `Sources/<area>/Defaults.json` on every run.
It merges objects by key and ignores case. Arrays replace whole arrays.
Duplicate keys fail. Keep secrets out of JSON, paths and command arguments.

Use separate absolute paths without links or junctions.
Keep the library and each transfer endpoint in separate folder trees.
Never use a planned folder or its parent as the manifest or export file.
Keep work, taste files and media outside every Git repository.
`GoldManifest` names a private file that identifies protected recordings.
Setup never creates it. A missing or invalid manifest blocks moves.
Prepare it before you enable moves, removal or retention.
The recorder can start empty. For the first save, use a game folder
directly under `Recorder`. With the example path and default file pattern,
this fictional recording has a valid name.

```text
C:/ClipLab/Inbox/Arena/Arena 2041.01.01 - 01.40.05.01.DVR.mp4
```

The `saved` group of `Recordings.NamePattern` must match
`Recordings.SaveTimeFormat`. Its default is `yyyy.MM.dd - HH.mm.ss`.
Setup inspects file names only. A file directly in the inbox cannot
satisfy the test. A folder in `Recordings.Skip` cannot satisfy it either.
Keep `Recordings.Allow` empty until the first Take decision.
`Archive` is optional. Leave it empty to use quarantine for retention.
If an archive is offline, the mover leaves the recording in place.

## Preview and apply

Set `$file` to the absolute path of the private file on the current host.

```powershell
$file = 'C:/ClipLab/ClipConveyor.local.json'
./Setup-ClipConveyor.ps1 -ConfigPath $file -DryRun
./Setup-ClipConveyor.ps1 -ConfigPath $file -CheckTools
```

The first command reads the configuration and reports the plan.
It starts no tools, reads no token and changes no jobs.
The second command runs the required local tool probes.
It makes no model request. Inspect `RequiredTools` and `ScheduleRequirements`.

- Set `Setup.Tools.FFmpeg` and `FFprobe` to executable names or absolute paths.
  The probe reads the encoder list. It cannot prove that a GPU works.
- For a model run, install the native Claude Code executable and sign in
  under the job account. Setup uses [`claude auth status`](https://code.claude.com/docs/en/cli-reference).
  Set `Setup.Tools.Claude` to select the executable.
- For live split operation, the PC also needs `Setup.Tools.Ssh`.
  The forced command sends data over SSH. It needs no separate SCP transfer.
- `Setup.ToolTimeoutSeconds` limits each probe. The default is 30 seconds.

After you review the preview, apply the local configuration.

```powershell
./Setup-ClipConveyor.ps1 -ConfigPath $file -Apply
```

Setup probes the tools again. It creates the work folder and, on the PC,
the library, quarantine and taste folders. It never creates the recorder
or archive root. A checkout needs [Git 2.31 or later](https://git-scm.com/docs/git-rev-parse/2.31.0)
and the project pre-commit hook.
Setup sets local `core.hooksPath` to `.githooks`.
A later change to the global configuration leaves the local choice in place.
It stops for a custom hook path or existing hooks in the default folder.
Keep those hooks. Use a fresh clone for setup or a separate code copy
without Git metadata.
Without `-Schedule`, the current schedule stays in place.

## Prepare the service

Use the same code revision on both machines. On the Linux host, install
[PowerShell](https://learn.microsoft.com/en-us/powershell/scripting/install/install-ubuntu).
Use a regular account with its own writable work folder.
The service needs no FFmpeg, FFprobe, Claude Code or desktop.
Set `Setup.Preset` to `Split` on the PC too.
Use a local Linux file system and C library with `statx` and `renameat2`
support for the token store.

```json
{
  "Setup": {
    "Preset": "Split",
    "LocalTarget": "Service",
    "Paths": { "Work": "/srv/clip-data" },
    "Schedule": { "ServiceMinutes": 1 }
  }
}
```

In a PowerShell session on the service, select its private file.

```powershell
$file = '/srv/private/ClipConveyor.local.json'
./Setup-ClipConveyor.ps1 -ConfigPath $file -DryRun
./Setup-ClipConveyor.ps1 -ConfigPath $file -Apply
```

In the sandbox, both sides need access to the same test state.
Use one work root or set `Telegram.ServiceWork` to the shared test folder.
Two independent sandbox folders do not exchange decisions.

## Set limits for heavy work

The PC asks the guard before each recording and each encode.
The guard reads process names and executable paths. It reads no game data.
For a common executable name, give its full path.

| Key under `Setup.Guard` | Default | Effect |
| --- | --- | --- |
| `Enabled` | `true` | Pause for a listed process. |
| `Processes` | `[]` | Match an exact name or path. The `.exe` suffix is optional. |
| `MaxCpuPercent` | `0` | Pause above this CPU load. |
| `MinFreeMemoryMB` | `0` | Pause below this amount of free memory in units of 1,024 KiB. |
| `MinFreeDiskGB` | `100` | Pause below this limit on the work or library volume. One GB is one billion bytes. |

Set the limits from measurements on your PC. The example values are illustrative.
A zero disables one limit. Disabling the process guard leaves resource limits active.
Before any live PC run, list the game and build processes or explicitly
set `Setup.Guard.Enabled` to false. This applies to manual runs too.
It does not affect the first token prompt.

A matching process or a resource limit pauses heavy work.
If a required reading fails, the guard returns `Unavailable`.
An enabled guard with an empty list on a live PC gives the same result.
The runner reports `Failed` and skips heavy work. Fix the list or probe
before the next run. The split posting service can continue.
For a small disposable trial, set `MinFreeDiskGB` to zero in the trial file.

The PC requests a Windows toast once at the start of heavy work.
Set `Setup.Notification.Enabled` to false for tests.
A host without a desktop skips the toast.

## Connect Telegram later

Use the sandbox until the trial works. For discovery, install the revision
that includes the Telegram module. For live operation, use a separate
private configuration and a fresh work folder. Keep test state separate.

1. Create a [Telegram bot](https://core.telegram.org/bots) with BotFather.
   Add it as an administrator of the private channel. Allow it to post.
2. Stop all pollers for this bot. Make sure that it has no webhook.
3. Use the polling host. For `PCOnly`, this is the PC.
   For `Split`, this is the Linux service.
4. Sign in as the job account. Set `$file` to its new private file.
   Set `Setup.Paths.Work`, `Setup.Preset`, `Setup.LocalTarget` and `Telegram.Mode`.
   Use `Live` for the mode. Leave both IDs unset.
5. Enter the bot token at the secure prompt.

```powershell
./Setup-ClipConveyor.ps1 -ConfigPath $file -StoreToken -Apply
```

Before ID discovery this command prepares only the work folder and the token.
It needs no media tools. It changes no Git hooks or schedules.
Send the bot a direct message. Publish a new post in the private channel.
On the poller, list the IDs from the first page of pending updates.

```powershell
Import-Module ./Sources/Setup/Setup.psm1
Import-Module ./Sources/Telegram/Telegram.psm1
$config = Get-ClipConfiguration -ConfigPath $file
Find-ClipTelegramChat -Config $config
```

Identify your own chat and the intended private channel.
On each sender, set `Telegram.OwnerId` to the positive owner ID.
Set `Telegram.ChannelId` to the negative channel ID. Use JSON numbers.
Complete the PC paths and clear `Pipeline.OfflineResult`.
For `Split`, prepare the SSH connection below. Set the PC mode to `Live`
and repeat the secure prompt there. For `PCOnly`, skip SSH.
Run normal setup with `-Apply` on each host before scheduling.

On Windows the token belongs to the current account in
[Credential Manager](https://learn.microsoft.com/en-us/windows/win32/api/wincred/nf-wincred-credwritew).
The work path selects the entry. On Linux the token lives in
`Work/Setup/telegram.token`. The account must own the directory (0700)
and the regular file (0600). Keep this folder off shared drives.
After rotation or a change of work root, repeat the secure prompt.
`Get-ClipBotToken -Config $config` returns a `SecureString`.
The caller must dispose of it. Never print it.

### Restrict the SSH key

For `Split`, create a dedicated key on the PC. Keep the private key there.
Use a local SSH alias in `Telegram.SshTarget`. Select the key for that alias.
Make sure that the job account recognizes the server host key.
Allow no interactive prompts. On the service, put the public key in
`authorized_keys`. Use a [forced command](https://man.openbsd.org/sshd.8#AUTHORIZED_KEYS_FILE_FORMAT)
to limit this key to the receiver.

Replace the executable, receiver, private file and public key with your values.
Keep the entry on one line. The receiver accepts data on standard input.

```text
restrict,command="/usr/bin/pwsh -NoLogo -NoProfile -NonInteractive -File /srv/clip/Sources/Telegram/Receive-ClipTelegram.ps1 -ConfigPath /srv/private/ClipConveyor.local.json" ssh-ed25519 <public-key>
```

### Test a real tap

After the bot is ready, use one disposable recording.
A Post tap approves publication to the configured private channel.
Make sure that this is the intended channel before the test.

Before you install a schedule, run each role manually.
Use the private file on each host. Follow this order throughout the trial.

| Preset | After each tap or reply | At the posting slot |
| --- | --- | --- |
| `Split` | Run `Service` on Linux, then `PC` on Windows. | With the PC off, run `Service` on Linux. |
| `PCOnly` | Run `PC` after each action. | Run `PC` again. |

1. Keep `Recordings.Allow` empty at first. Run the PC role.
2. For the new folder, tap Take. Run the roles in the table.
3. If the bot asks about a long recording, tap Process and repeat the cycle.
4. Review the clip in Telegram Desktop. Tap Post once and repeat the cycle.
5. Make sure that the trim exists and the queue holds one clip.
6. In `Split`, wait for the service to receive the clip before you turn off the PC.
7. At the slot, run the role in the last column.
8. Make sure that the channel contains one post. Play the clip in Telegram Desktop.

## Install or remove a schedule

Before scheduling the PC, list the processes or explicitly disable the process guard.
Set both CPU and memory limits in the private file.
If you intend to disable either limit, write zero explicitly.

```powershell
./Setup-ClipConveyor.ps1 -ConfigPath $file -Schedule Install
./Setup-ClipConveyor.ps1 -ConfigPath $file -Schedule Install -Apply
```

Windows Task Scheduler runs the PC job in the logged-on session.
It starts a hidden console, catches up after a missed start and ignores overlap.
Linux uses a systemd user timer. For operation after logout, ask the administrator
to enable [linger](https://man7.org/linux/man-pages/man1/loginctl.1.html) for the service account.
Each job calls `Invoke-ClipConveyor.ps1` with the private path and its local role.

The PC interval defaults to 120 minutes and the service interval to one minute.
Use whole minutes from 1 to 44,640. After an interval change, repeat installation.
For Windows jobs, avoid quotes and variable references in paths.
If an upgrade changes the PowerShell path, repeat installation.
The job identity includes the local account and the absolute configuration path.
Setup replaces only jobs that carry its marker for that identity.
Before you move the file or switch pollers, remove the old schedule on its host.

```powershell
./Setup-ClipConveyor.ps1 -ConfigPath $file -Schedule Remove -Apply
```

Removal works with the old path even after the file disappears.
It leaves the token, data and hooks in place. Let an active run finish.
If you retire the bot, revoke its token through BotFather.

## Edit a stage map

A target is a computer or a storage share. Under `Setup.Targets`, give each
target a name and set `Kind` to `Windows`, `Linux` or `Storage`.
Provide `Address`, a Boolean `RawAccess`, and objects for `Paths` and `Tools`.
On the local target, these objects override `Setup.Paths` and `Setup.Tools`.
Each computer must inspect its own paths and tools.

Use `Setup.Preset` as a starting point. Change individual assignments in
`Setup.StageMap`. The loader requires one poller and raw access for file work.
List every heavy target in `Guard`. A Linux intake needs a `Transfer`
with `From` and `To`. Optional `Via` names a storage share.
A share can store files but cannot run a stage.

| Preset | Processing and transfer | Runtime |
| --- | --- | --- |
| `PCOnly` | The PC runs every stage. | Ready |
| `Split` | The PC processes files. The service polls and posts. | Ready |
| `CloudMedia` | A worker processes uploads. The PC cuts the file. | Plan only |
| `RemoteJudge` | The PC sends prepared input to a worker. | Plan only |
| `RemoteMedia` | A worker processes and cuts uploads. The service posts. | Plan only |
| `SharedLibrary` | A worker receives files through a storage share. | Plan only |

To save an editable copy, choose a new private JSON path.
This command exports the overrides and the full map without installing anything.

```powershell
$copy = Join-Path (Split-Path $file) 'layout.json'
./Setup-ClipConveyor.ps1 -ConfigPath $file -ExportPath $copy -Apply
```

Use the new file as the sole input. To change presets, remove the old
`StageMap` from the copy first. A custom assignment outside the two
supported layouts gives `Runnable = false`. The runner refuses that map.

## Troubleshooting

- If a probe fails, run it as the job account. Use the same executable path.
- If the guard reports `Unavailable`, inspect the process list, data paths and system counters.
- If setup reports a job conflict, inspect the existing job under its current account.
  Setup keeps jobs whose ownership it cannot establish.
- If setup stops after a local change, fix the error and repeat the same command.
  Setup installs the schedule last. It does not roll back earlier changes.
