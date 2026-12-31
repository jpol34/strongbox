#Requires -Version 7.0
#Requires -Modules Pester

# The health and conflict routes of sync protocol 2 over HTTP, by docs/SYNC-API.md. Every name, text and token is made
# up when the tests run, but for those of the document's own examples.

BeforeDiscovery {
    $one = @{ device = "$('0' * 31)1"; item = "$('0' * 63)1" }
    $allRoutes = @(
        @{ Name = 'PUT /v2/devices/:id/health'; Method = 'PUT'; Path = "/v2/devices/$($one.device)/health"; Table = 'health' }
        @{ Name = 'GET /v2/status'; Method = 'GET'; Path = '/v2/status'; Table = 'health' }
        @{ Name = 'PUT /v2/conflicts/:itemId'; Method = 'PUT'; Path = "/v2/conflicts/$($one.item)"; Table = 'conflicts' }
        @{ Name = 'DELETE /v2/conflicts/:itemId'; Method = 'DELETE'; Path = "/v2/conflicts/$($one.item)"; Table = 'conflicts' }
        @{ Name = 'GET /v2/conflicts'; Method = 'GET'; Path = '/v2/conflicts'; Table = 'conflicts' }
    )
    $putRoutes = $allRoutes | Where-Object Method -EQ 'PUT'
    $noObject = @(
        @{ What = 'no body'; Text = '' }
        @{ What = 'no JSON'; Text = 'made-up' }
        @{ What = 'a list of JSON'; Text = '[]' }
        @{ What = 'null'; Text = 'null' }
        @{ What = 'an empty object'; Text = '{}' }
        @{ What = 'JSON that goes on'; Text = '{}{}' }
        @{ What = 'lists 100 deep'; Text = "{""a"":$('[' * 100)$(']' * 100)}" }
    )
    # What a field of a report, and of a check in it, can hold that is not its form. A JSON text for each.
    $wrong = [ordered]@{
        deviceId            = 'null', '1', '[]', '{}', '""', """$('0' * 31)2""", """$('0' * 31)1\n""", '"\ud800"'
        name                = 'null', '1', 'true', '["made-up"]', '{}', '""', '"a\u0000"', '"a\nb"', """$('n' * 101)""", """$([string][char]0xe9 * 51)"""
        at                  = 'null', '1', '[]', '{}', '""', '"made-up"', '"2030-01-05"', '"2030-01-05T09:35:00"', '"2030-01-05T09:35:00+01:00"', '"2030-02-30T09:35:00Z"', '"2030-01-05T09:35:00Z\n"', '" 2030-01-05T09:35:00Z"'
        recoveryFingerprint = '1', 'false', '[]', '{}', '""', '"001122334455667"', '"00112233445566AA"', '"0011223344556677\n"'
        checks              = 'null', '1', '{}', '"made-up"', '[null]', '[1]', '["made-up"]', '[[]]', '[{}]', "$('[' * 62)$(']' * 62)"
    }
    $wrongCheck = [ordered]@{
        name  = 'null', '1', '[]', '{}', '""', '"a\u0000"'
        level = 'null', '1', '[]', '{}', '""', '"OK"', '"good"', '"ok\u0000"'
        since = 'null', '1', '[]', '{}', '""', '"made-up"', '"2030-13-01T00:00:00Z"'
        text  = 'null', '1', 'false', '["made-up"]', '{}', '"a\u0000b"', '"\udc00"'
    }
    $cut = { param($Json) $Json.Substring(0, [Math]::Min(40, $Json.Length)) }
    $wrongFields = foreach ($field in $wrong.Keys) { foreach ($json in $wrong[$field]) { @{ Field = $field; Json = $json; Shown = & $cut $json } } }
    $wrongFields += foreach ($field in $wrongCheck.Keys) { foreach ($json in $wrongCheck[$field]) { @{ Field = "checks.$field"; Json = $json; Shown = & $cut $json } } }
}

