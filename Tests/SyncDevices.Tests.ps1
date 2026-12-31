#Requires -Version 7.0
#Requires -Modules Pester

# The list and device routes of sync protocol 2 over HTTP, by docs/SYNC-API.md. Every key, name and token is made up
# when the tests run, but for those of the document's own examples.

BeforeDiscovery {
    $path = @{ stop = "/v2/devices/$('0' * 31)2/stop"; state = "/v2/join/$('0' * 31)1" }
    $tokenRoutes = @(
        @{ Name = 'GET /v2/list'; Method = 'GET'; Path = '/v2/list' }
        @{ Name = 'POST /v2/invites'; Method = 'POST'; Path = '/v2/invites' }
        @{ Name = 'GET /v2/joins'; Method = 'GET'; Path = '/v2/joins' }
        @{ Name = 'POST /v2/devices/:id/stop'; Method = 'POST'; Path = $path.stop }
    )
    $stoppedRoutes = $tokenRoutes | Where-Object Name -NE 'GET /v2/list'
    # Each route with a request that is right, made by Get-RightBody.
    $allRoutes = $tokenRoutes + @(
        @{ Name = 'POST /v2/first'; Method = 'POST'; Path = '/v2/first' }
        @{ Name = 'PUT /v2/list'; Method = 'PUT'; Path = '/v2/list' }
        @{ Name = 'POST /v2/join'; Method = 'POST'; Path = '/v2/join' }
        @{ Name = 'GET /v2/join/:id'; Method = 'GET'; Path = $path.state }
    )
    $noObject = @(
        @{ Name = 'no body'; Text = '' }
        @{ Name = 'no JSON'; Text = 'made-up' }
        @{ Name = 'a list of JSON'; Text = '[]' }
        @{ Name = 'a text of JSON'; Text = '"made-up"' }
        @{ Name = 'null'; Text = 'null' }
        @{ Name = 'an empty object'; Text = '{}' }
        @{ Name = 'JSON that goes on'; Text = '{}{}' }
        @{ Name = 'a field whose name is no text'; Text = '{"\ud800":1}' }
        @{ Name = 'lists 100 deep'; Text = "{""a"":$('[' * 100)$(']' * 100)}" }
    )

    # What breaks one sentence on the form of a list. $l is the list. The answer is 400, but for the one with a word of its own.
    $wrongLists = @(
        @{ Name = 'eleven members'; Word = 'too-many-devices'; Edit = { $l.members = @(1..11 | ForEach-Object { New-Member $_ }) } }
        @{ Name = 'no members'; Edit = { $l.members = @() } }
        @{ Name = 'an ID twice among the members'; Edit = { $l.members[1].deviceId = $l.members[0].deviceId } }
        @{ Name = 'an ID in members and former'; Edit = { $l.former = @(New-Former 2) } }
        @{ Name = 'an ID twice in former'; Edit = { $l.former = @((New-Former 3), (New-Former 3)) } }
        @{ Name = 'a token hash twice'; Edit = { $l.members[1].tokenHash = $l.members[0].tokenHash } }
        @{ Name = 'a public key twice'; Edit = { $l.members[1].publicKey = $l.members[0].publicKey } }
        @{ Name = 'a signing key twice'; Edit = { $l.members[1].signingKey = $l.members[0].signingKey } }
        @{ Name = '2,001 entries in vouched'; Edit = { $l.vouched = @(1..2001 | ForEach-Object { New-Id $_ 64 }) } }
        @{ Name = 'an entry twice in vouched'; Edit = { $l.vouched = @((New-Id 1 64), (New-Id 1 64)) } }
        @{ Name = 'another vault ID'; Edit = { $l.vaultId = New-RandomHex 16 } }
        @{ Name = 'another owner key'; Edit = { $l.ownerKey = (New-StrongboxSigningKey).PublicKey } }
        @{ Name = 'a | in a public key'; Edit = { $l.members[1].publicKey += '|x' } }
        @{ Name = 'a | in a signing key'; Edit = { $l.members[1].signingKey = '|' + $l.members[1].signingKey.Substring(1) } }
        @{ Name = 'a public key of 2,001 characters'; Edit = { $l.members[1].publicKey = 'age1' + 'q' * 1997 } }
        @{ Name = 'a signing key on another curve'; Edit = { $l.members[1].signingKey = [Convert]::ToBase64String([System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP384).ExportSubjectPublicKeyInfo()) } }
        @{ Name = 'a name of 101 bytes'; Edit = { $l.members[1].name = 'n' * 101 } }
        @{ Name = 'a name with a control character'; Edit = { $l.members[1].name = "a$([char]7)" } }
        @{ Name = 'an empty name'; Edit = { $l.members[1].name = '' } }
        @{ Name = 'a token hash in upper case'; Edit = { $l.members[1].tokenHash = 'A' * 64 } }
        @{ Name = 'keys that are no base64'; Edit = { $l.members[1].keys = '###' } }
        @{ Name = 'another format'; Edit = { $l.format = 3 } }
        @{ Name = 'version 0'; Edit = { $l.version = 0 } }
        @{ Name = 'a version above 64 bits'; Edit = { $l.version = [bigint]::Parse('9223372036854775808') } }
        @{ Name = 'a version that is a text'; Edit = { $l.version = '2' } }
        @{ Name = 'no former'; Edit = { $l.Remove('former') } }
        @{ Name = 'no vouched'; Edit = { $l.Remove('vouched') } }
    )
}

