function Get-ClipScheduleContext {
    if ($IsWindows) {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        try {
            return @{
                Windows = $true
                UserId = $identity.User.Value
                UserName = $identity.Name
                Shell = [IO.Path]::Combine($PSHOME, 'pwsh.exe')
                Console = [IO.Path]::Combine([Environment]::SystemDirectory, 'conhost.exe')
            }
        }
        finally {
            $identity.Dispose()
        }
    }

    if (-not $IsLinux) {
        throw 'Use Windows or Linux to manage a schedule.'
    }
    $base = $env:XDG_CONFIG_HOME
    if (-not $base) {
        $base = [IO.Path]::Combine($HOME, '.config')
    }
    if (-not [IO.Path]::IsPathFullyQualified($base)) {
        throw 'Set an absolute path for XDG_CONFIG_HOME.'
    }
    return @{
        Windows = $false
        UserId = [Environment]::UserName
        Shell = [IO.Path]::Combine($PSHOME, 'pwsh')
        UnitRoot = [IO.Path]::Combine($base, 'systemd', 'user')
    }
}

function Assert-ClipSchedulePath {
    param([string] $ConfigPath, [string] $EntryPath, [string] $Shell, [bool] $Windows)

    foreach ($path in $ConfigPath, $EntryPath, $Shell) {
        if ($path -match '\p{Cc}') { throw 'Use schedule paths without control characters.' }
        # Task Scheduler expands environment variables before it starts the program.
        if ($Windows -and $path -match '%[^%]+%|\$\(|"|\\$') {
            throw 'Use Windows paths without quotes or variable references.'
        }
    }
}

