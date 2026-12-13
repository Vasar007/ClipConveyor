#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

function Test-GoldProtection {
    param($Config, $Id)

    & (Get-Module Recordings) {
        param($settings, $key)
        Test-RecordingProtected -Config $settings -Id $key
    } $Config $Id
}

function Write-GoldData {
    param($Path, $Value)

    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Value -Depth 10))
}

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $manifest = $paths.GoldManifest
    $key = '1-' + ('a' * 64)
    Assert-RecordingError { Test-GoldProtection $config $key } 'manifest missing'
    Assert-RecordingError { New-ClipGoldManifest -Config $config } 'AcknowledgeEmpty'
    New-ClipGoldManifest -Config $config -AcknowledgeEmpty
    $empty = Test-ClipGoldManifest -Config $config
    Assert-Recording ($empty.Valid -and $empty.Found -is [array] -and !$empty.Found.Length -and
        $empty.Missing -is [array] -and !$empty.Missing.Length) 'The empty manifest must return two empty lists.'
    $protected = Test-GoldProtection $config $key
    Assert-Recording ($protected -is [bool] -and !$protected) 'The empty manifest must allow unprotected files.'
    foreach ($marker in $false, 'true', 1, $null) {
        Write-GoldData $manifest @{ Version = 1; Entries = @(); AcknowledgedEmpty = $marker }
        Assert-RecordingError { Test-GoldProtection $config $key } 'acknowledgment'
    }
    Write-GoldData $manifest @{ Version = 1; Entries = @() }
    Assert-RecordingError { Test-GoldProtection $config $key } 'acknowledgment'
}
finally { Remove-RecordingFixture -Config $config }

'Gold tests passed.'

