#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $script:modulePath -Force
    $script:savedHome = $env:STRONGBOX_HOME

    function Use-NewHome {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
        $script:sent = Join-Path $env:STRONGBOX_HOME 'sent'
    }
    function Use-NewStore { Use-NewHome; InModuleScope Strongbox { Initialize-StrongboxStore } }
    function Set-Value([string] $Name, [string] $Value = 'made-up') {
        InModuleScope Strongbox -Parameters @{ N = $Name; V = $Value } { Save-StrongboxRecord -Name $N -Value $V }
    }
    function Read-Record([string] $Name) { InModuleScope Strongbox -Parameters @{ N = $Name } { Get-StrongboxRecord -Name $N } }
    function Save-Sent([string] $State, $Records, [string] $Target = 'api', [string] $Project = 'owner/repo', [switch] $Replace, $Place = 'host:path') {
        $Records = @($Records | ForEach-Object { $_ -is [string] ? (Read-Record $_) : $_ })
        $p = @{ Project = $Project; Target = $Target; Place = $Place; Records = @($Records); State = $State; Replace = $Replace }
        InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxSent @P }
    }
    function Send([string[]] $Names, [string] $Target = 'api', [switch] $Replace, $Place = 'host:path') {
        Save-Sent 'may-hold' $Names $Target -Replace:$Replace -Place $Place
        Save-Sent 'sent' $Names $Target -Replace:$Replace -Place $Place
    }
    function Enter-Send([string] $Target = 'api', [string] $Project = 'owner/repo') {
        InModuleScope Strongbox -Parameters @{ P = @{ Project = $Project; Target = $Target } } { Enter-StrongboxSendLock @P }
    }
    function Exit-Send($Lock) { InModuleScope Strongbox -Parameters @{ L = $Lock } { Exit-StrongboxLock -Lock $L } }
    function Get-States([string] $Target = 'api') {
        @(Get-StrongboxSentList | Where-Object Target -EQ $Target | Sort-Object Name, State | ForEach-Object { "$($_.Name)=$($_.State)" }) -join '; '
    }
    function Get-Places { @(Get-StrongboxSentList | ForEach-Object { "$($_.Place) $($_.Name)=$($_.State)" } | Sort-Object -CaseSensitive) }
    function Get-ThrownError([scriptblock] $Action) {
        try { & $Action | Out-Null } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Assert-Refused($ErrorRecord, [string] $Id) {
        $ErrorRecord.FullyQualifiedErrorId | Should -Match "^$Id(,|$)"
        $ErrorRecord.Exception.Message | Should -Not -Match 'not found|missing|unreadable'
    }
    function Get-SentFile([string] $Target = 'api') { Join-Path $script:sent "t_owner%2Frepo=$Target.json" }
}

AfterAll { $env:STRONGBOX_HOME = $script:savedHome }

