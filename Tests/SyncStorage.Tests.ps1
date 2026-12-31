#Requires -Version 7.0
#Requires -Modules Pester

# What the server of sync protocol 2 stores, by docs/SYNC-API.md.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'fixtures' 'SyncStore.ps1')
    $changeNames = foreach ($name in $changes.Keys) { @{ Name = $name } }
    $lastWriteNames = foreach ($name in $lastWrites.Keys) { @{ Name = $name } }
}

BeforeAll {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $serverModule = Join-Path $repoRoot 'server' 'StrongboxSync.psm1'
    $fixture = Join-Path $PSScriptRoot 'fixtures' 'SyncStore.ps1'
    . $fixture

    Get-Module StrongboxSync | Remove-Module -Force
    Import-Module $serverModule -Force -DisableNameChecking

    # The processes that these tests start load the wrapper compiled, because compiling it takes them
    # seconds. It is compiled in a process that has not loaded it, else its types stand there twice.
    $wrapper = Join-Path $TestDrive 'wrapper.dll'
    $compile = Join-Path $TestDrive 'compile.ps1'
    Set-Content -LiteralPath $compile -Value @'
param($From, $To)
$ErrorActionPreference = 'Stop'
$source = [System.Management.Automation.Language.Parser]::ParseFile($From, [ref]$null, [ref]$null).Find({
        $args[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $args[0].Value -like '*class Helper*' }, $true).Value
Add-Type -TypeDefinition $source -OutputAssembly $To
'@
    & ([Environment]::ProcessPath) -NoProfile -File $compile (Join-Path $repoRoot 'server' 'Private' 'Storage' 'New-SQLiteConnection.ps1') $wrapper
    if ($LASTEXITCODE) { throw 'The wrapper does not compile.' }

    function Assert-Library {
        if ($noLibrary) { Set-ItResult -Skipped -Because 'the wrapper needs libsqlite3, and this Windows has no SQLite of its own' }
    }
    function New-DbPath { Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).db" }
    function New-Store([int[]] $Member = @(1, 2, 3)) {
        $db = New-DbPath
        Initialize-StrongboxSyncStore -DbPath $db
        $list = New-List 1 $Member
        Save-StrongboxSyncFirstList -DbPath $db @list | Out-Null
        $db
    }
    function Get-Row([string] $Db, [string] $Query) { Invoke-SqliteQuery -DataSource $Db -Query $Query }
    function Get-Count([string] $Db, [string] $Table) { [long](Get-Row $Db "SELECT count(*) AS n FROM $Table").n }
    function Get-Dump([string] $Db) {
        # Everything in the database as text.
        $tables = (Get-Row $Db "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").name
        foreach ($table in $tables) {
            $rows = foreach ($row in Get-Row $Db "SELECT * FROM $table") { ConvertTo-Json $row -Compress }
            "$table`: $(($rows | Sort-Object -CaseSensitive) -join "`n")"
        }
    }
    function Get-Page([string] $Db, [string] $Kind, [hashtable] $More = @{}) { Get-StrongboxSyncPage -DbPath $Db -Kind $Kind @More }
    function Read-AllPages([string] $Db, [string] $Kind, [hashtable] $More = @{}) {
        $after = $null
        do {
            $page = Get-StrongboxSyncPage -DbPath $Db -Kind $Kind -After $after @More
            $page
            $after = $page.Next
        } while ($null -ne $after)
    }
    function Start-Child([scriptblock] $Do, [object[]] $Arguments) {
        # Runs the block in a process of its own, with the module and the fixture loaded.
        $id = [guid]::NewGuid().ToString('N')
        $script = Join-Path $TestDrive "$id.ps1"
        $values = Join-Path $TestDrive "$id.json"
        ConvertTo-Json -InputObject $Arguments -Compress | Set-Content -LiteralPath $values
        @(
            '$ErrorActionPreference = ''Stop'''
            "Add-Type -LiteralPath '$($wrapper.Replace("'", "''"))'"
            "Import-Module '$($serverModule.Replace("'", "''"))' -DisableNameChecking"
            ". '$($fixture.Replace("'", "''"))'"
            "`$arguments = ConvertFrom-Json (Get-Content -Raw -LiteralPath '$($values.Replace("'", "''"))') -NoEnumerate"
            '& {'
            $Do.ToString()
            '} @arguments'
        ) | Set-Content -LiteralPath $script
        $start = [System.Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
        foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $script) { $start.ArgumentList.Add($argument) }
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($start)
        [pscustomobject]@{ Process = $process; Out = $process.StandardOutput.ReadToEndAsync(); Error = $process.StandardError.ReadToEndAsync() }
    }
    function Wait-Child($Child) {
        if (-not $Child.Process.WaitForExit(120000)) {
            $Child.Process.Kill()
            $Child.Process.WaitForExit()
        }
        [pscustomobject]@{ ExitCode = $Child.Process.ExitCode; Out = $Child.Out.Result; Error = $Child.Error.Result }
    }
}

AfterAll {
    Get-Module StrongboxSync | Remove-Module -Force
}

Describe 'The module' {
    It 'exports every function that its files define' {
        $files = @(Get-ChildItem -Path (Join-Path $repoRoot 'server' 'Private') -Filter '*.ps1' -Recurse)
        # The files that server and devices share, by name: one more is a decision of its own.
        $files += foreach ($name in 'SyncTrust.ps1', 'SyncList.ps1') { Get-Item -LiteralPath (Join-Path $repoRoot 'Strongbox' 'Private' $name) }
        $defined = foreach ($file in $files) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object Name
        }
        ((Get-Module StrongboxSync).ExportedFunctions.Keys | Sort-Object) -join "`n" | Should -BeExactly (($defined | Sort-Object) -join "`n")
        $defined | Should -Contain 'Save-StrongboxSyncRevision'
    }
}

Describe 'Initialize-StrongboxSyncStore' {
    BeforeEach { Assert-Library }
    It 'keeps what a database holds when the server starts again' {
        $db = New-DbPath
        New-FullStore $db
        $before = Get-Dump $db
        Initialize-StrongboxSyncStore -DbPath $db
        Get-Dump $db | Should -BeExactly $before
        (Get-Row $db 'PRAGMA journal_mode').journal_mode | Should -Be 'wal'
    }
    It 'refuses a database with another schema version and changes nothing in it' {
        $db = New-Store
        Get-Row $db "UPDATE meta SET value = '2'"
        $before = Get-Dump $db
        { Initialize-StrongboxSyncStore -DbPath $db } | Should -Throw '*knows only*'
        Get-Dump $db | Should -BeExactly $before
    }
    It 'refuses the database of another program' {
        $db = New-DbPath
        Get-Row $db 'CREATE TABLE secrets (name TEXT)'
        { Initialize-StrongboxSyncStore -DbPath $db } | Should -Throw '*knows only*'
        (Get-Row $db "SELECT name FROM sqlite_master").name | Should -Be 'secrets'
    }
}

Describe 'Save-StrongboxSyncRevision' {
    BeforeEach { Assert-Library }
    It 'stores a first and a next revision with the device and the time of the server' {
        $db = New-Store
        $sent = New-Envelope 1 1 'first'
        $sent | Add-Member deviceId 'somebody else'
        $sent | Add-Member updatedAt '1999-01-01T00:00:00Z'
        $answer = Save-Revision $db 1 1 1 @{ Envelope = $sent }
        $answer.Result | Should -Be 'stored'
        $answer.UpdatedAt | Should -BeExactly '2030-01-05T09:30:01Z'
        (Save-Revision $db 2 1 2 @{ Now = $clock.AddSeconds(5) }).Result | Should -Be 'stored'

        $history = (Get-Page $db history @{ ItemId = New-Id 1 64 }).Entries
        $history.envelope.revision | Should -Be 1, 2
        $first = $history[0].envelope
        $first.deviceId | Should -BeExactly (New-Id 1)
        $first.updatedAt | Should -BeExactly '2030-01-05T09:30:01Z'
        foreach ($name in 'itemId', 'revision', 'keyEpoch', 'keyHash', 'nonce', 'tag', 'ciphertext', 'signature') { $first.$name | Should -BeExactly $sent.$name }
        $items = Get-Page $db items
        $items.Entries.Count | Should -Be 1
        ConvertTo-Json $items.Entries[0] | Should -BeExactly (ConvertTo-Json $history[1].envelope)
    }
    It 'answers with the stored envelope when another revision is there' {
        $db = New-Store
        Save-Revision $db 1 1 1 | Out-Null
        Save-Revision $db 1 1 2 | Out-Null
        $before = Get-Dump $db
        foreach ($revision in 1, 2, 4) {
            $answer = Save-Revision $db 2 1 $revision @{ AlsoKeep = @(New-Envelope 1 0) }
            $answer.Result | Should -Be 'conflict'
            $answer.Stored.revision | Should -Be 2
            $answer.Stored.deviceId | Should -BeExactly (New-Id 1)
        }
        Get-Dump $db | Should -BeExactly $before
    }
    It 'answers with null when it has no envelope' {
        $answer = Save-Revision (New-Store) 1 1 2
        $answer.Result | Should -Be 'conflict'
        $answer.Stored | Should -BeNullOrEmpty
    }
    It 'refuses revision <Revision> after <Expected>' -ForEach @(
        @{ Revision = 1; Expected = 1 }, @{ Revision = 3; Expected = 1 }, @{ Revision = 0; Expected = 0 }, @{ Revision = 0; Expected = -1 }
        @{ Revision = [long]::MinValue; Expected = [long]::MaxValue }, @{ Revision = [long]::MaxValue; Expected = [long]::MaxValue }
    ) {
        $db = New-Store
        Save-Revision $db 1 1 1 | Out-Null
        $before = Get-Dump $db
        { Save-Revision $db 1 1 1 @{ Envelope = New-Envelope 1 $Revision; ExpectedRevision = $Expected } } | Should -Throw '*not one above*'
        Get-Dump $db | Should -BeExactly $before
    }
    It 'refuses a revision that is no whole number' {
        $envelope = New-Envelope 1 1
        foreach ($wrong in 1.0, '1', $null, [bigint]::Pow(2, 64)) {
            $envelope.revision = $wrong
            { Save-Revision (New-Store) 1 1 1 @{ Envelope = $envelope } } | Should -Throw '*64-bit*'
        }
    }
    It 'refuses to keep a revision, or an envelope of another item' {
        $db = New-Store
        $before = Get-Dump $db
        { Save-Revision $db 1 1 1 @{ AlsoKeep = @(New-Envelope 1 1) } } | Should -Throw '*revision 0*'
        { Save-Revision $db 1 1 1 @{ AlsoKeep = @(New-Envelope 2 0) } } | Should -Throw '*another item*'
        Get-Dump $db | Should -BeExactly $before
    }
    It 'stores the highest 64-bit number unchanged, and nothing after it' {
        $db = New-Store
        $top = [long]::MaxValue
        Save-Revision $db 1 1 1 | Out-Null
        Get-Row $db "UPDATE items SET revision = $($top - 1)"
        $answer = Save-Revision $db 1 1 $top
        $answer.Result | Should -Be 'stored'
        $read = (Get-Page $db items).Entries[0].revision
        $read | Should -BeOfType [long]
        $read.ToString() | Should -BeExactly '9223372036854775807'
        # As doubles the two highest numbers are one, so this would pass for equal.
        $late = Save-Revision $db 1 1 $top
        $late.Result | Should -Be 'conflict'
        $late.Stored.revision.ToString() | Should -BeExactly '9223372036854775807'
        { Save-Revision $db 1 1 $top @{ ExpectedRevision = $top } } | Should -Throw '*not one above*'
    }
    It 'adds each envelope of alsoKeep to the history, and takes null and an empty list for none' {
        $db = New-Store
        Save-Revision $db 1 1 1 @{ AlsoKeep = (New-Envelope 1 0 'one'), (New-Envelope 1 0 'two') } | Out-Null
        Save-Revision $db 1 1 2 @{ AlsoKeep = $null } | Out-Null
        Save-Revision $db 1 1 3 @{ AlsoKeep = @() } | Out-Null
        $history = (Get-Page $db history @{ ItemId = New-Id 1 64 }).Entries
        ($history.envelope | ForEach-Object { "$($_.revision) $($_.ciphertext)" } | Sort-Object) -join ',' | Should -Be '0 one,0 two,1 made-up,2 made-up,3 made-up'
        (Get-Page $db items).Entries.revision | Should -Be 3
    }
    It 'lets one of 20 writers at once win' {
        $db = New-Store @(1..20)
        $write = {
            param($Db, $Side)
            1..10 | ForEach-Object -ThrottleLimit 10 -Parallel {
                Import-Module $using:Module -DisableNameChecking
                . $using:Fixture
                ($using:Barrier).SignalAndWait()
                (Save-Revision $using:Db (10 * $using:Side + $_) 1 1).Result
            }
        }
        $lead = "`$Module = '$($serverModule.Replace("'", "''"))'; `$Fixture = '$($fixture.Replace("'", "''"))'; `$Barrier = [System.Threading.Barrier]::new(10)"
        $block = [scriptblock]::Create($write.ToString().Replace('1..10 |', "$lead`n1..10 |"))
        $ended = foreach ($child in (Start-Child $block $db, 0), (Start-Child $block $db, 1)) { Wait-Child $child }
        $ended.Error -join '' | Should -BeNullOrEmpty
        $results = -split ($ended.Out -join ' ')
        $results.Count | Should -Be 20
        @($results -ceq 'stored').Count | Should -Be 1
        @($results -ceq 'conflict').Count | Should -Be 19
        Get-Count $db history | Should -Be 1
    }
}

Describe 'Add-StrongboxSyncKept' {
    BeforeEach { Assert-Library }
    It 'adds to the history alone, also for an item the server does not know' {
        $db = New-Store
        Save-Revision $db 1 1 1 | Out-Null
        $answer = Add-StrongboxSyncKept -DbPath $db -DeviceId (New-Id 2) -ItemId (New-Id 2 64) -Envelopes (New-Envelope 2 0 'b'), (New-Envelope 2 0 'a'), (New-Envelope 2 0 'a') -Now $clock -RoomBytes 100000
        $answer.Result | Should -Be 'stored'
        $answer.Entries.GetType() | Should -Be ([long[]])
        $answer.Entries | Should -Be 2, 3, 4
        $history = (Get-Page $db history @{ ItemId = New-Id 2 64 }).Entries
        $history.entry | Should -Be 2, 3, 4
        $history.envelope.ciphertext | Should -Be 'b', 'a', 'a'
        (Get-Page $db items).Entries.itemId | Should -BeExactly (New-Id 1 64)
    }
    It 'gives an empty list for an empty list' {
        $answer = Add-StrongboxSyncKept -DbPath (New-Store) -DeviceId (New-Id 2) -ItemId (New-Id 2 64) -Envelopes @() -Now $clock -RoomBytes 100000
        ConvertTo-Json $answer -Compress | Should -BeExactly '{"Result":"stored","Entries":[]}'
    }
    It 'refuses a revision and an envelope of another item' {
        $db = New-Store
        foreach ($wrong in (New-Envelope 2 1), (New-Envelope 3 0)) {
            { Add-StrongboxSyncKept -DbPath $db -DeviceId (New-Id 2) -ItemId (New-Id 2 64) -Envelopes (New-Envelope 2 0), $wrong -Now $clock -RoomBytes 100000 } | Should -Throw
        }
        Get-Count $db history | Should -Be 0
    }
}

Describe 'Get-StrongboxSyncPage' {
    BeforeEach { Assert-Library }
    It 'gives empty lists for an empty database' {
        $db = New-Store
        foreach ($kind in 'items', 'history', 'conflicts') {
            ConvertTo-Json (Get-Page $db $kind @{ ItemId = New-Id 1 64 }) -Compress | Should -BeExactly '{"Entries":[],"Next":null}'
        }
    }
    It 'gives a list also for one entry' {
        $db = New-Store
        Save-Revision $db 1 1 1 | Out-Null
        Save-Conflict $db 1 1 | Out-Null
        foreach ($kind in 'items', 'history', 'conflicts') {
            $page = Get-Page $db $kind @{ ItemId = New-Id 1 64 }
            , $page.Entries | Should -BeOfType [object[]]
            $page.Entries.Count | Should -Be 1
        }
    }
    It 'ends a page with the entry that brings <Kind> to 1,000,000 bytes' -ForEach @(
        @{ Kind = 'items' }, @{ Kind = 'history' }, @{ Kind = 'conflicts' }
    ) {
        $db = New-Store @(1..3)
        $text = 'x' * 70000
        # Not in the order in which they come back.
        foreach ($number in 40..1) {
            switch ($Kind) {
                'items' { Save-Revision $db 1 $number 1 @{ Envelope = New-Envelope $number 1 $text } | Out-Null }
                'history' { Save-Revision $db 1 1 (41 - $number) @{ Envelope = New-Envelope 1 (41 - $number) $text } | Out-Null }
                'conflicts' { Save-Conflict $db (1 + $number % 3) ([int][Math]::Ceiling($number / 3)) $text | Out-Null }
            }
        }
        $more = @{ ItemId = New-Id 1 64 }
        $pages = @(Read-AllPages $db $Kind $more)
        $pages.Count | Should -Be 3
        $pages.Entries.Count | Should -Be 40
        $keys = switch ($Kind) {
            'items' { $pages.Entries.itemId }
            'history' { $pages.Entries | ForEach-Object { $_.entry.ToString('x32') } }
            'conflicts' { $pages.Entries | ForEach-Object { "$($_.itemId).$($_.deviceId)" } }
        }
        $sorted = [string[]]$keys
        [array]::Sort($sorted, [System.StringComparer]::Ordinal)
        $keys -join ' ' | Should -BeExactly ($sorted -join ' ')
        @($keys | Select-Object -Unique).Count | Should -Be 40
        foreach ($page in $pages[0, 1]) {
            (ConvertTo-Json $page.Entries -Compress -Depth 5).Length | Should -BeGreaterOrEqual 1000000
            (ConvertTo-Json $page.Entries[0..($page.Entries.Count - 2)] -Compress -Depth 5).Length | Should -BeLessThan 1000000
        }
    }
    It 'has no next page when the last entry fills the page' {
        $db = New-Store
        # 16 entries are read at a time, and the last of them brings the page to its size.
        foreach ($number in 1..16) { Save-Revision $db 1 $number 1 @{ Envelope = New-Envelope $number 1 ('x' * 62500) } | Out-Null }
        $page = Get-Page $db items
        $page.Entries.Count | Should -Be 16
        (ConvertTo-Json $page.Entries -Compress).Length | Should -BeGreaterThan 1000000
        $page.Next | Should -BeNullOrEmpty
    }
    It 'goes on after the entry it named, whatever was written since' {
        $db = New-Store
        foreach ($number in 1..20) { Save-Revision $db 1 (2 * $number) 1 @{ Envelope = New-Envelope (2 * $number) 1 ('x' * 70000) } | Out-Null }
        $page = Get-Page $db items
        Save-Revision $db 1 1 1 | Out-Null
        Save-Revision $db 1 39 1 | Out-Null
        $rest = Get-Page $db items @{ After = $page.Next }
        $rest.Entries.Count | Should -Be (21 - $page.Entries.Count)
        $rest.Next | Should -BeNullOrEmpty
    }
    It 'gives null for "<After>", which no page of <Kind> gave' -ForEach @(
        foreach ($kind in 'items', 'history', 'conflicts') {
            foreach ($after in '', 'x', '-1', '0', '01', '1.0', '9223372036854775808', ('A' * 64), ('a' * 65), "$('a' * 64)`n", "$('a' * 64).$('a' * 31)", "5`n") {
                @{ Kind = $kind; After = $after }
            }
        }
        @{ Kind = 'items'; After = '5' }, @{ Kind = 'items'; After = "$('a' * 64).$('a' * 32)" }
        @{ Kind = 'history'; After = 'a' * 64 }, @{ Kind = 'conflicts'; After = 'a' * 64 }
    ) {
        Get-Page (New-Store) $Kind @{ ItemId = New-Id 1 64; After = $After } | Should -BeNullOrEmpty
    }
    It 'reads entry numbers beyond 32 bits' {
        $db = New-Store
        Save-Revision $db 1 1 1 | Out-Null
        Get-Row $db 'UPDATE sqlite_sequence SET seq = 9223372036854775800 WHERE name = ''history'''
        Save-Revision $db 1 1 2 | Out-Null
        $page = Get-Page $db history @{ ItemId = New-Id 1 64; After = '9223372036854775800' }
        $page.Entries.entry.ToString() | Should -BeExactly '9223372036854775801'
        (Get-Page $db history @{ ItemId = New-Id 1 64; After = '9223372036854775801' }).Entries.Count | Should -Be 0
    }
    It 'reads whole pages while another process writes' {
        $db = New-Store
        foreach ($number in 1..30) { Save-Revision $db 1 (3 * $number) 1 @{ Envelope = New-Envelope (3 * $number) 1 ('x' * 70000) } | Out-Null }
        $child = Start-Child {
            param($Db)
            foreach ($number in 1..90) { Save-Revision $Db 2 $number ($number % 3 ? 1 : 2) | Out-Null }
        } $db
        $readings = 0
        do {
            $over = $child.Process.HasExited
            $items = @(Read-AllPages $db items).Entries.itemId
            $sorted = [string[]]($items | Select-Object -Unique)
            [array]::Sort($sorted, [System.StringComparer]::Ordinal)
            $items -join ' ' | Should -BeExactly ($sorted -join ' ')
            foreach ($number in 1..30) { $items | Should -Contain (New-Id (3 * $number) 64) }
            $readings++
        } until ($over)
        $readings | Should -BeGreaterThan 1
        (Wait-Child $child).Error | Should -BeNullOrEmpty
        $items.Count | Should -Be 90
    }
}

Describe 'Room' {
    BeforeEach { Assert-Library }
    BeforeAll {
        # An envelope of this file as compact JSON, with the device and the time.
        $one = (ConvertTo-Json (New-Envelope 1 1) -Compress).Length + ',"deviceId":"","updatedAt":""'.Length + 32 + 20
        function Get-Room($Db, [int] $Device) { $room = Get-StrongboxSyncRoom -DbPath $Db -DeviceId (New-Id $Device); "$($room.Bytes) $($room.NewItems)" }
    }
    It 'counts the examples of the document as the document does' {
        $text = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'docs' 'SYNC-API.md')).Replace("`r", '')
        $item, $kept = [regex]::Matches($text, '(?ms)^```json\n(\{\n  "itemId".*?)^```') | Select-Object -First 2 | ForEach-Object { ConvertFrom-Json $_.Groups[1].Value }
        $kept.revision | Should -Be 0
        $db = New-DbPath
        Initialize-StrongboxSyncStore -DbPath $db
        $device = 'd1' * 16
        $list = New-List 1 1
        $list.Members[0].deviceId = $device
        Save-StrongboxSyncFirstList -DbPath $db @list | Out-Null
        Save-StrongboxSyncRevision -DbPath $db -DeviceId $device -Envelope $item -ExpectedRevision 0 -AlsoKeep $kept -Now $clock @roomy | Out-Null
        $room = Get-StrongboxSyncRoom -DbPath $db -DeviceId $device
        $room.Bytes | Should -Be 2096
        $room.Bytes | Should -BeOfType [long]
        $room.NewItems | Should -Be 1
    }
    It 'is unused by a device that stored nothing' {
        Get-Room (New-Store) 1 | Should -Be '0 0'
    }
    It 'refuses a revision beyond the bytes with all that goes along, and still stores for another device' {
        $db = New-Store
        $limit = @{ RoomBytes = 3 * $one }
        (Save-Revision $db 1 1 1 $limit).Result | Should -Be 'stored'
        $before = Get-Dump $db
        $tooMuch = $limit + @{ AlsoKeep = (New-Envelope 1 0), (New-Envelope 1 0) }
        (Save-Revision $db 1 1 2 $tooMuch).Result | Should -Be 'no-room'
        Get-Dump $db | Should -BeExactly $before
        (Save-Revision $db 2 1 2 $tooMuch).Result | Should -Be 'stored'
        (Save-Revision $db 1 1 3 ($limit + @{ AlsoKeep = @(New-Envelope 1 0) })).Result | Should -Be 'stored'
        Get-Room $db 1 | Should -Be "$(3 * $one) 1"
        Get-Room $db 2 | Should -Be "$(3 * $one) 0"
    }
    It 'refuses kept envelopes beyond the bytes' {
        $db = New-Store
        $given = @{ DbPath = $db; DeviceId = New-Id 1; ItemId = New-Id 1 64; Now = $clock; RoomBytes = 2 * $one }
        (Add-StrongboxSyncKept @given -Envelopes (New-Envelope 1 0)).Result | Should -Be 'stored'
        $before = Get-Dump $db
        $answer = Add-StrongboxSyncKept @given -Envelopes (New-Envelope 1 0), (New-Envelope 1 0)
        ConvertTo-Json $answer -Compress | Should -BeExactly '{"Result":"no-room","Entries":[]}'
        Get-Dump $db | Should -BeExactly $before
        (Add-StrongboxSyncKept @given -Envelopes (New-Envelope 1 0)).Result | Should -Be 'stored'
        Get-Room $db 1 | Should -Be "$(2 * $one) 0"
    }
    It 'refuses a new item beyond their number, and takes new revisions of old ones' {
        $db = New-Store
        $limit = @{ RoomItems = 2 }
        Save-Revision $db 1 1 1 $limit | Out-Null
        Save-Revision $db 1 2 1 $limit | Out-Null
        $before = Get-Dump $db
        (Save-Revision $db 1 3 1 $limit).Result | Should -Be 'no-room'
        Get-Dump $db | Should -BeExactly $before
        (Save-Revision $db 1 2 2 $limit).Result | Should -Be 'stored'
        (Save-Revision $db 2 3 1 $limit).Result | Should -Be 'stored'
    }
    It 'takes what needs no more of a limit that was lowered below what is used' {
        $db = New-Store
        Save-Revision $db 1 1 1 | Out-Null
        Save-Revision $db 1 2 1 | Out-Null
        Save-Conflict $db 1 1 'four' | Out-Null
        (Save-Revision $db 1 1 2 @{ RoomItems = 1 }).Result | Should -Be 'stored'
        (Save-Conflict $db 1 1 'five' 1).Result | Should -Be 'stored'
        (Save-Conflict $db 1 1 'six' 1).Result | Should -Be 'stored'
        (Add-StrongboxSyncKept -DbPath $db -DeviceId (New-Id 1) -ItemId (New-Id 1 64) -Envelopes @() -Now $clock -RoomBytes 1).Result | Should -Be 'stored'
        (Get-Page $db conflicts).Entries.envelope.ciphertext | Should -Be 'six'
        $before = Get-Dump $db
        (Save-Conflict $db 1 1 'four' 1).Result | Should -Be 'no-room'
        (Save-Revision $db 1 1 3 @{ RoomBytes = 1 }).Result | Should -Be 'no-room'
        (Save-Revision $db 1 3 1 @{ RoomItems = 1 }).Result | Should -Be 'no-room'
        Get-Dump $db | Should -BeExactly $before
    }
    It 'names a conflict before it names missing room' {
        $db = New-Store
        Save-Revision $db 1 1 1 | Out-Null
        (Save-Revision $db 2 1 1 @{ RoomBytes = 1 }).Result | Should -Be 'conflict'
    }
    It 'counts an open conflict as long as it stands, and in the history' {
        $db = New-Store
        $small, $large = 'conflict', ('x' * 1000)
        (Save-Conflict $db 3 1 $large).Result | Should -Be 'stored'
        (Get-Room $db 3) | Should -Be "$($one + 993) 0"
        $before = Get-Dump $db
        (Save-Conflict $db 3 2 $small ($one + 1000)).Result | Should -Be 'no-room'
        Get-Dump $db | Should -BeExactly $before
        # The new one takes the place of the old one, so only their difference counts.
        (Save-Conflict $db 3 1 "$large!" ($one + 994)).Result | Should -Be 'stored'
        (Save-Conflict $db 3 1 $small).Result | Should -Be 'stored'
        Get-Room $db 3 | Should -Be "$($one + 1) 0"
        Remove-StrongboxSyncConflict -DbPath $db -DeviceId (New-Id 3) -ItemId (New-Id 1 64)
        Remove-StrongboxSyncConflict -DbPath $db -DeviceId (New-Id 3) -ItemId (New-Id 1 64)
        Get-Room $db 3 | Should -Be '0 0'
        Save-Conflict $db 3 1 $small | Out-Null
        $list = New-List 2 1, 2
        Save-StrongboxSyncNextList -DbPath $db @list | Out-Null
        Get-Room $db 3 | Should -Be "$($one + 1) 0"
    }
    It 'is not needed for a list, a stop, an invite and a report' {
        $db = New-Store
        Save-Revision $db 1 1 1 @{ RoomBytes = $one; RoomItems = 1 } | Out-Null
        Add-StrongboxSyncStop -DbPath $db -DeviceId (New-Id 2) -StoppedBy (New-Id 1) -Now $clock | Should -Not -BeNullOrEmpty
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 5) -DeviceId (New-Id 1) -Now $clock | Should -Be 'stored'
        Save-StrongboxSyncReport -DbPath $db -DeviceId (New-Id 1) -Report ([pscustomobject]@{ name = 'made-up' })
        $list = New-List 2 1, 2
        (Save-StrongboxSyncNextList -DbPath $db @list).Result | Should -Be 'stored'
    }
}

