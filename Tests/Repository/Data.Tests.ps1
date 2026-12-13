#Requires -Version 7.4

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

function Assert-Rejection([string] $Reason, [scriptblock] $Command) {
    $PSNativeCommandUseErrorActionPreference = $false
    $message = (& $Command 2>&1) -join "`n"
    if ($LASTEXITCODE -eq 0 -or $message -notmatch "\b$Reason\b") {
        $line = $MyInvocation.ScriptLineNumber
        throw "The test on line $line expected rejection for $Reason. Got exit code $LASTEXITCODE. $message"
    }
    if ($message -match 'fixture-42') {
        throw "The $Reason message exposed the file name."
    }
}

$source = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$repo = [IO.Directory]::CreateTempSubdirectory('test café ').FullName
try {
    # Git can pass the outer repository and its index to a child process.
    Remove-Item Env:GIT_*
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GIT_CONFIG_GLOBAL = Join-Path $repo 'empty.config'
    $env:GIT_ATTR_NOSYSTEM = '1'
    $env:XDG_CONFIG_HOME = $repo

    git -C $repo init --quiet --template=
    git -C $repo config --local user.name 'Test Runner'
    git -C $repo config --local user.email 'runner@example.invalid'
    git -C $repo config --local core.hooksPath .githooks
    git -C $repo config --local core.ignoreCase false

    $null = New-Item -ItemType Directory -Path "$repo/Tools", "$repo/.githooks", "$repo/empty"
    foreach ($path in '.gitignore', '.githooks/pre-commit', 'Tools/Test-RepositoryData.ps1', 'Tools/RepositoryData.psd1') {
        Copy-Item -LiteralPath "$source/$path" -Destination "$repo/$path"
    }
    if (-not $IsWindows) {
        chmod +x "$repo/.githooks/pre-commit"
    }

    $paths = foreach ($extension in 'mp4', 'mkv', 'mov', 'avi', 'webm', 'wav', 'mp3', 'm4a', 'aac') {
        "clip.$extension"
        "clip.$($extension.ToUpperInvariant())"
    }
    $video = 'fixture-42 clip.Mp4'
    $local = 'fixture-42.local.json'
    $paths += $video, $local, '.samples/info.txt'
    $allowed = 'Examples/ClipConveyor.example.json', 'Sources/Media/Defaults.json', '.claude/skills/clip-judge/SKILL.md'
    $ignored = git -C $repo check-ignore -- @paths @allowed
    $differences = Compare-Object -ReferenceObject $paths -DifferenceObject $ignored -CaseSensitive
    if ($differences) {
        throw "Git ignored the wrong set of paths. Review $($differences.InputObject)."
    }

    $commit = { git -C $repo commit --quiet -m 'Save the sample' }
    $history = { pwsh -NoLogo -NoProfile -WorkingDirectory $repo -File "$repo/Tools/Test-RepositoryData.ps1" -History }
    [IO.File]::WriteAllText("$repo/$video", 'sample')
    git -C $repo add -f -- $video
    Assert-Rejection media $commit
    git -C $repo rm --quiet --cached -- $video

    [IO.File]::WriteAllText("$repo/$local", '{}')
    git -C $repo add -f -- $local
    Assert-Rejection 'local data' $commit
    git -C $repo rm --quiet --cached -- $local

    # Only the staged copy counts. Change the disk copy in both directions.
    $text = "$repo/fixture-42.txt"
    [IO.File]::WriteAllText($text, 'a' * 1MB)
    git -C $repo add -- $text
    [IO.File]::WriteAllText($text, 'b' * (1MB + 1))
    & $commit
    & $history
    git -C $repo add -- $text
    [IO.File]::WriteAllText($text, 'small')
    Assert-Rejection size $commit

    [IO.File]::WriteAllText($text, "prefix`0suffix")
    git -C $repo add -- $text
    Assert-Rejection binary $commit

    [IO.File]::WriteAllText($text, "version https://git-lfs.github.com/spec/v1`noid sha256:$('a' * 64)`nsize 12`n")
    git -C $repo add -- $text
    Assert-Rejection LFS $commit

    [IO.File]::WriteAllText($text, 'c' * 2MB)
    git -C $repo add -- $text
    Assert-Rejection size $commit

    # Simulate a clone without the hook. Keep the two history failures independent.
    git -C $repo config --local core.hooksPath empty
    & $commit
    Assert-Rejection size $history
    git -C $repo switch --quiet -c deletion HEAD^
    git -C $repo add -f -- $video
    & $commit
    git -C $repo rm --quiet -- $video
    & $commit
    Assert-Rejection media $history
}
finally {
    Remove-Item -LiteralPath $repo -Force -Recurse
}