BeforeAll {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Get-Module StrongboxSync | Remove-Module -Force
    Import-Module (Join-Path $repoRoot 'server' 'StrongboxSync.psm1') -Force -DisableNameChecking
    . (Join-Path $PSScriptRoot 'fixtures' 'SyncHttp.ps1')
    # The devices read with these two files.
    . (Join-Path $repoRoot 'Strongbox' 'Private' 'Error.ps1')
    . (Join-Path $repoRoot 'Strongbox' 'Private' 'SyncClient.ps1')

    function New-MadeUp { "made-up-$([guid]::NewGuid().ToString('N'))" }
    function New-Check([string] $Name = 'backup', [hashtable] $More = @{}) {
        $check = [ordered]@{ name = $Name; level = 'ok'; since = '2030-01-04T02:00:00Z'; text = New-MadeUp }
        foreach ($field in $More.Keys) { $check[$field] = $More[$field] }
        $check
    }
    function New-Report([int] $Device = 1, [hashtable] $More = @{}) {
        $report = [ordered]@{
            deviceId = New-Id $Device; name = "device-$Device"; at = '2030-01-05T09:29:00Z'; recoveryFingerprint = '0011223344556677'; checks = @(New-Check)
        }
        foreach ($field in $More.Keys) { $report[$field] = $More[$field] }
        $report
    }
    function ConvertTo-Text($Value) { ConvertTo-Json -InputObject $Value -Depth 100 -Compress }
    function New-ReportWith([string] $Field, [string] $Json) {
        # The text of a report in which this field holds this JSON.
        $report = New-Report
        if ($Field -like 'checks.*') { $report.checks[0][$Field.Substring(7)] = '@here@' } else { $report[$Field] = '@here@' }
        (ConvertTo-Text $report).Replace('"@here@"', $Json)
    }
    function Get-ReportPath([int] $Device = 1) { "/v2/devices/$(New-Id $Device)/health" }
    function Send-Report($Report, [int] $Device = 1) { Send PUT (Get-ReportPath $Device) -Device $Device -Body ($Report -is [string] ? $Report : (ConvertTo-Text $Report)) }
    function Save-Report($Report, [int] $Device = 1) {
        $answer = Send-Report $Report $Device
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"ok":true}'
    }
    function Get-Status([int] $Device = 1) {
        $answer = Send GET '/v2/status' -Device $Device
        $answer.Status | Should -Be 200
        $answer
    }
    function Get-Devices { ConvertTo-Text @((Get-Status).Json.devices) }
    function Read-AsDevice([string] $Path, [int] $Device = 1) {
        # Status and Body as the module of a device reads them.
        Invoke-StrongboxSyncRequest -Method GET -Path $Path -ServerUrl "http://127.0.0.1:$($server.Port)" -Token ([System.Net.NetworkCredential]::new('', (New-Token $Device)).SecurePassword)
    }
    function New-WorstReport([int] $Device) {
        # A report of 65,536 bytes that grows as much as one can when the server writes it.
        $report = New-Report $Device @{ checks = @(New-Check 'backup' @{ text = '' }) }
        $room = 65536 - (ConvertTo-Text $report).Length
        $report.checks[0].text = ([string][char]0x85 * [Math]::Floor($room / 2)) + ('x' * ($room % 2))
        , [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Text $report).Replace('\u0085', [string][char]0x85))
    }
    function New-ManyChecks([int] $Device) {
        # A report of 65,536 bytes with as many checks as it can hold.
        $checks = [System.Text.StringBuilder]::new()
        $head = '{"deviceId":"' + (New-Id $Device) + '","name":"d","at":"2030-01-05T09:35:00Z","checks":['
        for ($n = 0; ; $n++) {
            $check = '{"name":"' + $n + '","level":"ok","since":"2030-01-05T09:35:00Z","text":""}'
            if ($head.Length + $checks.Length + $check.Length + 3 -gt 65536) { break }
            if ($n) { $checks.Append(',') | Out-Null }
            $checks.Append($check) | Out-Null
        }
        ($head + $checks + ']}').PadRight(65536)
    }

    function Get-ConflictPath([int] $Item = 1, [string] $Rest = '') { "/v2/conflicts/$(New-Id $Item 64)$Rest" }
    function Send-Conflict([int] $Item, [int] $Device = 1, $Envelope = (New-Sent $Item 0)) { Send PUT (Get-ConflictPath $Item) -Device $Device -Body @{ envelope = $Envelope } }
    function Save-Sent([int] $Item, [int] $Device = 1, $Envelope = (New-Sent $Item 0)) {
        # Stores a conflict over HTTP and returns the entry that GET /v2/conflicts gives for it, as text.
        $answer = Send-Conflict $Item $Device $Envelope
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"ok":true}'
        $stored = [ordered]@{}
        foreach ($name in 'itemId', 'revision', 'keyEpoch', 'keyHash', 'nonce', 'tag', 'ciphertext', 'signature') { $stored[$name] = $Envelope[$name] }
        $stored.deviceId = New-Id $Device
        $stored.updatedAt = '2030-01-05T09:30:01Z'
        ConvertTo-Text ([ordered]@{ itemId = New-Id $Item 64; deviceId = New-Id $Device; envelope = $stored })
    }
    function Assert-Conflicts([string[]] $Entries) { (Send GET '/v2/conflicts').Text | Should -BeExactly "{""conflicts"":[$($Entries -join ',')],""next"":null}" }
    function Assert-Room {
        # What the server counts for each device is what it stores of it.
        $rows = Invoke-SqliteQuery -DataSource $server.Db -Query @'
SELECT r.device_id AS device, r.bytes AS counted, (SELECT coalesce(sum(bytes), 0) FROM conflicts c WHERE c.device_id = r.device_id)
    + (SELECT coalesce(sum(bytes), 0) FROM history h WHERE h.device_id = r.device_id) AS stored FROM room r
'@
        foreach ($row in $rows) { $row.counted | Should -BeExactly $row.stored -Because "device $($row.device)" }
    }
    function Get-RightBody([string] $Name) {
        switch ($Name) {
            'PUT /v2/devices/:id/health' { New-Report }
            'PUT /v2/conflicts/:itemId' { @{ envelope = New-Sent 1 0 } }
        }
    }

    if (-not $noLibrary) {
        $turnFile = Join-Path $TestDrive 'turns'
        $healthFile = Join-Path $TestDrive 'health.json'
        $server = Wait-Server (Start-Server @{ HealthFile = $healthFile; GateBounds = @{ TurnFile = $turnFile } })
    }
}

AfterAll {
    foreach ($one in $servers) { Stop-Server $one }
    if ($http) { $http.Dispose() }
    Get-Module StrongboxSync | Remove-Module -Force
}

