#requires -Version 7.4
using namespace System.Collections
using namespace System.Globalization
using namespace System.IO
using namespace System.Text
using namespace System.Text.Json

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

function Assert-JudgeNumber {
    param ($Value, [switch] $AllowZero, [switch] $Integer)

    if (($Value -isnot [int] -and $Value -isnot [long] -and $Value -isnot [double] -and
            $Value -isnot [decimal] -and $Value -isnot [single]) -or
        ![double]::IsFinite($Value) -or $Value -lt 0 -or (!$AllowZero -and $Value -eq 0) -or
        ($Integer -and ($Value -gt [int]::MaxValue -or $Value % 1 -ne 0))) {
        throw 'Invalid numeric input for the judge.'
    }
}

function ConvertTo-JudgeDecimal {
    param ($Value)

    # Keep the JSON number across runtimes that convert a binary fraction at full precision.
    return [decimal]::Parse([string] $Value, [NumberStyles]::Float, [CultureInfo]::InvariantCulture)
}

function Assert-JudgeGame {
    param ($Game)

    if ($Game -isnot [string] -or [string]::IsNullOrWhiteSpace($Game) -or
        $Game -ne $Game.Trim() -or $Game -match '[<>:"/\\|?*]|\.\z' -or (Test-JudgeControl $Game) -or
        $Game -match '^(CON|AUX|NUL|PRN|(?:COM|LPT)[1-9\u00B9\u00B2\u00B3]) *(?:\.|$)') {
        throw 'Use one safe library name for the game.'
    }
}

function Test-JudgeControl {
    param ([string] $Text)

    return $Text -match '^[\s\p{Cf}]*$|[\p{Cc}\p{Zl}\p{Zp}\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069]'
}

function Assert-JudgeInput {
    param ([IDictionary] $Raw, [IDictionary] $Judge)

    Assert-JudgeGame $Raw.Game
    Assert-JudgeNumber $Raw.Duration
    if ($Raw.Id -isnot [string] -or [string]::IsNullOrWhiteSpace($Raw.Id)) {
        throw 'The judge needs a recording ID.'
    }
    foreach ($key in 'MaxCandidates', 'MaxReasonLength', 'MaxCaptionLength', 'MaxTagLength') {
        Assert-JudgeNumber $Judge[$key] -Integer
    }
    Assert-JudgeNumber $Judge.MaxTags -AllowZero -Integer
    Assert-JudgeNumber $Judge.MinSeconds
    Assert-JudgeNumber $Judge.MaxSeconds
    if ($Judge.MinSeconds -gt $Judge.MaxSeconds) {
        throw 'The minimum clip length exceeds the maximum.'
    }
}

function Get-JudgeSchema {
    param ([IDictionary] $Judge)

    $fields = [ordered]@{
        Start   = @{ type = 'number'; minimum = 0 }
        End     = @{ type = 'number'; minimum = 0 }
        Score   = @{ type = 'number'; minimum = 0; maximum = 1 }
        Reason  = @{ type = 'string'; minLength = 1; maxLength = $Judge.MaxReasonLength }
        Game    = @{ type = 'string'; minLength = 1 }
        Caption = @{ type = 'string'; minLength = 1; maxLength = $Judge.MaxCaptionLength }
        Tags    = @{
            type = 'array'
            maxItems = $Judge.MaxTags
            items = @{ type = 'string'; minLength = 1; maxLength = $Judge.MaxTagLength }
        }
    }
    $item = @{
        type = 'object'
        properties = $fields
        required = [string[]] $fields.Keys
        additionalProperties = $false
    }
    $schema = @{
        type = 'object'
        properties = @{ Candidates = @{ type = 'array'; maxItems = $Judge.MaxCandidates; items = $item } }
        required = @('Candidates')
        additionalProperties = $false
    }
    ConvertTo-Json -InputObject $schema -Depth 10 -Compress
}

function Get-JudgeObject {
    param ([JsonElement] $Element)

    # Reject duplicate fields before a lookup can hide the first value.
    $fields = [Collections.Generic.Dictionary[string, JsonElement]]::new([StringComparer]::Ordinal)
    foreach ($property in $Element.EnumerateObject()) {
        $fields.Add($property.Name, $property.Value)
    }
    return $fields
}

function Get-JudgeDecimal {
    param ([JsonElement] $Element)

    # Reject a rounded value that could move a time or a score inside its limit.
    $number = $Element.GetDecimal()
    $mantissa = ($Element.GetRawText() -split '[Ee]')[0]
    $digits = $mantissa.Replace('.', '').Trim('-0')
    if ($digits -cne $number.ToString([CultureInfo]::InvariantCulture).Replace('.', '').Trim('-0')) {
        throw 'A judge number exceeds decimal precision.'
    }
    return $number
}

function Test-JudgeTag {
    param ([string] $Text, [switch] $Prefix)

    $hasLetter = $false
    foreach ($rune in $Text.EnumerateRunes()) {
        if ([Rune]::IsLetter($rune)) { $hasLetter = $true }
        elseif (![Rune]::IsDigit($rune) -and $rune.Value -ne [int][char]'_') {
            if ($Prefix) { break }
            return $false
        }
    }
    return $hasLetter
}

