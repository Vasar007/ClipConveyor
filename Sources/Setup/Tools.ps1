function Resolve-ClipExecutable {
    param([string] $Name)

    if ([IO.Path]::IsPathFullyQualified($Name)) {
        if (-not [IO.File]::Exists($Name)) { throw 'The configured executable is missing.' }
        $file = $Name
    }
    else {
        if ($Name -notmatch '\A[a-z0-9][a-z0-9_.+-]*\z') {
            throw 'Use an executable name or an absolute path.'
        }
        $command = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $command) { throw 'The configured command is missing from PATH.' }
        $file = $command.Source
    }
    if ($IsWindows -and [IO.Path]::GetExtension($file) -ne '.exe') {
        throw 'Use the native Windows executable.'
    }
    return $file
}

function Invoke-ClipTool {
    param(
        [string] $Name,
        [string[]] $ArgumentList,
        [int] $TimeoutSeconds,
        [switch] $Capture
    )

    $start = [Diagnostics.ProcessStartInfo]::new((Resolve-ClipExecutable $Name))
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.WorkingDirectory = $script:ProjectRoot
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($item in $ArgumentList) { $start.ArgumentList.Add($item) }
    $child = [Diagnostics.Process]::Start($start)
    try {
        $child.StandardInput.Close()
        $child.BeginErrorReadLine()
        # Discard account details. Only the authentication exit code matters.
        if ($Capture) { $reply = $child.StandardOutput.ReadToEndAsync() }
        else { $child.BeginOutputReadLine() }

        if (-not $child.WaitForExit($TimeoutSeconds * 1000)) {
            $child.Kill($true)
            $child.WaitForExit()
            throw 'A setup command timed out.'
        }
        $output = if ($Capture) { $reply.GetAwaiter().GetResult() }
        return @{ ExitCode = $child.ExitCode; Output = $output }
    }
    finally {
        $child.Dispose()
    }
}

function Get-ClipRequiredTool {
    param([System.Collections.IDictionary] $Config)

    $setup = $Config.Setup
    $map = $setup.StageMap
    $local = $setup.LocalTarget
    $offline = $Config['Pipeline'] -and $Config.Pipeline['OfflineResult']
    if ($local -in $map.Prepare, $map.Cut, $map.Convert) {
        'FFmpeg'
        'FFprobe'
    }
    if ($local -eq $map.Judge -and -not $offline) { 'Claude' }
    if ($local -eq 'PC' -and $setup.Preset -eq 'Split' -and
        $Config['Telegram'] -and $Config.Telegram['Mode'] -eq 'Live') {
        'Ssh'
    }
}

function Assert-ClipTool {
    param([System.Collections.IDictionary] $Config, [string[]] $Required)

    foreach ($tool in $Required) {
        $probe = @{
            Name = $Config.Setup.Tools[$tool]
            TimeoutSeconds = $Config.Setup.ToolTimeoutSeconds
        }
        switch ($tool) {
            'FFmpeg' { $probe.ArgumentList = '-hide_banner', '-encoders'; $probe.Capture = $true }
            'FFprobe' { $probe.ArgumentList = '-version'; $probe.Capture = $true }
            'Claude' { $probe.ArgumentList = 'auth', 'status' }
            'Ssh' { $probe.ArgumentList = '-V' }
        }
        try {
            $result = Invoke-ClipTool @probe
        }
        catch {
            throw "Cannot run $tool. Set Setup.Tools.$tool to the executable."
        }
        if ($tool -eq 'Claude' -and $result.ExitCode -ne 0) {
            throw 'Claude authentication failed. Run claude auth login under the account that runs the job.'
        }
        if ($result.ExitCode -ne 0 -or ($tool -eq 'FFprobe' -and $result.Output -notmatch '^ffprobe version')) {
            throw "The $tool probe failed. Set Setup.Tools.$tool to the executable."
        }
        if ($tool -eq 'FFmpeg') {
            if ($result.Output -notmatch '(?m)^\s*V\S+\s+') { throw 'FFmpeg listed no video encoders.' }
            if ($Config['Media']) {
                $hevc = $Config.Media['Codec'] -eq 'hevc'
                $encoder = if ($Config.Media['Encoder'] -eq 'NVENC') {
                    if ($hevc) { 'hevc_nvenc' } else { 'h264_nvenc' }
                }
                elseif ($hevc) { 'libx265' }
                else { 'libx264' }
                if ($result.Output -notmatch "(?m)^\s*V\S+\s+$encoder\s") {
                    throw "FFmpeg does not list the requested $encoder encoder."
                }
            }
        }
    }
}

function Enable-ClipHook {
    [CmdletBinding(SupportsShouldProcess)]
    param([int] $TimeoutSeconds)

    if (-not (Test-Path -LiteralPath (Join-Path $script:ProjectRoot '.git'))) { return }
    if (-not [IO.File]::Exists((Join-Path $script:ProjectRoot '.githooks/pre-commit'))) {
        throw 'The pre-commit hook is missing from the checkout.'
    }
    if ($env:GIT_DIR -or $env:GIT_WORK_TREE -or $env:GIT_COMMON_DIR) {
        throw 'Run setup outside a Git hook and without Git directory overrides.'
    }

    $arguments = '-C', $script:ProjectRoot
    # Compare one exact value. Whitespace can be part of a Git path.
    $expected = '.githooks' + [char]0
    $read = $arguments + 'config' + '--null'
    $current = Invoke-ClipTool git ($read + '--get' + 'core.hooksPath') $TimeoutSeconds -Capture
    if ($current.ExitCode -eq 0 -and $expected.Equals($current.Output)) {
        $local = Invoke-ClipTool git ($read + '--local' + '--get-all' + 'core.hooksPath') $TimeoutSeconds -Capture
        if ($local.ExitCode -eq 0 -and $expected.Equals($local.Output)) { return }
        if ($local.ExitCode -ne 1) { throw 'Cannot safely change the local Git hook path.' }
    }
    elseif ($current.ExitCode -ne 1) {
        throw 'Cannot safely change core.hooksPath. Inspect the effective Git configuration.'
    }
    $lookup = Invoke-ClipTool git ($arguments + 'rev-parse' + '--path-format=absolute' + '--git-path' + 'hooks') $TimeoutSeconds -Capture
    $directory = $lookup.Output.TrimEnd()
    if ($lookup.ExitCode -ne 0 -or -not [IO.Path]::IsPathFullyQualified($directory)) {
        throw 'Git could not locate its hooks directory.'
    }
    if ($current.ExitCode -eq 1 -and [IO.Directory]::Exists($directory)) {
        foreach ($file in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
            if ($file -notlike '*.sample') { throw 'Keep the existing Git hook. Run the data scan manually.' }
        }
    }
    if ($PSCmdlet.ShouldProcess('Local Git configuration', 'Enable the pre-commit hook')) {
        $result = Invoke-ClipTool git ($arguments + 'config' + '--local' + 'core.hooksPath' + '.githooks') $TimeoutSeconds
        if ($result.ExitCode -ne 0) { throw 'Git could not enable the pre-commit hook.' }
    }
}