BeforeAll {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Get-Module StrongboxSync | Remove-Module -Force
    Import-Module (Join-Path $repoRoot 'server' 'StrongboxSync.psm1') -Force -DisableNameChecking
    . (Join-Path $PSScriptRoot 'fixtures' 'SyncHttp.ps1')
    # The keys and signatures of the tests do not depend on what the server loads.
    . (Join-Path $repoRoot 'Strongbox' 'Private' 'SyncTrust.ps1')

    function New-RandomHex([int] $Bytes) { [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes($Bytes)).ToLowerInvariant() }
    function Get-Sha256([byte[]] $Bytes) { [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant() }

    $owner = New-StrongboxSigningKey
    $vaultId = New-RandomHex 16
    # Devices 1 to 12. An ID is that of its number, so that a path in a test can name it.
    $devices = @{}
    foreach ($n in 1..12) {
        $token = [Convert]::ToBase64String([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
        $devices[$n] = [pscustomobject]@{
            Id = New-Id $n; Name = "made-up-$(New-RandomHex 4)"; PublicKey = "age1$(New-RandomHex 20)"; SigningKey = (New-StrongboxSigningKey).PublicKey
            Token = $token; TokenHash = Get-Sha256 ([System.Text.Encoding]::UTF8.GetBytes($token))
        }
    }
    # Send takes the token of a device by its number.
    function New-Token([int] $Device) { $devices[$Device].Token }

    function New-Member([int] $Device) {
        $one = $devices[$Device]
        [ordered]@{ deviceId = $one.Id; name = $one.Name; publicKey = $one.PublicKey; signingKey = $one.SigningKey; tokenHash = $one.TokenHash; keys = 'bWFkZS11cA==' }
    }
    function New-Former([int] $Device) { [ordered]@{ deviceId = $devices[$Device].Id; name = $devices[$Device].Name; signingKey = $devices[$Device].SigningKey } }
    function New-Signed([long] $Version, [int[]] $Member, [int[]] $Former = @(), [scriptblock] $Edit = {}, $Key = $owner) {
        # A list with its hash and the body that brings it.
        $l = [ordered]@{
            format = 2; vaultId = $vaultId; version = $Version; ownerKey = $owner.PublicKey
            members = @(foreach ($one in $Member) { New-Member $one }); former = @(foreach ($one in $Former) { New-Former $one }); vouched = @()
        }
        . $Edit
        New-SignedText (ConvertTo-Json $l -Depth 8 -Compress) $Key
    }
    function New-SignedText([string] $Text, $Key = $owner) {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = Get-Sha256 $bytes
        $body = [ordered]@{ list = [Convert]::ToBase64String($bytes); signature = New-StrongboxSignature -Kind list -Field $hash -PrivateKey $Key.PrivateKey }
        [pscustomobject]@{ Hash = $hash; Body = $body }
    }
    function Send-List($Signed, [string] $MadeFrom, [hashtable] $Headers = @{}) {
        Wait-Answer (Start-List $Signed $MadeFrom $Headers)
    }
    function Start-List($Signed, [string] $MadeFrom, [hashtable] $Headers = @{}) {
        $body = [ordered]@{ list = $Signed.Body.list; signature = $Signed.Body.signature }
        if ($MadeFrom) { $body.madeFrom = $MadeFrom }
        Start-Send PUT '/v2/list' -Body $body -Headers $Headers -NoToken
    }
    function Send-First($Body, [string] $Token = $adminToken, [hashtable] $Headers = @{}) { Send POST '/v2/first' -Body $Body -Token $Token -Headers $Headers }
    function Reset-Vault([int[]] $Member = 1) {
        # An empty server that gets its first list over HTTP, and a second one when there are more members. Returns the last.
        Clear-Server $server
        $list = New-Signed 1 $Member[0]
        $answer = Send-First $list.Body
        "$($answer.Status) $($answer.Text)" | Should -BeExactly "200 {""listHash"":""$($list.Hash)""}"
        if ($Member.Count -gt 1) {
            $list = New-Signed 2 $Member
            Assert-Stored (Send-List $list) $list
        }
        $list
    }
    function Assert-Stored($Answer, $Signed) {
        "$($Answer.Status) $($Answer.Text)" | Should -BeExactly "200 {""listHash"":""$($Signed.Hash)""}"
        Assert-Counts $Signed
    }
    function Assert-Counts($Signed) {
        # The server holds this list, its members and no other.
        $row = Invoke-SqliteQuery -DataSource $server.Db -Query 'SELECT * FROM list'
        "$($row.list_hash) $($row.list) $($row.signature)" | Should -BeExactly "$($Signed.Hash) $($Signed.Body.list) $($Signed.Body.signature)"
        $list = ConvertFrom-Json ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Signed.Body.list)))
        $members = Invoke-SqliteQuery -DataSource $server.Db -Query 'SELECT device_id, token_hash FROM members ORDER BY device_id'
        @($members | ForEach-Object { "$($_.device_id) $($_.token_hash)" }) -join "`n" |
            Should -BeExactly (@($list.members | Sort-Object deviceId | ForEach-Object { "$($_.deviceId) $($_.tokenHash)" }) -join "`n")
    }

    function New-JoinBody([string] $InviteId, [int] $Device = 9, [hashtable] $More = @{}) {
        $one = $devices[$Device]
        $join = [ordered]@{ inviteId = $InviteId; name = $one.Name; publicKey = $one.PublicKey; signingKey = $one.SigningKey; tokenHash = $one.TokenHash; hmac = New-RandomHex 32 }
        foreach ($name in $More.Keys) { $join[$name] = $More[$name] }
        $join
    }
    function Add-Field([System.Collections.IDictionary] $Body, [string] $Name, $Value) {
        # The body with one field more, behind the others.
        $more = [ordered]@{}
        foreach ($key in $Body.Keys) { $more[$key] = $Body[$key] }
        $more[$Name] = $Value
        $more
    }
    function New-Invite([int] $Device = 1) {
        $id = New-RandomHex 16
        (Send POST '/v2/invites' -Device $Device -Body @{ inviteId = $id }).Status | Should -Be 200
        $id
    }
    function Get-State([string] $InviteId) {
        $answer = Send GET "/v2/join/$InviteId" -NoToken
        $answer.Status -eq 200 ? $answer.Json.state : $answer.Status
    }
    function Get-RightBody([string] $Name) {
        # For a vault with the members 1 and 2 whose list has version 2.
        switch ($Name) {
            'POST /v2/first' { (New-Signed 1 1).Body }
            'PUT /v2/list' { (New-Signed 3 1, 2).Body }
            'POST /v2/invites' { @{ inviteId = New-RandomHex 16 } }
            'POST /v2/join' { New-JoinBody (New-RandomHex 16) }
        }
    }
    function Send-AtOnce([scriptblock] $Start, [int] $Least = 2, [string] $End = 'COMMIT') {
        # Real requests that all wait for the lock of the database, two of them with their checks behind them. The
        # server has two threads, so the others come after these. End are the statements that let the lock go.
        # Returns the answers in the order of the requests.
        $turns = @(Get-Content -LiteralPath $turnFile).Count
        $sending = Use-Database 'BEGIN IMMEDIATE' {
            $sending = @(& $Start)
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            while (@(Get-Content -LiteralPath $turnFile | Select-Object -Skip $turns | Where-Object { $_ -match ' begins ' }).Count -lt $Least) {
                if ($watch.Elapsed.TotalSeconds -gt 30) { throw 'The requests did not begin.' }
                Start-Sleep -Milliseconds 20
            }
            # Less than the 5 seconds after which a waiting request gets 503.
            Start-Sleep -Milliseconds 1200
            @($sending | Where-Object IsCompleted) | Should -HaveCount 0
            $sending
        } $End
        foreach ($one in $sending) { Wait-Answer $one }
    }
    function Get-Statuses($Answers) { ($Answers.Status | Sort-Object) -join ' ' }

    # The time of the clock as an answer gives it.
    $startTime = $asWritten.Count ? '2030-01-05T09:30:01Z' : ([datetime]'2030-01-05T09:30:01Z').ToUniversalTime()

    if (-not $noLibrary) {
        $turnFile = Join-Path $TestDrive 'turns'
        $server = Wait-Server (Start-Server @{ GateBounds = @{ TurnFile = $turnFile } })
    }
}

AfterAll {
    foreach ($one in $servers) { Stop-Server $one }
    if ($http) { $http.Dispose() }
    Get-Module StrongboxSync | Remove-Module -Force
}

Describe 'The examples of the document' {
    BeforeAll {
        $document = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'docs' 'SYNC-API.md')).Replace("`r`n", "`n")
        function Get-Example([string] $Heading, [int] $Number = 0) {
            # The JSON of a block under this heading.
            $part = [regex]::Match($document, "(?ms)^### ``$([regex]::Escape($Heading))```$(.*?)(?=^##)").Groups[1].Value
            [regex]::Matches($part, '(?s)```json\n(.*?)```')[$Number].Groups[1].Value
        }
        $second = ConvertFrom-Json ([regex]::Match($document, '(?s)```json\n(\{ "format": 2, "vaultId": "[^"]+", "version": 2,.*?)```').Groups[1].Value)
    }
    BeforeEach { Assert-Library }
    It 'the two lists are stored and come back as they were sent' {
        Clear-Server $server
        $first = Get-Example 'POST /v2/first'
        $answer = Send-First $first
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"listHash":"94c8973ea2f3ff3297ae438408b7ff9d796262c7aa40271fbec799cc598ec707"}'

        $body = ConvertFrom-Json (Get-Example 'PUT /v2/list') -AsHashtable
        $body.list = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $second -Depth 5 -Compress)))
        $answer = Send PUT '/v2/list' -Body $body -NoToken
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"listHash":"16aa1bde48bce8e97284effdef6c94dc04fbae8a5e2be0672e1673bdecce5c07"}'
        $row = Invoke-SqliteQuery -DataSource $server.Db -Query 'SELECT * FROM list'
        "$($row.list) $($row.signature) $($row.version)" | Should -BeExactly "$($body.list) $($body.signature) 2"
    }
    It 'the invite, the join and the stop' {
        Reset-Vault 1, 2 | Out-Null
        Set-Clock $server '2030-01-05T09:30:00Z'
        $answer = Send POST '/v2/invites' -Body (Get-Example 'POST /v2/invites')
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"expiresAt":"2030-01-05T09:40:00Z"}'
        Get-State '08352beb8e2c2e15770b23fa66cb9c17' | Should -BeExactly 'open'
        Set-Clock $server '2030-01-05T09:31:00Z'
        $answer = Send POST '/v2/join' -Body (Get-Example 'POST /v2/join') -NoToken
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"state":"waiting"}'
        $answer = Send GET '/v2/joins'
        "$($answer.Status) $($answer.Text)" | Should -BeExactly "200 $(ConvertTo-Json (ConvertFrom-Json (Get-Example 'GET /v2/joins') @asWritten) -Depth 5 -Compress)"
        Set-Clock $server '2030-01-06T08:00:00Z'
        $answer = Send POST "/v2/devices/$(New-Id 2)/stop"
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"stoppedAt":"2030-01-06T08:00:00Z"}'
    }
}