Describe 'Open conflicts' {
    BeforeEach { Assert-Library }
    It 'stores one for each device and item, and clears its own only' {
        $db = New-Store
        Save-Conflict $db 1 1 'old' | Out-Null
        Save-Conflict $db 1 1 'new' | Out-Null
        Save-Conflict $db 2 1 'other' | Out-Null
        Save-Conflict $db 1 2 'second' | Out-Null
        Remove-StrongboxSyncConflict -DbPath $db -DeviceId (New-Id 3) -ItemId (New-Id 1 64) | Should -BeNullOrEmpty
        $entries = (Get-Page $db conflicts).Entries
        $entries.envelope.ciphertext | Should -Be 'new', 'other', 'second'
        $entries.deviceId | Should -Be (New-Id 1), (New-Id 2), (New-Id 1)
        $entries.itemId | Should -Be (New-Id 1 64), (New-Id 1 64), (New-Id 2 64)
        Remove-StrongboxSyncConflict -DbPath $db -DeviceId (New-Id 1) -ItemId (New-Id 1 64)
        (Get-Page $db conflicts).Entries.envelope.ciphertext | Should -Be 'other', 'second'
        Get-Count $db history | Should -Be 0
    }
    It 'refuses a revision' {
        $db = New-Store
        { Save-StrongboxSyncConflict -DbPath $db -DeviceId (New-Id 1) -Envelope (New-Envelope 1 1) -Now $clock -RoomBytes 100000 } | Should -Throw '*revision 0*'
    }
    It 'does not show that of a device that is no member' {
        $db = New-Store
        Save-Conflict $db 1 1 | Out-Null
        Get-Row $db "UPDATE conflicts SET device_id = '$(New-Id 9)'"
        (Get-Page $db conflicts).Entries.Count | Should -Be 0
    }
}

