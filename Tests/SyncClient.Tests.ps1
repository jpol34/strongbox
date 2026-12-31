#Requires -Version 7.0
#Requires -Modules Pester

BeforeDiscovery {
    # The statuses are read from the protocol itself, so a changed row there fails here.
    $rows = foreach ($line in [IO.File]::ReadAllLines((Join-Path $PSScriptRoot '..' 'docs' 'SYNC-API.md'))) {
        if ($line -cmatch '^\| (\d{3}) \| `([a-z-]+)` \|') { @{ Status = [int]$Matches[1]; Word = $Matches[2] } }
    }
    if (@($rows).Count -lt 10) { throw 'docs/SYNC-API.md has no table of statuses.' }
    $statuses = @($rows | ForEach-Object { @{ Status = $_.Status; Word = $_.Word; Tries = $_.Status -in 500, 503 ? 3 : 1 } })
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'Error.ps1')
    . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'SyncClient.ps1')

    $tokenText = [Convert]::ToBase64String([byte[]](1..32))
    $token = [System.Net.NetworkCredential]::new('', $tokenText).SecurePassword

    # Serves one planned answer for each connection, in order, and records what it was sent.
    # After = close, hold (wait until the client goes), drip (one blank at a time) or flood (blanks without end).
    $serve = {
        param($State)
        while ($true) {
            try { $client = $State.Listener.AcceptTcpClient() } catch { return }
            $State.Connections++
            try {
                $stream = $client.GetStream()
                if ($State.Certificate) {
                    $stream = [System.Net.Security.SslStream]::new($stream)
                    $stream.AuthenticateAsServer($State.Certificate)
                }
                $bytes = [System.IO.MemoryStream]::new()
                $buffer = [byte[]]::new(65536)
                $head = $null
                do {
                    $count = $stream.Read($buffer, 0, $buffer.Length)
                    $bytes.Write($buffer, 0, $count)
                    $text = [System.Text.Encoding]::Latin1.GetString($bytes.ToArray())
                    $end = $text.IndexOf("`r`n`r`n")
                    if ($end -ge 0) {
                        $head = $text.Substring(0, $end)
                        $length = $head -match '(?im)^Content-Length: (\d+)' ? [int]$Matches[1] : 0
                    }
                } while ($count -and ($null -eq $head -or $bytes.Length -lt $end + 4 + $length))
                if ($null -eq $head) { continue }
                $lines = $head -split "`r`n"
                $headers = [ordered]@{}
                foreach ($line in $lines | Select-Object -Skip 1) { $name, $value = $line -split ': ', 2; $headers[$name] = $value }
                $body = [System.Text.Encoding]::UTF8.GetString($bytes.ToArray(), $end + 4, $length)
                $State.Requests.Add([pscustomobject]@{ Line = $lines[0]; Headers = $headers; Body = $body })

                $answer = $State.Answers.Count -gt 1 ? $State.Answers.Dequeue() : $State.Answers.Peek()
                $stream.Write($answer.Bytes)
                $blanks = [byte[]]::new($answer.After -eq 'flood' ? 65536 : 1)
                [Array]::Fill($blanks, [byte]32)
                switch ($answer.After) {
                    'hold' { $null = $stream.Read($buffer, 0, 1) }
                    'drip' { while ($true) { $stream.Write($blanks); Start-Sleep -Milliseconds 50 } }
                    'flood' { while ($true) { $stream.Write($blanks); $State.Flooded += $blanks.Length } }
                }
            } catch {
                $State.Broken++
            } finally {
                $client.Dispose()
            }
        }
    }

    function Start-Stub {
        param([object[]] $Answer = @(), $Certificate)
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $state = [hashtable]::Synchronized(@{
                Listener = $listener; Certificate = $Certificate; Connections = 0; Broken = 0; Flooded = [long]0
                Requests = [System.Collections.Generic.List[object]]::new(); Answers = [System.Collections.Generic.Queue[object]]::new($Answer)
            })
        $state.Url = "http://127.0.0.1:$($listener.LocalEndpoint.Port)"
        $state.Shell = [powershell]::Create().AddScript($serve.ToString()).AddArgument($state)
        $state.Run = $state.Shell.BeginInvoke()
        $script:stubs.Add($state)
        $state
    }

    function New-Raw {
        param([byte[]] $Bytes, [string] $After = 'close')
        @{ Bytes = $Bytes; After = $After }
    }

    function New-Answer {
        param([int] $Status = 200, $Body = '{}', [string] $Type = 'application/json', [string[]] $Header = @(), [string] $After = 'close', $Length)
        $content = $Body -is [byte[]] ? $Body : [System.Text.Encoding]::UTF8.GetBytes($Body)
        $lines = @("HTTP/1.1 $Status Word", 'Connection: close') + $Header
        if ($Type) { $lines += "Content-Type: $Type" }
        if ($Length -ne 'none') { $lines += "Content-Length: $($null -eq $Length ? $content.Length : $Length)" }
        $all = [System.IO.MemoryStream]::new()
        $all.Write([System.Text.Encoding]::UTF8.GetBytes(($lines -join "`r`n") + "`r`n`r`n"))
        $all.Write($content)
        New-Raw -Bytes $all.ToArray() -After $After
    }

    function New-Refusal([int] $Status, [string] $Word) { New-Answer -Status $Status -Body "{`"error`":`"$Word`"}" }

    function Send($Stub, [string] $Method = 'GET', [string] $Path = '/v2/status') {
        Invoke-StrongboxSyncRequest -Method $Method -Path $Path -ServerUrl $Stub.Url -Token $token
    }

    function Read-Pages($Stub, [string] $Field = 'items') {
        Read-StrongboxSyncPages -Path '/v2/items' -Field $Field -ServerUrl $Stub.Url -Token $token
    }

    # The ID and text of the error, and everything a person could read of what PowerShell kept.
    function Get-Failure([scriptblock] $Do) {
        $global:Error.Clear()
        $VerbosePreference = $DebugPreference = $InformationPreference = 'Continue'
        $thrown = $null
        $streams = try { & $Do *>&1 } catch { $thrown = $_ }
        $kept = foreach ($record in @($global:Error)) {
            $record | Format-List * -Force | Out-String -Width 4096
            for ($e = $record.Exception ?? $record; $e; $e = $e.InnerException) { "$e"; $e.Data.Values }
            "$($record.TargetObject)"
        }
        $global:Error.Clear()
        if (-not $thrown) { throw "Nothing was thrown. Returned: $($streams | ConvertTo-Json -Depth 5 -Compress)" }
        [pscustomobject]@{
            Id = ($thrown.FullyQualifiedErrorId -split ',')[0]; Message = $thrown.Exception.Message
            All = (@($streams | Out-String) + $kept) -join "`n"
        }
    }

    function Assert-NoAnswer($Stub, [int] $Tries = 1, [string] $Like = '*') {
        $failure = Get-Failure { Send $Stub }
        $failure.Id | Should -BeExactly 'StrongboxNoAnswer' -Because $failure.All
        $failure.Message | Should -BeLike $Like
        $failure.All.Contains($tokenText) | Should -BeFalse
        $Stub.Requests.Count | Should -Be $Tries
    }
}