Describe 'A device from its invite to its removal' {
    BeforeEach { Assert-Library }
    It 'joins with the owner''s list and is refused after the next one' {
        $first = Reset-Vault 1
        $answer = Send GET '/v2/list'
        "$($answer.Status) $($answer.Text)" | Should -BeExactly "200 {""list"":""$($first.Body.list)"",""signature"":""$($first.Body.signature)"",""stops"":[]}"

        $invite = New-Invite
        Get-State $invite | Should -BeExactly 'open'
        $answer = Send GET '/v2/joins'
        "$($answer.Status) $($answer.Text)" | Should -BeExactly '200 {"joins":[]}'
        $join = New-JoinBody $invite 2
        (Send POST '/v2/join' -Body $join -NoToken).Text | Should -BeExactly '{"state":"waiting"}'
        Get-State $invite | Should -BeExactly 'waiting'
        # The join alone lets nobody in.
        Assert-Answer (Send GET '/v2/list' -Device 2) 401 'unauthorized'
        $shown = (Send GET '/v2/joins').Json.joins
        $shown | Should -HaveCount 1
        ConvertTo-Json $shown[0] -Compress | Should -BeExactly (ConvertTo-Json (Add-Field $join askedAt $startTime) -Compress)

        $both = New-Signed 2 1, 2
        Assert-Stored (Send-List $both $first.Hash) $both
        Get-State $invite | Should -BeExactly 'done'
        (Send GET '/v2/joins').Text | Should -BeExactly '{"joins":[]}'
        (Send GET '/v2/list' -Device 2).Json.list | Should -BeExactly $both.Body.list
        # The same join sent again gives the same answer.
        (Send POST '/v2/join' -Body $join -NoToken).Text | Should -BeExactly '{"state":"waiting"}'

        $one = New-Signed 3 1 2
        Assert-Stored (Send-List $one $both.Hash) $one
        foreach ($path in '/v2/list', '/v2/joins', '/v2/items') { Assert-Answer (Send GET $path -Device 2) 401 'unauthorized' }
        (Send GET '/v2/list').Json.list | Should -BeExactly $one.Body.list
    }
}

Describe 'Who may call' {
    BeforeAll { if (-not $noLibrary) { $list = Reset-Vault 1, 2 } }
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { foreach ($table in 'failures', 'stops') { Invoke-SqliteQuery -DataSource $server.Db -Query "DELETE FROM $table" } }
    }
    It 'gives the same 401 for <Name>, also to the admin token' -ForEach $tokenRoutes {
        $answers = @(
            Send $Method $Path -NoToken
            Send $Method $Path -Token 'made-up-and-wrong'
            Send $Method $Path -Token $adminToken
            Send $Method $Path -Device 3
            Send $Method $Path -Token $devices[1].TokenHash
        )
        foreach ($answer in $answers) {
            Assert-Answer $answer 401 'unauthorized'
            $answer.Headers | Should -BeExactly $answers[0].Headers
        }
        Get-Stored stops | Should -Be 0
    }
    It 'gives 429 for <Name> after ten failures, and still answers a member there' -ForEach $tokenRoutes {
        $from = @{ 'CF-Connecting-IP' = '192.0.2.5' }
        foreach ($n in 1..10) { (Send $Method $Path -Token 'wrong' -Headers $from).Status | Should -Be 401 }
        Assert-Answer (Send $Method $Path -Token 'wrong' -Headers $from) 429 'too-many-failures'
        (Send $Method $Path -Body (Get-RightBody $Name) -Headers $from).Status | Should -Be 200
    }
    It 'gives a stopped device 403 for <Name>' -ForEach $stoppedRoutes {
        (Send POST "/v2/devices/$(New-Id 1)/stop" -Device 2).Status | Should -Be 200
        Assert-Answer (Send $Method $Path -Body (Get-RightBody $Name)) 403 'stopped'
        Get-Stored stops | Should -Be 1
    }
    It 'lets a stopped device read the list and bring one' {
        (Send POST "/v2/devices/$(New-Id 1)/stop" -Device 2).Status | Should -Be 200
        $answer = Send GET '/v2/list'
        $answer.Status | Should -Be 200
        $answer.Json.list | Should -BeExactly $list.Body.list
        ConvertTo-Json @($answer.Json.stops) -Compress | Should -BeExactly (ConvertTo-Json @([ordered]@{
                    deviceId = New-Id 1; stoppedBy = New-Id 2; stoppedAt = $startTime
                }) -Compress)
        (Send PUT '/v2/list' -Body $list.Body).Status | Should -Be 200
    }
    It 'ignores a token where none is needed' {
        foreach ($token in 'wrong', $adminToken, $devices[1].Token) {
            (Send PUT '/v2/list' -Body $list.Body -Token $token).Status | Should -Be 200
            (Send PUT '/v2/list' -Body (New-Signed 9 1 -Key (New-StrongboxSigningKey)).Body -Token $token -Headers @{ 'CF-Connecting-IP' = '192.0.2.6' }).Status | Should -Be 401
            Assert-Answer (Send GET "/v2/join/$(New-RandomHex 16)" -Token $token) 404 'not-found'
            Assert-Answer (Send POST '/v2/join' -Body (New-JoinBody (New-RandomHex 16)) -Token $token) 404 'not-found'
        }
        (Invoke-SqliteQuery -DataSource $server.Db -Query 'SELECT address, count FROM failures' | ConvertTo-Json -Compress) | Should -BeExactly '{"address":"192.0.2.6","count":"3"}'
    }
    It 'gives 404 for <Method> <Path>' -ForEach @(
        @{ Method = 'GET'; Path = '/v2/first' }
        @{ Method = 'POST'; Path = '/v2/list' }
        @{ Method = 'DELETE'; Path = '/v2/list' }
        @{ Method = 'GET'; Path = '/v2/invites' }
        @{ Method = 'GET'; Path = '/v2/join' }
        @{ Method = 'GET'; Path = '/V2/List' }
        @{ Method = 'GET'; Path = "/v2/devices/$('0' * 31)2/stop" }
    ) { Assert-Answer (Send $Method $Path) 404 'not-found' }
}

