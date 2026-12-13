function Get-ClipStageMap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Preset
    )

    $ErrorActionPreference = 'Stop'
    if ($Preset -notin 'PCOnly', 'CloudMedia', 'Split', 'RemoteJudge', 'RemoteMedia', 'SharedLibrary') {
        throw 'Choose a supported setup preset.'
    }

    $map = @{
        Intake = 'PC'
        Guard = @('PC')
        Prepare = 'PC'
        Judge = 'PC'
        Validate = 'PC'
        Cut = 'PC'
        Convert = 'PC'
        Review = 'PC'
        Poller = 'PC'
        Post = 'PC'
        RawDecision = 'PC'
        Retention = 'PC'
        Report = 'PC'
        Archive = 'PC'
        Transfer = @{}
    }
    if ($Preset -eq 'PCOnly') { return $map }

    $map.Poller = 'Service'
    $map.Post = 'Service'
    if ($Preset -eq 'Split') { return $map }

    $map.Judge = 'Worker'
    if ($Preset -eq 'RemoteJudge') { return $map }

    $map.Guard += 'Worker'
    $map.Transfer = @{ From = 'PC'; To = 'Worker' }
    foreach ($stage in 'Prepare', 'Validate', 'Convert', 'Report') { $map[$stage] = 'Worker' }
    if ($Preset -eq 'CloudMedia') {
        $map.Review = 'Worker'
        $map.Poller = 'Worker'
        $map.Post = 'Worker'
    }
    else {
        $map.Cut = 'Worker'
        $map.Review = 'Service'
        if ($Preset -eq 'SharedLibrary') { $map.Transfer.Via = 'Storage' }
    }
    return $map
}

function Assert-ClipTarget {
    param([string] $Name, $Target, [bool] $Local)

    if ($Name -notmatch '\A[a-z0-9][a-z0-9_-]*\z' -or
        $Target -isnot [System.Collections.IDictionary] -or
        $Target['Kind'] -notin 'Windows', 'Linux', 'Storage' -or
        $Target['Address'] -isnot [string] -or $Target['RawAccess'] -isnot [bool] -or
        $Target['Paths'] -isnot [System.Collections.IDictionary] -or
        $Target['Tools'] -isnot [System.Collections.IDictionary]) {
        throw 'Give each target a name, Kind, Address, RawAccess switch, Paths and Tools.'
    }
    if ($Local -and $Target.Kind -eq 'Storage') { throw 'A storage share cannot run setup.' }
    foreach ($path in $Target.Paths.psbase.Values) {
        if ($path -isnot [string]) { throw 'Use strings for target paths.' }
        if ($Local -or $path.Length -eq 0) { continue }

        # A remote machine checks its own file system when setup runs there.
        $absolute = switch ($Target.Kind) {
            'Linux' { '^/' }
            'Windows' { '^(?:[a-z]:[\\/]|[\\/]{2})' }
            'Storage' { '^(?:/|[a-z]:[\\/]|[\\/]{2})' }
        }
        if ($path -notmatch $absolute -or $path -match '(^|[\\/])(\.git|\.\.?)([\\/]|$)|[\x00-\x1f]') {
            throw 'Use absolute paths outside Git for each remote target.'
        }
    }
}

