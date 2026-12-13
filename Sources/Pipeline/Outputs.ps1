using namespace System.Collections
using namespace System.IO

function Assert-ClipLocalPath {
    param([string] $Path)

    if (![Path]::IsPathFullyQualified($Path)) { throw 'Expected an absolute local path.' }
    for ($part = [Path]::GetFullPath($Path); $part; $part = [Path]::GetDirectoryName($part)) {
        if ([FileInfo]::new($part).LinkTarget -or
            ([Path]::Exists($part) -and ([File]::GetAttributes($part) -band [FileAttributes]::ReparsePoint))) {
            throw 'A link redirects a local file.'
        }
        if ([Path]::Exists([Path]::Combine($part, '.git'))) {
            throw 'Keep work files outside Git.'
        }
    }
}

function Assert-ClipOutputPath {
    param([IDictionary] $Run, [string] $Path, [string] $Kind)

    Assert-ClipLocalPath $Path
    $paths = $Run.Config.Setup.Paths
    $base = if ($Kind -eq 'Share') { Join-Path $paths.Work 'Media' } else { $paths.Library }
    $relative = [Path]::GetRelativePath($base, $Path)
    if ([Path]::IsPathRooted($relative) -or $relative -match '^\.\.([\\/]|$)' -or
        [Path]::GetExtension($Path) -ne '.mp4') {
        throw 'The output must be an MP4 file in the correct folder.'
    }
}

