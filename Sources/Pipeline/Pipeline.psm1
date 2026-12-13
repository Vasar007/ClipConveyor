#Requires -Version 7.4
using namespace System.Collections
using namespace System.IO

Set-StrictMode -Version 3.0
. "$PSScriptRoot/Usage.ps1"
. "$PSScriptRoot/Outputs.ps1"
. "$PSScriptRoot/Review.ps1"
. "$PSScriptRoot/Recordings.ps1"

function Assert-ClipRun {
    param([IDictionary] $Config, [string] $Role, [string] $File, [string] $Folder)

    $setup = $Config.Setup
    $poller = if ($setup.Preset -eq 'PCOnly') { 'PC' } else { 'Service' }
    if ($setup.Preset -notin 'PCOnly', 'Split' -or $setup.LocalTarget -ne $Role -or
        $setup.StageMap.Poller -ne $poller -or $setup.StageMap.Post -ne $poller -or
        ($Role -eq 'Service' -and $poller -ne $Role)) {
        throw 'Use the PCOnly or Split layout and the role of the local target.'
    }
    if (![Path]::IsPathFullyQualified($setup.Paths.Work) -or $Config.Telegram.Mode -notin 'Sandbox', 'Live') {
        throw 'Set an absolute work folder and a message mode.'
    }
    if (($File -and $Folder) -or ($File -and ![Path]::IsPathFullyQualified($File)) -or
        ($Role -eq 'Service' -and ($File -or $Folder))) {
        throw 'Use one absolute file or one recorder folder on the PC.'
    }
    if ($Role -eq 'Service') { return }
    if ($File -or $Folder) {
        $recorder = $setup.Paths.Recorder
        $directory = if ($File) { [Path]::GetDirectoryName([Path]::GetFullPath($File)) }
            elseif ([Path]::IsPathFullyQualified($Folder)) { [Path]::GetFullPath($Folder) }
            else { [Path]::GetFullPath($Folder, $recorder) }
        $relative = [Path]::GetRelativePath($recorder, [Path]::TrimEndingDirectorySeparator($directory))
        if ($relative -in '.', '..' -or $relative -match '[/\\:]') {
            throw 'Select a direct child folder of the recorder or a file in that folder.'
        }
        Assert-ClipLocalPath $directory
    }

    $options = $Config.Pipeline
    if ($options.Convert -isnot [bool] -or $options.ManualReview -isnot [bool] -or
        ($options.MaxFilesPerRun -isnot [int] -and $options.MaxFilesPerRun -isnot [long]) -or
        ($options.DailyGameLimit -isnot [int] -and $options.DailyGameLimit -isnot [long]) -or
        $options.MaxFilesPerRun -lt 1 -or $options.DailyGameLimit -lt 0) {
        throw 'Use Boolean switches and whole file limits in Pipeline.'
    }
    if (!$options.Convert -and !($File -or $Folder)) {
        throw 'If conversion is off, select a file or folder for a manual cut.'
    }
    if ($options.OfflineResult -isnot [string] -or
        ($options.OfflineResult -and ![Path]::IsPathFullyQualified($options.OfflineResult))) {
        throw 'Use an absolute path for the saved judge answer.'
    }
    if (($options.OfflineResult -or $options.ManualReview) -and $Config.Telegram.Mode -ne 'Sandbox') {
        throw 'Use the sandbox for saved answers and manual approvals.'
    }
    if ($options.ApprovedIds -isnot [array] -or ($options.ApprovedIds.Count -and !$options.ManualReview)) {
        throw 'Use an array of candidate IDs in manual review mode.'
    }
}

function Write-ClipState {
    param([string] $Path, [object] $Value)

    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 10))
    $stream = [File]::Open($temp, 'CreateNew', 'Write', 'None')
    try {
        try {
            $stream.Write($bytes)
            $stream.Flush($true)
        }
        finally { $stream.Dispose() }
        [File]::Move($temp, $Path, $true)
    }
    finally {
        if ([File]::Exists($temp)) { [File]::Delete($temp) }
    }
}

