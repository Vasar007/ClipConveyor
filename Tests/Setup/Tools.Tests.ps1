#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Support.ps1"
. "$PSScriptRoot/../../Sources/Setup/Tools.ps1"

$script:ProjectRoot = [IO.Path]::GetFullPath("$PSScriptRoot/../..")
$pwsh = if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' }
$path = Join-Path $PSHOME $pwsh
$probe = Invoke-ClipTool $path @('-NoLogo', '-NoProfile', '-Version') 30 -Capture
Assert-Setup ($probe.ExitCode -eq 0 -and $probe.Output -match 'PowerShell') 'The executable probe failed.'
$probe = Invoke-ClipTool $path @('-NoLogo', '-NoProfile', '-Command', 'Write-Output "private-test-value"; exit 1') 30
Assert-Setup ($probe.ExitCode -eq 1 -and $null -eq $probe.Output) 'A private reply escaped or the probe lost its exit code.'
Assert-SetupError { Resolve-ClipExecutable 'relative/path' } 'executable name'
Assert-SetupError { Resolve-ClipExecutable 'test*' } 'executable name'
Assert-SetupError { Invoke-ClipTool $path @('-NoLogo', '-NoProfile', '-Command', 'Start-Sleep -Seconds 5') 1 } 'timed out'
if ($IsWindows) {
    Assert-SetupError { Resolve-ClipExecutable $PSCommandPath } 'native Windows executable'
}

$script:calls = [Collections.Generic.List[string]]::new()
$script:fail = ''
function Invoke-ClipTool {
    param([string] $Name, [string[]] $ArgumentList, [int] $TimeoutSeconds, [switch] $Capture)

    if ($TimeoutSeconds -ne 9) { throw 'Incorrect timeout.' }
    $script:calls.Add("$Name $($ArgumentList -join ' ')")
    if ($Name -eq 'judge-test' -and $Capture) { throw 'Unexpected account capture.' }
    $reply = switch ($Name) {
        'ff-test' { ' V....D libx264 H.264 encoder' }
        'probe-test' { 'ffprobe version test' }
        'judge-test' { 'private-test-value' }
    }
    return @{ Output = $reply; ExitCode = [int]($Name -eq $script:fail) }
}

$fixture = @{
    Setup = @{
        ToolTimeoutSeconds = 9
        Tools = @{ Claude = 'judge-test'; FFmpeg = 'ff-test'; FFprobe = 'probe-test'; Ssh = 'ssh-test' }
    }
    Media = @{ Codec = 'h264'; Encoder = 'Software' }
}
Assert-ClipTool $fixture @('FFmpeg', 'FFprobe', 'Claude', 'Ssh')
Assert-Setup ($script:calls -contains 'judge-test auth status' -and $script:calls.Count -eq 4 -and
    $script:calls -contains 'ssh-test -V') 'The probes skipped authentication or contacted a server.'
$script:fail = 'judge-test'
Assert-SetupError { Assert-ClipTool $fixture @('Claude') } 'authentication failed'
$script:fail = 'probe-test'
Assert-SetupError { Assert-ClipTool $fixture @('FFprobe') } 'probe failed'
$fixture.Media.Encoder = 'NVENC'
Assert-SetupError { Assert-ClipTool $fixture @('FFmpeg') } 'h264_nvenc'
$fixture.Media.Codec = 'hevc'
Assert-SetupError { Assert-ClipTool $fixture @('FFmpeg') } 'hevc_nvenc'
"Tool probes passed $script:assertions assertions."
