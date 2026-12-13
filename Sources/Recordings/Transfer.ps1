function Test-RecordingVolume {
    param([string]$Source, [string]$Folder)

    if ($IsWindows) {
        return [string]::Equals([IO.Path]::GetPathRoot($Source), [IO.Path]::GetPathRoot($Folder), 'OrdinalIgnoreCase')
    }

    $from = (Get-Item -LiteralPath $Source -Force).UnixStat.DeviceId
    $to = (Get-Item -LiteralPath $Folder -Force).UnixStat.DeviceId
    return ($null -ne $from -and $from -eq $to)
}

function Assert-QuarantineVolume {
    param([string]$Source, [string]$Folder)

    $parent = [IO.DirectoryInfo]::new($Folder)
    while ($parent -and !$parent.Exists) { $parent = $parent.Parent }
    if (!$parent -or !(Test-RecordingVolume $Source $parent.FullName)) {
        throw 'Quarantine must be on the same volume as the recording.'
    }
}

function Get-RecordingTarget {
    param($Config, $Record, [string]$Action, [int]$Suffix)

    $paths = $Config.Setup.Paths
    $source = $Record.Path
    $sourceRoot = $paths[$Record.Location]
    Assert-RecordingPath $source -Root $sourceRoot
    Assert-RecordingFolder ([IO.Path]::GetDirectoryName($source))
    $name = [IO.Path]::GetFileName($source)
    if ($Suffix -lt 0) { throw 'Invalid name suffix.' }
    if ($Suffix) {
        $base = [IO.Path]::GetFileNameWithoutExtension($name)
        $name = $base + '_' + $Suffix + [IO.Path]::GetExtension($name)
    }

    switch ($Action) {
        'Intake' {
            if ($Record.Location -ne 'Recorder') { throw 'Intake needs a recorder file.' }
            $directory = Resolve-RecordingDirectory -Config $Config -File $source
            $original = [IO.Path]::GetFileName($directory)
            if ((Get-RecordingAccess $Config.Recordings $original) -ne 'Allow' -or
                $Record.IntakeDay -isnot [string] -or $Record.IntakeDay -notmatch '\A[0-9]{4}/[0-9]{2}/[0-9]{2}\z') {
                throw 'The recorder needs an approved folder and a session date.'
            }
            $root = $paths.Library
            $folder = [IO.Path]::Combine($root, $Record.Game, $Record.IntakeDay)
        }
        'Archive' {
            if ($Record.Location -ne 'Library') { throw 'Archive needs a library file.' }
            $root = $paths.Archive
            $relative = [IO.Path]::GetRelativePath($sourceRoot, [IO.Path]::GetDirectoryName($source))
            $folder = [IO.Path]::Combine($root, $relative)
        }
        'Quarantine' {
            if ($Record.Location -eq 'Archive') {
                $root = [IO.Path]::Combine($paths.Archive, '.quarantine')
            }
            elseif ($Record.Location -eq 'Library') { $root = $paths.Quarantine }
            else { throw 'Only library and archive files can enter quarantine.' }
            $folder = $root
        }
        default { throw 'Invalid transfer action.' }
    }

    Assert-RecordingPath $root
    if ($Record.Location -ne 'Archive') {
        foreach ($pair in @(@($root, $sourceRoot), @($sourceRoot, $root))) {
            $relative = [IO.Path]::GetRelativePath($pair[0], $pair[1])
            if (![IO.Path]::IsPathRooted($relative) -and $relative -notmatch '^\.\.(?:[\\/]|$)') {
                throw 'Use separate source and destination folders.'
            }
        }
    }

    $target = [IO.Path]::GetFullPath([IO.Path]::Combine($folder, $name))
    Assert-RecordingPath $target -Root $root
    Assert-RecordingFolder ([IO.Path]::GetDirectoryName($target))
    if ([IO.Path]::GetRelativePath($source, $target) -eq '.') { throw 'Source and target match.' }
    return $target
}

function Assert-RecordingContent {
    param($Config, $Record, [string]$Path)

    if ((Get-ClipFingerprint -Config $Config -Path $Path) -cne $Record.Id) {
        throw 'The recording changed. The job stopped before the next step.'
    }
}

