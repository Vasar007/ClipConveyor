#requires -Version 7.4

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1.0

. "$PSScriptRoot/Transport/Clients.ps1"
. "$PSScriptRoot/Formatting/Captions.ps1"
. "$PSScriptRoot/State.ps1"
. "$PSScriptRoot/Sandbox.ps1"
. "$PSScriptRoot/Messages.ps1"
. "$PSScriptRoot/Computer.ps1"
. "$PSScriptRoot/Receiver.ps1"
. "$PSScriptRoot/Decisions.ps1"
. "$PSScriptRoot/Notices.ps1"
. "$PSScriptRoot/Stock.ps1"
. "$PSScriptRoot/Posting.ps1"

Export-ModuleMember -Function @(
    'Find-ClipTelegramChat'
    'Request-ClipFolder'
    'Request-ClipProcess'
    'Request-ClipRawDecision'
    'Send-ClipReview'
    'Close-ClipReview'
    'Add-ClipPost'
    'Sync-ClipTelegram'
    'Send-ClipFailure'
    'Invoke-ClipTelegramService'
    'Get-ClipTelegramPending'
    'Resolve-ClipTelegramSend'
    'Get-ClipTelegramSandbox'
    'Add-ClipTelegramUpdate'
)
