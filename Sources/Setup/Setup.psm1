#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:ProjectRoot = [IO.Path]::GetFullPath([IO.Path]::Combine($PSScriptRoot, '..', '..'))

. "$PSScriptRoot/Configuration.ps1"
. "$PSScriptRoot/StageMap.ps1"
. "$PSScriptRoot/Guard.ps1"
. "$PSScriptRoot/Credentials.ps1"
. "$PSScriptRoot/Schedule.ps1"
. "$PSScriptRoot/Tools.ps1"
. "$PSScriptRoot/Deployment.ps1"

function Get-ClipConfiguration {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $ConfigPath)

    $ErrorActionPreference = 'Stop'
    $settings = Read-ClipConfiguration -ConfigPath $ConfigPath
    if (-not $settings.Runnable) {
        throw 'This map needs remote stages. Use PCOnly or Split to run the prototype.'
    }
    return $settings.Config
}

function Invoke-ClipSetup {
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
    if ($DryRun -and ($Apply -or $CheckTools)) { throw 'Dry runs cannot apply changes or start tools.' }
    if ($Schedule -eq 'Remove') {
        if ($StoreToken -or $CheckTools) { throw 'Remove the schedule in a separate call.' }
        # A broken or missing configuration must not prevent removal.
        Assert-ClipExternalPath -Path $ConfigPath
        $role = if ($IsWindows) { 'PC' } else { 'Service' }
        return Set-ClipSchedule -Config @{} -ConfigPath $ConfigPath -Role $role -Action Remove -Apply:$Apply
    }

    $settings = Read-ClipConfiguration -ConfigPath $ConfigPath
    $config = $settings.Config
    $setup = $config.Setup
    $result = @{
        Status = 'Preview'
        Role = $setup.LocalTarget
        Runnable = $settings.Runnable
        Preset = $setup.Preset
        StageMap = $setup.StageMap
        Schedule = $Schedule
        StoreToken = $StoreToken.IsPresent
        TokenOnly = $false
        RequiredTools = @(Get-ClipRequiredTool $config)
    }
    if ($ExportPath) {
        Export-ClipStageMap -Settings $settings -Path $ExportPath -Apply:$Apply
        if ($Apply) { $result.Status = 'Exported' }
        return $result
    }
    if (-not $settings.Runnable) {
        if ($Apply -or $StoreToken -or $Schedule -eq 'Install' -or $CheckTools) {
            throw 'This map needs remote stages. Preview or export it instead.'
        }
        return $result
    }
    $telegram = $config['Telegram'] ?? @{}
    if ($StoreToken -and $telegram['Mode'] -ne 'Live') {
        throw 'Use the token store only for live Telegram mode.'
    }
    # ID discovery needs the token on the poller before normal setup can run.
    if ($StoreToken -and $Schedule -eq 'Keep' -and -not $CheckTools -and
        $setup.LocalTarget -eq $setup.StageMap.Poller -and
        (-not $telegram['OwnerId'] -or -not $telegram['ChannelId'])) {
        $result.TokenOnly = $true
        $result.RequiredTools = @()
        $result.Folders = @('Work')
        if ($Apply) {
            Initialize-ClipTarget -Config $config -Folders $result.Folders -StoreToken -TokenOnly
            $result.Status = 'Applied'
        }
        return $result
    }
    Assert-ClipDeployment -Config $config -Required $result.RequiredTools
    $result.Folders = @('Work')
    if ($setup.LocalTarget -eq 'PC') { $result.Folders += 'Library', 'Quarantine', 'Taste' }
    $result.ScheduleRequirements = @(Get-ClipScheduleRequirement $config $settings.Override)
    $entry = Join-Path $script:ProjectRoot 'Invoke-ClipConveyor.ps1'
    if ($Schedule -eq 'Install') {
        Assert-ClipSchedulePath $ConfigPath $entry $PSHOME ($setup.LocalTarget -eq 'PC')
        if ($result.ScheduleRequirements.Count) { throw ($result.ScheduleRequirements -join ' ') }
        if ($Apply -and (-not [IO.File]::Exists($entry) -or
            ($setup.LocalTarget -eq 'PC' -and -not $IsWindows) -or
            ($setup.LocalTarget -eq 'Service' -and -not $IsLinux))) {
            throw 'Install the complete runner on a Windows PC or a Linux service host.'
        }
    }
    if ($CheckTools -or $Apply) { Assert-ClipTool -Config $config -Required $result.RequiredTools }
    if ($Apply) {
        Initialize-ClipTarget -Config $config -Folders $result.Folders -StoreToken:$StoreToken
        if ($Schedule -eq 'Install') {
            $job = Set-ClipSchedule -Config $config -ConfigPath $ConfigPath -EntryPath $entry -Role $setup.LocalTarget -Action Install -Apply
            $result.Schedule = $job.Status
        }
        $result.Status = 'Applied'
    }
    return $result
}

Export-ModuleMember -Function Get-ClipConfiguration, Get-ClipStageMap, Get-ClipBotToken, Test-ClipGuard, Show-ClipNotification, Invoke-ClipSetup
