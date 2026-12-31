# A real sync server on a spare port and requests to it, for the tests over HTTP. The caller sets $repoRoot and imports
# the server's module, whose storage functions write into the database as another process would.

$startScript = Join-Path $repoRoot 'server' 'Start-StrongboxSyncServer.ps1'
$fixture = Join-Path $PSScriptRoot 'SyncStore.ps1'
. $fixture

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

function Set-Clock($Server, [string] $Time) { [System.IO.File]::WriteAllText($Server.ClockFile, $Time) }
function Clear-Server($Server) {
    # An empty database, without a list, and the clock at its start.
    Set-Clock $Server '2030-01-05T09:30:01Z'
    foreach ($table in 'items', 'history', 'conflicts', 'room', 'list', 'members', 'stops', 'invites', 'joins', 'health', 'failures') {
        Invoke-SqliteQuery -DataSource $Server.Db -Query "DELETE FROM $table"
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

function Get-Stored([string] $Table) { [long](Invoke-SqliteQuery -DataSource $server.Db -Query "SELECT count(*) AS n FROM $Table").n }
function Assert-Answer($Answer, [int] $Status, [string] $Word) {
    "$($Answer.Status) $($Answer.Text)" | Should -BeExactly "$Status {""error"":""$Word""}"
    $Answer.Type | Should -BeExactly 'application/json'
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

function Assert-Library {
    if ($noLibrary) { Set-ItResult -Skipped -Because 'the server needs libsqlite3, and this Windows has no SQLite of its own' }
}
