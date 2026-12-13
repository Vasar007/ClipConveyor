function Get-ClipBotToken {
    throw 'The lookup test must not request a credential.'
}

function Get-ClipConfiguration {
    param($ConfigPath)

    $configuration = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json -AsHashtable
    $configuration.Test.Calls = [Collections.Generic.List[string]]::new()
    return $configuration
}

function Test-ClipGuard {
    param($Config)

    $test = $Config.Test
    $test.Calls.Add('Guard')
    $blocked = $test.Block -and (!$test.After -or $test.Calls.Contains($test.After))
    return @{ Allowed = !$blocked; Reason = if ($blocked) { $test.Block } else { 'Ready' } }
}

function Show-ClipNotification {
    param($Config)

    $Config.Test.Calls.Add('Notify')
    return @{ Shown = $true; Reason = 'Shown' }
}
