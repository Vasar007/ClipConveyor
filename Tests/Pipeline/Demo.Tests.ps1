#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
$project = [IO.Path]::GetFullPath("$PSScriptRoot/../..")
$folder = [IO.Directory]::CreateTempSubdirectory('clip-demo-test-')
$previous = $env:TEMP, $env:TMP, $env:TMPDIR
try {
    $env:TEMP = $env:TMP = $env:TMPDIR = $folder.FullName
    if ([IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -ne $folder.FullName) {
        throw 'The demo test needs a temporary folder that it can clean up.'
    }
    $demo = & "$project/Examples/Invoke-ClipDemo.ps1" -Split
    if ($demo -isnot [Collections.IDictionary] -or $demo.ConfigPath -eq $demo.ServiceConfigPath) {
        throw 'The demo needs separate local configurations for the PC and the service.'
    }
    Import-Module "$project/Sources/Setup/Setup.psm1" -Scope Local
    Import-Module "$project/Sources/Telegram/Telegram.psm1" -Scope Local
    $pc = Get-ClipConfiguration -ConfigPath $demo.ConfigPath
    $service = Get-ClipConfiguration -ConfigPath $demo.ServiceConfigPath
    if ($pc.Telegram.Mode -ne 'Sandbox' -or $service.Telegram.Mode -ne 'Sandbox' -or
        $pc.Setup.Paths.Work -eq $service.Setup.Paths.Work -or !$pc.Pipeline.OfflineResult) {
        throw 'The demo needs two separate work folders, a local answer and the sandbox.'
    }

    $hash = (Get-FileHash -LiteralPath $demo.TrimPath -Algorithm SHA256).Hash
    $repeat = & "$project/Invoke-ClipConveyor.ps1" -ConfigPath $demo.ConfigPath -Role PC
    $pass = & "$project/Invoke-ClipConveyor.ps1" -ConfigPath $demo.ServiceConfigPath -Role Service
    $messages = (Get-ClipTelegramSandbox -Config $pc).Messages
    if ($repeat.Status -ne 'Complete' -or $repeat.Processed -or $repeat.Pending -or $pass.Posted -or
        @($messages | Where-Object Kind -EQ 'Post').Count -ne 1 -or
        @($messages | Where-Object Kind -EQ 'Review').Count -ne 2 -or
        (Sync-ClipTelegram -Config $pc).Queue.Count) {
        throw 'The replay must leave exactly one post and no new work.'
    }
    if ($hash -ne (Get-FileHash -LiteralPath $demo.TrimPath -Algorithm SHA256).Hash -or
        [IO.File]::Exists($demo.RemovedSharePath) -or
        ![IO.File]::Exists($demo.SharePath) -or
        $demo.OriginalSha256 -ne (Get-FileHash -LiteralPath $demo.OriginalPath -Algorithm SHA256).Hash) {
        throw 'The replay changed the original, the approved outputs or the dropped share.'
    }
    $report = & "$project/Invoke-ClipConveyor.ps1" -ConfigPath $demo.ConfigPath -Role PC -Report
    $game = @($report.Games.Values)
    if ($game.Count -ne 1 -or $game[0].PostRate -ne 0.5 -or $game[0].Post -ne 1 -or $game[0].Drop -ne 1) {
        throw 'The report must count one Post and one Drop across repeated snapshots.'
    }
    Write-Output 'Split demo and replay passed.'
}
finally {
    $env:TEMP, $env:TMP, $env:TMPDIR = $previous
    $temp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
    if ($folder.Name.StartsWith('clip-demo-test-') -and $folder.Parent.FullName -eq $temp -and !$folder.LinkTarget) {
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force
    }
}