function Write-RecordingCopy {
    param($Config, $Record)

    $move = $Record.Transfer
    $target = $move.Target
    $source = $Record.Path
    $folder = [IO.Path]::GetDirectoryName($target)
    $partial = [IO.Path]::Combine($folder, ".clip-$($move.Token).part")
    Assert-RecordingPath $partial -Root $folder

    # A previous process can stop after the copy and before the rename.
    if ([IO.File]::Exists($partial) -and !$move.Hash -and [IO.FileInfo]::new($partial).Length -eq $Record.Size) {
        $digest = Get-RecordingHash $source
        if ((Get-RecordingHash $partial) -ceq $digest) {
            $move.Hash = $digest
            Write-RecordingState $Config $Record
        }
    }
    if ([IO.File]::Exists($partial) -and $move.Hash) {
        if ((Get-RecordingHash $partial) -cne $move.Hash -or (Get-RecordingHash $source) -cne $move.Hash) {
            throw 'The unfinished copy changed. The source stays in place.'
        }
        [IO.File]::SetLastWriteTimeUtc($partial, [IO.File]::GetLastWriteTimeUtc($source))
        [IO.File]::Move($partial, $target)
        return
    }

    if ([IO.File]::Exists($partial)) {
        # Keep an incomplete file of uncertain origin under its temporary name.
        $move.Token = [guid]::NewGuid().ToString('N')
        $partial = [IO.Path]::Combine($folder, ".clip-$($move.Token).part")
        Write-RecordingState $Config $Record
    }

    $reader = [IO.File]::OpenRead($source)
    try {
        $writer = [IO.File]::Open($partial, 'CreateNew', 'Write', 'None')
        try {
            try {
                $reader.CopyTo($writer)
                $writer.Flush($true)
            }
            finally { $writer.Dispose() }

            [IO.File]::SetLastWriteTimeUtc($partial, [IO.File]::GetLastWriteTimeUtc($source))
            $hash = Get-RecordingHash $source
            if ((Get-RecordingHash $partial) -cne $hash) {
                throw 'The copy differs from the recording. The source stays in place.'
            }
            $move.Hash = $hash
            Write-RecordingState $Config $Record
            [IO.File]::Move($partial, $target)
        }
        finally {
            if ([IO.File]::Exists($partial)) { [IO.File]::Delete($partial) }
        }
    }
    finally { $reader.Dispose() }
}

function Get-RecordingLog {
    param($Config)

    $log = [IO.Path]::Combine((Get-RecordingStore $Config), 'moves.jsonl')
    Assert-RecordingPath $log
    return $log
}

function Test-RecordingEvent {
    param($Log, $Record, [string]$Action, [string]$Mode, [string]$Operation)

    if ($Operation -cnotmatch '\A[a-f0-9]{32}\z') { throw 'Invalid operation key.' }
    if (![IO.File]::Exists($Log)) { return $false }
    foreach ($match in Select-String -LiteralPath $Log -SimpleMatch -CaseSensitive -Pattern $Operation) {
        # A stopped append can leave a fragment. It proves no move.
        try { $entry = ConvertFrom-RecordingJson $match.Line }
        catch [System.Text.Json.JsonException] { continue }
        if ($entry -is [Collections.IDictionary] -and [object]::Equals($entry.Id, $Record.Id) -and
            [object]::Equals($entry.Operation, $Operation) -and [object]::Equals($entry.Action, $Action) -and
            [object]::Equals($entry.Mode, $Mode)) { return $true }
    }
    return $false
}

