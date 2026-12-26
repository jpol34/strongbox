#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeDiscovery {
    $script:actions = 'list', 'reveal', 'copy', 'save', 'remove'
}

BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:savedHome = $env:STRONGBOX_HOME
    $script:token = 'made-up-token'
    $script:started = [Collections.Generic.List[Diagnostics.Process]]::new()
    Import-Module (Join-Path $script:root 'Strongbox' 'Strongbox.psd1') -Force

    # The servers run a copy of the page and the module, whose clipboard is a file. The clearing takes over these two
    # functions, so it never reaches the real clipboard either.
    $script:tree = Join-Path $TestDrive 'tree'
    foreach ($folder in 'ui', 'Strongbox') { Copy-Item -LiteralPath (Join-Path $script:root $folder) -Destination (Join-Path $script:tree $folder) -Recurse }
    Add-Content -LiteralPath (Join-Path $script:tree 'Strongbox' 'Private' 'Clipboard.ps1') -Value @'

function Set-StrongboxClipboardWindows { throw 'The real clipboard is out of bounds.' }
function Set-StrongboxClipboard { param([string] $Value, [switch] $MarksRequired) [IO.File]::WriteAllText($env:TEST_CLIPBOARD, $Value) }
function Get-StrongboxClipboard { [IO.File]::ReadAllText($env:TEST_CLIPBOARD) }
'@
    # A fault that no action of the module is known to have.
    Add-Content -LiteralPath (Join-Path $script:tree 'Strongbox' 'Private' 'Page.ps1') -Value @'