Describe 'What a target holds' {
    BeforeEach { Use-NewStore; Set-Value 'x' 'made-up-x'; Set-Value 'y' 'made-up-y' }

    It 'is empty before anything is sent' {
        @(Get-StrongboxSentList) | Should -HaveCount 0
    }

    It 'shows nothing as current at a place that a replacing send may have emptied' {
        Send 'x', 'y' -Replace
        Send 'y' -Place 'other:path'
        Save-Sent 'may-hold' 'x' -Replace
        Get-Places | Should -Be 'host:path x=may hold', 'host:path y=may hold', 'other:path y=current'
        Save-Sent 'sent' 'x' -Replace
        Get-Places | Should -Be 'host:path x=current', 'other:path y=current'
    }

    It 'is may hold before the send ends, and current after' {
        $before = [datetime]::UtcNow
        Save-Sent 'may-hold' 'x'
        Get-States | Should -BeExactly 'x=may hold'
        Save-Sent 'sent' 'x' | Should -BeNullOrEmpty

        $row = Get-StrongboxSentList
        $row.PSObject.Properties.Name | Should -Be @('Project', 'Target', 'Place', 'Name', 'State', 'Time', 'Damaged', 'Blocked', 'Settled', 'Path', 'Note')
        $row.Project | Should -BeExactly 'owner/repo'
        $row.Target | Should -BeExactly 'api'
        $row.Place | Should -BeExactly 'host:path'
        $row.Name | Should -BeExactly 'x'
        $row.State | Should -BeExactly 'current'
        $row.Time.Kind | Should -Be 'Utc'
        $row.Time | Should -BeGreaterOrEqual $before
        $row.Damaged | Should -BeExactly $false
        $row.Blocked | Should -BeExactly $false
    }

    It 'turns out of date when the secret changes, and current when it is sent again' {
        Send 'x', 'y'
        Set-Value 'x' 'made-up-2'
        Get-States | Should -BeExactly 'x=out of date; y=current'
        Send 'x'
        Get-States | Should -BeExactly 'x=current; y=current'
    }

    It 'stays current when only a note changes' {
        Send 'x'
        InModuleScope Strongbox { Save-StrongboxRecord -Name 'x' -Purpose 'P' }
        Get-States | Should -BeExactly 'x=current'
    }

    It 'turns out of date when the secret changes after a send that did not end' {
        Save-Sent 'may-hold' 'x'
        Set-Value 'x' 'made-up-2'
        Get-States | Should -BeExactly 'x=out of date'
    }

    It 'lists the old value and the new one until a send of the new one has ended' {
        Send 'x'
        Set-Value 'x' 'made-up-2'
        Save-Sent 'may-hold' 'x'
        Get-States | Should -BeExactly 'x=may hold; x=out of date'
        Set-Value 'x' 'made-up-3'
        Save-Sent 'may-hold' 'x'
        Get-States | Should -BeExactly 'x=may hold; x=out of date; x=out of date'
        Send 'x'
        Get-States | Should -BeExactly 'x=current'
    }

    It 'has one entry for a value that is sent twice without an end' {
        Save-Sent 'may-hold' 'x'
        Save-Sent 'may-hold' 'x'
        Get-States | Should -BeExactly 'x=may hold'
    }

    It 'is removed once the secret is gone, and out of date if the name comes back' {
        Send 'x', 'y'
        InModuleScope Strongbox { Remove-StrongboxRecord -Name 'x' }
        Get-States | Should -BeExactly 'x=removed; y=current'
        Set-Value 'x' 'made-up-x'
        Get-States | Should -BeExactly 'x=out of date; y=current'
    }

    It 'keeps a secret dropped from the list, unless the target was replaced' {
        Send 'x', 'y'
        Send 'x'
        Get-States | Should -BeExactly 'x=current; y=current'
        Send 'x' -Replace
        Get-States | Should -BeExactly 'x=current'
        Send @() -Replace
        Get-States | Should -BeExactly ''
    }

    It 'drops nothing until a replacing send has ended' {
        Send 'x', 'y'
        Save-Sent 'may-hold' 'x' -Replace
        Get-States | Should -BeExactly 'x=may hold; y=may hold'
    }

    It 'drops what an earlier failed send may have left, once the target is replaced' {
        Save-Sent 'may-hold' 'y'
        Send 'x' -Replace
        Get-States | Should -BeExactly 'x=current'
    }

    It 'tells a global secret from a project secret, and ignores case' {
        Set-Value 'Tools.Key'
        Set-Value 'Tools.Key::owner/repo'
        Send 'tools.key', 'TOOLS.KEY::owner/repo'
        Get-States | Should -Be 'Tools.Key=current; Tools.Key::owner/repo=current'
        Set-Value 'tools.key::OWNER/repo' 'made-up-2'
        Get-States | Should -Be 'Tools.Key=current; Tools.Key::owner/repo=out of date'
        Send 'Tools.Key::owner/repo'
        @(Get-StrongboxSentList) | Should -HaveCount 2
    }

    It 'keeps projects and targets apart' {
        Save-Sent 'sent' 'x' -Project 'a' -Target 'b=c'
        Save-Sent 'sent' 'x' -Project 'a=b' -Target 'c'
        Save-Sent 'sent' 'x' -Project 'a::b' -Target 'con'
        Save-Sent 'sent' 'y' -Project 'a' -Target 'c/d "e" %20'
        @(Get-StrongboxSentList | ForEach-Object { "$($_.Project) $($_.Target) $($_.Name)" } | Sort-Object) |
            Should -Be @('a b=c x', 'a c/d "e" %20 y', 'a::b con x', 'a=b c x')
    }

    It 'writes no value, no protected value and no hash of one' {
        $value = 'made-up-value-to-look-for'
        Set-Value 'x' $value
        Send 'x'
        $record = Read-Record 'x'
        $file = [IO.Directory]::GetFiles($script:sent)
        $file | Should -HaveCount 1
        $file | Should -Be (Get-SentFile)
        $text = [IO.File]::ReadAllText($file)
        $text.Contains($record.ValueId) | Should -BeTrue
        foreach ($bytes in [Text.Encoding]::UTF8.GetBytes($value), [Convert]::FromBase64String($record.Value)) {
            foreach ($algorithm in 'MD5', 'SHA1', 'SHA256', 'SHA512') {
                $hash = [Security.Cryptography.HashAlgorithm]::Create($algorithm).ComputeHash($bytes)
                $text | Should -Not -Match ([Convert]::ToHexString($hash))
                $text.Contains([Convert]::ToBase64String($hash)) | Should -BeFalse
            }
        }
        $text.Contains($value) | Should -BeFalse
        $text.Contains($record.Value) | Should -BeFalse

        $json = $text | ConvertFrom-Json -AsHashtable
        @($json.Keys) | Should -Be @('format', 'project', 'target', 'secrets')
        @($json.secrets[0].Keys) | Should -Be @('name', 'place', 'valueId', 'state', 'time')
    }
}