function Sync-ClipWindowsSchedule {
    param($Context, $Plan)

    $tasks = @(Get-ScheduledTask -TaskPath '\' -TaskName "$($Plan.Prefix)-*" -ErrorAction Stop |
        Where-Object { $_.TaskPath -eq '\' -and $_.TaskName -in $Plan.Names })
    $owned = foreach ($task in $tasks) {
        $marker = "Managed by ClipConveyor for $($task.TaskName)"
        $account = [StringComparer]::OrdinalIgnoreCase
        if (-not $Plan.Names.Contains($task.TaskName) -or -not $marker.Equals($task.Description) -or
            (-not $account.Equals($task.Principal.UserId, $Context.UserId) -and
             -not $account.Equals($task.Principal.UserId, $Context.UserName))) {
            throw 'Another task uses this name. Setup left the task in place.'
        }
        $task.TaskName
    }

    if ($Plan.Install) {
        $command = '--headless "{0}" -NoLogo -NoProfile -NonInteractive -File "{1}" -ConfigPath "{2}" -Role {3}' -f
            $Context.Shell, $Plan.EntryPath, $Plan.ConfigPath, $Plan.Role
        $interval = [TimeSpan]::FromMinutes($Plan.Minutes)
        $options = @{
            TaskName = $Plan.Name
            TaskPath = '\'
            Description = "Managed by ClipConveyor for $($Plan.Name)"
            Action = New-ScheduledTaskAction -Execute $Context.Console -Argument $command
            Principal = New-ScheduledTaskPrincipal -UserId $Context.UserId -LogonType Interactive -RunLevel Limited
            Settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew
            Trigger = New-ScheduledTaskTrigger -Once -At ([DateTime]::Now.Add($interval)) -RepetitionInterval $interval
            Force = $Plan.Name -in $owned
        }
        $null = Register-ScheduledTask @options -ErrorAction Stop
    }

    foreach ($name in $owned) {
        if (-not $Plan.Install -or $name -ne $Plan.Name) {
            Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false -ErrorAction Stop
        }
    }
}

function Invoke-ClipSystemctl {
    param([string[]]$Arguments)

    $lines = & systemctl --user --no-pager --no-ask-password @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "systemctl --user $($Arguments[0]) failed with exit code $LASTEXITCODE."
    }
    if ($Arguments[0] -eq 'show') {
        # A diagnostic on stderr is not part of FragmentPath.
        $lines | Where-Object { $_ -is [string] }
    }
}

function Get-ClipUserUnit {
    param([string]$Root, [string]$Name, [bool]$Install)

    $file = [IO.FileInfo]::new([IO.Path]::Combine($Root, $Name))
    if ($file.LinkTarget -or [IO.Directory]::Exists($file.FullName)) {
        throw 'A link or folder occupies a unit path. Setup left it in place.'
    }
    if ($file.Exists) {
        $reader = [IO.File]::OpenText($file.FullName)
        try {
            $header = $reader.ReadLine()
        }
        finally {
            $reader.Dispose()
        }
        if (-not "# Managed by ClipConveyor for $Name".Equals($header)) {
            throw 'Another unit uses this name. Setup left the unit in place.'
        }
    }
    if ($Install -or $file.Exists) {
        $source = Invoke-ClipSystemctl @('show', '--property=FragmentPath', '--value', $Name)
        if ($source -and (-not $file.FullName.Equals($source) -or -not $file.Exists)) {
            throw 'Another unit uses this name outside the setup folder.'
        }
    }
    return $file
}

function Write-ClipUserUnit {
    param([IO.FileInfo]$File, [string]$Body)

    # Replace the directory entry so a hard link cannot redirect the write.
    $temporary = [IO.Path]::Combine($File.DirectoryName, [IO.Path]::GetRandomFileName())
    $lf = [char]10
    try {
        [IO.File]::WriteAllText($temporary, "# Managed by ClipConveyor for $($File.Name)$lf$Body$lf")
        [IO.File]::Move($temporary, $File.FullName, $File.Exists)
    }
    finally {
        [IO.File]::Delete($temporary)
    }
}

function ConvertTo-ClipUnitArgument {
    param([string]$Value, [switch]$Executable)

    if ($Value -match '\p{Cc}') {
        throw 'Use paths without control characters in systemd units.'
    }
    # systemd expands variables in arguments, but takes the executable path literally.
    if (-not $Executable) { $Value = $Value.Replace('$', '$$') }
    return '"' + $Value.Replace('\', '\\').Replace('"', '\"').Replace('%', '%%') + '"'
}

function Write-ClipUserSchedule {
    param($Context, $Plan, $Job)

    $shell = ConvertTo-ClipUnitArgument $Context.Shell -Executable
    $entry = ConvertTo-ClipUnitArgument $Plan.EntryPath
    $config = ConvertTo-ClipUnitArgument $Plan.ConfigPath
    $null = [IO.Directory]::CreateDirectory($Context.UnitRoot)
    Write-ClipUserUnit $Job.Service @"
[Unit]
Description=ClipConveyor $($Plan.Role)

[Service]
Type=oneshot
ExecStart=$shell -NoLogo -NoProfile -NonInteractive -File $entry -ConfigPath $config -Role $($Plan.Role)
"@
    Write-ClipUserUnit $Job.Timer @"
[Unit]
Description=ClipConveyor $($Plan.Role) timer

[Timer]
OnActiveSec=$($Plan.Minutes)min
OnUnitActiveSec=$($Plan.Minutes)min
AccuracySec=1s

[Install]
WantedBy=timers.target
"@
}

function Sync-ClipLinuxSchedule {
    param($Context, $Plan)

    $root = $Context.UnitRoot
    $wants = [IO.DirectoryInfo]::new([IO.Path]::Combine($root, 'timers.target.wants'))
    for ($dir = $wants; $dir; $dir = $dir.Parent) {
        if ($dir.LinkTarget -or [IO.File]::Exists($dir.FullName)) {
            throw 'Use a systemd user folder without links in its path.'
        }
    }

    # Check both roles before the first write.
    $selected = $null
    $obsolete = foreach ($name in $Plan.Names) {
        $install = $Plan.Install -and $name -eq $Plan.Name
        $service = Get-ClipUserUnit $root "$name.service" $install
        $timer = Get-ClipUserUnit $root "$name.timer" $install
        $link = [IO.FileInfo]::new([IO.Path]::Combine($wants.FullName, $timer.Name))
        if ($link.LinkTarget) {
            # Normalization can hide a missing folder or a link before a ".." segment.
            $direct = @($timer.FullName, "../$($timer.Name)")
            if (-not $timer.Exists -or -not $direct.Contains($link.LinkTarget)) {
                throw 'Another timer uses the activation link. Setup left the link in place.'
            }
        }
        elseif ($link.Exists -or [IO.Directory]::Exists($link.FullName)) {
            throw 'A file or folder occupies the timer link. Setup left it in place.'
        }
        $job = @{ Service = $service; Timer = $timer; Link = $link }
        if ($install) { $selected = $job }
        elseif ($timer.Exists -or $service.Exists) { $job }
    }

    if (-not $selected -and -not $obsolete) { return }
    if ($selected) { Write-ClipUserSchedule $Context $Plan $selected }
    foreach ($job in $obsolete) {
        if ($job.Timer.Exists) {
            Invoke-ClipSystemctl @('stop', $job.Timer.Name)
            # systemctl disable can remove links that the user created separately.
            if ($job.Link.LinkTarget) { $job.Link.Delete() }
            $job.Timer.Delete()
        }
        if ($job.Service.Exists) { $job.Service.Delete() }
    }

    Invoke-ClipSystemctl @('daemon-reload')
    if ($selected) {
        Invoke-ClipSystemctl @('enable', $selected.Timer.Name)
        Invoke-ClipSystemctl @('restart', $selected.Timer.Name)
    }
}

function Set-ClipSchedule {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Config,
        [Parameter(Mandatory)][string]$ConfigPath,
        [string]$EntryPath,
        [Parameter(Mandatory)][ValidateSet('PC', 'Service')][string]$Role,
        [Parameter(Mandatory)][ValidateSet('Install', 'Remove')][string]$Action,
        [switch]$Apply
    )

    $Role = if ($Role -eq 'PC') { 'PC' } else { 'Service' }
    $install = $Action -eq 'Install'
    $paths = if ($install) { $ConfigPath, $EntryPath } else { $ConfigPath }
    foreach ($path in $paths) {
        if (-not [IO.Path]::IsPathFullyQualified($path) -or $path -match '\p{Cc}') {
            throw 'Use absolute schedule paths without control characters.'
        }
    }
    if (-not $Apply -or -not $PSCmdlet.ShouldProcess("ClipConveyor $Role schedule", $Action)) {
        return @{ Status = 'Preview'; Role = $Role; Action = $Action }
    }

    $context = Get-ClipScheduleContext
    $fullPath = [IO.Path]::GetFullPath($ConfigPath)
    $canonical = if ($context.Windows) { $fullPath.ToUpperInvariant() } else { $fullPath }
    $key = [Text.Encoding]::UTF8.GetBytes($context.UserId + [char]0 + $canonical)
    $id = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($key)).ToLowerInvariant()
    $prefix = "clipconveyor-$id"
    $plan = @{
        Install = $install
        Prefix = $prefix
        Name = "$prefix-$Role"
        Names = @("$prefix-PC", "$prefix-Service")
        Role = $Role
        ConfigPath = $fullPath
        EntryPath = $EntryPath
    }
    if ($install) {
        Assert-ClipSchedulePath $fullPath $EntryPath $context.Shell $context.Windows
        $plan.Minutes = [int]$Config.Setup.Schedule["$($Role)Minutes"]
    }
    if ($context.Windows) {
        Sync-ClipWindowsSchedule $context $plan
    }
    else {
        Sync-ClipLinuxSchedule $context $plan
    }
    $status = if ($install) { 'Installed' } else { 'Removed' }
    return @{ Status = $status; Role = $Role }
}
