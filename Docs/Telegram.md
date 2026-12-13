# Review and post clips in Telegram

- [Try the sandbox](#try-the-sandbox) without a bot or a network.
- [Connect a bot](#connect-a-bot) after the local trial.
- [Review a recording](#review-a-recording) in the private chat.
- [Configure posts](#configure-posts) and limits on the service.
- [Recover a send](#recover-a-send) after a lost receipt.
- [Use the module](#use-the-module) from the runner.

The PC sends questions and review videos. Only the service reads taps.
After a Post tap, the PC saves a trim and adds the clip to the queue.
The service can then post the clip while the PC is off.

```mermaid
sequenceDiagram
    participant PC
    participant Chat as Private chat
    participant Service
    participant Channel as Private channel
    PC->>Service: Register the review
    PC->>Chat: Send the share copy and draft
    PC->>Service: Bind the message and video IDs
    Chat->>Service: Owner taps Post
    PC->>Service: Read decisions
    Service-->>PC: Return approval and labels
    PC->>PC: Save the trim
    PC->>Service: Queue the clip and supply the file when space permits
    Service->>Channel: Post at the next slot
```

## Try the sandbox

Use PowerShell 7.4 or later. Run the examples from the repository root.
Keep the work folder outside Git. The default `Telegram.Mode` is
`Sandbox`. It uses local files for the bot, the PC and the service.
The sandbox never reads a credential. It makes no network requests.

```powershell
Import-Module ./Sources/Telegram/Telegram.psm1
$defaults = Get-Content ./Sources/Telegram/Defaults.json -Raw
$work = [IO.Directory]::CreateTempSubdirectory('clip-demo-')
$config = @{
    Setup = @{ Paths = @{ Work = $work.FullName } }
    Telegram = ConvertFrom-Json $defaults -AsHashtable
}
$config.Telegram.ServiceWork = Join-Path $work 'Service'
Request-ClipFolder -Config $config -Folder 'Arena'
$question = (Get-ClipTelegramSandbox -Config $config).Messages[-1]
$take = $question.Buttons | Where-Object Text -EQ Take
Add-ClipTelegramUpdate -Config $config -MessageId $question.MessageId -Data $take.Data
Invoke-ClipTelegramService -Config $config
(Sync-ClipTelegram -Config $config).Folders
```

Expect one `Take` decision for `Arena`. Use `-Text` in place of `-Data`
to send a reply. The demo leaves its state in `$work.FullName`.
For a split sandbox, set `Telegram.ServiceWork` to the same absolute
service work folder in both configurations on one machine.
The PC and service keep separate state. The same calls work after a restart.

## Connect a bot

Live mode sends videos to a real chat and channel. Use the sandbox first.
The live steps require Setup and the full `Invoke-ClipConveyor.ps1` runner.
The owner connects the bot before the first live trial.

1. Create a dedicated bot with [BotFather](https://core.telegram.org/bots/features#botfather).
   Keep the token in the Setup secret store on each sending host.
   Never put it in a command, a configuration file or a log.
2. Create a private channel. Add the bot as an administrator with permission
   to post. Send the bot a private message and make a new channel post.
3. Before scheduling, set `Telegram.Mode` to `Live` on the polling host.
   Stop all other pollers for this bot. A webhook prevents polling.
4. On that host, load Setup and Telegram. Point `$privateFile` at the
   absolute path of the private configuration.

   ```powershell
   Import-Module ./Sources/Setup/Setup.psm1
   Import-Module ./Sources/Telegram/Telegram.psm1
   $config = Get-ClipConfiguration -ConfigPath $privateFile
   Find-ClipTelegramChat -Config $config
   ```

5. If either ID is missing or ambiguous, stop. Do not send a live
   message by hand or start a schedule. Choose both IDs yourself.
   Record the positive `Owner` ID in
   `Telegram.OwnerId` and the negative `Channel` ID in `Telegram.ChannelId`.
   Use the same JSON numbers and the same bot on both hosts.
6. In `PCOnly`, the PC runs the service locally. In `Split`, use the
   [SSH receiver](#ssh-receiver). Set `Live` on both hosts.
   Keep both schedules off during the first trial.

Discovery makes one [getUpdates](https://core.telegram.org/bots/api#getupdates)
request with no offset. It lists at most one page of 100 pending updates.
It returns only distinct roles and numeric IDs. It saves no selection.
Earlier polling filters can exclude channel posts.
[Telegram keeps updates for up to a day](https://core.telegram.org/bots/api#getting-updates).
A busy or old bot can give an incomplete list.

### SSH receiver

Use a dedicated SSH key and a verified host key. On the PC, set
`Telegram.SshTarget` to a simple SSH alias. Set `Setup.Tools.Ssh`
to the OpenSSH client. The alias supplies the user, key and destination.

On the service, restrict that key to the receiver in `authorized_keys`.
Set `$publicKey` to the full public key line. Replace the three paths
with absolute paths without spaces or shell characters.
Use PowerShell to print the line for `authorized_keys`.

```powershell
$receiver = '/srv/clip/Sources/Telegram/Receive-ClipTelegram.ps1'
$settings = '/srv/private/service.json'
$command = '/usr/bin/pwsh -NoLogo -NoProfile -NonInteractive ' +
    "-File $receiver -ConfigPath $settings"
'restrict,command="{0}" {1}' -f $command, $publicKey
```

Use `Setup.Preset = Split` with `Setup.LocalTarget = Service` there.
The PC uses `LocalTarget = PC`. Both sides must use the same mode,
bot and chat IDs. Each request starts with one UTF-8 JSON line of at
most 1 MiB. Only a cache upload adds video bytes after that line.
The [receiver](../Sources/Telegram/Receive-ClipTelegram.ps1)
accepts only known operations. It never runs request text as code.
It limits the upload to the declared size below 50 MB. The service
compares the hash with the review before it saves the file.
The service needs a work folder and bot access. It needs no media tools.

### First live trial

Start with one generated recording and a future posting slot.
The owner must first agree to the real post. Use the
[runner commands](../README.md) with the private file for each host.
Before scheduling, run the roles by hand after every tap or reply.

For the tag test, put `Comment` first in `Telegram.TagOrder` on both hosts.
Keep `Telegram.TagEnabled.Comment` on and `Telegram.MaxTags` above zero.
Otherwise, earlier [tags](#tags) can fill the list before the reply.

| Layout | After each tap or reply | At the posting slot |
| --- | --- | --- |
| `Split` | Run Service first, then PC. | Run Service. |
| `PCOnly` | Run PC. It also reads the updates. | Run PC. |

1. Start the PC role. For a new folder, tap Take and run the roles
   in the order above. Repeat after any Process tap.
2. If the [record](Recordings.md#import-and-resume) shows `NothingFound`,
   repeat step 1 with a copy of a different recording.
   After a review arrives, reply to the video with `#trial`.
   Run the roles again.
3. Tap Post. Run the roles again so the PC can trim and queue the clip.
4. On the PC, reload both modules and the updated configuration.
   Make sure that the expected clip appears in the queue.

   ```powershell
   $config = Get-ClipConfiguration -ConfigPath $privateFile
   (Sync-ClipTelegram -Config $config).Queue
   ```

5. Only in `Split`, after the queue contains the clip, turn off the PC.
   In `PCOnly`, keep it on. At the slot, run the role in the last column.
6. Make sure that one clip appears with `#trial` and the caption.
   Repeat the same role in that slot. Expect no second post.
   Restore your usual tag order after the test.

Include a silent MP4 in a live trial. Inspect the video receipt before use.
After a successful trial, schedule regular polling. A one-minute
interval is suitable for the service.

## Review a recording

| Question | Action |
| --- | --- |
| New folder | Reply with a library name before Take, or tap Skip. |
| Long recording | Choose Process or Skip after reading the cost estimate. |
| Daily list | Process all covers only the pending items on that list. |
| Review | Tap Post or Drop. Reply to the Drop prompt to save a reason. |
| Caption | Tap Caption. Reply to that prompt with the new text. |
| Comment | Reply to the video. Words such as `#finish` add tags. |
| Recording | Choose Remove raw, Archive raw or Keep raw. |

Only the configured owner can act in the private chat.
The service matches each tap to its message, button and item.
A comment can arrive before or after a tap. It never replaces a caption.
A pending or queued clip can receive a new caption before posting.
Caption holds that clip until the owner replies to the prompt.
Other approved clips can still post.

The service asks about the recording after the last decision.
For an early choice, reply `/raw` to a review video.
Any early choice drops all remaining candidates with reason
`raw decision`. The recording stays in place without a choice unless
retention applies. The service offers and accepts Remove only with
`Recordings.RemovalEnabled` set to the Boolean value `true`.

The PC asks the service before retention. The service reads pending taps
under the same lock as expiry. A Post, a recording choice or a mismatch
blocks the move. A late receipt cannot let Remove overtake an earlier Post.
After a crash, the same expiry request can reuse its receipt.
Expired candidates have no training label. Dropped candidates can
still receive a reason or comment after retention.
The Recordings module owns the file moves and the retention period.

## Configure posts

Override these keys under `Telegram` in the private JSON file.
See the [defaults](../Sources/Telegram/Defaults.json) for all keys.

| Key | Default | Effect |
| --- | --- | --- |
| `LongSeconds` | 330 | Ask only above this length. |
| `ReminderDays` | 3 | Send one count of open reviews without video. |
| `TimeZone` | `UTC` | Use local time for slots and the daily cap. |
| `Slots` | `00:00`, `08:00`, `16:00` | Use 24-hour times. |
| `PostsPerDay` | 3 | Limit channel posts per local day. |
| `StockClips` | 42 | Limit the number of cached files. |
| `StockBytes` | 5000000000 | Limit the bytes in the cache. |
| `QueueOrder` | `NewFirst` | Prefer new recordings over older batches. |
| `MaxTags` | 5 | Limit tags in the post. |
| `RequestTimeoutSeconds` | 90 | Bound HTTP and SSH control requests. |
| `StockTimeoutSeconds` | 600 | Bound a video transfer to the service. |
| `LockTimeoutSeconds` | 10 | Wait for another state writer. |

The service posts at most once in a slot. After a gap, it uses only the
latest slot. The repeated hour at a clock change uses one slot.
The service skips a time that does not exist. Set `QueueOrder` to
`OldestFirst` to use approval time alone. A weekly message gives the count.

A full cache delays only file transfers. The PC queues approvals and
retries missing files in queue order. The service reuses the
[video ID](https://core.telegram.org/bots/api#sending-files) from review.
If Telegram rejects the ID, the service uploads the cached file.
Without a file, it tells the owner and tries the next clip.
After a post, it removes only its own matching cached copy.

### Tags

The judge writes the draft in `Judge.CaptionLanguage`, Russian by default.
Use `GameTags` for full names, short names and tags for one game.
The fallback uses the game name and its initials.
This example changes the Telegram section of the private file.

```json
{
  "Telegram": {
    "CommonTags": ["play"],
    "GameTags": {
      "Relay Test": { "Full": "Relay_Test", "Short": "RT", "Tags": ["team"] }
    }
  }
}
```

`TagOrder` lists the sources in order. The defaults are `Full`, `Short`,
`Common`, `Game`, `Judge` and `Comment`. Set a source to `false` in
`TagEnabled` to omit it. The first spelling of a duplicate wins.
Tags use letters, decimal digits and `_`. Each needs a letter.
The formatter places tags first and fits the caption into the remaining
space. It counts up to 1,024 UTF-16 units for the whole post.

## Recover a send

Keep the state under `Setup.Paths.Work/Telegram` private.
It contains decisions, labels and delivery receipts.
Do not reset it to retry a send. A reset can repeat a post.
For a definite rate limit, the next run respects the server wait time.
If setup fails before the request starts, fix the configuration and retry.
Only a request that can reach Telegram needs a delivery decision.

A timeout can occur after Telegram accepts a message.
The sending host records an uncertain send before the network call.
It holds that item until an operator resolves the outcome.
If the owner taps Caption during a post hold, the service saves the tap.
It asks for the edit after `NotSent` and discards the tap after `Sent`.

1. On the sending host, load the same configuration and modules.
   Use `PC` for questions and reviews, or `Service` for posts and prompts.

   ```powershell
   $role = 'Service'
   $pending = Get-ClipTelegramPending -Config $config -Role $role
   $pending.Pending
   ```

2. Match the item to the actual chat or channel. Set `$key` to its `Key`.
   For a review without a receipt, tap only the action you want.
   Run the service. The tap still counts as a decision.
   The service can show the corresponding `MessageId` and `FileId` under
   `Unbound`. Match the key and inspect the message before acting.
   Prepare the same arguments for either outcome.

   ```powershell
   $send = @{ Config = $config; Role = $role; Key = $key }
   ```

3. If Telegram delivered it, supply the observed message ID.
   For a review, also supply `-FileId` with the video ID.

   ```powershell
   Resolve-ClipTelegramSend @send -Outcome Sent -MessageId $messageId
   ```

4. If the message is definitely absent, use
   `Resolve-ClipTelegramSend @send -Outcome NotSent` instead.
   If the outcome is unclear, keep the hold. Resume the next regular run.

If a cached file differs from its receipt, keep it for inspection.
A partial upload in `Stock` also counts toward the limits.
Stop the service before moving any such file out of the cache.

## Use the module

Each [exported command](../Sources/Telegram/Telegram.psm1) takes
`-Config` with a dictionary. The sandbox commands accept `-Now`
as a `DateTimeOffset` for reproducible trials.

1. Call `Sync-ClipTelegram` first on the PC. Merge `Folders`, `Long`,
   `Raws` and `Queue` by ID or folder. Stop on failure.
2. Call `Request-ClipFolder -Folder` or `Request-ClipProcess -Raw -CostUsd`.
   Wait for Take or Process. Send each share with
   `Send-ClipReview -Raw -Candidate`. Include all candidates in the raw
   record. For an empty set, use `Request-ClipRawDecision -Raw`.
3. After Post and a valid trim, call `Add-ClipPost -Raw -Candidate`.
   Retry each queued item with `Stocked = false` on later runs.
   Only `Expired` from `Close-ClipReview -Raw` permits retention.
4. Call `Invoke-ClipTelegramService` once per service run.
   It returns `Posted` and new `Events`. The PC receives all events on
   sync. Record each event ID once in each local log.
   Fields are `Id`, `Game`, `Time`, `Kind`, `DelaySeconds` and `LengthSeconds`.
   The runner passes a trusted `-SaveEvents` callback on the service.
   It receives one batch before the service marks the taps as reported.
   If the write fails, the next poll retries the batch.
   The log skips IDs that it already holds.
5. On a failure, call `Send-ClipFailure -RunId -Role -Reason`.
   Use one opaque run ID. The allowed reasons are `Disk`, `OverBudget`,
   `ArchiveUnavailable` and `Failed`. Never pass an exception or a path.
