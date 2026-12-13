function ConvertTo-ClipValue {
    param([System.Text.Json.JsonElement] $Element, $Value)

    # ConvertFrom-Json alone drops duplicate names and converts dates on PowerShell 7.4.
    switch ($Element.ValueKind) {
        'Object' {
            $result = @{}
            foreach ($property in $Element.EnumerateObject()) {
                $name = $property.Name
                if ([string]::IsNullOrWhiteSpace($name) -or $result.ContainsKey($name)) {
                    throw 'Use unique, nonempty JSON keys. Key names ignore case.'
                }
                $key = $name -replace '[^a-z0-9]', ''
                if ($key -match '(token|password|passphrase|secrets?|apikey|privatekey|credentials?|authorization)$') {
                    throw 'Remove credentials from the JSON file. Use the local secret store.'
                }
                $result[$name] = ConvertTo-ClipValue $property.Value $Value[$name]
            }
            return $result
        }
        'Array' {
            $array = [object[]]::new($Element.GetArrayLength())
            for ($i = 0; $i -lt $array.Length; $i++) {
                $array[$i] = ConvertTo-ClipValue $Element[$i] $Value[$i]
            }
            return ,$array
        }
        'String' {
            $text = $Element.GetString()
            if ($text -match '\d{5,}:[a-z0-9_-]{20,}|-----BEGIN [^-]*PRIVATE KEY-----') {
                throw 'Remove credentials from the JSON file. Use the local secret store.'
            }
            return $text
        }
        'Number' {
            # A zero disables a limit. Do not silently round a nonzero value down to zero.
            if ($Value -is [bigint] -or -not [double]::IsFinite($Value) -or
                ($Value -eq 0 -and $Element.GetRawText() -match '\A-?[0.]*[1-9]')) {
                throw 'Use a JSON number in the supported range.'
            }
            return $Value
        }
        default { return $Value }
    }
}

function Read-ClipJson {
    param([string] $Path)

    try {
        $json = [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false, $true))
        $document = [System.Text.Json.JsonDocument]::Parse($json)
    }
    catch {
        # The parser can include a private value in its diagnostic.
        throw 'Cannot read the configuration. Use a valid UTF-8 JSON object.'
    }
    try {
        if ($document.RootElement.ValueKind -ne 'Object') {
            throw 'The configuration must be a JSON object.'
        }
        try {
            $values = ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate -ErrorAction Stop
        }
        catch {
            throw 'Cannot decode the configuration. Use a valid JSON object.'
        }
        return ConvertTo-ClipValue $document.RootElement $values
    }
    finally {
        $document.Dispose()
    }
}

function Merge-ClipObject {
    param([System.Collections.IDictionary] $Base, [System.Collections.IDictionary] $Override)

    foreach ($key in $Override.psbase.Keys) {
        if ($Base[$key] -is [System.Collections.IDictionary] -and
            $Override[$key] -is [System.Collections.IDictionary]) {
            Merge-ClipObject $Base[$key] $Override[$key]
        }
        else {
            $Base[$key] = $Override[$key]
        }
    }
}

function Assert-ClipExternalPath {
    param([string] $Path, [switch] $Reference, [switch] $Archive, [switch] $Folder)

    if (-not [IO.Path]::IsPathFullyQualified($Path) -or $Path -match '[\x00-\x1f]' -or
        $Path -match '(^|[\\/])\.\.?([\\/]|$)' -or
        ($IsWindows -and ($Path -match '^[\\/]{2}[?.][\\/]|[. ]([\\/]|$)|[<>"|?*]' -or
            $Path.Substring(2).Contains(':')))) {
        throw 'Use an absolute data path without device names or relative segments.'
    }

    $full = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Path))
    if ($full -eq [IO.Path]::GetPathRoot($full)) {
        throw 'Choose a data folder below the file system root.'
    }

    # The mover inspects a network archive when it is available. Setup never mounts it.
    if ($Archive -and $IsWindows -and $full.StartsWith('\\')) { return }

    $parents = [Collections.Generic.Stack[string]]::new()
    for ($cursor = $full; $cursor; $cursor = [IO.Path]::GetDirectoryName($cursor)) {
        if ($cursor -eq $script:ProjectRoot -or [IO.Path]::GetFileName($cursor) -eq '.git') {
            throw 'Keep data outside the code checkout and Git metadata.'
        }
        $parents.Push($cursor)
    }

    # Inspect a link before any attempt to access its children.
    foreach ($cursor in $parents) {
        try {
            $attributes = [IO.File]::GetAttributes($cursor)
        }
        catch [IO.DirectoryNotFoundException], [IO.FileNotFoundException] {
            return
        }
        catch [IO.IOException] {
            if ($Archive) { return }
            throw
        }
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Use a direct data path without links or junctions.'
        }
        if (-not ($attributes -band [IO.FileAttributes]::Directory)) {
            if ($Folder -or $cursor -ne $full) { throw 'A file blocks the data folder.' }
            continue
        }
        if ($Reference) { continue }

        $marker = [IO.Path]::Combine($cursor, '.git')
        if ([IO.Directory]::Exists($marker) -or [IO.File]::Exists($marker) -or
            ([IO.File]::Exists([IO.Path]::Combine($cursor, 'HEAD')) -and
             [IO.Directory]::Exists([IO.Path]::Combine($cursor, 'objects')) -and
             [IO.Directory]::Exists([IO.Path]::Combine($cursor, 'refs')))) {
            throw 'Keep the private configuration and working data outside every Git repository.'
        }
    }
}