function Invoke-ClipStep {
    param(
        [IDictionary] $Run, [string] $Step, [scriptblock] $Action,
        [IDictionary] $Raw, [IDictionary] $Candidate, [IDictionary] $Metrics = @{}
    )

    $Run.Report.Step = $Step
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $code = 'Failed'
    try {
        $value = & $Action
        if ($value -is [IDictionary]) { $metrics = $value }
        $code = 'Complete'
        if ($metrics['Status'] -match '^[A-Za-z]+$') { $code = $metrics.Status }
        elseif ($Step -eq 'Guard') { $code = $metrics.Reason }
        elseif ($Run.Stop -and $Run.Report.Status -eq 'Paused') { $code = 'Paused' }
        return $value
    }
    catch {
        if ($Step -eq 'Judge') {
            if ($Run.Config.Pipeline.OfflineResult) {
                $metrics = @{ CostUsd = 0; InputTokens = 0; OutputTokens = 0 }
            }
            # A paid response can fail validation. Copy only its numeric usage.
            foreach ($key in 'CostUsd', 'InputTokens', 'OutputTokens') {
                $number = $_.Exception.Data[$key]
                if (($number -is [int] -or $number -is [long] -or $number -is [decimal] -or
                    ($number -is [double] -and [double]::IsFinite($number))) -and $number -ge 0) {
                    $metrics[$key] = $number
                }
            }
        }
        if ($_.Exception -is [OperationCanceledException] -and $Step -in 'Judge', 'Share', 'Trim' -and
            $Run.Stop -and $Run.Report.Status -eq 'Paused' -and
            $Run.Report.Reason -in 'Process', 'Cpu', 'Memory', 'Disk') {
            $code = 'Paused'
            return @{ Status = 'Paused' }
        }
        throw
    }
    finally {
        $usage = @{
            Config = $Run.Config
            Role = $Run.Report.Role
            Step = $Step
            Result = $code
            Raw = $Raw
            Candidate = $Candidate
            Metrics = $metrics
            Seconds = $watch.Elapsed.TotalSeconds
        }
        Write-ClipUsage @usage
    }
}

function Show-ClipStart {
    param([IDictionary] $Run, [IDictionary] $Raw)

    if ($Run.Notified) { return }
    $notice = Invoke-ClipStep $Run Notify { Show-ClipNotification -Config $Run.Config } $Raw
    $Run.Notified = $true
    $Run.Report.Notified = $notice.Shown
}

function Test-ClipCapacity {
    param([IDictionary] $Run, [IDictionary] $Raw, [switch] $Notify)

    if ($Run.Stop) { return $false }
    $previous = $Run.Report.Step
    $guard = Invoke-ClipStep $Run Guard { Test-ClipGuard -Config $Run.Config } $Raw
    if ($guard.Allowed -isnot [bool] -or !$guard.Allowed) {
        $Run.Stop = $true
        $Run.Report.Status = 'Paused'
        $Run.Report.Reason = switch ($guard.Reason) {
            'Disk' { 'Disk' }
            'Cpu' { 'Cpu' }
            'Memory' { 'Memory' }
            'Process' { 'Process' }
            default {
                $Run.Report.Reason = 'Unavailable'
                throw 'The resource guard could not read the target.'
            }
        }
        return $false
    }
    if ($Notify) { Show-ClipStart $Run $Raw }
    $Run.Ready = $true
    $Run.Report.Step = $previous
    return $true
}

function Invoke-ClipRun {
    param([IDictionary] $Run)

    $config = $Run.Config
    $role = $Run.Report.Role
    if ($role -eq 'Service' -or $config.Setup.Preset -eq 'PCOnly') {
        $options = @{ Config = $config }
        if ($role -eq 'Service') {
            $options.SaveEvents = {
                param($events)
                $ErrorActionPreference = 'Stop'
                Write-ClipTapUsage -Config $Run.Config -Role Service -Events $events
            }
        }
        $service = Invoke-ClipStep $Run Service { Invoke-ClipTelegramService @options }
        if ($service.Status -ne 'Complete') { throw 'The service did not complete its run.' }
        $Run.Report.Posted = [int][bool]$service.Posted
        if ($role -eq 'Service') { return }
    }

    $snapshot = Receive-ClipSnapshot $Run
    Invoke-ClipComputer $Run $snapshot
}

function Test-ClipPendingRecord {
    param([IDictionary] $Run, [IDictionary] $Raw)

    if ($Raw.Status -eq 'Trimmed') { return $false }
    if ($Raw.Status -in 'Imported', 'Importing', 'AwaitingProcess', 'OverBudget', 'Judging', 'Ready' -or
        $Raw['Transfer'] -or $Raw['RecycleHold'] -or $Run.PendingCleanup.Contains($Raw.Id) -or
        ($Raw.RawDecision -in 'Remove', 'Archive' -and
            $Raw.Status -notin 'Archived', 'Quarantined', 'Recycled')) {
        return $true
    }
    foreach ($candidate in $Raw.Candidates) {
        if ($candidate.Decision -eq 'Pending' -or $Run.PendingStock.Contains("$($Raw.Id)/$($candidate.Id)") -or
            ($candidate.Decision -in 'Drop', 'Expired' -and $candidate.SharePath) -or
            ($candidate.Decision -eq 'Post' -and !$candidate['QueueStatus'] -and $Raw['Flow'] -eq 'Review')) {
            return $true
        }
    }
    return $false
}

