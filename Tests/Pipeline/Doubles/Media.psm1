function Get-ClipMediaInfo {
    param($Config, $Path)

    $Config.Test.Calls.Add('Probe')
    if (![IO.File]::Exists($Path)) { throw 'Missing recording for the probe.' }
    if ($Config.Test.ChangeAtProbe) { [IO.File]::WriteAllText($Path, 'changed during probe') }
    return @{ Duration = $Config.Test.Duration }
}

function Get-ClipOutputPath {
    param($Config, $Kind, $Raw, $Candidate, $ReservedPaths)

    if ($Candidate.Id -notin $Raw.Candidates.Id) { throw 'Unknown candidate in the output plan.' }
    $base = if ($Kind -eq 'Share') { Join-Path $Config.Setup.Paths.Work 'Media' } else { $Config.Setup.Paths.Library }
    $null = [IO.Directory]::CreateDirectory($base)
    $number = 0
    do {
        $path = Join-Path $base "$Kind-$number.mp4"
        $number++
    } while ([IO.Path]::Exists($path) -or $path -in $ReservedPaths)
    return @{ Path = $path }
}

function Write-TestOutput {
    param($Config, $Candidate, $OutputPath, $Kind, $BeforePublish)

    $Config.Test.Calls.Add($Kind)
    $duration = $Candidate.End - $Candidate.Start
    $temporary = [IO.Path]::ChangeExtension($OutputPath, '.partial')
    [IO.File]::WriteAllText($temporary, "$Kind $duration $($Candidate.Id)")
    if ($BeforePublish) { $null = & $BeforePublish $temporary }
    [IO.File]::Move($temporary, $OutputPath)
    if ($Config.Test.Crash -eq $Kind) { throw 'Simulated interruption after writing an output.' }
    return @{ Path = $OutputPath; Duration = $duration; Size = [IO.FileInfo]::new($OutputPath).Length }
}

function New-ClipShare {
    [CmdletBinding(SupportsShouldProcess)]
    param($Config, $Raw, $Candidate, $OutputPath, $BeforePublish)

    if ($PSCmdlet.ShouldProcess('Fixture', 'Write a share')) {
        if (![IO.File]::Exists($Raw.Path)) { throw 'The share needs the recording.' }
        Write-TestOutput $Config $Candidate $OutputPath Share $BeforePublish
    }
}

function New-ClipTrim {
    [CmdletBinding(SupportsShouldProcess)]
    param($Config, $Raw, $Candidate, $OutputPath, $BeforePublish)

    if ($PSCmdlet.ShouldProcess('Fixture', 'Write a trim')) {
        if (![IO.File]::Exists($Raw.Path)) { throw 'The trim needs the recording.' }
        Write-TestOutput $Config $Candidate $OutputPath Trim $BeforePublish
    }
}

function Test-ClipOutput {
    param($Config, $Path, $ExpectedDuration, $Kind)

    $Config.Test.Calls.Add('Validate')
    if ($Config.Test.InvalidOutput -eq $Kind) { return $false }
    return [IO.File]::Exists($Path) -and [IO.File]::ReadAllText($Path).StartsWith("$Kind $ExpectedDuration ")
}