Describe 'Every list and device route' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Reset-Vault 1, 2 | Out-Null }
    }
    It 'gives 503 for <Name> when the database stays busy' -ForEach $allRoutes {
        Use-Database 'PRAGMA locking_mode = EXCLUSIVE;BEGIN IMMEDIATE;DELETE FROM health' {
            Assert-Answer (Send $Method $Path -Body (Get-RightBody $Name) -Token ($Name -eq 'POST /v2/first' ? $adminToken : $devices[1].Token)) 503 'busy'
        } 'ROLLBACK'
    }
    It 'gives 500 for <Name> when the database is broken, and logs nothing of the request' -ForEach $allRoutes {
        $table = $Path -like '*list' -or $Path -like '*first' ? 'list' : ($Path -like '*stop' ? 'stops' : 'invites')
        $body = Get-RightBody $Name
        Invoke-SqliteQuery -DataSource $server.Db -Query "ALTER TABLE $table RENAME TO elsewhere"
        try { Assert-Answer (Send $Method $Path -Body $body -Token ($Name -eq 'POST /v2/first' ? $adminToken : $devices[1].Token)) 500 'server-error' }
        finally { Invoke-SqliteQuery -DataSource $server.Db -Query "ALTER TABLE elsewhere RENAME TO $table" }
        $line = Get-Content -LiteralPath $server.Log | Where-Object { $_ -like '* error *' } | Select-Object -Last 1
        $line | Should -BeLike "*no such table: $table*"
        foreach ($name in $body.Keys) { $line | Should -Not -BeLike "*$($body[$name])*" }
    }
}

Describe 'POST /v2/first' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { Clear-Server $server }
    }
    It 'gives 409 as soon as there is a list, whatever the token and the body' {
        $list = Reset-Vault 1
        $other = New-StrongboxSigningKey
        $next = New-Signed 1 2 -Key $other -Edit { $l.ownerKey = $other.PublicKey }
        foreach ($token in $adminToken, 'wrong', $devices[1].Token) {
            foreach ($body in $next.Body, $list.Body, 'made-up', ('x' * 1048577)) { Assert-Answer (Send-First $body $token) 409 'conflict' }
        }
        Assert-Answer (Send POST '/v2/first' -Body $next.Body -NoToken) 409 'conflict'
        Assert-Counts $list
        Get-Stored failures | Should -Be 0
    }
    It 'gives 401 for another token, before 413 and 400, and stores nothing' {
        $first = New-Signed 1 1
        Assert-Answer (Send POST '/v2/first' -Body $first.Body -NoToken) 401 'unauthorized'
        foreach ($body in $first.Body, 'made-up', ('x' * 1048577)) { Assert-Answer (Send-First $body 'wrong') 401 'unauthorized' }
        Assert-Answer (Send-First $first.Body "$adminToken-") 401 'unauthorized'
        Assert-Answer (Send-First $first.Body $devices[1].Token) 401 'unauthorized'
        Get-Stored list | Should -Be 0
        Get-Stored failures | Should -Be 1
    }
    It 'gives 429 after ten failures, and still takes the admin token there' {
        $from = @{ 'CF-Connecting-IP' = '192.0.2.5' }
        $first = New-Signed 1 1
        foreach ($n in 1..10) { Assert-Answer (Send-First $first.Body 'wrong' $from) 401 'unauthorized' }
        Assert-Answer (Send-First $first.Body 'wrong' $from) 429 'too-many-failures'
        Assert-Stored (Send-First $first.Body $adminToken $from) $first
    }
    It 'gives 400 for a signature that does not fit the key inside' {
        $first = New-Signed 1 1 -Key (New-StrongboxSigningKey)
        Assert-Answer (Send-First $first.Body) 400 'bad-request'
        $first = New-Signed 1 1
        Assert-Answer (Send-First @{ list = (New-Signed 1 2).Body.list; signature = $first.Body.signature }) 400 'bad-request'
        Get-Stored list | Should -Be 0
        Get-Stored failures | Should -Be 0
    }
    It 'gives 400 for <Name>' -ForEach ($noObject + @(
            @{ Name = 'version 2'; Edit = { $l.version = 2 } }
            @{ Name = 'two members'; Edit = { $l.members = @((New-Member 1), (New-Member 2)) } }
            @{ Name = 'eleven members'; Edit = { $l.members = @(1..11 | ForEach-Object { New-Member $_ }) } }
            @{ Name = 'a former member'; Edit = { $l.former = @(New-Former 2) } }
            @{ Name = 'a hash in vouched'; Edit = { $l.vouched = @(New-Id 1 64) } }
            @{ Name = 'an owner key that is none'; Edit = { $l.ownerKey = 'made-up' } }
            @{ Name = 'a member without a token hash'; Edit = { $l.members[0].Remove('tokenHash') } }
        )) {
        $body = if ($Edit) { (New-Signed 1 1 -Edit $Edit).Body } else { $Text }
        Assert-Answer (Send-First $body) 400 'bad-request'
        Get-Stored list | Should -Be 0
    }
    It 'gives 400 without <_> and for one that is no text' -ForEach 'list', 'signature' {
        foreach ($value in $null, 5, $true, @(), @{}, '###') {
            $body = (New-Signed 1 1).Body
            $body[$_] = $value
            Assert-Answer (Send-First $body) 400 'bad-request'
        }
    }
    It 'takes a body of 1,048,576 bytes and gives 413 for one more' {
        $first = New-Signed 1 1
        $text = ConvertTo-Json $first.Body -Compress
        Assert-Answer (Send-First $text.PadRight(1048577)) 413 'too-large'
        Assert-Answer (Send-First ('x' * 1048577)) 413 'too-large'
        Assert-Stored (Send-First $text.PadRight(1048576)) $first
    }
}

