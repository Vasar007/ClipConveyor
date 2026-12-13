#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../Sources/Setup/Guard.ps1')

$guard = @{
    Enabled = $true
    Processes = @('builder.exe')
    MaxCpuPercent = 0
    MinFreeMemoryMB = 0
    MinFreeDiskGB = 0
}
$config = @{
    Setup = @{
        Guard = $guard
        Notification = @{ Enabled = $false }
        ToolTimeoutSeconds = 5
        Paths = @{ Work = $PSScriptRoot; Library = [IO.Path]::GetDirectoryName($PSScriptRoot) }
    }
}

$checks = 0
if ($IsWindows) {
    $start = Get-ClipToastStartInfo
    if ($start.ArgumentList[-1] -match '\.Show\s*\(' -or $start.Environment.ContainsKey('PSModulePath')) {
        throw 'Toast preparation must isolate Windows PowerShell and omit delivery.'
    }
    $delivery = (Get-ClipToastStartInfo -Deliver).ArgumentList[-1]
    if (-not $delivery.StartsWith($start.ArgumentList[-1]) -or -not $delivery.EndsWith('$notifier.Show($toast)')) {
        throw 'The delivery command must send the prepared toast.'
    }
    $checks++
    $child = [Diagnostics.Process]::Start($start)
    try {
        $result = $child.StandardOutput.ReadToEndAsync()
        $child.BeginErrorReadLine()
        if (-not $child.WaitForExit(30000)) {
            $child.Kill()
            $child.WaitForExit()
            throw 'Windows toast preparation timed out.'
        }
        # A host without a desktop shortcut or with notifications disabled reports 2.
        $reason = $result.GetAwaiter().GetResult().Trim()
        if ($child.ExitCode -eq 2 -and $reason -notmatch '\A(NoApp|Disabled[A-Za-z]+)\z') {
            throw 'An unknown setting blocked notification preparation.'
        }
        if ($child.ExitCode -notin 0, 2) { throw 'Windows could not prepare the notification.' }
        $checks++
    }
    finally {
        $child.Dispose()
    }
}

function Assert-Guard {
    param([string] $Reason, [string] $Case)

    $result = Test-ClipGuard -Config $config
    if ($result -isnot [System.Collections.IDictionary] -or $result.Count -ne 2 -or
        $result.Allowed -isnot [bool] -or $result.Allowed -ne ($Reason -eq 'Ready') -or
        $result.Reason -isnot [string] -or $result.Reason -cne $Reason) {
        throw "$Case. Expected the guard to return $Reason."
    }
    $script:checks++
}

$probe = @{
    Running = @()
    Cpu = @(40, 80)
    CpuSamples = @('cpu  10 5 5 80 0 0 0 0 0 0', 'cpu  60 5 15 110 10 0 0 0 5 0')
    SampleIndex = 0
    Memory = 524288
    Space = @{}
}

function Get-ClipGuardProcess { return $probe.Running }

function Read-ClipCpuCounter {
    if ($IsWindows) {
        foreach ($value in $probe.Cpu) { @{ LoadPercentage = $value } }
        return
    }
    $line = $probe.CpuSamples[$probe.SampleIndex]
    $probe.SampleIndex = 1 - $probe.SampleIndex
    return $line
}

function Read-ClipMemoryCounter {
    if ($IsWindows) { return @{ FreePhysicalMemory = $probe.Memory } }
    'MemFree: 1 kB'
    if ($null -ne $probe.Memory) { "MemAvailable: $($probe.Memory) kB" }
}

