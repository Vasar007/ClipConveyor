$script:assertions = 0

function Assert-Setup {
    param([bool] $Condition, [string] $Failure)
    if (-not $Condition) { throw $Failure }
    $script:assertions++
}

function Assert-SetupError {
    param([scriptblock] $Run, [string] $Pattern)
    try { $null = & $Run }
    catch {
        if ($_.Exception.Message -notmatch $Pattern) {
            throw "Expected an error matching '$Pattern'. Got: $($_.Exception.Message)"
        }
        if ($_.Exception.Message -match 'private-test-value') { throw 'An error exposed the private input.' }
        $script:assertions++
        return
    }
    throw "Expected an error matching '$Pattern'. The call succeeded."
}

function Initialize-SetupFixture {
    param([string] $Root)

    $copy = Join-Path $Root 'test checkout'
    $null = [IO.Directory]::CreateDirectory("$copy/Sources")
    Copy-Item -LiteralPath "$PSScriptRoot/../../Sources/Setup" -Destination "$copy/Sources" -Recurse
    Copy-Item -LiteralPath "$PSScriptRoot/../../Setup-ClipConveyor.ps1" -Destination $copy
    return $copy
}

function Write-SetupJson {
    param([string] $Path, [hashtable] $Data)

    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Data -Depth 20))
}

function Clear-SetupFixture {
    [CmdletBinding(SupportsShouldProcess)]
    param([IO.DirectoryInfo] $Root)
    $temp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
    if ($Root.Parent.FullName -ne $temp -or $Root.Name -notlike 'clip-setup-test-*' -or $Root.LinkTarget) {
        throw 'Unexpected test folder.'
    }
    if ($PSCmdlet.ShouldProcess('Temporary fixture', 'Remove')) {
        Remove-Item -LiteralPath $Root.FullName -Recurse -Force
    }
}
