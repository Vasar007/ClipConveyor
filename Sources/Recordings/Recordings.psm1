#Requires -Version 7.4

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Storage.ps1"
. "$PSScriptRoot/Gold/Manifest.ps1"
. "$PSScriptRoot/Intake/Discovery.ps1"
. "$PSScriptRoot/Register.ps1"
. "$PSScriptRoot/Transfer.ps1"
. "$PSScriptRoot/Import.ps1"
. "$PSScriptRoot/Cleanup.ps1"

Export-ModuleMember -Function @(
    'Get-ClipFingerprint', 'Get-ClipRecord', 'Save-ClipRecord', 'Register-ClipRecording'
    'Find-ClipRecording', 'Import-ClipRecording', 'Repair-ClipIntake', 'Invoke-ClipCleanup'
    'New-ClipGoldManifest', 'Test-ClipGoldManifest', 'Remove-ClipGoldEntry'
)