function Write-RecordingEvent {
    param($Config, $Record, $Action, $Mode, $Suffix, [string]$Operation)

    $log = Get-RecordingLog $Config
    if (Test-RecordingEvent $log $Record $Action $Mode $Operation) { return }
    $entry = @{
        Operation = $Operation
        At = [DateTimeOffset]::UtcNow.ToString('o')
        Id = $Record.Id
        Action = $Action
        Mode = $Mode
        Suffix = $Suffix
    }
    $line = (ConvertTo-Json $entry -Compress) + [Environment]::NewLine
    $stream = [IO.File]::Open($log, 'OpenOrCreate', 'ReadWrite', 'Read')
    try {
        if ($stream.Length) {
            $stream.Position = $stream.Length - 1
            if ($stream.ReadByte() -ne 10) { $line = [Environment]::NewLine + $line }
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes($line)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    }
    finally { $stream.Dispose() }
}

function Initialize-RecordingTransfer {
    param($Config, $Record, $Action, $Mode, [switch]$Restart)

    $index = 0
    do {
        $target = Get-RecordingTarget $Config $Record $Action $index
        $index++
    } while ([IO.Path]::Exists($target))

    $folder = [IO.Path]::GetDirectoryName($target)
    $null = [IO.Directory]::CreateDirectory($folder)
    $rename = $Action -ne 'Archive' -and $Mode -eq 'Move' -and (Test-RecordingVolume $Record.Path $folder)
    if ($Action -eq 'Quarantine' -and !$rename) {
        throw 'Quarantine must be on the same volume as the recording.'
    }
    $Record.Transfer = @{
        Action = $Action
        Mode = $Mode
        Target = $target
        Suffix = $index - 1
        Token = [guid]::NewGuid().ToString('N')
        Rename = $rename
    }
    Write-RecordingState $Config $Record -CreateOnly:($Action -eq 'Intake' -and !$Restart)
}

function Confirm-RecordingCopy {
    param($Config, $Record, [bool]$RemoveSource)

    $move = $Record.Transfer
    $destination = [IO.File]::OpenRead($move.Target)
    $original = $null
    try {
        if ($RemoveSource) {
            $original = [IO.File]::OpenRead($Record.Path)
            $writeTime = [IO.File]::GetLastWriteTimeUtc($original.SafeFileHandle)
            if ((Get-RecordingHash $Record.Path) -cne $move.Hash) {
                throw 'The source changed. Both files stay in place.'
            }
        }
        if (!$move.Hash -or (Get-RecordingHash $move.Target) -cne $move.Hash) {
            throw 'The final copy differs from the original.'
        }
        if ($RemoveSource) {
            # On Linux a file name can change even with a read handle open.
            Assert-RecordingContent $Config $Record $Record.Path
            if ([IO.File]::GetLastWriteTimeUtc($Record.Path) -ne $writeTime -or
                (Test-RecordingProtected -Config $Config -Id $Record.Id) -or ![IO.File]::Exists($move.Target)) {
                throw 'The source changed, needs protection or lost its destination.'
            }
            $original.Dispose()
            $original = $null
            [IO.File]::Delete($Record.Path)
        }
    }
    finally {
        if ($original) { $original.Dispose() }
        $destination.Dispose()
    }
}

function Resolve-RecordingTarget {
    param($Config, $Record, [string]$Action)

    $target = Get-RecordingTarget $Config $Record $Action $Record.Transfer.Suffix
    if (!$target.Equals($Record.Transfer.Target, [StringComparison]::Ordinal)) { throw 'The transfer target changed.' }
    return $target
}

function Complete-RecordingTransfer {
    param($Config, $Record, [string]$Action)

    $move = $Record.Transfer
    if ($move.Action -ne $Action -or
        ($Action -ne 'Intake' -and $move.Mode -ne 'Move') -or
        ($move.Rename -and ($Action -eq 'Archive' -or $move.Mode -eq 'Copy')) -or
        (!$move.Rename -and $Action -eq 'Quarantine')) {
        throw 'The pending transfer is invalid.'
    }

    $source = $Record.Path
    $target = Resolve-RecordingTarget $Config $Record $Action
    $exists = [IO.File]::Exists($source)
    if ($exists) { Assert-RecordingContent $Config $Record $source }
    if ($move.Mode -eq 'Move' -and (Test-RecordingProtected -Config $Config -Id $Record.Id)) {
        throw 'The transfer would move a protected recording.'
    }

    if ($exists -and [IO.Path]::Exists($target) -and !$move.Hash) {
        # A different file can take a name after we record the intent.
        Initialize-RecordingTransfer $Config $Record $Action $move.Mode -Restart
        $move = $Record.Transfer
        $target = $move.Target
    }
    if (![IO.File]::Exists($target)) {
        if (!$exists) { throw 'Neither the source nor the target is available.' }
        if ($move.Rename) {
            if (!(Test-RecordingVolume $source ([IO.Path]::GetDirectoryName($target)))) {
                throw 'The destination volume changed.'
            }
            [IO.File]::Move($source, $target)
        }
        else { Write-RecordingCopy $Config $Record }
    }
    elseif ($move.Rename -and $exists) { throw 'The target name is now in use.' }

    Assert-RecordingContent $Config $Record $target
    if (!$move.Rename) {
        Confirm-RecordingCopy $Config $Record ($exists -and $move.Mode -eq 'Move')
    }
    $Record.Path = $target
    switch ($Action) {
        'Intake' {
            $Record.Location = 'Library'
            $Record.Status = 'Imported'
        }
        'Archive' {
            $Record.Location = 'Archive'
            $Record.Status = 'Archived'
        }
        'Quarantine' {
            $Record.Location = if ($Record.Location -eq 'Archive') { 'ArchiveQuarantine' } else { 'Quarantine' }
            $Record.Status = 'Quarantined'
            $Record.QuarantinedAt = [DateTimeOffset]::UtcNow.ToString('o')
        }
    }
    # A retry can use the pending token until both writes finish.
    Write-RecordingEvent $Config $Record $Action $move.Mode $move.Suffix $move.Token
    $Record.Remove('Transfer')
    Write-RecordingState $Config $Record
    return $Record
}