function Test-ClipUnderPath {
    param([string] $Parent, [string] $Child)

    $relative = [IO.Path]::GetRelativePath($Parent, $Child)
    return -not [IO.Path]::IsPathRooted($relative) -and $relative -ne '..' -and
        -not $relative.StartsWith('..' + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal)
}

function Get-ClipStateFolder {
    param([System.Collections.IDictionary] $Config)

    $work = $Config.Setup.Paths.Work
    foreach ($area in 'Setup', 'Media', 'Judge', 'Recordings', 'Pipeline', 'Telegram') {
        [IO.Path]::Combine($work, $area)
    }

    $telegram = $Config['Telegram'] ?? @{}
    $live = $telegram['Mode'] -eq 'Live'
    $mode = if ($live) { 'Live' } else { 'Sandbox' }
    if ($Config.Setup.LocalTarget -eq 'PC') {
        [IO.Path]::Combine($work, 'Telegram', $mode, 'PC')
        if ($live -and $Config.Setup.Preset -eq 'Split') { return }
    }

    # The sandbox can keep the service and bot on a separate shared volume.
    if (-not $live -and $telegram['ServiceWork']) {
        $work = $telegram.ServiceWork
        if ($work -isnot [string]) { throw 'Use an absolute folder for Telegram.ServiceWork.' }
        $work
    }
    $state = [IO.Path]::Combine($work, 'Telegram', $mode)
    [IO.Path]::Combine($state, 'Service', 'Stock')
    if (-not $live) { [IO.Path]::Combine($state, 'Bot') }
}

function Assert-ClipPathLayout {
    param([System.Collections.IDictionary] $Config, [string] $ExportPath)

    $paths = $Config.Setup.Paths
    $folders = @{}
    foreach ($name in 'Work', 'Recorder', 'Library', 'Quarantine', 'Taste', 'Archive') {
        if (-not $paths[$name]) { continue }
        foreach ($other in $folders.psbase.Values) {
            if ([IO.Path]::GetRelativePath($other, $paths[$name]) -eq '.') {
                throw 'Use separate folders for the configured data paths.'
            }
        }
        $folders[$name] = $paths[$name]
    }
    if ($paths.Library) {
        foreach ($peer in $paths.Recorder, $paths.Quarantine, $paths.Archive) {
            if ($peer -and ((Test-ClipUnderPath $peer $paths.Library) -or (Test-ClipUnderPath $paths.Library $peer))) {
                throw 'Use separate, non-nested folders for the library and each transfer endpoint.'
            }
        }
    }
    if ($ExportPath -and $paths.GoldManifest -and (Test-ClipUnderPath $ExportPath $paths.GoldManifest)) {
        throw 'Use a separate file for the export and the protection manifest.'
    }
    # An offline archive must not become available because setup made a child.
    $managed = @(Get-ClipStateFolder $Config)
    if ($paths.Archive) {
        foreach ($child in @($paths.Work, $paths.Taste, $paths.Quarantine) + $managed) {
            if ($child -and (Test-ClipUnderPath $paths.Archive $child)) {
                throw 'Keep work and data folders outside the archive.'
            }
        }
    }
    $destinations = @($folders.psbase.Values) + $managed
    foreach ($folder in $destinations) {
        if (($paths.GoldManifest -and (Test-ClipUnderPath $paths.GoldManifest $folder)) -or
            ($ExportPath -and (Test-ClipUnderPath $ExportPath $folder))) {
            throw 'Keep file destinations separate from planned folders and their parents.'
        }
    }
}