function Get-ClipPendingCount {
    param([IDictionary] $Run)

    if ($Run.Report.Role -eq 'PC' -and !$Run.RegisterReady) { return $null }
    $count = $Run.Report.Pending
    if (!$Run['Records']) { return $count }
    # A guard stop prevents a fingerprint read. Use only the path and size from discovery.
    $blocked = $Run['BlockedSource']
    foreach ($raw in $Run.Records.Values) {
        if (!(Test-ClipPendingRecord $Run $raw)) { continue }
        $count++
        if ($blocked -and $blocked.Size -eq $raw.Size -and
            (Test-ClipScope @{ Scope = @{ File = $blocked.Path } } $raw)) {
            $blocked = $null
        }
    }
    if ($blocked) { $count++ }
    return $count
}

function Copy-ClipConfiguration {
    param([IDictionary] $Config)

    $copy = @{} + $Config
    $copy.Recordings = @{} + $Config.Recordings
    $copy.Recordings.GameMap = @{} + $Config.Recordings.GameMap
    return $copy
}

function Test-ClipDiskReceipt {
    param([IDictionary] $Run)

    $lastRun = Join-Path $Run.Root 'last-run.json'
    if ($Run.Ready -or ![File]::Exists($lastRun)) { return $false }
    try {
        Assert-ClipLocalPath $lastRun
        $last = ConvertFrom-Json -InputObject ([File]::ReadAllText($lastRun)) -AsHashtable
        return $last['Reason'] -eq 'Disk' -and $last['Alert'] -in 'Sent', 'AlreadySent'
    }
    catch {
        $Run.Report.PreviousReport = 'Unreadable'
        return $false
    }
}

function Send-ClipRunAlert {
    param([IDictionary] $Run)

    $result = $Run.Report
    if ($result.Alert -ne 'None') { return }
    $reason = if ($result.Reason -in 'Disk', 'OverBudget', 'ArchiveUnavailable') { $result.Reason }
        else { 'Failed' }
    if ($reason -eq 'Disk' -and (Test-ClipDiskReceipt $Run)) {
        $result.Alert = 'AlreadySent'
        return
    }
    try {
        $alert = Send-ClipFailure -Config $Run.Config -RunId $result.RunId -Role $result.Role -Reason $reason
        if ($alert.Status -ne 'Sent') { throw 'The failure message has no receipt.' }
        $result.Alert = 'Sent'
    }
    catch {
        $result.Alert = 'Failed'
        $result.Status = 'Failed'
        $result.Failed++
    }
}

function Complete-ClipRun {
    param([IDictionary] $Run, [double] $Seconds)

    $result = $Run.Report
    if ($Run.ArchiveFailures) {
        $result.Failed += $Run.ArchiveFailures
        if ($result.Status -ne 'Failed' -and $result.Reason -notin 'Disk', 'OverBudget') {
            $result.Step = 'Cleanup'
            $result.Reason = 'ArchiveUnavailable'
        }
        $result.Status = 'Failed'
    }
    if ($result.Status -eq 'Failed' -or $result.Reason -in 'Disk', 'OverBudget') {
        Send-ClipRunAlert $Run
    }
    $result.Pending = Get-ClipPendingCount $Run
    $result.Seconds = $Seconds
    try {
        Write-ClipUsage -Config $Run.Config -Role $result.Role -Step Run -Result $result.Status -Metrics $result -Seconds $Seconds
    }
    catch {
        $result.Status = 'Failed'
        $result.Reason = 'UsageUnavailable'
        $result.Failed++
        Send-ClipRunAlert $Run
    }
    try { Write-ClipState (Join-Path $Run.Root 'last-run.json') $result }
    catch {
        Send-ClipRunAlert $Run
        throw 'Cannot save the run report. Inspect the work folder and the available space.'
    }
    return $result
}