function Get-JudgeCandidate {
    param ([JsonElement] $Element, [IDictionary] $Raw, [IDictionary] $Judge)

    $fields = Get-JudgeObject $Element
    $start = Get-JudgeDecimal $fields.Start
    $end = Get-JudgeDecimal $fields.End
    $length = $end - $start
    if ($start -lt 0 -or $end -gt (ConvertTo-JudgeDecimal $Raw.Duration) -or
        $length -lt (ConvertTo-JudgeDecimal $Judge.MinSeconds) -or
        $length -gt (ConvertTo-JudgeDecimal $Judge.MaxSeconds) -or
        !$Raw.Game.Equals($fields.Game.GetString(), [StringComparison]::Ordinal)) {
        throw 'Invalid interval or game.'
    }

    $reason = $fields.Reason.GetString()
    $caption = $fields.Caption.GetString()
    foreach ($text in $reason, $caption) {
        if ([string]::IsNullOrWhiteSpace($text) -or (Test-JudgeControl $text)) {
            throw 'Invalid candidate text.'
        }
    }
    if ($caption -match '(?:@\w+|(?:https?://|www\.|(?:[a-z0-9-]+\.)+[a-z]{2,}/)\S+)') {
        throw 'Keep links and mentions out of the caption.'
    }
    foreach ($suffix in $caption.Split('#') | Select-Object -Skip 1) {
        if (Test-JudgeTag $suffix -Prefix) { throw 'Keep hashtags out of the caption.' }
    }
    $tags = @(foreach ($entry in $fields.Tags.EnumerateArray()) {
        $tag = $entry.GetString()
        if (!(Test-JudgeTag $tag)) { throw 'Invalid tag.' }
        $tag
    })

    $key = [string]::Format([CultureInfo]::InvariantCulture, '{0}|{1:G29}|{2:G29}', $Raw.Id, $start, $end)
    $hash = [Security.Cryptography.SHA256]::HashData([Encoding]::UTF8.GetBytes($key))
    return @{
        Id = [Convert]::ToHexString($hash, 0, 8).ToLowerInvariant()
        Start = $start
        End = $end
        Score = Get-JudgeDecimal $fields.Score
        Reason = $reason
        Game = $Raw.Game
        Caption = $caption
        Tags = $tags
        Decision = 'Pending'
        Actor = $null
        SharePath = $null
        TrimPath = $null
    }
}

function Get-JudgeResult {
    param ([string] $Status, [array] $Candidates = @())

    return @{
        Status = $Status
        Candidates = $Candidates
        CostUsd = 0
        InputTokens = 0
        OutputTokens = 0
        OverTokenBudget = $false
    }
}

function ConvertFrom-ClipJudgeResult {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Json,
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [Parameter(Mandatory)] [IDictionary] $Config
    )

    $ErrorActionPreference = 'Stop'
    Assert-JudgeInput $Raw $Config.Judge
    $schema = Get-JudgeSchema $Config.Judge
    $document = $null
    try {
        $document = [JsonDocument]::Parse($Json, [JsonDocumentOptions]::new())
        if (!(Test-Json -Json $Json -Schema $schema -ErrorAction Stop)) {
            throw 'The answer does not match the candidate schema.'
        }
        $root = Get-JudgeObject $document.RootElement
        $seen = @{}
        $items = @(foreach ($element in $root.Candidates.EnumerateArray()) {
            $candidate = Get-JudgeCandidate $element $Raw $Config.Judge
            $seen.Add($candidate.Id, $true)
            $candidate
        })
    }
    catch {
        throw 'Invalid judge result.'
    }
    finally {
        if ($null -ne $document) { $document.Dispose() }
    }

    if (!$items.Count) { return Get-JudgeResult 'NothingFound' }
    return Get-JudgeResult 'Ready' $items
}

function Assert-JudgeLocalPath {
    param ([string] $Path, [switch] $OutsideGit)

    if (![Path]::IsPathFullyQualified($Path) -or $Path -match '^[\\/]{2}') {
        throw 'Use an absolute local path for the judge.'
    }
    for ($item = [DirectoryInfo]::new($Path); $null -ne $item; $item = $item.Parent) {
        if ($null -ne $item.LinkTarget -or
            ($item.Exists -and ($item.Attributes -band [FileAttributes]::ReparsePoint))) {
            throw 'The judge cannot use linked files or folders.'
        }
        if ($OutsideGit) {
            $marker = [Path]::Combine($item.FullName, '.git')
            if ($item.Name -eq '.git' -or [File]::Exists($marker) -or [Directory]::Exists($marker)) {
                throw 'Keep judge data outside Git.'
            }
        }
    }
}

function Get-JudgeTastePath {
    param ([string] $Game, [IDictionary] $Config)

    Assert-JudgeGame $Game
    $path = [Path]::Combine($Config.Setup.Paths.Taste, "$Game.md")
    Assert-JudgeLocalPath $path -OutsideGit
    return $path
}

