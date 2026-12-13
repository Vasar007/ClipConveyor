using namespace System.IO

function New-RunFixture {
    [CmdletBinding(SupportsShouldProcess)]
    param([switch] $Service, [ValidateSet('Telegram', 'Recordings')] [string] $RealModule)

    if (!$PSCmdlet.ShouldProcess('Temporary folder', 'Create the test checkout')) { return }
    $base = [Directory]::CreateTempSubdirectory('clip-run-')
    $checkout = Join-Path $base.FullName 'test checkout'
    $sources = [Directory]::CreateDirectory((Join-Path $checkout 'Sources')).FullName
    Copy-Item -LiteralPath "$PSScriptRoot/../../Invoke-ClipConveyor.ps1" -Destination $checkout
    Copy-Item -LiteralPath "$PSScriptRoot/../../Sources/Pipeline" -Destination $sources -Recurse
    $areas = @('Setup', 'Telegram')
    if (!$Service) { $areas += 'Media', 'Judge', 'Recordings' }
    foreach ($name in $areas) {
        if ($name -eq $RealModule) {
            Copy-Item -LiteralPath "$PSScriptRoot/../../Sources/$name" -Destination $sources -Recurse
            continue
        }
        $null = [Directory]::CreateDirectory("$sources/$name")
        Copy-Item -LiteralPath "$PSScriptRoot/Doubles/$name.psm1" -Destination "$sources/$name/"
    }
    $paths = @{ Work = (Join-Path $base.FullName 'work') }
    if (!$Service) {
        foreach ($name in 'Recorder', 'Library') {
            $paths[$name] = [Directory]::CreateDirectory((Join-Path $base.FullName $name)).FullName
        }
    }
    $role = if ($Service) { 'Service' } else { 'PC' }
    $config = @{
        Setup = @{
            Paths = $paths
            LocalTarget = $role
            Preset = 'Split'
            StageMap = @{ Poller = 'Service'; Post = 'Service' }
        }
        Recordings = @{ Allow = @('Arena'); Skip = @(); GameMap = @{}; RetentionEnabled = $true; IntakeMode = 'Copy' }
        Pipeline = Get-Content -LiteralPath "$sources/Pipeline/Defaults.json" -Raw | ConvertFrom-Json -AsHashtable
        Judge = @{ MaxBudgetUsd = 1.75 }
        Telegram = @{ Mode = 'Sandbox'; LongSeconds = 330 }
        Test = @{
            Calls = [Collections.Generic.List[string]]::new()
            Duration = 60
            Snapshot = @{
                Status = 'Synced'; Folders = @(); Long = @(); Raws = @(); Queue = @()
                StockFull = $false; Events = @()
            }
        }
    }
    if ($RealModule) {
        $config[$RealModule] = Get-Content -LiteralPath "$sources/$RealModule/Defaults.json" -Raw |
            ConvertFrom-Json -AsHashtable
    }
    return @{ Root = $base; Config = $config; Script = "$checkout/Invoke-ClipConveyor.ps1" }
}

function Add-RunInput {
    param($Case, [string] $Name = 'first', [string] $Folder = 'Arena', [string] $Content = $Name)

    $dir = [Directory]::CreateDirectory((Join-Path $Case.Config.Setup.Paths.Recorder $Folder))
    $path = Join-Path $dir.FullName "$Name.mp4"
    [File]::WriteAllText($path, $Content)
    return $path
}

function Invoke-RunFixture {
    param($Case, [string] $File, [string] $Folder, [switch] $DryRun)

    $config = $Case.Config
    Import-Module "$($Case.Root.FullName)/test checkout/Sources/Pipeline/Pipeline.psm1" -Scope Local
    $config.Test.Calls.Clear()
    $scope = @{}
    if ($File) { $scope.File = $File }
    if ($Folder) { $scope.Folder = $Folder }
    $result = Invoke-ClipPipeline -Role $config.Setup.LocalTarget -Config $config -DryRun:$DryRun @scope
    if ($result -isnot [Collections.IDictionary]) { throw 'The pipeline emitted extra output.' }
    return $result
}

function Read-RunRecord {
    param($Case)

    $folder = Join-Path $Case.Config.Setup.Paths.Work 'Recordings'
    if ([Directory]::Exists($folder)) {
        foreach ($file in [Directory]::EnumerateFiles($folder, '*.json')) {
            ConvertFrom-Json -InputObject ([File]::ReadAllText($file)) -AsHashtable
        }
    }
}

function Get-TestDrop {
    param($Raw)

    foreach ($clip in $Raw.Candidates) {
        @{ Id = $clip.Id; Decision = 'Drop'; Actor = 'Owner'; DropReason = 'raw decision' }
    }
}

function Clear-RunFixture {
    [CmdletBinding(SupportsShouldProcess)]
    param($Case)

    $root = $Case.Root
    $temp = [Path]::TrimEndingDirectorySeparator([Path]::GetTempPath())
    if (!$root.Name.StartsWith('clip-run-') -or $root.Parent.FullName -ne $temp -or $root.LinkTarget) {
        throw 'Unexpected test folder.'
    }
    if ($PSCmdlet.ShouldProcess($root.FullName, 'Remove the test checkout')) {
        Remove-Item -LiteralPath $root.FullName -Recurse -Force
    }
}
