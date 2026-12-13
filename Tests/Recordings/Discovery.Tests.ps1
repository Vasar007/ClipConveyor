#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

function Write-TestRecording {
    param([string]$Directory, [string]$Name, [string]$Data = 'abc')

    $null = [IO.Directory]::CreateDirectory($Directory)
    $path = [IO.Path]::Combine($Directory, $Name)
    [IO.File]::WriteAllText($path, $Data)
    return $path
}

$config = New-RecordingFixture
try {
    $rules = $config.Recordings
    $rules.StabilitySeconds = 0
    $root = $config.Setup.Paths.Recorder
    $arena = [IO.Path]::Combine($root, 'Arena[1]')
    $side = [IO.Path]::Combine($root, 'Side')
    $before = Write-TestRecording $arena 'Race 2040.03.01 - 02.59.59.01.DVR.mp4'
    $at = Write-TestRecording $arena 'Race 2040.03.01 - 03.00.00.02.dvr.MP4'
    $other = Write-TestRecording $side 'Sport 2040.06.01 - 04.00.00.03.DVR.mp4'
    $null = Write-TestRecording $arena 'Race 2041.02.29 - 12.30.00.10.DVR.mp4'
    $null = Write-TestRecording $arena 'Race 2040.03.01 - 15.10.11.01.DVR.mp4.tmp'
    $null = Write-TestRecording $arena 'Race 2040.03.01 - 18.00.00.99.DVR.mp4' ''
    $nested = Write-TestRecording ([IO.Path]::Combine($arena, 'Nested')) ([IO.Path]::GetFileName($at))
    $outside = Write-TestRecording $config.Setup.Paths.Library ([IO.Path]::GetFileName($at))

    $pending = @(Find-ClipRecording -Config $config)
    Assert-Recording ($pending.Count -eq 2 -and $pending.Folder -contains 'Side' -and
        $pending.Folder -contains 'Arena[1]') 'Ask once for each unknown folder.'
    foreach ($item in $pending) {
        Assert-Recording ($item.Status -eq 'Approval' -and $item.Count -eq 2) 'Approval exposed file details.'
    }

    $rules.Allow = @('ARENA[1]', 'Side')
    $rules.Skip = @('side')
    $rules.GameMap['arena[1]'] = 'Racing'
    $ready = @(Find-ClipRecording -Config $config)
    Assert-Recording ($ready.Count -eq 2 -and $ready.Path -contains $at -and
        $ready.Path -contains $before) 'Expected only the valid recordings in the approved folder.'
    $early = $ready | Where-Object Path -EQ $before
    $boundary = $ready | Where-Object Path -EQ $at
    Assert-Recording ($early.Status -eq 'Ready' -and $early.Folder -ceq 'Arena[1]' -and
        $early.Game -ceq 'Racing' -and $early.Size -is [long] -and $early.Size -eq 3 -and
        $early.LastWriteTicks -is [long] -and
        $early.LastWriteTicks -eq [IO.File]::GetLastWriteTimeUtc($before).Ticks) 'Wrong game, size or UTC write time.'
    $local = [datetime]::new(2040, 3, 1, 2, 59, 59)
    $saved = [datetimeoffset]::Parse($early.SavedAt, [cultureinfo]::InvariantCulture)
    Assert-Recording ($early.SavedAt -is [string] -and $early.SavedAt -match 'T.*[+-]\d\d:\d\d$' -and
        $saved.DateTime -eq $local -and $saved.Offset -eq [TimeZoneInfo]::Local.GetUtcOffset($local) -and
        $early.Day -ceq '2040/02/29' -and $boundary.Day -ceq '2040/03/01') 'Apply the cutoff to the local save time.'

    $rules.Skip = @()
    $rules.GameMap['Side'] = '../invalid'
    foreach ($folder in 'Arena[1]', $arena) {
        $items = @(Find-ClipRecording -Config $config -Folder $folder)
        Assert-Recording ($items.Count -eq 2 -and $items.Path -contains $at -and
            $items.Path -contains $before) 'Limit the folder scan to that direct child.'
    }
    $one = @(Find-ClipRecording -Config $config -File $at)
    Assert-Recording ($one.Count -eq 1 -and $one[0].Path -eq $at) 'A file scope included sibling files.'
    Assert-RecordingError { Find-ClipRecording -Config $config -File $other } 'name'
    $rules.GameMap.Remove('Side')
    $one = @(Find-ClipRecording -Config $config -File $other)
    Assert-Recording ($one.Count -eq 1 -and $one[0].Path -eq $other -and
        $one[0].Game -eq 'Side') 'Find only that file and use the folder name when no mapping exists.'
    Assert-RecordingError { Find-ClipRecording -Config $config -File $nested } 'name|direct'
    Assert-RecordingError { Find-ClipRecording -Config $config -File $outside } 'inside'
    Assert-RecordingError { Find-ClipRecording -Config $config -File 'relative.mp4' } 'absolute'
    Assert-RecordingError { Find-ClipRecording -Config $config -Folder '../Side' } 'name|direct'
    Assert-RecordingError { Find-ClipRecording -Config $config -Folder ([IO.Path]::GetDirectoryName($nested)) } 'name|direct'
    Assert-RecordingError { Find-ClipRecording -Config $config -File $at -Folder $arena } 'parameter set'

    $link = [IO.Path]::Combine($root, 'Mirror')
    $type = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $type -Path $link -Target $side
    try {
        Assert-Recording (@(Find-ClipRecording -Config $config).Count -eq 3) 'Skip linked folders.'
        Assert-RecordingError { Find-ClipRecording -Config $config -Folder $link } 'link'
    }
    finally { Remove-Item -LiteralPath $link -Force }

    [IO.File]::Delete($before)
    & (Get-Module Recordings) {
        param($settings, $path, $sibling, $directory)
        $metadata = Get-RecordingInfo -Config $settings -Path $path
        if ($metadata.Path -ne $path -or $metadata.Game -ne 'Racing' -or $metadata.Day -ne '2040/02/29') {
            throw 'Recovery needs the metadata after a source file moves.'
        }
        $scope = @{ Config = $settings; Path = $path }
        if (!(Test-RecordingScope @scope -File $path) -or !(Test-RecordingScope @scope -Folder $directory) -or
            !(Test-RecordingScope @scope -File '' -Folder $null) -or (Test-RecordingScope @scope -File $sibling) -or
            (Test-RecordingScope @scope -Folder 'Side')) {
            throw 'Recovery must match the missing source against the requested scope.'
        }
        $settings.Recordings.Skip = @('Arena[1]')
        if (Get-RecordingInfo -Config $settings -Path $path) { throw 'Skip takes priority during recovery.' }
    } $config $before $at $arena

    $rules.CutoffHour = 5
    $rules.NamePattern = '\A(?<saved>\d{8}_\d{6})\.mov\z'
    $rules.SaveTimeFormat = 'yyyyMMdd_HHmmss'
    $custom = Write-TestRecording $side '20410101_041500.mov'
    $one = @(Find-ClipRecording -Config $config -Folder 'Side')
    Assert-Recording ($one.Count -eq 1 -and $one[0].Path -eq $custom -and
        $one[0].Day -eq '2040/12/31') 'Use the configured pattern, date format and cutoff.'

    $variant = 'Si' + [char]0x00AD + 'de'
    $null = Write-TestRecording ([IO.Path]::Combine($root, $variant)) ([IO.Path]::GetFileName($custom))
    $unknown = @(Find-ClipRecording -Config $config -Folder $variant)
    Assert-Recording ($unknown.Count -eq 1 -and $unknown[0].Status -eq 'Approval') 'A soft hyphen changes the folder name.'
}
finally { Remove-RecordingFixture -Config $config }

