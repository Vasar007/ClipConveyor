#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Support.ps1"
Import-Module -Name "$PSScriptRoot/../../Sources/Setup/Setup.psm1" -Force

$root = [IO.Directory]::CreateTempSubdirectory('clip-setup-test-')
try {
    $file = Join-Path $root.FullName 'source.json'
    $export = Join-Path $root.FullName 'target.json'
    $work = Join-Path $root.FullName 'work'
    $base = @{ Setup = @{ Paths = @{ Work = $work } } }
    Write-SetupJson $file $base
    $map = (Get-ClipConfiguration $file).Setup.StageMap
    Assert-Setup ($map.Intake -eq 'PC' -and $map.Poller -eq 'PC' -and $map.Post -eq 'PC') 'The PC lost a local stage.'

    $base.Setup.Preset = 'Split'
    $base.Setup.LocalTarget = 'Service'
    $base.Setup.Targets = @{ Service = @{ Paths = @{ Work = "$work/service" } } }
    Write-SetupJson $file $base
    $loaded = Get-ClipConfiguration $file
    Assert-Setup ($loaded.Setup.Paths.Work -eq "$work/service" -and
        $loaded.Setup.StageMap.Poller -eq 'Service' -and $loaded.Setup.StageMap.Post -eq 'Service' -and
        $loaded.Setup.StageMap.Review -eq 'PC') 'Split assigned a sender or a poller to the wrong host.'

    foreach ($case in @(
        @{ Name = 'CloudMedia'; Cut = 'PC'; Review = 'Worker'; Poller = 'Worker' }
        @{ Name = 'RemoteJudge'; Cut = 'PC'; Review = 'PC'; Poller = 'Service' }
        @{ Name = 'RemoteMedia'; Cut = 'Worker'; Review = 'Service'; Poller = 'Service' }
        @{ Name = 'SharedLibrary'; Cut = 'Worker'; Review = 'Service'; Poller = 'Service' }
    )) {
        $base.Setup.Preset = $case.Name
        Write-SetupJson $file $base
        $plan = Invoke-ClipSetup -ConfigPath $file
        Assert-Setup (!$plan.Runnable -and $plan.StageMap.Cut -eq $case.Cut -and
            $plan.StageMap.Judge -eq 'Worker' -and $plan.StageMap.Review -eq $case.Review -and
            $plan.StageMap.Poller -eq $case.Poller) "Incorrect map for $($case.Name)."
        Assert-SetupError { Get-ClipConfiguration $file } 'needs remote stages'
    }
    Assert-Setup ($plan.StageMap.Transfer.Via -eq 'Storage') 'The storage route is missing.'
    Assert-SetupError { Invoke-ClipSetup -ConfigPath $file -Schedule Install -Apply } 'needs remote stages'
    Assert-Setup (-not [IO.Path]::Exists($work)) 'The preview made a work folder.'

    $base.Setup.Preset = 'Split'
    foreach ($invalid in @(
        @{ Map = @{ Poller = @('PC', 'Service') }; Error = 'exactly one' }
        @{ Map = @{ Poller = '' }; Error = 'exactly one' }
        @{ Map = @{ Post = 'Unknown' }; Error = 'known computer' }
        @{ Map = @{ Cut = 'Storage' }; Error = 'storage share' }
        @{ Map = @{ Prepare = 'Service' }; Error = 'raw file access' }
        @{ Map = @{ Convert = 'Worker' }; Error = 'guard' }
        @{ Map = @{ Guard = @('Storage') }; Error = 'guard' }
        @{ Map = @{ Wrong = 'PC' }; Error = 'unknown stage' }
        @{ Map = @{ Guard = @('PC', 'Worker'); Intake = 'Worker' }; Error = 'transfer to the Linux intake' }
        @{ Map = @{ Transfer = @{ From = 'Worker'; To = 'PC' } }; Error = 'guard the upload' }
        @{ Map = @{ Transfer = @{ From = 'PC'; To = 'Worker'; Via = 'PC' } }; Error = 'storage share' }
    )) {
        $base.Setup.StageMap = $invalid.Map
        Write-SetupJson $file $base
        Assert-SetupError { Invoke-ClipSetup -ConfigPath $file -ExportPath $export -Apply } $invalid.Error
        Assert-Setup (-not [IO.Path]::Exists($export)) 'A rejected map changed the configuration.'
    }

    $base.Setup.StageMap = @{ Guard = @('PC', 'Render'); Convert = 'Render' }
    $base.Setup.Targets.Render = @{
        Kind = 'Linux'
        Address = 'render'
        RawAccess = $true
        Paths = @{ Work = '/srv/processing' }
        Tools = @{ FFmpeg = 'ffmpeg' }
    }
    $base.Sample = @{ Flag = $false; Names = @('first') }
    Write-SetupJson $file $base
    $original = [IO.File]::ReadAllText($file)
    $preview = Invoke-ClipSetup -ConfigPath $file -ExportPath $export
    Assert-Setup ($preview.Status -eq 'Preview' -and -not [IO.Path]::Exists($export)) 'Export ran without approval.'
    $saved = Invoke-ClipSetup -ConfigPath $file -ExportPath $export -Apply
    $result = Get-Content -LiteralPath $export -Raw | ConvertFrom-Json -AsHashtable
    Assert-Setup ($saved.Status -eq 'Exported' -and $result.Setup.StageMap.Convert -eq 'Render' -and
        $result.Setup.StageMap.Poller -eq 'Service' -and !$result.Sample.Flag -and
        $result.Sample.Names[0] -eq 'first') 'The saved map lost the override or other values.'
    Assert-Setup ([IO.File]::ReadAllText($file) -ceq $original) 'The export replaced the source file.'
    $first = [IO.File]::ReadAllText($export)
    Assert-SetupError { Invoke-ClipSetup -ConfigPath $file -ExportPath $export -Apply } 'new JSON file'
    Assert-Setup ([IO.File]::ReadAllText($export) -ceq $first) 'The export overwrote a file.'
    $base.Setup.Targets.Render.Paths.Work = 'relative'
    Write-SetupJson $file $base
    Assert-SetupError { Invoke-ClipSetup -ConfigPath $file } 'absolute paths'
    "Stage map passed $script:assertions assertions."
}
finally {
    Clear-SetupFixture $root
}
