#Requires -Version 7.4

function Get-ClipUsageHash {
    param([string] $Value)

    if ($Value) {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Value)
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    }
}

function ConvertTo-ClipCost {
    param($Value)

    # A direct cast can preserve binary noise from a JSON floating point number.
    if ($null -eq $Value) { return 0D }
    return [decimal]::Parse([string]$Value, [Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture)
}

function Get-ClipUsageFolder {
    param([System.Collections.IDictionary] $Config)

    $work = $Config.Setup.Paths.Work
    if (-not [IO.Path]::IsPathFullyQualified($work)) {
        throw 'Use an absolute work path for the usage log.'
    }

    $folder = [IO.DirectoryInfo]::new([IO.Path]::Combine($work, 'Pipeline'))
    for ($dir = $folder; $null -ne $dir; $dir = $dir.Parent) {
        if ($dir.LinkTarget -or [IO.File]::Exists($dir.FullName) -or
            ($dir.Exists -and ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw 'The usage folder must contain only real directories in its path.'
        }
    }
    $folder.FullName
}

function Assert-ClipUsageFile {
    param([string] $Path)

    if ([IO.Path]::Exists($Path) -or [IO.FileInfo]::new($Path).LinkTarget) {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item -isnot [IO.FileInfo] -or $item.LinkType -or
            ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (-not $IsWindows -and $item.UnixStat.ItemType -ne 'File')) {
            throw 'Use a regular file for the usage log. Links are unsafe.'
        }
    }
}

function Add-ClipUsageLine {
    param([string] $Folder, [System.Collections.IDictionary] $Row)

    $null = [IO.Directory]::CreateDirectory($Folder)
    $path = [IO.Path]::Combine($Folder, "usage-$($Row.Time.Substring(0, 7)).jsonl")
    Assert-ClipUsageFile $path
    $json = ConvertTo-Json -InputObject $Row -Compress
    $stream = [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'Read')
    try {
        if ($stream.Length) {
            $stream.Position = $stream.Length - 1
            $last = $stream.ReadByte()
            # A stop can leave a complete object without a newline, or a partial object.
            if ($last -eq [byte][char]'}') {
                $stream.WriteByte(10)
            }
            elseif ($last -ne 10) {
                $start = $stream.Length
                while ($start -gt 0) {
                    $stream.Position = $start - 1
                    if ($stream.ReadByte() -eq 10) { break }
                    $start--
                }
                $stream.Position = $start
                if ($stream.ReadByte() -ne [byte][char]'{') {
                    throw 'The usage log ends with unknown data. Restore it before the next run.'
                }
                $stream.SetLength($start)
            }
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes("$json`n")
        $stream.Write($bytes, 0, $bytes.Length)
    }
    finally {
        $stream.Dispose()
    }
}

function Read-ClipUsage {
    param([string] $Folder, [switch] $TapsOnly)

    if (-not [IO.Directory]::Exists($Folder)) { return }
    $files = [IO.Directory]::EnumerateFileSystemEntries($Folder, 'usage-????-??.jsonl')
    foreach ($path in ($files | Sort-Object)) {
        if ([IO.Path]::GetFileName($path) -notmatch '^usage-[0-9]{4}-[0-9]{2}\.jsonl$') { continue }
        Assert-ClipUsageFile $path
        $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        $reader = [IO.StreamReader]::new($stream)
        try { $text = $reader.ReadToEnd() }
        finally { $reader.Dispose() }
        if (-not $text.EndsWith("`n") -and -not $text.EndsWith('}')) {
            $text = $text.Substring(0, $text.LastIndexOf("`n") + 1)
        }
        foreach ($line in $text.Split("`n", [StringSplitOptions]::RemoveEmptyEntries)) {
            if ($TapsOnly -and -not $line.Contains('"EventId"')) { continue }
            ConvertFrom-Json -InputObject $line -AsHashtable -ErrorAction Stop
        }
    }
}

function Write-ClipUsage {
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Config,
        [Parameter(Mandatory)] [ValidateSet('PC', 'Service')] [string] $Role,
        [Parameter(Mandatory)] [string] $Step,
        [Parameter(Mandatory)] [string] $Result,
        [System.Collections.IDictionary] $Raw,
        [System.Collections.IDictionary] $Candidate,
        [System.Collections.IDictionary] $Metrics,
        [double] $Seconds
    )

    $Raw ??= @{}
    $Candidate ??= @{}
    $Metrics ??= @{}
    $failure = $Step -eq 'Judge' -and $Result -eq 'Failed'
    $size = if ($Step -in 'Review', 'Queue', 'Discard') { $Candidate['ShareSize'] } else { $Raw['Size'] }
    $row = [ordered]@{
        Time = [DateTimeOffset]::Now.ToString('o')
        Role = $Role
        Step = $Step
        Result = $Result
        Seconds = $Seconds
        Game = Get-ClipUsageHash $Raw['Game']
        RawId = Get-ClipUsageHash $Raw['Id']
        CandidateId = Get-ClipUsageHash $Candidate['Id']
        LengthSeconds = [double]$Candidate['End'] - [double]$Candidate['Start']
        Size = [long]($Metrics['Size'] ?? $size)
        Stocked = if ($Step -eq 'Queue') { $Metrics['Stocked'] }
        Candidates = ($Raw['Candidates'] ?? @()).Count
        InputTokens = if (!$failure -or $null -ne $Metrics['InputTokens']) { [long]$Metrics['InputTokens'] }
        OutputTokens = if (!$failure -or $null -ne $Metrics['OutputTokens']) { [long]$Metrics['OutputTokens'] }
        CostUsd = if (!$failure -or $null -ne $Metrics['CostUsd']) { ConvertTo-ClipCost $Metrics['CostUsd'] }
        OverTokenBudget = [bool]$Metrics['OverTokenBudget']
        Pending = if ($null -ne $Metrics['Pending']) { [int]$Metrics['Pending'] }
        Scoped = [bool]$Metrics['Scoped']
    }
    Add-ClipUsageLine (Get-ClipUsageFolder $Config) $row
}

function Write-ClipTapUsage {
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Config,
        [Parameter(Mandatory)] [ValidateSet('PC', 'Service')] [string] $Role,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Events
    )

    if (-not $Events.Count) { return }
    $folder = Get-ClipUsageFolder $Config
    $seen = [Collections.Generic.HashSet[string]]::new()
    Read-ClipUsage $folder -TapsOnly | ForEach-Object { $null = $seen.Add($_.EventId) }
    $kinds = 'Post', 'Drop', 'Take', 'Skip', 'Process', 'ProcessAll', 'Caption', 'Keep', 'Remove', 'Archive'
    foreach ($tap in $Events) {
        if (-not $tap.Id) { throw 'Each tap needs an ID.' }
        $id = Get-ClipUsageHash $tap.Id
        if (-not $seen.Add($id)) { continue }
        $row = [ordered]@{
            Time = ([DateTimeOffset]$tap.Time).ToString('o')
            Role = $Role
            Step = 'Tap'
            Result = if ($tap.Kind -cin $kinds) { $tap.Kind } else { 'Other' }
            Game = Get-ClipUsageHash $tap.Game
            EventId = $id
            DelaySeconds = [double]$tap.DelaySeconds
            LengthSeconds = [double]$tap.LengthSeconds
        }
        Add-ClipUsageLine $folder $row
    }
}