Describe 'The examples of the document' {
    It 'are taken and come back' {
        Assert-Library
        $document = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'docs' 'SYNC-API.md')).Replace("`r`n", "`n")
        function Get-Example([string] $Heading, [string] $Start = '') {
            $part = [regex]::Match($document, "(?ms)^### $([regex]::Escape($Heading))`$(.*?)(?=^##)").Groups[1].Value
            foreach ($block in [regex]::Matches($part, '(?s)```json\n(.*?)```')) { if ($block.Groups[1].Value.Contains($Start)) { return $block.Groups[1].Value } }
        }
        Reset-Server $server
        foreach ($n in 1, 2) { Invoke-SqliteQuery -DataSource $server.Db -Query "UPDATE members SET device_id = '$("d$n" * 16)' WHERE device_id = '$(New-Id $n)'" }
        $report = Get-Example '`PUT /v2/devices/:id/health`'
        (Send PUT "/v2/devices/$('d1' * 16)/health" -Body $report).Text | Should -BeExactly '{"ok":true}'
        $status = ConvertFrom-Json (Get-Example '`GET /v2/status`') @asWritten
        Set-Content -LiteralPath $healthFile (ConvertTo-Text $status.server)

        $envelope = ConvertFrom-Json (Get-Example 'Worked example' '"keyEpoch": 2,') @asWritten
        (Send PUT "/v2/conflicts/$($envelope.itemId)" -Device 2 -Body @{ envelope = $envelope }).Text | Should -BeExactly '{"ok":true}'
        (Send GET '/v2/conflicts').Text | Should -BeExactly (ConvertTo-Text ([ordered]@{
                    conflicts = @([ordered]@{ itemId = $envelope.itemId; deviceId = $envelope.deviceId; envelope = $envelope }); next = $null
                }))

        $status.devices[0].checks = @((ConvertFrom-Json $report @asWritten).checks)
        $status.stored.bytes = 0
        $status.stored.newItems = 0
        (Get-Status).Text | Should -BeExactly (ConvertTo-Text $status)
        (Send DELETE "/v2/conflicts/$($envelope.itemId)?deviceId=$('d2' * 16)" -Device 2).Text | Should -BeExactly '{"ok":true}'
        Get-Stored conflicts | Should -Be 0
    }
}

Describe 'Every health and conflict route' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It 'gives the same 401 for <Name>, and 429 after ten failures, but not to a member' -ForEach $allRoutes {
        $from = @{ 'CF-Connecting-IP' = '192.0.2.5' }
        $body = Get-RightBody $Name
        $answers = @(
            Send $Method $Path -Body $body -Headers $from -NoToken
            Send $Method $Path -Body $body -Headers $from -Token 'made-up-and-wrong'
            Send $Method $Path -Body $body -Headers $from -Token $adminToken
            Send $Method $Path -Body $body -Headers $from -Device 9
            foreach ($n in 5..10) { Send $Method $Path -Body ('x' * 1048577) -Headers $from -Device 9 }
        )
        foreach ($answer in $answers) {
            Assert-Answer $answer 401 'unauthorized'
            $answer.Headers | Should -BeExactly $answers[0].Headers
        }
        Assert-Answer (Send $Method $Path -Body $body -Headers $from -Device 9) 429 'too-many-failures'
        foreach ($table in 'health', 'conflicts') { Get-Stored $table | Should -Be 0 }
        (Send $Method $Path -Body $body -Headers $from).Status | Should -Be 200
    }
    It 'gives a stopped device 403 for <Name>, before 413, and changes nothing' -ForEach $allRoutes {
        $entry = Save-Sent 1
        Save-Report (New-Report)
        $before = Get-Devices
        Stop-Device 1 2
        Assert-Answer (Send $Method $Path -Body (Get-RightBody $Name)) 403 'stopped'
        Assert-Answer (Send $Method $Path -Body ('x' * 1048577)) 403 'stopped'
        Invoke-SqliteQuery -DataSource $server.Db -Query 'DELETE FROM stops'
        Assert-Conflicts $entry
        Get-Devices | Should -BeExactly $before
    }
    It 'gives 503 for <Name> when the database stays busy' -ForEach $allRoutes {
        Use-Database 'PRAGMA locking_mode = EXCLUSIVE;BEGIN IMMEDIATE;DELETE FROM failures' {
            Assert-Answer (Send $Method $Path -Body (Get-RightBody $Name)) 503 'busy'
        } 'ROLLBACK'
    }
    It 'gives 500 for <Name> when the database is broken, and logs nothing of the request' -ForEach $allRoutes {
        $body = Get-RightBody $Name
        Invoke-SqliteQuery -DataSource $server.Db -Query "ALTER TABLE $Table RENAME TO elsewhere"
        try { Assert-Answer (Send $Method $Path -Body $body) 500 'server-error' }
        finally { Invoke-SqliteQuery -DataSource $server.Db -Query "ALTER TABLE elsewhere RENAME TO $Table" }
        $line = Get-Content -LiteralPath $server.Log | Where-Object { $_ -like '* error *' } | Select-Object -Last 1
        $line | Should -BeLike "*no such table: $Table*"
        foreach ($mark in (New-Id 1 64), $body.envelope.ciphertext, $body.checks.text) { if ($mark) { $line.Contains($mark) | Should -BeFalse } }
    }
    It 'gives 400 for <Name> with <What>' -ForEach $(foreach ($route in $putRoutes) { foreach ($body in $noObject) { $route + $body } }) {
        Assert-Answer (Send $Method $Path -Body $Text) 400 'bad-request'
        Get-Stored $Table | Should -Be 0
    }
    It 'gives 400 for the path of <Name> with an ID <Kind>' -ForEach $(
        foreach ($route in $allRoutes | Where-Object Path -Like '*0*') {
            $digits = $route.Table -eq 'health' ? 32 : 64
            foreach ($id in @{ Kind = 'in upper case'; Id = 'A' * $digits }, @{ Kind = 'that is too short'; Id = 'a' * ($digits - 1) }, @{ Kind = 'with a NUL'; Id = 'a' * $digits + '%00' },
                @{ Kind = 'with a line feed'; Id = 'a' * $digits + '%0A' }) {
                @{ Name = $route.Name; Method = $route.Method; Table = $route.Table; Path = $route.Path.Replace('0' * ($digits - 1) + '1', $id.Id); Kind = $id.Kind; Id = $id.Id }
            }
        }
    ) {
        $sent = [uri]::UnescapeDataString($Id)
        $body = if ($Method -eq 'PUT') { $Table -eq 'health' ? (New-Report 1 @{ deviceId = $sent }) : @{ envelope = New-Sent 1 0 -More @{ itemId = $sent } } }
        Assert-Answer (Send $Method $Path -Body $body) 400 'bad-request'
    }
    It 'gives 404 for <Method> <Path>' -ForEach @(
        @{ Method = 'GET'; Path = "/v2/devices/$('0' * 31)1/health" }
        @{ Method = 'DELETE'; Path = "/v2/devices/$('0' * 31)1/health" }
        @{ Method = 'PUT'; Path = '/v2/status' }
        @{ Method = 'GET'; Path = "/v2/conflicts/$('0' * 63)1" }
        @{ Method = 'DELETE'; Path = '/v2/conflicts' }
        @{ Method = 'GET'; Path = '/V2/Conflicts' }
        @{ Method = 'GET'; Path = '/v2/Status' }
    ) { Assert-Answer (Send $Method $Path) 404 'not-found' }
}

