#requires -Version 7.4

[CmdletBinding()]
param([Parameter(Mandatory)] [string] $ConfigPath)

$ErrorActionPreference = 'Stop'
$stage = 'Configuration'
try {
    if (![IO.Path]::IsPathFullyQualified($ConfigPath)) { throw 'Provide an absolute path.' }
    Import-Module (Join-Path $PSScriptRoot '../Setup/Setup.psm1')
    $telegram = Import-Module (Join-Path $PSScriptRoot 'Telegram.psm1') -PassThru
    $config = Get-ClipConfiguration -ConfigPath $ConfigPath
    if ($config.Setup.LocalTarget -ne 'Service' -or $config.Setup.Preset -ne 'Split') {
        throw 'Run this receiver on the service target.'
    }
    $stage = 'Protocol'
    $stream = [Console]::OpenStandardInput()
    try { $request = & $telegram { param($pipe) Read-ClipServiceRequest -Stream $pipe } $stream }
    finally { $stream.Dispose() }
    $stage = 'Service'
    $result = & $telegram {
        param($settings, $payload)
        Invoke-TgReceiver $settings $payload ([DateTimeOffset]::UtcNow)
    } $config $request
    $encoded = ConvertTo-Json -InputObject $result -Depth 30 -Compress -WarningAction Stop
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    [Console]::Out.WriteLine($encoded)
}
catch {
    [Console]::Error.WriteLine("The service could not process the request ($stage).")
    exit 1
}
