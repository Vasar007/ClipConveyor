#Requires -Version 7.4

param([switch] $History)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$root = Split-Path -Parent $PSScriptRoot
$policy = Import-PowerShellDataFile -LiteralPath "$PSScriptRoot/RepositoryData.psd1"
$blobs = @{}

function Exit-DataScan([string] $Reason) {
    # A PowerShell error record can expose the local path of the script.
    [Console]::Error.WriteLine($Reason)
    exit 1
}

if ($History) {
    if ((git -C $root rev-parse --is-shallow-repository) -ne 'false') {
        Exit-DataScan 'The scan needs the full Git history. Fetch the missing commits first.'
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
            Exit-DataScan 'Git returned a submodule or unknown entry. Commit only text files.'
        }
        $id, $size, $path = $Matches[1], [long] $Matches[2], $Matches[3]
        if ($path -match '\.([^./]+)\z' -and $Matches[1] -in $policy.MediaExtensions) {
            Exit-DataScan "Object $id is a media file. Keep recordings and samples outside Git."
        }
        if ($size -gt $policy.MaxFileBytes) {
            Exit-DataScan "Object $id exceeds the size limit of $($policy.MaxFileBytes) bytes."
        }
        if ($path -match '\.(local\.json|log|db|sqlite[^/]*|key|pem|pfx)\z' -or
            $path -match '(^|/)(\.samples/|\.env(\.|\z)|CLAUDE\.local\.md\z)' -or
            $path -match '^(work|state|tastes?|logs|recordings|library|cache)/') {
            Exit-DataScan "Object $id contains local data. Keep it outside Git."
        }
        $blobs[$id] = $size
    }
}

function Test-BlobContent {
    param([string] $ObjectId, [long] $Size, [Diagnostics.Process] $Batch)

    $Batch.StandardInput.Write("$ObjectId`n")
    $Batch.StandardInput.Flush()
    $stream = $Batch.StandardOutput.BaseStream

    # Git sends the size, a newline, the original bytes and one more newline.
    $expected = "$Size`n"
    $header = [byte[]]::new($expected.Length)
    $stream.ReadExactly($header, 0, $header.Length)
    if ([Text.Encoding]::ASCII.GetString($header) -cne $expected) {
        throw 'Git could not read the file at its recorded size.'
    }
    $bytes = [byte[]]::new($Size)
    $stream.ReadExactly($bytes, 0, $bytes.Length)
    if ($stream.ReadByte() -ne 10) {
        throw 'Git returned an incomplete file.'
    }

    try {
        $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    } catch [Text.DecoderFallbackException] {
        Exit-DataScan "Object $ObjectId contains binary data. Commit only UTF-8 text."
    }
    if ($text.Contains("`0")) {
        Exit-DataScan "Object $ObjectId contains binary data. Commit only UTF-8 text."
    }
    if ($text.TrimStart() -match '^version (https://(git-lfs|hawser)\.github\.com/spec/v1|http://git-media\.io/v/2)(\r?\n|\z)') {
        Exit-DataScan "Object $ObjectId is an LFS pointer. Keep media outside Git."
    }
}

# Read each distinct blob once. Keep paths and content out of the log.
if ($blobs.Count) {
    $info = [Diagnostics.ProcessStartInfo]::new('git', '--no-replace-objects cat-file --batch=%(objectsize)')
    $info.WorkingDirectory = $root
    $info.CreateNoWindow = $true
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $batch = [Diagnostics.Process]::Start($info)
    try {
        foreach ($id in $blobs.Keys) {
            Test-BlobContent -ObjectId $id -Size $blobs[$id] -Batch $batch
        }
    } finally {
        $batch.StandardInput.Close()
        $batch.StandardOutput.Close()
        $batch.WaitForExit()
        $status = $batch.ExitCode
        $batch.Dispose()
    }
    if ($status -ne 0) {
        throw 'Git failed to read the files.'
    }
}

'The repository data scan passed.'