Describe 'Where a target points' {
    BeforeEach { Use-NewStore; Set-Value 'x' 'made-up-x'; Set-Value 'y' 'made-up-y' }

    It 'keeps what was sent to the old place, also when the new place is replaced' {
        Send 'x', 'y' -Place 'old:p'
        Send 'x' -Place 'new:p' -Replace
        Get-Places | Should -BeExactly @('new:p x=current', 'old:p x=current', 'old:p y=current')
        Set-Value 'x' 'made-up-2'
        Send 'x' -Place 'new:p'
        Get-Places | Should -BeExactly @('new:p x=current', 'old:p x=out of date', 'old:p y=current')
    }

    It 'settles nothing at another place' {
        Save-Sent 'may-hold' 'x' -Place 'old:p'
        Send 'x' -Place 'new:p'
        Get-Places | Should -BeExactly @('new:p x=current', 'old:p x=may hold')
    }

    It 'tells places apart by <Case>' -ForEach @(
        @{ Case = 'case'; One = 'h:/a'; Other = 'h:/A' }
        @{ Case = 'an invisible character'; One = 'h:/ab'; Other = "h:/a$([char]0xAD)b" }
        @{ Case = 'the form of an accent'; One = "h:/$([char]0xE9)"; Other = "h:/e$([char]0x301)" }
    ) {
        Send 'x' -Place $One
        Send 'y' -Place $Other -Replace
        $rows = @(Get-StrongboxSentList | Sort-Object Name)
        $rows | Should -HaveCount 2
        $rows[0].Place.Equals($One) | Should -BeTrue
        $rows[1].Place.Equals($Other) | Should -BeTrue
    }

    It 'accepts an empty place, and refuses one that is null or not text' {
        foreach ($place in $null, 5) {
            Assert-Refused (Get-ThrownError { Save-Sent 'may-hold' 'x' -Place $place }) 'StrongboxSentRefused'
        }
        Test-Path -LiteralPath $script:sent | Should -BeFalse
        Send 'x' -Place ''
        $row = Get-StrongboxSentList
        $row.State | Should -BeExactly 'current'
        $row.Place | Should -BeOfType [string]
        $row.Place | Should -BeExactly ''
    }

    It 'must be given' {
        InModuleScope Strongbox { (Get-Command Save-StrongboxSent).Parameters['Place'].Attributes.Mandatory } | Should -Contain $true
    }
}

Describe 'One send to a target at a time' {
    BeforeEach { Use-NewStore; Set-Value 'x' 'made-up-1'; Set-Value 'y'; $script:lock = $null }
    AfterEach { if ($script:lock) { Exit-Send $script:lock } }

    # First and Second are what two senders send. Began is listed after the first sender's first record, Open when neither
    # sender recorded an end, and Ended once the second one did.
    Context '<Case>' -ForEach @(
        @{ Case = 'two replacing sends of different secrets'; First = @('x'); Second = @('y'); Replace = $true
            Began = 'x=may hold'; FirstEnded = 'x=current'; Open = 'x=may hold; y=may hold'; Ended = 'y=current' }
        @{ Case = 'a second replacing send of fewer secrets'; First = @('x', 'y'); Second = @('x'); Replace = $true
            Began = 'x=may hold; y=may hold'; FirstEnded = 'x=current; y=current'; Open = 'x=may hold; y=may hold'; Ended = 'x=current' }
        @{ Case = 'a second replacing send of a new value and one more secret'; First = @('x'); Second = @('x', 'y'); Replace = $true; Change = $true
            Began = 'x=out of date'; FirstEnded = 'x=out of date'; Open = 'x=may hold; x=out of date; y=may hold'; Ended = 'x=current; y=current' }
        @{ Case = 'a first replacing send of nothing'; First = @(); Second = @('y'); Replace = $true
            Began = ''; FirstEnded = ''; Open = 'y=may hold'; Ended = 'y=current' }
        @{ Case = 'a second send of a new value'; First = @('x'); Second = @('x'); Replace = $false; Change = $true
            Began = 'x=out of date'; FirstEnded = 'x=out of date'; Open = 'x=may hold; x=out of date'; Ended = 'x=current' }
    ) {
        BeforeEach {
            $script:records = @($First | ForEach-Object { Read-Record $_ })
            $script:lock = Enter-Send
            Save-Sent 'may-hold' $script:records -Replace:$Replace
            if ($Change) { Set-Value 'x' 'made-up-2' }
        }

        It 'refuses the second sender until the first is done' {
            $before = [IO.File]::ReadAllText((Get-SentFile))
            Assert-Refused (Get-ThrownError { Enter-Send }) 'StrongboxSendRunning'
            [IO.File]::ReadAllText((Get-SentFile)) | Should -BeExactly $before
            Get-States | Should -BeExactly $Began

            Save-Sent 'sent' $script:records -Replace:$Replace
            Get-States | Should -BeExactly $FirstEnded
            Exit-Send $script:lock
            $script:lock = $null
            $script:lock = Enter-Send
            Send $Second -Replace:$Replace
            Get-States | Should -BeExactly $Ended
        }

        It 'lists every value while neither send has ended' {
            Exit-Send $script:lock
            $script:lock = $null
            $script:lock = Enter-Send
            Save-Sent 'may-hold' $Second -Replace:$Replace
            Get-States | Should -BeExactly $Open
            Save-Sent 'sent' $Second -Replace:$Replace
            Get-States | Should -BeExactly $Ended
        }
    }

    It 'names the target, and knows it in any case' {
        $script:lock = Enter-Send
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $fault = Get-ThrownError { Enter-Send 'API' 'Owner/Repo' }
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 5
        Assert-Refused $fault 'StrongboxSendRunning'
        $fault.Exception.Message | Should -BeLike "*target 'API' of 'Owner/Repo'*"
        $fault.CategoryInfo.TargetName | Should -BeExactly 'API'
    }

    It 'leaves other targets, projects and homes free' {
        $locks = [Collections.Generic.List[object]]::new()
        try {
            $locks.Add((Enter-Send))
            $locks.Add((Enter-Send 'other'))
            $locks.Add((Enter-Send 'api' 'owner/other'))
            Use-NewStore
            $locks.Add((Enter-Send))
            $locks | Should -HaveCount 4
        } finally { foreach ($lock in $locks) { Exit-Send $lock } }
    }
}