Describe 'The list' {
    BeforeEach { Assert-Library }
    It 'is null until there is one, and comes back as it was stored' {
        $db = New-DbPath
        Initialize-StrongboxSyncStore -DbPath $db
        Get-StrongboxSyncList -DbPath $db | Should -BeNullOrEmpty
        $list = New-List 1 1
        $list.List = [byte[]](0..255)
        $list.Version = [long]::MaxValue
        (Save-StrongboxSyncFirstList -DbPath $db @list).Result | Should -Be 'stored'
        $held = Get-StrongboxSyncList -DbPath $db
        , $held.List | Should -BeOfType [byte[]]
        $held.List -join ' ' | Should -Be (0..255 -join ' ')
        $held.Signature | Should -BeExactly $list.Signature
        $held.ListHash | Should -BeExactly $list.ListHash
        $held.Version.ToString() | Should -BeExactly '9223372036854775807'
        ConvertTo-Json $held.Members -Compress -AsArray | Should -BeExactly (ConvertTo-Json $list.Members -Compress -AsArray)
        , $held.Members | Should -BeOfType [object[]]
        ConvertTo-Json -InputObject $held.Stops -Compress | Should -BeExactly '[]'
    }
    It 'has one first list only' {
        $db = New-Store 1
        foreach ($list in (New-List 1 1), (New-List 5 2)) { (Save-StrongboxSyncFirstList -DbPath $db @list).Result | Should -Be 'conflict' }
        (Get-StrongboxSyncList -DbPath $db).ListHash | Should -BeExactly (New-Id 1 64)
    }
    It 'takes no next list before the first' {
        $db = New-DbPath
        Initialize-StrongboxSyncStore -DbPath $db
        $list = New-List 2 1
        { Save-StrongboxSyncNextList -DbPath $db @list } | Should -Throw '*no list*'
    }
    It 'answers <Result> for <Case>' -ForEach @(
        @{ Case = 'the list that counts already, whatever it was made from'; Version = 5; Hash = 'b'; MadeFrom = 'c'; Result = 'unchanged' }
        @{ Case = 'a greater list made from another one'; Version = 6; Hash = 'a'; MadeFrom = 'c'; Result = 'conflict' }
        @{ Case = 'a greater list made from this one'; Version = 6; Hash = 'a'; MadeFrom = 'b'; Result = 'stored' }
        @{ Case = 'a greater list that is brought'; Version = 6; Hash = 'a'; Result = 'stored' }
        @{ Case = 'a lesser list made from this one'; Version = 4; Hash = 'f'; MadeFrom = 'b'; Result = 'conflict' }
        @{ Case = 'a lesser list that is brought'; Version = 4; Hash = 'f'; Result = 'conflict' }
        @{ Case = 'a list of the same version with a greater hash'; Version = 5; Hash = 'c'; Result = 'stored' }
        @{ Case = 'a list of the same version with a lesser hash'; Version = 5; Hash = 'a'; Result = 'conflict' }
        # As doubles these two versions are one.
        @{ Case = 'a list one version above the 53 bits of a double'; Held = 9007199254740992; Version = 9007199254740993; Hash = 'a'; Result = 'stored' }
    ) {
        $db = New-DbPath
        Initialize-StrongboxSyncStore -DbPath $db
        $first = New-List ($Held ? $Held : 5) 1, 2 ('b' * 64)
        Save-StrongboxSyncFirstList -DbPath $db @first | Out-Null
        $before = Get-Dump $db
        $next = New-List $Version 1 ($Hash * 64)
        (Save-StrongboxSyncNextList -DbPath $db @next -MadeFrom ($MadeFrom ? $MadeFrom * 64 : $null)).Result | Should -BeExactly $Result
        if ($Result -ne 'stored') { Get-Dump $db | Should -BeExactly $before; return }
        $held = Get-StrongboxSyncList -DbPath $db
        $held.ListHash | Should -BeExactly ($Hash * 64)
        $held.Version | Should -Be $Version
        $held.Members.deviceId | Should -BeExactly (New-Id 1)
    }
    It 'ends what the devices left that it lacks, and nothing else' {
        $db = New-DbPath
        New-FullStore $db
        Save-Conflict $db 3 5 'second' | Out-Null
        $list = New-List 2 1, 2, 4
        (Save-StrongboxSyncNextList -DbPath $db @list).Result | Should -Be 'stored'

        $stops = (Get-StrongboxSyncList -DbPath $db).Stops
        ($stops | ForEach-Object { "$([Convert]::ToInt32($_.deviceId, 16)) by $([Convert]::ToInt32($_.stoppedBy, 16)) $($_.stoppedAt)" }) -join ',' |
            Should -Be '1 by 2 2030-01-05T09:30:01Z,2 by 1 2030-01-05T09:30:01Z'
        (Get-StrongboxSyncReports -DbPath $db).deviceId | Should -Be (New-Id 1), (New-Id 2)
        (Get-Page $db conflicts).Entries.deviceId | Should -Be (New-Id 1), (New-Id 2)
        $history = (Get-Page $db history @{ ItemId = New-Id 1 64 }).Entries
        $history.envelope.ciphertext | Should -Be 'made-up', 'conflict'
        $history[1].envelope.deviceId | Should -BeExactly (New-Id 3)
        $history[1].envelope.revision | Should -Be 0
        $history[1].envelope.updatedAt | Should -BeExactly '2030-01-05T09:30:01Z'
        (Get-Page $db history @{ ItemId = New-Id 5 64 }).Entries.envelope.ciphertext | Should -Be 'second'
        foreach ($invite in 1, 2) { Get-StrongboxSyncJoinState -DbPath $db -InviteId (New-Id $invite) -Now $clock | Should -Be 'waiting' }
        Get-StrongboxSyncJoinState -DbPath $db -InviteId (New-Id 3) -Now $clock | Should -BeNullOrEmpty
        (Get-Row $db 'SELECT invite_id FROM invites ORDER BY invite_id').invite_id | Should -Be (New-Id 1), (New-Id 2), (New-Id 4)
        (Get-Row $db 'SELECT invite_id FROM joins ORDER BY invite_id').invite_id | Should -Be (New-Id 1), (New-Id 2)
    }
}

