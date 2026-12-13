#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $record = Add-FixtureRecord $config 'guard'
    $record.RawDecision = 'Remove'
    $null = Save-ClipRecord -Config $config -Record $record
    $config.Recordings.Allow = @('Arena')
    $config.Recordings.StabilitySeconds = 0
    $fresh = Write-FixtureFile "$($paths.Recorder)/Arena/Arena 2041.02.01 - 10.00.00.01.DVR.mp4" 'fresh'
    $pending = Write-FixtureFile "$($paths.Recorder)/Arena/Arena 2041.02.01 - 10.00.00.02.DVR.mp4" 'pending'
    New-ClipGoldManifest -Config $config -AcknowledgeEmpty
    Assert-RecordingError {
        & (Get-Module Recordings) {
            param($settings, $path)
            function Complete-RecordingTransfer { throw 'Stop at intent.' }
            $item = Find-ClipRecording -Config $settings -File $path
            Import-ClipRecording -Config $settings -Recording $item
        } $config $pending
    } 'Stop at intent'
    [IO.File]::Delete($paths.GoldManifest)
    $file = Write-FixtureFile "$($paths.Work)/settings.json" (ConvertTo-Json $config -Depth 10)

    # A caller's try block can hide this fault. Run the command in a fresh process.
    $probe = Write-FixtureFile "$($paths.Work)/probe.ps1" @'
param($ModulePath, $Data, $Key, $Source, $Operation, $Preference)
$ErrorActionPreference = 'Stop'
Import-Module -Name $ModulePath -Force
$settings = Get-Content -Raw -LiteralPath $Data | ConvertFrom-Json -AsHashtable
$common = @{ Config = $settings; ErrorAction = $Preference }
switch ($Operation) {
    'cleanup' { Invoke-ClipCleanup @common -Id $Key }
    'import' {
        $ready = Find-ClipRecording -Config $settings -File $Source
        Import-ClipRecording @common -Recording $ready
    }
    'repair' { Repair-ClipIntake @common }
    'read' { Get-ClipRecord @common -Id 'bad' }
    'save' {
        $entry = Get-ClipRecord -Config $settings -Id $Key
        $entry.RawDecision = 'invalid'
        Save-ClipRecord @common -Record $entry
    }
    'register' {
        $entry = Get-ClipRecord -Config $settings -Id $Key
        Register-ClipRecording @common -Path $entry.Path -Game '../unsafe' -SavedAt $entry.SavedAt
    }
    'fingerprint' {
        $settings.Setup.Paths.GoldManifest = $Source
        Get-ClipFingerprint @common -Path $Source
    }
    'find' { Find-ClipRecording @common -Folder '..' }
    'create' { New-ClipGoldManifest @common }
    'test' { Test-ClipGoldManifest @common }
    'release' { Remove-ClipGoldEntry @common -Id 'missing' }
}
'AFTER_GUARD'
'@
    $cases = @{
        cleanup = 'manifest missing'; import = 'manifest missing'; repair = 'manifest missing'
        read = 'recording key'; save = 'recording fields'; register = 'safe single'
        fingerprint = 'manifest cannot'; find = 'safe single'; create = 'Supply both'
        test = 'manifest missing'; release = 'manifest missing'
    }
    foreach ($operation in $cases.Keys) {
        $policies = if ($operation -in 'cleanup', 'import', 'repair') { 'SilentlyContinue', 'Ignore' } else { 'Ignore' }
        foreach ($policy in $policies) {
            $arguments = @("$recordingModule/Recordings.psm1", $file, $record.Id, $fresh, $operation, $policy)
            $message = pwsh -NoLogo -NoProfile -NonInteractive -File $probe @arguments 2>&1
            Assert-Recording ($LASTEXITCODE -ne 0 -and ($message -join ' ') -match $cases[$operation] -and
                $message -notcontains 'AFTER_GUARD' -and [IO.File]::Exists($record.Path) -and
                [IO.File]::Exists($fresh) -and [IO.File]::Exists($pending)) "A caller bypassed $operation with $policy."
        }
    }
}
finally { Remove-RecordingFixture $config }

'Error preference tests passed.'
