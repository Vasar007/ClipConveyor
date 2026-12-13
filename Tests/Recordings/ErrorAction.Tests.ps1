#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $record = Add-FixtureRecord $config 'guard'
    $record.RawDecision = 'Remove'
    $null = Save-ClipRecord -Config $config -Record $record
    $file = Write-FixtureFile "$($paths.Work)/settings.json" (ConvertTo-Json $config -Depth 10)

    # A caller's try block can hide this fault. Run the command in a fresh process.
    $probe = Write-FixtureFile "$($paths.Work)/probe.ps1" @'
param($ModulePath, $Data, $Key, $Preference)
$ErrorActionPreference = 'Stop'
Import-Module -Name $ModulePath -Force
$settings = Get-Content -Raw -LiteralPath $Data | ConvertFrom-Json -AsHashtable
Invoke-ClipCleanup -Config $settings -Id $Key -ErrorAction $Preference
'@
    foreach ($preference in 'SilentlyContinue', 'Ignore') {
        $message = pwsh -NoLogo -NoProfile -NonInteractive -File $probe "$recordingModule/Recordings.psm1" $file $record.Id $preference 2>&1
        Assert-Recording ($LASTEXITCODE -ne 0 -and ($message -join ' ') -match 'manifest missing' -and
            [IO.File]::Exists($record.Path)) 'A caller disabled the manifest guard.'
    }
}
finally { Remove-RecordingFixture $config }

'Error preference tests passed.'
