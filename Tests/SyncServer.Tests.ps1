#Requires -Version 7.0
#Requires -Modules Pester

# The server of sync protocol 2 over HTTP, by docs/SYNC-API.md: its sign-in, its statuses and the item routes.
# The tests write into its database with the functions of the storage, as another process would.

BeforeDiscovery {
    $itemRoutes = @(
        @{ Name = 'GET /v2/items'; Method = 'GET'; Path = '/v2/items' }
        @{ Name = 'PUT /v2/items/:itemId'; Method = 'PUT'; Path = "/v2/items/$('0' * 63)1" }
        @{ Name = 'GET /v2/items/:itemId/history'; Method = 'GET'; Path = "/v2/items/$('0' * 63)1/history" }
        @{ Name = 'POST /v2/items/:itemId/kept'; Method = 'POST'; Path = "/v2/items/$('0' * 63)1/kept" }
    )
    $storeRoutes = $itemRoutes | Where-Object Method -NE 'GET'
    # What a field of an envelope can hold that is not its form. A JSON text for each.
    $wrong = [ordered]@{
        itemId     = 'null', '1', 'true', '[]', '{}', '""', """$('0' * 63)2""", """$('A' * 64)""", """$('0' * 62)\u00001"""
        revision   = 'null', '"1"', '1.0', '1e0', 'true', '[1]', '{}', '-1', '9223372036854775808', ('1' + '0' * 400)
        keyEpoch   = 'null', '"1"', '1.5', 'false', '[]', '{}', '0', '-1', '9223372036854775808'
        keyHash    = 'null', '1', '[]', '{}', '""', """$('a' * 63)""", """$('A' * 64)""", """$('a' * 63)\n"""
        nonce      = 'null', '1', '[]', '{}', '""', '"QEFCQ0RFRkdISUo="', '"QEFCQ0RFRkdISUpLTA=="', '"QEFC Q0RFRkdISUpL"', '"2030-01-05T09:30:00Z"'
        tag        = 'null', '1', '[]', '{}', '""', '"FSRyNKGRN7tX71lCYDXm"', '"FSRyNKGRN7tX71lCYDXmCB=="', '"FSRyNKGRN7tX71lCYDXmCA"'
        ciphertext = 'null', '1', '[]', '{}', '""', '"###"', '"AAA"', '"AAAA\u0000"', '"\ud800"'
        signature  = 'null', '1', '[]', '{}', '""', '"c2lnbmF0dXJl"'
        deviceId   = '1', '[]', '{}', '""', """$('A' * 32)""", '"\ud800"'
    }
    $wrongFields = foreach ($field in $wrong.Keys) { foreach ($json in $wrong[$field]) { @{ Field = $field; Json = $json; Shown = $json.Substring(0, [Math]::Min(40, $json.Length)) } } }
}

BeforeAll {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $startScript = Join-Path $repoRoot 'server' 'Start-StrongboxSyncServer.ps1'
    $fixture = Join-Path $PSScriptRoot 'fixtures' 'SyncStore.ps1'
    . $fixture
    Get-Module StrongboxSync | Remove-Module -Force
    Import-Module (Join-Path $repoRoot 'server' 'StrongboxSync.psm1') -Force -DisableNameChecking

    $adminToken = 'made-up-admin-token-' + 'k' * 24
    $http = [System.Net.Http.HttpClient]::new([System.Net.Http.SocketsHttpHandler]@{ UseProxy = $false; AllowAutoRedirect = $false })
    $http.Timeout = [timespan]::FromSeconds(100)
    $servers = [System.Collections.Generic.List[object]]::new()
    # Before .NET 11, reading the output of a server that is silent holds a pool thread on Windows. With as many of
    # them as the machine has processors, a request of HttpClient leaves only seconds after it was started.
    [System.Threading.ThreadPool]::SetMinThreads(64, 64) | Out-Null

    # Without DateKind (PowerShell 7.5) a time comes back as a date and not as text.
    $asWritten = (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind') ? @{ DateKind = 'String' } : @{}

    function Get-FreePort {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $listener.LocalEndpoint.Port
        $listener.Stop()
    }
    function Start-Server([hashtable] $More = @{}, [string] $Token = $adminToken, [int] $Port = (Get-FreePort)) {
        # The wrapper script gives a Windows server the SQLite of the fixture.
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $folder | Out-Null
        $clockFile = Join-Path $folder 'clock'
        Set-Content -LiteralPath $clockFile -Value '2030-01-05T09:30:01Z'
        $given = @{ Port = $Port; DataFolder = Join-Path $folder 'data'; ClockFile = $clockFile } + $More
        $values = Join-Path $folder 'values.json'
        ConvertTo-Json $given | Set-Content -LiteralPath $values
        $wrapper = Join-Path $folder 'start.ps1'
        @(
            ". '$($fixture.Replace("'", "''"))'"
            "`$given = ConvertFrom-Json (Get-Content -Raw -LiteralPath '$($values.Replace("'", "''"))') -AsHashtable"
            "& '$($startScript.Replace("'", "''"))' @given"
        ) | Set-Content -LiteralPath $wrapper
        $start = [System.Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
        foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $wrapper) { $start.ArgumentList.Add($argument) }
        $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($start)
        $process.StandardInput.WriteLine($Token)
        $process.StandardInput.Close()
        $server = [pscustomobject]@{
            Process = $process; Port = $Port; Folder = $folder; Db = Join-Path $given.DataFolder 'strongbox-sync-2.db'; Log = Join-Path $given.DataFolder 'sync-server.log'
            ClockFile = $clockFile; Out = ''; Rest = $null; Error = $process.StandardError.ReadToEndAsync()
        }
        $servers.Add($server)
        $server
    }
    function Wait-Server($Server) {
        while ($null -ne ($line = $Server.Process.StandardOutput.ReadLine())) {
            $Server.Out += "$line`n"
            if ($line -like '*answers on*') { $Server.Rest = $Server.Process.StandardOutput.ReadToEndAsync(); return $Server }
        }
        throw "The server did not start: $($Server.Out) $($Server.Error.Result)"
    }
    function Stop-Server($Server) {
        if (-not $Server.Process.HasExited) { $Server.Process.Kill() }
        $Server.Process.WaitForExit()
    }

    function New-Token([int] $Device) { [Convert]::ToBase64String([byte[]](@($Device) * 32)) }
    function New-TokenHash([int] $Device) {
        [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes((New-Token $Device)))).ToLowerInvariant()
    }
    function New-ServerList([long] $Version, [int[]] $Device) {
        $list = New-List $Version $Device
        $list.Members = @(foreach ($one in $Device) { [pscustomobject]@{ deviceId = New-Id $one; tokenHash = New-TokenHash $one } })
        $list
    }
    function Set-Clock($Server, [string] $Time) { [System.IO.File]::WriteAllText($Server.ClockFile, $Time) }
    function Reset-Server($Server, [int[]] $Member = @(1, 2, 3)) {
        # An empty database whose list has these devices.
        Set-Clock $Server '2030-01-05T09:30:01Z'
        foreach ($table in 'items', 'history', 'conflicts', 'room', 'list', 'members', 'stops', 'invites', 'joins', 'health', 'failures') {
            Invoke-SqliteQuery -DataSource $Server.Db -Query "DELETE FROM $table"
        }
        if ($Member) {
            $list = New-ServerList 1 $Member
            Save-StrongboxSyncFirstList -DbPath $Server.Db @list | Out-Null
        }
    }

    function Send([string] $Method, [string] $Path, [int] $Device = 1, $Body, [hashtable] $Headers = @{}, [string] $Token, $To = $server, [switch] $NoToken) {
        Wait-Answer (Start-Send @PSBoundParameters)
    }
    function Start-Send([string] $Method, [string] $Path, [int] $Device = 1, $Body, [hashtable] $Headers = @{}, [string] $Token, $To = $server, [switch] $NoToken) {
        # A text or bytes go as they are, everything else as JSON.
        $request = [System.Net.Http.HttpRequestMessage]::new($Method, "http://127.0.0.1:$($To.Port)$Path")
        if ($null -ne $Body) {
            if ($Body -isnot [string] -and $Body -isnot [byte[]]) { $Body = ConvertTo-Json -InputObject $Body -Depth 9 -Compress }
            if ($Body -is [string]) { $Body = [System.Text.Encoding]::UTF8.GetBytes($Body) }
            $request.Content = [System.Net.Http.ByteArrayContent]::new($Body)
            $request.Content.Headers.ContentType = 'application/json'
        }
        if (-not $Token) { $Token = New-Token $Device }
        if (-not $NoToken) { $request.Headers.TryAddWithoutValidation('Authorization', "Bearer $Token") | Out-Null }
        foreach ($name in $Headers.Keys) { $request.Headers.TryAddWithoutValidation($name, [string]$Headers[$name]) | Out-Null }
        $http.SendAsync($request)
    }
    function Wait-Answer($Sending) {
        $answer = $Sending.GetAwaiter().GetResult()
        $text = $answer.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        [pscustomobject]@{ Status = [int]$answer.StatusCode; Text = $text; Json = ConvertFrom-Json $text @asWritten; Type = [string]$answer.Content.Headers.ContentType; Headers = [string]$answer.Headers }
    }
    function Send-Raw([byte[]] $Bytes, [int] $Seconds = 20, [int] $PieceMs = -1, $To = $server) {
        # Sends the bytes, one by one with a pause when asked, and returns all that comes back.
        $client = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $To.Port)
        try {
            $client.NoDelay = $true
            $client.ReceiveTimeout = $Seconds * 1000
            $stream = $client.GetStream()
            if ($PieceMs -lt 0) { $stream.Write($Bytes, 0, $Bytes.Length) }
            else { foreach ($byte in $Bytes) { $stream.WriteByte($byte); [System.Threading.Thread]::Sleep($PieceMs) } }
            $reader = [System.IO.StreamReader]::new($stream)
            $reader.ReadToEnd()
        } finally { $client.Dispose() }
    }
    function Send-Text([string] $Text, [int] $PieceMs = -1) { Send-Raw ([System.Text.Encoding]::Latin1.GetBytes($Text)) -PieceMs $PieceMs }

    function New-Sent([int] $Item, [long] $Revision, [int] $Bytes = 30, [hashtable] $More = @{}) {
        # An envelope in the form of the document, with a ciphertext of this many bytes.
        $envelope = [ordered]@{
            itemId = New-Id $Item 64; revision = $Revision; keyEpoch = 1; keyHash = 'aa' * 32; nonce = 'QEFCQ0RFRkdISUpL'; tag = 'FSRyNKGRN7tX71lCYDXmCA=='
            ciphertext = [Convert]::ToBase64String([System.Security.Cryptography.RandomNumberGenerator]::GetBytes($Bytes)); signature = [Convert]::ToBase64String([byte[]]::new(64))
        }
        foreach ($name in $More.Keys) { $envelope[$name] = $More[$name] }
        $envelope
    }
    function New-Put([int] $Item, [long] $Revision, [hashtable] $More = @{}) {
        $put = @{ expectedRevision = $Revision - 1; envelope = New-Sent $Item $Revision }
        foreach ($name in $More.Keys) { $put[$name] = $More[$name] }
        $put
    }
    function Get-ItemPath([int] $Item, [string] $Rest = '') { "/v2/items/$(New-Id $Item 64)$Rest" }
    function Get-Stored([string] $Table) { [long](Invoke-SqliteQuery -DataSource $server.Db -Query "SELECT count(*) AS n FROM $Table").n }
    function Assert-Answer($Answer, [int] $Status, [string] $Word) {
        "$($Answer.Status) $($Answer.Text)" | Should -BeExactly "$Status {""error"":""$Word""}"
        $Answer.Type | Should -BeExactly 'application/json'
    }
    function Assert-Same($Envelope, $Sent, [int] $Device) {
        $expected = [ordered]@{}
        foreach ($name in $Sent.Keys) { $expected[$name] = $Sent[$name] }
        $expected.deviceId = New-Id $Device
        $expected.updatedAt = $asWritten.Count ? '2030-01-05T09:30:01Z' : ([datetime]'2030-01-05T09:30:01Z').ToUniversalTime()
        ConvertTo-Json $Envelope -Compress | Should -BeExactly (ConvertTo-Json $expected -Compress)
    }
    function Stop-Device([int] $Device, [int] $By) {
        Add-StrongboxSyncStop -DbPath $server.Db -DeviceId (New-Id $Device) -StoppedBy (New-Id $By) -Now $clock | Out-Null
    }
    function Use-Database([string] $Before, [scriptblock] $Do, [string] $After) {
        # Runs the block while another connection holds what the first statement took.
        $connection = New-SQLiteConnection -DataSource $server.Db
        try {
            foreach ($query in $Before -split ';') { Invoke-SqliteQuery -SQLiteConnection $connection -Query $query | Out-Null }
            & $Do
            if ($After) { foreach ($query in $After -split ';') { Invoke-SqliteQuery -SQLiteConnection $connection -Query $query | Out-Null } }
        } finally { $connection.Close() }
    }

    if (-not $noLibrary) { $server = Wait-Server (Start-Server) }
    function Assert-Library {
        if ($noLibrary) { Set-ItResult -Skipped -Because 'the server needs libsqlite3, and this Windows has no SQLite of its own' }
    }
}

