function ConvertFrom-ClipJsonElement {
    param([System.Text.Json.JsonElement] $Element)

    switch ($Element.ValueKind) {
        'Object' {
            $map = @{}
            foreach ($item in $Element.EnumerateObject()) {
                $map.Add($item.Name, (ConvertFrom-ClipJsonElement $item.Value))
            }
            return $map
        }
        'Array' {
            return ,@(foreach ($item in $Element.EnumerateArray()) {
                ConvertFrom-ClipJsonElement $item
            })
        }
        'Number' {
            $integer = 0L
            if ($Element.TryGetInt64([ref] $integer)) { return $integer }
            return $Element.GetDouble()
        }
        'String' { return $Element.GetString() }
        'True'   { return $true }
        'False'  { return $false }
        'Null'   { return $null }
    }
}

function ConvertFrom-ClipWireJson {
    param([string] $Json)

    # PowerShell 7.4 can interpret text as dates. Keep strings intact on both hosts.
    $ErrorActionPreference = 'Stop'
    $document = $null
    try {
        $document = [System.Text.Json.JsonDocument]::Parse($Json)
        if ($document.RootElement.ValueKind -ne 'Object') { throw 'Expected an object.' }
        ConvertFrom-ClipJsonElement $document.RootElement
    }
    catch {
        throw 'Could not read the JSON object.'
    }
    finally {
        if ($document) { $document.Dispose() }
    }
}

function Get-ClipBotHandler {
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    return $handler
}

function Read-ClipBotResponse {
    param([System.Collections.IDictionary] $Reply, [int] $Status, [string] $Method)

    if ($Reply['ok'] -isnot [bool]) { throw 'Missing request status.' }
    if ($Reply.ok) {
        $result = $Reply['result']
        if ($Status -lt 200 -or $Status -ge 300 -or $Reply.Contains('error_code')) {
            throw 'Conflicting request status.'
        }
        switch ($Method) {
            'getUpdates' {
                if ($result -isnot [array]) { throw 'Expected updates.' }
            }
            'answerCallbackQuery' {
                if ($result -isnot [bool] -or -not $result) { throw 'Missing acknowledgment.' }
            }
            default {
                if ($result -isnot [System.Collections.IDictionary] -or
                    $result['message_id'] -isnot [long] -or $result.message_id -lt 0 -or
                    ($Method -eq 'sendMessage' -and !$result.message_id)) {
                    throw 'Missing message receipt.'
                }
            }
        }
        return @{ ok = $true; result = $result }
    }

    $code = $Reply['error_code']
    if ($code -isnot [long] -or $code -lt 400 -or $code -ge 500 -or
        $code -ne $Status -or $Reply.Contains('result')) {
        throw 'Unclear rejection.'
    }
    $failure = @{ ok = $false; error_code = $code; description = 'Telegram rejected the request.' }
    $parameters = $Reply['parameters']
    if ($parameters -is [System.Collections.IDictionary] -and
        $parameters['retry_after'] -is [long] -and $parameters.retry_after -gt 0) {
        $failure.parameters = @{ retry_after = $parameters.retry_after }
    }
    if ($Method -eq 'sendVideo' -and $code -eq 400 -and $Reply['description'] -is [string]) {
        $reason = $Reply.description -replace '\ABad Request: ', ''
        if ($reason -in 'FILE_REFERENCE_EXPIRED', 'FILE_ID_INVALID', 'invalid file_id', 'wrong file identifier' -or
            $reason -match '\Awrong (?:remote )?file identifier(?:/HTTP URL)? specified(?:: [^\r\n]+)?\z') {
            $failure.InvalidFileId = $true
        }
    }
    return $failure
}