Describe 'A device that is no member' {
    BeforeEach { Assert-Library }
    It 'stores nothing after the list that removes it: <Name>' -ForEach $lastWriteNames {
        $db = New-DbPath
        New-FullStore $db
        Remove-Device3 $db | Should -Be 'stored'
        $before = Get-Dump $db
        & $lastWrites[$Name] $db | Should -BeExactly 'no-member'
        Get-Dump $db | Should -BeExactly $before
    }
    It 'stores nothing before the first list: <Name>' -ForEach $lastWriteNames {
        $db = New-DbPath
        Initialize-StrongboxSyncStore -DbPath $db
        $before = Get-Dump $db
        & $lastWrites[$Name] $db | Should -BeExactly 'no-member'
        Get-Dump $db | Should -BeExactly $before
    }
    It 'gets this result before any other' {
        $db = New-DbPath
        New-FullStore $db
        $before = Get-Dump $db
        $answer = Save-Revision $db 9 1 1 @{ RoomBytes = 1 }
        ConvertTo-Json $answer -Compress | Should -BeExactly '{"Result":"no-member","UpdatedAt":null,"Stored":null}'
        $answer = Add-StrongboxSyncKept -DbPath $db -DeviceId (New-Id 9) -ItemId (New-Id 1 64) -Envelopes (New-Envelope 1 0) -Now $clock -RoomBytes 1
        ConvertTo-Json $answer -Compress | Should -BeExactly '{"Result":"no-member","Entries":[]}'
        ConvertTo-Json (Save-Conflict $db 9 1 'conflict' 1) -Compress | Should -BeExactly '{"Result":"no-member"}'
        # The ID is taken, and an hour later the invites that stand there have expired.
        foreach ($now in $clock, $clock.AddHours(1)) { Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 1) -DeviceId (New-Id 9) -Now $now | Should -BeExactly 'no-member' }
        Get-Dump $db | Should -BeExactly $before
    }
}