AfterAll {
    foreach ($one in $servers) { Stop-Server $one }
    if ($http) { $http.Dispose() }
    Get-Module StrongboxSync | Remove-Module -Force
}

Describe 'The start' {
    BeforeEach { Assert-Library }
    It 'refuses to start without an admin token' {
        $one = Start-Server -Token ''
        $one.Process.WaitForExit(60000) | Should -BeTrue
        $one.Process.ExitCode | Should -Not -Be 0
        $one.Error.Result -replace '\s+', ' ' | Should -BeLike '*admin token*stdin*'
    }
    It 'names a port that is taken' {
        $one = Start-Server -Port $server.Port
        $one.Process.WaitForExit(60000) | Should -BeTrue
        $one.Process.ExitCode | Should -Not -Be 0
        $one.Error.Result -replace '\s+', ' ' | Should -BeLike "*Port $($server.Port)*"
    }
    It 'listens on 127.0.0.1 and on no second port' {
        $mine = if ($IsWindows) {
            Get-NetTCPConnection -OwningProcess $server.Process.Id -State Listen | ForEach-Object { "$($_.LocalAddress):$($_.LocalPort)" }
        } else {
            ss -ltnpH | Where-Object { $_ -match "pid=$($server.Process.Id)," } | ForEach-Object { ($_ -split '\s+')[3] }
        }
        $mine | Should -BeExactly "127.0.0.1:$($server.Port)"
    }
    It 'refuses every token until there is a list' {
        Reset-Server $server @()
        Assert-Answer (Send GET '/v2/items') 401 'unauthorized'
    }
}

Describe 'What a request without a token learns' {
    BeforeAll { if (-not $noLibrary) { Reset-Server $server } }
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Invoke-SqliteQuery -DataSource $server.Db -Query 'DELETE FROM failures' }
    }
    It 'says that the server runs, and nothing else' {
        $answer = Send GET '/v2/health' -NoToken
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"ok":true}'
        $answer.Headers | Should -Not -Match 'Pode|Server|X-'
    }
    It 'ignores a token at the health route' { (Send GET '/v2/health' -Token 'wrong').Status | Should -Be 200 }
    It 'gives the same 401 for <Name>' -ForEach $itemRoutes {
        $answers = @(
            Send $Method $Path -NoToken
            Send $Method $Path -Token 'made-up-and-wrong'
            Send $Method $Path -Device 9
            Send $Method $Path -Token (New-TokenHash 1)
            Send $Method $Path -Token "$(New-Token 1) "
            Send $Method $Path -NoToken -Headers @{ Authorization = "bearer $(New-Token 1)" }
            Send $Method $Path -NoToken -Headers @{ Authorization = "Basic $(New-Token 1)" }
            Send $Method $Path -NoToken -Headers @{ Authorization = (New-Token 1) }
        )
        # A blank at the end of a header is no part of it.
        $answers[4].Status | Should -Not -Be 401
        foreach ($answer in $answers[0..3 + 5..7]) {
            Assert-Answer $answer 401 'unauthorized'
            $answer.Headers | Should -BeExactly $answers[0].Headers
        }
    }
    It 'refuses two tokens in one request' {
        $token = New-Token 1
        Send-Text "GET /v2/items HTTP/1.1`r`nHost: x`r`nAuthorization: Bearer $token`r`nAuthorization: Bearer $token`r`n`r`n" | Should -BeLike 'HTTP/1.1 401 *{"error":"unauthorized"}'
    }
    It 'gives 404 for <Method> <Path>' -ForEach @(
        @{ Method = 'GET'; Path = '/' }
        @{ Method = 'GET'; Path = '/v2' }
        @{ Method = 'GET'; Path = '/v2/nothing' }
        @{ Method = 'GET'; Path = '/v2/items/' }
        @{ Method = 'GET'; Path = '/v2//items' }
        @{ Method = 'GET'; Path = '/V2/Items' }
        @{ Method = 'GET'; Path = '/v2/items%0A' }
        @{ Method = 'GET'; Path = '/devices' }
        @{ Method = 'GET'; Path = '/secrets' }
        @{ Method = 'GET'; Path = '/favicon.ico' }
        @{ Method = 'DELETE'; Path = '/v2/items' }
        @{ Method = 'POST'; Path = '/v2/health' }
        @{ Method = 'PATCH'; Path = '/v2/items' }
        @{ Method = 'OPTIONS'; Path = '/v2/items' }
    ) { Assert-Answer (Send $Method $Path) 404 'not-found' }
    It 'takes a path as it is written: <_>' -ForEach '/v2/items/../health', '/v2/./health', '/v2/%68ealth', '/v2/health%2f', '/v2%2Fhealth', '/v2/health/' {
        Send-Text "GET $_ HTTP/1.1`r`nHost: x`r`n`r`n" | Should -BeLike 'HTTP/1.1 404 *{"error":"not-found"}'
    }
}

