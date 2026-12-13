using namespace System.IO

function Get-ClipFingerprint {
    param($Config, $Path)

    if (!$Config.Setup.Paths.Library) { throw 'The service cannot read a recording.' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Find-ClipRecording {
    param($Config, $File, $Folder)

    foreach ($directory in [Directory]::EnumerateDirectories($Config.Setup.Paths.Recorder)) {
        $name = [Path]::GetFileName($directory)
        if ($Folder -and $Folder -notin $name, $directory) { continue }
        if ($File -and [Path]::GetDirectoryName($File) -ne $directory) { continue }
        if ($name -in $Config.Recordings.Skip) { continue }
        if ($name -notin $Config.Recordings.Allow) {
            @{ Status = 'Approval'; Folder = $name }
            continue
        }
        foreach ($path in [Directory]::EnumerateFiles($directory)) {
            if ($File -and $path -ne $File) { continue }
            @{
                Status = 'Ready'; Path = $path; Game = $Config.Recordings.GameMap[$name] ?? $name
                SavedAt = [DateTimeOffset]::Now.ToString('o'); Size = [FileInfo]::new($path).Length
            }
        }
    }
}

function Save-ClipRecord {
    [CmdletBinding(SupportsShouldProcess)]
    param($Config, $Record)

    if ($PSCmdlet.ShouldProcess('Fixture', 'Save the recording')) {
        if ($Config.Test.Crash -eq 'SaveAnswer' -and $Record.Status -eq 'Ready') {
            throw 'Cannot save an answer.'
        }
        foreach ($candidate in $Record.Candidates) {
            if ($Config.Test.Crash -eq 'PublishProof' -and $candidate.ShareHash -and $candidate.ShareStage) {
                throw 'Cannot save a digest.'
            }
            if ($Config.Test.SwapOnDiscard -and $candidate.DiscardPath) {
                [IO.File]::WriteAllText($candidate.SharePath, 'replacement')
                $Config.Test.SwapOnDiscard = $false
            }
        }
        $store = [Directory]::CreateDirectory((Join-Path $Config.Setup.Paths.Work 'Recordings'))
        $path = Join-Path $store.FullName "$($Record.Id).json"
        [File]::WriteAllText($path, (ConvertTo-Json -InputObject $Record -Depth 10))
        return $Record
    }
}

function Get-ClipRecord {
    param($Config, $Id)

    $folder = Join-Path $Config.Setup.Paths.Work 'Recordings'
    if (![Directory]::Exists($folder)) { return }
    foreach ($file in [Directory]::EnumerateFiles($folder, '*.json')) {
        if (!$Id -or [Path]::GetFileNameWithoutExtension($file) -eq $Id) {
            ConvertFrom-Json -InputObject ([File]::ReadAllText($file)) -AsHashtable
        }
    }
}

function Repair-ClipIntake {
    param($Config, $File, $Folder, $Guard)

    if ($Config.Test.Repair -and (& $Guard @{ Id = 'repair' })) {
        $Config.Test.Calls.Add("Repair $File$Folder")
        return @{ Status = 'Busy'; Reason = 'Private missing path' }
    }
}

function Import-ClipRecording {
    param($Config, $Recording, $Mode)

    if ($Mode -ne 'Copy' -and !$Config.Test.AllowMove) { throw 'The test input must stay in the recorder folder.' }
    $id = Get-ClipFingerprint -Config $Config -Path $Recording.Path
    $existing = Get-ClipRecord -Config $Config -Id $id
    if ($existing) { return @{ Status = 'Duplicate'; Record = $existing } }
    $Config.Test.Calls.Add('Import')
    $path = Join-Path $Config.Setup.Paths.Library "$id.mp4"
    if ($Mode -eq 'Move') { [File]::Move($Recording.Path, $path) }
    else { [File]::Copy($Recording.Path, $path) }
    $raw = @{
        Id = $id; Path = $path; SourcePath = $Recording.Path; Game = $Recording.Game
        Size = $Recording.Size; SavedAt = $Recording.SavedAt; Status = 'Imported'; Duration = 0
        RawDecision = $null; Candidates = @(); CandidatesAt = $null
    }
    $null = Save-ClipRecord $Config $raw
    return @{ Status = 'Imported'; Record = $raw }
}

function Invoke-ClipCleanup {
    param($Config, $Id, $VerifyOutput, $Expire, [switch] $Interactive, [switch] $DryRun)

    $raw = Get-ClipRecord $Config $Id
    $test = $Config.Test
    if ($Interactive -and !$IsWindows) { throw 'The Recycle Bin needs a Windows session.' }
    $state = @{ Status = 'Skipped'; Record = $raw }
    if ($test.UncertainRecycle -and $raw.Status -eq 'Quarantined') {
        $state.Action = 'Recycle'
        if ($DryRun) { $state.Status = 'Planned' }
        else {
            $test.Calls.Add('Recycle')
            $state.Status = 'Unverified'
        }
        return $state
    }
    if ($DryRun) {
        if ($test.Protected) { $state.Status = 'Protected'; return $state }
        if ($raw.Status -ne 'Quarantined' -and ($test.Expire -or $raw.RawDecision -in 'Remove', 'Archive')) {
            $state.Status = 'Planned'
        }
        return $state
    }
    if ($test.ArchiveOffline) { $state.Status = 'Unavailable'; return $state }
    if ($raw.RawDecision -eq 'Remove' -or $raw.RawDecision -eq 'Archive') {
        foreach ($candidate in $raw.Candidates) {
            if ($candidate.Decision -eq 'Pending') { throw 'A recording still has an open review.' }
            if ($candidate.Decision -eq 'Post' -and !(& $VerifyOutput $candidate)) {
                $state.Status = 'Unverified'
                return $state
            }
        }
    }
    elseif ($test.Expire -and !$raw['Transfer']) {
        if (!(& $Expire $raw)) { $state.Status = 'Pending'; return $state }
        if ($test.Crash -eq 'Expiry') { throw 'Stopped before saving expiry.' }
        foreach ($candidate in $raw.Candidates) {
            if ($candidate.Decision -eq 'Pending') { $candidate.Decision = 'Expired' }
        }
    }
    elseif (!$raw['Transfer']) { return $state }
    $test.Calls.Add('Move')
    $raw.Remove('Transfer')
    $raw.Status = if ($raw.RawDecision -eq 'Archive') { 'Archived' } else { 'Quarantined' }
    $state.Status = $raw.Status
    $null = Save-ClipRecord $Config $raw
    return $state
}