Describe 'Stops' {
    BeforeEach { Assert-Library }
    It 'keep the time of the first one by the same device' {
        $db = New-Store
        $given = @{ DbPath = $db; DeviceId = New-Id 2 }
        Add-StrongboxSyncStop @given -StoppedBy (New-Id 1) -Now $clock | Should -BeExactly '2030-01-05T09:30:01Z'
        Add-StrongboxSyncStop @given -StoppedBy (New-Id 1) -Now $clock.AddHours(1) | Should -BeExactly '2030-01-05T09:30:01Z'
        Add-StrongboxSyncStop @given -StoppedBy (New-Id 3) -Now $clock.AddHours(1) | Should -BeExactly '2030-01-05T10:30:01Z'
        (Get-StrongboxSyncList -DbPath $db).Stops.stoppedBy | Should -Be (New-Id 1), (New-Id 3)
    }
    It 'need two members' {
        $db = New-Store
        Add-StrongboxSyncStop -DbPath $db -DeviceId (New-Id 9) -StoppedBy (New-Id 1) -Now $clock | Should -BeNullOrEmpty
        Add-StrongboxSyncStop -DbPath $db -DeviceId (New-Id 1) -StoppedBy (New-Id 9) -Now $clock | Should -BeNullOrEmpty
        Get-Count $db stops | Should -Be 0
    }
}

