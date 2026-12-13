#Requires -Version 7.4

$ErrorActionPreference = 'Stop'
$tool = Join-Path $PSScriptRoot '../../Tools/Test-PowerShell.ps1'
$probe = {
    param($ScriptPath, $TempFolder, $Case)

    $env:RUNNER_TEMP = $TempFolder
    $env:PSModulePath = Join-Path $PSHOME 'Modules'

    function Invoke-TestDownload($OutFile) {
        if ($Case -eq 'Download failure') {
            throw 'The test download failed.'
        }
        Set-Content -LiteralPath $OutFile -Value 'Unexpected bytes'
    }

    function Expand-TestPackage($DestinationPath) {
        Set-Content -LiteralPath "$TempFolder/extracted" -Value $Case
        if ($Case -eq 'Missing manifest') {
            # A failed import must stop the scan even when another module is available.
            $fallback = New-Item -ItemType Directory -Path "$TempFolder/Modules/PSScriptAnalyzer"
            Set-Content -LiteralPath "$fallback/PSScriptAnalyzer.psm1" -Value 'function Invoke-ScriptAnalyzer {}'
            $env:PSModulePath += [IO.Path]::PathSeparator + "$TempFolder/Modules"
        } elseif ($Case -eq 'Analyzer finding') {
            $manifest = "@{ RootModule = 'PSScriptAnalyzer.psm1'; ModuleVersion = '1.24.0' }"
            Set-Content -LiteralPath "$DestinationPath/PSScriptAnalyzer.psd1" -Value $manifest
            $module = {
                function Invoke-ScriptAnalyzer($Path, [switch] $Recurse, $Settings) {
                    if ($Recurse -and (Test-Path -LiteralPath "$Path/Tools/Test-PowerShell.ps1") -and
                        [IO.Path]::GetRelativePath($Path, $Settings) -eq 'PSScriptAnalyzerSettings.psd1') {
                        'Synthetic finding'
                    }
                }
            }
            Set-Content -LiteralPath "$DestinationPath/PSScriptAnalyzer.psm1" -Value $module
        }
    }

    Set-Alias -Scope Local -Name Invoke-WebRequest -Value Invoke-TestDownload -ErrorAction Stop
    Set-Alias -Scope Local -Name Expand-Archive -Value Expand-TestPackage -ErrorAction Stop
    if ($Case -in 'Missing manifest', 'Analyzer finding') {
        function Get-TestPackageHash {
            @{ Hash = 'E86C97D44BB1BC8A1DE35E753B85EA1D938F6F9F881639A181507E079BCA4556' }
        }
        Set-Alias -Scope Local -Name Get-FileHash -Value Get-TestPackageHash -ErrorAction Stop
    }

    & $ScriptPath
}

function Assert-Rejection($Case, $Reason, $ExpectExtraction) {
    $scratch = [IO.Directory]::CreateTempSubdirectory('analyzer ').FullName
    try {
        Set-Content -LiteralPath "$scratch/Probe.ps1" -Value $probe
        $output = pwsh -NoLogo -NoProfile -NonInteractive -File "$scratch/Probe.ps1" $tool $scratch $Case 2>&1
        if ($LASTEXITCODE -eq 0 -or "$output" -notlike "*$Reason*") {
            throw "$Case must fail with '$Reason'. Got exit code $LASTEXITCODE."
        }
        if ((Test-Path -LiteralPath "$scratch/extracted") -ne $ExpectExtraction) {
            throw "$Case failed at the wrong step. Expected extraction = $ExpectExtraction."
        }
    }
    finally {
        Remove-Item -LiteralPath $scratch -Recurse -Force
    }
}

Assert-Rejection 'Download failure' 'The test download failed.' $false
Assert-Rejection 'Wrong bytes' 'SHA-256' $false
Assert-Rejection 'Missing manifest' 'PSScriptAnalyzer.psd1' $true
Assert-Rejection 'Analyzer finding' 'PSScriptAnalyzer reported' $true
