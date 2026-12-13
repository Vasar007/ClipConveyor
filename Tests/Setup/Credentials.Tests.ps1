#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../Sources/Setup/Credentials.ps1')
Initialize-ClipTokenStore

class MemoryTokenStore {
    static [hashtable] $Entries = @{}

    static [void] Write([string] $Name, [securestring] $Value) {
        $old = [MemoryTokenStore]::Entries[$Name]
        if ($old) { $old.Dispose() }
        [MemoryTokenStore]::Entries[$Name] = $Value.Copy()
    }

    static [securestring] Read([string] $Name) {
        if (![MemoryTokenStore]::Entries.ContainsKey($Name)) { throw 'No token for this work folder.' }
        return [MemoryTokenStore]::Entries[$Name].Copy()
    }
}

if ($IsWindows) {
    # Never call Credential Manager, even if the code stops using the test double.
    [Runtime.InteropServices.NativeLibrary]::SetDllImportResolver(
        [ClipConveyor.WindowsTokenStore].Assembly, { throw 'The test cannot call native Windows APIs.' }
    )
    # Match the CREDENTIALW ABI without opening the real vault.
    $layout = [ClipConveyor.WindowsTokenStore].GetNestedType('Credential', [Reflection.BindingFlags]::NonPublic)
    $size, $blob, $persist, $user = if ([IntPtr]::Size -eq 8) { 80, 40, 48, 72 } else { 52, 28, 32, 48 }
    if ([Runtime.InteropServices.Marshal]::SizeOf([type]$layout) -ne $size -or
        [Runtime.InteropServices.Marshal]::OffsetOf($layout, 'Type').ToInt32() -ne 4 -or
        [Runtime.InteropServices.Marshal]::OffsetOf($layout, 'Blob').ToInt32() -ne $blob -or
        [Runtime.InteropServices.Marshal]::OffsetOf($layout, 'Persist').ToInt32() -ne $persist -or
        [Runtime.InteropServices.Marshal]::OffsetOf($layout, 'UserName').ToInt32() -ne $user) {
        throw 'The stored credential does not match the Windows structure.'
    }
    function Get-ClipTokenStore { return [MemoryTokenStore] }
}

function Assert-ClipExternalPath {
    param([string] $Path)
    if ($Path -eq $script:blocked) { throw 'The path guard refused this location.' }
}

function ConvertTo-TestValue {
    param([string] $Text)
    $value = [securestring]::new()
    foreach ($character in $Text.ToCharArray()) { $value.AppendChar($character) }
    return $value
}

function Assert-Refusal {
    param([scriptblock] $Operation, [string] $Reason)

    $failure = $null
    $records = [Collections.Generic.List[object]]::new()
    try {
        & $Operation *>&1 | ForEach-Object { $records.Add($_) }
    }
    catch {
        $failure = $_
    }
    if ($records.Count -or !$failure -or $failure.Exception.Message -notmatch $Reason) {
        throw "Expected a refusal without output. The reason must match '$Reason'."
    }
    if ($failure.Exception.ToString().Contains($marker)) { throw 'The error exposed the test value.' }
    $script:checks++
}

function Assert-Read {
    param([string] $Expected)

    $result = Get-ClipBotToken -Config $config *>&1
    if ($result -isnot [securestring]) { throw 'The reader must return only one secure string.' }
    try {
        if ([Net.NetworkCredential]::new('', $result).Password -cne $Expected) {
            throw 'The reader returned the wrong value.'
        }
    }
    finally {
        $result.Dispose()
    }
    $script:checks++
}

function Assert-UnsafeLocation {
    param([string] $Reason)

    Assert-Refusal { Get-ClipBotToken -Config $config } $Reason
    Assert-Refusal { Set-ClipBotToken -Config $config -Token $first } $Reason
}