Describe 'What is no request' {
    BeforeAll { if (-not $noLibrary) { Reset-Server $server } }
    BeforeEach { Assert-Library }
    It 'gives 400 for <Name>' -ForEach @(
        @{ Name = 'a line that is none'; Text = "made-up-value`r`n`r`n" }
        @{ Name = 'another protocol'; Text = "GET /v2/health HTTP/2.0`r`n`r`n" }
        @{ Name = 'a whole address'; Text = "GET http://x/v2/health HTTP/1.1`r`n`r`n" }
        @{ Name = 'a header without a colon'; Text = "GET /v2/health HTTP/1.1`r`nmade-up-value`r`n`r`n" }
        @{ Name = 'a header that goes on in the next line'; Text = "GET /v2/health HTTP/1.1`r`nA: b`r`n c: d`r`n`r`n" }
        @{ Name = 'a NUL'; Text = "GET /v2/health HTTP/1.1`r`nA: b$([char]0)`r`n`r`n" }
        @{ Name = 'a line feed alone'; Text = "GET /v2/health HTTP/1.1`r`nA: b`nB: c`r`n`r`n" }
        @{ Name = 'a length that is no number'; Text = "GET /v2/health HTTP/1.1`r`nContent-Length: -1`r`n`r`n" }
        @{ Name = 'two lengths'; Text = "GET /v2/health HTTP/1.1`r`nContent-Length: 0`r`nContent-Length: 0`r`n`r`n" }
        @{ Name = 'a length and chunks'; Text = "GET /v2/health HTTP/1.1`r`nContent-Length: 5`r`nTransfer-Encoding: chunked`r`n`r`n0`r`n`r`n" }
        @{ Name = 'another encoding'; Text = "GET /v2/health HTTP/1.1`r`nTransfer-Encoding: gzip, chunked`r`n`r`n0`r`n`r`n" }
        @{ Name = 'a chunk without a size'; Text = "GET /v2/health HTTP/1.1`r`nTransfer-Encoding: chunked`r`n`r`nxyz`r`n`r`n" }
        @{ Name = 'a chunk that does not end'; Text = "GET /v2/health HTTP/1.1`r`nTransfer-Encoding: chunked`r`n`r`n1`r`nabcd`r`n0`r`n`r`n" }
        @{ Name = 'a head of 40,000 bytes'; Text = "GET /v2/health HTTP/1.1`r`nA: $('b' * 40000)`r`n`r`n" }
        @{ Name = 'a line of 40,000 bytes'; Text = "GET /$('b' * 40000)" }
        @{ Name = '42,000 bytes of lines after the last chunk'; Text = "GET /v2/health HTTP/1.1`r`nTransfer-Encoding: chunked`r`n`r`n0`r`n$("A: b`r`n" * 7000)`r`n" }
        @{ Name = 'a line of 40,000 bytes after the last chunk'; Text = "GET /v2/health HTTP/1.1`r`nTransfer-Encoding: chunked`r`n`r`n0`r`nA: $('b' * 40000)`r`n`r`n" }
    ) { Send-Text $Text | Should -BeLike 'HTTP/1.1 400 *{"error":"bad-request"}' }
    It 'does not act on headers that mean something to Pode' {
        $headers = @{
            Range = 'bytes=0-3'; 'X-Pode-Sse-Client-Id' = 'x'; 'X-Pode-Signal-Client-Id' = 'x'; 'Sec-WebSocket-Key' = 'x'; Upgrade = 'websocket'; Cookie = 'a=b; a=c; =; ;'
            Referer = 'x'; 'Accept-Encoding' = 'gzip;q=0'
        }
        $answer = Send GET '/v2/items' -Headers $headers
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"items":[],"next":null}'
    }
    It 'takes a request that arrives byte by byte' {
        $body = ConvertTo-Json (New-Put 1 1) -Compress
        Send-Text "PUT $(Get-ItemPath 1) HTTP/1.1`r`nHost: x`r`nAuthorization: Bearer $(New-Token 1)`r`nContent-Length: $($body.Length)`r`n`r`n$body" -PieceMs 1 |
            Should -BeLike 'HTTP/1.1 200 *{"revision":1,"updatedAt":"2030-01-05T09:30:01Z"}'
    }
    It 'takes a body in chunks, however they arrive' {
        $body = ConvertTo-Json (New-Put 2 1) -Compress
        $chunks = "10;a=b`r`n$($body.Substring(0, 16))`r`n$(($body.Length - 16).ToString('X'))`r`n$($body.Substring(16))`r`n0`r`nA: b`r`n`r`n"
        Send-Text "PUT $(Get-ItemPath 2) HTTP/1.1`r`nHost: x`r`nAuthorization: Bearer $(New-Token 1)`r`nTransfer-Encoding: chunked`r`n`r`n$chunks" -PieceMs 1 |
            Should -BeLike 'HTTP/1.1 200 *{"revision":1,"updatedAt":"2030-01-05T09:30:01Z"}'
    }
    It 'answers at once and holds nothing of a body that says it has 2,000,000,000 bytes' {
        $server.Process.Refresh()
        $before = $server.Process.WorkingSet64
        $clients = foreach ($n in 1..4) {
            $client = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $server.Port)
            $client.ReceiveTimeout = 20000
            $head = [System.Text.Encoding]::ASCII.GetBytes("PUT $(Get-ItemPath 1) HTTP/1.1`r`nHost: x`r`nAuthorization: Bearer $(New-Token 1)`r`nContent-Length: 2000000000`r`n`r`n")
            $client.GetStream().Write($head, 0, $head.Length)
            $client
        }
        $part = [byte[]]::new(1000000)
        foreach ($n in 1..100) { foreach ($client in $clients) { $client.GetStream().Write($part, 0, $part.Length) } }
        $server.Process.Refresh()
        $server.Process.WorkingSet64 - $before | Should -BeLessThan 150000000
        foreach ($client in $clients) {
            $buffer = [byte[]]::new(2000)
            $count = $client.GetStream().Read($buffer, 0, 2000)
            [System.Text.Encoding]::ASCII.GetString($buffer, 0, $count) | Should -BeLike 'HTTP/1.1 413 *{"error":"too-large"}'
            $client.Dispose()
        }
    }
    It 'refuses chunks that grow above the limit' {
        $chunk = "80000`r`n$('x' * 524288)`r`n"
        Send-Text "PUT $(Get-ItemPath 1) HTTP/1.1`r`nHost: x`r`nAuthorization: Bearer $(New-Token 1)`r`nTransfer-Encoding: chunked`r`n`r`n$($chunk * 3)0`r`n`r`n" |
            Should -BeLike 'HTTP/1.1 413 *{"error":"too-large"}'
        Send-Text "PUT $(Get-ItemPath 1) HTTP/1.1`r`nHost: x`r`nAuthorization: Bearer $(New-Token 1)`r`nTransfer-Encoding: chunked`r`n`r`n$('f' * 40)`r`n" |
            Should -BeLike 'HTTP/1.1 413 *{"error":"too-large"}'
    }
    It 'serves others while <Name>' -ForEach @(
        @{ Name = 'twenty connections say nothing'; Text = '' }
        @{ Name = 'twenty requests do not go on'; Text = "PUT /v2/items/x HTTP/1.1`r`nCF-Connecting-IP: 192.0.2.1`r`nContent-Length: 500000`r`n`r`nabc" }
    ) {
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($Text)
        $clients = foreach ($n in 1..20) { $client = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $server.Port); $client.GetStream().Write($bytes, 0, $bytes.Length); $client }
        try { (Measure-Command { (Send GET '/v2/items').Status | Should -Be 200 }).TotalSeconds | Should -BeLessThan 5 }
        finally { foreach ($client in $clients) { $client.Dispose() } }
    }
    It 'serves others while two devices do not read their pages' {
        foreach ($n in 1..12) { (Send PUT (Get-ItemPath (100 + $n)) -Body (New-Put (100 + $n) 1 @{ envelope = New-Sent (100 + $n) 1 72000 })).Status | Should -Be 200 }
        $bytes = [System.Text.Encoding]::ASCII.GetBytes("GET /v2/items HTTP/1.1`r`nHost: x`r`nAuthorization: Bearer $(New-Token 1)`r`n`r`n")
        $clients = foreach ($n in 1..4) {
            $client = [System.Net.Sockets.TcpClient]::new()
            $client.ReceiveBufferSize = 1000
            $client.Connect('127.0.0.1', $server.Port)
            $client.GetStream().Write($bytes, 0, $bytes.Length)
            $client
        }
        try { (Measure-Command { (Send GET '/v2/health').Status | Should -Be 200 }).TotalSeconds | Should -BeLessThan 5 }
        finally { foreach ($client in $clients) { $client.Dispose() } }
    }
}