Describe 'PUT /v2/list' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { $held = Reset-Vault 1, 2 }
    }
    It 'gives 413 before 400' { Assert-Answer (Send PUT '/v2/list' -Body ('x' * 1048577) -NoToken) 413 'too-large' }
    It 'gives 400 before 404 for <Name>' -ForEach ($noObject + @(
            @{ Name = 'a list that is no base64'; Body = @{ list = '###'; signature = 'AA==' } }
            @{ Name = 'a list with a blank in its base64'; Body = @{ list = 'AA ='; signature = 'AA==' } }
            @{ Name = 'a list that is a number'; Body = @{ list = 5; signature = 'AA==' } }
            @{ Name = 'a signature that is no base64'; Body = @{ list = 'AA=='; signature = '###' } }
            @{ Name = 'no signature'; Body = @{ list = 'AA==' } }
            @{ Name = 'two lists'; Body = '{"list":"AA==","list":"AA==","signature":"AA=="}' }
        )) {
        Clear-Server $server
        Assert-Answer (Send PUT '/v2/list' -Body ($Body ?? $Text) -NoToken) 400 'bad-request'
        Get-Stored failures | Should -Be 0
    }
    It 'takes no list with half of a surrogate pair in <Where>, which would be the last one' -ForEach @(
        @{ Where = 'a text'; More = 'made-1' }
        @{ Where = 'a name'; More = @{ 'made-1' = 1 } }
    ) {
        function New-Broken([long] $Version) {
            $list = New-Signed $Version 1 -Edit { $l.more = $More }
            New-SignedText ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($list.Body.list)).Replace('made-1', '\ud800'))
        }
        Clear-Server $server
        Assert-Answer (Send-First (New-Broken 1).Body) 400 'bad-request'
        Reset-Vault 1 | Out-Null
        Assert-Answer (Send-List (New-Broken 2)) 400 'bad-request'
        $next = New-Signed 2 1, 2
        Assert-Stored (Send-List $next) $next
    }
    It 'ends at the first field whose name is no text' {
        # A body with 90,000 such names comes from a stranger and may cost no more than one with as many good names.
        $times = foreach ($name in '\ud800', 'made-1') {
            $body = [System.Text.Encoding]::UTF8.GetBytes('{' + ("""$name"":0," * 90000) + '"list":"AA=="}')
            @(foreach ($n in 1..4) {
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                Assert-Answer (Send PUT '/v2/list' -Body $body -NoToken) 400 'bad-request'
                $watch.Elapsed.TotalMilliseconds
            }) | Sort-Object | Select-Object -First 1
        }
        $times[0] | Should -BeLessThan (4 * $times[1])
    }
    It 'gives 404 before 401 without a list, also for a list with the owner''s signature' {
        Clear-Server $server
        Assert-Answer (Send-List (New-Signed 1 1)) 404 'not-found'
        Assert-Answer (Send-List (New-Signed 1 1 -Key (New-StrongboxSigningKey))) 404 'not-found'
        Get-Stored failures | Should -Be 0
        Get-Stored list | Should -Be 0
    }
    It 'gives 401 for <Name>' -ForEach @(
        @{ Name = 'a list that a thief signed'; Make = { New-Signed 3 1, 2, 3 -Key (New-StrongboxSigningKey) } }
        @{ Name = 'a list that a thief signed with their own key inside'; Make = { $thief = New-StrongboxSigningKey; New-Signed 3 1, 2, 3 -Key $thief -Edit { $l.ownerKey = $thief.PublicKey } } }
        @{ Name = 'the signature of another list'; Make = { $list = New-Signed 3 1, 2, 3; $list.Body.signature = $held.Body.signature; $list } }
        @{ Name = 'a signature of another length'; Make = { $list = New-Signed 3 1, 2, 3; $list.Body.signature = 'AA=='; $list } }
        @{ Name = 'an empty signature'; Make = { $list = New-Signed 3 1, 2, 3; $list.Body.signature = ''; $list } }
        @{ Name = 'a signature of zeros'; Make = { $list = New-Signed 3 1, 2, 3; $list.Body.signature = [Convert]::ToBase64String([byte[]]::new(64)); $list } }
        @{ Name = 'the list that counts, with another signature'; Make = { $list = New-Signed 2 1, 2 -Key (New-StrongboxSigningKey); $list } }
        @{ Name = 'a wrong signature on a list that is not right, before 400 and 409'; Make = { New-Signed 1 1 -Key (New-StrongboxSigningKey) -Edit { $l.members = @(1..11 | ForEach-Object { New-Member $_ }) } } }
        @{ Name = 'a wrong signature on what is no list'; Make = { New-SignedText 'made-up' (New-StrongboxSigningKey) } }
    ) {
        $list = & $Make
        Assert-Answer (Send-List $list) 401 'unauthorized'
        Assert-Answer (Send-List $list $held.Hash) 401 'unauthorized'
        Assert-Answer (Send-List $list 'made-up') 401 'unauthorized'
        Assert-Counts $held
        Assert-Answer (Send GET '/v2/list' -Device 3) 401 'unauthorized'
    }
    It 'refuses a list with <Name>, before it looks at madeFrom' -ForEach $wrongLists {
        $list = New-Signed 3 1, 2 -Edit $Edit
        $status = $Word ? 409 : 400
        $Word ??= 'bad-request'
        foreach ($madeFrom in '', $held.Hash, (New-Id 1 64)) { Assert-Answer (Send-List $list $madeFrom) $status $Word }
        Assert-Counts $held
        Get-Stored failures | Should -Be 0
    }
    It 'gives 400 for a signed text that is no list: <_>' -ForEach '', 'made-up', '[]', 'null' {
        $empty = $_
        $list = New-SignedText $empty
        Assert-Answer (Send-List $list) 400 'bad-request'
        Assert-Counts $held
    }
    It 'gives 400 for a madeFrom that is no hash before 409 for eleven members' {
        Assert-Answer (Send-List (New-Signed 3 (1..11)) 'made-up') 400 'bad-request'
    }
    It 'gives 400 for a madeFrom that is no hash, also with the list that counts' {
        foreach ($wrong in '', 'made-up', $held.Hash.ToUpperInvariant().Replace('0', 'A'), "$($held.Hash)`n", 5, $false, @($held.Hash)) {
            foreach ($list in $held, (New-Signed 3 1)) {
                Assert-Answer (Send PUT '/v2/list' -Body (Add-Field $list.Body madeFrom $wrong) -NoToken) 400 'bad-request'
            }
        }
        Assert-Answer (Send PUT '/v2/list' -Body (ConvertTo-Json (Add-Field (New-Signed 3 1).Body madeFrom $held.Hash)).Replace('"madeFrom"', '"madeFrom":null,"madeFrom"') -NoToken) 400 'bad-request'
        Assert-Counts $held
    }
    It 'gives 200 for the list that counts already, whatever madeFrom says, and changes nothing' {
        $invite = New-Invite
        (Send POST "/v2/devices/$(New-Id 2)/stop").Status | Should -Be 200
        foreach ($madeFrom in '', $held.Hash, (New-Id 1 64)) { Assert-Stored (Send-List $held $madeFrom) $held }
        Get-State $invite | Should -BeExactly 'open'
        Get-Stored stops | Should -Be 1
    }
    It 'gives 409 for a greater list that was made from another one' {
        # Two devices make a list at once: the second does not know the first one's.
        $first = New-Signed 3 1 2
        Assert-Stored (Send-List $first $held.Hash) $first
        $second = New-Signed 9 1, 2, 3
        Assert-Answer (Send-List $second $held.Hash) 409 'conflict'
        Assert-Counts $first
        Assert-Answer (Send GET '/v2/list' -Device 2) 401 'unauthorized'
    }
    It 'gives 409 for a lesser list, with or without madeFrom' {
        # An old list, brought by the device that the next one removed.
        $next = New-Signed 3 1 2
        Assert-Stored (Send-List $next $held.Hash) $next
        foreach ($madeFrom in '', $next.Hash) { Assert-Answer (Send-List $held $madeFrom) 409 'conflict' }
        Assert-Counts $next
        Assert-Answer (Send GET '/v2/list' -Device 2) 401 'unauthorized'
    }
    It 'takes the greater hash of two lists of one version, whichever comes first' {
        $lesser, $greater = 1..2 | ForEach-Object { New-Signed 3 1, 2 -Edit { $l.vouched = @(New-RandomHex 32) } } | Sort-Object Hash
        Assert-Stored (Send-List $lesser) $lesser
        Assert-Stored (Send-List $greater) $greater
        Assert-Answer (Send-List $lesser) 409 'conflict'
        Assert-Counts $greater
    }
    It 'compares versions as 64-bit numbers' {
        $high = New-Signed ([long]::MaxValue - 1) 1, 2
        Assert-Stored (Send-List $high) $high
        Assert-Answer (Send-List (New-Signed ([long]::MaxValue - 2) 1, 2)) 409 'conflict'
        $highest = New-Signed ([long]::MaxValue) 1, 2
        Assert-Stored (Send-List $highest) $highest
    }
    It 'stores ten members with 2,000 hashes in a body of 1,048,576 bytes, and gives 413 for one more' {
        $size = {
            param([int] $Keys)
            New-Signed 3 (1..10) -Edit {
                $l.vouched = @(1..2000 | ForEach-Object { New-Id $_ 64 })
                foreach ($entry in $l.members) { $entry.publicKey = 'age1' + (Get-Sha256 ([System.Text.Encoding]::UTF8.GetBytes($entry.deviceId))).PadRight(1955, 'q') }
                $l.members[0].keys = [Convert]::ToBase64String([byte[]]::new($Keys))
            }
        }
        $small = & $size 3
        $room = 1048576 - (ConvertTo-Json (Add-Field $small.Body madeFrom $held.Hash) -Compress).Length
        # Base64 in base64 takes 16 characters for 9 bytes.
        $large = & $size (3 + 9 * [Math]::Floor($room / 16))
        $text = ConvertTo-Json (Add-Field $large.Body madeFrom $held.Hash) -Compress
        $text.Length | Should -BeGreaterThan 1048500
        Assert-Answer (Send PUT '/v2/list' -Body $text.PadRight(1048577) -NoToken) 413 'too-large'
        Assert-Counts $held
        Assert-Stored (Send PUT '/v2/list' -Body $text.PadRight(1048576) -NoToken) $large
        (Send GET '/v2/list' -Device 10).Json.list | Should -BeExactly $large.Body.list
    }
    It 'takes a valid list from an address that has used up its failures' {
        # A restored server has forgotten device 3, which brings the list that names it.
        $from = @{ 'CF-Connecting-IP' = '192.0.2.5' }
        $false3 = New-Signed 3 1, 2, 3 -Key (New-StrongboxSigningKey)
        foreach ($n in 1..5) {
            Assert-Answer (Send-List $false3 -Headers $from) 401 'unauthorized'
            Assert-Answer (Send GET '/v2/list' -Device 3 -Headers $from) 401 'unauthorized'
        }
        Assert-Answer (Send-List $false3 -Headers $from) 429 'too-many-failures'
        Assert-Answer (Send GET '/v2/list' -Device 3 -Headers $from) 429 'too-many-failures'
        # Signed by the owner and refused for another reason is no failure to sign in.
        Assert-Answer (Send-List (New-Signed 1 1) -Headers $from) 409 'conflict'
        $list = New-Signed 3 1, 2, 3
        Assert-Stored (Send-List $list -Headers $from) $list
        (Send GET '/v2/list' -Device 3 -Headers $from).Status | Should -Be 200
    }
    It 'shows a device that was removed meanwhile no list' {
        # Between the check of its token and the reading of the list.
        $answer = & (Get-Module StrongboxSync) { param($Request) Get-StrongboxSyncListAnswer $Request } ([pscustomobject]@{ DbPath = $server.Db; DeviceId = New-Id 3 })
        $answer.Status | Should -Be 401
    }
}

Describe 'Invites and joins' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { $held = Reset-Vault 1, 2 }
    }
    It 'gives 400 for <Name> at POST /v2/invites' -ForEach $noObject { Assert-Answer (Send POST '/v2/invites' -Body $Text) 400 'bad-request' }
    It 'gives 400 for the invite ID <_>' -ForEach '""', '5', 'null', '["00000000000000000000000000000001"]', '"0000000000000000000000000000000"', '"0000000000000000000000000000000A"', '"0000000000000000000000000000000\u0000"', '"00000000000000000000000000000001\n"' {
        Assert-Answer (Send POST '/v2/invites' -Body "{""inviteId"":$_}") 400 'bad-request'
        Assert-Answer (Send POST '/v2/join' -Body (ConvertTo-Json (New-JoinBody 'x')).Replace('"x"', $_) -NoToken) 400 'bad-request'
        Get-Stored invites | Should -Be 0
    }
    It 'gives 400 for a right invite ID beside <Name>' -ForEach @(
        @{ Name = 'a field whose name is no text'; Field = '"\ud800":1' }
        @{ Name = 'a text that is no UTF-8'; Field = '"more":"HERE"' }
    ) {
        # Latin-1 writes the last character as the byte FF, which UTF-8 never has.
        $body = [System.Text.Encoding]::Latin1.GetBytes("{""inviteId"":""$(New-Id 1)"",$Field}".Replace('HERE', [string][char]0xFF))
        Assert-Answer (Send POST '/v2/invites' -Body $body) 400 'bad-request'
        Get-Stored invites | Should -Be 0
    }
    It 'gives 409 for an ID that is taken, also by another device' {
        $invite = New-Invite 1
        foreach ($device in 1, 2) { Assert-Answer (Send POST '/v2/invites' -Device $device -Body @{ inviteId = $invite }) 409 'conflict' }
        Get-Stored invites | Should -Be 1
    }
    It 'gives 409 for an eleventh live invite, and takes one when the first ends' {
        New-Invite | Out-Null
        Set-Clock $server '2030-01-05T09:35:00Z'
        foreach ($n in 2..10) { New-Invite | Out-Null }
        Assert-Answer (Send POST '/v2/invites' -Body @{ inviteId = New-RandomHex 16 }) 409 'too-many-invites'
        New-Invite 2 | Out-Null
        Set-Clock $server '2030-01-05T09:40:01Z'
        New-Invite | Out-Null
        Assert-Answer (Send POST '/v2/invites' -Body @{ inviteId = New-RandomHex 16 }) 409 'too-many-invites'
    }
    It 'takes a body of 65,536 bytes and gives 413 for one more, before 400 and 404' {
        $invite = New-RandomHex 16
        foreach ($request in @{ Path = '/v2/invites'; Body = @{ inviteId = $invite } }, @{ Path = '/v2/join'; Body = New-JoinBody $invite }) {
            $text = ConvertTo-Json $request.Body -Compress
            Assert-Answer (Send POST $request.Path -Body $text.PadRight(65537)) 413 'too-large'
            Assert-Answer (Send POST $request.Path -Body ('x' * 65537)) 413 'too-large'
            (Send POST $request.Path -Body $text.PadRight(65536)).Status | Should -Be 200
        }
        Assert-Answer (Send POST '/v2/invites' -Body ('x' * 65537) -Token 'wrong') 401 'unauthorized'
    }
    It 'gives the same 404 for an invite that is unknown, used or expired' {
        $used = New-Invite
        (Send POST '/v2/join' -Body (New-JoinBody $used 8) -NoToken).Status | Should -Be 200
        $answers = @(
            Send POST '/v2/join' -Body (New-JoinBody (New-RandomHex 16)) -NoToken
            Send POST '/v2/join' -Body (New-JoinBody $used 9) -NoToken
            $expired = New-Invite
            Set-Clock $server '2030-01-05T09:40:01Z'
            Send POST '/v2/join' -Body (New-JoinBody $expired) -NoToken
        )
        $answers | Should -HaveCount 3
        foreach ($answer in $answers) {
            Assert-Answer $answer 404 'not-found'
            $answer.Headers | Should -BeExactly $answers[0].Headers
        }
        Get-Stored failures | Should -Be 0
    }
    It 'takes the same join again, and one that differs in <_> not' -ForEach 'name', 'publicKey', 'signingKey', 'tokenHash', 'hmac' {
        $invite = New-Invite
        $join = New-JoinBody $invite
        foreach ($n in 1, 2) { (Send POST '/v2/join' -Body $join -NoToken).Text | Should -BeExactly '{"state":"waiting"}' }
        $other = New-JoinBody $invite 8
        $join[$_] = $other[$_]
        Assert-Answer (Send POST '/v2/join' -Body $join -NoToken) 404 'not-found'
        (Send GET '/v2/joins').Json.joins[0].$_ | Should -Not -BeExactly $other[$_]
    }
    It 'ends an invite and its join after 10 minutes' {
        $open = New-Invite
        $used = New-Invite
        $join = New-JoinBody $used
        (Send POST '/v2/join' -Body $join -NoToken).Status | Should -Be 200
        Set-Clock $server '2030-01-05T09:40:00Z'
        Get-State $open | Should -BeExactly 'open'
        (Send GET '/v2/joins').Json.joins | Should -HaveCount 1
        Set-Clock $server '2030-01-05T09:40:01Z'
        foreach ($invite in $open, $used) { Get-State $invite | Should -Be 404 }
        (Send GET '/v2/joins').Text | Should -BeExactly '{"joins":[]}'
        Assert-Answer (Send POST '/v2/join' -Body $join -NoToken) 404 'not-found'
    }
    It 'ends an invite and its join when its device leaves the list' {
        $open = New-Invite 2
        $used = New-Invite 2
        $kept = New-Invite 1
        (Send POST '/v2/join' -Body (New-JoinBody $used) -NoToken).Status | Should -Be 200
        $next = New-Signed 3 1 2
        Assert-Stored (Send-List $next $held.Hash) $next
        foreach ($invite in $open, $used) { Get-State $invite | Should -Be 404 }
        Assert-Answer (Send POST '/v2/join' -Body (New-JoinBody $open) -NoToken) 404 'not-found'
        Get-State $kept | Should -BeExactly 'open'
        Get-Stored joins | Should -Be 0
    }
    It 'shows a device the joins of its own invites only' {
        $mine = New-Invite 1
        $theirs = New-Invite 2
        foreach ($pair in @($mine, 8), @($theirs, 9)) { (Send POST '/v2/join' -Body (New-JoinBody $pair[0] $pair[1]) -NoToken).Status | Should -Be 200 }
        (Send GET '/v2/joins' -Device 1).Json.joins.inviteId | Should -BeExactly $mine
        (Send GET '/v2/joins' -Device 2).Json.joins.inviteId | Should -BeExactly $theirs
    }
    It 'gives a name back as it was sent' {
        $invite = New-Invite
        $name = 'made "up" \ | <&> ' + [char]0x00E9 + [char]0x2028 + [char]::ConvertFromUtf32(0x1F511)
        (Send POST '/v2/join' -Body (New-JoinBody $invite 9 @{ name = $name }) -NoToken).Status | Should -Be 200
        [string]::Equals((Send GET '/v2/joins').Json.joins[0].name, $name) | Should -BeTrue
    }
    It 'takes the longest name and public key' {
        $more = @{ name = [string][char]0x00E9 * 50; publicKey = 'age1' + 'q' * 1996 }
        (Send POST '/v2/join' -Body (New-JoinBody (New-Invite) 9 $more) -NoToken).Status | Should -Be 200
    }
    It 'gives 400 for <Name> at POST /v2/join' -ForEach $noObject { Assert-Answer (Send POST '/v2/join' -Body $Text -NoToken) 400 'bad-request' }
    It 'gives 400 for a join whose <Field> is <Shown>, and the invite stays open' -ForEach $(
        $wrong = [ordered]@{
            name       = 'null', '5', '""', '"\u0000"', '"a\u0007"', '"a\u0085"', '"a\nb"', '"\ud800"', """$('n' * 101)""", """$('\u00e9' * 51)"""
            publicKey  = 'null', '5', '[]', '""', '"age1"', '"age2abc"', '"age1ABC"', '"age1a|b"', '"age1a b"', '"age1abc\n"', '"age1abc\u0000"', """age1$('q' * 1997)"""
            signingKey = 'null', '5', '""', '"MFkw"', '"c2lnbmF0dXJl"', """MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAD$('A' * 85)A==""", """MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE$('A' * 85)B==""", """MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE$('A' * 84)|A=="""
            tokenHash  = 'null', '5', '""', """$('a' * 63)""", """$('A' * 64)""", """$('a' * 64)\n""", """$('a' * 63)|"""
            hmac       = 'null', '5', '""', """$('a' * 63)""", """$('A' * 64)""", """$('a' * 65)"""
        }
        foreach ($field in $wrong.Keys) { foreach ($json in $wrong[$field]) { @{ Field = $field; Json = $json; Shown = $json.Substring(0, [Math]::Min(50, $json.Length)) } } }
    ) {
        $invite = New-Invite
        $body = (ConvertTo-Json (New-JoinBody $invite 9 @{ $Field = 'HERE' })).Replace('"HERE"', $Json)
        Assert-Answer (Send POST '/v2/join' -Body $body -NoToken) 400 'bad-request'
        # 400 comes before 404.
        Assert-Answer (Send POST '/v2/join' -Body $body.Replace($invite, (New-RandomHex 16)) -NoToken) 400 'bad-request'
        Get-State $invite | Should -BeExactly 'open'
    }
    It 'gives 400 for a field that stands there twice' {
        $invite = New-Invite
        $body = (ConvertTo-Json (New-JoinBody $invite)).Replace('"hmac"', '"tokenHash": "x", "hmac"')
        Assert-Answer (Send POST '/v2/join' -Body $body -NoToken) 400 'bad-request'
        Get-State $invite | Should -BeExactly 'open'
    }
    It 'gives 404 for the state of an invite with the ID <_>' -ForEach 'x', '0000000000000000000000000000000', '0000000000000000000000000000000A', '%30000000000000000000000000000000', '000000000000000000000000000000001' {
        Assert-Answer (Send GET "/v2/join/$_" -NoToken) 404 'not-found'
    }
}

Describe 'POST /v2/devices/:id/stop' {
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { $held = Reset-Vault 1, 2, 3 }
    }
    It 'refuses the stopped device on its next request and keeps the time of the first stop' {
        (Send GET '/v2/items' -Device 2).Status | Should -Be 200
        (Send POST "/v2/devices/$(New-Id 2)/stop").Text | Should -BeExactly '{"stoppedAt":"2030-01-05T09:30:01Z"}'
        foreach ($path in '/v2/items', '/v2/joins') { Assert-Answer (Send GET $path -Device 2) 403 'stopped' }
        Set-Clock $server '2030-01-05T10:00:00Z'
        (Send POST "/v2/devices/$(New-Id 2)/stop").Text | Should -BeExactly '{"stoppedAt":"2030-01-05T09:30:01Z"}'
        (Send POST "/v2/devices/$(New-Id 2)/stop" -Device 3).Text | Should -BeExactly '{"stoppedAt":"2030-01-05T10:00:00Z"}'
        (Send GET '/v2/list' -Device 2).Json.stops.stoppedBy | Should -BeExactly (New-Id 1), (New-Id 3)
    }
    It 'gives 400 for itself and for an ID without its form, and 404 for one that is no member' {
        Assert-Answer (Send POST "/v2/devices/$(New-Id 1)/stop") 400 'bad-request'
        foreach ($id in 'x', '0000000000000000000000000000000', '0000000000000000000000000000000A') { Assert-Answer (Send POST "/v2/devices/$id/stop") 400 'bad-request' }
        Assert-Answer (Send POST "/v2/devices/$(New-Id 4)/stop") 404 'not-found'
        $next = New-Signed 3 1, 2 3
        Assert-Stored (Send-List $next $held.Hash) $next
        Assert-Answer (Send POST "/v2/devices/$(New-Id 3)/stop") 404 'not-found'
        Get-Stored stops | Should -Be 0
    }
    It 'a stolen device stops all others, and the next list without it ends its stops' {
        foreach ($n in 1, 2) { (Send POST "/v2/devices/$(New-Id $n)/stop" -Device 3).Status | Should -Be 200 }
        foreach ($n in 1, 2) { Assert-Answer (Send GET '/v2/items' -Device $n) 403 'stopped' }
        Assert-Answer (Send POST "/v2/devices/$(New-Id 3)/stop") 403 'stopped'
        # A list that keeps both devices of a stop does not end it.
        $all = New-Signed 3 1, 2, 3
        Assert-Stored (Send-List $all $held.Hash) $all
        Assert-Answer (Send GET '/v2/items') 403 'stopped'
        (Send GET '/v2/list').Json.stops | Should -HaveCount 2

        $without = New-Signed 4 1, 2 3
        Assert-Stored (Send-List $without $all.Hash) $without
        foreach ($n in 1, 2) { (Send GET '/v2/items' -Device $n).Status | Should -Be 200 }
        Assert-Answer (Send GET '/v2/items' -Device 3) 401 'unauthorized'
        (Send GET '/v2/list').Json.stops | Should -HaveCount 0
    }
    It 'ends the stop of a device that a list removes, and keeps the others' {
        (Send POST "/v2/devices/$(New-Id 2)/stop").Status | Should -Be 200
        (Send POST "/v2/devices/$(New-Id 3)/stop").Status | Should -Be 200
        $next = New-Signed 3 1, 3 2
        Assert-Stored (Send-List $next $held.Hash) $next
        (Send GET '/v2/list').Json.stops.deviceId | Should -BeExactly (New-Id 3)
    }
}

Describe 'Two requests at the same moment' {
    # Three rounds each, because either of the two can be the first.
    BeforeEach {
        Assert-Library
        if (-not $noLibrary) { $held = Reset-Vault 1, 2, 3 }
    }
    It 'let one of six joins use an invite' {
        foreach ($round in 1..3) {
            $invite = New-Invite
            $joins = foreach ($n in 7..12) { New-JoinBody $invite $n }
            $answers = Send-AtOnce { foreach ($join in $joins) { Start-Send POST '/v2/join' -Body $join -NoToken } }
            Get-Statuses $answers | Should -BeExactly '200 404 404 404 404 404'
            $won = $joins[[Array]::IndexOf([int[]]$answers.Status, 200)]
            @((Send GET '/v2/joins').Json.joins | Where-Object inviteId -CEQ $invite).tokenHash | Should -BeExactly $won.tokenHash
        }
    }
    It 'answer the same join sent twice alike' {
        $invite = New-Invite
        $join = New-JoinBody $invite
        Get-Statuses (Send-AtOnce { foreach ($n in 1, 2) { Start-Send POST '/v2/join' -Body $join -NoToken } }) | Should -BeExactly '200 200'
        Get-Stored joins | Should -Be 1
    }
    It 'let one of six lists of one version count that were made from the same one' {
        foreach ($round in 1..3) {
            $lists = foreach ($n in 1..6) { New-Signed (2 + $round) 1, 2, 3 -Edit { $l.vouched = @(New-RandomHex 32) } }
            $answers = Send-AtOnce { foreach ($list in $lists) { Start-List $list $held.Hash } }
            Get-Statuses $answers | Should -BeExactly '200 409 409 409 409 409'
            $held = $lists[[Array]::IndexOf([int[]]$answers.Status, 200)]
            Assert-Counts $held
        }
    }
    It 'let the greatest of six lists of one version count that devices bring' {
        foreach ($round in 1..3) {
            $lists = foreach ($n in 1..6) { New-Signed (2 + $round) 1, 2, 3 -Edit { $l.vouched = @(New-RandomHex 32) } }
            $answers = Send-AtOnce { foreach ($list in $lists) { Start-List $list } }
            $answers.Status | Should -BeIn 200, 409
            $greatest = @($lists | Sort-Object Hash)[-1]
            $answers[[Array]::IndexOf($lists, $greatest)].Status | Should -Be 200
            Assert-Counts $greatest
        }
    }
    It 'let one of six first lists be the first' {
        foreach ($round in 1..3) {
            Clear-Server $server
            $firsts = foreach ($n in 1..6) { $key = New-StrongboxSigningKey; New-Signed 1 $n -Key $key -Edit { $l.ownerKey = $key.PublicKey; $l.vaultId = New-RandomHex 16 } }
            $answers = Send-AtOnce { foreach ($first in $firsts) { Start-Send POST '/v2/first' -Body $first.Body -Token $adminToken } }
            Get-Statuses $answers | Should -BeExactly '200 409 409 409 409 409'
            Assert-Counts $firsts[[Array]::IndexOf([int[]]$answers.Status, 200)]
        }
    }
    It 'let one of four invites be the tenth' {
        foreach ($device in 1..3) {
            foreach ($n in 1..9) { New-Invite $device | Out-Null }
            $answers = Send-AtOnce { foreach ($n in 1..4) { Start-Send POST '/v2/invites' -Device $device -Body @{ inviteId = New-RandomHex 16 } } }
            Get-Statuses $answers | Should -BeExactly '200 409 409 409'
            ($answers.Text | Where-Object { $_ -like '*error*' } | Select-Object -Unique) | Should -BeExactly '{"error":"too-many-invites"}'
        }
        Get-Stored invites | Should -Be 30
    }
    It 'give one invite ID to one of two devices' {
        foreach ($round in 1..3) {
            $invite = New-RandomHex 16
            $answers = Send-AtOnce { foreach ($device in 1, 2) { Start-Send POST '/v2/invites' -Device $device -Body @{ inviteId = $invite } } }
            Get-Statuses $answers | Should -BeExactly '200 409'
        }
    }
    It 'let one of two devices stop the other' {
        foreach ($round in 1..3) {
            Invoke-SqliteQuery -DataSource $server.Db -Query 'DELETE FROM stops'
            $answers = Send-AtOnce { foreach ($pair in @(1, 2), @(2, 1)) { Start-Send POST "/v2/devices/$(New-Id $pair[1])/stop" -Device $pair[0] } }
            Get-Statuses $answers | Should -BeExactly '200 403'
            Assert-Answer ($answers | Where-Object Status -EQ 403) 403 'stopped'
            Get-Stored stops | Should -Be 1
        }
    }
    It 'keep one time for a stop that is asked for twice' {
        $answers = Send-AtOnce { foreach ($n in 1, 2) { Start-Send POST "/v2/devices/$(New-Id 2)/stop" } }
        Get-Statuses $answers | Should -BeExactly '200 200'
        $answers[0].Text | Should -BeExactly $answers[1].Text
    }
    It 'count eleven lists with a wrong signature as ten failures and one 429' {
        $list = New-Signed 3 1 -Key (New-StrongboxSigningKey)
        $answers = Send-AtOnce { foreach ($n in 1..11) { Start-List $list } }
        Get-Statuses $answers | Should -BeExactly "$('401 ' * 10)429"
    }
    It 'leave no invite, join or stop of a device that a list removes meanwhile' {
        foreach ($round in 1..3) {
            Clear-Server $server
            $first = New-Signed 1 1
            (Send-First $first.Body).Status | Should -Be 200
            $all = New-Signed 2 1, 2, 3
            Assert-Stored (Send-List $all) $all
            $invite = New-Invite 3
            $without = New-Signed 3 1, 2 3
            $answers = Send-AtOnce {
                Start-List $without $all.Hash
                switch ($round) {
                    1 { Start-Send POST '/v2/invites' -Device 3 -Body @{ inviteId = New-RandomHex 16 } }
                    2 { Start-Send POST '/v2/join' -Body (New-JoinBody $invite) -NoToken }
                    3 { Start-Send POST "/v2/devices/$(New-Id 1)/stop" -Device 3 }
                }
            }
            Assert-Stored $answers[0] $without
            $answers[1].Status | Should -BeIn 200, 401, 404
            foreach ($table in 'invites', 'joins', 'stops') { Get-Stored $table | Should -Be 0 }
        }
    }
    It 'give 401, and count it, for <Name> whose device is removed after its token was checked' -ForEach ($stoppedRoutes | Where-Object Method -EQ 'POST') {
        # The list that takes the lock first removes the device.
        $answer = Send-AtOnce { Start-Send $Method $Path -Device 3 -Body (Get-RightBody $Name) } -Least 1 -End "DELETE FROM members WHERE device_id = '$(New-Id 3)';COMMIT"
        Assert-Answer $answer 401 'unauthorized'
        Get-Stored failures | Should -Be 1
        foreach ($table in 'invites', 'stops') { Get-Stored $table | Should -Be 0 }
    }
}

Describe 'The log' {
    It 'names a route and none of what a request holds' {
        Assert-Library
        $held = Reset-Vault 1, 2
        $invite = New-Invite
        $join = New-JoinBody $invite
        (Send POST '/v2/join' -Body $join -NoToken).Status | Should -Be 200
        Get-State $invite | Should -BeExactly 'waiting'
        (Send POST "/v2/devices/$(New-Id 2)/stop").Status | Should -Be 200
        Send-First $held.Body 'wrong' | Out-Null
        $log = Get-Content -Raw -LiteralPath $server.Log
        $log | Should -BeLike '*GET /v2/join/:id 200*'
        $log | Should -BeLike '*POST /v2/devices/:id/stop 200*'
        foreach ($mark in @($join.Values) + $adminToken + $devices[1].Token + $devices[1].Name + $held.Body.signature + $held.Hash) { $log.Contains($mark) | Should -BeFalse }
    }
}
