#Requires -Version 7.4

$ErrorActionPreference = 'Stop'
$recordingModule = [IO.Path]::GetFullPath("$PSScriptRoot/../../Sources/Recordings")
Import-Module "$recordingModule/Recordings.psm1" -Force
$recordingRoots = [Collections.Generic.HashSet[string]]::new()

function New-RecordingFixture {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (!$PSCmdlet.ShouldProcess('Temporary storage', 'Create test folders')) { return }
    $root = [IO.Directory]::CreateTempSubdirectory('recordings-').FullName
    $null = $recordingRoots.Add($root)
    $paths = @{ GoldManifest = [IO.Path]::Combine($root, 'gold.json') }
    foreach ($name in 'Recorder', 'Library', 'Quarantine', 'Archive', 'Work') {
        $paths[$name] = [IO.Directory]::CreateDirectory([IO.Path]::Combine($root, $name)).FullName
    }
    $defaults = Get-Content -LiteralPath "$recordingModule/Defaults.json" -Raw | ConvertFrom-Json -AsHashtable
    return @{ Setup = @{ Paths = $paths }; Recordings = $defaults }
}

function Remove-RecordingFixture {
    [CmdletBinding(SupportsShouldProcess)]
    param([Collections.IDictionary]$Config)

    $root = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Config.Setup.Paths.Work))
    if (!$PSCmdlet.ShouldProcess($root, 'Remove test folders')) { return }
    if (!$recordingRoots.Remove($root)) { throw 'This test does not own that folder.' }
    [IO.Directory]::Delete($root, $true)
}

function Assert-Recording {
    param([bool]$Condition, [string]$Message)

    if (!$Condition) { throw $Message }
}

function Assert-RecordingError {
    param([scriptblock]$Action, [string]$Pattern)

    try { $null = & $Action }
    catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        return
    }
    throw "Expected an error that matched $Pattern."
}

function Write-FixtureFile {
    param([string]$Path, [string]$Content)

    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Content)
    return [IO.Path]::GetFullPath($Path)
}

function Protect-FixtureBin {
    & (Get-Module Recordings) {
        $adapter = Get-Command Invoke-RecordingRecycle -CommandType Function -ErrorAction Stop
        if ($adapter.ModuleName -ne 'Recordings') { throw 'The test cannot isolate the recycle adapter.' }
        function script:Invoke-RecordingRecycle { throw 'The test needs a recycle double.' }
    }
}

function Add-FixtureRecord {
    [CmdletBinding(SupportsShouldProcess)]
    param($Config, [string]$Name)

    if (!$PSCmdlet.ShouldProcess($Name, 'Add a test file')) { return }
    $path = Write-FixtureFile "$($Config.Setup.Paths.Library)/Arena/2040/04/12/$Name.mp4" $Name
    return Register-ClipRecording -Config $Config -Path $path -Game Arena -SavedAt '2040-04-12T08:30:00+02:00'
}