Describe 'The bounds of the gate' {
    BeforeAll {
        function Open-Client([string] $Text, $To = $server) {
            $client = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $To.Port)
            $clients.Add($client)
            $client.NoDelay = $true
            $client.ReceiveTimeout = 30000
            $bytes = [System.Text.Encoding]::Latin1.GetBytes($Text)
            $client.GetStream().Write($bytes, 0, $bytes.Length)
            $client
        }
        function New-Head([string] $From = '192.0.2.1', [string] $Length = 'Content-Length: 1048576', [int] $Item = 1, [string] $Token = (New-Token 1)) {
            "PUT $(Get-ItemPath $Item) HTTP/1.1`r`nHost: x`r`nCF-Connecting-IP: $From`r`nAuthorization: Bearer $Token`r`n$Length`r`n`r`n"
        }
        # All of the largest body but its last byte.
        function New-Part([string] $From = '192.0.2.1') { (New-Head $From) + 'x' * 1048575 }
        # 400 when there is room for a body of 1 MB, and 503 when there is none.
        function Get-Room([string] $From = '192.0.2.1') { (Send PUT (Get-ItemPath 1) -Body ('x' * 1048576) -Headers @{ 'CF-Connecting-IP' = $From }).Status }
        function Wait-Until([scriptblock] $Test) {
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not (& $Test)) {
                if ($watch.Elapsed.TotalSeconds -gt 30) { throw "It did not happen: $Test" }
                Start-Sleep -Milliseconds 100
            }
        }
        # Opens a connection with each text and waits until the server holds them all and has no more room, so that the
        # probe gives 503. On Linux a write returns before the server has read it, and the probe can take the room of a
        # connection behind it. That one is refused and opened again.
        function Open-Held([string[]] $Text, [scriptblock] $Probe) {
            $held = @(foreach ($one in $Text) { Open-Client $one })
            Wait-Until {
                Start-Sleep -Milliseconds 300
                $refused = @(for ($n = 0; $n -lt $held.Count; $n++) { if (Test-Answered $held[$n]) { $n } })
                foreach ($n in $refused) { $held[$n].Dispose(); $held[$n] = Open-Client $Text[$n] }
                if ($refused.Count -or (& $Probe) -ne 503) { return $false }
                Start-Sleep -Milliseconds 300
                -not ($held | Where-Object { Test-Answered $_ })
            }
            $held
        }
        # The items of this test whose PUT the narrow server let wait for a thread ('waits') or gave one ('begins').
        function Get-Turn([string] $What) {
            foreach ($line in Get-Content -LiteralPath $turnFile | Select-Object -Skip $turnsBefore) {
                if ($line -match " $What PUT /v2/items/0*(\d+)$") { [int]$Matches[1] }
            }
        }
        # Waits until that happened to each of these items, as often as it is named. The server has two threads, so it
        # has none left when two requests that wait for the database began.
        function Wait-Turn([string] $What, [int[]] $Item) {
            Wait-Until {
                $turns = @(Get-Turn $What)
                -not ($Item | Group-Object | Where-Object { @($turns -eq $_.Group[0]).Count -lt $_.Count })
            }
        }
        # How many seconds a client that sends a byte now and then after its answer keeps its connection.
        function Measure-Trickle($Client) {
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            try { while ($watch.Elapsed.TotalSeconds -lt 20) { $Client.GetStream().WriteByte(120); Start-Sleep -Milliseconds 300 } } catch [System.IO.IOException] { }
            $watch.Elapsed.TotalSeconds
        }
        # The server sent something or closed the connection.
        function Test-Answered($Client) { $Client.Client.Poll(0, 'SelectRead') }
        function Test-Closed($Client) { $Client.Client.Poll(0, 'SelectRead') -and -not $Client.Available }
        if (-not $noLibrary) {
            $timed = Wait-Server (Start-Server @{ GateBounds = @{ PatienceSeconds = 4; HeadSeconds = 8; BodySeconds = 8; MostConnectionsOfOne = 1; MostHeldBytesOfOne = 1048576 } })
            $turnFile = Join-Path $TestDrive 'turns'
            $narrow = Wait-Server (Start-Server @{ GateBounds = @{ MostConnections = 10; MostConnectionsOfOne = 6; MostHeldBytes = 3145728; MostHeldBytesOfOne = 2097152; TurnFile = $turnFile } })
        }
    }
    BeforeEach {
        Assert-Library
        $clients = [System.Collections.Generic.List[object]]::new()
        if (-not $noLibrary) {
            foreach ($one in $timed, $narrow) { Reset-Server $one }
            $turnsBefore = @(Get-Content -LiteralPath $turnFile).Count
        }
    }
    AfterEach { foreach ($client in $clients) { $client.Dispose() } }
    AfterAll { foreach ($one in $timed, $narrow) { if ($one) { Stop-Server $one } } }

    It 'closes a connection that is silent <Where>' -ForEach @(
        @{ Where = 'from the start'; Text = { '' } }
        @{ Where = 'in its head'; Text = { 'GET /v2/health HTTP/1.1' } }
        @{ Where = 'in its body'; Text = { (New-Head) + 'x' } }
    ) {
        $server = $timed
        $client = Open-Client (& $Text)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        [System.IO.StreamReader]::new($client.GetStream()).ReadToEnd() | Should -BeExactly ''
        $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 3
        # Before the time for the whole is over.
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 7.5
    }
    It 'closes a connection that sends <What> byte by byte without end, and gives its room back' -ForEach @(
        @{ What = 'a head'; Start = { "GET /v2/health HTTP/1.1`r`nA: " }; Then = 'x' }
        @{ What = 'a body'; Start = { New-Head '127.0.0.1' }; Then = 'x' }
        @{ What = 'chunks'; Start = { New-Head '127.0.0.1' 'Transfer-Encoding: chunked' }; Then = "1`r`nx`r`n" }
        @{ What = 'the size of a chunk'; Start = { New-Head '127.0.0.1' 'Transfer-Encoding: chunked' }; Then = '0' }
        @{ What = 'lines after the last chunk'; Start = { (New-Head '127.0.0.1' 'Transfer-Encoding: chunked') + "0`r`n" }; Then = "A: b`r`n" }
    ) {
        $server = $timed
        $client = Open-Client (& $Start)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        for ($n = 0; -not (Test-Closed $client) -and $watch.Elapsed.TotalSeconds -lt 30; $n++) {
            try { $client.GetStream().WriteByte([byte]$Then[$n % $Then.Length]) } catch [System.IO.IOException] { }
            Start-Sleep -Milliseconds 300
        }
        # Not for a pause between two bytes.
        $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 6
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 20
        Wait-Until { (Get-Room '127.0.0.1') -eq 400 }
    }
    It 'ends reading on after <Status>, however slowly the client goes on sending' -ForEach @(
        @{ Status = 413; Text = { New-Head -Length 'Content-Length: 1048577' } }
        @{ Status = 400; Text = { "made-up-value`r`n`r`n" } }
    ) {
        $server = $timed
        $client = Open-Client (& $Text)
        [System.IO.StreamReader]::new($client.GetStream()).ReadToEnd() | Should -BeLike "HTTP/1.1 $Status *"
        $seconds = Measure-Trickle $client
        $seconds | Should -BeGreaterThan 2
        $seconds | Should -BeLessThan 15
    }
    It 'ends an answer that is read too slowly' {
        $server = $timed
        foreach ($n in 1..14) { (Send PUT (Get-ItemPath $n) -Body (New-Put $n 1 @{ envelope = New-Sent $n 1 72000 }) -Headers @{ 'CF-Connecting-IP' = "192.0.2.$n" }).Status | Should -Be 200 }
        $client = [System.Net.Sockets.TcpClient]::new()
        $clients.Add($client)
        $client.ReceiveBufferSize = 1000
        $client.ReceiveTimeout = 30000
        $client.Connect('127.0.0.1', $server.Port)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes("GET /v2/items HTTP/1.1`r`nCF-Connecting-IP: 192.0.2.50`r`nAuthorization: Bearer $(New-Token 1)`r`n`r`n")
        $client.GetStream().Write($bytes, 0, $bytes.Length)
        $buffer = [byte[]]::new(10000)
        $client.GetStream().Read($buffer, 0, 12) | Should -Be 12
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        # The address has one connection, so it gets 503 while the answer is on its way.
        $from = @{ 'CF-Connecting-IP' = '192.0.2.50' }
        (Send GET '/v2/health' -Headers $from).Status | Should -Be 503
        try { while ($watch.Elapsed.TotalSeconds -lt 11 -and $client.GetStream().Read($buffer, 0, $buffer.Length)) { Start-Sleep -Milliseconds 250 } } catch [System.IO.IOException] { }
        (Send GET '/v2/health' -Headers $from).Status | Should -Be 200
    }
    It 'is not held up by clients that left before it accepted them' {
        $server = $narrow
        # With all places taken, those that follow wait to be accepted.
        foreach ($n in 1..10) { Open-Client '' | Out-Null }
        Start-Sleep -Milliseconds 500
        foreach ($n in 1..100) {
            # Closing this one resets the connection. A TcpClient would end it in the ordinary way first.
            $socket = [System.Net.Sockets.Socket]::new('InterNetwork', 'Stream', 'Tcp')
            $socket.LingerState = [System.Net.Sockets.LingerOption]::new($true, 0)
            $socket.Connect('127.0.0.1', $server.Port)
            $socket.Dispose()
        }
        foreach ($client in $clients) { $client.Dispose() }
        (Measure-Command { (Send GET '/v2/health').Status | Should -Be 200 }).TotalSeconds | Should -BeLessThan 5
    }
    It 'gives 503 for a body beyond the bound on all, stores nothing, and still answers what has no body' {
        $server = $narrow
        Open-Held @(foreach ($n in 1..3) { New-Part "192.0.2.$n" }) { Get-Room '192.0.2.4' } | Out-Null
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1) -Headers @{ 'CF-Connecting-IP' = '192.0.2.4' }) 503 'busy'
        Send-Text "$(New-Head '192.0.2.4' 'Transfer-Encoding: chunked')0`r`n`r`n" | Should -BeLike 'HTTP/1.1 503 *{"error":"busy"}'
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body ('x' * 1048577) -Headers @{ 'CF-Connecting-IP' = '192.0.2.4' }) 413 'too-large'
        (Send GET '/v2/items').Status | Should -Be 200
        Get-Stored history | Should -Be 0
        foreach ($client in $clients) { $client.Dispose() }
        Wait-Until { (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1)).Status -eq 200 }
    }
    It 'gives 503 for a body beyond the share of its address, and takes one of another' {
        $server = $narrow
        $held = Open-Held @((New-Part '2001:db8::1'), (New-Part '2001:db8::1')) { Get-Room '2001:0db8:0::1' }
        # Of one host, whatever stands in the last 64 bits.
        Get-Room '2001:db8::ffff:1' | Should -Be 503
        Get-Room '2001:db8:0:1::1' | Should -Be 400
        Get-Room '192.0.2.2' | Should -Be 400
        $held[0].Dispose()
        Wait-Until { (Get-Room '2001:db8::1') -eq 400 }
    }
    It 'gives the room of a body back after <Name>' -ForEach @(
        @{ Name = 'a client that left in the middle'; Way = { (Open-Client (New-Part)).Dispose() } }
        @{ Name = 'a client that left after it'; Way = { (Open-Client ((New-Head) + 'x' * 1048576)).Dispose() } }
        @{ Name = '400'; Way = { Get-Room | Should -Be 400 } }
        @{ Name = '401'; Way = { Send-Text ((New-Head -Token 'wrong') + 'x' * 1048576) | Should -BeLike 'HTTP/1.1 401 *' } }
        @{ Name = '404'; Way = { Send-Text ((New-Head).Replace('/v2/', '/v3/') + 'x' * 1048576) | Should -BeLike 'HTTP/1.1 404 *' } }
        @{ Name = '404 for a method'; Way = { Send-Text ((New-Head).Replace('PUT', 'PATCH') + 'x' * 1048576) | Should -BeLike 'HTTP/1.1 404 *' } }
        @{ Name = '413 for chunks'; Way = { Send-Text ((New-Head -Length 'Transfer-Encoding: chunked') + "100001`r`n") | Should -BeLike 'HTTP/1.1 413 *' } }
        @{ Name = 'a chunk that is none'; Way = { Send-Text ((New-Head -Length 'Transfer-Encoding: chunked') + "x`r`n") | Should -BeLike 'HTTP/1.1 400 *' } }
        @{ Name = 'chunks'; Way = { Send-Text ((New-Head -Length 'Transfer-Encoding: chunked') + "1`r`nx`r`n0`r`n`r`n") | Should -BeLike 'HTTP/1.1 400 *' } }
        @{ Name = '500'; Way = {
                Remove-Item -LiteralPath $server.ClockFile
                try { Send-Text ((New-Head) + 'x' * 1048576) | Should -BeLike 'HTTP/1.1 500 *' } finally { Set-Clock $server '2030-01-05T09:30:01Z' }
            }
        }
    ) {
        $server = $narrow
        # The server can still hold bodies of the test before.
        Wait-Until { (Get-Room) -eq 400 }
        foreach ($n in 1..4) {
            & $Way
            Wait-Until { (Get-Room) -eq 400 }
        }
        # All of it, not only enough for one more.
        Open-Held @((New-Part), (New-Part)) { Get-Room } | Out-Null
    }
    It 'gives 503 to an address that has its share of the connections, and serves another' {
        $server = $narrow
        $from = @{ 'CF-Connecting-IP' = '192.0.2.1' }
        $held = Open-Held (, ((New-Head -Length 'Content-Length: 2') + 'x') * 6) { (Send GET '/v2/items' -Headers $from).Status }
        Assert-Answer (Send GET '/v2/items' -Headers $from) 503 'busy'
        (Send GET '/v2/items' -Headers @{ 'CF-Connecting-IP' = '192.0.2.2' }).Status | Should -Be 200
        $held[0].Dispose()
        Wait-Until { (Send GET '/v2/items' -Headers $from).Status -eq 200 }
    }
    It 'lets the 503 reach an address that has its share of the connections, and reads on for 2 seconds at most' {
        $server = $narrow
        Open-Held (, ((New-Head -Length 'Content-Length: 2') + 'x') * 6) { (Send GET '/v2/items' -Headers @{ 'CF-Connecting-IP' = '192.0.2.1' }).Status } | Out-Null
        foreach ($n in 1..10) { Get-Room | Should -Be 503 }
        $client = Open-Client (New-Head)
        [System.IO.StreamReader]::new($client.GetStream()).ReadToEnd() | Should -BeLike 'HTTP/1.1 503 *{"error":"busy"}'
        $seconds = Measure-Trickle $client
        $seconds | Should -BeGreaterThan 1
        $seconds | Should -BeLessThan 10
    }
    It 'lets a connection above the bound wait, and answers it when another ends' {
        $server = $narrow
        foreach ($n in 1..10) { Open-Client '' | Out-Null }
        $sending = Start-Send GET '/v2/health'
        Start-Sleep -Seconds 2
        $sending.IsCompleted | Should -BeFalse
        $clients[0].Dispose()
        (Wait-Answer $sending).Status | Should -Be 200
    }
    It 'drops a waiting request whose client is gone, gives its room back at once, and answers those that stay' {
        $server = $narrow
        $lines = @(Get-Content -LiteralPath $server.Log).Count
        $body = (ConvertTo-Json (New-Put 3 1) -Depth 5 -Compress).PadRight(1048576)
        $sending = Use-Database 'BEGIN IMMEDIATE' {
            # Both threads wait for the lock, for 5 seconds at most. After that two more requests do.
            foreach ($n in 1, 2) { Start-Send PUT (Get-ItemPath $n) -Body (New-Put $n 1) }
            Wait-Turn begins 1, 2
            foreach ($n in 6, 7) { Start-Send PUT (Get-ItemPath $n) -Body (New-Put $n 1) -Headers @{ 'CF-Connecting-IP' = '192.0.2.3' } }
            Wait-Turn waits 6, 7
            $gone = foreach ($more in '', 'x') { Open-Client ((New-Head '192.0.2.9' -Item 3) + $body + $more) }
            Wait-Turn waits 3, 3
            foreach ($client in $gone) { $client.Dispose() }
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            Get-Turn begins | Should -Not -Contain 3 -Because 'both have to leave before their turn'
            # There is room when this gets no 503 but waits for its turn.
            do {
                $last = Start-Send PUT (Get-ItemPath 4) -Body (ConvertTo-Json (New-Put 4 1) -Depth 5 -Compress).PadRight(1048576) -Headers @{ 'CF-Connecting-IP' = '192.0.2.9' }
                Wait-Until { $last.IsCompleted -or 4 -in @(Get-Turn waits) }
            } while (4 -notin @(Get-Turn waits) -and $watch.Elapsed.TotalSeconds -lt 7)
            # Before the turn of the two that left.
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 7
            $last
        } 'COMMIT'
        $answers = foreach ($one in $sending) { Wait-Answer $one }
        # The first ones got 503 when a slow machine took more than their 5 seconds.
        $answers[0..3].Status | Should -BeIn 200, 503
        $answers[4].Status | Should -Be 200
        $items = (Send GET '/v2/items').Json.items.itemId
        $items | Should -Contain (New-Id 4 64)
        $items | Should -Not -Contain (New-Id 3 64)
        # A request that was dropped has no answer to log.
        $logged = @(Get-Content -LiteralPath $server.Log | Select-Object -Skip $lines | Where-Object { $_ -like '* PUT *' -and $_ -notlike '* 503 *' })
        $logged | Should -HaveCount @($answers | Where-Object Status -EQ 200).Count
    }
    It 'drops a request whose client leaves right before its turn' {
        $server = $narrow
        $sending = Use-Database 'BEGIN IMMEDIATE' {
            foreach ($n in 1, 2) { Start-Send PUT (Get-ItemPath $n) -Body (New-Put $n 1) }
            Wait-Turn begins 1, 2
            $body = ConvertTo-Json (New-Put 5 1) -Depth 5 -Compress
            $client = Open-Client ((New-Head '192.0.2.8' -Item 5 -Length "Content-Length: $($body.Length)") + $body)
            Wait-Turn waits 5
            $client.Dispose()
            Get-Turn begins | Should -Not -Contain 5 -Because 'it has to leave before its turn'
            Start-Sleep -Milliseconds 100
        } 'COMMIT'
        foreach ($one in $sending) { (Wait-Answer $one).Status | Should -BeIn 200, 503 }
        # Two, because each thread can still be at work for a request before them.
        foreach ($n in 1, 2) { $items = (Send GET '/v2/items').Json.items.itemId }
        $items | Should -Not -Contain (New-Id 5 64)
    }
    It 'stores what a route began to store, also when the client leaves meanwhile' {
        $server = $narrow
        Use-Database 'BEGIN IMMEDIATE' {
            Start-Send PUT (Get-ItemPath 2) -Body (New-Put 2 1) | Out-Null
            $body = ConvertTo-Json (New-Put 1 1) -Depth 5 -Compress
            $client = Open-Client ((New-Head -Length "Content-Length: $($body.Length)") + $body)
            Wait-Turn begins 1, 2
            $client.Dispose()
            Start-Sleep -Milliseconds 1500
        } 'COMMIT'
        Wait-Until { (Get-Stored history) -eq 2 }
    }
}