function Initialize-ClipTaste {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)] [string] $Game,
        [Parameter(Mandatory)] [IDictionary] $Config
    )

    $ErrorActionPreference = 'Stop'
    $path = Get-JudgeTastePath $Game $Config
    $created = $false
    if (![File]::Exists($path) -and $PSCmdlet.ShouldProcess('Game guidance', 'Create')) {
        $null = [Directory]::CreateDirectory($Config.Setup.Paths.Taste)
        $file = [File]::Open($path, [FileMode]::CreateNew, [FileAccess]::Write, [FileShare]::None)
        try {
            $file.Write([Encoding]::UTF8.GetBytes($Config.Judge.TasteTemplate))
            $created = $true
        }
        finally { $file.Dispose() }
    }
    return @{ Created = $created; Path = $path }
}

function Get-JudgeTaste {
    param ([string] $Game, [IDictionary] $Config)

    $path = Get-JudgeTastePath $Game $Config
    if (![File]::Exists($path)) { return '' }
    if ([FileInfo]::new($path).Length -gt $Config.Judge.MaxTasteBytes) {
        throw 'The game guidance exceeds the size limit.'
    }
    return [File]::ReadAllText($path, [UTF8Encoding]::new($false, $true))
}

function Get-JudgeExecutable {
    param ([string] $Executable)

    if ([Path]::IsPathFullyQualified($Executable)) {
        if (![File]::Exists($Executable)) { throw 'The configured program is missing.' }
        $path = $Executable
    }
    elseif ($Executable -match '\A[a-z0-9_+.-]+\z') {
        try {
            $app = Get-Command -Name $Executable -CommandType Application -ErrorAction Stop | Select-Object -First 1
            $path = $app.Source
        }
        catch [Management.Automation.CommandNotFoundException] {
            throw 'The configured program is missing.'
        }
    }
    else { throw 'Use a program name or an absolute executable path.' }
    if ($IsWindows -and [Path]::GetExtension($path) -in '.bat', '.cmd') {
        throw 'Use a native executable or a PowerShell script for the judge.'
    }
    return $path
}

function Invoke-JudgeProcess {
    param (
        [string] $Executable,
        [string[]] $Arguments,
        [string] $Directory,
        [int] $TimeoutSeconds,
        [string] $InputLine,
        [ValidateSet('FFmpeg', 'FFprobe', 'Claude', 'Program')] [string] $Role = 'Program'
    )

    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = $Directory
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardInputEncoding = [UTF8Encoding]::new($false)
    $info.StandardOutputEncoding = [Encoding]::UTF8
    $info.FileName = Get-JudgeExecutable $Executable

    if ($info.FileName.EndsWith('.ps1', [StringComparison]::OrdinalIgnoreCase)) {
        $Arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $info.FileName) + $Arguments
        $info.FileName = [Path]::Combine($PSHOME, ($IsWindows ? 'pwsh.exe' : 'pwsh'))
    }
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    if ($Role -eq 'Claude') {
        # Use the normal login and keep alternate providers and inherited hooks out of the run.
        foreach ($key in @($info.Environment.Keys)) {
            if ($key -match '^(ANTHROPIC_|CLAUDE|MCP_|AWS_|BEDROCK_|GOOGLE_|AZURE_|NODE_OPTIONS$|BASH_ENV$)') {
                $null = $info.Environment.Remove($key)
            }
        }
        $info.Environment['CLAUDE_CODE_DISABLE_AUTO_MEMORY'] = '1'
        $info.Environment['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC'] = '1'
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    $started = $false
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    try {
        $started = $process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.BaseStream.CopyToAsync([Stream]::Null)
        if ($InputLine) {
            $process.StandardInput.WriteLineAsync($InputLine).Wait($deadline.Token)
        }
        $process.StandardInput.Close()
        $pending = [Threading.Tasks.Task[]] @($process.WaitForExitAsync(), $stdout, $stderr)
        [Threading.Tasks.Task]::WaitAll($pending, $deadline.Token)
        return @{ ExitCode = $process.ExitCode; StdOut = $stdout.Result }
    }
    catch {
        if ($deadline.IsCancellationRequested) { throw "$Role timed out." }
        if (!$started) { throw "$Role failed to start." }
        throw "$Role closed a stream before the request finished."
    }
    finally {
        if ($started -and !$process.HasExited) {
            $process.Kill($true)
            $process.WaitForExit()
        }
        $deadline.Dispose()
        $process.Dispose()
    }
}

function Assert-JudgeGuard {
    param ([scriptblock] $Guard)

    if ($null -eq $Guard) { return }
    $decision = @(& $Guard)
    if ($decision.Count -ne 1 -or $decision[0] -isnot [bool] -or !$decision[0]) {
        throw [OperationCanceledException]::new('Judge work is paused.')
    }
}