Describe 'The connection to the sync server' {
    BeforeEach {
        $script:stubs = [System.Collections.Generic.List[object]]::new()
        $script:StrongboxSyncSeconds = 10
        Mock Start-Sleep { $script:pauses.Add($Seconds) }
        $script:pauses = [System.Collections.Generic.List[double]]::new()
    }

    AfterEach {
        foreach ($stub in $script:stubs) {
            $stub.Listener.Stop()
            $null = $stub.Run.AsyncWaitHandle.WaitOne(5000)
            $stub.Shell.Dispose()
        }
    }

    Context 'A request' {
        It 'has a time limit of 20 seconds' {
            . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'SyncClient.ps1')
            $StrongboxSyncSeconds | Should -Be 20
        }

        It 'sends the method, the path, the token and the body as JSON, and nothing else' {
            $stub = Start-Stub (New-Answer -Body '{"revision":1}')
            $text = "x$([char]0xe9)`"\"
            $answer = Invoke-StrongboxSyncRequest -Method PUT -Path '/v2/items/ab?x=1' -ServerUrl $stub.Url -Token $token -Body @{ envelope = @{ nonce = $text }; list = @(1) }
            $answer.Status | Should -Be 200
            $answer.Body.revision | Should -Be 1
            $sent = $stub.Requests[0]
            $sent.Line | Should -BeExactly 'PUT /v2/items/ab?x=1 HTTP/1.1'
            $sent.Headers.Keys | Sort-Object | Should -Be 'Authorization', 'Content-Length', 'Content-Type', 'Host'
            $sent.Headers.Authorization | Should -BeExactly "Bearer $tokenText"
            $sent.Headers.'Content-Type' | Should -BeExactly 'application/json'
            $body = $sent.Body | ConvertFrom-Json
            $body.envelope.nonce | Should -BeExactly $text
            , $body.list | Should -BeOfType [array]
        }

        It 'sends every level of a body' {
            $stub = Start-Stub (New-Answer)
            $null = Invoke-StrongboxSyncRequest -Method PUT -Path '/v2/items/ab' -ServerUrl $stub.Url -Token $token -Body @{ alsoKeep = @(@{ nonce = @{ a = @(@{ b = 1 }) } }) }
            $stub.Requests[0].Body | Should -BeExactly '{"alsoKeep":[{"nonce":{"a":[{"b":1}]}}]}'
        }

        It 'sends no token and no body when it was given none' {
            $stub = Start-Stub (New-Answer)
            $null = Invoke-StrongboxSyncRequest -Method GET -Path '/v2/health' -ServerUrl "$($stub.Url)/"
            $stub.Requests[0].Headers.Keys | Sort-Object | Should -Be 'Content-Length', 'Host'
            $stub.Requests[0].Headers.'Content-Length' | Should -Be 0
            $stub.Requests[0].Body | Should -BeExactly ''
        }

        It 'gives back large numbers, texts like a time, lists and nulls unchanged' {
            $stub = Start-Stub (New-Answer -Type 'application/json; charset="UTF-8"' -Body '{"revision":9223372036854775806,"lastRotated":"2030-01-05T09:30:00Z","none":[],"one":[7],"nested":[[1],[]],"nothing":null,"yes":true,"":1,"name":"\u00e9"}')
            $body = (Send $stub).Body
            $body.revision | Should -BeOfType [long]
            $body.revision | Should -Be 9223372036854775806
            $body.lastRotated | Should -BeOfType [string]
            $body.lastRotated | Should -BeExactly '2030-01-05T09:30:00Z'
            , $body.none | Should -BeOfType [array]
            $body.none.Count | Should -Be 0
            , $body.one | Should -BeOfType [array]
            $body.nested.Count | Should -Be 2
            $body.nested[0][0] | Should -Be 1
            $body.PSObject.Properties.Name | Should -Contain 'nothing'
            $body.nothing | Should -BeNullOrEmpty
            $body.yes | Should -BeTrue
            $body.name | Should -BeExactly ([string][char]0xe9)
        }

        It 'hands on <Status> <Word> after <Tries> tries' -ForEach $statuses {
            $stub = Start-Stub (New-Refusal $Status $Word)
            $answer = Send $stub
            $answer.Status | Should -Be $Status
            $answer.Body.error | Should -BeExactly $Word
            $stub.Requests.Count | Should -Be $Tries
            $script:pauses.Count | Should -Be ($Tries - 1)
            if ($Tries -eq 3) { $script:pauses[1] | Should -BeGreaterThan $script:pauses[0] }
        }

        It 'hands on what a 409 holds besides its word' {
            $stub = Start-Stub (New-Answer -Status 409 -Body '{"error":"conflict","stored":{"revision":4}}')
            (Send $stub).Body.stored.revision | Should -Be 4
        }

        It 'gives the good answer that follows a 5xx, and sends the same again' {
            $stub = Start-Stub (New-Refusal 503 'busy'), (New-Answer -Status 502 -Body '<html>' -Type 'text/html'), (New-Answer -Body '{"ok":true}')
            $answer = Invoke-StrongboxSyncRequest -Method POST -Path '/v2/invites' -ServerUrl $stub.Url -Token $token -Body @{ inviteId = 'ab' }
            $answer.Status | Should -Be 200
            $stub.Requests.Count | Should -Be 3
            $stub.Requests.Body | Should -Be (@('{"inviteId":"ab"}') * 3)
            $stub.Requests.Headers.Authorization | Should -Be (@("Bearer $tokenText") * 3)
        }
    }

    Context 'No answer' {
        It 'when nothing listens' {
            $stub = Start-Stub
            $stub.Listener.Stop()
            Assert-NoAnswer $stub -Tries 0
        }

        It 'when the server says nothing' {
            $script:StrongboxSyncSeconds = 3
            Assert-NoAnswer (Start-Stub (New-Raw -Bytes @() -After hold)) -Like '*within 3 seconds*'
        }

        It 'when the head drips' {
            $script:StrongboxSyncSeconds = 3
            Assert-NoAnswer (Start-Stub (New-Raw -Bytes ([Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nX: ")) -After drip)) -Like '*within 3 seconds*'
        }

        It 'when the body drips' {
            $script:StrongboxSyncSeconds = 3
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            Assert-NoAnswer (Start-Stub (New-Answer -Length 100000 -After drip)) -Like '*within 3 seconds*'
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 12
        }

        It 'when the body has no end, and reads no more than the bound' {
            $stub = Start-Stub (New-Answer -Length none -After flood)
            Assert-NoAnswer $stub -Like '*larger than 4 MB*'
            $stub.Flooded | Should -BeLessThan 40MB
        }

        It 'when the body is one byte above 4 MB, and not when it is just as long' {
            $whole = '{}' + ' ' * (4MB - 2)
            (Send (Start-Stub (New-Answer -Body $whole))).Status | Should -Be 200
            Assert-NoAnswer (Start-Stub (New-Answer -Body "$whole ")) -Like '*larger than 4 MB*'
            Assert-NoAnswer (Start-Stub (New-Answer -Body "$whole " -Length none)) -Like '*larger than 4 MB*'
        }

        It 'when the connection breaks: <Case>' -ForEach @(
            @{ Case = 'before a word'; Text = '' }
            @{ Case = 'in the head'; Text = "HTTP/1.1 200 OK`r`nContent-Ty" }
            @{ Case = 'in a body with a length'; Text = "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nContent-Length: 50`r`n`r`n{}" }
            @{ Case = 'in a chunk'; Text = "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nTransfer-Encoding: chunked`r`n`r`n9`r`n{}" }
            @{ Case = 'before the last chunk'; Text = "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nTransfer-Encoding: chunked`r`n`r`n2`r`n{}`r`n" }
            @{ Case = 'in a body without a length'; Text = "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`n`r`n{`"items`":[" }
            @{ Case = 'and what came is no HTTP'; Text = "SSH-2.0-made-up`r`n`r`n" }
        ) {
            Assert-NoAnswer (Start-Stub (New-Raw -Bytes ([Text.Encoding]::ASCII.GetBytes($Text))))
        }

        It 'when a 200 has <Case>' -ForEach @(
            @{ Case = 'another type'; Type = 'text/html'; Body = '{}' }
            @{ Case = 'no type'; Type = ''; Body = '{}' }
            @{ Case = 'another charset'; Type = 'application/json; charset=iso-8859-1'; Body = '{}' }
            @{ Case = 'bytes that are no UTF-8'; Type = 'application/json'; Body = [byte[]](0x7b, 0x22, 0x61, 0x22, 0x3a, 0x22, 0xff, 0x22, 0x7d) }
            @{ Case = 'half a character'; Type = 'application/json'; Body = '{"a":"\ud800"}' }
            @{ Case = 'an empty body'; Type = 'application/json'; Body = '' }
            @{ Case = 'a list'; Type = 'application/json'; Body = '[{}]' }
            @{ Case = 'null'; Type = 'application/json'; Body = 'null' }
            @{ Case = 'a text'; Type = 'application/json'; Body = '"a"' }
            @{ Case = 'two objects'; Type = 'application/json'; Body = '{}{}' }
            @{ Case = 'a field twice'; Type = 'application/json'; Body = '{"next":"a","next":null}' }
            @{ Case = 'a field in two spellings'; Type = 'application/json'; Body = '{"next":"a","Next":null}' }
            @{ Case = 'very deep lists'; Type = 'application/json'; Body = '{"a":' + '[' * 5000 + ']' * 5000 + '}' }
        ) {
            Assert-NoAnswer (Start-Stub (New-Answer -Type $Type -Body $Body))
        }

        It 'when the status is <Status>' -ForEach @(201, 204, 206, 300, 304, 402, 407, 418, 600 | ForEach-Object { @{ Status = $_ } }) {
            Assert-NoAnswer (Start-Stub (New-Answer -Status $Status -Body '{"error":"not-found"}'))
        }

        It 'when an error is not in the words of the protocol: <Status> <Body>' -ForEach @(
            @{ Status = 401; Body = '<html>sign in</html>'; Tries = 1 }
            @{ Status = 404; Body = '{}'; Tries = 1 }
            @{ Status = 404; Body = '{"error":404}'; Tries = 1 }
            @{ Status = 404; Body = '{"error":["not-found"]}'; Tries = 1 }
            @{ Status = 403; Body = '{"error":"Stopped"}'; Tries = 1 }
            @{ Status = 409; Body = '{"error":"busy"}'; Tries = 1 }
            @{ Status = 507; Body = 'full'; Tries = 1 }
            @{ Status = 500; Body = 'oh'; Tries = 3 }
            @{ Status = 502; Body = '{"error":"server-error"}'; Tries = 3 }
        ) {
            Assert-NoAnswer (Start-Stub (New-Answer -Status $Status -Body $Body)) -Tries $Tries -Like "*$Status*"
        }

        It 'when a large answer takes longer to read as JSON than the time limit' {
            $script:StrongboxSyncSeconds = 2
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            Assert-NoAnswer (Start-Stub (New-Answer -Body ('{"a":[' + '0,' * 2000000 + '0]}'))) -Like '*within 2 seconds*'
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
        }
    }

    Context 'The token' {
        It 'goes to no other address after a <Status>' -ForEach @(301, 302, 303, 307, 308 | ForEach-Object { @{ Status = $_ } }) {
            $other = Start-Stub (New-Answer)
            $stub = Start-Stub (New-Answer -Status $Status -Header "Location: $($other.Url)/v2/status")
            Assert-NoAnswer $stub -Like '*redirect*'
            $other.Connections | Should -Be 0
        }

        It 'does not go to the proxy of this machine' {
            $proxy = Start-Stub (New-Answer)
            $stub = Start-Stub (New-Answer)
            $saved = [System.Net.Http.HttpClient]::DefaultProxy
            try {
                [System.Net.Http.HttpClient]::DefaultProxy = [System.Net.WebProxy]::new($proxy.Url)
                (Send $stub).Status | Should -Be 200
            } finally {
                [System.Net.Http.HttpClient]::DefaultProxy = $saved
            }
            $proxy.Connections | Should -Be 0
            $stub.Requests.Count | Should -Be 1
        }

        It 'is not followed by a login of this machine, and no cookie is kept' {
            $refusal = New-Answer -Status 401 -Body '{"error":"unauthorized"}' -Header 'WWW-Authenticate: Negotiate', 'WWW-Authenticate: Basic realm="x"', 'Set-Cookie: a=b; Path=/'
            $stub = Start-Stub $refusal
            (Send $stub).Status | Should -Be 401
            $stub.Requests.Count | Should -Be 1
            $null = Send $stub
            $stub.Requests[1].Headers.Keys | Should -Not -Contain 'Cookie'
            $stub.Requests[1].Headers.Authorization | Should -BeExactly "Bearer $tokenText"
        }

        It 'does not go to a server whose certificate nobody vouches for' {
            $key = [System.Security.Cryptography.RSA]::Create(2048)
            $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=127.0.0.1', $key, 'SHA256', [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $made = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
            $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($made.Export('Pfx'))
            $stub = Start-Stub (New-Answer) -Certificate $certificate
            $stub.Url = $stub.Url.Replace('http:', 'https:')
            Assert-NoAnswer $stub -Tries 0
            $stub.Connections | Should -Be 1
            $certificate.Dispose()
        }

        It 'stands in no text when the server sends it back: <Case>' -ForEach @(
            @{ Case = 'as the first line'; Text = 'TOKEN' }
            @{ Case = 'as the status'; Text = "HTTP/1.1 TOKEN`r`n`r`n" }
            @{ Case = 'as a header'; Text = "HTTP/1.1 200 OK`r`nTOKEN`r`n`r`n" }
            @{ Case = 'as the type'; Text = "HTTP/1.1 200 OK`r`nContent-Type: TOKEN`r`nContent-Length: 2`r`n`r`n{}" }
            @{ Case = 'as a length'; Text = "HTTP/1.1 200 OK`r`nContent-Length: TOKEN`r`n`r`n{}" }
            @{ Case = 'as the body'; Text = "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`n`r`ntTOKEN" }
            @{ Case = 'as a field, twice'; Text = "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`n`r`n{`"TOKEN`":1,`"TOKEN`":2}" }
            @{ Case = 'as an error'; Text = "HTTP/1.1 404 No`r`nContent-Type: application/json`r`n`r`n{`"error`":`"TOKEN`"}" }
            @{ Case = 'as the way of a redirect'; Text = "HTTP/1.1 302 No`r`nLocation: http://127.0.0.1:1/TOKEN`r`n`r`n" }
        ) {
            Assert-NoAnswer (Start-Stub (New-Raw -Bytes ([Text.Encoding]::ASCII.GetBytes($Text.Replace('TOKEN', $tokenText)))))
        }

        It 'is refused without being shown when it is <Case>' -ForEach @(
            @{ Case = 'plain text'; Make = { $tokenText } }
            @{ Case = 'a text with a line end'; Make = { [System.Net.NetworkCredential]::new('', "$tokenText`r`nX: y").SecurePassword } }
            @{ Case = 'empty'; Make = { [securestring]::new() } }
        ) {
            $stub = Start-Stub (New-Answer)
            $given = & $Make
            $failure = Get-Failure { Invoke-StrongboxSyncRequest -Method GET -Path '/v2/list' -ServerUrl $stub.Url -Token $given }
            $failure.Id | Should -BeExactly 'StrongboxTokenUnusable'
            $failure.All.Contains($tokenText) | Should -BeFalse
            $stub.Connections | Should -Be 0
        }
    }

    Context 'An address' {
        BeforeEach { Mock Receive-StrongboxSyncAnswer { [pscustomobject]@{ Status = 200; Body = [pscustomobject]@{}; Why = $null } } }

        It 'is refused before anything is sent: <_>' -ForEach @(
            'http://127.0.0.1.example', 'http://localhost', 'http://localhost:8080', 'http://sync.example', 'http://127.0.0.2', 'http://127.1'
            'http://2130706433', 'http://[::1]', 'http://127.0.0.1@sync.example', 'http://127.0.0.1:80@sync.example', 'http://127.0.0.1:99999'
            'http://127.0.0.1\@sync.example', 'http://127.0.0.1#.example', "http://127.0.0.1`n", 'ftp://sync.example', 'file:///c:/x', 'sync.example'
            'https://', 'https://user:pass@sync.example', 'https://sync.example/other', 'https://sync.example?x=1', 'https://sync.example#x'
            'https:\\sync.example', ' https://sync.example', '//sync.example', '', ' '
        ) {
            $failure = Get-Failure { Invoke-StrongboxSyncRequest -Method GET -Path '/v2/list' -ServerUrl $_ -Token $token }
            $failure.Id | Should -BeExactly 'StrongboxAddressRefused'
            Should -Invoke Receive-StrongboxSyncAnswer -Times 0 -Exactly
        }

        It 'is taken: <Url>' -ForEach @(
            @{ Url = 'https://sync.example'; Full = 'https://sync.example/v2/list' }
            @{ Url = 'https://Sync.Example:8443/'; Full = 'https://sync.example:8443/v2/list' }
            @{ Url = 'http://127.0.0.1:8080'; Full = 'http://127.0.0.1:8080/v2/list' }
        ) {
            $null = Invoke-StrongboxSyncRequest -Method GET -Path '/v2/list' -ServerUrl $Url -Token $token
            Should -Invoke Receive-StrongboxSyncAnswer -Times 1 -Exactly -ParameterFilter { $Uri.AbsoluteUri -ceq $Full }
        }

        It 'is refused for the path <_>' -ForEach '', 'v2/list', '.example/v2/list', '@sync.example/v2/list', '/list', '/v2/../x', '/v2/list#x', '/v2\list', "/v2/list`n", '/v2/a b' {
            $failure = Get-Failure { Invoke-StrongboxSyncRequest -Method GET -Path $_ -ServerUrl 'https://sync.example' -Token $token }
            $failure.Id | Should -BeExactly 'StrongboxAddressRefused'
            Should -Invoke Receive-StrongboxSyncAnswer -Times 0 -Exactly
        }
    }

    Context 'Pages' {
        It 'give every entry once, in order, by the way the server names' {
            $odd = 'a/+ =&#%25é'
            $stub = Start-Stub (New-Answer -Body "{`"items`":[{`"n`":1},{`"n`":2}],`"next`":`"$odd`"}"), (New-Answer -Body '{"items":[{"n":3}],"next":"c"}'), (New-Answer -Body '{"items":[{"n":4}],"next":null}')
            $answer = Read-Pages $stub
            $answer.Status | Should -Be 200
            $answer.Entries.n | Should -Be 1, 2, 3, 4
            $stub.Requests.Line | Should -Be 'GET /v2/items HTTP/1.1', "GET /v2/items?after=$([uri]::EscapeDataString($odd)) HTTP/1.1", 'GET /v2/items?after=c HTTP/1.1'
            $stub.Requests.Headers.Authorization | Should -Be (@("Bearer $tokenText") * 3)
        }

        It 'give an empty list, not null, when there is nothing' {
            $answer = Read-Pages (Start-Stub (New-Answer -Body '{"conflicts":[],"next":null}')) conflicts
            $answer.Status | Should -Be 200
            , $answer.Entries | Should -BeOfType [array]
            $answer.Entries.Count | Should -Be 0
        }

        It 'tell apart two next pages that differ only in case' {
            $stub = Start-Stub (New-Answer -Body '{"items":[{"n":1}],"next":"b"}'), (New-Answer -Body '{"items":[{"n":2}],"next":"B"}'), (New-Answer -Body '{"items":[{"n":3}],"next":null}')
            (Read-Pages $stub).Entries.n | Should -Be 1, 2, 3
        }

        It 'break off before a page when the caller says so' {
            $pages = foreach ($n in 1..4) { New-Answer -Body "{`"items`":[{}],`"next`":`"p$n`"}" }
            $stub = Start-Stub $pages
            $asked = [System.Collections.Generic.List[int]]::new()
            $before = {
                $asked.Add($stub.Requests.Count)
                if ($asked.Count -eq 3) { throw 'somebody waits' }
            }
            { Read-StrongboxSyncPages -Path '/v2/items' -Field items -ServerUrl $stub.Url -Token $token -Before $before } | Should -Throw 'somebody waits'
            $asked | Should -Be 0, 1, 2
            $stub.Requests.Count | Should -Be 2
        }

        It 'give one answer whatever the block before a page writes' {
            $stub = Start-Stub (New-Answer -Body '{"items":[{"n":1}],"next":"b"}'), (New-Answer -Body '{"items":[{"n":2}],"next":null}')
            $answer = @(Read-StrongboxSyncPages -Path '/v2/items' -Field items -ServerUrl $stub.Url -Token $token -Before { 'noise' })
            $answer.Count | Should -Be 1
            $answer[0].Status | Should -Be 200
            $answer[0].Entries.n | Should -Be 1, 2
        }

        It 'give the status and no entry when a later page has another one' {
            $answer = Read-Pages (Start-Stub (New-Answer -Body '{"items":[{}],"next":"b"}'), (New-Refusal 401 'unauthorized'))
            $answer.Status | Should -Be 401
            $null -eq $answer.Entries | Should -BeTrue
        }

        It 'throw and give no part when <Case>' -ForEach @(
            @{ Case = 'the second breaks off'; Second = '{"items":[{}],'; Tries = 2 }
            @{ Case = 'one has a next and no entry'; Second = '{"items":[],"next":"c"}'; Tries = 2 }
            @{ Case = 'a next comes twice'; Second = '{"items":[{}],"next":"b"}'; Tries = 2 }
            @{ Case = 'next is missing'; Second = '{"items":[{}]}'; Tries = 2 }
            @{ Case = 'next has another spelling'; Second = '{"items":[{}],"Next":null}'; Tries = 2 }
            @{ Case = 'next is empty'; Second = '{"items":[{}],"next":""}'; Tries = 2 }
            @{ Case = 'next is a number'; Second = '{"items":[{}],"next":5}'; Tries = 2 }
            @{ Case = 'next is false'; Second = '{"items":[{}],"next":false}'; Tries = 2 }
            @{ Case = 'next is an empty list'; Second = '{"items":[{}],"next":[]}'; Tries = 2 }
            @{ Case = 'the entries are missing'; Second = '{"next":null}'; Tries = 2 }
            @{ Case = 'the entries are null'; Second = '{"items":null,"next":null}'; Tries = 2 }
            @{ Case = 'the entries are one object'; Second = '{"items":{},"next":null}'; Tries = 2 }
            @{ Case = 'the entries have another spelling'; Second = '{"Items":[{}],"next":null}'; Tries = 2 }
            @{ Case = 'an entry is a text'; Second = '{"items":[{},"a"],"next":null}'; Tries = 2 }
            @{ Case = 'an entry is null'; Second = '{"items":[null],"next":null}'; Tries = 2 }
        ) {
            $stub = Start-Stub (New-Answer -Body '{"items":[{"n":1}],"next":"b"}'), (New-Answer -Body $Second)
            $failure = Get-Failure { Read-Pages $stub }
            $failure.Id | Should -BeExactly 'StrongboxNoAnswer'
            $failure.All.Contains($tokenText) | Should -BeFalse
            $stub.Requests.Count | Should -Be $Tries
        }

        It 'count as no answer when a next fits in no address' {
            $stub = Start-Stub (New-Answer -Body '{"items":[{}],"next":"b"}')
            $first = [uri]"$($stub.Url)/v2/items"
            Mock Get-StrongboxSyncUri { $Path -like '*after=*' ? $null : $first }
            (Get-Failure { Read-Pages $stub }).Id | Should -BeExactly 'StrongboxNoAnswer'
            $stub.Requests.Count | Should -Be 1
        }

        It 'refuse a wrong address by its own name' {
            (Get-Failure { Read-StrongboxSyncPages -Path '/v2/items' -Field items -ServerUrl 'http://localhost' -Token $token }).Id | Should -BeExactly 'StrongboxAddressRefused'
        }
    }
}
