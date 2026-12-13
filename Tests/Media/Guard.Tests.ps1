#Requires -Version 7.4
using namespace System.IO

$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot '../../Sources/Media/Media.psm1'

function Assert-Guard {
    param([string] $Writer, [string] $Mode, [string] $Trace, [string] $ErrorType = 'OperationCanceledException')

    $folder = [Directory]::CreateTempSubdirectory('media-guard-')
    $source = Join-Path $folder.FullName 'input.mp4'
    try {
        $directory = if ($Writer -eq 'New-ClipShare') { Join-Path $folder.FullName 'Media' } else { $folder.FullName }
        $null = [Directory]::CreateDirectory($directory)
        $neighbor = Join-Path $directory '.clip-unrelated.partial'
        [File]::WriteAllText($source, 'source')
        [File]::WriteAllText($neighbor, 'neighbor')
        $output = & pwsh -NoLogo -NoProfile -NonInteractive -Command {
            param($moduleFile, $command, $scenario, $path)
            $ErrorActionPreference = 'Stop'
            $module = Import-Module $moduleFile -PassThru
            $work = [IO.Path]::GetDirectoryName($path)
            $settings = Join-Path $module.ModuleBase 'Defaults.json'
            $events = [Collections.Generic.List[string]]::new()
            $config = @{
                Setup = @{ Paths = @{ Work = $work }; Tools = @{} }
                Media = Get-Content -Raw -LiteralPath $settings | ConvertFrom-Json -AsHashtable
                Events = $events
            }
            $config.Media.MaxBytes = 10000
            & $module {
                function script:Read-MediaInfo {
                    @{
                        Width = 320; Height = 180; PixelAspect = '1:1'; VideoCodec = 'h264'
                        Duration = 4.0; VideoStart = 0.0; StartTime = 0.0; AudioTracks = 0; AudioCodecs = @()
                    }
                }
                function script:Get-CutStart { @{ Start = 0.0; Hash = 'packet' } }
                function script:Get-VideoPacket { @{ flags = 'K'; data_hash = 'packet' } }
                function script:Read-CheckedOutput { Read-MediaInfo }
                function script:Invoke-MediaTool {
                    param($Tool, $Arguments, $Config)
                    if ($Tool -ne 'FFmpeg') { throw 'Unexpected probe.' }
                    $first = -not $Config.Events.Contains('write')
                    $Config.Events.Add('write')
                    if ($first -and '-b:v' -in $Arguments) {
                        [IO.File]::WriteAllBytes($Arguments[-1], [byte[]]::new($Config.Media.MaxBytes))
                    }
                    else { [IO.File]::WriteAllText($Arguments[-1], 'clip') }
                }
            }

            $call = @{
                Raw = @{ Path = $path; Game = 'Test'; SavedAt = '2001-02-03T04:05:06Z' }
                Candidate = @{ Start = 0; End = 2 }
                Config = $config
                BeforePublish = { $events.Add('publish') }.GetNewClosure()
            }
            if ($scenario -eq 'Null') { $call.Guard = $null }
            elseif ($scenario -ne 'Omitted') {
                $call.Guard = {
                    if ($args.Count) { throw 'The guard received an argument.' }
                    $events.Add('guard')
                    switch ($scenario) {
                        'Allow' { $true }
                        'Deny' { $false }
                        'Retry' { -not $events.Contains('write') }
                        'Empty' { return }
                        'String' { 'true' }
                        'Number' { 1 }
                        'Multiple' { $true; $true }
                        'Throw' { throw [FormatException]::new('Guard failure') }
                        default { throw 'Unknown test scenario.' }
                    }
                }.GetNewClosure()
            }
            try {
                $result = & $command @call -ErrorAction SilentlyContinue
                if ($result -isnot [hashtable] -or [IO.File]::ReadAllText($result.Path) -cne 'clip') {
                    throw 'Missing result or extra pipeline output.'
                }
            }
            finally {
                "events=$($events -join ',')."
                if ($Error.Count) { "type=$($Error[0].Exception.GetType().Name)." }
            }
        } -Args $modulePath, $Writer, $Mode, $source 2>&1
        $status = $LASTEXITCODE
        if ("$output" -notlike "*events=$Trace.*" -or ($ErrorType -and
            ($status -eq 0 -or "$output" -notlike "*type=$ErrorType.*")) -or (-not $ErrorType -and $status -ne 0)) {
            throw "$Writer $Mode expected $Trace and '$ErrorType'. Got exit $status, $output"
        }
        $expectedFiles = if ($ErrorType) { 2 } else { 3 }
        if ([File]::ReadAllText($source) -cne 'source' -or [File]::ReadAllText($neighbor) -cne 'neighbor' -or
            @(Get-ChildItem -LiteralPath $folder.FullName -Recurse -File -Force).Count -ne $expectedFiles) {
            throw "$Writer $Mode changed an unrelated file or left unexpected output."
        }
    }
    finally {
        if ($folder.Parent.FullName -ne [Path]::TrimEndingDirectorySeparator([Path]::GetTempPath())) {
            throw 'The guard test folder is outside the temporary directory.'
        }
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force
    }
}

Assert-Guard New-ClipShare Retry 'guard,write,guard'
Assert-Guard New-ClipShare Allow 'guard,write,guard,write,publish' ''
Assert-Guard New-ClipShare Omitted 'write,write,publish' ''
Assert-Guard New-ClipTrim Allow 'guard,write,publish' ''
Assert-Guard New-ClipTrim Omitted 'write,publish' ''
Assert-Guard New-ClipTrim Deny 'guard'
foreach ($case in 'Deny', 'Empty', 'String', 'Number', 'Multiple') {
    Assert-Guard New-ClipShare $case 'guard'
}
Assert-Guard New-ClipShare Null ''
Assert-Guard New-ClipTrim Throw 'guard' 'FormatException'
'PASS Guard before each write, retry refusal, invalid results, guard exception and cleanup.'