function Invoke-JudgeFFmpeg {
    param([hashtable]$Run, [string[]]$Arguments)

    $options = @('-nostdin', '-n', '-v', 'error', '-xerror', '-filter_threads', $Run.Threads,
        '-threads', $Run.Threads, '-protocol_whitelist', 'file')
    Assert-JudgeGuard $Run.Guard
    $result = Invoke-JudgeProcess -Executable $Run.Tools.FFmpeg -Arguments ($options + $Arguments) `
        -Directory $Run.Directory -TimeoutSeconds $Run.Timeout -Role FFmpeg
    if ($result.ExitCode -ne 0) { throw 'FFmpeg failed to prepare the recording.' }
    if ($result.StdOut) { $result.StdOut }
}

function Get-JudgeLevel {
    param([hashtable]$Run, [string]$Path, [int]$Track)

    $filter = 'aresample=8000:async=1:first_pts=0,aformat=sample_fmts=s16:channel_layouts=mono,' +
        'asetnsamples=n=8000:p=0,astats=metadata=1:reset=1:measure_perchannel=none:measure_overall=RMS_level,' +
        'ametadata=print:key=lavfi.astats.Overall.RMS_level:file=-'
    $data = Invoke-JudgeFFmpeg $Run @('-t', "$($Run.Duration)", '-i', $Path,
        '-map', "0:a:$Track", '-af', $filter, '-f', 'null', '-')
    foreach ($line in $data -split '\r?\n') {
        if ($line -match '^lavfi\.astats\.Overall\.RMS_level=(.+)$') {
            # One sample unit in 16-bit audio sets the floor for silence.
            if ($Matches[1] -eq '-inf') { -90.3 }
            else { [math]::Max(-90.3, [math]::Round([double]$Matches[1], 1)) }
        }
    }
}

function Get-JudgeZoomStart {
    param([double[]]$Mic, [double]$Duration, [int]$Length, [int]$Count)

    $tail = [math]::Max(0.0, $Duration - $Length)
    if ($tail -eq 0 -or !$Mic.Count -or !$Count) { return $tail }
    $sorted = @($Mic | Sort-Object)
    $mid = [math]::Floor($Mic.Count / 2)
    $median = ($sorted[$mid] + $sorted[$Mic.Count - 1 - $mid]) / 2

    # Sum the parts above the median. Integer units keep equal scores tied.
    $sum = [long[]]::new($Mic.Count + 1)
    for ($i = 0; $i -lt $Mic.Count; $i++) {
        $sum[$i + 1] = $sum[$i] + [math]::Max(0, [int](20 * ($Mic[$i] - $median)))
    }
    # The last sheet already covers these sounds. Score only the earlier peaks.
    $cutoff = [math]::Min([int][math]::Floor($tail), $Mic.Count)
    $windows = for ($i = 0; $i -lt $cutoff; $i++) {
        $score = $sum[[math]::Min($i + $Length, $cutoff)] - $sum[$i]
        if ($score -gt 0) { @{ Start = $i; Score = $score } }
    }
    $starts = @()
    foreach ($window in $windows | Sort-Object -Property Score -Descending -Stable) {
        if ($starts.Where({ [math]::Abs($window.Start - $_) -lt $Length }, 'First').Count) { continue }
        $starts += $window.Start
        $window.Start
        if ($starts.Count -eq $Count) { break }
    }
    $tail
}

function Get-JudgeFrameFilter {
    param([int]$Width, [int]$Height)

    # Use the display aspect ratio even when the source has rectangular pixels.
    "scale='trunc(min($Width,$Height*dar)/2)*2':'trunc(min($Height,$Width/dar)/2)*2'," +
        "setsar=1,pad=${Width}:${Height}:(ow-iw)/2:(oh-ih)/2"
}

function Invoke-JudgeSheet {
    param([hashtable]$Run, [string]$Kind, [double]$Start = 0, [int]$Index = 0)

    $e = $Run.Evidence
    if ($Kind -eq 'Overview') {
        $columns = $e.OverviewColumns
        $rows = $e.OverviewRows
        $cells = $columns * $rows
        $step = [math]::Max([double]$e.OverviewSeconds, [math]::Ceiling($Run.Duration / ($cells * $e.MaxOverviewSheets)))
        $count = [math]::Ceiling($Run.Duration / ($cells * $step))
        $fit = Get-JudgeFrameFilter $e.OverviewWidth $e.OverviewHeight
    }
    else {
        $columns = $rows = $e.ZoomGrid
        $step = [math]::Max(1 / $e.ProxyFps, [math]::Min($Run.Duration, $e.ZoomSeconds) / ($columns * $rows))
        $count = 1
        $fit = Get-JudgeFrameFilter $e.ZoomWidth $e.ZoomHeight
    }
    $name = "$Kind-$Index"
    $filter = "fps=1/${step}:start_time=0:round=up,$fit,tile=${columns}x$rows"
    $null = Invoke-JudgeFFmpeg $Run @('-ss', "$Start", '-i', 'proxy.mp4', '-vf', $filter,
        '-frames:v', $count, '-fps_mode', 'passthrough', '-threads', $Run.Threads, '-q:v', '3', "$name-%d.jpg")
    for ($i = 0; $i -lt $count; $i++) {
        $path = Join-Path $Run.Directory "$name-$($i + 1).jpg"
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw 'FFmpeg did not create a sheet.' }
        @{
            Path = $path; Start = $Start + $i * $step * $columns * $rows
            Step = $step; Columns = $columns; Rows = $rows; Kind = $Kind
        }
    }
}

function Get-JudgeVideoEnd {
    param ([IDictionary] $Video, [IDictionary] $Format)

    if ($null -ne $Video['duration']) {
        $origin = [double] ($Format['start_time'] ?? 0)
        $start = [double] ($Video['start_time'] ?? $origin)
        return [double] $Video.duration + [math]::Max(0.0, $start - $origin)
    }

    # The format duration already includes any delay before the first frame.
    $end = [double] $Format['duration']
    if ($Video['tags'] -and $Video.tags['DURATION'] -match '^(\d+):([0-5]\d):([0-5]\d(?:\.\d+)?)$') {
        # A Matroska tag can give a shorter end. Convert the sum only once.
        $seconds = 3600d * [decimal]$Matches[1] + 60d * [decimal]$Matches[2] + [decimal]$Matches[3]
        $end = [math]::Min($end, [double][string]$seconds)
    }
    return $end
}

function Invoke-JudgeEvidencePreparation {
    param([IDictionary]$Raw, [IDictionary]$Config, [string]$Directory, [scriptblock]$Guard)

    $e = $Config.Judge.Evidence
    $run = @{
        Directory = $Directory; Tools = $Config.Setup.Tools
        Guard = $Guard
        Threads = $e.Threads; Timeout = $Config.Judge.ToolTimeoutSeconds; Evidence = $e
    }
    $probe = Invoke-JudgeProcess -Executable $run.Tools.FFprobe -Directory $Directory -TimeoutSeconds $run.Timeout `
        -Role FFprobe -Arguments @('-v', 'error', '-protocol_whitelist', 'file', '-show_entries',
        'stream=codec_type,duration,start_time:stream_disposition=attached_pic:stream_tags=duration:format=duration,start_time',
        '-of', 'json', '-i', $Raw.Path)
    if ($probe.ExitCode -ne 0) { throw 'FFprobe could not read the recording.' }
    $info = $probe.StdOut | ConvertFrom-Json -AsHashtable
    $video = $info.streams | Where-Object { $_.codec_type -eq 'video' -and !$_.disposition.attached_pic } | Select-Object -First 1
    if (!$video) { throw 'The recording has no video.' }
    $duration = Get-JudgeVideoEnd $video ($info['format'] ?? @{})
    if (![double]::IsFinite($duration) -or $duration -le 0) { throw 'The video duration must be positive.' }
    if ($duration -gt [double] $Raw.Duration) {
        throw 'The video exceeds its approved duration. Refresh the recording before another run.'
    }
    $run.Duration = $duration

    $fit = Get-JudgeFrameFilter $e.ProxyWidth $e.ProxyHeight
    $null = Invoke-JudgeFFmpeg $run @('-i', $Raw.Path, '-map', '0:V:0', '-an', '-map_metadata', '-1', '-map_chapters', '-1',
        '-vf', "fps=$($e.ProxyFps):start_time=0:round=up,$fit", '-threads', $e.Threads, '-c:v', 'libx264',
        '-preset', 'veryfast', '-pix_fmt', 'yuv420p', 'proxy.mp4')

    $tracks = @($info.streams | Where-Object codec_type -EQ 'audio').Count
    $game = @(if ($e.GameTrack -lt $tracks) { Get-JudgeLevel $run $Raw.Path $e.GameTrack })
    $mic = @(if ($e.MicTrack -lt $tracks) { Get-JudgeLevel $run $Raw.Path $e.MicTrack })
    $levels = for ($i = 0; $i -lt $duration; $i++) {
        $g = if ($i -lt $game.Count) { $game[$i] }
        $m = if ($i -lt $mic.Count) { $mic[$i] }
        "$i,$g,$m"
    }

    $sheets = @(Invoke-JudgeSheet $run Overview)
    $index = 0
    foreach ($start in Get-JudgeZoomStart $mic $duration $e.ZoomSeconds $e.MicWindows) {
        $sheets += Invoke-JudgeSheet $run Zoom $start $index
        $index++
    }
    @{ Duration = $duration; Levels = (@('second,game_dbfs,mic_dbfs') + $levels) -join "`n"; Sheets = $sheets }
}