Describe 'The bounds that the document gives' {
    It 'are those of the gate' {
        $source = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'server' 'Gate.cs')
        $bound = @{}
        foreach ($match in [regex]::Matches($source, 'public (?:int|long|double) (\w+) = ([\d* ]+);')) {
            $value = 1
            foreach ($factor in $match.Groups[2].Value -split '\*') { $value *= [long]$factor }
            $bound[$match.Groups[1].Value] = $value
        }
        $document = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'docs' 'SYNC-API.md')
        foreach ($text in @(
                "serves $($bound.MostConnections) connections at once, $($bound.MostConnectionsOfOne) of them for one address, and holds $($bound.MostHeldBytes / 1MB) MB of bodies, $($bound.MostHeldBytesOfOne / 1MB) MB of them for one address"
                "A head has $($bound.HeadSeconds) seconds to arrive, a body $($bound.BodySeconds) seconds, and an answer $($bound.BodySeconds) seconds to be read, with at most $($bound.PatienceSeconds) seconds between"
                "takes $([Math]::Ceiling($bound.MostConnections / $bound.MostConnectionsOfOne)) addresses to use up its connections and $([Math]::Ceiling($bound.MostHeldBytes / $bound.MostHeldBytesOfOne)) to use up its room for bodies"
            )) { $document.Contains($text) | Should -BeTrue -Because "the document should say: $text" }
    }
}

Describe 'Failed sign-ins' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It 'gives 429 from the eleventh on, one after the other or at once, until ten minutes are over' {
        $from = @{ 'CF-Connecting-IP' = '192.0.2.7' }
        $first = foreach ($n in 1..12) { Start-Send GET '/v2/items' -Token "wrong-$n" -Headers $from }
        $answers = foreach ($one in $first) { Wait-Answer $one }
        ($answers.Status | Sort-Object) -join ' ' | Should -BeExactly (((, 401 * 10) + (, 429 * 2)) -join ' ')
        Assert-Answer (Send GET '/v2/items' -Token 'wrong' -Headers $from) 429 'too-many-failures'
        Assert-Answer (Send PUT (Get-ItemPath 1) -Token 'wrong' -Headers $from) 429 'too-many-failures'

        (Send GET '/v2/items' -Headers $from).Status | Should -Be 200
        Assert-Answer (Send GET '/v2/items' -Token 'wrong' -Headers @{ 'CF-Connecting-IP' = '192.0.2.8' }) 401 'unauthorized'
        Assert-Answer (Send GET '/v2/items' -Token 'wrong') 401 'unauthorized'

        # The 429s were not counted, so they do not put off the end.
        Set-Clock $server '2030-01-05T09:40:00Z'
        Assert-Answer (Send GET '/v2/items' -Token 'wrong' -Headers $from) 429 'too-many-failures'
        Set-Clock $server '2030-01-05T09:40:01Z'
        Assert-Answer (Send GET '/v2/items' -Token 'wrong' -Headers $from) 401 'unauthorized'
    }
    It 'counts an address once, however it is written' {
        foreach ($n in 1..5) {
            (Send GET '/v2/items' -Token 'wrong' -Headers @{ 'CF-Connecting-IP' = '2001:db8::1' }).Status | Should -Be 401
            (Send GET '/v2/items' -Token 'wrong' -Headers @{ 'CF-Connecting-IP' = '2001:0DB8:0:0:0:0:0:1' }).Status | Should -Be 401
        }
        (Send GET '/v2/items' -Token 'wrong' -Headers @{ 'CF-Connecting-IP' = '2001:db8::1' }).Status | Should -Be 429
    }
    It 'counts an IPv6 address by its first 64 bits, and an IPv4 address in IPv6 form as itself' {
        foreach ($address in '2001:db8::1', '2001:db8::2:3:4:5', '2001:db8:0:1::1', '::ffff:192.0.2.1', '192.0.2.1', '::ffff:192.0.2.2') {
            (Send GET '/v2/items' -Token 'wrong' -Headers @{ 'CF-Connecting-IP' = $address }).Status | Should -Be 401
        }
        $rows = Invoke-SqliteQuery -DataSource $server.Db -Query 'SELECT address, count FROM failures'
        @($rows | ForEach-Object { "$($_.address) $($_.count)" } | Sort-Object) | Should -Be @('192.0.2.1 2', '192.0.2.2 1', '2001:db8:0:1:: 1', '2001:db8:: 2' | Sort-Object)
    }
    It 'counts what is no address for the address of the connection' {
        (Send GET '/v2/items' -Token 'wrong' -Headers @{ 'CF-Connecting-IP' = 'made-up-value' }).Status | Should -Be 401
        (Invoke-SqliteQuery -DataSource $server.Db -Query 'SELECT address, count FROM failures' | ConvertTo-Json -Compress) | Should -BeExactly '{"address":"127.0.0.1","count":"1"}'
    }
    It 'counts two addresses in one request for the address of the connection' {
        Send-Text "GET /v2/items HTTP/1.1`r`nCF-Connecting-IP: 192.0.2.1`r`nCF-Connecting-IP: 192.0.2.2`r`n`r`n" | Should -BeLike 'HTTP/1.1 401 *'
        (Invoke-SqliteQuery -DataSource $server.Db -Query 'SELECT address FROM failures').address | Should -BeExactly '127.0.0.1'
    }
    It 'refuses the token of a removed device at its next request, and still takes that of a member at that address' {
        (Send GET '/v2/items' -Device 3).Status | Should -Be 200
        $list = New-ServerList 2 1, 2
        (Save-StrongboxSyncNextList -DbPath $server.Db @list).Result | Should -Be 'stored'
        foreach ($n in 1..10) { Assert-Answer (Send GET '/v2/items' -Device 3) 401 'unauthorized' }
        Assert-Answer (Send GET '/v2/items' -Device 3) 429 'too-many-failures'
        (Send GET '/v2/items' -Device 2).Status | Should -Be 200
    }
    It 'gives 401, and counts it, for <Name> whose device is removed after its token was checked' -ForEach $storeRoutes {
        $body = if ($Method -eq 'PUT') { New-Put 1 1 } else { @{ envelopes = @(New-Sent 1 0) } }
        # The request waits for the lock when the token was already checked.
        $sending = Use-Database 'BEGIN IMMEDIATE' {
            $sending = Start-Send $Method $Path -Device 3 -Body $body
            Start-Sleep -Milliseconds 1500
            $sending.IsCompleted | Should -BeFalse
            $sending
        } "DELETE FROM members WHERE device_id = '$(New-Id 3)';COMMIT"
        Assert-Answer (Wait-Answer $sending) 401 'unauthorized'
        Get-Stored history | Should -Be 0
        Get-Stored failures | Should -Be 1
    }
}