Describe 'What cannot be told' {
    BeforeEach {
        Use-NewStore
        Set-Value 'x'; Set-Value 'y'
        Send 'x', 'y'
        Send 'x' 'other'
    }

    It 'is unknown for a secret whose record is damaged' {
        [IO.File]::WriteAllText((Join-Path $script:store 's_x.json'), '{')
        Get-States | Should -BeExactly 'x=unknown; y=current'
    }

    It 'is unknown for a secret whose record is blocked' {
        $stream = [IO.File]::Open((Join-Path $script:store 's_x.json'), 'Open', 'Read', 'None')
        try { Get-States | Should -BeExactly 'x=unknown; y=current' } finally { $stream.Dispose() }
    }

    It 'is unknown for every secret when the store cannot be used' {
        [IO.Directory]::Move($script:store, "$($script:store)-gone")
        Get-States | Should -BeExactly 'x=unknown; y=unknown'
        Test-Path -LiteralPath $script:store | Should -BeFalse
    }

    It 'reports <Case> as damaged, by name, beside the other targets' -ForEach @(
        @{ Case = 'a file cut short'; Edit = { param($t) $t.Substring(0, 40) } }
        @{ Case = 'an empty file'; Edit = { '' } }
        @{ Case = 'another format'; Edit = { param($t) $t -replace '"format": 1', '"format": 2' } }
        @{ Case = 'the record of another target'; Edit = { param($t) $t -replace '"api"', '"web"' } }
        @{ Case = 'an unknown state'; Edit = { param($t) $t -replace '"sent"', '"later"' } }
        @{ Case = 'an entry without a valueId'; Edit = { param($t) $t -replace '"valueId": "[^"]+"', '"valueId": null' } }
        @{ Case = 'an entry without a place'; Edit = { param($t) $t -replace '"place"', '"where"' } }
        @{ Case = 'null for a place'; Edit = { param($t) $t -replace '"place": "[^"]+"', '"place": null' } }
        @{ Case = 'no list of secrets'; Edit = { param($t) $t -replace '"secrets"', '"others"' } }
        @{ Case = 'null for the list of secrets'; Edit = { '{"format":1,"project":"owner/repo","target":"api","secrets":null}' } }
    ) {
        $file = Get-SentFile
        $before = [IO.File]::ReadAllText($file)
        $after = & $Edit $before
        $after | Should -Not -BeExactly $before
        [IO.File]::WriteAllText($file, $after)

        $rows = @(Get-StrongboxSentList | Where-Object Target -EQ 'api')
        $rows | Should -HaveCount 1
        $rows[0].Project | Should -BeExactly 'owner/repo'
        $rows[0].Name | Should -BeNullOrEmpty
        $rows[0].State | Should -BeExactly 'unknown'
        $rows[0].Damaged | Should -BeTrue
        $rows[0].Blocked | Should -BeFalse
        Get-States 'other' | Should -BeExactly 'x=current'
    }

    It 'reports a file that cannot be opened as blocked, beside the other targets' {
        $stream = [IO.File]::Open((Get-SentFile), 'Open', 'Read', 'None')
        try {
            $rows = @(Get-StrongboxSentList | Where-Object Target -EQ 'api')
            $rows | Should -HaveCount 1
            $rows[0].State | Should -BeExactly 'unknown'
            $rows[0].Damaged | Should -BeFalse
            $rows[0].Blocked | Should -BeTrue
            Get-States 'other' | Should -BeExactly 'x=current'
        } finally { $stream.Dispose() }
    }

    It 'refuses to save over a damaged file, so that no entry is lost unseen' {
        $file = Get-SentFile
        [IO.File]::WriteAllText($file, '{')
        foreach ($state in 'may-hold', 'sent') {
            $fault = Get-ThrownError { Save-Sent $state 'x' -Replace }
            Assert-Refused $fault 'StrongboxRecordDamaged'
            $fault.Exception.Message | Should -Match "target 'api' of 'owner/repo'"
        }
        [IO.File]::ReadAllText($file) | Should -BeExactly '{'
    }

    It 'reads a healthy home however its path is written' {
        foreach ($path in $env:STRONGBOX_HOME.Replace('\', '/'), "$env:STRONGBOX_HOME\", "$env:STRONGBOX_HOME\store\..") {
            $read = @(InModuleScope Strongbox -Parameters @{ H = $path } { Get-StrongboxSentRecord -StoreHome $H })
            $read.Damaged | Should -Be @($false, $false)
            $read[0].Entries | Should -HaveCount 2
        }
    }

    It 'ignores leftover temporary files' {
        [IO.File]::WriteAllText((Join-Path $script:sent 'left.tmp'), '{')
        @(Get-StrongboxSentList) | Should -HaveCount 3
    }
}

Describe 'A target with unknown sends' {
    BeforeEach {
        Use-NewStore
        Set-Value 'x'
        Set-Value 'y'
        Send 'x'
        $record = [IO.File]::ReadAllText((Get-SentFile)) | ConvertFrom-Json -AsHashtable -DateKind String
        $record.unknown = @{ since = '2026-12-25T10:00:00.0000000Z'; until = '2026-12-25T11:00:00.0000000Z'; settled = @() }
        [IO.File]::WriteAllText((Get-SentFile), ($record | ConvertTo-Json -Depth 6))
    }

    It 'has a last row without a name, with the time since when' {
        $rows = @(Get-StrongboxSentList)
        $rows | Should -HaveCount 2
        $rows[0].Name | Should -BeExactly 'x'
        $rows[1].Name | Should -BeNullOrEmpty
        $rows[1].Place | Should -BeNullOrEmpty
        $rows[1].State | Should -BeExactly 'unknown'
        $rows[1].Time | Should -Be ([datetime]::new(2026, 12, 25, 10, 0, 0, [DateTimeKind]::Utc))
        $rows[1].Damaged, $rows[1].Blocked | Should -Be $false, $false
        @($rows[1].Settled) | Should -HaveCount 0
    }

    It 'says in that row, and in no other, that sends learned from other backups may be older than its time' {
        $rows = @(Get-StrongboxSentList)
        $rows[0].Note | Should -BeNullOrEmpty
        $rows[1].Note | Should -Match 'after this time are unknown.*other backups may be older'
    }

    It 'keeps the row through sends, and ends it for a place only when a replacing send there has ended' {
        $settled = { @(Get-StrongboxSentList | Where-Object { -not $_.Name } | ForEach-Object { "[$($_.Settled -join ',')]" }) }
        Send 'x', 'y'
        & $settled | Should -Be '[]'
        Save-Sent 'may-hold' 'x' -Replace
        & $settled | Should -Be '[]'
        Save-Sent 'sent' 'x' -Replace
        & $settled | Should -Be '[host:path]'
        Send 'y' -Place 'other:path'
        & $settled | Should -Be '[host:path]'
        Send 'y' -Place 'other:path' -Replace
        Save-Sent 'may-hold' 'y' -Replace
        & $settled | Should -Be '[host:path,other:path]'
    }
}

Describe 'Merging the unknown sends of a home and a backup' {
    It 'keeps a place settled only when no unknown send can still be there: <Case>' -ForEach @(
        @{ Case = 'only the home did, before the backup''s sends ended'; Mine = 3; MineSettled = @{ p = 4 }; Theirs = 5; TheirsSettled = @{}; Settled = @() }
        @{ Case = 'only the backup did, before the home''s sends ended'; Mine = 5; MineSettled = @{}; Theirs = 3; TheirsSettled = @{ p = 4 }; Settled = @() }
        @{ Case = 'the home did, after the backup''s sends ended'; Mine = 3; MineSettled = @{ p = 6 }; Theirs = 5; TheirsSettled = @{}; Settled = @('p at 6') }
        @{ Case = 'each did, at its own time'; Mine = 3; MineSettled = @{ p = 4 }; Theirs = 5; TheirsSettled = @{ p = 6 }; Settled = @('p at 6') }
        @{ Case = 'the places differ only in case'; Mine = 3; MineSettled = @{ p = 4 }; Theirs = 5; TheirsSettled = @{ P = 6 }; Settled = @('P at 6') }
    ) {
        $day = [datetime]::new(2026, 12, 25, 0, 0, 0, [DateTimeKind]::Utc)
        $side = {
            param($Since, $Until, $Places)
            [pscustomobject]@{ Since = $day.AddHours($Since); Until = $day.AddHours($Until); Settled = @($Places.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Place = $_.Key; Time = $day.AddHours($_.Value) } }) }
        }
        $sides = @{ Mine = & $side 2 $Mine $MineSettled; Theirs = & $side 1 $Theirs $TheirsSettled }
        $merged = InModuleScope Strongbox -Parameters @{ S = $sides } { Merge-StrongboxSentUnknown @S }
        $merged.Since.Hour | Should -Be 1
        $merged.Until.Hour | Should -Be 5
        @($merged.Settled | ForEach-Object { "$($_.Place) at $($_.Time.Hour)" }) | Should -BeExactly $Settled
    }
}

