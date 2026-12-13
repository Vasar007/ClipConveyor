#Requires -Version 7.4

$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot '../../Tools/Test-Project.ps1'
$scratch = [IO.Directory]::CreateTempSubdirectory('runner ')
$project = Join-Path $scratch.FullName 'Sample café'
$runner = Join-Path $project 'Tools/Test-Project.ps1'
$tests = Join-Path $project 'Tests'

Push-Location -LiteralPath $scratch.FullName
try {
    $null = New-Item -ItemType Directory -Path "$project/Tools", "$tests/Area/Sub folder", "$tests/Area/.samples"
    Copy-Item -LiteralPath $source -Destination $runner
    Set-Content -LiteralPath "$tests/Area/.samples/Download.Tests.ps1" -Value 'exit 9'
    Set-Content -LiteralPath "$tests/Helper.ps1" -Value 'exit 9'
    Set-Content -LiteralPath "$project/Outside.Tests.ps1" -Value 'exit 9'

    $output = @(pwsh -NoLogo -NoProfile -File $runner 2>&1)
    if ($LASTEXITCODE -eq 0 -or $output -notcontains 'Failed: 0, Passed: 0, Total: 0') {
        throw "The empty suite must fail with zero tests. Got $output"
    }

    $first = Join-Path $tests 'Area/Sub folder/First case.Tests.ps1'
    $last = Join-Path $tests 'Last café.Tests.ps1'
    Set-Content -LiteralPath $last -Value '"Last process $PID"'
    Set-Content -LiteralPath $first -Value '"First process $PID"'

    $output = @(pwsh -NoLogo -NoProfile -File $runner 2>&1)
    if ($LASTEXITCODE -ne 0 -or $output[-1] -ne 'Failed: 0, Passed: 2, Total: 2') {
        throw "Both test files must pass. Got $output"
    }
    if (($output -join "`n") -notmatch 'First process (\d+)\n[\s\S]*Last process (\d+)') {
        throw "The runner must run both files in path order. Got $output"
    }
    if ($Matches[1] -eq $Matches[2]) {
        throw "The runner reused process $($Matches[1])."
    }

    Set-Content -LiteralPath $first -Value 'exit 7'
    $output = @(pwsh -NoLogo -NoProfile -File $runner 2>&1)
    if ($LASTEXITCODE -eq 0 -or $output[-1] -ne 'Failed: 1, Passed: 1, Total: 2' -or
        $output -notcontains 'Failed Tests/Area/Sub folder/First case.Tests.ps1 (exit code 7)' -or
        -not ($output -match '^Last process ')) {
        throw "The runner must report the first failure and run the next file. Got $output"
    }
}
finally {
    Pop-Location
    Remove-Item -LiteralPath $scratch.FullName -Recurse -Force
}