$script:RealPageAction = ${function:Invoke-StrongboxPageAction}
function Invoke-StrongboxPageAction {
    param($Action, $Name, $Body)
    if ($Body.owner -eq 'FAULT') { throw "fault with $($Body.value)" }
    & $script:RealPageAction -Action $Action -Name $Name -Body $Body
}
'@
    $script:script = Join-Path $script:tree 'ui' 'Start-StrongboxUi.ps1'
    $script:finder = Join-Path $script:tree 'ui' 'Get-StrongboxPageServer.ps1'

    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function Get-FreePort {
        $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $probe.Start()
        try { $probe.LocalEndpoint.Port } finally { $probe.Stop() }
    }
    function New-Home {
        # A throwaway home with a store and the hash of the made-up token.
        $folder = New-Folder
        $env:STRONGBOX_HOME = $folder
        InModuleScope Strongbox { Initialize-StrongboxStore }
        Set-Token $folder
        $folder
    }
    function Set-Token([string] $At) {
        $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($script:token)))
        [IO.File]::WriteAllText((Join-Path $At 'page-token.json'), (@{ hash = $hash; made = '2026-01-01T00:00:00Z' } | ConvertTo-Json))
    }
    function Start-Pwsh {
        # Starts a hidden pwsh that the end of this file stops, whatever happens.
        param([string[]] $Arguments, [hashtable] $Environment = @{})
        $out = New-Folder
        [IO.File]::WriteAllText((Join-Path $out 'in'), '')
        $process = Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -ArgumentList (@('-NoProfile') + $Arguments) -Environment $Environment -WindowStyle Hidden -PassThru `
            -RedirectStandardInput (Join-Path $out 'in') -RedirectStandardOutput (Join-Path $out 'out') -RedirectStandardError (Join-Path $out 'err')
        # Without its handle, .NET cannot give the exit code later.
        $null = $process.Handle
        $script:started.Add($process)
        [pscustomobject]@{ Process = $process; Out = Join-Path $out 'out'; Err = Join-Path $out 'err' }
    }
    function Read-Shared([string] $Path) {
        # Reads a file that another process has open, and does not stand in its way.
        $stream = [IO.FileStream]::new($Path, 'Open', 'Read', 'ReadWrite, Delete')
        try { [IO.StreamReader]::new($stream).ReadToEnd() } finally { $stream.Dispose() }
    }
    function Wait-Until([scriptblock] $Condition, [double] $Seconds) {
        $end = [datetime]::UtcNow.AddSeconds($Seconds)
        while (-not (& $Condition)) {
            if ([datetime]::UtcNow -gt $end) { return $false }
            Start-Sleep -Milliseconds 100
        }
        $true
    }
    function Start-Server {
        param([string] $At = (New-Home))
        $port = Get-FreePort
        $clip = Join-Path (New-Folder) 'clipboard'
        [IO.File]::WriteAllText($clip, 'something else')
        $server = Start-Pwsh -Arguments '-File', "`"$script:script`"", '-HostName', 'page.invalid', '-Port', $port -Environment @{ STRONGBOX_HOME = $At; TEST_CLIPBOARD = $clip }
        $server | Add-Member -NotePropertyMembers @{ Port = $port; Home = $At; Clip = $clip }
        $up = Wait-Until -Seconds 90 {
            if ($server.Process.HasExited) { throw "The server ended: $(Read-Shared $server.Out) $(Read-Shared $server.Err)" }
            # A request sent while the server starts can wait until it is up, so each try is short.
            $brief = [Threading.CancellationTokenSource]::new(2000)
            try { $script:client.GetAsync("http://127.0.0.1:$port/", $brief.Token).GetAwaiter().GetResult().Dispose(); $true } catch { $false } finally { $brief.Dispose() }
        }
        if (-not $up) { throw "The server did not answer: $(Read-Shared $server.Out) $(Read-Shared $server.Err)" }
        $server
    }
    function Stop-Server($Server) {
        # The ordinary stop.
        $signal = [Threading.EventWaitHandle]::OpenExisting("Local\StrongboxPage-$($Server.Process.Id)")
        try { $null = $signal.Set() } finally { $signal.Dispose() }
        $Server.Process.WaitForExit(60000) | Should -BeTrue
    }
    function Send-Request {
        param($Server, [string] $Path, [string] $Method = 'POST', [string] $Text, [string] $Type = 'application/json', [hashtable] $Headers = @{ Authorization = "Bearer $script:token" })
        $request = [Net.Http.HttpRequestMessage]::new($Method, "http://127.0.0.1:$($Server.Port)$Path")
        try {
            if ($Text) { $request.Content = [Net.Http.StringContent]::new($Text, [Text.Encoding]::UTF8, $Type) }
            foreach ($name in $Headers.Keys) { $null = $request.Headers.TryAddWithoutValidation($name, [string]$Headers[$name]) }
            $answer = $script:client.SendAsync($request).GetAwaiter().GetResult()
            try {
                $body = $answer.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                $json = $null
                if ("$($answer.Content.Headers.ContentType)" -like 'application/json*') { $json = ConvertFrom-Json $body -DateKind String -NoEnumerate }
                [pscustomobject]@{ Status = [int]$answer.StatusCode; Text = $body; Json = $json; Headers = $answer.Headers.ToString() }
            } finally { $answer.Dispose() }
        } finally { $request.Dispose() }
    }
    function Get-SocketAnswer {
        # The head of the answer to a request that asks for a websocket, sent as a stranger's page would, without the token.
        param($Server, [string] $Path, [string] $Method = 'GET', [string[]] $Ask = @('Upgrade: websocket', 'Connection: Upgrade'))
        $lines = @("$Method $Path HTTP/1.1", "Host: 127.0.0.1:$($Server.Port)", 'Origin: https://example.invalid', 'Content-Length: 0') + $Ask +
            @('Sec-WebSocket-Version: 13', 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==', '', '')
        $connection = [Net.Sockets.TcpClient]::new('127.0.0.1', $Server.Port)
        try {
            $stream = $connection.GetStream()
            $stream.ReadTimeout = 20000
            $stream.Write([Text.Encoding]::ASCII.GetBytes($lines -join "`r`n"))
            $reader = [IO.StreamReader]::new($stream)
            $(while ($line = $reader.ReadLine()) { $line }) -join "`n"
        } finally { $connection.Dispose() }
    }
    function Assert-NoSocket($Server) {
        # Each gets the answer it would get without asking for a websocket.
        foreach ($case in @(
                @{ Path = '/'; Status = 200 }
                @{ Path = '/app.js'; Status = 200 }
                @{ Path = '/nothing'; Status = 404 }
                @{ Path = '/api/page/list'; Status = 405 }
                @{ Path = '/api/page/reveal'; Method = 'POST'; Status = 403 }
                @{ Path = '/api/secrets'; Status = 403 }
                @{ Path = '/api/secrets'; Ask = @(); Status = 403 }
            )) {
            $status = $case.Status
            $case.Remove('Status')
            $head = Get-SocketAnswer $Server @case
            $head | Should -Match "\AHTTP/1\.1 $status " -Because "$($case.Method) $($case.Path)"
            $head | Should -Not -Match 'Sec-WebSocket|X-Pode-Signal'
        }
    }
    function Invoke-Page([string] $Action, $Body = @{}) { Send-Request $script:server "/api/page/$Action" -Text ($Body | ConvertTo-Json) }
    function Save([string] $Name, [string] $Value) {
        $env:STRONGBOX_HOME = $script:server.Home
        InModuleScope Strongbox -Parameters @{ N = $Name; V = $Value } { Save-StrongboxRecord -Name $N -Value $V }
    }
    function Get-State {
        # Every file of the home, logs included, with its content.
        Get-ChildItem -LiteralPath $script:server.Home -Recurse -File | Sort-Object FullName | ForEach-Object { "$($_.FullName) $((Get-FileHash -LiteralPath $_.FullName).Hash)" }
    }

    $handler = [Net.Http.SocketsHttpHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $script:client = [Net.Http.HttpClient]::new($handler)
}

AfterAll {
    foreach ($process in $script:started) {
        if (-not $process.HasExited) { $process.Kill(); $null = $process.WaitForExit(10000) }
        $process.Dispose()
    }
    if ($script:client) { $script:client.Dispose() }
    $env:STRONGBOX_HOME = $script:savedHome
    Remove-Module Strongbox -Force
}

Describe 'A running page server' {
    BeforeAll { $script:server = Start-Server }

    It 'saves, lists, reveals and removes a project''s secret with quotes, line breaks and other letters' {
        $value = "made-up `"quoted`"`r`nsecond 'line' caf$([char]0xE9) $([char]::ConvertFromUtf32(0x1F511))"
        $saved = Invoke-Page save @{ name = 'X::owner/repo'; mode = 'add'; value = $value; purpose = "caf$([char]0xE9)" }
        $saved.Status | Should -Be 200
        $saved.Json.name | Should -BeExactly 'X::owner/repo'

        $list = Invoke-Page list
        $list.Status | Should -Be 200
        $list.Headers | Should -Match 'no-store'
        $list.Text | Should -Not -Match 'made-up'
        $list.Json.secrets -is [array] | Should -BeTrue
        $row = $list.Json.secrets | Where-Object { $_.name -ceq 'X::owner/repo' }
        $row.project | Should -BeExactly 'owner/repo'
        $row.purpose | Should -BeExactly "caf$([char]0xE9)"

        $shown = Invoke-Page reveal @{ name = 'X::owner/repo' }
        $shown.Status | Should -Be 200
        [string]::Equals($shown.Json.value, $value, 'Ordinal') | Should -BeTrue
        $line = [IO.File]::ReadAllLines((Join-Path $script:server.Home 'reads.log'))[-1] | ConvertFrom-Json
        $line.name | Should -BeExactly 'X::owner/repo'
        $line.use | Should -BeExactly 'page'

        (Invoke-Page remove @{ name = 'X::owner/repo' }).Status | Should -Be 200
        $gone = Invoke-Page reveal @{ name = 'X::owner/repo' }
        $gone.Status | Should -Be 404
        $gone.Json.error | Should -Match "'X::owner/repo' was not found"
    }

    It 'keeps text that looks like a date as it was sent' {
        (Invoke-Page save @{ name = 'DATE'; mode = 'add'; value = '2026-01-02T03:04:05Z' }).Status | Should -Be 200
        (Invoke-Page reveal @{ name = 'DATE' }).Json.value | Should -BeExactly '2026-01-02T03:04:05Z'
    }

    It 'serves the page''s own files without the token, and no other file' {
        $page = Send-Request $script:server '/' -Method GET -Headers @{}
        $page.Status | Should -Be 200
        $page.Text | Should -Match '<html'
        $page.Headers | Should -Match 'X-Content-Type-Options: nosniff'
        $page.Headers | Should -Match "Content-Security-Policy: default-src 'self'"
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:tree 'ui' 'public') -File) {
            $served = Send-Request $script:server "/$($file.Name)" -Method GET -Headers @{}
            $served.Status | Should -Be 200
            $served.Text | Should -BeExactly ([IO.File]::ReadAllText($file.FullName))
        }
        $drive = [uri]::EscapeDataString((Join-Path $script:tree 'ui' 'Start-StrongboxUi.ps1'))
        foreach ($path in '/Start-StrongboxUi.ps1', '/%2e%2e/Start-StrongboxUi.ps1', '/..%5cStart-StrongboxUi.ps1', '/..%2fStart-StrongboxUi.ps1',
            '/%2e%2e%5cStart-StrongboxUi.ps1', '/x%5c..%5c..%5cStart-StrongboxUi.ps1', '/..%5c..%5cStrongbox%5cStrongbox.psm1', '/public%5c..%5c..%5cStart-StrongboxUi.ps1', "/$drive") {
            $other = Send-Request $script:server $path -Method GET -Headers @{}
            $other.Status | Should -Be 404 -Because $path
            # The error page is Pode's own, so its name alone shows nothing.
            $other.Text | Should -Not -Match 'Start-PodeServer'
        }
    }

    It 'opens no websocket for a stranger''s page' { Assert-NoSocket $script:server }

    It 'listens on 127.0.0.1 only' {
        $listening = @(Get-NetTCPConnection -State Listen -OwningProcess $script:server.Process.Id)
        $listening | Should -HaveCount 1
        $listening[0].LocalAddress | Should -Be '127.0.0.1'
        $listening[0].LocalPort | Should -Be $script:server.Port
    }

    Context 'with a store that no request can read' {
        BeforeAll {
            Save 'KEY' 'made-up'
            $script:store = Join-Path $script:server.Home 'store'
            [IO.Directory]::Move($script:store, "$script:store-away")
            $script:before = Get-State
        }
        AfterAll { [IO.Directory]::Move("$script:store-away", $script:store) }

        It 'refuses <Action> without looking at the store' -ForEach @(foreach ($action in $script:actions) { @{ Action = $action } }) {
            $good = "Bearer $script:token"
            $cases = @(
                @{ Status = 401; Headers = @{} }
                @{ Status = 401; Headers = @{ Authorization = 'Bearer wrong' } }
                @{ Status = 401; Headers = @{ Authorization = $script:token } }
                @{ Status = 403; Headers = @{ Authorization = $good; Origin = 'https://example.invalid' } }
                @{ Status = 403; Headers = @{ Authorization = $good; Origin = 'http://127.0.0.1.example.invalid' } }
                @{ Status = 403; Headers = @{ Authorization = $good; Origin = 'null' } }
                @{ Status = 403; Headers = @{ Authorization = $good; Host = 'example.invalid' } }
            )
            $text = @{ name = 'KEY'; mode = 'edit'; value = 'made-up' } | ConvertTo-Json
            foreach ($case in $cases) {
                $answer = Send-Request $script:server "/api/page/$Action" -Text $text -Headers $case.Headers
                $answer.Status | Should -Be $case.Status
                @($answer.Json.PSObject.Properties.Name) | Should -Be @('error')
                $answer.Json.error | Should -Not -Match 'does not exist'
            }
            # A request that is let through does look, and says what it found.
            $let = Send-Request $script:server "/api/page/$Action" -Text $text -Headers @{ Authorization = $good; Origin = "http://page.invalid:$($script:server.Port)"; Host = 'page.invalid' }
            $let.Status | Should -Be 500
            $let.Json.error | Should -Match 'does not exist'
            Get-State | Should -Be $script:before
        }

        It 'refuses another spelling of the address: <Path>' -ForEach @(@{ Path = '//api/page/list' }, @{ Path = '/API/Page/List' }, @{ Path = '/api/page/list/' }, @{ Path = '/api/page%2Flist' }, @{ Path = '/x/../api/page/list' }) {
            (Send-Request $script:server $Path -Text '{}' -Headers @{}).Status | Should -BeIn 401, 404
        }
    }

    It 'refuses the token when its file is <Case>' -ForEach @(
        @{ Case = 'absent'; Break = { param($Path) [IO.File]::Delete($Path) }; Status = 401; Pattern = 'strongbox serve token' }
        @{ Case = 'damaged'; Break = { param($Path) [IO.File]::WriteAllText($Path, '{') }; Status = 401; Pattern = 'strongbox serve token' }
        @{ Case = 'held by another program'; Break = { param($Path) $script:held = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None') }; Status = 500; Pattern = 'cannot be opened' }
    ) {
        $script:held = $null
        try {
            & $Break (Join-Path $script:server.Home 'page-token.json')
            $answer = Invoke-Page list
        } finally {
            if ($script:held) { $script:held.Dispose() }
            Set-Token $script:server.Home
        }
        $answer.Status | Should -Be $Status
        $answer.Json.error | Should -Match $Pattern
        (Invoke-Page list).Status | Should -Be 200
    }

    It 'lists a target whose record is damaged as unknown, and tells two projects'' targets of one name apart' {
        Save 'SENT' 'made-up'
        InModuleScope Strongbox {
            foreach ($project in 'owner/repo', 'owner/other') { Save-StrongboxSent -Project $project -Target api -Place 'host:path' -Records @(Get-StrongboxRecord -Name SENT) -State sent }
            [IO.File]::WriteAllText((Get-StrongboxSentPath -Project 'owner/other' -Target api -StoreHome (Get-StrongboxHome)), '{')
        }
        $row = (Invoke-Page list).Json.secrets | Where-Object { $_.name -ceq 'SENT' }
        $row.targets | Should -HaveCount 2
        $row.targets.name | Should -Be @('api', 'api')
        ($row.targets | Where-Object project -CEQ 'owner/repo').unknown | Should -BeExactly $false
        ($row.targets | Where-Object project -CEQ 'owner/other').unknown | Should -BeExactly $true
    }

    It 'gives an old page the sentence where it shows it, and touches nothing: <Method> <Path>' -ForEach @(
        @{ Method = 'GET'; Path = '/api/secrets'; Status = 200; Shown = { param($Json) , $Json | Should -BeOfType [array]; $Json | Should -HaveCount 1; $Json[0].name } }
        @{ Method = 'GET'; Path = '/api/secrets/tools.OLD/reveal'; Status = 200; Shown = { param($Json) $Json.value } }
        @{ Method = 'POST'; Path = '/api/secrets'; Status = 410; Shown = { param($Json) $Json.error } }
        @{ Method = 'DELETE'; Path = '/api/secrets/tools.OLD'; Status = 410; Shown = { param($Json) $Json.error } }
    ) {
        if (-not (Test-Path -LiteralPath (Join-Path $script:server.Home 'store' '*OLD*'))) { Save 'tools.OLD' 'made-up' }
        $before = Get-State
        $text = $Method -eq 'POST' ? '{ "name": "tools.OLD", "value": "made-up-2", "usedBy": [], "rotationDays": null }' : ''
        foreach ($headers in @{}, @{ Authorization = 'Bearer old' }) {
            $answer = Send-Request $script:server $Path -Method $Method -Text $text -Headers $headers
            $answer.Status | Should -Be $Status
            & $Shown $answer.Json | Should -BeExactly 'This page is from before the switch. Press Ctrl+F5.'
        }
        (Send-Request $script:server $Path -Method $Method -Text $text -Headers @{ Origin = 'https://example.invalid' }).Status | Should -Be 403
        Get-State | Should -Be $before
    }

    It 'knows the installed version of Pode' {
        # With another one the start takes several times as long, and 'serve start' waits ten seconds.
        $text = [IO.File]::ReadAllText($script:script)
        $text | Should -Match "'$([regex]::Escape((Get-Module Pode -ListAvailable | Sort-Object Version | Select-Object -Last 1).Version))'"
    }

    It 'answers a failure in a route with a fixed text' {
        $answer = Invoke-Page save @{ name = 'KEY2'; mode = 'add'; value = 'made-up'; owner = 'FAULT' }
        $answer.Status | Should -Be 500
        $answer.Text | Should -BeExactly '{"error":"The web page could not do this."}'
    }

    It 'quotes nothing of a request that cannot be read' {
        $answer = Send-Request $script:server '/api/page/save' -Text '{ "name": "KEY3", "value": made-up }'
        $answer.Status | Should -Be 500
        $answer.Text | Should -BeExactly '{"error":"The web page could not do this."}'
    }

    It 'never writes a value to its output' {
        "$(Read-Shared $script:server.Out) $(Read-Shared $script:server.Err)" | Should -Not -Match 'made-up'
    }

    It 'is found by its script name, and other listeners are not' {
        . $script:finder
        $port = Get-FreePort
        $other = Start-Pwsh -Arguments '-Command', "`$l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $port); `$l.Start(); [Threading.Thread]::Sleep(-1)"
        Wait-Until -Seconds 60 { Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue } | Should -BeTrue

        $all = @(Get-StrongboxPageServer)
        $all.Process.Id | Should -Contain $script:server.Process.Id
        $all.Process.Id | Should -Not -Contain $other.Process.Id
        $found = @(Get-StrongboxPageServer -Port $port, $script:server.Port)
        $found | Should -HaveCount 1
        $found[0].Process.Id | Should -Be $script:server.Process.Id
        $found[0].Port | Should -Be $script:server.Port
        $found[0].Address | Should -Be '127.0.0.1'
        Get-StrongboxPageServer -Port $port | Should -BeNullOrEmpty

        # Another server on another port: each is returned for its own port only.
        $second = Start-Server
        @(Get-StrongboxPageServer -Port $second.Port).Process.Id | Should -Be $second.Process.Id
        @(Get-StrongboxPageServer -Port $script:server.Port).Process.Id | Should -Be $script:server.Process.Id
        @(Get-StrongboxPageServer).Process.Id | Should -Contain $second.Process.Id
        Stop-Server $second

        # The port is held by something else: named, and left alone.
        $refused = Start-Pwsh -Arguments '-File', "`"$script:script`"", '-HostName', 'page.invalid', '-Port', $port -Environment @{ STRONGBOX_HOME = $script:server.Home }
        $refused.Process.WaitForExit(60000) | Should -BeTrue
        $refused.Process.ExitCode | Should -Be 1
        Read-Shared $refused.Err | Should -Match "port $port is held by pwsh \(PID $($other.Process.Id)\)"
        $other.Process.HasExited | Should -BeFalse
    }

    It 'is not started twice on one port' {
        $again = Start-Pwsh -Arguments '-File', "`"$script:script`"", '-HostName', 'page.invalid', '-Port', $script:server.Port -Environment @{ STRONGBOX_HOME = $script:server.Home }
        $again.Process.WaitForExit(60000) | Should -BeTrue
        $again.Process.ExitCode | Should -Be 0
        Read-Shared $again.Out | Should -Match "already running.*PID $($script:server.Process.Id)"
        (Invoke-Page list).Status | Should -Be 200
    }

    It 'copies a value, gives none to the browser, and clears the clipboard 30 seconds after the last copy' {
        Save 'COPY' 'made-up-copy'
        $first = Invoke-Page copy @{ name = 'COPY' }
        $first.Status | Should -Be 200
        $first.Text | Should -BeExactly '{"name":"COPY"}'
        Read-Shared $script:server.Clip | Should -BeExactly 'made-up-copy'
        Start-Sleep -Seconds 8
        $before = [datetime]::UtcNow
        (Invoke-Page copy @{ name = 'COPY' }).Status | Should -Be 200
        $after = [datetime]::UtcNow
        Wait-Until -Seconds 60 { -not (Read-Shared $script:server.Clip) } | Should -BeTrue
        $cleared = [datetime]::UtcNow
        ($cleared - $before).TotalSeconds | Should -BeGreaterThan 29.5
        ($cleared - $after).TotalSeconds | Should -BeLessThan 36
        (Invoke-Page list).Status | Should -Be 200
    }
}

Describe 'The endpoints of the page server' {
    # The HTTPS one and the one on port 80 need a certificate and fixed ports, so the script's own lines run against
    # stand-ins for Pode's commands.
    BeforeAll {
        $tree = [Management.Automation.Language.Parser]::ParseFile($script:script, [ref] $null, [ref] $null)
        $block = $tree.Find({ param($Node) $Node -is [Management.Automation.Language.AssignmentStatementAst] -and $Node.Left.Extent.Text -eq '$server' }, $true).
            Find({ param($Node) $Node -is [Management.Automation.Language.ScriptBlockExpressionAst] }, $true).ScriptBlock
        $statements = $block.EndBlock.Statements.Extent.Text
        $last = @($statements -match 'Add-PodeEndpoint')[-1]
        $script:lines = [scriptblock]::Create($statements[0..[array]::IndexOf($statements, $last)] -join "`n")
        function Set-PodeState { }
        function Add-PodeRoute { }
    }

    It 'open no websocket by themselves: <Protocol>' -ForEach @(@{ Protocol = 'Https'; Names = 'main', 'redirect' }, @{ Protocol = 'Http'; Names = , 'main' }) {
        function Add-PodeEndpoint {
            param($Address, $Port, $Protocol, $Name, $CertificateThumbprint, $CertificateStoreName, $CertificateStoreLocation, [switch] $NoAutoUpgradeWebSockets)
            [pscustomobject]@{ Name = $Name; At = $Address; Off = [bool]$NoAutoUpgradeWebSockets }
        }
        $page = @{ Protocol = $Protocol; Port = 1; Thumbprint = 'made-up'; Redirect = $Protocol -eq 'Https' }
        $made = @(& $script:lines)
        $made.Name | Should -Be $Names
        $made.At | Select-Object -Unique | Should -Be '127.0.0.1'
        $made.Off | Select-Object -Unique | Should -BeExactly $true
    }

    It 'are made by a Pode from before 2.13 too, which has no such switch' {
        function Add-PodeEndpoint {
            [CmdletBinding()]
            param($Address, $Port, $Protocol, $Name, $CertificateThumbprint, $CertificateStoreName, $CertificateStoreLocation)
            $Name
        }
        $page = @{ Protocol = 'Https'; Port = 1; Thumbprint = 'made-up'; Redirect = $true }
        & $script:lines | Should -Be @('main', 'redirect')
    }
}

