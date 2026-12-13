#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Support.ps1"

$root = [IO.Directory]::CreateTempSubdirectory('clip-setup-test-')
try {
    $project = Initialize-SetupFixture $root.FullName
    $null = [IO.Directory]::CreateDirectory("$project/Sources/Sample")
    $null = [IO.Directory]::CreateDirectory("$project/Sources/WithoutDefaults")
    Write-SetupJson "$project/Sources/Sample/Defaults.json" @{
        Nested = @{ Keep = 'here'; Flag = $true }
        Values = @(1, 2)
        TokenBudget = 300
    }
    $module = Import-Module "$project/Sources/Setup/Setup.psm1" -Force -PassThru
    $exports = @('Get-ClipConfiguration', 'Get-ClipStageMap', 'Get-ClipBotToken', 'Test-ClipGuard',
        'Show-ClipNotification', 'Invoke-ClipSetup')
    $difference = Compare-Object $exports @($module.ExportedFunctions.Keys)
    Assert-Setup ($null -eq $difference) 'The module changed its public commands.'
    $file = Join-Path $root.FullName 'private [test].json'
    $work = Join-Path $root.FullName 'data'
    $data = @{
        setup = @{ paths = @{ work = $work }; tools = @{ ffMPEG = 'other-encoder' } }
        SAMPLE = @{
            nested = @{ flag = $false }
            values = @(@{ Title = '2024-01-03T00:00:00+02:00' })
        }
    }
    Write-SetupJson $file $data
    $answers = @(Get-ClipConfiguration -ConfigPath $file)
    Assert-Setup ($answers.Count -eq 1 -and $answers[0] -is [Collections.IDictionary]) 'Expected one dictionary.'
    $config = $answers[0]
    Assert-Setup ($config['sample']['NESTED']['keep'] -eq 'here' -and !$config.Sample.Nested.Flag) 'Lost a sibling value.'
    Assert-Setup ($config.Sample.Values -is [array] -and $config.Sample.Values.Length -eq 1 -and
        $config.Sample.Values[0]['title'] -is [string] -and
        $config.Sample.Values[0]['title'] -ceq '2024-01-03T00:00:00+02:00') 'The array or timestamp changed.'
    Assert-Setup ($config.Setup.Tools.FFmpeg -eq 'other-encoder' -and $config.Setup.Tools.FFprobe -eq 'ffprobe') 'Lost local tools.'
    Assert-Setup (-not [IO.Path]::Exists($work)) 'The loader wrote to the work folder.'

    $data.SAMPLE.values = @()
    $data.setup.paths.work = Join-Path $root.FullName 'next'
    Write-SetupJson $file $data
    $updated = Get-ClipConfiguration -ConfigPath $file
    Assert-Setup ($updated.Setup.Paths.Work -ne $config.Setup.Paths.Work -and
        $updated.Sample.Values -is [array] -and $updated.Sample.Values.Length -eq 0) 'The next run reused old data.'

    Write-SetupJson $file @{ Setup = @{} }
    Assert-SetupError { Get-ClipConfiguration $file } 'Setup.Paths.Work'
    # Give each malformed override a valid base, even when it omits Work.
    $defaults = "$project/Sources/Setup/Defaults.json"
    $schema = Get-Content -LiteralPath $defaults -Raw | ConvertFrom-Json -AsHashtable
    $schema.Paths.Work = $work
    Write-SetupJson $defaults $schema
    foreach ($bad in @(
        @{ Text = '{"Setup":{"a":1,"A":2}}'; Error = 'unique' }
        @{ Text = '{"Setup":{},"Setup":{}}'; Error = 'unique' }
        @{ Text = '{"Setup":{"process":[{"Bot_Token":"private-test-value"}]}}'; Error = 'credentials' }
        @{ Text = '{"Unknown":{"api-key":"private-test-value"}}'; Error = 'credentials' }
        @{ Text = '{"private-test-value":'; Error = 'valid UTF-8 JSON' }
        @{ Text = '[{}]'; Error = 'JSON object' }
        @{ Text = '{"Setup":false}'; Error = 'object for each area' }
        @{ Text = '{"Setup":{"Guard":{"Enabled":"false"}}}'; Error = 'true or false' }
        @{ Text = '{"Setup":{"Guard":{"MaxCpuPercent":101}}}'; Error = 'resource limit' }
        @{ Text = '{"Setup":{"Guard":{"MinFreeMemoryMB":-1}}}'; Error = 'resource limit' }
        @{ Text = '{"Setup":{"Guard":{"Processes":"app"}}}'; Error = 'array' }
        @{ Text = '{"Setup":{"Guard":{"Processes":["*"]}}}'; Error = 'executable names' }
        @{ Text = '{"Setup":{"Guard":{"Processes":["Game.exe "]}}}'; Error = 'executable names' }
        @{ Text = '{"Setup":{"Guard":{"Processes":["bin/Game"]}}}'; Error = 'executable names' }
        @{ Text = '{"Telegram":{"Mode":"unknown"}}'; Error = 'Telegram.Mode' }
        @{ Text = '{"Telegram":{"ServiceWork":"relative"}}'; Error = 'absolute' }
        @{ Text = '{"Setup":{"Preset":"private-test-value"}}'; Error = 'supported.*preset' }
        @{ Text = '{"Sample":{"Weight":1e500}}'; Error = 'number' }
        @{ Text = '{"Sample":{"Weight":1e-500}}'; Error = 'number' }
        @{ Text = '{"Sample":{"Weight":9223372036854775808}}'; Error = 'number' }
        @{ Text = '{"Setup":{"Tools":{"FFprobe":"./probe"}}}'; Error = 'absolute path' }
        @{ Text = '{"Setup":{"Schedule":{"ServiceMinutes":0}}}'; Error = 'schedule interval' }
        @{ Text = '{"Setup":{"Paths":{"Work":"relative"}}}'; Error = 'absolute' }
    )) {
        [IO.File]::WriteAllText($file, $bad.Text)
        Assert-SetupError { Get-ClipConfiguration $file } $bad.Error
    }
    $synthetic = [string](Get-Random -Minimum 100000 -Maximum 999999) + ':' + ('x' * 35)
    Write-SetupJson $file @{ Sample = @{ Nested = @(@{ Display = $synthetic }) } }
    Assert-SetupError { Get-ClipConfiguration $file } 'credentials'
    Assert-SetupError { Get-ClipConfiguration 'private.json' } 'absolute'
    Write-SetupJson $file @{ Setup = @{ Paths = @{ Work = [IO.Path]::GetPathRoot($work) } } }
    Assert-SetupError { Get-ClipConfiguration $file } 'file system root'

    $repo = Join-Path $root.FullName 'other'
    $null = [IO.Directory]::CreateDirectory("$repo/data")
    $null = [IO.Directory]::CreateDirectory("$repo/.git")
    $data = @{ Setup = @{ Paths = @{ Work = "$repo/data/new/child" } } }
    Write-SetupJson $file $data
    Assert-SetupError { Get-ClipConfiguration $file } 'Git repository'
    Assert-SetupError { Get-ClipConfiguration "$repo/data/not-created.json" } 'Git repository'
    Assert-SetupError { Invoke-ClipSetup -ConfigPath "$repo/data/removed.json" -Schedule Remove } 'Git repository'
    $data.Setup.Paths = @{ Work = $work; GoldManifest = "$repo/data/protected.json"; Archive = "$work/offline" }
    Write-SetupJson $file $data
    $metadata = Get-ClipConfiguration $file
    Assert-Setup ($metadata.Setup.Paths.GoldManifest -eq "$repo/data/protected.json" -and
        -not [IO.Path]::Exists("$work/offline")) 'An external manifest or unavailable archive blocked the run.'
    $data.Setup.Paths.GoldManifest = "$project/metadata.json"
    Write-SetupJson $file $data
    Assert-SetupError { Get-ClipConfiguration $file } 'code checkout'

    $absent = Join-Path $root.FullName 'planned'
    foreach ($locations in @(
        @{ Library = $absent; GoldManifest = $absent }
        @{ GoldManifest = $absent; Taste = "$absent/guidance" }
        @{ Quarantine = "$absent/deleted"; Library = "$absent/deleted/" }
        @{ Recorder = $absent; Library = "$absent/imported" }
        @{ Library = $absent; Archive = "$absent/archive" }
        @{ Library = "$absent/data"; Quarantine = $absent }
        @{ Library = $absent; Taste = "$absent/" }
        @{ GoldManifest = "$work/Telegram" }
        @{ GoldManifest = "$work/Telegram/Sandbox/PC" }
        @{ GoldManifest = "$work/Telegram/Sandbox/Service" }
        @{ GoldManifest = "$work/Telegram/Sandbox/Bot" }
    )) {
        $locations.Work = $work
        $data.Setup.Paths = $locations
        Write-SetupJson $file $data
        Assert-SetupError { Get-ClipConfiguration $file } 'separate'
    }
    Assert-Setup (-not [IO.Path]::Exists($absent)) 'An invalid layout created folders.'
    $workspace = Join-Path $root.FullName 'occupied'
    $null = [IO.Directory]::CreateDirectory($workspace)
    [IO.File]::WriteAllText("$workspace/Telegram", 'keep')
    foreach ($layout in @(
        @{ Setup = @{ Paths = @{ Work = $workspace } } }
        @{ Setup = @{ Paths = @{ Work = $work; Library = "$workspace/Telegram/" } } }
        @{ Setup = @{ Paths = @{ Work = $work } }; Telegram = @{ ServiceWork = $workspace } }
    )) {
        Write-SetupJson $file $layout
        Assert-SetupError { Get-ClipConfiguration $file } 'folder'
    }
    Assert-Setup ([IO.File]::ReadAllText("$workspace/Telegram") -ceq 'keep') 'The blocked file changed.'
    $state = Join-Path $root.FullName 'state'
    $null = [IO.Directory]::CreateDirectory("$state/Telegram")
    [IO.File]::WriteAllText("$state/Telegram/Sandbox", 'preserve')
    foreach ($layout in @(
        @{ Setup = @{ Paths = @{ Work = $state } } }
        @{ Setup = @{ Paths = @{ Work = $work } }; Telegram = @{ ServiceWork = $state } }
    )) {
        Write-SetupJson $file $layout
        Assert-SetupError { Get-ClipConfiguration $file } 'folder'
    }
    $null = [IO.Directory]::CreateDirectory("$state/Telegram/Live")
    [IO.File]::WriteAllText("$state/Telegram/Live/Service", 'preserve')
    $layout = @{ Setup = @{ Paths = @{ Work = $state }; Preset = 'Split' }; Telegram = @{ Mode = 'Live' } }
    Write-SetupJson $file $layout
    Assert-Setup ((Get-ClipConfiguration $file).Setup.LocalTarget -eq 'PC') 'An unused service folder blocked the split PC.'
    $layout.Setup.LocalTarget = 'Service'
    Write-SetupJson $file $layout
    Assert-SetupError { Get-ClipConfiguration $file } 'folder'

    $linkedCheckout = Join-Path $root.FullName 'linked checkout'
    $null = [IO.Directory]::CreateDirectory($linkedCheckout)
    [IO.File]::WriteAllText("$linkedCheckout/.git", 'gitdir: other')
    $data.Setup.Paths = @{ Work = $work; Taste = "$linkedCheckout/guidance" }
    Write-SetupJson $file $data
    Assert-SetupError { Get-ClipConfiguration $file } 'Git repository'
    $data.Setup.Paths = @{ Work = "$project/empty" }
    Write-SetupJson $file $data
    Assert-SetupError { Get-ClipConfiguration $file } 'code checkout'

    $bare = Join-Path $root.FullName 'bare'
    $null = [IO.Directory]::CreateDirectory("$bare/refs")
    $null = [IO.Directory]::CreateDirectory("$bare/objects")
    [IO.File]::WriteAllText("$bare/HEAD", 'ref: refs/heads/main')
    $data.Setup.Paths = @{ Work = "$bare/scratch" }
    Write-SetupJson $file $data
    Assert-SetupError { Get-ClipConfiguration $file } 'Git repository'

    $link = Join-Path $root.FullName 'alias'
    $kind = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $kind -Path $link -Target "$repo/data"
    foreach ($field in 'Work', 'Taste') {
        $data.Setup.Paths = @{ Work = $work }
        $data.Setup.Paths[$field] = "$link/missing/child"
        Write-SetupJson $file $data
        Assert-SetupError { Get-ClipConfiguration $file } 'links or junctions'
    }
    $null = [IO.Directory]::CreateDirectory($work)
    $null = New-Item -ItemType $kind -Path "$work/Telegram" -Target "$repo/data"
    $data.Setup.Paths = @{ Work = $work }
    Write-SetupJson $file $data
    Assert-SetupError { Get-ClipConfiguration $file } 'links or junctions'
    Assert-Setup (-not [IO.Path]::Exists("$repo/data/missing")) 'A rejected path changed the repository.'
    "Configuration passed $script:assertions assertions."
}
finally {
    Clear-SetupFixture $root
}
