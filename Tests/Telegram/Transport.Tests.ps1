#requires -Version 7.4
param([string] $Probe, [ValidatePattern('^clip-transport-[a-zA-Z0-9._-]+$')] [string] $Folder)
. (Join-Path $PSScriptRoot 'Samples.ps1')
. (Join-Path $source 'Transport/Clients.ps1')

$sizes = @{ Large = 50000000; Empty = 0; Negative = -1; Fraction = 1.5; String = '1'; Trailing = 1MB + 42 }
if ($Probe -and $sizes.ContainsKey($Probe)) {
    $header = @{ Operation = 'Stock'; Data = @{ Size = $sizes[$Probe] } } | ConvertTo-Json -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($header + [char]10)
    $stream = [IO.MemoryStream]::new()
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        if ($Probe -eq 'Trailing') { $stream.SetLength($stream.Length + $sizes.Trailing + 1) }
        $stream.Position = 0
        Read-ClipServiceRequest -Stream $stream
    }
    finally { $stream.Dispose() }
    return
}

Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

public class TelegramDouble : HttpMessageHandler
{
    public static string Reply, Body, Method, Type;
    public static int Code = 200, Calls;
    public static async Task ReleaseLock(IDisposable held)
    {
        await Task.Delay(400).ConfigureAwait(false);
        held.Dispose();
    }
    protected override async Task<HttpResponseMessage> SendAsync(
        HttpRequestMessage request, CancellationToken cancellation)
    {
        if (request.RequestUri.Scheme != "https" || request.RequestUri.Host != "api.telegram.org"
            || request.Method != HttpMethod.Post || request.RequestUri.Segments.Length != 3)
            throw new InvalidOperationException();
        Calls++;
        Method = request.RequestUri.Segments[2];
        Body = await request.Content.ReadAsStringAsync(cancellation);
        Type = request.Content.Headers.ContentType.MediaType;
        if (Code < 0) throw new HttpRequestException(request.RequestUri.ToString());
        return new HttpResponseMessage((HttpStatusCode)Code) { Content = new StringContent(Reply) };
    }
}
'@

$handler = Get-ClipBotHandler
if ($handler.AllowAutoRedirect) { throw 'A redirect could disclose the bot URL.' }
$handler.Dispose()

function Get-ClipBotHandler { [TelegramDouble]::new() }

function Get-ClipBotToken {
    param($Config)
    $value = [Security.SecureString]::new()
    foreach ($letter in $Config.Sample.ToCharArray()) { $value.AppendChar($letter) }
    return $value
}

$client = @{
    Sample = 'local-sentinel'
    Telegram = @{ Mode = 'Live'; RequestTimeoutSeconds = 15; StockTimeoutSeconds = 30; SshTarget = 'sample-alias' }
    Setup = @{ Tools = @{ Ssh = 'unused' } }
}
$module = Get-Module Telegram
$liveQuestion = {
    param($settings, $name)
    function Get-ClipBotHandler { [TelegramDouble]::new() }
    function Get-ClipBotToken {
        param($Config)
        if ($Config.NoToken) { throw 'Simulated missing credential.' }
        $secret = [Security.SecureString]::new()
        foreach ($letter in $Config.Sample.ToCharArray()) { $secret.AppendChar($letter) }
        return $secret
    }
    Request-ClipFolder -Config $settings -Folder $name
}
if ($Probe) {
    switch ($Probe) {
        Alias {
            $client.Telegram.SshTarget = '-V'
            Get-ClipSshStartInfo $client
        }
        Duplicate { ConvertFrom-ClipWireJson '{"ok":false,"OK":true}' }
        Network {
            [TelegramDouble]::Code = -1
            Invoke-ClipBotApi $client sendMessage @{ text = 'sample' }
        }
        Uncertain {
            [TelegramDouble]::Code = 502
            [TelegramDouble]::Reply = '{"ok":false,"error_code":400}'
            Invoke-ClipBotApi $client sendVideo @{ video = 'sample' }
        }
        Echo {
            [TelegramDouble]::Reply = '{"ok":true,"result":{"message_id":19,"text":"local-sentinel"}}'
            Invoke-ClipBotApi $client sendMessage @{ text = 'sample' }
        }
        { $_ -in 'Preflight','WrongChat' } {
            $client.Setup.Preset = 'PCOnly'
            $client.Setup.Paths = @{ Work = Join-Path ([IO.Path]::GetTempPath()) $Folder }
            $client.Telegram.OwnerId = 42
            $client.Telegram.ChannelId = -21
            $client.NoToken = $Probe -eq 'Preflight'
            [TelegramDouble]::Reply = '{"ok":true,"result":{"message_id":22,"chat":{"id":43}}}'
            try { & $module $liveQuestion $client $Probe }
            finally {
                if ($client.NoToken -and [TelegramDouble]::Calls) { throw 'An unauthenticated request ran.' }
            }
        }
        ExtraBytes {
            $frame = '{"Operation":"Sync","Data":{}}' + [char]10 + 'extra'
            $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($frame))
            try { Read-ClipServiceRequest -Stream $stream }
            finally { $stream.Dispose() }
        }
        InlineVideo {
            $frame = '{"Operation":"Stock","Data":{"Size":1,"Content":"x"}}' + [char]10
            $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($frame))
            try { Read-ClipServiceRequest -Stream $stream }
            finally { $stream.Dispose() }
        }
    }
    return
}