Describe 'Merging the entries of a home and a backup' {
    It 'keeps the home''s sent entry as <Expected> when <Case>' -ForEach @(
        @{ Case = 'the backup has the same'; Theirs = @{ n = 'a'; s = 'sent'; t = 2 }; Expected = 'sent' }
        @{ Case = 'the backup has the same, and a later send of another secret there'; Theirs = @{ n = 'a'; s = 'sent'; t = 2 }, @{ n = 'b'; s = 'sent'; t = 3 }; Expected = 'sent' }
        @{ Case = 'the backup was made before it and has an earlier send to another place'; Theirs = @{ n = 'b'; s = 'sent'; t = 1; p = 'q' }; Made = 1; Expected = 'sent' }
        @{ Case = 'the backup has an earlier send only'; Theirs = @{ n = 'b'; s = 'sent'; t = 1 }; Made = 1; Expected = 'sent' }
        @{ Case = 'the backup was made before it and has no entries'; Theirs = @(); Made = 1; Expected = 'sent' }
        @{ Case = 'the unknown sends of the backup ended before it'; Theirs = @(); Until = 1; Made = 1; Expected = 'sent' }
        @{ Case = 'the backup was made after it and has no entries'; Theirs = @(); Expected = 'may-hold' }
        @{ Case = 'the backup was made after it and has entries at another place only'; Theirs = @{ n = 'b'; s = 'sent'; t = 3; p = 'q' }; Expected = 'may-hold' }
        @{ Case = 'the backup has a later value there'; Theirs = @{ n = 'A'; v = 'v2'; s = 'sent'; t = 3 }; Expected = 'may-hold' }
        @{ Case = 'the backup has a later send there and not this entry'; Theirs = @{ n = 'b'; s = 'sent'; t = 3 }; Expected = 'may-hold' }
        @{ Case = 'the backup has a later send there, and a clock set back has its time before this entry'; Theirs = @{ n = 'b'; s = 'sent'; t = 3 }; Made = 1; Expected = 'may-hold' }
        @{ Case = 'the backup has a later unended send there, and a clock set back has its time before this entry'; Theirs = @{ n = 'b'; s = 'may-hold'; t = 3 }; Made = 1; Expected = 'may-hold' }
        @{ Case = 'the backup has a later send to another place only, and a clock set back has its time before this entry'; Theirs = @{ n = 'b'; s = 'sent'; t = 3; p = 'q' }; Made = 1; Expected = 'sent' }
        @{ Case = 'the backup has the same and a later send there, and a clock set back has its time before both'; Theirs = @{ n = 'a'; s = 'sent'; t = 2 }, @{ n = 'b'; s = 'sent'; t = 3 }; Made = 1; Expected = 'sent' }
        @{ Case = 'the backup has a later send there and an older may-hold of this entry'; Theirs = @{ n = 'a'; s = 'may-hold'; t = 1 }, @{ n = 'b'; s = 'sent'; t = 3 }; Expected = 'may-hold' }
        @{ Case = 'the backup says may-hold for the same send'; Theirs = @{ n = 'a'; s = 'may-hold'; t = 2 }; Expected = 'may-hold' }
        @{ Case = 'the unknown sends of the backup ended after it'; Theirs = @(); Until = 3; Expected = 'may-hold' }
    ) {
        $day = [datetime]::new(2026, 12, 25, 0, 0, 0, [DateTimeKind]::Utc)
        $make = { [pscustomobject]@{ Name = $_.n; Place = $_.p ?? 'p'; ValueId = $_.v ?? 'v1'; State = $_.s; Time = $day.AddHours($_.t) } }
        $sides = @{ Mine = @(@{ n = 'a'; s = 'sent'; t = 2 } | ForEach-Object $make); Theirs = @($Theirs | ForEach-Object $make); Made = $day.AddHours($Made ?? 3) }
        if ($Until) { $sides.UnknownUntil = $day.AddHours($Until) }
        $merged = @(InModuleScope Strongbox -Parameters @{ S = $sides } { Merge-StrongboxSentEntry @S })
        $merged[0].State | Should -BeExactly $Expected
        $merged[0].Time | Should -Be $day.AddHours(2)
        $merged | Select-Object -Skip 1 | ForEach-Object { $_.State | Should -BeExactly 'may-hold' }
    }
}

