#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Setup')]
param(
    [Parameter(Mandatory)] [string] $ConfigPath,
    [Parameter(ParameterSetName = 'Setup')] [ValidateSet('Keep', 'Install', 'Remove')] [string] $Schedule = 'Keep',
    [Parameter(ParameterSetName = 'Setup')] [switch] $StoreToken,
    [Parameter(ParameterSetName = 'Setup')] [switch] $CheckTools,
    [Parameter(Mandatory, ParameterSetName = 'Export')] [string] $ExportPath,
    [switch] $DryRun,
    [switch] $Apply
)

$ErrorActionPreference = 'Stop'
Import-Module -Name "$PSScriptRoot/Sources/Setup/Setup.psm1" -Scope Local
Invoke-ClipSetup @PSBoundParameters