$checks = 0
$blocked = ''
$marker = [guid]::NewGuid().ToString('N')
$prefix = [string](Get-Random -Minimum 100000 -Maximum 999999) + ':'
$initial = $prefix + $marker + '_A-'
$replacement = $prefix + $marker + '_B-'
$first = ConvertTo-TestValue $initial
$second = ConvertTo-TestValue $replacement
$scratch = [IO.Directory]::CreateTempSubdirectory('clip-token-')
try {
    $work = Join-Path $scratch.FullName 'Work space'
    $config = @{ Setup = @{ Paths = @{ Work = $work } } }
    $folder = Join-Path $work 'Setup'
    $path = Join-Path $folder 'telegram.token'

    Assert-Refusal { Get-ClipBotToken -Config $config } 'token|Setup directory'
    $blocked = if ($IsWindows) { $work } else { $path }
    Assert-UnsafeLocation 'path guard'
    $blocked = ''

    $invalidValues = @(
        '', $marker, $prefix, ($prefix + 'x'), ($initial + ' '),
        ($initial + [char]0), ($initial + [char]10), ($prefix + $marker + '/')
    )
    foreach ($bad in $invalidValues) {
        $invalid = ConvertTo-TestValue $bad
        try {
            Assert-Refusal { Set-ClipBotToken -Config $config -Token $invalid } 'invalid'
        }
        finally {
            $invalid.Dispose()
        }
    }
    if ([IO.Directory]::Exists($work) -or [MemoryTokenStore]::Entries.Count) {
        throw 'A read or rejected write changed the store.'
    }

    if (@(Set-ClipBotToken -Config $config -Token $first *>&1).Count) { throw 'The writer produced output.' }
    if ($first.Length -ne $initial.Length) { throw 'The writer changed the input.' }
    Assert-Read $initial
    if ($IsWindows) {
        $key = @([MemoryTokenStore]::Entries.Keys)[0]
        if ($key -cnotmatch '^ClipConveyor/Telegram/[A-F0-9]{64}$' -or [IO.Directory]::Exists($work)) {
            throw 'Windows must use a private target name and leave the work folder alone.'
        }
        $config.Setup.Paths.Work = $work.ToUpperInvariant() + '\'
        Assert-Read $initial
        $config.Setup.Paths.Work = $work + '-other'
        Assert-Refusal { Get-ClipBotToken -Config $config } 'No token'
        $config.Setup.Paths.Work = $work
    }
    else {
        $private = [IO.UnixFileMode]'UserRead,UserWrite'
        $privateFolder = $private -bor [IO.UnixFileMode]::UserExecute
        if ([IO.File]::GetUnixFileMode($path) -ne $private -or
            [IO.File]::GetUnixFileMode($folder) -ne $privateFolder) {
            throw 'The file or its folder has unsafe permissions.'
        }
        $sibling = Join-Path $folder 'telegram.token.tmp'
        [IO.File]::WriteAllText($sibling, 'Keep this file.')
        $reader = [IO.File]::OpenText($path)
    }

    try {
        Set-ClipBotToken -Config $config -Token $second
        Assert-Read $replacement
        if ($IsLinux -and $reader.ReadToEnd() -cne $initial) {
            throw 'Rotation changed an open file in place.'
        }
    }
    finally {
        if ($IsLinux) { $reader.Dispose() }
    }

    if ($IsWindows) {
        [MemoryTokenStore]::Entries[$key].Dispose()
        [MemoryTokenStore]::Entries[$key] = ConvertTo-TestValue $marker
        Assert-Refusal { Get-ClipBotToken -Config $config } 'invalid'
    }
    else {
        if ([IO.Directory]::GetFiles($folder).Count -ne 2 -or [IO.File]::ReadAllText($sibling) -cne 'Keep this file.') {
            throw 'Rotation changed a sibling or left a temporary file.'
        }
        [IO.File]::SetUnixFileMode($folder, $privateFolder -bor [IO.UnixFileMode]::OtherExecute)
        Assert-UnsafeLocation 'private'
        [IO.File]::SetUnixFileMode($folder, $privateFolder)
        [IO.File]::SetUnixFileMode($path, $private -bor [IO.UnixFileMode]::GroupRead)
        Assert-UnsafeLocation 'private'
        [IO.File]::SetUnixFileMode($path, $private)

        $config.Setup.Paths.Work = Join-Path $scratch.FullName 'Other'
        $null = [IO.Directory]::CreateDirectory($config.Setup.Paths.Work)
        $link = Join-Path $config.Setup.Paths.Work 'Setup'
        $null = [IO.Directory]::CreateSymbolicLink($link, $folder)
        Assert-UnsafeLocation 'directory'
        [IO.Directory]::Delete($link)
        $config.Setup.Paths.Work = $work

        $aliasPath = Join-Path $folder 'alias'
        $null = New-Item -ItemType HardLink -Path $aliasPath -Target $path
        Assert-UnsafeLocation 'private'
        [IO.File]::Delete($path)
        $null = [IO.File]::CreateSymbolicLink($path, $aliasPath)
        Assert-UnsafeLocation 'open'
        [IO.File]::Delete($aliasPath)
        Assert-UnsafeLocation 'open'
        [IO.File]::Delete($path)

        $null = [IO.Directory]::CreateDirectory($path, $privateFolder)
        Assert-UnsafeLocation 'private'
        [IO.Directory]::Delete($path)
        Set-ClipBotToken -Config $config -Token $second
        [IO.File]::WriteAllText($path, $prefix + ($marker * 100))
        Assert-UnsafeLocation 'too long'
        [IO.File]::WriteAllText($path, $marker)
        Assert-Refusal { Get-ClipBotToken -Config $config } 'invalid'
        Assert-Refusal { Set-ClipBotToken -Config $config -Token $first } 'other data'
        if ([IO.File]::ReadAllText($path) -cne $marker) { throw 'The writer replaced unrelated data.' }
    }
}
finally {
    $first.Dispose()
    $second.Dispose()
    foreach ($value in [MemoryTokenStore]::Entries.Values) { $value.Dispose() }
    if ($scratch.Parent.FullName -ne [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -or
        $scratch.Name -notlike 'clip-token-*' -or $scratch.LinkTarget) {
        throw 'Unexpected test directory.'
    }
    $scratch.Delete($true)
}
"Credential tests passed. $checks checks."
