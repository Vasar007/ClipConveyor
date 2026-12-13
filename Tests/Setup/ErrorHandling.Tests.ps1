#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Support.ps1"

$root = [IO.Directory]::CreateTempSubdirectory('clip-setup-test-')
try {
    $project = Initialize-SetupFixture $root.FullName
    $blocked = Join-Path $root.FullName 'blocked'
    $null = [IO.Directory]::CreateDirectory("$blocked/.git")
    $file = Join-Path $root.FullName 'private.json'
    Write-SetupJson $file @{
        Setup = @{ Paths = @{ Work = "$blocked/work" }; Preset = 'Split'; LocalTarget = 'Service' }
        Telegram = @{ Mode = 'Sandbox' }
    }

    # Never reach the real native store, even with a faulty path check.
    Add-Content -LiteralPath "$project/Sources/Setup/Credentials.ps1" -Value @'
function Initialize-ClipTokenStore {
    [IO.File]::WriteAllText("$PSScriptRoot/store-called", 'called')
    throw 'The store cannot open.'
}
function Get-ClipTokenStore { throw 'The native store is disabled in this test.' }
'@
    $probe = Join-Path $root.FullName 'caller.ps1'
    # A caller with try/catch would force the error to terminate.
    [IO.File]::WriteAllText($probe, @'
param($Action, $Preference)
$project = Join-Path $PSScriptRoot 'test checkout'
$file = Join-Path $PSScriptRoot 'private.json'
Import-Module -Name "$project/Sources/Setup/Setup.psm1"
switch ($Action) {
    Map { Get-ClipStageMap -Preset 'unsupported' -ErrorAction $Preference }
    Load { Get-ClipConfiguration -ConfigPath $file -ErrorAction $Preference }
    Apply { Invoke-ClipSetup -ConfigPath $file -Apply -ErrorAction $Preference }
    Export { Invoke-ClipSetup -ConfigPath $file -Apply -ExportPath "$PSScriptRoot/export.json" -ErrorAction $Preference }
    Script { & "$project/Setup-ClipConveyor.ps1" -ConfigPath $file -Apply -ErrorAction $Preference }
    Token {
        $config = @{ Setup = @{ Paths = @{ Work = "$PSScriptRoot/blocked/work" } } }
        $null = Get-ClipBotToken -Config $config -ErrorAction $Preference
    }
}
'@)
    $pwsh = if ($IsWindows) { "$PSHOME/pwsh.exe" } else { "$PSHOME/pwsh" }
    foreach ($preference in 'Ignore', 'SilentlyContinue') {
        foreach ($action in 'Map', 'Load', 'Apply', 'Export', 'Script', 'Token') {
            $lines = & $pwsh -NoLogo -NoProfile -NonInteractive -File $probe $action $preference 2>&1
            $code = $LASTEXITCODE
            Assert-Setup (-not [IO.Path]::Exists("$blocked/work") -and
                -not [IO.Path]::Exists("$($root.FullName)/export.json") -and
                -not [IO.Path]::Exists("$project/Sources/Setup/store-called")) "$action reached a side effect under $preference."
            $expected = if ($action -eq 'Map') { 'supported setup preset' } else { 'outside every Git' }
            Assert-Setup ($code -ne 0 -and ($lines -join ' ') -match $expected) "$action did not stop on invalid input under $preference."
        }
    }
    "Caller error tests passed $script:assertions assertions."
}
finally {
    Clear-SetupFixture $root
}