function Assert-JudgeConfiguration {
    param ([IDictionary] $Judge)

    foreach ($key in 'MaxTurns', 'TokenBudget', 'ToolTimeoutSeconds', 'TargetCandidates', 'MaxTasteBytes') {
        Assert-JudgeNumber $Judge[$key] -Integer
    }
    foreach ($key in 'MaxBudgetUsd', 'DailyBudgetUsd') {
        Assert-JudgeNumber $Judge[$key] -AllowZero
    }
    if ([long] $Judge.ToolTimeoutSeconds * 1000 -ge [uint32]::MaxValue) {
        throw 'The program timeout exceeds the timer range.'
    }
    Assert-JudgeNumber $Judge.PreferredMinSeconds
    Assert-JudgeNumber $Judge.PreferredMaxSeconds
    if ($Judge.Model -isnot [string] -or $Judge.Model -notmatch '\A[a-z0-9][a-z0-9._-]*\z' -or
        $Judge.CaptionLanguage -isnot [string] -or [string]::IsNullOrWhiteSpace($Judge.CaptionLanguage) -or
        $Judge.PreferredMinSeconds -gt $Judge.PreferredMaxSeconds) {
        throw 'Invalid judge model, language or preferred length.'
    }
    $options = $Judge.Evidence
    foreach ($key in 'ProxyWidth', 'ProxyHeight', 'ProxyFps', 'OverviewWidth', 'OverviewHeight',
        'OverviewSeconds', 'OverviewColumns', 'OverviewRows', 'ZoomWidth', 'ZoomHeight',
        'ZoomSeconds', 'ZoomGrid', 'MaxOverviewSheets', 'Threads') {
        Assert-JudgeNumber $options[$key] -Integer
    }
    foreach ($key in 'MicWindows', 'GameTrack', 'MicTrack') {
        Assert-JudgeNumber $options[$key] -Integer -AllowZero
    }
    if ($options.GameTrack -eq $options.MicTrack) {
        throw 'Select separate game and microphone tracks.'
    }
}