$config = New-RecordingFixture
try {
    $paths = $config.Setup.Paths
    $manifest = $paths.GoldManifest
    $first = Join-Path $paths.Library 'red.bin'
    $second = Join-Path $paths.Library 'blue.bin'
    $list = Join-Path $paths.Work 'list.txt'
    $gold = Join-Path $paths.Work 'clips.json'
    $create = @{ Config = $config; RawListPath = $list; GoldPath = $gold }
    $bytes = [byte[]]::new(2MB + 1)
    [IO.File]::WriteAllBytes($first, $bytes)
    [IO.File]::WriteAllLines($list, [string[]]@($first, $second))
    $rows = @(
        @{ raw = $first.Replace('\', '/'); game = 'Demo'; start = 0; end = 1.5; clip = 'ignore.bin' }
        @{ raw = $second; game = 'Sample'; start = 1; end = 2; raw_duration = 5; duration = 1 }
        @{ raw = $first; game = 'Demo'; start = 2.5; end = 3 }
    )
    Write-GoldData $gold $rows
    Assert-RecordingError { New-ClipGoldManifest @create -AcknowledgeEmpty } 'without input'
    Assert-RecordingError { New-ClipGoldManifest @create } 'file in the raw list is missing'
    [IO.File]::Open($list, 'Open', 'Read', 'None').Dispose()
    [IO.File]::WriteAllText($second, 'data')
    Write-GoldData $gold @($rows[0])
    Assert-RecordingError { New-ClipGoldManifest @create } 'no gold clips'
    Write-GoldData $gold ($rows + @{ raw = $list; game = 'Demo'; start = 1; end = 2 })
    Assert-RecordingError { New-ClipGoldManifest @create } 'outside the raw list'
    Write-GoldData $gold ($rows + @{ raw = $second; game = 'Demo'; start = 3; end = 4 })
    Assert-RecordingError { New-ClipGoldManifest @create } 'same game'
    Write-GoldData $gold ($rows + @{ raw = $first; game = 'Demo'; start = 1; end = 1 })
    Assert-RecordingError { New-ClipGoldManifest @create } 'Invalid gold clip'
    Assert-Recording (![IO.File]::Exists($manifest)) 'An invalid input created a manifest.'

    Write-GoldData $gold $rows
    $output = New-ClipGoldManifest @create
    Assert-Recording ($null -eq $output) 'Creation returned extra output.'
    $saved = [IO.File]::ReadAllText($manifest)
    Assert-Recording ($saved -notmatch '\.bin|duration|raw|path') 'The manifest stored a path or an extra field.'
    $data = ConvertFrom-Json -InputObject $saved -AsHashtable
    $red, $blue = $data.Entries
    $key = Get-ClipFingerprint -Config $config -Path $first
    Assert-Recording ($red.Id -cmatch '^g[0-9a-f]{16}$' -and $red.Id -ne $blue.Id -and
        $red.Game -eq 'Demo' -and $red.Fingerprint -eq $key -and $red.Size -eq $bytes.Length -and
        $red.Sha256 -eq (Get-FileHash -LiteralPath $first -Algorithm SHA256).Hash) 'Incorrect identity for the first file.'
    Assert-RecordingError { New-ClipGoldManifest -Config $config -AcknowledgeEmpty } 'already exists'
    Assert-Recording ([IO.File]::ReadAllText($manifest) -ceq $saved) 'Creation replaced an existing manifest.'

    $nested = [IO.Directory]::CreateDirectory((Join-Path $paths.Archive 'nested')).FullName
    $moved = Join-Path $nested 'moved.bin'
    [IO.File]::Move($second, $moved)
    [IO.File]::WriteAllText($second, 'swap')
    $archive = $paths.Archive
    $paths.Archive = $null
    $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    $link = Join-Path $paths.Library 'link'
    $null = New-Item -ItemType $linkType -Path $link -Target $archive
    try { $result = Test-ClipGoldManifest -Config $config }
    finally { Remove-Item -LiteralPath $link -Force }
    Assert-Recording (!$result.Valid -and $result.Missing.Length -eq 1 -and $result.Missing[0] -eq $blue.Id) `
        'The scan accepted a link or the wrong content at the original path.'
    $paths.Archive = $archive
    $result = Test-ClipGoldManifest -Config $config -Full
    Assert-Recording ($result.Valid -and $result.Found.Length -eq 2 -and $result.Found.Path -contains $moved) `
        'The scan lost a renamed file in the archive.'
    $clips = ($result.Found | Where-Object Id -EQ $red.Id).Clips
    Assert-Recording ($clips.Length -eq 2 -and $clips[0].Start -eq 0 -and $clips[0].End -eq 1.5 -and
        $clips[1].Start -eq 2.5 -and $clips[1].End -eq 3) 'The scan lost clip times or mixed the two files.'

    # The middle byte lies outside both fingerprint samples.
    $bytes[1MB] = 1
    [IO.File]::WriteAllBytes($first, $bytes)
    Assert-Recording (Test-ClipGoldManifest -Config $config).Valid 'The quick scan used the full hash.'
    $result = Test-ClipGoldManifest -Config $config -Full
    Assert-Recording (!$result.Valid -and $result.Missing.Length -eq 1 -and $result.Missing[0] -eq $red.Id) `
        'The full scan missed a change in the middle of the file.'
    $protected = Test-GoldProtection $config $key
    Assert-Recording ($protected -is [bool] -and $protected) 'The guard must protect a matching fingerprint.'
    Assert-Recording ([IO.File]::ReadAllText($manifest) -ceq $saved) 'The scan changed the manifest.'

    foreach ($change in @(
        { $data.Version = '1' }
        { $data.Entries[1].Id = $red.Id }
        { $data.Entries[1].Size++ }
        { $data.Entries[1].Sha256 = 'bad' }
        { $data.Entries[1].Path = $second }
        { $data.Entries[1].Clips[0].Start = '1' }
    )) {
        $data = ConvertFrom-Json -InputObject $saved -AsHashtable
        & $change
        Write-GoldData $manifest $data
        Assert-RecordingError { Test-GoldProtection $config $key } 'Invalid gold|Duplicate ID'
    }
    [IO.File]::WriteAllText($manifest, $saved)
    Assert-RecordingError { Remove-ClipGoldEntry -Config $config -Id '*' } 'Unknown gold entry'
    Remove-ClipGoldEntry -Config $config -Id $red.Id -WhatIf
    Assert-Recording ([IO.File]::ReadAllText($manifest) -ceq $saved) 'The preview removed gold protection.'
    Remove-ClipGoldEntry -Config $config -Id $red.Id
    Assert-Recording (!(Test-GoldProtection $config $key) -and (Test-GoldProtection $config $blue.Fingerprint)) `
        'Removing one ID must leave exactly the other file protected.'
    Assert-RecordingError { Remove-ClipGoldEntry -Config $config -Id $blue.Id } 'AcknowledgeEmpty'
    Remove-ClipGoldEntry -Config $config -Id $blue.Id -AcknowledgeEmpty
    $empty = Test-ClipGoldManifest -Config $config
    Assert-Recording ($empty.Valid -and !$empty.Found.Length -and [IO.File]::Exists($first) -and
        [IO.File]::Exists($moved)) 'Removing protection must preserve both files and leave a valid empty manifest.'
}
finally { Remove-RecordingFixture -Config $config }