Describe 'An ordinary stop soon after a copy' {
    It 'ends the server, and the clipboard <Case>' -ForEach @(
        @{ Case = 'is empty'; Later = $null; Left = '' }
        @{ Case = 'keeps something else'; Later = 'copied later'; Left = 'copied later' }
    ) {
        $script:server = Start-Server
        Save 'KEY' 'made-up'
        (Invoke-Page copy @{ name = 'KEY' }).Status | Should -Be 200
        Read-Shared $script:server.Clip | Should -BeExactly 'made-up'
        if ($Later) { [IO.File]::WriteAllText($script:server.Clip, $Later) }
        $start = [datetime]::UtcNow
        Stop-Server $script:server
        ([datetime]::UtcNow - $start).TotalSeconds | Should -BeLessThan 25
        Read-Shared $script:server.Clip | Should -BeExactly $Left
        $script:server.Process.ExitCode | Should -Be 0
        Get-NetTCPConnection -State Listen -LocalPort $script:server.Port -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
}

Describe 'A page server that cannot start' {
    It 'names the installer when Pode is absent' {
        $run = Start-Pwsh -Arguments '-Command', "`"`$env:PSModulePath = Join-Path `$PSHOME Modules; & '$script:script' -HostName page.invalid -Port $(Get-FreePort)`"" -Environment @{ STRONGBOX_HOME = New-Home }
        $run.Process.WaitForExit(60000) | Should -BeTrue
        $run.Process.ExitCode | Should -Be 1
        Read-Shared $run.Err | Should -Match 'Install-Strongbox\.ps1'
    }

    It 'starts with another version of Pode, whose inside it does not know' {
        $real = $script:script
        $tree = New-Folder
        foreach ($folder in 'ui', 'Strongbox') { Copy-Item -LiteralPath (Join-Path $script:tree $folder) -Destination (Join-Path $tree $folder) -Recurse }
        $script:script = Join-Path $tree 'ui' 'Start-StrongboxUi.ps1'
        $text = [IO.File]::ReadAllText($script:script)
        $text | Should -Match "'2\.14\.1'"
        [IO.File]::WriteAllText($script:script, $text.Replace("'2.14.1'", "'0.0.1'"))
        try { $script:server = Start-Server } finally { $script:script = $real }
        (Invoke-Page list).Status | Should -Be 200
        Assert-NoSocket $script:server
        Stop-Server $script:server
        $script:server.Process.ExitCode | Should -Be 0
    }

    It 'finds the module one folder up, as it is installed, and says so when there is none' {
        $tree = New-Folder
        Copy-Item -LiteralPath (Join-Path $script:tree 'ui') -Destination (Join-Path $tree 'ui') -Recurse
        $path = Join-Path $tree 'ui' 'Start-StrongboxUi.ps1'
        $none = Start-Pwsh -Arguments '-File', "`"$path`"", '-HostName', 'page.invalid', '-Port', (Get-FreePort) -Environment @{ STRONGBOX_HOME = New-Home }
        $none.Process.WaitForExit(60000) | Should -BeTrue
        $none.Process.ExitCode | Should -Be 1
        Read-Shared $none.Err | Should -Match 'module that belongs to this page'

        Copy-Item -Path (Join-Path $script:tree 'Strongbox' '*') -Destination $tree -Recurse
        $real = $script:script
        try { $script:script = $path; $script:server = Start-Server } finally { $script:script = $real }
        (Invoke-Page list).Status | Should -Be 200
        Stop-Server $script:server
    }
}