function Get-JudgeMessage {
    param ([IDictionary] $Evidence, [IDictionary] $Raw, [IDictionary] $Config, [string] $Directory)

    $options = $Config.Judge
    $sheets = @(foreach ($sheet in $Evidence.Sheets) {
        @{
            Start = $sheet.Start
            Step = $sheet.Step
            Columns = $sheet.Columns
            Rows = $sheet.Rows
            Kind = $sheet.Kind
        }
    })
    $details = @{
        Game = $Raw.Game
        Duration = $Raw.Duration
        Guidance = Get-JudgeTaste $Raw.Game $Config
        Levels = $Evidence.Levels
        Sheets = $sheets
        CaptionLanguage = $options.CaptionLanguage
        TargetCandidates = [math]::Min([int] $options.TargetCandidates, [int] $options.MaxCandidates)
        MaxCandidates = $options.MaxCandidates
        MinSeconds = $options.MinSeconds
        MaxSeconds = $options.MaxSeconds
        PreferredMinSeconds = $options.PreferredMinSeconds
        PreferredMaxSeconds = $options.PreferredMaxSeconds
    }
    $text = ConvertTo-Json -InputObject $details -Depth 6 -Compress
    $blocks = @(
        # Keep file mentions in untrusted guidance out of the CLI parser.
        @{ type = 'text'; text = $text.Replace('@', '\u0040') }
        foreach ($sheet in $Evidence.Sheets) {
            $file = [FileInfo]::new($sheet.Path)
            if ($file.DirectoryName -cne [Path]::GetFullPath($Directory) -or
                $file.Extension -ne '.jpg' -or $file.LinkTarget -or !$file.Length) {
                throw 'Expected a local contact sheet.'
            }
            $data = [Convert]::ToBase64String([File]::ReadAllBytes($file.FullName))
            @{ type = 'image'; source = @{ type = 'base64'; media_type = 'image/jpeg'; data = $data } }
        }
    )
    if ($blocks.Count -lt 2) { throw 'No judge images were available.' }
    $user = @{
        type = 'user'
        message = @{ role = 'user'; content = $blocks }
        parent_tool_use_id = $null
    }
    ConvertTo-Json -InputObject $user -Depth 6 -Compress
}

function Get-JudgeArgumentList {
    param ([IDictionary] $Judge, [decimal] $Limit)

    $path = [Path]::Combine($PSScriptRoot, '../../.claude/skills/clip-judge/SKILL.md')
    $skill = [File]::ReadAllText($path) -replace '(?s)\A---\r?\n.*?\r?\n---\r?\n', ''
    if ([string]::IsNullOrWhiteSpace($skill)) { throw 'The judge needs a skill prompt.' }
    return @(
        '-p', '--model', $Judge.Model,
        '--restricted', '--tools', '', '--disallowedTools', 'mcp__*',
        '--permission-mode', 'dontAsk', '--permission-prompts', 'none',
        '--strict-mcp-config', '--mcp-config', '{"mcpServers":{}}',
        '--disable-slash-commands', '--no-chrome', '--no-session-persistence',
        '--settings', '{"disableAllHooks":true,"autoMemoryEnabled":false,"claudeMdExcludes":["**/*"]}',
        '--system-prompt', $skill,
        '--max-budget-usd', $Limit.ToString('0.############################', [CultureInfo]::InvariantCulture),
        '--max-turns', [string] $Judge.MaxTurns,
        '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose',
        '--json-schema', (Get-JudgeSchema $Judge)
    )
}

