#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../Sources/Setup/Schedule.ps1')

function Assert-Schedule {
    param([bool]$Condition, [string]$Message)

    if (-not $Condition) { throw $Message }
    $testRun.Passed++
}

function Assert-Refusal {
    param([scriptblock]$Operation, [string]$Pattern)

    try {
        $null = & $Operation
    }
    catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        $testRun.Passed++
        return
    }
    throw "Expected setup to refuse the operation. Expected error pattern '$Pattern'."
}

# The doubles replace the scheduler commands before any call to setup.
function Get-ClipScheduleContext {
    $testRun.Reads++
    return $fakeHost
}

function Get-ScheduledTask {
    param($TaskName, $TaskPath)

    $testRun.Reads++
    foreach ($item in $testRun.Tasks.Values) {
        if ($item.TaskName -like $TaskName -and $item.TaskPath -eq $TaskPath) {
            $item
        }
    }
}

function New-ScheduledTaskAction {
    [CmdletBinding(SupportsShouldProcess)]
    param($Execute, $Argument)
    if ($PSCmdlet.ShouldProcess('Test task', 'Add an action')) { return $PSBoundParameters }
}

function New-ScheduledTaskPrincipal {
    [CmdletBinding(SupportsShouldProcess)]
    param($UserId, $LogonType, $RunLevel)
    if ($PSCmdlet.ShouldProcess('Test task', 'Select a user')) { return $PSBoundParameters }
}

function New-ScheduledTaskSettingsSet {
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$StartWhenAvailable, $MultipleInstances)
    if ($PSCmdlet.ShouldProcess('Test task', 'Set the run policy')) { return $PSBoundParameters }
}

function New-ScheduledTaskTrigger {
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$Once, [datetime]$At, [timespan]$RepetitionInterval)
    if ($PSCmdlet.ShouldProcess('Test task', 'Add a trigger')) { return $PSBoundParameters }
}

function Register-ScheduledTask {
    param($TaskName, $TaskPath, $Description, $Action, $Principal, $Settings, $Trigger, [switch]$Force)

    if ($testRun.Fail -eq 'register') { throw 'Registration failed.' }
    if ($testRun.Tasks.ContainsKey($TaskName) -and -not $Force) { throw 'The task already exists.' }
    $testRun.Tasks[$TaskName] = $PSBoundParameters
    return $PSBoundParameters
}

function Unregister-ScheduledTask {
    [CmdletBinding(SupportsShouldProcess)]
    param($TaskName, $TaskPath)

    if ($TaskPath -ne '\' -or -not $PSBoundParameters.ContainsKey('Confirm') -or $PSBoundParameters.Confirm) {
        throw 'Unexpected task selection or prompt.'
    }
    if ($PSCmdlet.ShouldProcess($TaskName, 'Remove the test task')) { $testRun.Tasks.Remove($TaskName) }
}

function systemctl {
    $script:LASTEXITCODE = 0
    if ($args[0] -ne '--user' -or $args[1] -ne '--no-pager' -or $args[2] -ne '--no-ask-password') {
        throw 'Expected systemctl to use the current user without a prompt.'
    }
    $verb = $args[3]
    $unit = $args[-1]
    $testRun.Commands.Add($args[3..($args.Count - 1)] -join ' ')
    if ($testRun.Fail -eq $verb) {
        $script:LASTEXITCODE = 23
        return 'The scheduler refused the request.'
    }
    $path = [IO.Path]::Combine($fakeHost.UnitRoot, $unit)
    switch ($verb) {
        'show' {
            if ($testRun.Warning) {
                Write-Error 'Synthetic scheduler warning.' -ErrorAction Continue
            }
            if ($testRun.Shadow) { return $testRun.Shadow }
            if ([IO.File]::Exists($path)) { return $path }
        }
        'enable' {
            if ($IsLinux) {
                $folder = [IO.Directory]::CreateDirectory([IO.Path]::Combine($fakeHost.UnitRoot, 'timers.target.wants'))
                $link = [IO.Path]::Combine($folder.FullName, $unit)
                if (-not [IO.File]::Exists($link)) {
                    $null = [IO.File]::CreateSymbolicLink($link, $path)
                }
            }
            return 'Enabled the timer.'
        }
        'stop' { return }
        'restart' { return }
        'daemon-reload' { return }
        default { throw 'Unexpected systemctl command.' }
    }
}