$cases = @('Alias', 'Duplicate', 'Network', 'Uncertain', 'Echo', 'ExtraBytes', 'InlineVideo') + @($sizes.Keys)
foreach ($case in $cases) {
    $expected = switch ($case) {
        Alias { 'Invalid SSH target' }
        Duplicate { 'Could not read the JSON object' }
        Network { 'Network' }
        ExtraBytes { 'Unexpected bytes' }
        Trailing { 'Unexpected bytes' }
        { $_ -in 'Large','Empty','Negative','Fraction','String' } { 'Invalid video size' }
        InlineVideo { 'Invalid request header' }
        default { 'Protocol' }
    }
    $errorText = & pwsh -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -Probe $case 2>&1
    if (!$LASTEXITCODE -or ($errorText -join '') -notmatch $expected -or ($errorText -join '') -match $client.Sample) {
        throw "The $case probe did not fail safely."
    }
}

$root = [IO.Directory]::CreateTempSubdirectory('clip-transport-')
try {
    if (!$module.ExportedFunctions.ContainsKey('Find-ClipTelegramChat')) { throw 'Missing discovery command.' }
    $client.Setup.Preset = 'Split'
    $client.Setup.LocalTarget = 'Service'
    $client.Setup.Paths = @{ Work = $root.FullName }
    [TelegramDouble]::Reply = @'
{"ok":true,"result":[
  {"message":{"chat":{"id":42,"type":"private"},"from":{"id":42,"is_bot":false},"text":"private"}},
  {"message":{"chat":{"id":42,"type":"private"},"from":{"id":42,"is_bot":false}}},
  {"message":{"chat":{"id":56,"type":"private"},"from":{"id":56,"is_bot":false}}},
  {"message":{"chat":{"id":75,"type":"private"},"from":{"id":77,"is_bot":false}}},
  {"message":{"chat":{"id":80,"type":"private"},"from":{"id":80,"is_bot":true}}},
  {"channel_post":{"chat":{"id":-1234567890123,"type":"channel"},"text":"private"}},
  {"channel_post":{"chat":{"id":-22,"type":"channel","username":"public"}}},
  {"message":{"chat":{"id":-43,"type":"group"}}}
]}
'@
    $chats = @(& $module {
        param($settings)
        function Get-ClipBotHandler { [TelegramDouble]::new() }
        function Get-ClipBotToken {
            param($Config)
            $secret = [Security.SecureString]::new()
            foreach ($letter in $Config.Sample.ToCharArray()) { $secret.AppendChar($letter) }
            return $secret
        }
        Find-ClipTelegramChat -Config $settings
    } $client)
    if (($chats.Role -join ',') -cne 'Owner,Owner,Channel' -or ($chats.Id -join ',') -cne '42,56,-1234567890123' -or
        @($chats | Where-Object { $_.Count -ne 2 -or $_.Id -isnot [long] }).Count -or
        [TelegramDouble]::Calls -ne 1 -or [TelegramDouble]::Method -cne 'getUpdates' -or
        [TelegramDouble]::Body.Contains('offset') -or
        (Get-ChildItem -LiteralPath $root -Recurse -Filter '*.json')) {
        throw 'Discovery exposed data, selected a chat or acknowledged an update.'
    }

    [TelegramDouble]::Reply = '{"ok":true,"result":[{"update_id":9007199254740993,"text":"東京"}]}'
    $reply = Invoke-ClipBotApi $client getUpdates @{ offset = 99 }
    if ($reply.result -isnot [array] -or $reply.result[0].update_id -ne 9007199254740993L -or
        $reply.result[0].text -cne '東京' -or [TelegramDouble]::Method -cne 'getUpdates' -or
        [TelegramDouble]::Type -cne 'application/json' -or [TelegramDouble]::Body -cne '{"offset":99}') {
        throw 'The JSON client lost a field or changed the request.'
    }
    $file = Join-Path $root 'temporary.mp4'
    [IO.File]::WriteAllText($file, 'sample bytes')
    [TelegramDouble]::Reply = '{"ok":true,"result":{"message_id":12,"video":{"file_id":"new"}}}'
    $body = @{ chat_id = 42; caption = 'Гонка'; reply_markup = @{ inline_keyboard = ,@(@{ text = 'OK' }) } }
    $reply = Invoke-ClipBotApi $client sendVideo $body $file
    if ($reply.result.video.file_id -cne 'new' -or [TelegramDouble]::Type -cne 'multipart/form-data' -or
        [TelegramDouble]::Body.Contains('temporary.mp4')) { throw 'The upload exposed the file name.' }
    foreach ($expected in 'sample bytes','video/mp4','clip.mp4','Гонка','{"inline_keyboard":[[{"text":"OK"}]]}') {
        if (![TelegramDouble]::Body.Contains($expected)) { throw "Missing upload field $expected." }
    }
    [IO.File]::Open($file, 'Open', 'ReadWrite', 'None').Dispose()

    [TelegramDouble]::Code = 429
    [TelegramDouble]::Reply = '{"ok":false,"error_code":429,"parameters":{"retry_after":33}}'
    $reply = Invoke-ClipBotApi $client sendMessage @{}
    if ($reply.ok -or $reply.parameters.retry_after -ne 33) { throw 'The client ignored the wait time.' }
    [TelegramDouble]::Code = 400
    [TelegramDouble]::Reply = '{"ok":false,"error_code":400,"description":"Bad Request: FILE_REFERENCE_EXPIRED"}'
    if (!(Invoke-ClipBotApi $client sendVideo @{}).InvalidFileId) { throw 'The client missed an expired video.' }
    [TelegramDouble]::Reply = '{"ok":false,"error_code":400,"description":"local-sentinel"}'
    $reply = Invoke-ClipBotApi $client sendVideo @{}
    if ($reply.Contains('InvalidFileId') -or $reply.description.Contains($client.Sample)) {
        throw 'A generic failure triggered an upload or exposed the credential.'
    }

    $client.Setup.Preset = 'PCOnly'
    $client.Telegram.OwnerId = 42
    $client.Telegram.ChannelId = -21
    foreach ($case in 'Preflight','WrongChat') {
        $errors = & pwsh -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -Probe $case -Folder $root.Name 2>&1
        $exitCode = $LASTEXITCODE
        $pending = (Get-ClipTelegramPending -Config $client -Role PC).Pending
        if (!$exitCode -or ($errors -join '') -match $client.Sample) { throw 'Unsafe delivery failure.' }
        if ($case -eq 'Preflight') {
            if ($pending.Count -or ($errors -join '') -notmatch 'did not start') {
                throw 'A local setup failure created an uncertain delivery.'
            }
            [TelegramDouble]::Code = 200
            [TelegramDouble]::Reply = '{"ok":true,"result":{"message_id":21,"chat":{"id":42}}}'
            $sent = & $module $liveQuestion $client $case
            if ($sent.MessageId -ne 21 -or $sent.Status -ne 'Sent') { throw 'Preflight retry failed.' }
        }
        elseif ($pending.Count -ne 1 -or $pending[0].Subject -ne 'WRONGCHAT') {
            throw 'The client trusted a response for another chat.'
        }
    }

    $startInfo = Get-ClipSshStartInfo $client
    if ($startInfo.UseShellExecute -or !$startInfo.CreateNoWindow -or
        ($startInfo.ArgumentList -join ' ') -cne ('-T -a -x -oBatchMode=yes -oStrictHostKeyChecking=yes ' +
            '-oClearAllForwardings=yes -oPermitLocalCommand=no sample-alias')) {
        throw 'The SSH client changed its fixed argument list.'
    }

    # Run the actual receiver behind a local process in place of SSH.
    $app = Join-Path $root 'App'
    $null = New-Item -ItemType Directory -Path (Join-Path $app 'Setup')
    Copy-Item -LiteralPath (Get-Item -LiteralPath $source).FullName -Destination (Join-Path $app 'Telegram') -Recurse
    $receiver = Join-Path $app 'Telegram/Receive-ClipTelegram.ps1'
    $stub = 'function Get-ClipConfiguration { param($ConfigPath) Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Json -AsHashtable }'
    Set-Content -LiteralPath (Join-Path $app 'Setup/Setup.psm1') -Value $stub
    $settings = Get-TestConfig $root.FullName
    $settings.Setup.Preset = 'Split'
    $settings.Setup.LocalTarget = 'Service'
    $settingsPath = Join-Path $root 'service.json'
    $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $settingsPath
    function Get-ClipSshStartInfo {
        param($Config)
        $startInfo.FileName = $Config.Setup.Tools.Ssh
        $startInfo.ArgumentList.Clear()
        foreach ($arg in '-NoLogo', '-NoProfile', '-NonInteractive', '-File', $receiver, '-ConfigPath', $settingsPath) {
            $startInfo.ArgumentList.Add($arg)
        }
        return $startInfo
    }
    $client.Setup.Tools.Ssh = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
    $service = Get-Module Telegram
    $route = & $service { param($cfg) (Get-TgContext $cfg PC ([DateTimeOffset]::UtcNow)).Route } $settings
    $request = @{ Version = 1; Route = $route; Operation = 'Prepare'; Data = @{ Kind = 'Folder'; Folder = 'Лига $(exit)' } }
    $reply = Invoke-ClipSshExchange $client $request
    if ($reply.Decision -cne 'Pending') { throw 'The receiver did not register the folder.' }
    $request.Operation = 'Sync'
    $request.Data = @{}
    $reply = Invoke-ClipSshExchange $client $request
    if ($reply.Status -cne 'Synced' -or $reply.Folders[0].Folder -cne 'Лига $(exit)') {
        throw 'The receiver did not preserve literal data.'
    }

    $raw = Initialize-TestRaw $settings binary
    $bytes = [byte[]]::new(1MB + 42)
    [Random]::new(9).NextBytes($bytes)
    $bytes[0] = 10
    [IO.File]::WriteAllBytes($raw.Candidates[0].SharePath, $bytes)
    $null = Send-ClipReview -Config $settings -Raw $raw -Candidate $raw.Candidates[0]
    Add-TestTap $settings (Get-TestMessage $settings Review) Post
    $null = Invoke-ClipTelegramService -Config $settings
    $request.Operation = 'Queue'
    $request.Data = @{ RawId = $raw.Id; Id = $raw.Candidates[0].Id }
    $client.Telegram.StockTimeoutSeconds = 0
    if (!(Invoke-ClipSshExchange $client $request).WantsFile) { throw 'The receiver refused the approved clip.' }
    $request.Operation = 'Stock'
    $request.Data.Content = $bytes
    $client.Telegram.StockTimeoutSeconds = 30
    $client.Telegram.RequestTimeoutSeconds = 0
    if (!(Invoke-ClipSshExchange $client $request).Stocked) { throw 'The receiver dropped binary input.' }
    $stock = Get-ChildItem -LiteralPath (Join-Path $settings.Telegram.ServiceWork 'Telegram/Sandbox/Service/Stock')
    if ((Get-FileHash -LiteralPath $stock.FullName).Hash -cne
        (Get-FileHash -LiteralPath $raw.Candidates[0].SharePath).Hash) { throw 'The receiver changed the bytes.' }

    $settings.Setup.Preset = 'PCOnly'
    $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $settingsPath
    $header = '{"Version":1,"Operation":"Sync","Route":"' + $route + '","Data":{}}'
    $invalid = $header | & pwsh -NoLogo -NoProfile -NonInteractive -File $receiver -ConfigPath $settingsPath 2>&1
    if (!$LASTEXITCODE -or ($invalid -join '') -notmatch 'Configuration') {
        throw 'A PC accepted a remote request.'
    }

    $lockPath = Join-Path $settings.Telegram.ServiceWork 'Telegram/Sandbox/Service/state.lock'
    $held = [IO.File]::Open($lockPath, 'Open', 'ReadWrite', 'None')
    $release = [TelegramDouble]::ReleaseLock($held)
    $snapshot = Sync-ClipTelegram -Config $settings
    $release.GetAwaiter().GetResult() | Out-Null
    if ($snapshot.Status -ne 'Synced') { throw 'A short overlap stopped the PC.' }
    'HTTP and receiver tests passed.'
}
finally {
    if ($root.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
        Remove-Item -LiteralPath $root.FullName -Recurse -Force
    }
}
