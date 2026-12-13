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
    if ($message -match 'fixture-42|failed to run' -or $message.Contains($repo)) {
        throw "The $Reason message exposed a path or reported the wrong Git error."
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

    $policy = Import-PowerShellDataFile -LiteralPath "$repo/Tools/RepositoryData.psd1"
    $limit = $policy.MaxFileBytes
    $paths = foreach ($extension in $policy.MediaExtensions) {
        "clip.$extension"
        "clip.$($extension.ToUpperInvariant())"
    }
    $video = 'fixture-42 clip.Mp4'
    $mediaFiles = $video, 'fixture-42.uL', 'fixture-42.wAv'
    $privateFiles = @(
        'fixture-42.local.json', '.samples/fixture-42.txt', 'fixture-42.sqlite-wal'
        '.env', 'fixture-42.pem', 'work/fixture-42.txt', 'fixture-42.log'
    )
    $paths += $mediaFiles
    $paths += $privateFiles
    $allowed = @(
        'Examples/ClipConveyor.example.json', 'Sources/Media/Defaults.json', '.claude/skills/clip-judge/SKILL.md'
        'Sources/Recordings/Catalog.ps1', 'Tests/Library/Library.Tests.ps1'
    )
    $ignored = git -C $repo check-ignore -- @paths @allowed
    $differences = Compare-Object -ReferenceObject $paths -DifferenceObject $ignored -CaseSensitive
    if ($differences) {
        throw "Git ignored the wrong set of paths. Review $($differences.InputObject)."
    }

    $commit = { git -C $repo commit --quiet -m 'Save the sample' }
    $history = { pwsh -NoLogo -NoProfile -WorkingDirectory $repo -File "$repo/Tools/Test-RepositoryData.ps1" -History }
    $null = New-Item -ItemType Directory -Path "$repo/.samples", "$repo/work", "$repo/Sources/Recordings"
    foreach ($path in $mediaFiles) {
        [IO.File]::WriteAllText("$repo/$path", 'sample')
        git -C $repo add -f -- $path
        Assert-Rejection media $commit
        git -C $repo rm --quiet --cached -- $path
    }
    foreach ($path in $privateFiles) {
        [IO.File]::WriteAllText("$repo/$path", '{}')
        git -C $repo add -f -- $path
        Assert-Rejection 'local data' $commit
        git -C $repo rm --quiet --cached -- $path
    }

    [IO.File]::WriteAllText("$repo/Sources/Recordings/Catalog.ps1", '# Example')
    [IO.File]::WriteAllText("$repo/guide.md", "Example`nversion https://git-lfs.github.com/spec/v1`n")

    # Only the staged copy counts. Change the disk copy in both directions.
    $text = "$repo/fixture-42.txt"
    [IO.File]::WriteAllText($text, 'a' * $limit)
    git -C $repo add -- $text guide.md Sources/Recordings/Catalog.ps1
    [IO.File]::WriteAllText($text, 'b' * ($limit + 1))
    & $commit
    & $history

    $head = git -C $repo rev-parse HEAD
    git -C $repo update-index --add --cacheinfo "160000,$head,fixture-42"
    Assert-Rejection submodule $commit
    git -C $repo update-index --force-remove -- fixture-42

    $shallow = Join-Path $repo 'short'
    git -C $repo clone --quiet --template= --depth 1 --no-local $repo $shallow
    Copy-Item -LiteralPath "$repo/Tools" -Destination $shallow -Recurse
    Assert-Rejection 'full Git history' {
        pwsh -NoLogo -NoProfile -File "$shallow/Tools/Test-RepositoryData.ps1" -History
    }

    git -C $repo add -- $text
    [IO.File]::WriteAllText($text, 'small')
    Assert-Rejection size $commit

    [IO.File]::WriteAllText($text, "prefix`0suffix")
    git -C $repo add -- $text
    Assert-Rejection binary $commit

    [IO.File]::WriteAllBytes($text, [byte[]] (0xff, 0xf1, 0x4c, 0x40))
    git -C $repo add -- $text
    Assert-Rejection binary $commit

    $headers = @(
        'version https://git-lfs.github.com/spec/v1'
        "`nversion https://git-lfs.github.com/spec/v1"
        'version http://git-media.io/v/2'
    )
    foreach ($header in $headers) {
        [IO.File]::WriteAllText($text, "$header`noid sha256:$('a' * 64)`nsize 12`n")
        git -C $repo add -- $text
        Assert-Rejection LFS $commit
    }

    [IO.File]::WriteAllText($text, 'c' * (2 * $limit))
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