Describe 'Invites and joins' {
    BeforeEach { Assert-Library }
    It 'go from open to waiting to done' {
        $db = New-Store
        $ask = @{ DbPath = $db; InviteId = New-Id 7; Now = $clock.AddMinutes(1) }
        Get-StrongboxSyncJoinState @ask | Should -BeNullOrEmpty
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 7) -DeviceId (New-Id 1) -Now $clock | Should -BeExactly 'stored'
        Get-StrongboxSyncJoinState @ask | Should -BeExactly 'open'
        @(Get-StrongboxSyncJoins -DbPath $db -DeviceId (New-Id 1) -Now $clock).Count | Should -Be 0
        $join = New-Join 7 8
        Save-StrongboxSyncJoin -DbPath $db -Join $join -Now $clock.AddMinutes(1) | Should -BeExactly 'waiting'
        Save-StrongboxSyncJoin -DbPath $db -Join $join -Now $clock.AddMinutes(2) | Should -BeExactly 'waiting'
        Get-StrongboxSyncJoinState @ask | Should -BeExactly 'waiting'

        $joins = @(Get-StrongboxSyncJoins -DbPath $db -DeviceId (New-Id 1) -Now $clock)
        $joins.Count | Should -Be 1
        $join | Add-Member askedAt '2030-01-05T09:31:01Z'
        ConvertTo-Json $joins[0] | Should -BeExactly (ConvertTo-Json $join)
        @(Get-StrongboxSyncJoins -DbPath $db -DeviceId (New-Id 2) -Now $clock).Count | Should -Be 0

        $list = New-List 2 1, 2, 3, 8
        Save-StrongboxSyncNextList -DbPath $db @list | Out-Null
        Get-StrongboxSyncJoinState @ask | Should -BeExactly 'done'
        Save-StrongboxSyncJoin -DbPath $db -Join $join -Now $clock | Should -BeExactly 'waiting'
        @(Get-StrongboxSyncJoins -DbPath $db -DeviceId (New-Id 1) -Now $clock).Count | Should -Be 0
    }
    It 'gives an invite to one join only, compared letter by letter' {
        $db = New-Store
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 7) -DeviceId (New-Id 1) -Now $clock | Out-Null
        Save-StrongboxSyncJoin -DbPath $db -Join (New-Join 6 8) -Now $clock | Should -BeNullOrEmpty
        Save-StrongboxSyncJoin -DbPath $db -Join (New-Join 7 8) -Now $clock | Out-Null
        $before = Get-Dump $db
        foreach ($name in 'name', 'publicKey', 'signingKey', 'tokenHash', 'hmac') {
            # Letters that differ in case, and one that a comparison by culture does not see.
            foreach ($change in { $args[0].ToUpperInvariant() }, { $args[0] + [char]0x200D }) {
                $other = New-Join 7 8
                $other.$name = & $change $other.$name
                if ($other.$name -ceq (New-Join 7 8).$name -and $other.$name.Length -eq (New-Join 7 8).$name.Length) { continue }
                Save-StrongboxSyncJoin -DbPath $db -Join $other -Now $clock | Should -BeNullOrEmpty -Because $name
            }
        }
        Get-Dump $db | Should -BeExactly $before
    }
    It 'let no second join in between the look at the joins and the write' {
        $db = New-Store
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 7) -DeviceId (New-Id 1) -Now $clock | Out-Null
        # In a process of its own, because it replaces a function of the module.
        $ended = Wait-Child (Start-Child {
            param($Db)
            & (Get-Module StrongboxSync) {
                param($Db, $Other, $Now)
                $script:other = @{ DbPath = $Db; Join = $Other; Now = $Now }
                $script:query = ${function:Invoke-SqliteQuery}
                $script:second = $null
                function script:Invoke-SqliteQuery {
                    param([string] $DataSource, [object] $SQLiteConnection, [string] $Query, [hashtable] $SqlParameters)
                    & $script:query @PSBoundParameters
                    if ($script:second -or $Query -notlike 'SELECT * FROM joins*') { return }
                    $script:second = 'begun'
                    $given = $script:other
                    $script:second = try { Save-StrongboxSyncJoin @given } catch { $_.FullyQualifiedErrorId }
                }
            } $Db (New-Join 7 9) $clock
            Save-StrongboxSyncJoin -DbPath $Db -Join (New-Join 7 8) -Now $clock
            & (Get-Module StrongboxSync) { $script:second }
        } @($db))
        $ended.Error | Should -BeNullOrEmpty
        # The second one waits for the lock until its 5 seconds are over.
        -split $ended.Out | Should -BeExactly 'waiting', 'StrongboxSyncBusy'
        (Get-Row $db 'SELECT token_hash FROM joins').token_hash | Should -BeExactly (New-Join 7 8).tokenHash
    }
    It 'end after ten minutes, with their join' {
        $db = New-Store
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 7) -DeviceId (New-Id 1) -Now $clock | Out-Null
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 8) -DeviceId (New-Id 1) -Now $clock | Out-Null
        Save-StrongboxSyncJoin -DbPath $db -Join (New-Join 7 8) -Now $clock | Out-Null
        $late = $clock.AddMinutes(10)
        Get-StrongboxSyncJoinState -DbPath $db -InviteId (New-Id 7) -Now $late.AddSeconds(-1) | Should -Be 'waiting'
        Get-StrongboxSyncJoinState -DbPath $db -InviteId (New-Id 7) -Now $late | Should -BeNullOrEmpty
        @(Get-StrongboxSyncJoins -DbPath $db -DeviceId (New-Id 1) -Now $late).Count | Should -Be 0
        Save-StrongboxSyncJoin -DbPath $db -Join (New-Join 8 9) -Now $late.AddSeconds(-1) | Should -Be 'waiting'
        Save-StrongboxSyncJoin -DbPath $db -Join (New-Join 8 9) -Now $late | Should -BeNullOrEmpty
        Get-Count $db invites | Should -Be 0
        Get-Count $db joins | Should -Be 0
    }
    It 'number ten for each device at most, and have one ID each' {
        $db = New-Store
        foreach ($number in 1..10) { Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id $number) -DeviceId (New-Id 1) -Now $clock.AddMinutes($number -gt 1 ? 1 : 0) | Should -Be 'stored' }
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 11) -DeviceId (New-Id 1) -Now $clock | Should -BeExactly 'too-many'
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 5) -DeviceId (New-Id 1) -Now $clock | Should -BeExactly 'conflict'
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 5) -DeviceId (New-Id 2) -Now $clock | Should -BeExactly 'conflict'
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 12) -DeviceId (New-Id 2) -Now $clock | Should -Be 'stored'
        Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id 11) -DeviceId (New-Id 1) -Now $clock.AddMinutes(10) | Should -Be 'stored'
    }
}

Describe 'Health reports' {
    BeforeEach { Assert-Library }
    It 'come back as they were sent, the last one of each member' {
        $db = New-Store
        @(Get-StrongboxSyncReports -DbPath $db).Count | Should -Be 0
        $text = '{"deviceId":"' + (New-Id 2) + '","name":"caf\u00e9 \u0000 1","at":"2030-01-05T09:35:00Z","recoveryFingerprint":null,"checks":[{"name":"backup","level":"ok","since":"2030-01-04T02:00:00Z","text":"made-up"}]}'
        $report = ConvertFrom-Json $text
        Save-StrongboxSyncReport -DbPath $db -DeviceId (New-Id 3) -Report $report | Should -BeExactly 'stored'
        Get-Row $db "UPDATE health SET device_id = '$(New-Id 9)'"
        Save-StrongboxSyncReport -DbPath $db -DeviceId (New-Id 2) -Report ([pscustomobject]@{ deviceId = 'old' }) | Should -BeExactly 'stored'
        Save-StrongboxSyncReport -DbPath $db -DeviceId (New-Id 2) -Report $report | Should -BeExactly 'stored'
        $reports = @(Get-StrongboxSyncReports -DbPath $db)
        $reports.Count | Should -Be 1
        ConvertTo-Json $reports[0] -Compress -Depth 5 | Should -BeExactly (ConvertTo-Json $report -Compress -Depth 5)
        $reports[0].name.Length | Should -Be 8
        Save-StrongboxSyncReport -DbPath $db -DeviceId (New-Id 1) -Report ([pscustomobject]@{ deviceId = New-Id 1; checks = @() })
        $first = @(Get-StrongboxSyncReports -DbPath $db)[0]
        ConvertTo-Json $first -Compress | Should -BeExactly ('{"deviceId":"' + (New-Id 1) + '","checks":[]}')
    }
}