Describe 'Refusals and faults' {
    BeforeEach { Use-NewStore; Set-Value 'x'; Set-Value 'y' }

    It 'throws when neither a sent record nor a usable store is there' {
        Use-NewHome
        Assert-Refused (Get-ThrownError { Get-StrongboxSentList }) 'StrongboxStoreUnavailable'
        Test-Path -LiteralPath $env:STRONGBOX_HOME | Should -BeFalse
    }

    It 'throws when the folder of sent records cannot be listed' {
        [IO.File]::WriteAllText($script:sent, '')
        Assert-Refused (Get-ThrownError { Get-StrongboxSentList }) 'StrongboxStoreUnavailable'
        Assert-Refused (Get-ThrownError { Save-Sent 'may-hold' 'x' }) 'StrongboxWriteFailed'
    }

    It 'leaves the old record whole when the move throws' {
        Send 'x'
        Mock -ModuleName Strongbox Move-StrongboxFile { throw [IO.IOException]::new('refused') }
        $fault = Get-ThrownError { Save-Sent 'may-hold' 'y' }
        Assert-Refused $fault 'StrongboxWriteFailed'
        $fault.Exception.Message | Should -Match "target 'api' of 'owner/repo'"
        Get-States | Should -BeExactly 'x=current'
        [IO.Directory]::GetFiles($script:sent) | Should -HaveCount 1
    }

    It 'refuses a record without a valueId, and one secret with two values' {
        $old = Read-Record 'x'
        Set-Value 'x' 'made-up-2'
        Assert-Refused (Get-ThrownError { Save-Sent 'may-hold' @($old, (Read-Record 'x')) }) 'StrongboxSentRefused'
        Assert-Refused (Get-ThrownError { Save-Sent 'may-hold' ([pscustomobject]@{ Name = 'x'; ValueId = $null }) }) 'StrongboxSentRefused'
        Test-Path -LiteralPath $script:sent | Should -BeFalse
        Save-Sent 'sent' 'x', 'X'
        Get-States | Should -BeExactly 'x=current'
    }

    It 'accepts an encoded project and target of 200 characters and refuses 201, and text that is not Unicode' {
        Save-Sent 'sent' 'x' -Project 'p' -Target ('t' * 198)
        Assert-Refused (Get-ThrownError { Save-Sent 'may-hold' 'x' -Project 'p' -Target ('t' * 199) }) 'StrongboxNameRefused'
        Assert-Refused (Get-ThrownError { Save-Sent 'may-hold' 'x' -Target "a$([char]0xD800)" }) 'StrongboxNameRefused'
        @(Get-StrongboxSentList) | Should -HaveCount 1
    }

    It 'stops a caller that silences errors: <Case>' -ForEach @(
        @{ Case = 'the list'; Call = 'Get-StrongboxSentList'; Message = '*cannot be used*' }
        @{ Case = 'a save'; Call = "Save-StrongboxSent -Project p -Target t -Place '' -State sent -Records ([pscustomobject]@{ Name = 'x'; ValueId = '1' })"; Message = '*was not saved*' }
        @{ Case = 'a second send'; Call = 'foreach ($n in 1, 2) { $lock = Enter-StrongboxSendLock -Project p -Target t }'; Message = '*is being sent to*' }
    ) {
        # A runspace of its own: a try anywhere up the stack, such as Pester's, makes every throw stop the function.
        [IO.File]::WriteAllText($script:sent, '')
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript("Import-Module '$script:modulePath'; `$ErrorActionPreference = 'SilentlyContinue'; & (Get-Module Strongbox) { $Call }")
            { $shell.Invoke() } | Should -Throw $Message
        } finally { $shell.Dispose() }
    }
}