Describe 'Health reports' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It 'of two devices are shown to both, and each sees its own room' {
        $first = New-Report 1
        $second = New-Report 2 @{ recoveryFingerprint = $null; checks = @((New-Check 'backup'), (New-Check 'sync' @{ level = 'bad' }), (New-Check 'keys' @{ level = 'note' })) }
        Save-Report $second 2
        Save-Report $first
        (Send PUT "/v2/items/$(New-Id 5 64)" -Body @{ expectedRevision = 0; envelope = New-Sent 5 1; alsoKeep = @(New-Sent 5 0) }).Status | Should -Be 200
        Save-Sent 1 | Out-Null
        $bytes = 0
        foreach ($envelope in (Send GET "/v2/items/$(New-Id 5 64)/history").Json.entries.envelope + (Send GET '/v2/conflicts').Json.conflicts.envelope) { $bytes += (ConvertTo-Text $envelope).Length }
        $devices = "[$(ConvertTo-Text $first),$(ConvertTo-Text $second)]"
        (Get-Status 1).Text | Should -BeExactly "{""devices"":$devices,""server"":null,""stored"":{""bytes"":$bytes,""newItems"":1}}"
        (Get-Status 2).Text | Should -BeExactly "{""devices"":$devices,""server"":null,""stored"":{""bytes"":0,""newItems"":0}}"
    }
    It 'replace the own one and no other' {
        Save-Report (New-Report 1)
        $second = New-Report 2
        Save-Report $second 2
        $new = New-Report 1 @{ checks = @() }
        Save-Report $new
        Get-Devices | Should -BeExactly "[$(ConvertTo-Text $new),$(ConvertTo-Text $second)]"
    }
    It 'are not shown before one was sent' { (Get-Status).Text | Should -BeExactly '{"devices":[],"server":null,"stored":{"bytes":0,"newItems":0}}' }
    It 'of a removed device are gone, and its conflicts stand in the history' {
        Save-Report (New-Report 1)
        Save-Report (New-Report 3) 3
        $own = Save-Sent 1
        $envelope = (ConvertFrom-Json (Save-Sent 1 3) @asWritten).envelope
        $list = New-ServerList 2 1, 2
        (Save-StrongboxSyncNextList -DbPath $server.Db @list).Result | Should -BeExactly 'stored'
        (Get-Status).Json.devices.deviceId | Should -BeExactly (New-Id 1)
        Assert-Conflicts $own
        ConvertTo-Text (Send GET "/v2/items/$(New-Id 1 64)/history").Json.entries.envelope | Should -BeExactly (ConvertTo-Text $envelope)
    }
    It 'come back text by text as they were sent' {
        $texts = '2030-01-05T09:30:00Z', '/Date(1000)/', '"},{"name":"x', '\u0041\', "a`r`n`tb$([char]27)[0m", "$([char]0x85)$([char]0x2028)$([char]0xfeff)$([char]0x200d)", [char]::ConvertFromUtf32(0x1f600), '', '<b>&''', 'null'
        $report = New-Report 1 @{ name = "$([char]0xe9)-2030-01-05T09:30:00Z"; checks = @($n = 0; foreach ($text in $texts) { New-Check "2030-01-05T09:30:0$(($n++))Z" @{ text = $text } }) }
        Save-Report $report
        $read = (Read-AsDevice '/v2/status').Body.devices[0]
        ConvertTo-Text $read | Should -BeExactly (ConvertTo-Text $report)
    }
    It 'hold the fields of the document and no other, however deep and whatever their names' {
        $deep = "$('[' * 62)$(']' * 62)"
        $extra = """PSObject"":{""a"":1},""psobject"":2,""PSTypeNames"":[""x""],"""":1,""Count"":7,""DeviceId"":""x"",""value"":""$(New-MadeUp)"",""value"":2,"
        $report = New-Report
        $text = (ConvertTo-Text $report).Replace('"deviceId"', "$extra""deep"":$deep,""deviceId""").Replace('"level"', "$extra""level""")
        Save-Report $text
        Save-Report (New-Report 2) 2
        $answer = Read-AsDevice '/v2/status' 2
        $answer.Status | Should -Be 200
        ConvertTo-Text $answer.Body.devices[0] | Should -BeExactly (ConvertTo-Text $report)
        (Invoke-SqliteQuery -DataSource $server.Db -Query "SELECT report FROM health WHERE device_id = '$(New-Id 1)'").report | Should -BeExactly (ConvertTo-Text $report)
    }
    It 'are refused with two checks of one name, and the status is still read: <_>' -ForEach 'backup', 'Backup' {
        Save-Report (New-Report)
        $before = Get-Devices
        Assert-Answer (Send-Report (New-Report 1 @{ checks = @((New-Check 'backup'), (New-Check 'sync'), (New-Check $_)) })) 400 'bad-request'
        ConvertTo-Text @((Read-AsDevice '/v2/status' 2).Body.devices) | Should -BeExactly $before
    }
    It 'are refused when <Field> is <Shown>, and the last one stays' -ForEach $wrongFields {
        Save-Report (New-Report)
        $before = Get-Devices
        Assert-Answer (Send-Report (New-ReportWith $Field $Json)) 400 'bad-request'
        Get-Devices | Should -BeExactly $before
    }
    It 'are refused without <_>, and with it twice' -ForEach 'deviceId', 'name', 'at', 'checks', 'checks.name', 'checks.level', 'checks.since', 'checks.text' {
        $report = New-Report
        $whole = ConvertTo-Text $report
        $at = $_ -like 'checks.*' ? $report.checks[0] : $report
        $field = $_ -replace '^checks\.'
        $twice = if ($_ -like 'checks.*') { $whole.Replace('"checks":[{', """checks"":[{""$field"":$(ConvertTo-Text $at[$field]),") } else { "{""$field"":$(ConvertTo-Text $at[$field])," + $whole.Substring(1) }
        Assert-Answer (Send-Report $twice) 400 'bad-request'
        $at.Remove($field)
        Assert-Answer (Send-Report $report) 400 'bad-request'
        Get-Stored health | Should -Be 0
    }
    It 'have no fingerprint when it is null or missing' {
        $report = New-Report 1 @{ recoveryFingerprint = $null }
        $expected = "[$(ConvertTo-Text $report)]"
        Save-Report $report
        Get-Devices | Should -BeExactly $expected
        $report.Remove('recoveryFingerprint')
        Save-Report $report
        Get-Devices | Should -BeExactly $expected
    }
    It 'have a name of 100 bytes at most' {
        Save-Report (New-Report 1 @{ name = [string][char]0xe9 * 50 })
        (Get-Status).Json.devices[0].name | Should -BeExactly ([string][char]0xe9 * 50)
    }
    It 'of another device are refused with 403, and those that name another with 400' {
        Save-Report (New-Report 2) 2
        $before = Get-Devices
        Assert-Answer (Send PUT (Get-ReportPath 2) -Body (New-Report 2)) 403 'forbidden'
        Assert-Answer (Send PUT (Get-ReportPath 9) -Body (New-Report 9)) 403 'forbidden'
        Assert-Answer (Send PUT (Get-ReportPath 1) -Body (New-Report 2)) 400 'bad-request'
        Assert-Answer (Send PUT (Get-ReportPath 2) -Body (New-Report 1)) 400 'bad-request'
        Get-Devices | Should -BeExactly $before
    }
    It 'have 65,536 bytes at most, and the checks come in their order' {
        $body = (ConvertTo-Text (New-Report)).PadRight(65536)
        Save-Report $body
        Assert-Answer (Send-Report "$body ") 413 'too-large'
        Assert-Answer (Send-Report ('x' * 65537)) 413 'too-large'
        Assert-Answer (Send PUT (Get-ReportPath 2) -Body "$body ") 413 'too-large'
        Assert-Answer (Send PUT (Get-ReportPath 2) -Body 'x') 400 'bad-request'
    }
    It 'of ten devices, each as large as it can be, still make a status that a device reads: <_>' -ForEach 'New-WorstReport', 'New-ManyChecks' {
        Reset-Server $server (1..10)
        foreach ($device in 1..10) { (Send PUT (Get-ReportPath $device) -Device $device -Body (& $_ $device)).Status | Should -Be 200 }
        # The largest file that the server reads.
        Set-Content -LiteralPath $healthFile -NoNewline (ConvertTo-Text @{ at = '2030-01-05T09:34:00Z'; checks = @(New-Check 'server' @{ text = '"' * 524000 }) })
        try {
            $answer = Read-AsDevice '/v2/status'
            $answer.Body.devices.Count | Should -Be 10
            $answer.Body.server.checks[0].text.Length | Should -Be 524000
        } finally { Remove-Item -LiteralPath $healthFile }
    }
}

Describe 'The health file of the server''s machine' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    AfterEach { if ($healthFile -and (Test-Path -LiteralPath $healthFile)) { Remove-Item -LiteralPath $healthFile } }
    It 'is shown as it is now, with the fields of the document' {
        $health = [ordered]@{ at = '2030-01-05T09:34:00Z'; checks = @((New-Check 'server'), (New-Check 'disk' @{ level = 'bad' })) }
        Set-Content -LiteralPath $healthFile (ConvertTo-Text $health)
        ConvertTo-Text (Get-Status).Json.server | Should -BeExactly (ConvertTo-Text $health)
        $health.checks[1].level = 'ok'
        Set-Content -LiteralPath $healthFile (ConvertTo-Text $health).Replace('"at"', '"PSObject":[[1]],"at"').Replace('"level"', '"more":1,"level"')
        ConvertTo-Text (Get-Status 2).Json.server | Should -BeExactly (ConvertTo-Text $health)
    }
    It 'is shown with two checks of one name, which write-health can give' {
        $health = [ordered]@{ at = '2030-01-05T09:34:00Z'; checks = @((New-Check 'a?'), (New-Check 'a?')) }
        Set-Content -LiteralPath $healthFile (ConvertTo-Text $health)
        ConvertTo-Text (Get-Status).Json.server | Should -BeExactly (ConvertTo-Text $health)
    }
    It 'is null when it is <What>' -ForEach @(
        @{ What = 'missing'; Text = $null }
        @{ What = 'empty'; Text = '' }
        @{ What = 'cut'; Text = '{ "at": "2030-01-05T09:34:00Z", "checks": [' }
        @{ What = 'a list'; Text = '[]' }
        @{ What = 'without checks'; Text = '{ "at": "2030-01-05T09:34:00Z" }' }
        @{ What = 'with a time that is none'; Text = '{ "at": 5, "checks": [] }' }
        @{ What = 'with a check that is none'; Text = '{ "at": "2030-01-05T09:34:00Z", "checks": [ 5 ] }' }
        @{ What = 'larger than an answer can hold'; Text = '{ "at": "2030-01-05T09:34:00Z", "checks": [] }'.PadRight(1048577) }
    ) {
        Save-Report (New-Report)
        if ($null -ne $Text) { Set-Content -LiteralPath $healthFile -NoNewline $Text }
        $status = Get-Status
        $status.Text | Should -BeLike '*"server":null,*'
        $status.Json.devices.Count | Should -Be 1
    }
    It 'is null when a folder has its name, or another program holds it' {
        New-Item -ItemType Directory $healthFile | Out-Null
        (Get-Status).Text | Should -BeLike '*"server":null,*'
        Remove-Item -LiteralPath $healthFile
        $held = [System.IO.File]::Open($healthFile, 'Create', 'Write', 'None')
        try { (Get-Status).Text | Should -BeLike '*"server":null,*' } finally { $held.Dispose() }
    }
}

Describe 'Open conflicts' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It 'are stored, replaced, listed and cleared, each device its own' {
        $other = Save-Sent 1 2
        Save-Sent 1 | Out-Null
        $own = Save-Sent 1 -Envelope (New-Sent 1 0 500)
        $next = Save-Sent 2
        Assert-Conflicts $own, $other, $next
        Assert-Room
        foreach ($n in 1, 2) {
            $answer = Send DELETE (Get-ConflictPath 1)
            "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"ok":true}'
            Assert-Conflicts $other, $next
            Assert-Room
        }
        (Send DELETE (Get-ConflictPath 2)).Status | Should -Be 200
        (Get-Status).Json.stored.bytes | Should -Be 0
        Get-Stored history | Should -Be 0
    }
    It 'have nothing in their row that can be read but the item and the device' {
        $marks = 1..4 | ForEach-Object { New-MadeUp }
        $envelope = New-Sent 1 0 -More @{ name = $marks[0]; project = $marks[1]; updatedAt = $marks[2]; deviceId = New-Id 1 }
        (Send PUT (Get-ConflictPath 1) -Body @{ envelope = $envelope; value = $marks[3]; choices = @($marks[0]) }).Status | Should -Be 200
        $row = Invoke-SqliteQuery -DataSource $server.Db -Query 'SELECT * FROM conflicts'
        ConvertTo-Text $row | Should -BeExactly (ConvertTo-Text ([ordered]@{
                    item_id = New-Id 1 64; revision = '0'; key_epoch = '1'; key_hash = $envelope.keyHash; nonce = $envelope.nonce; tag = $envelope.tag; signature = $envelope.signature
                    device_id = New-Id 1; updated_at = '2030-01-05T09:30:01Z'; bytes = $row.bytes; ciphertext = $envelope.ciphertext
                }))
    }
    It 'are refused with 403 for an envelope that names another device' {
        $other = Save-Sent 1 2
        Assert-Answer (Send-Conflict 1 1 (New-Sent 1 0 -More @{ deviceId = New-Id 2 })) 403 'forbidden'
        Assert-Conflicts $other
    }
    It 'are not cleared with <Status> for the query <Query>' -ForEach $(
        $own = "$('0' * 31)1"
        $other = "$('0' * 31)2"
        foreach ($query in "?deviceId=$other", "?DEVICEID=$other", '?deviceId=', '?deviceId=x', "?deviceId=$own%00", "?deviceId=$own%E2%80%8D", "?deviceId=$own,$own") { @{ Status = 403; Word = 'forbidden'; Query = $query } }
        foreach ($query in "?deviceId=$own&deviceId=$other", "?deviceId=$own&deviceId=$own", "?deviceId=$other&deviceid=$other") { @{ Status = 400; Word = 'bad-request'; Query = $query } }
    ) {
        $entries = @((Save-Sent 1), (Save-Sent 1 2))
        Assert-Answer (Send DELETE (Get-ConflictPath 1 $Query)) $Status $Word
        Assert-Conflicts $entries
    }
    It 'are cleared for the query <_>, the own one only' -ForEach "?deviceId=$('0' * 31)1", '?', '?x=1' {
        Save-Sent 1 | Out-Null
        $other = Save-Sent 1 2
        (Send DELETE (Get-ConflictPath 1 $_)).Status | Should -Be 200
        Assert-Conflicts $other
    }
    It 'gives 400 before 403 for an ID in the path without its form' {
        Assert-Answer (Send DELETE "/v2/conflicts/$('A' * 64)?deviceId=$(New-Id 2)") 400 'bad-request'
        Assert-Answer (Send-Conflict 1 1 (New-Sent 1 1 -More @{ deviceId = New-Id 2 })) 400 'bad-request'
    }
    It 'gives 400 for <What>' -ForEach @(
        @{ What = 'revision 1'; More = @{ revision = 1 } }
        @{ What = 'another item'; More = @{ itemId = "$('0' * 63)2" } }
        @{ What = 'key epoch 0'; More = @{ keyEpoch = 0 } }
        @{ What = 'a short nonce'; More = @{ nonce = 'QEFC' } }
        @{ What = 'a readable ciphertext'; More = @{ ciphertext = 'made-up' } }
        @{ What = 'no signature'; More = @{ signature = $null } }
    ) {
        Assert-Answer (Send-Conflict 1 1 (New-Sent 1 0 -More $More)) 400 'bad-request'
        Assert-Conflicts
    }
    It 'hold 750,000 bytes at most, and 413 comes before 400' {
        $entry = Save-Sent 1 -Envelope (New-Sent 1 0 750000)
        Assert-Answer (Send-Conflict 1 1 (New-Sent 1 0 750001)) 413 'too-large'
        Assert-Answer (Send PUT "/v2/conflicts/$('A' * 64)" -Body @{ envelope = New-Sent 1 5 750001 }) 413 'too-large'
        Assert-Answer (Send PUT (Get-ConflictPath 1) -Body ('x' * 1048577)) 413 'too-large'
        Assert-Conflicts $entry
    }
    It 'come in pages, each once and in order, also while another device writes' {
        foreach ($item in 3, 1, 2) { foreach ($device in 2, 1) { Save-Sent $item $device (New-Sent $item 0 300000) | Out-Null } }
        $next = $null
        $pages = @(do {
                $answer = Send GET ('/v2/conflicts' + ($null -ne $next ? "?after=$next" : ''))
                $answer.Status | Should -Be 200
                $answer.Text.Length | Should -BeLessThan 4000000
                $answer.Json
                $next = $answer.Json.next
                Save-Sent 1 3 | Out-Null
                Save-Sent 3 1 (New-Sent 3 0 300000) | Out-Null
            } while ($null -ne $next))
        $pages.Count | Should -Be 2
        ($pages.conflicts | ForEach-Object { "$([int]$_.itemId).$([int]$_.deviceId)" }) -join ' ' | Should -BeExactly '1.1 1.2 2.1 2.2 3.1 3.2'
        $read = Read-StrongboxSyncPages -Path '/v2/conflicts' -Field conflicts -ServerUrl "http://127.0.0.1:$($server.Port)" -Token ([System.Net.NetworkCredential]::new('', (New-Token 2)).SecurePassword)
        $read.Entries.Count | Should -Be 7
    }
    It 'give 400 for the page <_>' -ForEach '?after=', '?after=x', "?after=$('0' * 64)", "?after=$('0' * 64).$('A' * 32)", "?after=$('0' * 64).$('0' * 32)%0A", "?after=$('0' * 64).$('0' * 32)&after=x" {
        Assert-Answer (Send GET "/v2/conflicts$_") 400 'bad-request'
    }
}

Describe 'A device without room' {
    It 'gets 507 for a conflict, keeps its last one, stores its report, and holds up no other' {
        Assert-Library
        $small = Wait-Server (Start-Server @{ RoomBytes = 1500; HealthFile = $healthFile })
        try {
            $server = $small
            Reset-Server $server
            $entry = Save-Sent 1
            Assert-Answer (Send-Conflict 1 1 (New-Sent 1 0 1500)) 507 'no-room'
            Assert-Answer (Send-Conflict 2 1 (New-Sent 2 0 900)) 507 'no-room'
            Assert-Answer (Send-Conflict 2 1 (New-Sent 2 0 900 -More @{ deviceId = New-Id 2 })) 403 'forbidden'
            Save-Report (New-Report)
            $other = Save-Sent 2 2
            Assert-Conflicts $entry, $other
            (Send DELETE (Get-ConflictPath 1)).Status | Should -Be 200
            Save-Sent 2 -Envelope (New-Sent 2 0 700) | Out-Null
            Assert-Room
        } finally { Stop-Server $small }
    }
}

Describe 'Requests at the same moment' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It 'leave one whole report of each device' {
        $reports = foreach ($n in 1..6) { New-Report (1 + $n % 2) }
        $answers = Send-AtOnce { foreach ($n in 1..6) { $device = 1 + $n % 2; Start-Send PUT (Get-ReportPath $device) -Device $device -Body $reports[$n - 1] } }
        Get-Statuses $answers | Should -BeExactly '200 200 200 200 200 200'
        $texts = $reports | ForEach-Object { ConvertTo-Text $_ }
        $shown = (Get-Status).Json.devices
        $shown.deviceId | Should -BeExactly (New-Id 1), (New-Id 2)
        foreach ($one in $shown) { ConvertTo-Text $one | Should -BeIn $texts }
    }
    It 'leave one conflict of each device and count its room' {
        foreach ($round in 1..3) {
            $answers = Send-AtOnce { foreach ($n in 1..6) { Start-Send PUT (Get-ConflictPath 1) -Device (1 + $n % 2) -Body @{ envelope = New-Sent 1 0 (100 * $n) } } }
            Get-Statuses $answers | Should -BeExactly '200 200 200 200 200 200'
            (Send GET '/v2/conflicts').Json.conflicts.deviceId | Should -BeExactly (New-Id 1), (New-Id 2)
            Assert-Room
        }
    }
    It 'count the room when a conflict is cleared and stored' {
        foreach ($round in 1..3) {
            Save-Sent 1 | Out-Null
            $answers = Send-AtOnce {
                Start-Send DELETE (Get-ConflictPath 1)
                Start-Send PUT (Get-ConflictPath 1) -Body @{ envelope = New-Sent 1 0 400 }
                Start-Send DELETE (Get-ConflictPath 1)
            }
            Get-Statuses $answers | Should -BeExactly '200 200 200'
            Get-Stored conflicts | Should -BeIn 0, 1
            Assert-Room
        }
    }
    It 'let a conflict take the last room once' {
        $small = Wait-Server (Start-Server @{ RoomBytes = 1000; GateBounds = @{ TurnFile = ($turnFile = Join-Path $TestDrive 'small-turns') } })
        try {
            $server = $small
            foreach ($round in 1..3) {
                Reset-Server $server
                $answers = Send-AtOnce { foreach ($item in 1..4) { Start-Send PUT (Get-ConflictPath $item) -Body @{ envelope = New-Sent $item 0 100 } } }
                Get-Statuses $answers | Should -BeExactly '200 507 507 507'
                Get-Stored conflicts | Should -Be 1
                Assert-Room
            }
        } finally { Stop-Server $small }
    }
    It 'leave no report and no open conflict of a device that a list removes meanwhile' {
        $owner = New-StrongboxSigningKey
        $newList = {
            param([long] $Version, [int[]] $Device, [int[]] $Former = @())
            $keys = { param($One) @{ deviceId = New-Id $One; name = "device-$One"; signingKey = $signingKeys[$One] } }
            $text = ConvertTo-Json -Depth 5 -Compress ([ordered]@{
                    format = 2; vaultId = 'ab' * 16; version = $Version; ownerKey = $owner.PublicKey
                    members = @(foreach ($one in $Device) { (& $keys $one) + @{ publicKey = "age1madeup$one"; tokenHash = New-TokenHash $one; keys = 'bWFkZS11cA==' } })
                    former = @(foreach ($one in $Former) { & $keys $one }); vouched = @()
                })
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
            $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
            @{ list = [Convert]::ToBase64String($bytes); signature = New-StrongboxSignature -Kind list -Field $hash -PrivateKey $owner.PrivateKey }
        }
        $signingKeys = @{}
        foreach ($n in 1..3) { $signingKeys[$n] = (New-StrongboxSigningKey).PublicKey }
        foreach ($round in 1..4) {
            Clear-Server $server
            (Send POST '/v2/first' -Token $adminToken -Body (& $newList 1 1)).Status | Should -Be 200
            (Send PUT '/v2/list' -NoToken -Body (& $newList 2 1, 2, 3)).Status | Should -Be 200
            Save-Sent 1 3 | Out-Null
            Save-Report (New-Report 3) 3
            $answers = Send-AtOnce {
                Start-Send PUT '/v2/list' -NoToken -Body (& $newList 3 1, 2 3)
                switch ($round) {
                    1 { Start-Send PUT (Get-ReportPath 3) -Device 3 -Body (New-Report 3) }
                    2 { Start-Send PUT (Get-ConflictPath 1) -Device 3 -Body @{ envelope = New-Sent 1 0 200 } }
                    3 { Start-Send PUT (Get-ConflictPath 2) -Device 3 -Body @{ envelope = New-Sent 2 0 } }
                    4 { Start-Send DELETE (Get-ConflictPath 1) -Device 3 }
                }
            }
            $answers[0].Status | Should -Be 200
            $answers[1].Status | Should -BeIn 200, 401
            foreach ($table in 'health', 'conflicts') { Get-Stored $table | Should -Be 0 }
            Assert-Room
        }
    }
    It 'give 401, and count it, for <Name> whose device is removed after its token was checked' -ForEach $putRoutes {
        $ownPath = $Path -replace '/devices/\d+/', "/devices/$(New-Id 3)/"
        $body = $Table -eq 'health' ? (New-Report 3) : (Get-RightBody $Name)
        $answer = Send-AtOnce { Start-Send PUT $ownPath -Device 3 -Body $body } -Least 1 -End "DELETE FROM members WHERE device_id = '$(New-Id 3)';COMMIT"
        Assert-Answer $answer 401 'unauthorized'
        Get-Stored failures | Should -Be 1
        Get-Stored $Table | Should -Be 0
    }
}

Describe 'What one device can hold up' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Server $server }
    }
    It 'is no more than a moment, with <What>' -ForEach @(
        @{ What = 'a report of many checks'; Report = { New-ManyChecks 1 } }
        @{ What = 'a report of small wrong checks'; Report = { (ConvertTo-Text (New-Report)).Replace('"checks":[', '"checks":[' + '{},' * 21000).PadRight(65536) } }
        @{ What = 'a report whose checks have many fields'; Report = { (ConvertTo-Text (New-Report)).Replace('"level"', '"\u0061":0,' * 5900 + '"level"').PadRight(65536) } }
        @{ What = 'a conflict of many fields'; Conflict = { (ConvertTo-Text @{ envelope = New-Sent 1 0 }).Replace('"itemId"', '"\u0061":0,' * 95000 + '"itemId"') } }
        @{ What = 'a conflict whose ciphertext is written in escapes'; Conflict = { (ConvertTo-Text @{ envelope = New-Sent 1 0 }) -replace '"ciphertext":"[^"]*"', ('"ciphertext":"' + '\u0041' * 174000 + '"') } }
        @{ What = 'a conflict as large as it can be'; Conflict = { ConvertTo-Text @{ envelope = New-Sent 1 0 750000 } } }
    ) {
        $path = $Report ? (Get-ReportPath) : (Get-ConflictPath)
        $body = & ($Report ?? $Conflict)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        (Send PUT $path -Body $body).Status | Should -BeIn 200, 400
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 20
    }
}

Describe 'The log' {
    It 'names a route and none of what a request holds' {
        Assert-Library
        Reset-Server $server
        $report = New-Report 1 @{ name = New-MadeUp }
        Save-Report $report
        $envelope = New-Sent 77 0
        Save-Sent 77 1 $envelope | Out-Null
        $query = New-MadeUp
        (Send DELETE (Get-ConflictPath 77 "?deviceId=$query")).Status | Should -Be 403
        (Send DELETE (Get-ConflictPath 77)).Status | Should -Be 200
        $log = Get-Content -Raw -LiteralPath $server.Log
        $log | Should -BeLike '*PUT /v2/devices/:id/health 200*'
        $log | Should -BeLike '*PUT /v2/conflicts/:itemId 200*'
        $log | Should -BeLike '*DELETE /v2/conflicts/:itemId 403*'
        foreach ($mark in $report.name, $report.checks[0].text, (New-Id 77 64), $envelope.ciphertext, $envelope.signature, $query, (New-Token 1)) { $log.Contains($mark) | Should -BeFalse }
    }
}