Describe 'Failed sign-ins' {
    BeforeEach { Assert-Library }
    It 'are counted up to ten, and begin anew ten minutes after the first' {
        $db = New-Store
        $given = @{ DbPath = $db; Address = '192.0.2.1' }
        foreach ($number in 0..9) { Add-StrongboxSyncFailure @given -Now $clock.AddMinutes($number / 2) | Should -BeFalse }
        $before = Get-Dump $db
        Add-StrongboxSyncFailure @given -Now $clock.AddMinutes(5) | Should -BeTrue
        Add-StrongboxSyncFailure @given -Now $clock.AddMinutes(10).AddSeconds(-1) | Should -BeTrue
        Get-Dump $db | Should -BeExactly $before
        Add-StrongboxSyncFailure -DbPath $db -Address '192.0.2.2' -Now $clock | Should -BeFalse
        foreach ($number in 1..10) { Add-StrongboxSyncFailure @given -Now $clock.AddMinutes(10) | Should -BeFalse }
        Add-StrongboxSyncFailure @given -Now $clock.AddMinutes(20).AddSeconds(-1) | Should -BeTrue
    }
    It 'are kept for 1,000 addresses, without the one that began first' {
        $db = New-Store
        # Address 7 began first, although it was stored last and failed again since.
        Get-Row $db @"
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000)
INSERT INTO failures (address, first_at, count)
SELECT 'far-' || i, CASE i WHEN 7 THEN '2030-01-05T09:28:00Z' ELSE '2030-01-05T09:29:00Z' END, CASE i WHEN 7 THEN 9 ELSE 1 END FROM n ORDER BY i = 7, i
"@
        Add-StrongboxSyncFailure -DbPath $db -Address 'far-8' -Now $clock | Should -BeFalse
        Get-Count $db failures | Should -Be 1000
        Add-StrongboxSyncFailure -DbPath $db -Address 'new-1' -Now $clock | Should -BeFalse
        Get-Count $db failures | Should -Be 1000
        Get-Row $db "SELECT id FROM failures WHERE address = 'far-7'" | Should -BeNullOrEmpty
        # Of those that began in one second, the one stored first goes.
        Add-StrongboxSyncFailure -DbPath $db -Address 'new-2' -Now $clock | Should -BeFalse
        Get-Row $db "SELECT id FROM failures WHERE address = 'far-1'" | Should -BeNullOrEmpty
        Get-Row $db "SELECT id FROM failures WHERE address = 'far-2'" | Should -Not -BeNullOrEmpty
        Get-Count $db failures | Should -Be 1000
    }
}

Describe 'A database that cannot take a request' {
    BeforeEach { Assert-Library }
    It 'stays busy for 5 seconds, then fails the request with StrongboxSyncBusy' {
        $db = New-Store
        $other = New-SQLiteConnection -DataSource $db
        try {
            Invoke-SqliteQuery -SQLiteConnection $other -Query 'BEGIN IMMEDIATE'
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $thrown = { Save-Revision $db 1 1 1 } | Should -Throw -PassThru
            $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 4.5
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 15
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'StrongboxSyncBusy'
            # A reader does not wait for the writer.
            (Get-Page $db items).Entries.Count | Should -Be 0
        } finally { $other.Close() }
        (Save-Revision $db 1 1 1).Result | Should -Be 'stored'
    }
    It 'gives every other fault another ID' {
        $db = New-DbPath
        [System.IO.File]::WriteAllText($db, 'made-up text that is no database ' * 100)
        $thrown = { Save-Revision $db 1 1 1 } | Should -Throw -PassThru
        $thrown.FullyQualifiedErrorId | Should -Not -Match 'StrongboxSyncBusy'
    }
    It 'waits for a writer that ends in time' {
        $db = New-Store
        $child = Start-Child {
            param($Db)
            $other = New-SQLiteConnection -DataSource $Db
            Invoke-SqliteQuery -SQLiteConnection $other -Query 'BEGIN IMMEDIATE'
            Set-Content -LiteralPath "$Db.held" -Value ''
            Start-Sleep -Seconds 1
            Invoke-SqliteQuery -SQLiteConnection $other -Query 'COMMIT'
            $other.Close()
        } $db
        while (-not (Test-Path -LiteralPath "$db.held") -and -not $child.Process.HasExited) { Start-Sleep -Milliseconds 20 }
        (Save-Revision $db 1 1 1).Result | Should -Be 'stored'
        (Wait-Child $child).Error | Should -BeNullOrEmpty
    }
    It 'keeps nothing of <Name> on a full disk' -ForEach @(
        @{ Name = 'a revision'; Do = { Save-Revision $db 1 1 2 @{ Envelope = New-Envelope 1 2 $big; AlsoKeep = (New-Envelope 1 0 'small'), (New-Envelope 1 0 $big) } } }
        @{ Name = 'kept envelopes'; Do = { Add-StrongboxSyncKept -DbPath $db -DeviceId (New-Id 1) -ItemId (New-Id 1 64) -Envelopes (New-Envelope 1 0 'small'), (New-Envelope 1 0 $big) -Now $clock -RoomBytes 100000000 } }
        @{ Name = 'a conflict'; Do = { Save-Conflict $db 1 1 $big } }
        @{ Name = 'a list'; Do = { $list = New-List 2 1; $list.List = [byte[]]::new(70000); Save-StrongboxSyncNextList -DbPath $db @list } }
    ) {
        $db = New-DbPath
        New-FullStore $db
        $big = 'x' * 70000
        $before = Get-Dump $db
        Mock New-SQLiteConnection -ModuleName StrongboxSync {
            $connection = [Strongbox.Sqlite.Connection]::new()
            $connection.Handle = [Strongbox.Sqlite.Helper]::Open($DataSource)
            [Strongbox.Sqlite.Helper]::ExecuteNonQuery($connection.Handle, 'PRAGMA max_page_count = 1') | Out-Null
            $connection
        }
        $thrown = $Do | Should -Throw '*full*' -PassThru
        $thrown.FullyQualifiedErrorId | Should -Not -Match 'StrongboxSyncBusy'
        Get-Dump $db | Should -BeExactly $before
        (Get-Row $db 'PRAGMA integrity_check').integrity_check | Should -Be 'ok'
    }
}

Describe 'A kill inside a request' {
    BeforeEach { Assert-Library }
    BeforeAll {
        if (-not $noLibrary) {
            $full = New-DbPath
            New-FullStore $full
            $empty = New-DbPath
            Initialize-StrongboxSyncStore -DbPath $empty
            function Copy-Start([string] $Name) {
                $db = New-DbPath
                Copy-Item -LiteralPath ($Name -eq 'first list' ? $empty : $full) -Destination $db
                $db
            }
            # What each request makes of the database when nothing stops it, and how many statements write.
            $whole = @{}
            $arguments = foreach ($name in $changes.Keys) { $whole[$name] = @{ Db = Copy-Start $name }; $name; $whole[$name].Db }
            $ended = Wait-Child (Start-Child {
                for ($at = 0; $at -lt $args.Count; $at += 2) {
                    Set-KillPoint 0
                    & $changes[$args[$at]] $args[$at + 1] | Out-Null
                    Get-WriteCount
                }
            } $arguments)
            if ($ended.ExitCode) { throw $ended.Error }
            $counts = -split $ended.Out
            $at = 0
            foreach ($name in $changes.Keys) {
                $whole[$name].Writes = [int]$counts[$at++]
                $whole[$name].After = Get-Dump $whole[$name].Db
            }
        }
    }
    It 'leaves the state before it: <Name>' -ForEach $changeNames {
        $writes = $whole[$Name].Writes
        $writes | Should -BeGreaterThan 1
        $points = @(1..$writes)
        # Each of its envelopes is one statement like the others.
        if ($Name -eq 'large kept') { $points = @([int]($writes / 2), $writes) }
        $before = Get-Dump (Copy-Start $Name)
        $whole[$Name].After | Should -Not -BeExactly $before
        for ($at = 0; $at -lt $points.Count; $at += 3) {
            $running = foreach ($point in $points[$at..[Math]::Min($at + 2, $points.Count - 1)]) {
                $db = Copy-Start $Name
                $child = Start-Child {
                    param($Db, $Name, $Point)
                    Set-KillPoint $Point
                    & $changes[$Name] $Db | Out-Null
                    'it went on'
                } $db, $Name, $point
                @{ Db = $db; Point = $point; Child = $child }
            }
            foreach ($one in $running) {
                $ended = Wait-Child $one.Child
                "$($ended.Out)$($ended.Error)" | Should -BeNullOrEmpty -Because "it was killed at statement $($one.Point)"
                $ended.ExitCode | Should -Not -Be 0
                (Get-Row $one.Db 'PRAGMA integrity_check').integrity_check | Should -Be 'ok'
                Initialize-StrongboxSyncStore -DbPath $one.Db
                Get-Dump $one.Db | Should -BeExactly $before -Because "it was killed at statement $($one.Point)"
                & $changes[$Name] $one.Db | Out-Null
                Get-Dump $one.Db | Should -BeExactly $whole[$Name].After
            }
        }
    }
}