function Invoke-ClipBotApi {
    param(
        [System.Collections.IDictionary] $Config,
        [string] $Method,
        [System.Collections.IDictionary] $Body,
        [string] $UploadPath
    )

    $ErrorActionPreference = 'Stop'
    $secret = $client = $request = $response = $null
    try {
        if ($Config.Telegram.Mode -isnot [string] -or $Config.Telegram.Mode -ne 'Live' -or
            $Method -cnotin 'getUpdates', 'answerCallbackQuery', 'sendVideo', 'sendMessage') {
            throw 'Unexpected bot request.'
        }
        $client = [System.Net.Http.HttpClient]::new((Get-ClipBotHandler))
        $timeout = [TimeSpan]::FromSeconds($Config.Telegram.RequestTimeoutSeconds)
        if ($timeout -le [TimeSpan]::Zero) { throw 'Invalid request timeout.' }
        $client.Timeout = $timeout
        $secret = Get-ClipBotToken -Config $Config
        if ($secret -isnot [System.Security.SecureString]) { throw 'Expected a secure credential.' }
        $key = [System.Net.NetworkCredential]::new('', $secret).Password
        if ($key -cnotmatch '\A[A-Za-z0-9:_-]+\z') { throw 'Invalid bot credential.' }
        $request = [System.Net.Http.HttpRequestMessage]::new(
            [System.Net.Http.HttpMethod]::Post, "https://api.telegram.org/bot$key/$Method"
        )
        if ($UploadPath) {
            if ($Method -ne 'sendVideo' -or -not [System.IO.Path]::IsPathFullyQualified($UploadPath)) {
                throw 'Expected an absolute video path.'
            }
            $request.Content = [System.Net.Http.MultipartFormDataContent]::new()
            foreach ($pair in $Body.GetEnumerator()) {
                if ($pair.Key -eq 'video') { continue }
                $value = $pair.Value
                if ($value -isnot [string]) {
                    $value = ConvertTo-Json -InputObject $value -Depth 100 -Compress -WarningAction Stop
                }
                $request.Content.Add([System.Net.Http.StringContent]::new($value), $pair.Key)
            }
            $file = [System.Net.Http.StreamContent]::new([System.IO.File]::OpenRead($UploadPath))
            $request.Content.Add($file, 'video', 'clip.mp4')
            $file.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::new('video/mp4')
        }
        else {
            $json = ConvertTo-Json -InputObject $Body -Depth 100 -Compress -WarningAction Stop
            $request.Content = [System.Net.Http.StringContent]::new($json, [Text.Encoding]::UTF8, 'application/json')
        }

        # A network exception can contain the URL. Keep it out of the PowerShell error history.
        $send = $client.SendAsync($request)
        if ([System.Threading.Tasks.Task]::WaitAny(@($send), $timeout) -lt 0 -or !$send.IsCompletedSuccessfully) {
            throw 'No response.'
        }
        $response = $send.Result
        $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes)
        if ($response.IsSuccessStatusCode -and $text.Contains($key)) {
            throw 'Unexpected credential in response.'
        }
        $reply = ConvertFrom-ClipWireJson -Json $text
        Read-ClipBotResponse -Reply $reply -Status $response.StatusCode -Method $Method
    }
    catch {
        throw 'Could not determine the result of the Telegram request.'
    }
    finally {
        if ($response) { $response.Dispose() }
        if ($request) { $request.Dispose() }
        if ($client) { $client.Dispose() }
        if ($secret -is [System.Security.SecureString]) { $secret.Dispose() }
    }
}

function Get-ClipSshStartInfo {
    param([System.Collections.IDictionary] $Config)
    $target = $Config.Telegram.SshTarget
    if ($Config.Telegram.Mode -isnot [string] -or $Config.Telegram.Mode -ne 'Live' -or
        $target -isnot [string] -or $target -cnotmatch '\A(?!-)[A-Za-z0-9._-]+\z') {
        throw 'Invalid SSH target.'
    }
    $info = [System.Diagnostics.ProcessStartInfo]::new($Config.Setup.Tools.Ssh)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false, $true)
    foreach ($argument in '-T', '-a', '-x', '-oBatchMode=yes', '-oStrictHostKeyChecking=yes',
        '-oClearAllForwardings=yes', '-oPermitLocalCommand=no', $target) {
        $info.ArgumentList.Add($argument)
    }
    return $info
}

function Invoke-ClipSshExchange {
    param([System.Collections.IDictionary] $Config, [System.Collections.IDictionary] $Request)

    $ErrorActionPreference = 'Stop'
    $process = $deadline = $null
    try {
        $info = Get-ClipSshStartInfo $Config

        $json = ConvertTo-Json -InputObject $Request -Depth 100 -Compress -WarningAction Stop
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json + "`n")
        $timeout = [TimeSpan]::FromSeconds($Config.Telegram.RequestTimeoutSeconds)
        if ($timeout -le [TimeSpan]::Zero) { throw 'Invalid SSH timeout.' }
        $deadline = [System.Threading.CancellationTokenSource]::new($timeout)
        $process = [System.Diagnostics.Process]::Start($info)

        # Drain both pipes before the write. A full pipe can block the receiver.
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.BaseStream.CopyToAsync([System.IO.Stream]::Null)
        $pipe = $process.StandardInput.BaseStream
        $write = $pipe.WriteAsync($bytes, 0, $bytes.Length)
        [void] $write.WaitAsync($deadline.Token).GetAwaiter().GetResult()
        $pipe.Close()
        [void] $process.WaitForExitAsync($deadline.Token).GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw 'Receiver failed.' }
        [void] $errors.WaitAsync($deadline.Token).GetAwaiter().GetResult()
        $reply = $output.WaitAsync($deadline.Token).GetAwaiter().GetResult()
        ConvertFrom-ClipWireJson -Json $reply
    }
    catch {
        throw 'Could not complete the SSH exchange.'
    }
    finally {
        if ($deadline) { $deadline.Dispose() }
        if ($process) {
            if (-not $process.HasExited) { $process.Kill($true) }
            $process.Dispose()
        }
    }
}
