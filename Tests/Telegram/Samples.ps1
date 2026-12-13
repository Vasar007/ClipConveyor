#requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$source = Join-Path $PSScriptRoot '../../Sources/Telegram'
Import-Module -Name (Join-Path $source 'Telegram.psm1')

function Get-TestConfig {
    param([string] $Root)
    $options = Get-Content -LiteralPath (Join-Path $source 'Defaults.json') -Raw | ConvertFrom-Json -AsHashtable
    if ($options.Mode -cne 'Sandbox') { throw 'Expected the sandbox.' }
    $options.ServiceWork = Join-Path $Root 'Server'
    $paths = @{ Work = Join-Path $Root 'PC'; Library = Join-Path $Root 'Library' }
    [void][IO.Directory]::CreateDirectory((Join-Path $paths.Work 'Media'))
    [void][IO.Directory]::CreateDirectory($paths.Library)
    return @{ Setup = @{ Paths = $paths }; Telegram = $options; Recordings = @{ RemovalEnabled = $true } }
}

function Initialize-TestRaw {
    param($Config, [string] $Id, [switch] $Backlog)
    $paths = $Config.Setup.Paths
    $clip = @{
        Id = "c$Id"
        Game = 'Relay Test'
        Start = 1
        End = 11
        Decision = 'Pending'
        Actor = $null
        Caption = "Round $Id"
        Tags = @('race')
        SharePath = Join-Path $paths.Work "Media/$Id.mp4"
        TrimPath = Join-Path $paths.Library "trim-$Id.mp4"
    }
    [IO.File]::WriteAllText($clip.SharePath, "share-$Id")
    [IO.File]::WriteAllText($clip.TrimPath, "trim-$Id")
    return @{
        Id = $Id
        Game = $clip.Game
        Path = Join-Path $paths.Library "raw-$Id.mp4"
        Candidates = @($clip)
        Backlog = $Backlog.IsPresent
    }
}

function Get-TestMessage {
    param($Config, [string] $Kind)
    (Get-ClipTelegramSandbox -Config $Config).Messages | Where-Object Kind -CEQ $Kind
}

function Add-TestTap {
    param($Config, $Message, [string] $Action)
    $data = ($Message.Buttons | Where-Object Text -CEQ $Action).Data
    $null = Add-ClipTelegramUpdate -Config $Config -MessageId $Message.MessageId -Data $data
}

function Submit-TestReview {
    param($Call, $Raw)
    $clip = $Raw.Candidates[0]
    $receipt = Send-ClipReview @Call -Raw $Raw -Candidate $clip
    $message = Get-TestMessage $Call.Config Review | Where-Object MessageId -EQ $receipt.MessageId
    Add-TestTap $Call.Config $message Post
    $null = Invoke-ClipTelegramService @Call
    $decision = (Sync-ClipTelegram @Call).Raws | Where-Object Id -CEQ $Raw.Id
    $clip.Decision = $decision.Candidates[0].Decision
    $clip.Actor = $decision.Candidates[0].Actor
    Add-ClipPost @Call -Raw $Raw -Candidate $clip
}