Describe 'Several processes' {
    BeforeAll {
        $script:worker = Join-Path $TestDrive 'worker.ps1'
        [IO.File]::WriteAllText($script:worker, @'
param([string] $Module, [string] $Signals, [string] $Role, [int] $Id)
$ErrorActionPreference = 'Stop'
Import-Module $Module
& (Get-Module Strongbox) {
    param($Signals, $Role, $Id)
    [IO.File]::WriteAllText("$Signals/ready-$Id", '')
    while (-not [IO.File]::Exists("$Signals/go")) { Start-Sleep -Milliseconds 10 }
    $to = @{ Project = 'owner/repo'; Target = 'api'; Place = 'host:path' }
    if ($Role -eq 'die') {
        $lock = Enter-StrongboxSendLock -Project 'owner/repo' -Target 'api'
        Save-StrongboxSent @to -Records (Get-StrongboxRecord -Name 'x') -State may-hold
        [IO.File]::WriteAllText("$Signals/recorded", '')
        Start-Sleep -Seconds 600
    }
    foreach ($n in 1..15) {
        $record = [pscustomobject]@{ Name = "s.$Id.$n"; ValueId = "$Id-$n" }
        Save-StrongboxSent @to -Records $record -State may-hold
        Save-StrongboxSent @to -Records $record -State sent
    }
} $Signals $Role $Id
'@)
        function New-SignalFolder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive "signals-$([guid]::NewGuid().ToString('N'))")).FullName }
        function Start-Worker([string] $Signals, [string] $Role, [int] $Id) {
            Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-NonInteractive', '-File', "`"$script:worker`"", '-Module', "`"$script:modulePath`"",
                '-Signals', "`"$Signals`"", '-Role', $Role, '-Id', $Id)
        }
        function Wait-Until([scriptblock] $Condition) {
            $deadline = [datetime]::UtcNow.AddMinutes(5)
            while (-not (& $Condition)) {
                if ([datetime]::UtcNow -gt $deadline) { throw "Not reached in five minutes: $Condition" }
                Start-Sleep -Milliseconds 50
            }
        }
        function Stop-Worker($Processes) {
            foreach ($process in $Processes) {
                if (-not $process.HasExited) { $process.Kill() }
                $process.WaitForExit()
            }
        }
    }

    BeforeEach { Use-NewStore; Set-Value 'x' }

    It 'refuses a second process until the sender is killed, which leaves may hold (<Case>)' -ForEach @(
        @{ Case = 'the lock vanishes with it'; KeepHandle = $false }
        @{ Case = 'the lock is abandoned'; KeepHandle = $true }
    ) {
        $signals = New-SignalFolder
        [IO.File]::WriteAllText("$signals/go", '')
        $handle = $lock = $null
        $process = Start-Worker $signals 'die' 1
        try {
            Wait-Until { [IO.File]::Exists("$signals/recorded") -or $process.HasExited }
            $process.HasExited | Should -BeFalse
            # An open handle keeps the mutex alive after its owner dies; without one it vanishes.
            if ($KeepHandle) {
                $name = InModuleScope Strongbox { Get-StrongboxSendLockName -Project 'owner/repo' -Target 'api' -StoreHome (Get-StrongboxHome) }
                $handle = [Threading.Mutex]::OpenExisting($name)
            }
            $before = [IO.File]::ReadAllText((Get-SentFile))
            Assert-Refused (Get-ThrownError { Enter-Send }) 'StrongboxSendRunning'
            [IO.File]::ReadAllText((Get-SentFile)) | Should -BeExactly $before

            Stop-Worker $process
            Get-States | Should -BeExactly 'x=may hold'
            $lock = Enter-Send
            Send 'x'
            Get-States | Should -BeExactly 'x=current'
        } finally {
            Stop-Worker $process
            if ($lock) { Exit-Send $lock }
            if ($handle) { $handle.Dispose() }
        }
    }

    It 'loses no entry when four processes record to one target at once' {
        $signals = New-SignalFolder
        $processes = [Collections.Generic.List[object]]::new()
        try {
            foreach ($id in 1..4) { $processes.Add((Start-Worker $signals 'send' $id)) }
            Wait-Until { [IO.Directory]::GetFiles($signals, 'ready-*').Count -eq 4 -or ($processes | Where-Object HasExited) }
            $processes.HasExited | Should -Not -Contain $true
            [IO.File]::WriteAllText("$signals/go", '')
            Wait-Until { -not ($processes | Where-Object { -not $_.HasExited }) }
            $processes.ExitCode | Should -Be @(0, 0, 0, 0)
        } finally { Stop-Worker $processes }

        $secrets = ([IO.File]::ReadAllText((Get-SentFile)) | ConvertFrom-Json).secrets
        $secrets | Should -HaveCount 60
        $secrets.state | Select-Object -Unique | Should -BeExactly 'sent'
        $expected = foreach ($id in 1..4) { foreach ($n in 1..15) { "s.$id.$n=$id-$n" } }
        @($secrets | ForEach-Object { "$($_.name)=$($_.valueId)" } | Sort-Object) | Should -Be @($expected | Sort-Object)
    }
}
