function Get-ClipScheduleRequirement {
    param([System.Collections.IDictionary] $Config, [System.Collections.IDictionary] $Override)

    if ($Config.Setup.LocalTarget -ne 'PC') { return }
    $guard = $Config.Setup.Guard
    if ($guard.Enabled -and $guard.Processes.Length -eq 0) {
        'List games and heavy programs in Setup.Guard.Processes or explicitly disable the process guard.'
    }
    foreach ($limit in 'MaxCpuPercent', 'MinFreeMemoryMB') {
        if ($guard[$limit] -eq 0 -and -not ($Override['Setup'] -and $Override.Setup['Guard'] -and
            $Override.Setup.Guard.Contains($limit))) {
            "Set Setup.Guard.$limit for unattended work. Use zero only to disable this limit."
        }
    }
    if ($Config['Recordings'] -and ($Config.Recordings['IntakeMode'] -eq 'Move' -or
        $Config.Recordings['RemovalEnabled'] -or $Config.Recordings['RetentionEnabled']) -and
        -not [IO.File]::Exists($Config.Setup.Paths.GoldManifest)) {
        'Create the protection manifest before scheduling moves or removal.'
    }
}

function Assert-ClipDeployment {
    param([System.Collections.IDictionary] $Config, [string[]] $Required)

    $setup = $Config.Setup
    $telegram = $Config['Telegram'] ?? @{}
    $live = $telegram['Mode'] -eq 'Live'
    if ($telegram.Contains('Mode') -and $telegram.Mode -notin 'Sandbox', 'Live') {
        throw 'Use Sandbox or Live for Telegram.Mode.'
    }
    if ($live) {
        if ($telegram['OwnerId'] -isnot [long] -or $telegram.OwnerId -le 0 -or
            $telegram['ChannelId'] -isnot [long] -or $telegram.ChannelId -ge 0) {
            throw 'Set numeric IDs for the owner (positive) and channel (negative) before live operation.'
        }
        if ($setup.Preset -eq 'Split' -and $setup.LocalTarget -eq 'PC' -and
            $telegram['SshTarget'] -notmatch '^[a-z0-9][a-z0-9._-]*$') {
            throw 'Set Telegram.SshTarget to the SSH alias of the service.'
        }
    }
    foreach ($name in $Required) {
        if ($setup.Tools[$name] -isnot [string] -or [string]::IsNullOrWhiteSpace($setup.Tools[$name])) {
            throw "Set Setup.Tools.$name for this target."
        }
    }

    if ($setup.LocalTarget -ne 'PC') { return }
    foreach ($name in 'Recorder', 'Library', 'Quarantine', 'Taste', 'GoldManifest') {
        if ([string]::IsNullOrWhiteSpace($setup.Paths[$name])) {
            throw "Set Setup.Paths.$name for the PC."
        }
    }
    if (-not [IO.Directory]::Exists($setup.Paths.Recorder)) {
        throw 'Select an existing recorder folder.'
    }
    if ($Config['Pipeline'] -and $Config.Pipeline['OfflineResult']) {
        $answer = $Config.Pipeline.OfflineResult
        if ($live -or $answer -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($answer) -or
            -not [IO.File]::Exists($answer)) {
            throw 'Use a saved answer only in the sandbox. Give its absolute file path.'
        }
    }
}

function Export-ClipStageMap {
    [CmdletBinding(SupportsShouldProcess)]
    param([System.Collections.IDictionary] $Settings, [string] $Path, [switch] $Apply)

    Assert-ClipExternalPath -Path $Path
    if ([IO.Path]::GetExtension($Path) -ne '.json' -or
        -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($Path)) -or
        [IO.Path]::Exists($Path)) {
        throw 'Choose a new JSON file in an existing private folder.'
    }
    if (-not $Apply -or -not $PSCmdlet.ShouldProcess('New private configuration', 'Write the stage map')) { return }
    $override = $Settings.Override
    $override.Setup.Preset = $Settings.Config.Setup.Preset
    $override.Setup.StageMap = $Settings.Config.Setup.StageMap
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $override -Depth 100))
    $options = [IO.FileStreamOptions]::new()
    $options.Mode = [IO.FileMode]::CreateNew
    $options.Access = [IO.FileAccess]::Write
    $options.Share = [IO.FileShare]::None
    if ($IsLinux) {
        $options.UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
    }
    $temporary = $Path + '.' + [IO.Path]::GetRandomFileName()
    $file = [IO.File]::Open($temporary, $options)
    try {
        try { $file.Write($bytes) }
        finally { $file.Dispose() }
        [IO.File]::Move($temporary, $Path)
    }
    finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Initialize-ClipTarget {
    param([System.Collections.IDictionary] $Config, [string[]] $Folders, [switch] $StoreToken, [switch] $TokenOnly)

    if (-not $StoreToken -and $Config['Telegram'] -and $Config.Telegram['Mode'] -eq 'Live') {
        $existing = Get-ClipBotToken -Config $Config
        $existing.Dispose()
    }
    if (-not $TokenOnly) { Enable-ClipHook -TimeoutSeconds $Config.Setup.ToolTimeoutSeconds }
    foreach ($name in $Folders) {
        $path = $Config.Setup.Paths[$name]
        Assert-ClipExternalPath -Path $path
        if ($IsLinux) {
            $null = [IO.Directory]::CreateDirectory($path, [IO.UnixFileMode]::UserRead -bor
                [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
        }
        else {
            $null = [IO.Directory]::CreateDirectory($path)
        }
    }
    if ($StoreToken) {
        $token = Read-Host -Prompt 'Bot token for this account' -AsSecureString
        try { Set-ClipBotToken -Config $Config -Token $token }
        finally { $token.Dispose() }
    }
}