function Get-ClipUsageReport {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Config)

    $ErrorActionPreference = 'Stop'
    $cap = ($Config['Judge'] ?? @{})['MaxBudgetUsd']
    $report = @{
        Games = @{}
        ClipLengths = @{}
        Raws = @{}
        CostByDay = @{}
        StageSeconds = @{}
        Pending = 0
        IncompleteUsage = 0
        LongEstimateUsd = if ($null -ne $cap) { ConvertTo-ClipCost $cap }
    }
    $clips = 0
    Read-ClipUsage (Get-ClipUsageFolder $Config) | ForEach-Object {
        $row = $_
        if ($row.Step -eq 'Tap') {
            if ($row.Result -notin 'Post', 'Drop') { return }
            $game = $report.Games[$row.Game] ??= @{ Post = 0; Drop = 0 }
            $game[$row.Result]++
            if ($row.LengthSeconds -gt 0) {
                $length = $report.ClipLengths[[string]$row.LengthSeconds] ??= @{ Count = 0 }
                $length.Count++
                $clips++
            }
            return
        }

        $report.StageSeconds[$row.Step] += [double]$row.Seconds
        if ($row.Step -eq 'Judge' -and ($null -eq $row.CostUsd -or
            $null -eq $row.InputTokens -or $null -eq $row.OutputTokens)) {
            $report.IncompleteUsage++
        }
        $day = $row.Time.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
        $cost = ConvertTo-ClipCost $row.CostUsd
        $report.CostByDay[$day] += $cost
        if ($row.RawId) {
            $raw = $report.Raws[$row.RawId] ??= @{ Candidates = 0; CostUsd = 0D }
            $raw.CostUsd += $cost
            if ($row.Step -eq 'Judge') { $raw.Candidates = $row.Candidates }
        }
        if ($row.Step -eq 'Run' -and $row.Role -eq 'PC' -and !$row['Scoped'] -and $null -ne $row.Pending) {
            $report.Pending = $row.Pending
        }
    }
    foreach ($game in $report.Games.Values) {
        $game.PostRate = $game.Post / ($game.Post + $game.Drop)
    }
    foreach ($length in $report.ClipLengths.Values) {
        $length.Share = $length.Count / $clips
    }
    $report
}