function Invoke-ClipPipeline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IDictionary] $Config,
        [Parameter(Mandatory)] [ValidateSet('PC', 'Service')] [string] $Role,
        [switch] $DryRun,
        [ValidateNotNullOrEmpty()] [string] $File,
        [ValidateNotNullOrEmpty()] [string] $Folder
    )

    $ErrorActionPreference = 'Stop'
    Assert-ClipRun $Config $Role $File $Folder
    $roleName = if ($Role -eq 'PC') { 'PC' } else { 'Service' }
    $scope = @{}
    if ($File) { $scope.File = $File }
    if ($Folder) {
        $full = [Path]::GetFullPath($Folder, $Config.Setup.Paths.Recorder)
        $scope.Folder = [Path]::TrimEndingDirectorySeparator($full)
    }
    $result = @{
        RunId = [guid]::NewGuid().ToString('N')
        Time = [DateTimeOffset]::Now.ToString('o')
        Role = $roleName
        Status = 'Complete'
        Step = 'Start'
        Reason = ''
        Processed = 0
        Failed = 0
        Pending = 0
        Scoped = $scope.Count -gt 0
        Posted = 0
        OverTokenBudget = 0
        Notified = $false
        Alert = 'None'
    }
    if ($roleName -eq 'PC') {
        Import-Module "$PSScriptRoot/../Recordings/Recordings.psm1" -Scope Local
        $Config = Copy-ClipConfiguration $Config
    }
    if ($DryRun) {
        $result.Status = 'DryRun'
        if ($roleName -eq 'PC') {
            $cached = Join-Path (Get-ClipUsageFolder $Config) 'folders.json'
            Assert-ClipLocalPath $cached
            if ([File]::Exists($cached)) {
                $folders = @(ConvertFrom-Json -InputObject ([File]::ReadAllText($cached)) -AsHashtable)
                Merge-ClipFolderMap @{ Config = $Config } @{ Folders = $folders } -Preview
            }
            $result.Inputs = @(Find-ClipRecording -Config $Config @scope)
            $result.Registered = @(Get-ClipPreview $Config $scope)
            $result.Pending = $result.Inputs.Count
        }
        return $result
    }

    $setup = Import-Module "$PSScriptRoot/../Setup/Setup.psm1" -Scope Local -PassThru
    $telegram = Import-Module "$PSScriptRoot/../Telegram/Telegram.psm1" -Scope Local -PassThru
    if ($Config.Telegram.Mode -eq 'Live') {
        # A script caller can keep Setup private. Bind its trusted command in the sender's own scope.
        . $telegram { Import-Module -ModuleInfo $args[0] -Function Get-ClipBotToken -Scope Local -ErrorAction Stop } $setup
    }
    $root = Get-ClipUsageFolder $Config
    $lockPath = Join-Path $root 'run.lock'
    Assert-ClipLocalPath $lockPath
    $null = [Directory]::CreateDirectory($root)
    try { $lock = [File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IOException] {
        if (($_.Exception.GetBaseException().HResult -band 0xffff) -notin 11, 32, 33, 35) { throw }
        $result.Status = 'Busy'
        return $result
    }

    $watch = [Diagnostics.Stopwatch]::StartNew()
    $run = @{
        Config = $Config
        Root = $root
        Scope = $scope
        PendingStock = [Collections.Generic.HashSet[string]]::new()
        PendingCleanup = [Collections.Generic.HashSet[string]]::new()
        ArchiveFailures = 0
        Flow = 'Review'
        Report = $result
        Stop = $false
        RegisterReady = $false
        Ready = $false
        Notified = $false
    }
    try {
        $modeFile = Join-Path $root 'transport.json'
        Assert-ClipLocalPath $modeFile
        if ([File]::Exists($modeFile)) {
            $savedMode = ConvertFrom-Json -InputObject ([File]::ReadAllText($modeFile))
            if ($savedMode -ne $Config.Telegram.Mode) {
                throw 'Use separate work folders for the sandbox and live messages.'
            }
        }
        else { Write-ClipState $modeFile $Config.Telegram.Mode }
        try {
            if ($roleName -eq 'PC') {
                Import-Module "$PSScriptRoot/../Media/Media.psm1" -Scope Local
                Import-Module "$PSScriptRoot/../Judge/Judge.psm1" -Scope Local
                if (!$Config.Pipeline.Convert) { $run.Flow = 'Trim' }
                elseif ($Config.Pipeline.ManualReview) { $run.Flow = 'Manual' }
            }
            Invoke-ClipRun $run
        }
        catch {
            $result.Status = 'Failed'
            if (!$result.Reason) { $result.Reason = 'Failed' }
            $result.Failed++
        }

        return Complete-ClipRun $run $watch.Elapsed.TotalSeconds
    }
    finally { $lock.Dispose() }
}

Export-ModuleMember -Function Invoke-ClipPipeline, Get-ClipUsageReport