if ($IsWindows -or $IsLinux) {
    $folder = [IO.Directory]::CreateTempSubdirectory('clip-guard-')
    try {
        $paths = @($folder.FullName)
        if ($IsWindows) { $paths += $folder.FullName.Replace('\', '/') }
        foreach ($path in $paths) {
            $available = Get-ClipAvailableDiskSpace -Path $path
            if ($null -eq $available -or $available -lt 0) { throw 'The test volume is unavailable.' }
            $checks++
        }
    }
    finally {
        $folder.Delete()
    }
}

function Get-ClipAvailableDiskSpace {
    param([string] $Path)
    return $probe.Space[$Path]
}

$executable = Join-Path $PSScriptRoot 'tools [test]/builder.exe'
$probe.Running = @(@{ Name = 'builder.exe'; ExecutablePath = $executable })
Assert-Guard Process 'A listed executable runs'
$guard.Processes = @('other', 'builder')
Assert-Guard Process 'The name can omit the extension'
$guard.Processes = @('build', 'build*', 'builder.helper')
Assert-Guard Ready 'A prefix or pattern does not match the executable'
$guard.Processes = @('Builder.exe')
if ($IsWindows) { Assert-Guard Process 'Windows ignores case' }
else { Assert-Guard Ready 'Linux distinguishes case' }

$guard.Processes = @(Join-Path $PSScriptRoot 'other/builder.exe')
Assert-Guard Ready 'A different executable has the same name'
$guard.Processes = @(Join-Path $PSScriptRoot 'tools [test]/builder')
Assert-Guard Process 'The full path can omit the extension'
$probe.Running[0].ExecutablePath = $null
Assert-Guard Unavailable 'A matching name has no readable path'
$probe.Running += @{ Name = 'builder'; ExecutablePath = $executable }
Assert-Guard Process 'A second process has the exact path'
if ($IsLinux) {
    $probe.Running = @(@{ Name = 'artifact-worker'; ExecutablePath = $null })
    $guard.Processes = @('artifact-worker-extra')
    Assert-Guard Unavailable 'A private Linux process can have a truncated name'
}
$probe.Running = @()
Assert-Guard Unavailable 'The process list is unavailable'
$guard.Processes = @()
Assert-Guard Ready 'An empty list needs no process query'
$config.Telegram = @{ Mode = 'Live' }
$config.Setup.LocalTarget = 'PC'
Assert-Guard Unavailable 'A live configuration lost its process list'
$guard.Enabled = $false
Assert-Guard Ready 'A live operator explicitly disabled the process guard'
$config.Telegram.Mode = 'Sandbox'
$guard.Enabled = $true
Assert-Guard Ready 'An empty list is valid in a PC sandbox'
$config.Telegram.Mode = 'Live'
$config.Setup.LocalTarget = 'Service'
Assert-Guard Ready 'An empty list cannot block the posting service'
$config.Setup.LocalTarget = 'PC'
$config.Telegram.Mode = 'Sandbox'

$guard.Enabled = $false
$guard.Processes = @('builder')
$probe.Running = @(@{ Name = 'builder'; ExecutablePath = $null })
Assert-Guard Ready 'The switch permits a listed process'
$guard.MaxCpuPercent = 59
Assert-Guard Cpu 'The CPU limit still applies without process checks'
$guard.MaxCpuPercent = 60
Assert-Guard Ready 'The CPU load equals the limit'
$probe.Cpu[1] = $null
$probe.CpuSamples[1] = $probe.CpuSamples[0]
Assert-Guard Unavailable 'The CPU sample is incomplete or stale'
$probe.Cpu[1] = 101
$probe.CpuSamples[1] = 'cpu  invalid'
Assert-Guard Unavailable 'Invalid CPU counters cannot permit work'
$guard.MaxCpuPercent = 0

$guard.MinFreeMemoryMB = 512
Assert-Guard Ready 'Available memory equals the minimum'
$probe.Memory--
Assert-Guard Memory 'Available memory falls below the minimum'
$probe.Memory = $null
Assert-Guard Unavailable 'The host reports no available memory value'
$guard.MinFreeMemoryMB = 0

$guard.MinFreeDiskGB = 100
$probe.Space[$config.Setup.Paths.Work] = 100000000000L
$probe.Space[$config.Setup.Paths.Library] = 99999999999L
Assert-Guard Disk 'The library has too little space'
$probe.Space[$config.Setup.Paths.Library]++
Assert-Guard Ready 'Both folders have exactly 100 decimal GB'
$probe.Space[$config.Setup.Paths.Work]--
Assert-Guard Disk 'The work folder has too little space'
$probe.Space[$config.Setup.Paths.Work] = $null
Assert-Guard Unavailable 'The work volume is unavailable'
$probe.Space[$config.Setup.Paths.Work] = [double]::NaN
Assert-Guard Unavailable 'The disk probe returns an invalid number'
$probe.Space[$config.Setup.Paths.Work] = 100000000000L
$config.Setup.Paths.Library = ''
Assert-Guard Ready 'A service can run with only a work folder'

function Get-ClipAvailableDiskSpace { throw 'The volume query failed.' }
Assert-Guard Unavailable 'A failed disk probe must pause work'
$guard.MinFreeDiskGB = 0
Assert-Guard Ready 'Zero limits skip unavailable probes'

$toast = @{ Desktop = $true; Calls = 0; Accepted = $true; Fail = $false }
function Test-ClipDesktop { return $toast.Desktop }
function Send-ClipWindowsToast {
    param([int] $TimeoutSeconds)

    if ($TimeoutSeconds -ne 5) { throw 'The timeout must come from the configuration.' }
    $toast.Calls++
    if ($toast.Fail) { throw 'The desktop rejected the notification.' }
    return $toast.Accepted
}

function Assert-Notification {
    param([string] $Reason, [int] $Calls)

    $before = $toast.Calls
    $result = Show-ClipNotification -Config $config
    if ($result -isnot [System.Collections.IDictionary] -or $result.Count -ne 2 -or
        $result.Shown -isnot [bool] -or $result.Shown -ne ($Reason -eq 'Shown') -or
        $result.Reason -isnot [string] -or $result.Reason -cne $Reason -or
        ($toast.Calls - $before) -ne $Calls) {
        throw "Expected notification status $Reason after $Calls attempts."
    }
    $script:checks++
}

Assert-Notification Disabled 0
$config.Setup.Notification.Enabled = $true
$toast.Desktop = $false
Assert-Notification Headless 0
$toast.Desktop = $true
Assert-Notification Shown 1
$toast.Accepted = $false
Assert-Notification Unavailable 1
$toast.Accepted = 'Unknown'
Assert-Notification Unavailable 1
$toast.Fail = $true
Assert-Notification Unavailable 1

"Guard and notification tests passed. $checks checks."
