#requires -Version 7.4
$ErrorActionPreference = 'Stop'
$fetch = Join-Path $PSScriptRoot 'Get-PublicSample.ps1'
$name = 'a010265_LRO_lambert_720p.mp4'
$cache = [IO.Directory]::CreateTempSubdirectory('public-sample-').FullName
$source = Join-Path $cache $name

function Assert-BadSample {
    param([bool] $Cached)
    $failure = & pwsh -NoLogo -NoProfile -NonInteractive -Command {
        param($scriptPath, $directory, $cached)
        function Receive-TestSample {
            param([string] $OutFile)
            [IO.File]::WriteAllText($OutFile, 'Invalid download')
        }
        function Invoke-UnexpectedDownload { throw 'Unexpected call to Invoke-WebRequest.' }
        $download = if ($cached) { 'Invoke-UnexpectedDownload' } else { 'Receive-TestSample' }
        Set-Alias -Name Invoke-WebRequest -Value $download -Scope Local
        function ffmpeg { throw 'Unexpected call to ffmpeg.' }
        & $scriptPath -CacheDirectory $directory
    } -Args $fetch, $cache, $Cached 2>&1

    if ($LASTEXITCODE -eq 0 -or "$failure" -cnotlike "*SHA-256*$name*") {
        throw "Expected a SHA-256 error for $name. Got $failure"
    }
}

try {
    Assert-BadSample -Cached $false
    if ([IO.Directory]::GetFileSystemEntries($cache).Length) { throw 'A bad download entered the cache.' }
    [IO.File]::WriteAllText($source, 'Invalid sample')
    $before = (Get-FileHash -LiteralPath $source).Hash
    Assert-BadSample -Cached $true
    if ((Get-FileHash -LiteralPath $source).Hash -ne $before) {
        throw "The fetch script changed $name."
    }
    'PASS The fetch script rejected a bad download and kept the existing cached file.'
}
finally {
    [IO.File]::Delete($source)
    [IO.Directory]::Delete($cache)
}