function Get-JudgeAllowance {
    param ([string] $Root, [IDictionary] $Judge)

    $now = [DateTimeOffset] (Get-Date -AsUTC)
    $day = $now.ToString('yyyy-MM-dd', [CultureInfo]::InvariantCulture)
    $folder = [Path]::Combine($Root, 'usage', $day)
    Assert-JudgeLocalPath $folder -OutsideGit
    $null = [Directory]::CreateDirectory($folder)
    $remaining = ConvertTo-JudgeDecimal $Judge.DailyBudgetUsd
    foreach ($path in [Directory]::EnumerateFiles($folder, '*.json')) {
        Assert-JudgeLocalPath $path
        $doc = $null
        try {
            $doc = [JsonDocument]::Parse([File]::ReadAllText($path), [JsonDocumentOptions]::new())
            $charge = Get-JudgeObject $doc.RootElement
            $amount = $charge.CostUsd.GetDecimal()
            if ($amount -lt 0) { throw 'Invalid charge.' }
            $remaining -= $amount
        }
        catch {
            throw 'Cannot read the daily judge ledger. Repair it before another run.'
        }
        finally {
            if ($null -ne $doc) { $doc.Dispose() }
        }
    }
    return @{
        At = $now.ToString('o', [CultureInfo]::InvariantCulture)
        Directory = $folder
        Limit = [math]::Min((ConvertTo-JudgeDecimal $Judge.MaxBudgetUsd), $remaining)
    }
}

function Write-JudgeCharge {
    param ([string] $Path, [IDictionary] $Record, [switch] $Update)

    $temp = "$Path.partial"
    $json = ConvertTo-Json -InputObject $Record -Compress
    try {
        $file = [File]::Open($temp, [FileMode]::CreateNew, [FileAccess]::Write, [FileShare]::None)
        try {
            $file.Write([Encoding]::UTF8.GetBytes($json))
            $file.Flush($true)
        }
        finally { $file.Dispose() }
        [File]::Move($temp, $Path, $Update.IsPresent)
    }
    catch {
        throw 'Cannot save the judge usage record.'
    }
}

function Read-JudgeResponse {
    param ([string] $OutputText)

    $reply = $null
    foreach ($line in $OutputText -split '\r?\n') {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $doc = $null
        try {
            $doc = [JsonDocument]::Parse($line, [JsonDocumentOptions]::new())
            $frame = Get-JudgeObject $doc.RootElement
            if ($frame.type.GetString() -cne 'result') { continue }
            if ($reply) { throw 'More than one result.' }

            $usage = Get-JudgeObject $frame.usage
            $tokens = $usage.input_tokens.GetInt64()
            $generated = $usage.output_tokens.GetInt64()
            $turns = $frame.num_turns.GetInt32()
            $cost = $frame.total_cost_usd.GetDecimal()
            if ($tokens -lt 0 -or $generated -lt 0 -or $turns -lt 0 -or $cost -lt 0) {
                throw 'Negative usage.'
            }
            foreach ($key in 'cache_creation_input_tokens', 'cache_read_input_tokens') {
                if ($usage.ContainsKey($key) -and $usage[$key].ValueKind -ne 'Null') {
                    $cached = $usage[$key].GetInt64()
                    if ($cached -lt 0) { throw 'Negative usage.' }
                    $tokens += $cached
                }
            }
            $reply = @{
                Subtype = $frame.subtype.GetString()
                Failed = $frame.is_error.GetBoolean()
                CostUsd = $cost
                InputTokens = $tokens
                OutputTokens = $generated
                Turns = $turns
                Answer = if ($frame.ContainsKey('structured_output')) { $frame.structured_output.GetRawText() }
            }
        }
        catch {
            throw 'Invalid judge response or usage. The budget reservation stays in place.'
        }
        finally {
            if ($null -ne $doc) { $doc.Dispose() }
        }
    }
    if (!$reply) { throw 'No judge response. The budget reservation stays in place.' }
    return $reply
}

function Invoke-JudgeRequest {
    param (
        [IDictionary] $Raw, [IDictionary] $Config, [string] $Directory,
        [string] $Message, [IDictionary] $Allowance
    )

    $judge = $Config.Judge
    $arguments = Get-JudgeArgumentList $judge $Allowance.Limit
    $path = [Path]::Combine($Allowance.Directory, [guid]::NewGuid().ToString('N') + '.json')
    $record = @{
        At = $Allowance.At
        Status = 'Reserved'
        LimitUsd = $Allowance.Limit
        CostUsd = $Allowance.Limit
        InputTokens = 0
        OutputTokens = 0
        Turns = 0
    }

    # A crash or an unreadable reply must not free the same money for another call.
    Write-JudgeCharge $path $record
    $launch = @{
        Role = 'Claude'
        Executable = $Config.Setup.Tools.Claude
        Arguments = $arguments
        Directory = $Directory
        TimeoutSeconds = $judge.ToolTimeoutSeconds
        InputLine = $Message
    }
    $process = Invoke-JudgeProcess @launch
    $reply = Read-JudgeResponse $process.StdOut
    $record.Status = 'Failed'
    foreach ($key in 'CostUsd', 'InputTokens', 'OutputTokens', 'Turns') {
        $record[$key] = $reply[$key]
    }
    try {
        try {
            if ($reply.Subtype -cin 'error_max_budget_usd', 'error_max_turns' -or
                $reply.CostUsd -ge $Allowance.Limit -or $reply.Turns -gt $judge.MaxTurns) {
                $result = Get-JudgeResult 'OverBudget'
            }
            elseif ($process.ExitCode -ne 0 -or $reply.Failed -or $reply.Subtype -cne 'success' -or !$reply.Answer) {
                throw 'The judge did not return a successful structured answer.'
            }
            else {
                $result = ConvertFrom-ClipJudgeResult -Json $reply.Answer -Raw $Raw -Config $Config
            }
            $record.Status = $result.Status
        }
        finally { Write-JudgeCharge $path $record -Update }
    }
    catch {
        foreach ($key in 'CostUsd', 'InputTokens', 'OutputTokens') {
            $_.Exception.Data[$key] = $record[$key]
        }
        throw
    }
    $result.CostUsd = $reply.CostUsd
    $result.InputTokens = $reply.InputTokens
    $result.OutputTokens = $reply.OutputTokens
    $result.OverTokenBudget = $reply.InputTokens + $reply.OutputTokens -gt $judge.TokenBudget
    return $result
}

