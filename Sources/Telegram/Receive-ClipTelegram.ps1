#requires -Version 7.4

[CmdletBinding()]
param([Parameter(Mandatory)] [string] $ConfigPath)

$ErrorActionPreference = 'Stop'
try {
    if (![IO.Path]::IsPathFullyQualified($ConfigPath)) { throw 'Provide an absolute path.' }
    Import-Module (Join-Path $PSScriptRoot '../Setup/Setup.psm1')
    $telegram = Import-Module (Join-Path $PSScriptRoot 'Telegram.psm1') -PassThru
    $config = Get-ClipConfiguration -ConfigPath $ConfigPath
    if ($config.Setup.LocalTarget -ne 'Service' -or $config.Setup.Preset -ne 'Split') {
        throw 'Run this receiver on the service target.'
    }
    $reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.UTF8Encoding]::new($false, $true))
    try { $json = $reader.ReadToEnd() }
    finally { $reader.Dispose() }
    $result = & $telegram {
        param($settings, $message)
        $request = ConvertFrom-ClipWireJson -Json $message
        Invoke-TgReceiver $settings $request ([DateTimeOffset]::UtcNow)
    } $config $json
    $encoded = ConvertTo-Json -InputObject $result -Depth 30 -Compress -WarningAction Stop
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    [Console]::Out.WriteLine($encoded)
}
catch {
    [Console]::Error.WriteLine('The service rejected the request or could not finish it.')
    exit 1
}