function Test-WindowsSchedule {
    $fakeHost.Windows = $true
    $fakeHost.Shell = 'C:\Program Files\PowerShell\7\pwsh.exe'
    $file = [IO.Path]::Combine($work.FullName, 'private $file.json')
    $entry = [IO.Path]::Combine($work.FullName, 'runner & tools.ps1')
    $install = @{ Config = $config; ConfigPath = $file; EntryPath = $entry; Action = 'Install'; Role = 'PC' }
    $remove = @{ Config = @{}; ConfigPath = $file; Action = 'Remove'; Role = 'PC' }

    $preview = Set-ClipSchedule @install
    $null = Set-ClipSchedule @remove
    Assert-Schedule ($preview.Status -eq 'Preview' -and $testRun.Reads -eq 0) 'Preview accessed the scheduler.'

    $result = Set-ClipSchedule @install -Apply
    Assert-Schedule ($result -is [Collections.IDictionary] -and $result.Status -eq 'Installed' -and
        $result.Role -eq 'PC') 'Expected one PC result.'
    $task = @($testRun.Tasks.Values)[0]
    $expected = '--headless "C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo -NoProfile -NonInteractive -File "{0}" -ConfigPath "{1}" -Role PC' -f $entry, $file
    Assert-Schedule ($task.Action.Execute -eq $fakeHost.Console -and
        $task.Action.Argument -ceq $expected) 'The PC command did not preserve the paths.'
    Assert-Schedule ($task.Principal.UserId -eq $fakeHost.UserId -and $task.Principal.LogonType -eq 'Interactive' -and
        $task.Principal.RunLevel -eq 'Limited') 'The task must use the current interactive user.'
    Assert-Schedule ($task.Settings.StartWhenAvailable -and
        $task.Settings.MultipleInstances -eq 'IgnoreNew') 'The PC must catch up without starting two jobs.'
    Assert-Schedule ($task.Trigger.Once -and
        $task.Trigger.RepetitionInterval.TotalMinutes -eq 120) 'The task must repeat every two hours.'

    $install.ConfigPath = [IO.Path]::Combine($work.FullName, '.', 'PRIVATE $file.json')
    $task.Principal.UserId = $fakeHost.UserName
    $config.Setup.Schedule.PCMinutes = 45
    $null = Set-ClipSchedule @install -Apply
    Assert-Schedule ($testRun.Tasks.Count -eq 1 -and
        $testRun.Tasks[$task.TaskName].Trigger.RepetitionInterval.TotalMinutes -eq 45) 'A Windows rerun did not update the same job.'

    $install.ConfigPath = $file
    $install.Role = 'Service'
    $testRun.Fail = 'register'
    Assert-Refusal { Set-ClipSchedule @install -Apply } 'Registration failed'
    Assert-Schedule ($testRun.Tasks.ContainsKey($task.TaskName)) 'A failed replacement removed a working task.'
    $testRun.Fail = ''
    $null = Set-ClipSchedule @install -Apply
    Assert-Schedule ($testRun.Tasks.Count -eq 1 -and
        -not $testRun.Tasks.ContainsKey($task.TaskName)) 'The previous role still owns a Windows task.'

    $other = $install.Clone()
    $other.ConfigPath = [IO.Path]::Combine($work.FullName, 'different.json')
    $null = Set-ClipSchedule @other -Apply
    $fakeHost.UserId = 'second-user'
    $null = Set-ClipSchedule @install -Apply
    $fakeHost.UserId = 'first-user'
    $manual = "$($task.TaskName)-manual"
    $testRun.Tasks[$manual] = @{ TaskName = $manual; TaskPath = '\'; Description = 'Other application' }
    $null = Set-ClipSchedule @remove -Apply
    $null = Set-ClipSchedule @remove -Apply
    Assert-Schedule ($testRun.Tasks.Count -eq 3 -and
        $testRun.Tasks.ContainsKey($manual)) 'Removal affected a different task, user or configuration.'

    $install.Role = 'PC'
    $null = Set-ClipSchedule @install -Apply
    $collision = $testRun.Tasks[$task.TaskName]
    $collision.Description = 'Other application'
    Assert-Refusal { Set-ClipSchedule @install -Apply } 'Another task'
    Assert-Refusal { Set-ClipSchedule @remove -Apply } 'Another task'
    Assert-Schedule ($testRun.Tasks[$task.TaskName].Description -eq 'Other application') 'Setup changed a foreign Windows task.'
    $collision.Description = $task.Description
    $collision.Principal.UserId = 'different-account'
    Assert-Refusal { Set-ClipSchedule @remove -Apply } 'Another task'

    $install.ConfigPath = $other.ConfigPath
    $install.EntryPath = $entry + '%TEMP%'
    Assert-Refusal { Set-ClipSchedule @install -Apply } 'variable references'
}

function Test-UnitLink {
    param($Timer, $Service, [scriptblock]$ApplyInstall, [scriptblock]$ApplyRemove)

    $root = $fakeHost.UnitRoot
    $aliasPath = $root + ' alias'
    $empty = [IO.Directory]::CreateDirectory($root + ' empty')
    $null = [IO.Directory]::CreateSymbolicLink($aliasPath, $empty.FullName)
    $fakeHost.UnitRoot = $aliasPath
    Assert-Refusal $ApplyInstall 'without links in its path'
    Assert-Schedule ($empty.GetFileSystemInfos().Count -eq 0) 'Setup wrote through a folder link.'
    $fakeHost.UnitRoot = $root
    [IO.Directory]::Delete($aliasPath)

    $original = $Service.FullName + '.saved'
    [IO.File]::Move($Service.FullName, $original)
    $null = [IO.File]::CreateSymbolicLink($Service.FullName, $original)
    Assert-Refusal $ApplyInstall 'link or folder'
    Assert-Refusal $ApplyRemove 'link or folder'
    Assert-Schedule ([IO.FileInfo]::new($Service.FullName).LinkTarget -ceq $original) 'Setup replaced a unit link.'
    [IO.File]::Delete($Service.FullName)
    [IO.File]::Move($original, $Service.FullName)

    $link = [IO.Path]::Combine($fakeHost.UnitRoot, 'timers.target.wants', $Timer.Name)
    [IO.File]::Delete($link)
    $null = [IO.File]::CreateSymbolicLink($link, $original)
    Assert-Refusal $ApplyRemove 'activation link'
    Assert-Schedule ([IO.FileInfo]::new($link).LinkTarget -ceq $original) 'Setup removed a foreign activation link.'
    [IO.File]::Delete($link)
    $null = [IO.File]::CreateSymbolicLink($link, '../missing/../' + $Timer.Name)
    Assert-Refusal $ApplyRemove 'activation link'
    [IO.File]::Delete($link)
    $null = [IO.File]::CreateSymbolicLink($link, '../' + $Timer.Name)
}

function Test-LinuxSchedule {
    $fakeHost.Windows = $false
    $fakeHost.Shell = '/opt/$Power Shell/pwsh'
    $file = [IO.Path]::Combine($work.FullName, 'private 40% $USER.json')
    $entry = [IO.Path]::Combine($work.FullName, 'run "this" $here %n.ps1')
    $install = @{ Config = $config; ConfigPath = $file; EntryPath = $entry; Action = 'Install'; Role = 'service' }
    $remove = @{ Config = @{}; ConfigPath = $file; Action = 'Remove'; Role = 'Service' }
    $root = $fakeHost.UnitRoot
    $commands = $testRun.Commands

    $null = Set-ClipSchedule @install
    $null = Set-ClipSchedule @remove
    Assert-Schedule ($commands.Count -eq 0 -and -not [IO.Directory]::Exists($root)) 'Preview changed or queried systemd.'
    $unsafe = $install.Clone()
    $unsafe.EntryPath += [char]10 + 'ExecStart=other'
    Assert-Refusal { Set-ClipSchedule @unsafe -Apply } 'control characters'
    $testRun.Shadow = '/other/foreign.service'
    Assert-Refusal { Set-ClipSchedule @install -Apply } 'outside the setup folder'
    Assert-Schedule (-not [IO.Directory]::Exists($root)) 'Setup shadowed a foreign systemd unit.'
    $testRun.Shadow = ''

    $testRun.Fail = 'restart'
    Assert-Refusal { Set-ClipSchedule @install -Apply } 'restart failed with exit code 23'
    $testRun.Fail = ''
    $testRun.Warning = $true
    $result = Set-ClipSchedule @install -Apply
    $testRun.Warning = $false
    Assert-Schedule ($result -is [Collections.IDictionary] -and $result.Role -ceq 'Service') 'Expected one service result.'
    $service = Get-ChildItem -LiteralPath $root -Filter '*.service'
    $timer = Get-ChildItem -LiteralPath $root -Filter '*.timer'
    $body = [IO.File]::ReadAllText($service.FullName)
    Assert-Schedule ($body.Contains('ExecStart="/opt/$Power Shell/pwsh" -NoLogo -NoProfile -NonInteractive -File "') -and
        $body.Contains('run \"this\" $$here %%n.ps1" -ConfigPath "') -and
        $body.Contains('private 40%% $$USER.json" -Role Service')) 'The systemd command did not preserve literal arguments.'
    $timerBody = [IO.File]::ReadAllText($timer.FullName)
    Assert-Schedule ($timerBody.Contains('OnActiveSec=1min') -and $timerBody.Contains('OnUnitActiveSec=1min') -and
        $timerBody.Contains('WantedBy=timers.target')) 'The service timer must repeat every minute.'
    Assert-Schedule ($commands.Contains('daemon-reload') -and $commands.Contains("enable $($timer.Name)") -and
        $commands[-1] -ceq "restart $($timer.Name)") 'Setup did not load, enable and start the timer.'

    $config.Setup.Schedule.ServiceMinutes = 8
    $null = Set-ClipSchedule @install -Apply
    Assert-Schedule ([IO.File]::ReadAllText($timer.FullName).Contains('OnUnitActiveSec=8min')) 'A rerun left the previous interval.'
    if ($IsLinux) {
        Test-UnitLink $timer $service { Set-ClipSchedule @install -Apply } { Set-ClipSchedule @remove -Apply }
    }

    $install.Role = 'PC'
    $similar = $timerBody.Replace('Managed', "Man$([char]0xAD)aged")
    [IO.File]::WriteAllText($timer.FullName, $similar)
    Assert-Refusal { Set-ClipSchedule @remove -Apply } 'Another unit'
    [IO.File]::WriteAllText($timer.FullName, 'Other application')
    Assert-Refusal { Set-ClipSchedule @install -Apply } 'Another unit'
    Assert-Refusal { Set-ClipSchedule @remove -Apply } 'Another unit'
    Assert-Schedule ([IO.File]::ReadAllText($timer.FullName) -eq 'Other application' -and
        [IO.File]::ReadAllText($service.FullName) -ceq $body -and
        [IO.Directory]::GetFiles($root).Count -eq 2) 'Setup changed a job with a foreign timer.'
    [IO.File]::WriteAllText($timer.FullName, $timerBody)
    $null = Set-ClipSchedule @install -Apply
    Assert-Schedule ($commands.Contains("stop $($timer.Name)") -and -not [IO.File]::Exists($timer.FullName) -and
        -not [IO.File]::Exists($service.FullName)) 'The old service schedule survived a role change.'

    $current = Get-ChildItem -LiteralPath $root -Filter '*.timer'
    $unrelated = [IO.Path]::Combine($root, 'other.timer')
    [IO.File]::WriteAllText($unrelated, 'Keep this file.')
    $testRun.Fail = 'stop'
    Assert-Refusal { Set-ClipSchedule @remove -Apply } 'stop failed with exit code 23'
    Assert-Schedule ([IO.File]::Exists($current.FullName)) 'Setup removed the timer after a stop failure.'
    $testRun.Fail = ''
    $result = Set-ClipSchedule @remove -Apply
    $null = Set-ClipSchedule @remove -Apply
    Assert-Schedule ($result.Status -eq 'Removed' -and $commands[-1] -eq 'daemon-reload' -and
        [IO.Directory]::GetFiles($root, '*', 'AllDirectories').Count -eq 1 -and
        [IO.File]::ReadAllText($unrelated) -eq 'Keep this file.') 'Removal left a managed unit or changed an unrelated file.'

    [IO.File]::WriteAllText($service.FullName, $body)
    $null = Set-ClipSchedule @remove -Apply
    Assert-Schedule (-not [IO.File]::Exists($service.FullName)) 'Removal left an orphaned service file.'
}

$testRun = @{
    Passed = 0
    Reads = 0
    Tasks = @{}
    Fail = ''
    Shadow = ''
    Warning = $false
    Commands = [Collections.Generic.List[string]]::new()
}
$work = [IO.Directory]::CreateTempSubdirectory('clip-schedule-')
try {
    $fakeHost = @{
        Windows = $true
        UserId = 'first-user'
        UserName = 'local-account'
        Console = 'C:\Windows\System32\conhost.exe'
        Shell = ''
        UnitRoot = [IO.Path]::Combine($work.FullName, 'test units')
    }
    $config = @{ Setup = @{ Schedule = @{ PCMinutes = 120; ServiceMinutes = 1 } } }
    Test-WindowsSchedule
    Test-LinuxSchedule
    Write-Output "Schedule tests passed. Assertions: $($testRun.Passed)."
}
finally {
    $work.Delete($true)
}
