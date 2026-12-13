function Get-RecordingStore {
    param([Collections.IDictionary]$Config)

    $work = $Config.Setup.Paths.Work
    Assert-RecordingPath $work
    $store = [IO.Path]::Combine($work, 'Recordings')
    Assert-RecordingPath $store
    Assert-RecordingFolder $store
    return $store
}

function Assert-RecordingKey {
    param($Id)

    if ($Id -isnot [string] -or $Id -cnotmatch '\A[1-9]\d*-[0-9a-f]{64}\z') {
        throw 'Invalid recording key.'
    }
}

function ConvertTo-RecordingDate {
    param($Value)

    if ($Value -isnot [string] -or $Value -cnotmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?(?:Z|[+-]\d\d:\d\d)\z') {
        throw 'Use an ISO date and time with a UTC offset.'
    }
    return [DateTimeOffset]::Parse($Value, [cultureinfo]::InvariantCulture)
}

function Test-RecordingNumber {
    param($Value)

    return ($Value -is [int] -or $Value -is [long] -or $Value -is [decimal] -or
        ($Value -is [double] -and [double]::IsFinite($Value)))
}

function Assert-RecordingState {
    param($Record)

    if ($Record -isnot [Collections.IDictionary]) { throw 'Invalid recording state.' }
    Assert-RecordingKey $Record.Id
    Assert-RecordingName $Record.Game
    $null = ConvertTo-RecordingDate $Record.SavedAt
    if ($null -ne $Record.CandidatesAt) { $null = ConvertTo-RecordingDate $Record.CandidatesAt }
    if ($Record.Path -isnot [string] -or ![IO.Path]::IsPathFullyQualified($Record.Path) -or
        $Record.Status -isnot [string] -or !$Record.Status -or
        !(Test-RecordingNumber $Record.Duration) -or $Record.Duration -lt 0 -or
        !(Test-RecordingNumber $Record.Size) -or !$Record.Id.StartsWith("$($Record.Size)-") -or
        $Record.Candidates -isnot [array] -or
        ($Record.RawDecision -and $Record.RawDecision -notin 'Keep', 'Remove', 'Archive')) {
        throw 'Invalid recording fields.'
    }
}

function Get-ClipRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [string]$Id
    )

    $store = Get-RecordingStore $Config
    if ($PSBoundParameters.ContainsKey('Id')) {
        Assert-RecordingKey $Id
        $file = [IO.Path]::Combine($store, "$Id.json")
        Assert-RecordingPath $file
        if (![IO.File]::Exists($file)) { return }
        $record = Read-RecordingJson $file
        Assert-RecordingState $record
        if ($record.Id -cne $Id) { throw 'The state file has a different recording key.' }
        return $record
    }

    if ([IO.Directory]::Exists($store)) {
        foreach ($file in [IO.Directory]::EnumerateFiles($store, '*.json')) {
            Get-ClipRecord -Config $Config -Id ([IO.Path]::GetFileNameWithoutExtension($file))
        }
    }
}

function Write-RecordingState {
    param($Config, $Record, [switch]$CreateOnly)

    Assert-RecordingState $Record
    $store = Get-RecordingStore $Config
    $path = [IO.Path]::Combine($store, "$($Record.Id).json")
    Write-RecordingJson -Path $path -Value $Record -CreateOnly:$CreateOnly
}

function Initialize-Recording {
    param($Id, $Path, $Game, $SavedAt, $Location)

    return @{
        Id = $Id
        Path = [IO.Path]::GetFullPath($Path)
        Game = $Game
        SavedAt = $SavedAt
        Size = [long]$Id.Split('-')[0]
        Duration = 0
        Status = 'Imported'
        Candidates = @()
        CandidatesAt = $null
        RawDecision = $null
        Location = $Location
    }
}

function Save-ClipRecord {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [Parameter(Mandatory)][Collections.IDictionary]$Record
    )

    Assert-RecordingState $Record
    $current = Get-ClipRecord -Config $Config -Id $Record.Id
    if (!$current) { throw 'Register the recording before you save a step.' }
    foreach ($field in 'Path', 'Location', 'Game', 'SourcePath', 'SavedAt', 'QuarantinedAt') {
        if (![object]::Equals($current[$field], $Record[$field])) {
            throw 'The recording changed location. Read its current state.'
        }
    }
    if ($current.Transfer -or $Record.Transfer) {
        throw 'Finish the pending transfer before you save a step.'
    }
    if ($Record.Duration -gt 0) {
        $end = ConvertTo-RecordingDate $Record.SavedAt
        $Record.StartedAt = $end.AddSeconds(-$Record.Duration).ToString('o')
    }
    if ($PSCmdlet.ShouldProcess($Record.Id, 'Save the recording state')) {
        Write-RecordingState $Config $Record
        return $Record
    }
}

function Register-ClipRecording {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Config,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Game,
        [Parameter(Mandatory)][string]$SavedAt
    )

    Assert-RecordingPath $Path -Root $Config.Setup.Paths.Library
    Assert-RecordingName $Game
    $null = ConvertTo-RecordingDate $SavedAt
    $id = Get-ClipFingerprint -Config $Config -Path $Path
    $existing = Get-ClipRecord -Config $Config -Id $id
    if ($existing) {
        if ($existing.Location -eq 'Library' -and !$existing.Transfer -and ![IO.File]::Exists($existing.Path) -and
            $PSCmdlet.ShouldProcess($id, 'Record the new library path')) {
            $existing.Path = [IO.Path]::GetFullPath($Path)
            Write-RecordingState $Config $existing
        }
        return $existing
    }
    if ($PSCmdlet.ShouldProcess($id, 'Register a library recording')) {
        $record = Initialize-Recording $id $Path $Game $SavedAt 'Library'
        Write-RecordingState $Config $record -CreateOnly
        return $record
    }
}
