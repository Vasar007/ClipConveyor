#requires -Version 7.4
$ErrorActionPreference = 'Stop'
$fetch = Join-Path $PSScriptRoot 'Get-PublicSample.ps1'
$name = 'a010265_LRO_lambert_720p.mp4'
$cache = [IO.Directory]::CreateTempSubdirectory('public-sample-').FullName
$source = Join-Path $cache $name

try {
    [IO.File]::WriteAllText($source, 'Invalid sample')
    $before = (Get-FileHash -LiteralPath $source).Hash

    $failure = & pwsh -NoLogo -NoProfile -NonInteractive -Command {
        param($scriptPath, $directory)
        function Invoke-UnexpectedDownload { throw 'Unexpected call to Invoke-WebRequest.' }
        Set-Alias -Name Invoke-WebRequest -Value Invoke-UnexpectedDownload -Scope Local
        function ffmpeg { throw 'Unexpected call to ffmpeg.' }
        & $scriptPath -CacheDirectory $directory
    } -Args $fetch, $cache 2>&1

    if ($LASTEXITCODE -eq 0 -or "$failure" -cnotlike "*SHA-256*$name*") {
        throw "Expected a SHA-256 error for $name. Got $failure"
    }
    if ((Get-FileHash -LiteralPath $source).Hash -ne $before) {
        throw "The fetch script changed $name."
    }
    'PASS  The fetch script rejected the bad checksum and kept the cached file.'
}
finally {
    [IO.File]::Delete($source)
    [IO.Directory]::Delete($cache)
}
