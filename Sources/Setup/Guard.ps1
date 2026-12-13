function Get-ClipGuardProcess {
    if ($IsWindows) {
        return Get-CimInstance -ClassName Win32_Process -Property Name, ExecutablePath -ErrorAction Stop
    }
    if ($IsLinux) {
        # Read only executable links and names. Get-Process can read command lines on Linux.
        foreach ($folder in Get-ChildItem -LiteralPath '/proc' -Directory -ErrorAction Stop) {
            if ($folder.Name -notmatch '^\d+$') { continue }

            $path = [IO.FileInfo]::new("$($folder.FullName)/exe").LinkTarget
            if ($path) {
                $path = $path -creplace ' \(deleted\)\z', ''
                $name = [IO.Path]::GetFileName($path)
            }
            else {
                # Another user's executable link can be private.
                try {
                    $name = [IO.File]::ReadAllText("$($folder.FullName)/comm").TrimEnd([char]10)
                }
                catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
                    if ([IO.Directory]::Exists($folder.FullName)) { throw }
                    continue
                }
            }
            @{ Name = $name; ExecutablePath = $path }
        }
    }
}

function Get-ClipProcessReason {
    param([string[]] $Processes)

    $running = @(Get-ClipGuardProcess)
    if ($running.Count -eq 0) { return 'Unavailable' }

    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $reason = 'Ready'
    foreach ($entry in $Processes) {
        $byPath = [IO.Path]::IsPathFullyQualified($entry)
        $target = if ($byPath) { [IO.Path]::GetFullPath($entry) } else { $entry }
        $target = $target -replace '\.exe\z', ''
        $name = [IO.Path]::GetFileName($target)
        foreach ($item in $running) {
            if ([string]::IsNullOrEmpty($item.Name)) { return 'Unavailable' }
            $actual = $item.Name -replace '\.exe\z', ''
            if (-not $name.Equals($actual, $comparison)) {
                # Linux can truncate a private process name to 15 bytes.
                if ($IsLinux -and -not $item.ExecutablePath -and
                    [Text.Encoding]::UTF8.GetByteCount($item.Name) -ge 15 -and
                    $name.StartsWith($item.Name, $comparison)) {
                    $reason = 'Unavailable'
                }
                continue
            }
            if (-not $byPath) { return 'Process' }
            if (-not $item.ExecutablePath -or -not [IO.Path]::IsPathFullyQualified($item.ExecutablePath)) {
                $reason = 'Unavailable'
                continue
            }
            $path = [IO.Path]::GetFullPath($item.ExecutablePath) -replace '\.exe\z', ''
            if ($target.Equals($path, $comparison)) { return 'Process' }
        }
    }
    return $reason
}

function Read-ClipCpuCounter {
    if ($IsWindows) {
        return Get-CimInstance -ClassName Win32_Processor -Property LoadPercentage -ErrorAction Stop
    }
    if ($IsLinux) {
        return Get-Content -LiteralPath '/proc/stat' -TotalCount 1 -ErrorAction Stop
    }
}

function Get-ClipLinuxCpuSample {
    $line = Read-ClipCpuCounter
    if ($line -cnotmatch '^cpu(?:\s+\d+){8,}\s*$') { throw 'The CPU counters are unavailable.' }

    # Guest time also counts as user time. Use only the first eight counters.
    [long[]] $ticks = ($line -split '\s+')[1..8]
    return @{ Total = ($ticks | Measure-Object -Sum).Sum; Idle = $ticks[3] + $ticks[4] }
}

function Get-ClipCpuPercent {
    if ($IsWindows) {
        $processors = @(Read-ClipCpuCounter)
        if ($processors.Count -eq 0) { return }
        $total = 0
        foreach ($processor in $processors) {
            if (-not (Test-ClipGuardReading $processor.LoadPercentage) -or $processor.LoadPercentage -gt 100) { return }
            $total += $processor.LoadPercentage
        }
        return $total / $processors.Count
    }
    if ($IsLinux) {
        $first = Get-ClipLinuxCpuSample
        Start-Sleep -Milliseconds 250
        $last = Get-ClipLinuxCpuSample
        $elapsed = $last.Total - $first.Total
        if ($elapsed -le 0) { return }
        return 100 * ($elapsed - ($last.Idle - $first.Idle)) / $elapsed
    }
}

function Read-ClipMemoryCounter {
    if ($IsWindows) {
        return Get-CimInstance -ClassName Win32_OperatingSystem -Property FreePhysicalMemory -ErrorAction Stop
    }
    if ($IsLinux) {
        return Get-Content -LiteralPath '/proc/meminfo' -ErrorAction Stop
    }
}

function Get-ClipAvailableMemoryKB {
    $sample = Read-ClipMemoryCounter
    if ($IsWindows) { return $sample.FreePhysicalMemory }
    foreach ($line in $sample) {
        if ($line -cmatch '^MemAvailable:\s+(\d+)\s+kB\s*$') { return [long] $Matches[1] }
    }
}

function Get-ClipAvailableDiskSpace {
    param([string] $Path)

    if (-not [IO.Directory]::Exists($Path)) { return }
    # The folder can be a mount point or a link to another volume.
    if ($IsWindows) {
        $nativePath = [IO.Path]::GetFullPath($Path)
        return (Get-Volume -FilePath $nativePath -ErrorAction Stop).SizeRemaining
    }
    if ($IsLinux) {
        return [IO.DriveInfo]::new($Path).AvailableFreeSpace
    }
}

