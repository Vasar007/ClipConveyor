#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Run', PositionalBinding = $false)]
param(
    [Parameter(Mandatory)] [string] $ConfigPath,
    [Parameter(Mandatory)] [ValidateSet('PC', 'Service')] [string] $Role,
    [Parameter(ParameterSetName = 'Run')] [switch] $DryRun,
    [Parameter(ParameterSetName = 'Run')] [ValidateNotNullOrEmpty()] [string] $File,
    [Parameter(ParameterSetName = 'Run')] [ValidateNotNullOrEmpty()] [string] $Folder,
    [Parameter(Mandatory, ParameterSetName = 'Report')] [switch] $Report
)

$ErrorActionPreference = 'Stop'
Import-Module -Name "$PSScriptRoot/Sources/Setup/Setup.psm1" -Scope Local
Import-Module -Name "$PSScriptRoot/Sources/Pipeline/Pipeline.psm1" -Scope Local
try {
    $configuration = Get-ClipConfiguration -ConfigPath $ConfigPath
}
catch {
    throw 'Cannot load the private configuration. Run the Setup-ClipConveyor.ps1 preview to inspect the file and layout.'
}
if ($Report) {
    Get-ClipUsageReport -Config $configuration
    return
}

$scope = @{}
if ($File) { $scope.File = $File }
if ($Folder) { $scope.Folder = $Folder }
$result = Invoke-ClipPipeline -Config $configuration -Role $Role -DryRun:$DryRun @scope
$result
if ($result.Status -eq 'Failed') {
    throw "Run $($result.RunId) failed at $($result.Step). Read the local run report."
}