Describe 'Two processes at once' {
    BeforeEach { Assert-Library }
    BeforeAll {
        if (-not $noLibrary) {
            $db = New-Store @(@(1..3) + @(50..90) + @(101..115) + @(201..215) + @(302..331))
            foreach ($round in $rounds) {
                foreach ($number in 1..9) { Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id (1000 + 20 * $round + $number)) -DeviceId (New-Id (70 + $round)) -Now $clock | Out-Null }
                Add-StrongboxSyncInvite -DbPath $db -InviteId (New-Id (800 + $round)) -DeviceId (New-Id (50 + $round)) -Now $clock | Out-Null
            }
            $start = New-DbPath
            New-FullStore $start
            $empty = New-DbPath
            Initialize-StrongboxSyncStore -DbPath $empty
            foreach ($round in $rounds) {
                Copy-Item -LiteralPath $empty -Destination "$db-empty-$round"
                foreach ($kind in @('two', 'tie', 'made', 'stop') + @($lastWrites.Keys)) { Copy-Item -LiteralPath $start -Destination "$db-$kind-$round" }
            }
            $run = {
                param($Db, $Side)
                # What is loaded at the first call is loaded before the first round.
                Get-StrongboxSyncList -DbPath $Db | Out-Null
                $results = [ordered]@{ times = [ordered]@{} }
                foreach ($name in @($races.Keys) + @($lastWrites.Keys | ForEach-Object { "removed $_" })) {
                    $times = [System.Collections.Generic.List[object]]::new()
                    $results[$name] = @(foreach ($round in $rounds) {
                        # The write comes up to 8 ms late, so in some rounds the list is first.
                        Wait-Round $Db $Side (-not $Side -and -not $races.Contains($name) ? 2 * ($round % 5) : 0)
                        $began = [datetime]::UtcNow.Ticks
                        if ($races.Contains($name)) { $answer = @(& $races[$name] $Db $Side $round) }
                        else {
                            $write = $name.Substring(8)
                            $answer = @(if ($Side) { Remove-Device3 "$Db-$write-$round" } else { & $lastWrites[$write] "$Db-$write-$round" })
                        }
                        $times.Add(@($began, [datetime]::UtcNow.Ticks))
                        , $answer
                    })
                    $results.times[$name] = $times
                }
                ConvertTo-Json $results -Depth 5 -Compress
            }
            $children = (Start-Child $run $db, 0), (Start-Child $run $db, 1)
            $ended = foreach ($child in $children) { Wait-Child $child }
            if ($ended.ExitCode -ne 0) { throw $ended.Error -join "`n" }
            $sides = foreach ($one in $ended) { ConvertFrom-Json $one.Out -AsHashtable }
            function Get-Both([string] $Race, [int] $Round) { @($sides[0][$Race][$Round - 1]) + @($sides[1][$Race][$Round - 1]) }
        }
    }
    It 'do overlap in each race' {
        $sides[0].times.Count | Should -Be ($races.Count + $lastWrites.Count)
        foreach ($race in $sides[0].times.Keys) {
            $together = foreach ($round in $rounds) {
                $one, $other = $sides[0].times[$race][$round - 1], $sides[1].times[$race][$round - 1]
                if ($one[0] -lt $other[1] -and $other[0] -lt $one[1]) { $round }
            }
            @($together).Count | Should -BeGreaterThan 0 -Because "the calls of '$race' have to run at the same time in some round"
        }
    }
    It 'let one win: <Race>' -ForEach @(
        @{ Race = 'revision'; Won = 'stored'; Lost = 'conflict' }
        @{ Race = 'room'; Won = 'stored'; Lost = 'no-room' }
        @{ Race = 'new items'; Won = 'stored'; Lost = 'no-room' }
        @{ Race = 'first list'; Won = 'stored'; Lost = 'conflict' }
        @{ Race = 'made from'; Won = 'stored'; Lost = 'conflict' }
        @{ Race = 'one invite'; Won = 'stored'; Lost = 'conflict' }
        @{ Race = 'last invite'; Won = 'stored'; Lost = 'too-many' }
        @{ Race = 'join'; Won = 'waiting'; Lost = $null }
    ) {
        foreach ($round in $rounds) {
            $both = Get-Both $Race $round
            @($both -ceq $Won).Count | Should -Be 1 -Because "of round $round one wins: $($both -join ', ')"
            if ($Lost) { @($both -ceq $Lost).Count | Should -Be 1 }
        }
    }
    It 'leave the greater of two lists' {
        foreach ($round in $rounds) {
            $sides[0]['two lists'][$round - 1] | Should -Be 'stored'
            (Get-StrongboxSyncList -DbPath "$db-two-$round").Version | Should -Be 3
            $sides[1]['one version'][$round - 1] | Should -Be 'stored'
            (Get-StrongboxSyncList -DbPath "$db-tie-$round").ListHash | Should -BeExactly ('b' * 64)
        }
    }
    It 'store the last write of a device before the list that removes it, or not at all: <Name>' -ForEach $lastWriteNames {
        # The list moves a conflict of device 3 into the history, so the entry numbers show which came first.
        $alone, $after = (New-DbPath), (New-DbPath)
        foreach ($one in $alone, $after) { Copy-Item -LiteralPath $start -Destination $one }
        & $lastWrites[$Name] $after | Should -BeExactly 'stored'
        foreach ($one in $alone, $after) { Remove-Device3 $one | Should -Be 'stored' }
        $states = @{ 'no-member' = Get-Dump $alone; 'stored' = Get-Dump $after }
        foreach ($round in $rounds) {
            $sides[1]["removed $Name"][$round - 1] | Should -Be 'stored'
            $answer = @($sides[0]["removed $Name"][$round - 1])[0]
            $answer | Should -BeIn 'stored', 'no-member'
            Get-Dump "$db-$Name-$round" | Should -BeExactly $states[$answer] -Because "round $round answered $answer"
        }
    }
    It 'leave no stop by a device that a list removes' {
        foreach ($round in $rounds) {
            $sides[1]['stop'][$round - 1] | Should -Be 'stored'
            (Get-StrongboxSyncList -DbPath "$db-stop-$round").Stops.stoppedBy | Should -Not -Contain (New-Id 3)
        }
    }
    It 'agree on the time of the first stop' {
        foreach ($round in $rounds) {
            $times = Get-Both 'first stop' $round
            $times.Count | Should -Be 2
            $times[0] | Should -Not -BeNullOrEmpty
            $times[0] | Should -BeExactly $times[1]
        }
    }
    It 'count ten failures of one address and no more' {
        foreach ($round in $rounds) { @((Get-Both 'failures' $round) -eq $false).Count | Should -Be 10 }
    }
    It 'leave a room that fits what is stored' {
        foreach ($file in @($db) + @(foreach ($round in $rounds) { "$db-conflict-$round" })) {
            $stored = @{}
            foreach ($row in Get-Row $file 'SELECT device_id, sum(bytes) AS bytes FROM (SELECT device_id, bytes FROM history UNION ALL SELECT device_id, bytes FROM conflicts) GROUP BY device_id') { $stored[$row.device_id] = $row.bytes }
            foreach ($row in Get-Row $file 'SELECT device_id, bytes FROM room') { $row.bytes | Should -Be $stored[$row.device_id] }
        }
        (Get-Row $db 'PRAGMA integrity_check').integrity_check | Should -Be 'ok'
    }
}
