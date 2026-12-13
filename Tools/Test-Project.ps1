#Requires -Version 7.4

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path $root 'Tests'
[string[]]$files = @(
    Get-ChildItem -LiteralPath $testRoot -File -Force -Recurse -Filter '*.Tests.ps1' |
        ForEach-Object { [IO.Path]::GetRelativePath($root, $_.FullName).Replace('\', '/') } |
        Where-Object { $_ -notmatch '/\.samples/' }
)
[array]::Sort($files, [StringComparer]::Ordinal)

$failed = 0
foreach ($file in $files) {
    "Running $file"
    pwsh -NoLogo -NoProfile -NonInteractive -File (Join-Path $root $file)
    if ($LASTEXITCODE -ne 0) {
        "Failed $file (exit code $LASTEXITCODE)"
        $failed++
    }
}

$total = $files.Count
"Failed: $failed, Passed: $($total - $failed), Total: $total"
if ($total -eq 0) {
    throw 'No test files found. Add a *.Tests.ps1 file under Tests.'
}
if ($failed -gt 0) {
    exit 1
}