function Test-ClipGuardReading {
    param($Value)

    return $Value -is [ValueType] -and $Value -isnot [bool] -and [double]::IsFinite($Value) -and $Value -ge 0
}

function Test-ClipGuard {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Config)

    $ErrorActionPreference = 'Stop'
    $guard = $Config.Setup.Guard
    $unavailable = @{ Allowed = $false; Reason = 'Unavailable' }
    try {
        if ($guard.Enabled -and $guard.Processes.Count -eq 0 -and $Config['Telegram'] -and
            $Config.Telegram['Mode'] -eq 'Live' -and $Config.Setup['LocalTarget'] -eq 'PC') {
            return $unavailable
        }
        if ($guard.Enabled -and $guard.Processes.Count -gt 0) {
            $reason = Get-ClipProcessReason -Processes $guard.Processes
            if ($reason -ne 'Ready') { return @{ Allowed = $false; Reason = $reason } }
        }
        if ($guard.MaxCpuPercent -gt 0) {
            $cpu = Get-ClipCpuPercent
            if (-not (Test-ClipGuardReading $cpu) -or $cpu -gt 100) { return $unavailable }
            if ($cpu -gt $guard.MaxCpuPercent) { return @{ Allowed = $false; Reason = 'Cpu' } }
        }
        if ($guard.MinFreeMemoryMB -gt 0) {
            $memory = Get-ClipAvailableMemoryKB
            if (-not (Test-ClipGuardReading $memory)) { return $unavailable }
            if ($memory -lt $guard.MinFreeMemoryMB * 1024) { return @{ Allowed = $false; Reason = 'Memory' } }
        }
        if ($guard.MinFreeDiskGB -gt 0) {
            $paths = @($Config.Setup.Paths.Work)
            if ($Config.Setup.Paths['Library']) { $paths += $Config.Setup.Paths.Library }
            foreach ($path in $paths) {
                $bytes = Get-ClipAvailableDiskSpace -Path $path
                if (-not (Test-ClipGuardReading $bytes)) { return $unavailable }
                if ($bytes -lt $guard.MinFreeDiskGB * 1000000000L) {
                    return @{ Allowed = $false; Reason = 'Disk' }
                }
            }
        }
    }
    catch {
        # A required system probe failed. Keep the error and local paths out of reports.
        return $unavailable
    }
    return @{ Allowed = $true; Reason = 'Ready' }
}

function Test-ClipDesktop {
    return $IsWindows -and [Environment]::UserInteractive
}

function Get-ClipToastStartInfo {
    param([switch] $Deliver)

    # Windows PowerShell provides the Windows Runtime types for the toast.
    $command = @'
$ErrorActionPreference = 'Stop'
$app = Get-StartApps | Where-Object { $_.AppID -like '*\WindowsPowerShell\v1.0\powershell.exe' } | Select-Object -First 1
if (-not $app) { 'NoApp'; exit 2 }
$manager = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType=WindowsRuntime]
$notifier = $manager::CreateToastNotifier($app.AppID)
# Windows can return no setting before the first notification.
$setting = $notifier.Setting
if ($null -ne $setting -and $setting -ne 'Enabled') { [string]$setting; exit 2 }
$xml = $manager::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
$text = $xml.GetElementsByTagName('text')
$text.Item(0).InnerText = 'ClipConveyor'
$text.Item(1).InnerText = 'Clip processing is running. Wait before you start other heavy work.'
$toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
'@
    if ($Deliver) { $command += [Environment]::NewLine + '$notifier.Show($toast)' }
    $exe = [IO.Path]::Combine([Environment]::SystemDirectory, 'WindowsPowerShell\v1.0\powershell.exe')
    $start = [Diagnostics.ProcessStartInfo]::new($exe)
    $null = $start.Environment.Remove('PSModulePath')
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($argument in '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', $command) {
        $start.ArgumentList.Add($argument)
    }
    return $start
}

function Send-ClipWindowsToast {
    param([int] $TimeoutSeconds)

    $start = Get-ClipToastStartInfo -Deliver
    $child = [Diagnostics.Process]::Start($start)
    try {
        $child.BeginOutputReadLine()
        $child.BeginErrorReadLine()
        if (-not $child.WaitForExit($TimeoutSeconds * 1000)) {
            $child.Kill()
            $child.WaitForExit()
            return $false
        }
        return $child.ExitCode -eq 0
    }
    finally {
        $child.Dispose()
    }
}

function Show-ClipNotification {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Config)

    $ErrorActionPreference = 'Stop'
    if (-not $Config.Setup.Notification.Enabled) { return @{ Shown = $false; Reason = 'Disabled' } }
    try {
        if (-not (Test-ClipDesktop)) { return @{ Shown = $false; Reason = 'Headless' } }
        $shown = Send-ClipWindowsToast -TimeoutSeconds $Config.Setup.ToolTimeoutSeconds
        if ($shown -is [bool] -and $shown) { return @{ Shown = $true; Reason = 'Shown' } }
    }
    catch {
        return @{ Shown = $false; Reason = 'Unavailable' }
    }
    return @{ Shown = $false; Reason = 'Unavailable' }
}