Describe 'Every item route' {
    BeforeAll { if (-not $noLibrary) { Reset-Server $server } }
    BeforeEach { Assert-Library }
    It 'gives a stopped device 403 for <Name>' -ForEach $itemRoutes {
        Stop-Device 2 1
        try {
            Assert-Answer (Send $Method $Path -Device 2) 403 'stopped'
            (Send $Method $Path -Device 1).Status | Should -Not -Be 403
        } finally { Invoke-SqliteQuery -DataSource $server.Db -Query 'DELETE FROM stops' }
    }
    It 'gives 503 for <Name> when the database stays busy' -ForEach $itemRoutes {
        $body = switch ($Method) { 'PUT' { New-Put 1 1 } 'POST' { @{ envelopes = @(New-Sent 1 0) } } }
        Use-Database 'PRAGMA locking_mode = EXCLUSIVE;BEGIN IMMEDIATE;DELETE FROM health' {
            Assert-Answer (Send $Method $Path -Body $body) 503 'busy'
        } 'ROLLBACK'
        Get-Stored history | Should -Be 0
    }
    It 'gives 500 for <Name> when the database is broken, and logs nothing of the request' -ForEach $itemRoutes {
        $body = switch ($Method) { 'PUT' { New-Put 1 1 } 'POST' { @{ envelopes = @(New-Sent 1 0) } } }
        $table = $Path -like '*/items' ? 'items' : 'history'
        Invoke-SqliteQuery -DataSource $server.Db -Query "ALTER TABLE $table RENAME TO elsewhere"
        try { Assert-Answer (Send $Method $Path -Body $body) 500 'server-error' }
        finally { Invoke-SqliteQuery -DataSource $server.Db -Query "ALTER TABLE elsewhere RENAME TO $table" }
        $line = Get-Content -LiteralPath $server.Log | Where-Object { $_ -like '* error *' } | Select-Object -Last 1
        $line | Should -BeLike "*no such table: $table*"
        if ($body) { $line | Should -Not -BeLike "*$(($body.envelope ?? $body.envelopes[0]).ciphertext)*" }
    }
    It 'logs the kind of an error that is not of the database, and none of its words' {
        Set-Clock $server 'made-up-value'
        try { Assert-Answer (Send GET '/v2/health') 500 'server-error' } finally { Set-Clock $server '2030-01-05T09:30:01Z' }
        $line = Get-Content -LiteralPath $server.Log | Where-Object { $_ -like '* error *' } | Select-Object -Last 1
        $line | Should -BeLike '* error FormatException at *'
        $line | Should -Not -BeLike '*made-up-value*'
    }
    It 'gives 500 for the health route when the server cannot work' {
        Remove-Item -LiteralPath $server.ClockFile
        try { Assert-Answer (Send GET '/v2/health') 500 'server-error' } finally { Set-Clock $server '2030-01-05T09:30:01Z' }
    }
    It 'gives 400 for the path of <Name> with an ID <Kind>' -ForEach $(
        foreach ($route in $itemRoutes | Where-Object Path -Like '*0*') {
            foreach ($id in @{ Kind = 'in upper case'; Id = 'A' * 64 }, @{ Kind = 'that is too short'; Id = 'a' * 63 }, @{ Kind = 'with a NUL'; Id = 'a' * 64 + '%00' },
                @{ Kind = 'with a line feed'; Id = 'a' * 64 + '%0A' }) {
                @{ Name = $route.Name; Method = $route.Method; Path = $route.Path.Replace('0' * 63 + '1', $id.Id); Kind = $id.Kind; Id = $id.Id }
            }
        }
    ) {
        $envelope = New-Sent 1 1 -More @{ itemId = [uri]::UnescapeDataString($Id) }
        $kept = New-Sent 1 0 -More @{ itemId = [uri]::UnescapeDataString($Id) }
        $body = switch ($Method) { 'PUT' { @{ expectedRevision = 0; envelope = $envelope } } 'POST' { @{ envelopes = @($kept) } } }
        Assert-Answer (Send $Method $Path -Body $body) 400 'bad-request'
    }
    It 'gives 400 for an ID with a letter written as %61' {
        Send-Text "GET /v2/items/$('a' * 63)%61/history HTTP/1.1`r`nHost: x`r`nAuthorization: Bearer $(New-Token 1)`r`n`r`n" | Should -BeLike 'HTTP/1.1 400 *{"error":"bad-request"}'
    }
}

