#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$version = '1.24.0'
$expectedHash = 'E86C97D44BB1BC8A1DE35E753B85EA1D938F6F9F881639A181507E079BCA4556'

# Windows locks loaded DLLs until the process exits. The runner clears RUNNER_TEMP.
$folder = Join-Path $env:RUNNER_TEMP "PSScriptAnalyzer-$(New-Guid)"
$null = New-Item -ItemType Directory -Path $folder
$archive = Join-Path $folder 'PSScriptAnalyzer.zip'
$download = @{
    Uri = "https://github.com/PowerShell/PSScriptAnalyzer/releases/download/$version/PSScriptAnalyzer.$version.nupkg"
    OutFile = $archive
    MaximumRetryCount = 3
    RetryIntervalSec = 2
    ConnectionTimeoutSeconds = 30
    OperationTimeoutSeconds = 60
}
Invoke-WebRequest @download
if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $expectedHash) {
    throw "The SHA-256 hash of PSScriptAnalyzer $version differs from the expected hash."
}

Expand-Archive -LiteralPath $archive -DestinationPath $folder
Import-Module -Name "$folder/PSScriptAnalyzer.psd1" -RequiredVersion $version

$root = Split-Path -Parent $PSScriptRoot
$issues = @(Invoke-ScriptAnalyzer -Path $root -Recurse -Settings "$root/PSScriptAnalyzerSettings.psd1")
if ($issues.Count) {
    $issues | Format-Table -Wrap
    throw "PSScriptAnalyzer reported $($issues.Count) findings."
}