function Test-ClipSavedOutput {
    param([IDictionary] $Run, [IDictionary] $Candidate, [string] $Kind, [IDictionary] $Raw)

    $path = $Candidate["$($Kind)Path"]
    $hash = $Candidate["$($Kind)Hash"]
    if (!$path -or !$hash) { return $false }
    Assert-ClipOutputPath $Run $path $Kind
    if (!(Test-ClipCapacity $Run $Raw -Notify)) { return $false }
    if (![File]::Exists($path) -or (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $hash) {
        return $false
    }
    $duration = $Candidate.End - $Candidate.Start
    $valid = Test-ClipOutput -Config $Run.Config -Kind $Kind -Path $path -ExpectedDuration $duration
    return $valid -is [bool] -and $valid
}

function New-ClipPlannedOutput {
    [CmdletBinding(SupportsShouldProcess)]
    param([IDictionary] $Run, [IDictionary] $Raw, [IDictionary] $Candidate, [string] $Kind)

    $config = $Run.Config
    $argsForMedia = @{ Config = $config; Raw = $Raw; Candidate = $Candidate }
    $pathKey = "$($Kind)Path"
    $stageKey = "$($Kind)Stage"
    $hashKey = "$($Kind)Hash"
    $path = $Candidate[$pathKey]
    $stage = $Candidate[$stageKey]
    if (!$PSCmdlet.ShouldProcess($Candidate.Id, "Prepare $Kind output")) {
        throw 'The output change was canceled.'
    }
    if ($path -and ![File]::Exists($stage) -and (Test-ClipSavedOutput $Run $Candidate $Kind $Raw)) {
        if ($stage) {
            $Candidate[$stageKey] = $null
            $null = Save-ClipRecord -Config $config -Record $Raw
        }
        return @{ Status = 'Recovered'; Size = [FileInfo]::new($path).Length }
    }
    if ($Run.Stop) { return @{ Status = 'Paused' } }

    # Never adopt an unrelated file on a reserved name, even if its duration matches.
    if (!$path -or [Path]::Exists($path)) {
        $plan = Get-ClipOutputPath @argsForMedia -Kind $Kind -ReservedPaths $Run.Reserved.ToArray()
        $path = $plan.Path
        if ([Path]::Exists($path) -or $Run.Reserved.Contains($path)) {
            throw 'The output name is already in use.'
        }
        $Run.Reserved.Add($path)
        $Candidate[$pathKey] = $path
    }
    Assert-ClipOutputPath $Run $path $Kind
    if (!$stage) {
        $name = "stage-$([guid]::NewGuid().ToString('N')).mp4"
        $stage = Join-Path ([Path]::GetDirectoryName($path)) $name
        $Candidate[$stageKey] = $stage
        $Candidate[$hashKey] = $null
    }
    Assert-ClipOutputPath $Run $stage $Kind
    if ([Path]::GetFileName($stage) -cnotmatch '^stage-[a-f0-9]{32}\.mp4$' -or
        [Path]::GetDirectoryName($stage) -cne [Path]::GetDirectoryName($path)) {
        throw 'The temporary output does not match the saved plan.'
    }
    $null = Save-ClipRecord -Config $config -Record $Raw
    if (![File]::Exists($stage)) {
        Assert-ClipRecording $Run $Raw
        $argsForMedia.Guard = {
            $ErrorActionPreference = 'Stop'
            Test-ClipCapacity $Run $Raw -Notify
        }
        $argsForMedia.BeforePublish = {
            param([string] $temporary)
            $ErrorActionPreference = 'Stop'
            Assert-ClipLocalPath $temporary
            if ([Path]::GetDirectoryName($temporary) -cne [Path]::GetDirectoryName($stage)) {
                throw 'The temporary output left its folder.'
            }
            # Save the digest while only the media writer knows the temporary name.
            $Candidate[$hashKey] = (Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash
            $Candidate["$($Kind)Size"] = [FileInfo]::new($temporary).Length
            $saved = Save-ClipRecord -Config $config -Record $Raw
            if (!$saved -or !$Candidate[$hashKey]) { throw 'Cannot save the output digest.' }
        }
        if ($Kind -eq 'Share') { $output = New-ClipShare @argsForMedia -OutputPath $stage }
        else { $output = New-ClipTrim @argsForMedia -OutputPath $stage }
        if ($output.Path -cne $stage) { throw 'The writer did not use the requested path.' }
    }
    Assert-ClipOutputPath $Run $stage $Kind
    if (!$Candidate[$hashKey] -or (Get-FileHash -LiteralPath $stage -Algorithm SHA256).Hash -ne $Candidate[$hashKey]) {
        $Run.Report.Reason = 'OutputUnverified'
        throw 'The temporary output changed or lacks a digest.'
    }
    if (!(Test-ClipCapacity $Run $Raw -Notify)) { return @{ Status = 'Paused' } }
    $length = $Candidate.End - $Candidate.Start
    $valid = Test-ClipOutput -Config $config -Kind $Kind -Path $stage -ExpectedDuration $length
    if ($valid -isnot [bool] -or !$valid) {
        $Candidate[$stageKey] = $null
        $null = Save-ClipRecord -Config $config -Record $Raw
        throw 'The temporary output failed the media test. The next run will use a new name.'
    }

    [File]::Move($stage, $path)
    $Candidate[$stageKey] = $null
    $null = Save-ClipRecord -Config $config -Record $Raw
    return @{ Status = 'Saved'; Size = [FileInfo]::new($path).Length }
}

function Confirm-ClipOutput {
    param([IDictionary] $Run, [IDictionary] $Raw, [IDictionary] $Candidate, [string] $Kind)

    if (!(Test-ClipCapacity $Run $Raw -Notify)) { return }
    $null = Invoke-ClipStep $Run $Kind {
        New-ClipPlannedOutput $Run $Raw $Candidate $Kind
    } $Raw $Candidate
}

function Remove-ClipReviewCopy {
    [CmdletBinding(SupportsShouldProcess)]
    param([IDictionary] $Run, [IDictionary] $Raw, [IDictionary] $Candidate)

    if ($Candidate.Decision -notin 'Drop', 'Expired' -or !$Candidate.SharePath) { return }
    Assert-ClipDecision $Run $Raw $Candidate
    if (!(Test-ClipCapacity $Run $Raw)) { return }
    if (!$PSCmdlet.ShouldProcess($Candidate.Id, 'Remove the generated review copy')) {
        throw 'The removal was canceled.'
    }
    $null = Invoke-ClipStep $Run Discard {
        $path = $Candidate.SharePath
        Assert-ClipOutputPath $Run $path Share
        $discard = $Candidate['DiscardPath']
        if (!$discard) {
            $name = "discard-$([guid]::NewGuid().ToString('N')).mp4"
            $discard = Join-Path ([Path]::GetDirectoryName($path)) $name
        }
        Assert-ClipOutputPath $Run $discard Share
        if ([Path]::GetFileName($discard) -cnotmatch '^discard-[a-f0-9]{32}\.mp4$' -or
            [Path]::GetDirectoryName($discard) -cne [Path]::GetDirectoryName($path)) {
            throw 'Invalid disposal path.'
        }
        if (![File]::Exists($discard) -and [File]::Exists($path)) {
            if (!$Candidate['ShareHash'] -or
                (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $Candidate.ShareHash) {
                $Run.Report.Reason = 'OutputUnverified'
                throw 'The review copy changed. Keep the file for inspection.'
            }
            $Candidate.DiscardPath = $discard
            $null = Save-ClipRecord -Config $Run.Config -Record $Raw
            [File]::Move($path, $discard)
        }
        if ([File]::Exists($discard)) {
            # A different file can take the public name between the first read and the move.
            Assert-ClipOutputPath $Run $discard Share
            if (!$Candidate['ShareHash'] -or
                (Get-FileHash -LiteralPath $discard -Algorithm SHA256).Hash -ne $Candidate.ShareHash) {
                if (![Path]::Exists($path)) { [File]::Move($discard, $path) }
                $Run.Report.Reason = 'OutputUnverified'
                throw 'The isolated file differs from the generated share.'
            }
            [File]::Delete($discard)
        }
        $Candidate['DiscardPath'] = $null
        $Candidate.SharePath = $null
        $Candidate['ShareStage'] = $null
        $Candidate['ShareHash'] = $null
        $null = Save-ClipRecord -Config $Run.Config -Record $Raw
    } $Raw $Candidate
}