$config = New-RecordingFixture
try {
    $config.Recordings.Allow = @('North', 'South')
    $config.Recordings.StabilitySeconds = 2
    $north = [IO.Path]::Combine($config.Setup.Paths.Recorder, 'North')
    $south = [IO.Path]::Combine($config.Setup.Paths.Recorder, 'South')
    $stable = Write-TestRecording $north 'Still 2040.07.01 - 11.00.00.00.DVR.mp4'
    $locked = Write-TestRecording $south 'Locked 2040.07.01 - 11.01.00.00.DVR.mp4'
    $change = @{
        Calls = 0
        Growing = Write-TestRecording $north 'Grow 2040.07.01 - 11.02.00.00.DVR.mp4'
        Touched = Write-TestRecording $south 'Touch 2040.07.01 - 11.03.00.00.DVR.mp4'
        Removed = Write-TestRecording $south 'Gone 2040.07.01 - 11.04.00.00.DVR.mp4'
        Busy = Write-TestRecording $north 'Busy 2040.07.01 - 11.05.00.00.DVR.mp4'
        First = [IO.File]::Open($locked, 'Open', 'ReadWrite', 'None')
    }
    try {
        $ready = @(& (Get-Module Recordings) {
            param($settings, $changes)

            # Make changes between scans without racing a timer.
            function Invoke-SampleChange {
                param([double]$Seconds)
                if ($Seconds -ne 2) { throw 'Use the configured interval.' }
                $changes.Calls++
                $changes.First.Dispose()
                $changes.Second = [IO.File]::Open($changes.Busy, 'Open', 'ReadWrite', 'None')
                $original = [IO.File]::GetLastWriteTimeUtc($changes.Growing)
                [IO.File]::AppendAllText($changes.Growing, 'x')
                [IO.File]::SetLastWriteTimeUtc($changes.Growing, $original)
                $time = [IO.File]::GetLastWriteTimeUtc($changes.Touched)
                [IO.File]::SetLastWriteTimeUtc($changes.Touched, $time.AddMinutes(1))
                [IO.File]::Delete($changes.Removed)
            }

            Set-Alias -Name Start-Sleep -Value Invoke-SampleChange -Scope Local
            Find-ClipRecording -Config $settings
            if ($changes.Calls -ne 1) { throw 'All folders must share one pause between scans.' }
        } $config $change)
        Assert-Recording ($ready.Count -eq 1 -and $ready[0].Path -eq $stable) 'Only the stable, unlocked file can pass.'
    }
    finally {
        $change.First.Dispose()
        if ($change.Second) { $change.Second.Dispose() }
    }
}
finally { Remove-RecordingFixture -Config $config }

'Discovery tests passed.'
