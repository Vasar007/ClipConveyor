# ClipConveyor - Recordings

- [Overview](#overview)
- [Configuration](#configuration)
- [Protect reference files](#protect-reference-files)
- [Import and resume](#import-and-resume)
- [Decide what to keep](#decide-what-to-keep)
- [Recover from errors](#recover-from-errors)

## Overview

The [module](../Sources/Recordings/Recordings.psm1) tracks each raw file
by its contents. A rename keeps its review history. Moving a file to the
archive leaves one copy there. Keep a separate backup if you need one.

```mermaid
flowchart TD
    R[Recorder] -->|Approved and stable| L[Library]
    L -->|Remove| Q[Quarantine]
    L -->|Archive| A[Archive]
    L -->|Retention due| D{Archive configured?}
    D -->|Yes| A
    D -->|No| Q
    Q -->|Old enough and interactive| B[Windows Recycle Bin]
    A -->|Remove| H[Quarantine in archive]
```

Protection takes priority over each move. Keep leaves the file in place.
A missing or invalid protection manifest stops moves and recycling.

## Configuration

Use PowerShell 7.4 or later. Each command takes the merged configuration
as `-Config $config`. Under `Setup.Paths`, set absolute paths for
`Recorder`, `Library`, `Work`, `Quarantine` and `GoldManifest`.
Set `Archive` to an existing folder or leave it empty.

Keep recordings and work files outside Git. Use separate folders
without links. Put quarantine on the same volume as the library.
Keep the manifest and both input files private.

Override [the defaults](../Sources/Recordings/Defaults.json) under
`Recordings` in your private JSON file. For a test with disposable copies,
this example allows one recorder folder and changes its library name.

```json
{
  "Recordings": {
    "Allow": ["Arena Demo"],
    "GameMap": { "Arena Demo": "Arena" },
    "IntakeMode": "Copy"
  }
}
```

| Key | Default | Effect |
| --- | --- | --- |
| `Allow`, `Skip` | Empty lists | Skip wins. Unknown folders wait. |
| `GameMap` | Empty object | Map a recorder folder to a library name. |
| `NamePattern` | See defaults | Capture the save time in group `saved`. |
| `SaveTimeFormat` | `yyyy.MM.dd - HH.mm.ss` | Read the local save time. |
| `StabilitySeconds` | 1 | Pause between both samples. |
| `CutoffHour` | 3 | Earlier saves go to the previous day. |
| `IntakeMode` | `Move` | Copy keeps the recorder file. |
| `RemovalEnabled` | true | Allow quarantine and recycling. |
| `QuarantineDays` | 14 | Count from the move into quarantine. |
| `RetentionEnabled` | true | Move eligible files when a review expires. |
| `RetentionDays` | 30 | Count from the completion of the share copies. |

## Protect reference files

The gold manifest lists recordings to keep for comparison. Give
`$rawList` the path of a text file with one absolute recording path per
line. Give `$gold` the path of a JSON array. Each object needs `raw`
(the same absolute path), `game`, `start` and `end` in seconds.
Each recording needs at least one interval.

From the repository root, import the module and create the manifest once.

```powershell
Import-Module ./Sources/Recordings/Recordings.psm1
New-ClipGoldManifest -Config $config -RawListPath $rawList -GoldPath $gold
$result = Test-ClipGoldManifest -Config $config -Full
if (!$result.Valid) { throw "Missing or changed files: $($result.Missing)" }
```

The manifest holds neutral IDs, game names, sizes, fingerprints,
SHA-256 hashes and clip intervals. It stores no paths. The test searches
the library and the archive. It returns paths in `Found` and IDs in
`Missing`. Stop reference tests when `Valid` is false.

A fingerprint combines the size with a SHA-256 hash of the first and last
MiB. Files up to two MiB use all bytes once. The quick scan can miss a
change in the middle. Use `-Full` to compare each complete file.

If you have no reference files, create an empty manifest explicitly with
`New-ClipGoldManifest -Config $config -AcknowledgeEmpty`.
Creation never replaces an existing manifest. To release one reference,
preview `Remove-ClipGoldEntry -Config $config -Id $id -WhatIf`.
Omit `-WhatIf` to remove its protection. The last entry also requires
`-AcknowledgeEmpty`. This command keeps the recording.

## Import and resume

The pipeline holds the target lock and runs its resource guard before
each heavy step. It applies Take or Skip to the lists before discovery.
For Take, add the folder to `Allow` and remove it from `Skip`.
If the library name differs, add it to `GameMap`.

1. Call `Repair-ClipIntake` first. Use `-Guard { param($record) ... }`.
   Only a single Boolean true permits the next repair.
2. Run `Find-ClipRecording`. Each unknown folder gives one `Approval`.
   Ready files have a stable size and write time and allow exclusive access.
3. Pass each ready result to `Import-ClipRecording -Recording $item`.
   Only `Imported` starts new work. A busy file waits for a new scan.
   A duplicate keeps its existing record. A protected file cannot move.
4. Save the probe duration and each step with `Save-ClipRecord -Record $raw`.
   Read records with `Get-ClipRecord` or select one with `-Id`.

Discovery and repair accept `-File` with the original absolute path or
`-Folder` with the recorder child name or absolute folder path.
The register keeps `SourcePath` after the move. Intake sorts files by
game, year, month and day. A taken name gets a numeric suffix.
The register stores one JSON file per fingerprint under `Work/Recordings`.
The move log there is `moves.jsonl`.

For an existing library file, use `Register-ClipRecording` with `-Path`,
`-Game` and `-SavedAt`. Use an ISO time with a UTC offset.
The register subtracts `Duration` in seconds from `SavedAt` for `StartedAt`.
Use `Get-ClipFingerprint -Path $path` to find the content key.

## Decide what to keep

Save the latest decisions before calling `Invoke-ClipCleanup -Id $id`.
Use `-DryRun` to preview the action. Cleanup returns `Status`, `Action`
and `Record`. Report `Unavailable` and `Unverified` to the operator.

- Keep leaves the recording in place. For an early raw choice, close
  pending candidates as Drop before cleanup.
- Remove moves the file into quarantine. Archive moves it to the same
  relative path under the archive root. Both work with no candidates.
- For each Post, keep the share in the work folder and the trim in the
  library. Pass `-VerifyOutput { param($candidate) ... }`. Return only
  Boolean true after both durations pass the media tests.
- Set `CandidatesAt` only after all share copies exist. Retention needs
  at least one candidate, no Post and no raw choice. For pending reviews,
  use `-Expire { param($record) ... }`. Return only Boolean true after
  the posting service closes those reviews. The PC saves Expired before
  it moves the recording.
- Retention uses the archive if configured. Otherwise it uses quarantine
  when removal is on. An offline archive leaves the file in place.
- Pass `-Interactive` only in a logged-on Windows session. Local recycling
  requires a fixed drive. Linux and remote quarantine files stay in place.
  The module never falls back to a permanent delete for recycling.

## Recover from errors

A same-volume intake move uses a rename. Across volumes or for an archive,
the module writes a temporary file and compares both complete hashes.
It publishes the copy under its final name before removing the source.

If a transfer stops, restore the destination and run intake repair or
cleanup again. The register keeps the pending operation. A failed
comparison keeps the source. If a target conflicts with a pending move,
preserve both files and resolve the conflict before retrying.
A hard stop can leave an incomplete `.part` file. The next run keeps
an unverified partial file separate from the new copy.
