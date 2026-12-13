<#
.SYNOPSIS
Fetches a public clip, compares its SHA-256 digest and cuts five seconds of video.
.PARAMETER CacheDirectory
Choose an absolute cache path. The default is .samples/Media in the repository.
#>
#requires -Version 7.4
param(
    [string] $CacheDirectory = [IO.Path]::GetFullPath('../../.samples/Media', $PSScriptRoot)
)

# An import or dot source must not start a download.
if (-not $MyInvocation.InvocationName -or $MyInvocation.InvocationName -eq '.') {
    return
}

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

if (-not [IO.Path]::IsPathFullyQualified($CacheDirectory)) {
    throw 'Use an absolute path for -CacheDirectory.'
}

[uri] $url = 'https://svs.gsfc.nasa.gov/vis/a020000/a020100/a020140/a010265_LRO_lambert_720p.mp4'
$sha256 = '20949962DE890CF8D83B60A0716FF3086CC0EFAB30AD5F93C10984448A97F25A'
$name = $url.Segments[-1]
$cache = [IO.Directory]::CreateDirectory($CacheDirectory).FullName
$source = Join-Path $cache $name
$cut = Join-Path $cache 'lambert-5s.mp4'
$download = Join-Path $cache ([IO.Path]::GetRandomFileName())
$partial = Join-Path $cache ([IO.Path]::GetRandomFileName())

try {
    $candidate = $source
    if (-not (Test-Path -LiteralPath $source)) {
        $request = @{
            Uri = $url
            OutFile = $download
            MaximumRedirection = 0
            ConnectionTimeoutSeconds = 30
            OperationTimeoutSeconds = 60
        }
        Invoke-WebRequest @request
        $candidate = $download
    }

    if ((Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash -ne $sha256) {
        throw "The SHA-256 checksum for $name did not match. Choose a new cache directory."
    }
    if ($candidate -eq $download) {
        [IO.File]::Move($download, $source)
    }
    if (Test-Path -LiteralPath $cut) {
        throw 'The file lambert-5s.mp4 already exists. Choose a new cache directory.'
    }

    $arguments = @(
        '-nostdin', '-hide_banner', '-loglevel', 'error', '-xerror', '-n'
        '-i', $source, '-t', '5', '-map', '0:v:0', '-c:v', 'copy'
        '-movflags', '+faststart', '-f', 'mp4', $partial
    )
    & ffmpeg @arguments
    [IO.File]::Move($partial, $cut)
    @{ Path = $cut; SourcePath = $source }
}
finally {
    [IO.File]::Delete($download)
    [IO.File]::Delete($partial)
}