function Assert-ClipDataLocation {
    param([System.Collections.IDictionary] $Config)

    $paths = $Config.Setup.Paths
    if ([string]::IsNullOrWhiteSpace($paths.Work)) { throw 'Set Setup.Paths.Work to an external folder.' }
    foreach ($name in $paths.psbase.Keys) {
        $path = $paths[$name]
        if ($path -isnot [string]) { throw 'Use strings for all Setup.Paths values.' }
        if ($path.Length -eq 0) { continue }

        $manifest = $name -eq 'GoldManifest'
        $archive = $name -eq 'Archive'
        Assert-ClipExternalPath -Path $path -Reference:$manifest -Archive:$archive -Folder:(-not $manifest)
        if ($manifest -and [IO.Directory]::Exists($path)) {
            throw 'Use a file for GoldManifest and folders for the other data paths.'
        }
    }

    foreach ($directory in Get-ClipStateFolder $Config) {
        Assert-ClipExternalPath -Path $directory -Folder
    }
    Assert-ClipPathLayout -Config $Config
}

function Assert-ClipOption {
    param([System.Collections.IDictionary] $Setup)

    foreach ($key in 'Paths', 'Tools', 'Guard', 'Notification', 'Schedule', 'Targets', 'StageMap') {
        if ($Setup[$key] -isnot [System.Collections.IDictionary]) { throw "Setup.$key must be an object." }
    }
    if ($Setup.Notification.Enabled -isnot [bool] -or $Setup.Guard.Enabled -isnot [bool]) {
        throw 'Use true or false for the guard and notification switches.'
    }
    if ($Setup.Guard.Processes -isnot [array]) { throw 'Use an array for Setup.Guard.Processes.' }
    foreach ($process in $Setup.Guard.Processes) {
        if ($process -isnot [string] -or [string]::IsNullOrWhiteSpace($process) -or $process -cne $process.Trim() -or
            $process -match '[*?\x00-\x1f]|[\\/]$' -or
            ($process -match '[\\/]' -and -not [IO.Path]::IsPathFullyQualified($process))) {
            throw 'Use executable names or absolute paths for Setup.Guard.Processes.'
        }
    }
    foreach ($key in 'MaxCpuPercent', 'MinFreeMemoryMB', 'MinFreeDiskGB') {
        $value = $Setup.Guard[$key]
        if (($value -isnot [long] -and $value -isnot [double]) -or
            -not [double]::IsFinite($value) -or $value -lt 0 -or
            ($key -eq 'MaxCpuPercent' -and $value -gt 100)) {
            throw "Use a nonnegative resource limit for Setup.Guard.$key and at most 100 percent for CPU."
        }
    }
    foreach ($minutes in $Setup.Schedule.PCMinutes, $Setup.Schedule.ServiceMinutes) {
        if ($minutes -isnot [long] -or $minutes -lt 1 -or $minutes -gt 44640) {
            throw 'Use a schedule interval from one minute to 31 days.'
        }
    }
    if ($Setup.ToolTimeoutSeconds -isnot [long] -or $Setup.ToolTimeoutSeconds -lt 1 -or
        $Setup.ToolTimeoutSeconds -gt ([int]::MaxValue / 1000)) {
        throw 'Use a positive tool timeout that fits in milliseconds.'
    }
}

function Read-ClipConfiguration {
    param([string] $ConfigPath)

    Assert-ClipExternalPath -Path $ConfigPath
    $override = Read-ClipJson $ConfigPath
    $config = @{}
    foreach ($area in [IO.Directory]::EnumerateDirectories((Split-Path $PSScriptRoot -Parent))) {
        $defaults = [IO.Path]::Combine($area, 'Defaults.json')
        if ([IO.File]::Exists($defaults)) {
            $config[[IO.Path]::GetFileName($area)] = Read-ClipJson $defaults
        }
    }
    foreach ($section in $override.psbase.Values) {
        if ($section -isnot [System.Collections.IDictionary]) {
            throw 'Use a JSON object for each area.'
        }
    }
    Merge-ClipObject $config $override
    if (-not $config['Setup']) { throw 'The Setup defaults are missing.' }
    Assert-ClipOption $config.Setup
    $telegram = $config['Telegram']
    if ($telegram -and $telegram.Contains('Mode') -and
        ($telegram.Mode -isnot [string] -or $telegram.Mode -notmatch '\A(Sandbox|Live)\z')) {
        throw 'Use Sandbox or Live for Telegram.Mode.'
    }
    $runnable = Resolve-ClipStageMap $config.Setup
    foreach ($tool in $config.Setup.Tools.psbase.Values) {
        if ($tool -isnot [string] -or $tool -match '[\x00-\x1f]' -or
            ($tool -and -not [IO.Path]::IsPathFullyQualified($tool) -and $tool -notmatch '\A[a-z0-9][a-z0-9_.+-]*\z')) {
            throw 'Use an executable name or absolute path for each local tool.'
        }
    }
    Assert-ClipDataLocation $config
    return @{ Config = $config; Override = $override; Runnable = $runnable }
}