function Invoke-JudgeCleanup {
    param ([string] $Root, [FileInfo] $Marker)

    # A name alone gives no authority to remove a folder from an earlier run.
    if ($Marker.Name -cnotmatch '\Arun-[0-9a-f]{32}\.pending\z') { return }
    $name = [Path]::GetFileNameWithoutExtension($Marker.Name)
    $folder = [DirectoryInfo]::new([Path]::Combine($Root, $name))
    try {
        if ($Marker.LinkTarget -or $Marker.Length -ne $name.Length -or
            [File]::ReadAllText($Marker.FullName) -cne $name -or
            [Path]::GetRelativePath($Root, $folder.FullName) -cne $name) { return }
        Assert-JudgeLocalPath $folder.FullName -OutsideGit
        if ($folder.Exists) { $folder.Delete($true) }
        $Marker.Delete()
    }
    catch {
        Write-Warning 'The judge could not remove temporary evidence. It will retry on the next run.' -WarningAction Continue
    }
}

function Invoke-ClipJudge {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)] [IDictionary] $Raw,
        [Parameter(Mandatory)] [IDictionary] $Config,
        [scriptblock] $Guard
    )

    $ErrorActionPreference = 'Stop'
    # Only omission permits an unguarded call.
    if ($PSBoundParameters.ContainsKey('Guard') -and $null -eq $Guard) {
        throw [OperationCanceledException]::new('Judge work is paused.')
    }
    Assert-JudgeInput $Raw $Config.Judge
    Assert-JudgeConfiguration $Config.Judge
    Assert-JudgeLocalPath $Raw.Path
    $root = [Path]::GetFullPath([Path]::Combine($Config.Setup.Paths.Work, 'Judge'))
    Assert-JudgeLocalPath $Config.Setup.Paths.Work -OutsideGit
    $lockPath = [Path]::Combine($root, 'usage.lock')
    Assert-JudgeLocalPath $lockPath -OutsideGit
    if (!$PSCmdlet.ShouldProcess('Prepared samples', 'Run the clip judge')) { return }
    $null = [Directory]::CreateDirectory($root)

    # Keep manual runs and scheduled runs on the same budget.
    try {
        $lock = [File]::Open($lockPath, [FileMode]::OpenOrCreate, [FileAccess]::ReadWrite, [FileShare]::None)
    }
    catch [IOException] {
        throw 'The judge ledger is busy or unavailable.'
    }
    $marker = $null
    try {
        foreach ($pending in [DirectoryInfo]::new($root).GetFiles('run-*.pending')) {
            Invoke-JudgeCleanup $root $pending
        }
        $allowance = Get-JudgeAllowance $root $Config.Judge
        if ($allowance.Limit -le 0) { return Get-JudgeResult 'OverBudget' }
        foreach ($tool in 'Claude', 'FFprobe', 'FFmpeg') {
            $null = Get-JudgeExecutable $Config.Setup.Tools[$tool]
        }
        $name = 'run-' + [guid]::NewGuid().ToString('N')
        $run = New-Item -Path ([Path]::Combine($root, $name)) -ItemType Directory -ErrorAction Stop
        $marker = New-Item -Path "$($run.FullName).pending" -ItemType File -Value $name -ErrorAction Stop
        $evidence = Invoke-JudgeEvidencePreparation -Raw $Raw -Config $Config -Directory $run.FullName -Guard $Guard
        $bounds = @{
            Id = $Raw.Id
            Game = $Raw.Game
            Duration = $evidence.Duration
        }
        $message = Get-JudgeMessage $evidence $bounds $Config $run.FullName
        $empty = $run.CreateSubdirectory('input')
        Assert-JudgeGuard $Guard
        # Preparation and the guard can cross midnight. Charge the day the request starts.
        $allowance = Get-JudgeAllowance $root $Config.Judge
        if ($allowance.Limit -le 0) { return Get-JudgeResult 'OverBudget' }
        return Invoke-JudgeRequest $bounds $Config $empty.FullName $message $allowance
    }
    finally {
        try {
            if ($marker) { Invoke-JudgeCleanup $root $marker }
        }
        finally { $lock.Dispose() }
    }
}

Export-ModuleMember -Function ConvertFrom-ClipJudgeResult, Initialize-ClipTaste, Invoke-ClipJudge
