#Requires -Version 7.4

param([switch] $History)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$root = Split-Path -Parent $PSScriptRoot
$policy = Import-PowerShellDataFile -LiteralPath "$PSScriptRoot/RepositoryData.psd1"
$blobs = [Collections.Generic.HashSet[string]]::new()

if ($History) {
    if ((git -C $root rev-parse --is-shallow-repository) -ne 'false') {
        throw 'The scan needs the full Git history. Fetch the missing commits first.'
    }
    $trees = git -C $root --no-replace-objects rev-list HEAD
} else {
    # Snapshot the index, even on the first commit or when the disk copy differs.
    $trees = git -C $root write-tree
}

foreach ($tree in $trees) {
    $listing = (git -C $root --no-replace-objects ls-tree --long -rz $tree) -join "`n"
    foreach ($entry in $listing.Split("`0", [StringSplitOptions]::RemoveEmptyEntries)) {
        if ($entry -notmatch '(?s)\A\d+ blob ([0-9a-f]+) +(\d+)\t(.+)\z') {
            throw 'Git returned an unknown entry. Commit only text files.'
        }
        $id, $size, $path = $Matches[1], [long] $Matches[2], $Matches[3]
        if ($path -match '\.([^./]+)\z' -and $Matches[1] -in $policy.MediaExtensions) {
            throw "A media file is in tree $tree. Keep recordings and samples outside Git."
        }
        if ($size -gt $policy.MaxFileBytes) {
            throw "A file in tree $tree exceeds the size limit of $($policy.MaxFileBytes) bytes."
        }
        if ($path -match '(^|/)(\.samples/|[^/]*\.local\.json$|\.env(\.|$)|[^/]+\.(key|pem|pfx)$)' -or
            $path -match '^(work|state|tastes?|logs|recordings|library|cache)/') {
            throw "Tree $tree contains local data. Keep it outside Git."
        }
        [void] $blobs.Add($id)
    }
}

# Scan each distinct blob once. Keep paths and content out of the log.
if ($blobs.Count) {
    $blobs | git -C $root --no-replace-objects cat-file --batch | ForEach-Object {
        if ($_.Contains("`0")) {
            throw 'Git found binary data. Commit only text files.'
        }
        if ($_ -match '^version https://(git-lfs|hawser)\.github\.com/spec/v1$') {
            throw 'Git found an LFS pointer. Keep media outside Git.'
        }
        if ($_ -match '^[0-9a-f]{40,64} missing$') {
            throw 'Git could not read a file. Restore the missing object before you continue.'
        }
    }
}

'The repository data scan passed.'