Describe 'PUT /v2/items/:itemId' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It 'stores a revision with its kept envelopes and gives them back as they were sent' {
        $put = New-Put 1 1
        $answer = Send PUT (Get-ItemPath 1) -Body $put
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"revision":1,"updatedAt":"2030-01-05T09:30:01Z"}'
        $next = New-Put 1 2 @{ alsoKeep = @((New-Sent 1 0), (New-Sent 1 0)) }
        (Send PUT (Get-ItemPath 1) -Device 2 -Body $next).Status | Should -Be 200

        $items = (Send GET '/v2/items' -Device 3).Json
        $items.items.Count | Should -Be 1
        $items.next | Should -BeNullOrEmpty
        Assert-Same $items.items[0] $next.envelope 2
        $entries = (Send GET (Get-ItemPath 1 '/history')).Json.entries
        $entries.Count | Should -Be 4
        Assert-Same $entries[0].envelope $put.envelope 1
        Assert-Same $entries[1].envelope $next.alsoKeep[0] 2
        Assert-Same $entries[2].envelope $next.alsoKeep[1] 2
        Assert-Same $entries[3].envelope $next.envelope 2
        ($entries.entry | Sort-Object -Unique).Count | Should -Be 4
    }
    It 'takes its own device ID, ignores the time and does not keep unknown fields' {
        $sent = New-Sent 1 1
        $more = New-Sent 1 1 -More @{ ciphertext = $sent.ciphertext; deviceId = New-Id 1; updatedAt = '1999-01-01T00:00:00Z'; unknown = 'made-up' }
        $body = ConvertTo-Json @{ expectedRevision = 0; envelope = $more; unknown = @{ a = 1 }; alsoKeep = $null } -Depth 5 -Compress
        (Send PUT (Get-ItemPath 1) -Body $body.Replace('"unknown":"made-up"', '"unknown":"made-up","UPDATEDAT":5,"ItemID":1')).Status | Should -Be 200
        Assert-Same (Send GET '/v2/items').Json.items[0] $sent 1
        (Send PUT (Get-ItemPath 2) -Body (New-Put 2 1 @{ envelope = New-Sent 2 1 -More @{ deviceId = $null; updatedAt = 7 } })).Status | Should -Be 200
    }
    It 'gives 409 with what is stored, and stores nothing' {
        $answer = Send PUT (Get-ItemPath 1) -Body (New-Put 1 2)
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '409 {"error":"conflict","stored":null}'
        $put = New-Put 1 1
        (Send PUT (Get-ItemPath 1) -Body $put).Status | Should -Be 200
        $answer = Send PUT (Get-ItemPath 1) -Device 2 -Body (New-Put 1 1 @{ alsoKeep = @(New-Sent 1 0) })
        $answer.Status | Should -Be 409
        $answer.Json.error | Should -BeExactly 'conflict'
        Assert-Same $answer.Json.stored $put.envelope 1
        Get-Stored history | Should -Be 1
    }
    It 'keeps the highest number there is, and takes none after it' {
        (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1)).Status | Should -Be 200
        foreach ($table in 'items', 'history') { Invoke-SqliteQuery -DataSource $server.Db -Query "UPDATE $table SET revision = 9223372036854775806" }
        $answer = Send PUT (Get-ItemPath 1) -Body (New-Put 1 ([long]::MaxValue))
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"revision":9223372036854775807,"updatedAt":"2030-01-05T09:30:01Z"}'
        (Send GET '/v2/items').Text | Should -BeLike '*"revision":9223372036854775807,*'
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body @{ expectedRevision = [long]::MaxValue; envelope = New-Sent 1 1 }) 400 'bad-request'
    }
    It 'gives 400 for <Field> <Shown>' -ForEach $wrongFields {
        $envelope = (ConvertTo-Json (New-Sent 1 1) -Compress)
        $envelope = $envelope -replace """$Field"":(""[^""]*""|\d+),?", ''
        $envelope = $envelope.TrimEnd('}', ',') + ",""$Field"":$($Json.Replace('$', '$$'))}"
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body "{""expectedRevision"":0,""envelope"":$envelope}") 400 'bad-request'
        Get-Stored history | Should -Be 0
    }
    It 'gives 400 for an envelope without <_>' -ForEach 'itemId', 'revision', 'keyEpoch', 'keyHash', 'nonce', 'tag', 'ciphertext', 'signature' {
        $put = New-Put 1 1
        $put.envelope.Remove($_)
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body $put) 400 'bad-request'
    }
    It 'gives 400 for <Name>' -ForEach @(
        @{ Name = 'an empty body'; Body = { '' } }
        @{ Name = 'text that is no JSON'; Body = { 'made-up-value' } }
        @{ Name = 'JSON with a comma too many'; Body = { (ConvertTo-Json (New-Put 1 1) -Depth 5).TrimEnd('}') + ',}' } }
        @{ Name = 'JSON with single quotes'; Body = { "{'expectedRevision':0}" } }
        @{ Name = 'two JSON texts'; Body = { (ConvertTo-Json (New-Put 1 1) -Depth 5) * 2 } }
        @{ Name = 'null'; Body = { 'null' } }
        @{ Name = 'a list'; Body = { '[]' } }
        @{ Name = 'a number'; Body = { '7' } }
        @{ Name = 'bytes that are no UTF-8'; Body = { , ([System.Text.Encoding]::Latin1.GetBytes((ConvertTo-Json (New-Put 1 1 @{ unknown = 'é' }) -Depth 5))) } }
        @{ Name = 'a text of 1,000,000 brackets'; Body = { '[' * 1000000 } }
        @{ Name = 'no expectedRevision'; Body = { @{ envelope = New-Sent 1 1 } } }
        @{ Name = 'an expectedRevision that is text'; Body = { New-Put 1 1 | ForEach-Object { $_.expectedRevision = '0'; $_ } } }
        @{ Name = 'an expectedRevision below 0'; Body = { @{ expectedRevision = -1; envelope = New-Sent 1 0 } } }
        @{ Name = 'a revision that is two above'; Body = { @{ expectedRevision = 0; envelope = New-Sent 1 2 } } }
        @{ Name = 'a revision that is the same'; Body = { @{ expectedRevision = 1; envelope = New-Sent 1 1 } } }
        @{ Name = 'no envelope'; Body = { @{ expectedRevision = 0 } } }
        @{ Name = 'a list of envelopes'; Body = { @{ expectedRevision = 0; envelope = @(New-Sent 1 1) } } }
        @{ Name = 'an envelope that is text'; Body = { @{ expectedRevision = 0; envelope = 'x' } } }
        @{ Name = 'an envelope that stands there twice'; Body = { $one = ConvertTo-Json (New-Sent 1 1) -Compress; "{""expectedRevision"":0,""envelope"":$one,""envelope"":$one}" } }
        @{ Name = 'a revision that stands there twice'; Body = { (ConvertTo-Json (New-Put 1 1) -Depth 5 -Compress).Replace('"revision":1', '"revision":1,"revision":1') } }
        @{ Name = 'half a surrogate pair in a name'; Body = { (ConvertTo-Json (New-Put 1 1 @{ unknown = 1 }) -Depth 5).Replace('"unknown"', '"\ud800"') } }
        @{ Name = 'half a surrogate pair in a longer name'; Body = { (ConvertTo-Json (New-Put 1 1 @{ unknown = 1 }) -Depth 5).Replace('"unknown"', "`"\ud800$('a' * 30)`"") } }
        @{ Name = 'half a surrogate pair in a name of an envelope'; Body = { (ConvertTo-Json (New-Put 1 1) -Depth 5).Replace('"revision"', "`"\ud800$('a' * 30)`":1,`"revision`"") } }
        @{ Name = 'an alsoKeep that is no list'; Body = { New-Put 1 1 @{ alsoKeep = New-Sent 1 0 } } }
        @{ Name = 'an alsoKeep with null in it'; Body = { New-Put 1 1 @{ alsoKeep = @($null) } } }
        @{ Name = 'an alsoKeep with a revision'; Body = { New-Put 1 1 @{ alsoKeep = @(New-Sent 1 1) } } }
        @{ Name = 'an alsoKeep of another item'; Body = { New-Put 1 1 @{ alsoKeep = @(New-Sent 2 0) } } }
        @{ Name = 'an alsoKeep whose second envelope is wrong'; Body = { New-Put 1 1 @{ alsoKeep = @((New-Sent 1 0), (New-Sent 1 0 -More @{ tag = 5 })) } } }
        @{ Name = 'fields in another case'; Body = { @{ ExpectedRevision = 0; Envelope = New-Sent 1 1 } } }
    ) {
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body (& $Body)) 400 'bad-request'
        Get-Stored history | Should -Be 0
    }
    It 'gives 403 for an envelope that names another device' {
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1 @{ envelope = New-Sent 1 1 -More @{ deviceId = New-Id 2 } })) 403 'forbidden'
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1 @{ alsoKeep = @(New-Sent 1 0 -More @{ deviceId = New-Id 2 }) })) 403 'forbidden'
        Get-Stored history | Should -Be 0
    }
    It 'takes a ciphertext of 72,000 bytes and gives 413 for one byte more' {
        (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1 @{ envelope = New-Sent 1 1 72000; alsoKeep = @(New-Sent 1 0 72000) })).Status | Should -Be 200
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body (New-Put 1 2 @{ envelope = New-Sent 1 2 72001 })) 413 'too-large'
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body (New-Put 1 2 @{ alsoKeep = @((New-Sent 1 0), (New-Sent 1 0 72001)) })) 413 'too-large'
        Get-Stored history | Should -Be 2
    }
    It 'takes a body of 1,048,576 bytes and gives 413 for one byte more' {
        $body = ConvertTo-Json (New-Put 1 1 @{ alsoKeep = @(foreach ($n in 1..10) { New-Sent 1 0 72000 }) }) -Depth 5 -Compress
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body $body.PadRight(1048577)) 413 'too-large'
        Get-Stored history | Should -Be 0
        (Send PUT (Get-ItemPath 1) -Body $body.PadRight(1048576)).Status | Should -Be 200
        Get-Stored history | Should -Be 11
    }
}

Describe 'POST /v2/items/:itemId/kept' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It 'adds to the history of an item, known or not, and changes no revision' {
        $put = New-Put 1 1
        (Send PUT (Get-ItemPath 1) -Body $put).Status | Should -Be 200
        $kept = @((New-Sent 1 0), (New-Sent 1 0 -More @{ updatedAt = 'x' }))
        $answer = Send POST (Get-ItemPath 1 '/kept') -Device 2 -Body @{ envelopes = $kept }
        $answer.Status | Should -Be 200
        $history = (Send GET (Get-ItemPath 1 '/history')).Json.entries
        $answer.Text | Should -BeExactly "{""entries"":[$($history[1].entry),$($history[2].entry)]}"
        Assert-Same $history[1].envelope $kept[0] 2
        Assert-Same (Send GET '/v2/items').Json.items[0] $put.envelope 1

        $answer = Send POST (Get-ItemPath 5 '/kept') -Body @{ envelopes = @(New-Sent 5 0) }
        $answer.Text | Should -Match '^\{"entries":\[\d+\]\}$'
        (Send GET '/v2/items').Json.items.Count | Should -Be 1
        (Send POST (Get-ItemPath 5 '/kept') -Body @{ envelopes = @() }).Text | Should -BeExactly '{"entries":[]}'
    }
    It 'gives 400 for <Name>' -ForEach @(
        @{ Name = 'no envelopes'; Body = { @{ } } }
        @{ Name = 'envelopes that are null'; Body = { @{ envelopes = $null } } }
        @{ Name = 'envelopes that are no list'; Body = { @{ envelopes = New-Sent 1 0 } } }
        @{ Name = 'a revision'; Body = { @{ envelopes = @((New-Sent 1 0), (New-Sent 1 1)) } } }
        @{ Name = 'another item'; Body = { @{ envelopes = @(New-Sent 2 0) } } }
        @{ Name = 'a number among the envelopes'; Body = { @{ envelopes = @((New-Sent 1 0), 5) } } }
        @{ Name = 'text that is no JSON'; Body = { 'made-up-value' } }
    ) {
        Assert-Answer (Send POST (Get-ItemPath 1 '/kept') -Body (& $Body)) 400 'bad-request'
        Get-Stored history | Should -Be 0
    }
    It 'gives 403 for another device and 413 above the limits' {
        Assert-Answer (Send POST (Get-ItemPath 1 '/kept') -Body @{ envelopes = @(New-Sent 1 0 -More @{ deviceId = New-Id 2 }) }) 403 'forbidden'
        Assert-Answer (Send POST (Get-ItemPath 1 '/kept') -Body @{ envelopes = @(New-Sent 1 0 72001) }) 413 'too-large'
        $body = ConvertTo-Json @{ envelopes = @(foreach ($n in 1..10) { New-Sent 1 0 72000 }) } -Depth 5 -Compress
        Assert-Answer (Send POST (Get-ItemPath 1 '/kept') -Body $body.PadRight(1048577)) 413 'too-large'
        Get-Stored history | Should -Be 0
        (Send POST (Get-ItemPath 1 '/kept') -Body $body.PadRight(1048576)).Status | Should -Be 200
    }
}

Describe 'Pages' {
    BeforeAll {
        function Read-Pages([string] $Path, [string] $Name, [scriptblock] $Between = {}) {
            $next = $null
            do {
                $answer = Send GET ($Path + ($null -ne $next ? "?after=$next" : ''))
                $answer.Status | Should -Be 200
                [System.Text.Encoding]::UTF8.GetByteCount($answer.Text) | Should -BeLessThan 1100000
                [pscustomobject]@{ Entries = $answer.Json.$Name; Bytes = $answer.Text.Length }
                $next = $answer.Json.next
                & $Between
            } while ($null -ne $next)
        }
    }
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It 'gives each item once and in order, also while another device writes' {
        $items = 40, 7, 33, 2, 25, 19, 8, 31, 12, 28, 5, 16, 38, 22, 10, 3, 36, 14, 27, 30, 21, 35, 1, 9, 24
        foreach ($item in $items) { (Send PUT (Get-ItemPath $item) -Body (New-Put $item 1 @{ envelope = New-Sent $item 1 71000 })).Status | Should -Be 200 }
        $script:revision = 1
        $pages = @(Read-Pages '/v2/items' items {
                $script:revision++
                (Send PUT (Get-ItemPath 1) -Device 2 -Body (New-Put 1 $script:revision)).Status | Should -Be 200
                (Send PUT (Get-ItemPath 40) -Device 2 -Body (New-Put 40 $script:revision @{ envelope = New-Sent 40 $script:revision 71000 })).Status | Should -Be 200
            })
        $pages.Count | Should -Be 3
        foreach ($page in $pages[0, 1]) { $page.Bytes | Should -BeGreaterThan 1000000 }
        $pages.Entries.itemId -join ' ' | Should -BeExactly (($items | Sort-Object | ForEach-Object { New-Id $_ 64 }) -join ' ')
        $pages[-1].Entries[-1].revision | Should -Be 3
    }
    It 'gives each entry of a history once and in order, also while another device writes' {
        (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1)).Status | Should -Be 200
        foreach ($n in 1..3) {
            (Send POST (Get-ItemPath 1 '/kept') -Body @{ envelopes = @(foreach ($m in 1..8) { New-Sent 1 0 71000 }) }).Status | Should -Be 200
            (Send POST (Get-ItemPath 2 '/kept') -Body @{ envelopes = @(New-Sent 2 0) }).Status | Should -Be 200
        }
        $expected = [string[]](Invoke-SqliteQuery -DataSource $server.Db -Query "SELECT entry FROM history WHERE item_id = '$(New-Id 1 64)' ORDER BY entry").entry
        $pages = @(Read-Pages (Get-ItemPath 1 '/history') entries { (Send POST (Get-ItemPath 1 '/kept') -Device 2 -Body @{ envelopes = @(New-Sent 1 0) }).Status | Should -Be 200 })
        $pages.Count | Should -Be 3
        $pages.Entries.entry -join ' ' | Should -BeLike "$($expected -join ' ') *"
        @($pages.Entries).Count | Should -Be 27
        $pages.Entries.envelope.itemId | Sort-Object -Unique | Should -BeExactly (New-Id 1 64)
    }
    It 'gives an empty list for an item that the server does not know' {
        (Send GET (Get-ItemPath 9 '/history')).Text | Should -BeExactly '{"entries":[],"next":null}'
    }
    It 'gives 400 for <Path>' -ForEach $(
        $id = '0' * 63 + '1'
        foreach ($after in '?after=', '?after=x', '?after=%ud800', "?after=$('A' * 64)", "?after=$id%0A", "?after=$id%00", "?after=$id&after=$id", "?after=$id&After=$id", '?after=1.0') { @{ Path = "/v2/items$after" } }
        foreach ($after in '?after=', '?after=0', '?after=-1', '?after=1%0A', '?after=9223372036854775808', "?after=$id", '?after=1&after=1') { @{ Path = "/v2/items/$id/history$after" } }
    ) { Assert-Answer (Send GET $Path) 400 'bad-request' }
    It 'ignores what else stands in a query' {
        foreach ($query in '?', '?x', '?x=1&x=2&&=', '?%zz=%zz') { (Send GET "/v2/items$query").Status | Should -Be 200 }
    }
    It 'gives an answer of 4 MB at most for the largest entries' {
        foreach ($n in 1..2) { (Send POST (Get-ItemPath 1 '/kept') -Body @{ envelopes = @(foreach ($m in 1..10) { New-Sent 1 0 72000 }) }).Status | Should -Be 200 }
        (Send GET (Get-ItemPath 1 '/history')).Text.Length | Should -BeLessThan 4000000
    }
}

Describe 'A device without room' {
    BeforeAll { if (-not $noLibrary) { $small = Wait-Server (Start-Server @{ RoomBytes = 2000; RoomItems = 1 }) } }
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $small }
    }
    AfterAll { if ($small) { Stop-Server $small } }
    It 'gets 507 for more bytes on both routes, and another device still stores' {
        $server = $small
        (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1)).Status | Should -Be 200
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body (New-Put 1 2 @{ envelope = New-Sent 1 2 2000 })) 507 'no-room'
        Assert-Answer (Send POST (Get-ItemPath 1 '/kept') -Body @{ envelopes = @(New-Sent 1 0 2000) }) 507 'no-room'
        Get-Stored history | Should -Be 1
        (Send POST (Get-ItemPath 1 '/kept') -Device 2 -Body @{ envelopes = @(New-Sent 1 0) }).Status | Should -Be 200
    }
    It 'gets 507 for one more new item, and 409 comes before it' {
        $server = $small
        (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1)).Status | Should -Be 200
        Assert-Answer (Send PUT (Get-ItemPath 2) -Body (New-Put 2 1)) 507 'no-room'
        (Send PUT (Get-ItemPath 2) -Body (New-Put 2 5)).Status | Should -Be 409
        (Send PUT (Get-ItemPath 1) -Body (New-Put 1 2)).Status | Should -Be 200
    }
    It 'gives its port free when it is killed, for the next one that starts' {
        Stop-Server $small
        $next = Wait-Server (Start-Server -Port $small.Port)
        try { (Send GET '/v2/health' -To $next).Status | Should -Be 200 } finally { Stop-Server $next }
    }
}

Describe 'The order of the checks' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It '401 and 429 before 403 stopped' {
        # The token of a member that a list removed while it was stopped.
        Stop-Device 3 1
        Invoke-SqliteQuery -DataSource $server.Db -Query "DELETE FROM members WHERE device_id = '$(New-Id 3)'"
        foreach ($n in 1..10) { Assert-Answer (Send GET '/v2/items' -Device 3) 401 'unauthorized' }
        Assert-Answer (Send GET '/v2/items' -Device 3) 429 'too-many-failures'
    }
    It '401 before 413' { Assert-Answer (Send PUT (Get-ItemPath 1) -Device 9 -Body ('x' * 1048577)) 401 'unauthorized' }
    It '403 stopped before 413' {
        Stop-Device 2 1
        Assert-Answer (Send PUT (Get-ItemPath 1) -Device 2 -Body ('x' * 1048577)) 403 'stopped'
    }
    It '413 before 400, for a body and for a ciphertext' {
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body ('x' * 1048577)) 413 'too-large'
        Assert-Answer (Send PUT "/v2/items/$('A' * 64)" -Body @{ expectedRevision = 'x'; envelope = New-Sent 1 1 72001 }) 413 'too-large'
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body (New-Put 1 1 @{ envelope = 5; alsoKeep = @(5, (New-Sent 2 7 72001)) })) 413 'too-large'
        Assert-Answer (Send POST "/v2/items/$('A' * 64)/kept" -Body @{ envelopes = @(5, (New-Sent 1 0 72001)) }) 413 'too-large'
    }
    It '400 before 403 forbidden' {
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body @{ expectedRevision = 5; envelope = New-Sent 1 1 -More @{ deviceId = New-Id 2 } }) 400 'bad-request'
        Assert-Answer (Send POST (Get-ItemPath 1 '/kept') -Body @{ envelopes = @((New-Sent 1 0 -More @{ deviceId = New-Id 2 }), (New-Sent 1 1)) }) 400 'bad-request'
    }
    It '403 forbidden before 409' {
        Assert-Answer (Send PUT (Get-ItemPath 1) -Body (New-Put 1 5 @{ envelope = New-Sent 1 5 -More @{ deviceId = New-Id 2 } })) 403 'forbidden'
    }
}

Describe 'The log' {
    BeforeAll {
        if (-not $noLibrary) { $other = Wait-Server (Start-Server @{ LogBytes = 3000 }) }
        # The log's class alone, without Pode.
        $source = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'server' 'Gate.cs')
        $class = [regex]::Match($source, '(?ms)^    public sealed class Log\r?\n    \{.*?^    \}').Value
        if (-not ('Strongbox.Test.Log' -as [type])) { Add-Type -TypeDefinition "using System; using System.IO; using System.Text; namespace Strongbox.Test { $class }" }
    }
    AfterAll { if ($other) { Stop-Server $other } }
    It 'stays under the limit that the server was given' {
        Assert-Library
        foreach ($n in 1..100) { (Send GET '/v2/health' -To $other).Status | Should -Be 200 }
        (Get-Item -LiteralPath $other.Log).Length | Should -BeLessOrEqual 3000
        (Get-Item -LiteralPath $other.Log).Length | Should -BeGreaterThan 2000
    }
    It 'holds no token, value or path of a request, and no file or output does' {
        Assert-Library
        $server = $other
        Reset-Server $server
        $marks = [ordered]@{
            token = 'made-up-token-' + 'q' * 20; admin = $adminToken; member = New-Token 1; value = 'made-up-value-' + 'w' * 20; item = New-Id 77 64
        }
        Send GET '/v2/items' -Token $marks.token | Out-Null
        Send GET '/v2/items' -Token $marks.admin | Out-Null
        Send GET "/v2/$($marks.value)?after=$($marks.value)" | Out-Null
        Send GET "/v2/items?after=$($marks.value)" -Headers @{ 'CF-Connecting-IP' = $marks.value; Cookie = $marks.value } | Out-Null
        Send PUT (Get-ItemPath 77) -Body $marks.value | Out-Null
        Send PUT (Get-ItemPath 77) -Body @{ expectedRevision = $marks.value; envelope = $marks.value } | Out-Null
        Send-Text "$($marks.value)`r`n`r`n" | Out-Null
        Send-Text "$($marks.value) / HTTP/1.1`r`n`r`n" | Out-Null
        Invoke-SqliteQuery -DataSource $server.Db -Query 'ALTER TABLE history RENAME TO elsewhere'
        Send PUT (Get-ItemPath 77) -Body (New-Put 77 1) | Out-Null
        Get-Content -Raw -LiteralPath $server.Log | Should -BeLike '*PUT /v2/items/:itemId 500*'
        Stop-Server $server
        $files = Get-ChildItem -LiteralPath $server.Folder -Recurse -File | ForEach-Object { [System.Text.Encoding]::Latin1.GetString([System.IO.File]::ReadAllBytes($_.FullName)) }
        $all = ($files -join "`n") + $server.Out + $server.Rest.Result + $server.Error.Result
        foreach ($name in $marks.Keys) { $all.Contains($marks[$name]) | Should -BeFalse -Because "the $name stands somewhere" }
        (Get-Item -LiteralPath $server.Log).Length | Should -BeLessOrEqual 3000
    }
    It 'stays under its limit after 100,000 lines from two threads, and keeps the newest' {
        $path = Join-Path $TestDrive 'big.log'
        $log = [Strongbox.Test.Log]::new($path, 50000)
        $write = { param($Log, $Path, $Side) $most = 0; foreach ($n in 1..50000) { $Log.Write("line $Side $n"); if ($n % 100 -eq 0) { $most = [Math]::Max($most, ([System.IO.FileInfo]::new($Path)).Length) } }; $most }
        $jobs = foreach ($side in 'a', 'b') { Start-ThreadJob $write -ArgumentList $log, $path, $side }
        ($jobs | Receive-Job -Wait -AutoRemoveJob | Measure-Object -Maximum).Maximum | Should -BeLessOrEqual 50000
        $lines = Get-Content -LiteralPath $path
        (Get-Item -LiteralPath $path).Length | Should -BeGreaterThan 40000
        $lines | Should -Match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ line [ab] \d+$'
        $lines[-1] | Should -BeLike '*50000'
        $log.Write('x' * 60000)
        @(Get-Content -LiteralPath $path)[-1] | Should -BeLike '*50000'
        $log.Write("two`r`nlines")
        @(Get-Content -LiteralPath $path)[-1] | Should -BeLike '*Z two  lines'
        (Get-Item -LiteralPath $path).Length | Should -BeLessOrEqual 50000
    }
}
