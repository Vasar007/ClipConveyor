#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Support.ps1"

$root = [IO.Directory]::CreateTempSubdirectory('clip-setup-test-')
try {
    $project = Initialize-SetupFixture $root.FullName
    $setup = Join-Path $project 'Setup-ClipConveyor.ps1'
    $file = Join-Path $root.FullName 'private.json'
    $work = Join-Path $root.FullName 'jobs'
    $areas = Join-Path $project 'Sources/Setup'

    # Keep the test checkout separate from live job and credential adapters.
    [IO.File]::WriteAllText("$areas/Schedule.ps1", @'
function Set-ClipSchedule {
    param($Config, $ConfigPath, $EntryPath, $Role, $Action, [switch] $Apply)
    if (-not $Apply) { return @{ Status = 'Preview' } }
    if ($Action -eq 'Remove') { return @{ Status = 'Removed' } }
    if ($Role -ne $Config.Setup.LocalTarget -or -not [IO.File]::Exists($EntryPath) -or
        -not [IO.File]::Exists($ConfigPath)) { throw 'Incorrect job arguments.' }
    return @{ Status = 'Installed' }
}
'@)
    [IO.File]::WriteAllText("$areas/Credentials.ps1", @'
function Get-ClipBotToken { throw 'No token is in the test store.' }
function Read-Host {
    param($Prompt, [switch] $AsSecureString)
    if (-not $AsSecureString -or -not $Prompt) { throw 'Expected a secure prompt.' }
    return [securestring]::new()
}
function Set-ClipBotToken {
    param($Config, $Token)
    if ($Token -isnot [securestring]) { throw 'Expected secure input.' }
    [IO.File]::WriteAllText((Join-Path $Config.Setup.Paths.Work 'prompt.flag'), 'called')
}
'@)
    [IO.File]::WriteAllText("$project/Invoke-ClipConveyor.ps1", "throw 'Do not start a job.'")
    if ($env:GIT_DIR -or $env:GIT_WORK_TREE -or $env:GIT_COMMON_DIR) {
        throw 'Run this test outside a Git hook.'
    }
    $template = [IO.Directory]::CreateDirectory((Join-Path $root.FullName 'template'))
    git -C $project init --quiet "--template=$($template.FullName)"
    if ($LASTEXITCODE) { throw 'Cannot create the test repository.' }
    $null = [IO.Directory]::CreateDirectory("$project/.githooks")
    [IO.File]::WriteAllText("$project/.githooks/pre-commit", '# Test hook')

    $service = @{
        Setup = @{
            Paths = @{ Work = $work }
            Preset = 'Split'
            LocalTarget = 'Service'
            Tools = @{ FFmpeg = 'absent'; FFprobe = 'absent'; Claude = 'absent'; Ssh = 'absent' }
        }
        Telegram = @{ Mode = 'Sandbox' }
    }
    Write-SetupJson $file $service
    $original = [IO.File]::ReadAllText($file)
    $plan = & $setup -ConfigPath $file -Schedule Install
    Assert-Setup ($plan.Status -eq 'Preview' -and $plan.RequiredTools.Length -eq 0 -and
        $plan.Role -eq 'Service' -and $plan.Folders.Length -eq 1) 'The service needs only Work.'
    Assert-Setup (-not [IO.Path]::Exists($work)) 'The preview made a work folder.'
    $null = git -C $project config --local --get core.hooksPath
    Assert-Setup ($LASTEXITCODE -eq 1) 'The preview changed Git.'
    Assert-SetupError { & $setup -ConfigPath $file -DryRun -Apply } 'Dry runs'
    Assert-SetupError { & $setup -ConfigPath $file -DryRun -CheckTools } 'Dry runs'
    Assert-SetupError { & $setup -ConfigPath $file -StoreToken -Apply } 'only for live'

    git -C $project config --local core.hooksPath other-hooks
    if ($LASTEXITCODE) { throw 'Cannot prepare the test hook path.' }
    Assert-SetupError { & $setup -ConfigPath $file -Apply } 'cannot safely change'
    $hooks = git -C $project config --local --get core.hooksPath
    Assert-Setup ($hooks -ceq 'other-hooks' -and -not [IO.Path]::Exists($work)) 'Setup replaced other hooks.'
    git -C $project config --local --unset core.hooksPath
    if ($LASTEXITCODE) { throw 'Cannot reset the test hook path.' }
    $ready = & $setup -ConfigPath $file -Apply
    $hooks = git -C $project config --local --get core.hooksPath
    Assert-Setup ($ready.Status -eq 'Applied' -and $ready.Schedule -eq 'Keep' -and
        $hooks -ceq '.githooks' -and [IO.Directory]::Exists($work)) 'Setup did not prepare local folders and hooks.'
    Assert-Setup ($original -ceq [IO.File]::ReadAllText($file)) 'Setup changed the source file.'
    $sentinel = Join-Path $work 'keep'
    [IO.File]::WriteAllText($sentinel, 'unchanged')
    $null = & $setup -ConfigPath $file -Apply
    Assert-Setup ([IO.File]::ReadAllText($sentinel) -ceq 'unchanged') 'Setup damaged previous work.'
    if ($IsLinux) {
        $job = & $setup -ConfigPath $file -Schedule Install -Apply
        Assert-Setup ($job.Schedule -eq 'Installed') 'The service job was not requested.'
    }

    foreach ($role in 'PC', 'Service') {
        $bootstrap = @{
            Setup = @{ Paths = @{ Work = "$work/bootstrap-$role" }; LocalTarget = $role }
            Telegram = @{ Mode = 'Live' }
        }
        if ($role -eq 'Service') { $bootstrap.Setup.Preset = 'Split' }
        Write-SetupJson $file $bootstrap
        $initial = & $setup -ConfigPath $file -StoreToken
        Assert-Setup ($initial.RequiredTools.Length -eq 0 -and $initial.TokenOnly -and
            -not [IO.Path]::Exists($bootstrap.Setup.Paths.Work)) 'The token preview needed operational data.'
        Assert-SetupError { & $setup -ConfigPath $file -Apply } 'IDs'
        Assert-SetupError { & $setup -ConfigPath $file -StoreToken -Schedule Install -Apply } 'IDs'
        $saved = & $setup -ConfigPath $file -Apply -StoreToken
        Assert-Setup ($saved.TokenOnly -and $saved.Status -eq 'Applied' -and
            [IO.File]::Exists("$work/bootstrap-$role/prompt.flag")) 'Cannot store a token before ID discovery.'
    }
    $bootstrap.Setup.LocalTarget = 'PC'
    Write-SetupJson $file $bootstrap
    Assert-SetupError { & $setup -ConfigPath $file -StoreToken -Apply } 'IDs'
    $service.Telegram = @{ Mode = 'Live'; OwnerId = 123; ChannelId = 123 }
    Write-SetupJson $file $service
    Assert-SetupError { & $setup -ConfigPath $file -Schedule Install } 'IDs'
    $service.Telegram = @{ Mode = 'Live'; OwnerId = '123'; ChannelId = -123 }
    Write-SetupJson $file $service
    Assert-SetupError { & $setup -ConfigPath $file -Schedule Install } 'IDs'
    $service.Telegram = @{ Mode = 'Live'; OwnerId = 123; ChannelId = -123 }
    Write-SetupJson $file $service
    $preview = & $setup -ConfigPath $file -StoreToken -DryRun
    Assert-Setup ($preview.StoreToken -and -not [IO.Path]::Exists("$work/prompt.flag")) 'Preview prompted for the token.'
    Assert-SetupError { & $setup -ConfigPath $file -Apply } 'No token'
    $null = & $setup -ConfigPath $file -StoreToken -Apply
    Assert-Setup ([IO.File]::Exists("$work/prompt.flag")) 'The live service skipped the token store.'

    $recorder = Join-Path $root.FullName 'recordings'
    $null = [IO.Directory]::CreateDirectory($recorder)
    $answer = Join-Path $root.FullName 'answer.json'
    [IO.File]::WriteAllText($answer, '{}')
    $pc = @{
        Setup = @{
            Paths = @{
                Work = "$work/pc"
                Library = "$work/library"
                Recorder = $recorder
                Taste = "$work/taste"
                Quarantine = "$work/queue"
                GoldManifest = "$work/protected.json"
            }
            Tools = @{ FFmpeg = 'missing-test-ffmpeg'; Claude = 'missing-test-claude' }
        }
        Pipeline = @{ OfflineResult = $answer }
        Telegram = @{ Mode = 'Sandbox' }
    }
    Write-SetupJson $file $pc
    $plan = & $setup -ConfigPath $file
    Assert-Setup ($plan.RequiredTools -contains 'FFmpeg' -and $plan.RequiredTools -contains 'FFprobe' -and
        'Claude' -notin $plan.RequiredTools -and 'Ssh' -notin $plan.RequiredTools) 'The offline PC needs only media tools.'
    Assert-SetupError { & $setup -ConfigPath $file -CheckTools } 'Cannot run FFmpeg'
    Assert-SetupError { & $setup -ConfigPath $file -Schedule Install } 'Guard.Processes'
    $pc.Setup.Guard = @{ Enabled = $false }
    Write-SetupJson $file $pc
    Assert-SetupError { & $setup -ConfigPath $file -Schedule Install } 'MaxCpuPercent.*MinFreeMemoryMB'
    $pc.Setup.Guard = @{ Enabled = $false; MaxCpuPercent = 0; MinFreeMemoryMB = 0 }
    $pc.Recordings = @{ IntakeMode = 'Move' }
    Write-SetupJson $file $pc
    Assert-SetupError { & $setup -ConfigPath $file -Schedule Install } 'manifest'
    $pc.Recordings = @{ IntakeMode = 'Copy'; RemovalEnabled = $false; RetentionEnabled = $false }
    Write-SetupJson $file $pc
    $plan = & $setup -ConfigPath $file -Schedule Install
    Assert-Setup ($plan.ScheduleRequirements.Count -eq 0) 'Setup ignored explicit guard overrides.'
    $pc.Telegram = $service.Telegram
    Write-SetupJson $file $pc
    Assert-SetupError { & $setup -ConfigPath $file } 'saved answer'
    $pc.Pipeline.OfflineResult = ''
    Write-SetupJson $file $pc
    $local = & $setup -ConfigPath $file
    Assert-Setup ('Ssh' -notin $local.RequiredTools -and 'Claude' -in $local.RequiredTools) 'The local live PC requires SSH.'
    $pc.Setup.Preset = 'Split'
    Write-SetupJson $file $pc
    Assert-SetupError { & $setup -ConfigPath $file } 'SshTarget'
    $pc.Telegram.SshTarget = '-bad'
    Write-SetupJson $file $pc
    Assert-SetupError { & $setup -ConfigPath $file } 'SshTarget'
    $pc.Telegram.SshTarget = 'publish'
    Write-SetupJson $file $pc
    $split = & $setup -ConfigPath $file
    Assert-Setup ('Ssh' -in $split.RequiredTools -and 'Claude' -in $split.RequiredTools) 'The split PC omitted SSH or Claude.'
    Assert-Setup (-not [IO.Path]::Exists($pc.Setup.Paths.Library)) 'An invalid plan or preview wrote PC files.'

    $missing = Join-Path $root.FullName 'removed.json'
    $removed = & $setup -ConfigPath $missing -Schedule Remove -Apply
    Assert-Setup ($removed.Status -eq 'Removed') 'A missing input file blocked job removal.'

    $module = Import-Module "$areas/Setup.psm1" -Force -PassThru
    & $module {
        function script:Assert-ClipTool {
            param($Config, $Required)
            if ($Config.Setup.LocalTarget -ne 'PC' -or ($Required -join ',') -ne 'FFmpeg,FFprobe') {
                throw 'Expected the offline PC probes.'
            }
        }
    }
    $pc.Setup.Preset = 'PCOnly'
    $pc.Setup.Guard = @{ Processes = @('example-game'); MaxCpuPercent = 80; MinFreeMemoryMB = 1000 }
    $pc.Setup.Paths.Archive = "$work/absent"
    $pc.Telegram = @{ Mode = 'Sandbox' }
    $pc.Pipeline.OfflineResult = $answer
    Write-SetupJson $file $pc
    $action = if ($IsWindows) { 'Install' } else { 'Keep' }
    $prepared = Invoke-ClipSetup -ConfigPath $file -Schedule $action -Apply
    Assert-Setup ($prepared.Status -eq 'Applied' -and (!$IsWindows -or $prepared.Schedule -eq 'Installed')) 'The PC did not apply.'
    foreach ($folder in 'Work', 'Library', 'Taste', 'Quarantine') {
        Assert-Setup ([IO.Directory]::Exists($pc.Setup.Paths[$folder])) "Setup did not create $folder."
    }
    Assert-Setup (-not [IO.Path]::Exists($pc.Setup.Paths.Archive)) 'Setup created an offline archive.'
    Assert-Setup (-not [IO.Path]::Exists($pc.Setup.Paths.GoldManifest)) 'Setup bypassed manifest creation.'
    "Setup passed $script:assertions assertions."
}
finally {
    Clear-SetupFixture $root
}
