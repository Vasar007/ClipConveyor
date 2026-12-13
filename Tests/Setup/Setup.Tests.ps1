#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Support.ps1"

$root = [IO.Directory]::CreateTempSubdirectory('clip-setup-test-')
$globalConfig = $env:GIT_CONFIG_GLOBAL
$systemPolicy = $env:GIT_CONFIG_NOSYSTEM
try {
    $env:GIT_CONFIG_GLOBAL = Join-Path $root.FullName 'test.gitconfig'
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $project = Initialize-SetupFixture $root.FullName
    $setup = Join-Path $project 'Setup-ClipConveyor.ps1'
    $file = Join-Path $root.FullName 'private.json'
    $work = Join-Path $root.FullName 'jobs'
    $areas = Join-Path $project 'Sources/Setup'

    # Keep the test checkout separate from live job and credential adapters.
    Add-Content -LiteralPath "$areas/Schedule.ps1" -Value @'
function Get-ClipScheduleContext { throw 'This test cannot access a scheduler.' }
function Set-ClipSchedule {
    param($Config, $ConfigPath, $EntryPath, $Role, $Action, [switch] $Apply)
    if (-not $Apply) { return @{ Status = 'Preview' } }
    if ($Action -eq 'Remove') { return @{ Status = 'Removed' } }
    if ($Role -ne $Config.Setup.LocalTarget -or -not [IO.File]::Exists($EntryPath) -or
        -not [IO.File]::Exists($ConfigPath)) { throw 'Incorrect job arguments.' }
    return @{ Status = 'Installed' }
}
'@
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

    [IO.File]::WriteAllLines($env:GIT_CONFIG_GLOBAL, [string[]]@('[core]', 'hooksPath = shared-hooks'))
    Assert-SetupError { & $setup -ConfigPath $file -Apply } 'cannot safely change'
    $hooks = git -C $project config --get core.hooksPath
    Assert-Setup ($hooks -ceq 'shared-hooks' -and -not [IO.Path]::Exists($work)) 'The inherited hook changed.'
    [IO.File]::WriteAllLines($env:GIT_CONFIG_GLOBAL, [string[]]@('[core]', 'hooksPath = ".githooks "'))
    Assert-SetupError { & $setup -ConfigPath $file -Apply } 'cannot safely change'
    $hooks = git -C $project config --get core.hooksPath
    Assert-Setup ('.githooks '.Equals($hooks) -and -not [IO.Path]::Exists($work)) 'Setup trimmed an inherited hook path.'
    [IO.File]::WriteAllText($env:GIT_CONFIG_GLOBAL, '')
    git -C $project config --local core.hooksPath other-hooks
    if ($LASTEXITCODE) { throw 'Cannot prepare the test hook path.' }
    Assert-SetupError { & $setup -ConfigPath $file -Apply } 'cannot safely change'
    $hooks = git -C $project config --local --get core.hooksPath
    Assert-Setup ($hooks -ceq 'other-hooks' -and -not [IO.Path]::Exists($work)) 'Setup replaced other hooks.'
    git -C $project config --local --unset core.hooksPath
    if ($LASTEXITCODE) { throw 'Cannot reset the test hook path.' }
    $null = [IO.Directory]::CreateDirectory("$project/.git/hooks")
    $other = Join-Path $project '.git/hooks/pre-commit'
    [IO.File]::WriteAllText($other, '# Existing test hook')
    Assert-SetupError { & $setup -ConfigPath $file -Apply } 'existing Git hook'
    $null = git -C $project config --local --get core.hooksPath
    Assert-Setup ($LASTEXITCODE -eq 1 -and [IO.File]::Exists($other)) 'Setup replaced an active hook.'
    [IO.File]::Move($other, "$other.sample")
    $ready = & $setup -ConfigPath $file -Apply
    $hooks = git -C $project config --local --get core.hooksPath
    Assert-Setup ($ready.Status -eq 'Applied' -and $ready.Schedule -eq 'Keep' -and
        $hooks -ceq '.githooks' -and [IO.Directory]::Exists($work)) 'Setup did not prepare local folders and hooks.'
    Assert-Setup ($original -ceq [IO.File]::ReadAllText($file)) 'Setup changed the source file.'
    $sentinel = Join-Path $work 'keep'
    [IO.File]::WriteAllText($sentinel, 'unchanged')
    $null = & $setup -ConfigPath $file -Apply
    Assert-Setup ([IO.File]::ReadAllText($sentinel) -ceq 'unchanged') 'Setup damaged previous work.'
    git -C $project config --local --unset core.hooksPath
    if ($LASTEXITCODE) { throw 'Cannot prepare the inherited hook case.' }
    [IO.File]::WriteAllLines($env:GIT_CONFIG_GLOBAL, [string[]]@('[core]', 'hooksPath = .githooks'))
    $null = & $setup -ConfigPath $file -Apply
    $hooks = git -C $project config --local --get core.hooksPath
    Assert-Setup ($hooks -ceq '.githooks') 'The checkout lost its hook when the inherited choice changed.'
    [IO.File]::WriteAllText($env:GIT_CONFIG_GLOBAL, '')
    if ($IsLinux) {
        $mode = [IO.File]::GetUnixFileMode($work)
        Assert-Setup ($mode -eq [IO.UnixFileMode]'UserRead,UserWrite,UserExecute') 'The service needs a private work folder.'
        $job = & $setup -ConfigPath $file -Schedule Install -Apply
        Assert-Setup ($job.Schedule -eq 'Installed') 'The service job was not requested.'
    }
    else {
        Assert-SetupError { & $setup -ConfigPath $file -Schedule Install -Apply } 'complete runner'
    }
    git -C $project config --local --unset core.hooksPath
    if ($LASTEXITCODE) { throw 'Cannot prepare a checkout without active hooks.' }

    foreach ($ambiguous in @('[]', '[null]', '["Live"]', 'true')) {
        $malformed = '{"Setup":{"Paths":{"Work":' + (ConvertTo-Json "$work/unsure") +
            '}},"Telegram":{"Mode":' + $ambiguous + '}}'
        [IO.File]::WriteAllText($file, $malformed)
        Assert-SetupError { & $setup -ConfigPath $file -StoreToken -Apply } 'Telegram.Mode'
        Assert-Setup (-not [IO.Path]::Exists("$work/unsure")) 'An invalid mode reached the token store.'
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
        $null = git -C $project config --local --get core.hooksPath
        Assert-Setup ($LASTEXITCODE -eq 1) 'The first token prompt changed the Git configuration.'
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
    $pc.Setup.Paths.Taste = ''
    Write-SetupJson $file $pc
    Assert-SetupError { & $setup -ConfigPath $file } 'Paths.Taste'
    $pc.Setup.Paths.Taste = "$work/taste"
    $pc.Setup.Paths.Recorder = "$work/missing"
    Write-SetupJson $file $pc
    Assert-SetupError { & $setup -ConfigPath $file } 'existing recorder'
    $pc.Setup.Paths.Recorder = $recorder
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
    foreach ($pattern in '[', @{}, 'no-capture') {
        $pc.Recordings.NamePattern = $pattern
        Write-SetupJson $file $pc
        Assert-SetupError { & $setup -ConfigPath $file } 'NamePattern'
        Assert-SetupError { & $setup -ConfigPath $file -ExportPath "$work/map.json" -Apply } 'NamePattern'
        Assert-Setup (-not [IO.Path]::Exists("$work/map.json")) 'Setup exported a broken pattern.'
    }
    $pc.Recordings.Allow = @()
    $pc.Recordings.NamePattern = '\A.+ (?<saved>\d{8})\.mp4\z'
    $pc.Recordings.SaveTimeFormat = 'yyyyMMdd'
    Write-SetupJson $file $pc
    $plan = & $setup -ConfigPath $file -Schedule Install
    Assert-Setup ($plan.ScheduleRequirements.Count -eq 0) 'Setup ignored explicit guard overrides.'
    $hiddenName = if ($IsWindows) { 'sample 20410101.mp4' } else { '.sample 20410101.mp4' }
    $hiddenRoot = Join-Path $recorder $hiddenName
    [IO.File]::WriteAllText($hiddenRoot, '')
    if ($IsWindows) { [IO.File]::SetAttributes($hiddenRoot, [IO.FileAttributes]::Hidden) }
    Assert-SetupError { & $setup -ConfigPath $file } 'NamePattern'
    $null = [IO.Directory]::CreateDirectory("$recorder/example")
    [IO.File]::WriteAllText("$recorder/example/no-date.mp4", '')
    Assert-SetupError { & $setup -ConfigPath $file } 'NamePattern'
    $outside = [IO.Directory]::CreateDirectory("$work/other")
    [IO.File]::WriteAllText("$outside/trial 20410101.mp4", '')
    $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $linkType -Path "$recorder/linked" -Target $outside.FullName
    Assert-SetupError { & $setup -ConfigPath $file } 'NamePattern'
    [IO.File]::WriteAllText("$recorder/trial 20410101.MP4", '')
    Assert-SetupError { & $setup -ConfigPath $file } 'NamePattern'
    $hiddenGame = Join-Path "$recorder/example" $hiddenName
    [IO.File]::WriteAllText($hiddenGame, '')
    if ($IsWindows) { [IO.File]::SetAttributes($hiddenGame, [IO.FileAttributes]::Hidden) }
    Assert-Setup ((& $setup -ConfigPath $file).Status -eq 'Preview') 'Setup overlooked a hidden game recording.'
    $pc.Recordings.SaveTimeFormat = 'yyyy-MM-dd'
    Write-SetupJson $file $pc
    Assert-SetupError { & $setup -ConfigPath $file } 'NamePattern'
    $pc.Recordings.SaveTimeFormat = 'yyyyMMdd'
    $pc.Recordings.Skip = @('EXAMPLE')
    Write-SetupJson $file $pc
    Assert-SetupError { & $setup -ConfigPath $file } 'NamePattern'
    $pc.Recordings.Skip = @()
    $pc.Recordings.NamePattern = '\A.+ (?<saved>\d{8})\.mov\z'
    [IO.File]::WriteAllText("$recorder/example/custom 20410101.mov", '')
    Write-SetupJson $file $pc
    $valid = & $setup -ConfigPath $file
    Assert-Setup ($valid.Status -eq 'Preview') 'Setup rejected a custom matching name.'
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
    foreach ($aliasValue in '-bad', @(), @('two', 'names'), $true, 12345, ('alias' + [char]10)) {
        $pc.Telegram.SshTarget = $aliasValue
        Write-SetupJson $file $pc
        Assert-SetupError { & $setup -ConfigPath $file } 'SshTarget'
    }
    $pc.Telegram.SshTarget = 'publish'
    Write-SetupJson $file $pc
    $split = & $setup -ConfigPath $file
    Assert-Setup ('Ssh' -in $split.RequiredTools -and 'Claude' -in $split.RequiredTools) 'The split PC omitted SSH or Claude.'
    Assert-Setup (-not [IO.Path]::Exists($pc.Setup.Paths.Library)) 'An invalid plan or preview wrote PC files.'
    $badPath = Join-Path $root.FullName '%TEMP%.json'
    Write-SetupJson $badPath $pc
    Assert-SetupError { & $setup -ConfigPath $badPath -Schedule Install } 'variable references'
    Assert-SetupError { & $setup -ConfigPath $badPath -Apply -StoreToken -Schedule Install } 'variable references'
    Assert-Setup (-not [IO.Path]::Exists($pc.Setup.Paths.Work)) 'The schedule path error came after a write.'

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
    foreach ($folder in 'Work', 'Taste', 'Quarantine') {
        $previous = $pc.Setup.Paths[$folder]
        $pc.Setup.Paths[$folder] = "$work/absent/child"
        Write-SetupJson $file $pc
        Assert-SetupError { Invoke-ClipSetup -ConfigPath $file -Apply } 'archive'
        Assert-Setup (-not [IO.Directory]::Exists("$work/absent")) 'A data path created the offline archive.'
        $pc.Setup.Paths[$folder] = $previous
    }
    $pc.Setup.Paths.Archive = "$work/pc/absent"
    Write-SetupJson $file $pc
    $action = if ($IsWindows) { 'Install' } else { 'Keep' }
    $prepared = Invoke-ClipSetup -ConfigPath $file -Schedule $action -Apply
    Assert-Setup ($prepared.Status -eq 'Applied' -and (!$IsWindows -or $prepared.Schedule -eq 'Installed')) 'The PC did not apply.'
    foreach ($folder in 'Work', 'Library', 'Taste', 'Quarantine') {
        Assert-Setup ([IO.Directory]::Exists($pc.Setup.Paths[$folder])) "Setup did not create $folder."
    }
    Assert-Setup (-not [IO.Path]::Exists($pc.Setup.Paths.Archive)) 'Setup created an offline archive.'
    Assert-Setup (-not [IO.Path]::Exists($pc.Setup.Paths.GoldManifest)) 'Setup bypassed manifest creation.'
    if ($IsLinux) {
        Assert-SetupError { Invoke-ClipSetup -ConfigPath $file -Schedule Install -Apply } 'complete runner'
        Write-SetupJson $file $service
    }
    [IO.File]::Delete("$project/Invoke-ClipConveyor.ps1")
    Assert-SetupError { Invoke-ClipSetup -ConfigPath $file -Schedule Install -Apply } 'complete runner'
    "Setup passed $script:assertions assertions."
}
finally {
    $env:GIT_CONFIG_GLOBAL = $globalConfig
    $env:GIT_CONFIG_NOSYSTEM = $systemPolicy
    Clear-SetupFixture $root
}