function Assert-ClipStageAssignment {
    param([System.Collections.IDictionary] $Map, [System.Collections.IDictionary] $Targets)

    if ($Map.Poller -isnot [string] -or [string]::IsNullOrWhiteSpace($Map.Poller)) {
        throw 'Assign the poller to exactly one target.'
    }
    if ($Map.Guard -isnot [array] -or $Map.Guard.Length -eq 0) {
        throw 'List the targets that run the guard.'
    }
    foreach ($name in $Map.Guard) {
        if ($name -isnot [string] -or -not $Targets[$name] -or $Targets[$name].Kind -eq 'Storage') {
            throw 'Assign the guard to known computers only.'
        }
    }
    foreach ($stage in $Map.psbase.Keys) {
        if ($stage -in 'Guard', 'Transfer') { continue }
        $name = $Map[$stage]
        if ($name -isnot [string] -or -not $Targets[$name] -or $Targets[$name].Kind -eq 'Storage') {
            throw "Assign $stage to one known computer. A storage share cannot run stages."
        }
        if ($stage -in 'Intake', 'Prepare', 'Cut', 'Convert', 'RawDecision', 'Retention', 'Archive') {
            if (-not $Targets[$name].RawAccess) { throw "The target for $stage needs raw file access." }
            if ($name -notin $Map.Guard) { throw "Run the guard on the target for $stage." }
        }
    }
    $transfer = $Map.Transfer
    if ($transfer -isnot [System.Collections.IDictionary]) { throw 'Use an object for Transfer.' }
    if ($transfer.psbase.Count -gt 0) {
        foreach ($endpoint in 'From', 'To') {
            $name = $transfer[$endpoint]
            if ($name -isnot [string] -or -not $Targets[$name] -or $Targets[$name].Kind -eq 'Storage') {
                throw 'Give the transfer a source computer and a destination computer.'
            }
        }
        if ($transfer.From -eq $transfer.To -or $transfer.From -notin $Map.Guard) {
            throw 'Use distinct transfer targets and guard the upload on the source.'
        }
        if (-not $Targets[$transfer.From].RawAccess) {
            throw 'The transfer source needs raw file access.'
        }
        if ($transfer.Contains('Via') -and ($transfer.Via -isnot [string] -or
            -not $Targets[$transfer.Via] -or $Targets[$transfer.Via].Kind -ne 'Storage')) {
            throw 'Set Transfer.Via to a storage share.'
        }
    }
    if ($Targets[$Map.Intake].Kind -eq 'Linux' -and $transfer['To'] -ne $Map.Intake) {
        throw 'Specify a transfer to the Linux intake target.'
    }
}

function Resolve-ClipStageMap {
    param([System.Collections.IDictionary] $Setup)

    $local = $Setup.LocalTarget
    if ($local -isnot [string] -or -not $Setup.Targets[$local]) {
        throw 'Choose a known Setup.LocalTarget.'
    }
    foreach ($name in $Setup.Targets.psbase.Keys) {
        Assert-ClipTarget -Name $name -Target $Setup.Targets[$name] -Local ($local -eq $name)
    }
    $target = $Setup.Targets[$local]
    Merge-ClipObject $Setup.Paths $target.Paths
    Merge-ClipObject $Setup.Tools $target.Tools

    if ($Setup.Preset -isnot [string]) { throw 'Choose a supported setup preset.' }
    $preset = Get-ClipStageMap -Preset $Setup.Preset
    foreach ($stage in $Setup.StageMap.psbase.Keys) {
        if (-not $preset.ContainsKey($stage)) { throw 'The map contains an unknown stage.' }
    }
    $map = $preset.Clone()
    foreach ($stage in $Setup.StageMap.psbase.Keys) { $map[$stage] = $Setup.StageMap[$stage] }
    Assert-ClipStageAssignment -Map $map -Targets $Setup.Targets
    $Setup.StageMap = $map

    if ($Setup.Preset -notin 'PCOnly', 'Split') { return $false }
    if ($Setup.Targets.PC.Kind -ne 'Windows' -or
        ($Setup.Preset -eq 'Split' -and $Setup.Targets.Service.Kind -ne 'Linux')) { return $false }
    if ($map.Transfer.psbase.Count -or $map.Guard.Length -ne 1 -or $map.Guard[0] -ne 'PC') {
        return $false
    }
    foreach ($stage in $map.psbase.Keys) {
        if ($stage -notin 'Transfer', 'Guard' -and $map[$stage] -ne $preset[$stage]) { return $false }
    }
    if ($local -ne 'PC' -and -not ($local -eq 'Service' -and $Setup.Preset -eq 'Split')) {
        throw 'Use the PC target for PCOnly. Split also accepts the Service target.'
    }
    return $true
}
