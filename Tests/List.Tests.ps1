#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $script:modulePath -Force

    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedClaude = $env:CLAUDECODE
    $script:savedPath = $env:PATH

    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function Use-NewStore {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:CLAUDECODE = $null
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
        $script:log = Join-Path $env:STRONGBOX_HOME 'reads.log'
        $script:held = $null
        InModuleScope Strongbox { Initialize-StrongboxStore }
        Push-Location (New-Folder)
    }
    function Clear-Test {
        if ($script:held) { $script:held.Dispose() }
        $env:PATH = $script:savedPath
        Pop-Location
    }
    function Save { $p = $args[0]; InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxRecord @P } }
    function Get-RecordFile([string] $Name) {
        InModuleScope Strongbox -Parameters @{ N = $Name } { Get-StrongboxRecordPath -Name $N -StoreHome (Get-StrongboxHome) }
    }
    function Set-Damage([string] $Name) { [IO.File]::WriteAllText((Get-RecordFile $Name), '{"format":1,"na') }
    function Lock-File([string] $Path) { $script:held = [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') }
    function Set-SealedValue([string] $Name, [string] $Sealed) {
        $path = Get-RecordFile $Name
        $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json -DateKind String
        $record.value = $Sealed
        [IO.File]::WriteAllText($path, ($record | ConvertTo-Json))
    }
    # Bytes that Windows did not protect are refused as those of another account are.
    function Set-Foreign([string] $Name) { Set-SealedValue $Name ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('made-up'))) }
    function Protect-Bytes([byte[]] $Bytes) {
        [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($Bytes, $null, 'CurrentUser'))
    }
    function Send([string] $Name, [string] $Target, [string] $State = 'sent', [string] $Place = 'host:path') {
        InModuleScope Strongbox -Parameters @{ N = $Name; T = $Target; S = $State; P = $Place } {
            Save-StrongboxSent -Project 'owner/repo' -Target $T -Place $P -Records @(Get-StrongboxRecord -Name $N) -State $S
        }
    }
    function Get-SentFile([string] $Target) { Join-Path $env:STRONGBOX_HOME 'sent' "t_owner%2Frepo=$Target.json" }
    function Enter-Repo([string] $ProjectFile) {
        $repo = New-Folder
        git init --quiet $repo
        git -C $repo remote add origin 'https://example.invalid/owner/repo.git'
        if ($ProjectFile) { [IO.File]::WriteAllText((Join-Path $repo 'strongbox.json'), $ProjectFile) }
        Set-Location -LiteralPath $repo
    }
    function Get-List([string] $Name) { Get-StrongboxSecretList | Where-Object Name -EQ $Name }
    function Invoke-Captured([scriptblock] $Action) {
        # What the action returned, the error it threw, and the lines it wrote to stderr.
        $saved = [Console]::Error
        $writer = [IO.StringWriter]::new()
        [Console]::SetError($writer)
        $output = $thrown = $null
        try { $output = & $Action *>&1 } catch { $thrown = $_ } finally { [Console]::SetError($saved) }
        [pscustomobject]@{ Output = $output; Thrown = $thrown; Lines = @($writer.ToString() -split '\r?\n' | Where-Object { $_ }) }
    }
    function Invoke-Check { Invoke-Captured { Test-Strongbox } }
    function Assert-Problems($Check, [string[]] $Patterns) {
        $Check.Output | Should -BeNullOrEmpty
        $Check.Thrown | Should -Not -BeNullOrEmpty
        $Check.Thrown.FullyQualifiedErrorId | Should -Match '^StrongboxCheckFailed(,|$)'
        $Check.Thrown.Exception.Message | Should -Match "\b$($Patterns.Count) problems?\b"
        $Check.Lines | Should -HaveCount $Patterns.Count
        foreach ($pattern in $Patterns) { @($Check.Lines -match $pattern) | Should -HaveCount 1 -Because "one line should match $pattern" }
        "$($Check.Lines) $($Check.Thrown)" | Should -Not -Match 'made-up'
    }
    function Assert-Passed($Check, [int] $Count) {
        $Check.Thrown | Should -BeNullOrEmpty
        $Check.Output | Should -Match "\b$Count secrets?\b"
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $script:savedHome
    $env:CLAUDECODE = $script:savedClaude
    $env:PATH = $script:savedPath
}

Describe 'Get-StrongboxSecretList' {
    BeforeEach { Use-NewStore }
    AfterEach { Clear-Test }

    It 'is empty for an empty store, and an error of its own for an absent one' {
        @(Get-StrongboxSecretList) | Should -HaveCount 0
        [IO.Directory]::Delete($script:store)
        $thrown = try { Get-StrongboxSecretList } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -Match '^StrongboxStoreUnavailable(,|$)'
    }

    It 'gives the notes and times of a secret, and never its value' {
        $made = [datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Utc)
        Save @{ Name = 'tools.X::owner/repo'; Value = 'made-up'; Purpose = 'why'; Owner = 'me'; Created = $made; Changed = $made.AddDays(1) }
        $row = Get-StrongboxSecretList
        $row.PSObject.Properties.Name | Should -Be @('Name', 'Project', 'Purpose', 'Owner', 'Created', 'Changed', 'Targets', 'Damaged', 'Blocked')
        $row.Name | Should -BeExactly 'tools.X::owner/repo'
        $row.Project | Should -BeExactly 'owner/repo'
        $row.Purpose | Should -BeExactly 'why'
        $row.Owner | Should -BeExactly 'me'
        $row.Created | Should -Be $made
        $row.Changed | Should -Be $made.AddDays(1)
        , $row.Targets | Should -BeOfType [array]
        $row.Targets | Should -HaveCount 0
        $row.Damaged | Should -BeExactly $false
        $row.Blocked | Should -BeExactly $false

        $sealed = ([IO.File]::ReadAllText((Get-RecordFile 'tools.X::owner/repo')) | ConvertFrom-Json).value
        $json = $row | ConvertTo-Json -Depth 9
        $json | Should -Not -Match 'made-up'
        $json.Contains($sealed) | Should -BeFalse
        [IO.File]::Exists($script:log) | Should -BeFalse
    }

    It 'shows what each write path stored, with no further step' {
        Enter-Repo
        Set-StrongboxSecret -Name 'global' -Value 'made-up' 6>$null
        Set-StrongboxSecret -Name 'scoped' -Value 'made-up' -Scope Project 6>$null
        Set-StrongboxSecret -Name 'named::other/repo' -Value 'made-up' 6>$null
        New-StrongboxPassword -Name 'generated' *>$null
        Save @{ Name = 'moved'; Value = 'made-up'; StoreHome = $env:STRONGBOX_HOME }
        (Get-StrongboxSecretList).Name | Sort-Object | Should -Be 'generated', 'global', 'moved', 'named::other/repo', 'scoped::owner/repo'

        Set-StrongboxNote -Name 'global' -Purpose 'new' 6>$null
        (Get-List 'global').Purpose | Should -BeExactly 'new'
        Remove-StrongboxSecret -Name 'global' 6>$null
        Get-List 'global' | Should -BeNullOrEmpty
    }

    It 'names the targets that hold a copy of each secret' {
        Save @{ Name = 'Both'; Value = 'made-up' }
        Save @{ Name = 'one'; Value = 'made-up' }
        Save @{ Name = 'none'; Value = 'made-up' }
        Send 'Both' 'api'
        Send 'Both' 'pi' 'may-hold' 'other:path'
        Send 'one' 'api'
        # The same secret in another case.
        Save @{ Name = 'both'; Value = 'made-up-2' }

        $targets = (Get-List 'both').Targets
        $targets | ForEach-Object { "$($_.Project) $($_.Target) $($_.Place) $($_.State)" } |
            Should -Be 'owner/repo api host:path out of date', 'owner/repo pi other:path out of date'
        (Get-List 'one').Targets.State | Should -BeExactly 'current'
        (Get-List 'none').Targets | Should -HaveCount 0
    }

    It 'shows a target whose own record is <Case> beside every secret, as unknown' -ForEach @(
        @{ Case = 'damaged'; Break = { [IO.File]::WriteAllText((Get-SentFile 'api'), '{') } }
        @{ Case = 'blocked'; Break = { Lock-File (Get-SentFile 'api') } }
    ) {
        Save @{ Name = 'x'; Value = 'made-up' }
        Save @{ Name = 'y'; Value = 'made-up' }
        Send 'x' 'api'
        Send 'x' 'pi'
        . $Break
        (Get-List 'x').Targets | ForEach-Object { "$($_.Target) $($_.State)" } | Should -Be 'api unknown', 'pi current'
        (Get-List 'y').Targets | ForEach-Object { "$($_.Target) $($_.State)" } | Should -Be 'api unknown'
        (Get-List 'y').Targets.$Case | Should -BeTrue
    }

    It 'keeps the targets of a global secret and a project''s one of the same name apart' {
        Save @{ Name = 'KEY'; Value = 'made-up' }
        Save @{ Name = 'KEY::owner/repo'; Value = 'made-up' }
        Send 'KEY' 'api'
        Send 'KEY::owner/repo' 'pi'
        Get-StrongboxSecretList | ForEach-Object { "$($_.Name) [$($_.Project)] $($_.Targets.Target -join ',')" } | Sort-Object |
            Should -Be 'KEY [] api', 'KEY::owner/repo [owner/repo] pi'
    }

    Context 'when no secret is left to show an unknown target beside' {
        BeforeEach { Save @{ Name = 'x'; Value = 'made-up' }; Send 'x' 'api'; Send 'x' 'pi' }

        It 'returns nothing, and names on stderr the file that is <Case>' -ForEach @(
            @{ Case = 'damaged'; Break = { [IO.File]::WriteAllText((Get-SentFile 'api'), '{') }; Says = 'is damaged' }
            @{ Case = 'blocked'; Break = { Lock-File (Get-SentFile 'api') }; Says = 'cannot be opened' }
        ) {
            Remove-StrongboxSecret -Name 'x' 6>$null
            . $Break
            $list = Invoke-Captured { Get-StrongboxSecretList }
            $list.Thrown | Should -BeNullOrEmpty
            $list.Output | Should -BeNullOrEmpty
            $list.Lines | Should -HaveCount 1
            $list.Lines[0] | Should -Match "'api' of 'owner/repo'.*$([regex]::Escape((Get-SentFile 'api')))' $Says.*'strongbox sent'"
        }

        It 'returns nothing, and names on stderr the real path of a file made by hand: <File>' -ForEach @(
            @{ File = 't_owner%2Frepo=api - Copy.json' }, @{ File = 't_x.json' }
        ) {
            $path = Join-Path $env:STRONGBOX_HOME 'sent' $File
            [IO.File]::Copy((Get-SentFile 'api'), $path)
            Remove-StrongboxSecret -Name 'x' 6>$null
            $list = Invoke-Captured { Get-StrongboxSecretList }
            $list.Thrown | Should -BeNullOrEmpty
            $list.Output | Should -BeNullOrEmpty
            $list.Lines | Should -HaveCount 1
            $list.Lines[0] | Should -Match ([regex]::Escape("'$path' is damaged"))
        }

        It 'returns nothing, and names on stderr a target that is unknown for another reason' {
            Remove-StrongboxSecret -Name 'x' 6>$null
            Mock -ModuleName Strongbox Get-StrongboxSentList { [pscustomobject]@{ Project = 'owner/repo'; Target = 'pi'; Name = $null; State = 'unknown'; Damaged = $false; Blocked = $false } }
            $list = Invoke-Captured { Get-StrongboxSecretList }
            $list.Output | Should -BeNullOrEmpty
            $list.Lines | Should -HaveCount 1
            $list.Lines[0] | Should -Match "'pi' of 'owner/repo'.*unknown.*'strongbox sent'"
        }

        It 'writes nothing when every target file can be read, or when a secret shows the unknown target' {
            [IO.File]::WriteAllText((Get-SentFile 'api'), '{')
            (Invoke-Captured { Get-StrongboxSecretList }).Lines | Should -HaveCount 0
            Remove-StrongboxSecret -Name 'x' 6>$null
            [IO.File]::Delete((Get-SentFile 'api'))
            $list = Invoke-Captured { Get-StrongboxSecretList }
            $list.Output | Should -BeNullOrEmpty
            $list.Lines | Should -HaveCount 0
        }
    }

    It 'marks a damaged record and a blocked one, and still lists the others' {
        foreach ($name in 'a', 'b', 'c') { Save @{ Name = $name; Value = 'made-up' } }
        Set-Damage 'a'
        Lock-File (Get-RecordFile 'b')
        Get-StrongboxSecretList | ForEach-Object { "$($_.Name) $($_.Damaged) $($_.Blocked)" } |
            Should -Be 'a True False', 'b False True', 'c False False'
    }
}

Describe 'Test-Strongbox' {
    BeforeEach { Use-NewStore }
    AfterEach { Clear-Test }

    It 'passes with a count, writes nothing to stderr and logs one check without a name' {
        Save @{ Name = 'x'; Value = 'made-up' }
        Save @{ Name = 'y::owner/repo'; Value = "made-up`nwith two lines" }
        Save @{ Name = 'z'; Value = ' ' }
        $check = Invoke-Check
        Assert-Passed $check 3
        $check.Lines | Should -HaveCount 0
        "$($check.Output)" | Should -Not -Match 'made-up'
        $entries = @([IO.File]::ReadAllLines($script:log) | ConvertFrom-Json)
        $entries | Should -HaveCount 1
        $entries[0].use | Should -BeExactly 'check'
        $entries[0].name | Should -BeNullOrEmpty
    }

    It 'passes an empty store, and throws for an absent one' {
        Assert-Passed (Invoke-Check) 0
        [IO.Directory]::Delete($script:store)
        $check = Invoke-Check
        $check.Output | Should -BeNullOrEmpty
        $check.Thrown.FullyQualifiedErrorId | Should -Match '^StrongboxStoreUnavailable(,|$)'
    }

    It 'reports a record that <Case>, and says to restore it' -ForEach @(
        @{ Case = 'does not parse'; Break = { Set-Damage 'bad' }; Says = "'bad' is damaged.*backup" }
        @{ Case = 'is empty'; Break = { [IO.File]::WriteAllText((Get-RecordFile 'bad'), '') }; Says = "'bad' is damaged.*backup" }
        @{ Case = 'Windows cannot open'; Break = { Set-Foreign 'bad' }; Says = "cannot open the value of secret 'bad'.*backup" }
        @{ Case = 'holds bytes that are no text'; Break = { Set-SealedValue 'bad' (Protect-Bytes 0xff, 0xfe) }; Says = "'bad' is damaged.*backup" }
        @{ Case = 'holds an empty value'; Break = { Set-SealedValue 'bad' (Protect-Bytes @()) }; Says = "'bad'.*empty.*backup" }
    ) {
        foreach ($name in 'a', 'bad', 'c') { Save @{ Name = $name; Value = 'made-up' } }
        . $Break
        Assert-Problems (Invoke-Check) $Says
    }

    It 'reports a blocked record as in use, not as damaged' {
        foreach ($name in 'a', 'b', 'c') { Save @{ Name = $name; Value = 'made-up' } }
        Lock-File (Get-RecordFile 'b')
        $check = Invoke-Check
        Assert-Problems $check "'b'.*another program is using it"
        "$($check.Lines)" | Should -Not -Match 'damaged|backup'
    }

    It 'reports every bad record, wherever it stands among the others' {
        foreach ($name in 'a', 'b', 'c', 'd', 'e', 'f') { Save @{ Name = $name; Value = 'made-up' } }
        Set-Foreign 'a'
        Set-Damage 'c'
        Lock-File (Get-RecordFile 'd')
        Set-Foreign 'f'
        Assert-Problems (Invoke-Check) "'a'", "'c' is damaged", "'d'.*another program", "'f'"
    }

    It 'throws, and shows no problem line, when stderr is a null writer' {
        Save @{ Name = 'bad'; Value = 'made-up' }
        Set-Damage 'bad'
        $saved = [Console]::Error
        $shown = [Collections.Generic.List[object]]::new()
        $thrown = $null
        [Console]::SetError([IO.TextWriter]::Null)
        try { Test-Strongbox *>&1 | ForEach-Object { $shown.Add($_) } } catch { $thrown = $_ } finally { [Console]::SetError($saved) }
        $shown | Should -HaveCount 0
        $thrown.FullyQualifiedErrorId | Should -Match '^StrongboxCheckFailed(,|$)'
        $thrown.Exception.Message | Should -Not -Match "'bad'|\n"
        $thrown.Exception.Message | Should -BeLike "*Run 'strongbox check' to see*"
    }

    It 'never calls a broken store healthy when the caller silences errors' {
        Save @{ Name = 'bad'; Value = 'made-up' }
        Set-Damage 'bad'
        # In a process of its own: a try around the call, such as Pester's, makes the throw end the function either way.
        $errors = Join-Path $TestDrive 'silenced.txt'
        $script = "Import-Module '$($script:modulePath.Replace("'", "''"))'; Test-Strongbox -ErrorAction SilentlyContinue; 'went on'"
        $output = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -Command $script 2>$errors
        $output | Should -BeNullOrEmpty
        $LASTEXITCODE | Should -Be 1
        [IO.File]::ReadAllText($errors) | Should -Match "'bad' is damaged"
    }

    Context 'when the check cannot be logged' {
        BeforeEach {
            foreach ($name in 'a', 'b', 'c') { Save @{ Name = $name; Value = 'made-up' } }
            Set-Damage 'c'
            Lock-File $script:log
        }

        It 'reports inside Claude Code that values were not checked, without calling a secret broken' {
            $env:CLAUDECODE = '1'
            Assert-Problems (Invoke-Check) "'c' is damaged", '2 secrets were not checked.*reads\.log'
        }

        It 'checks the values elsewhere' {
            Set-Foreign 'b'
            $check = Invoke-Check
            $check.Thrown.Exception.Message | Should -Match '\b2 problems\b'
            $check.Lines -match "'b'|'c'" | Should -HaveCount 2
        }
    }

    Context 'in a repo' {
        It 'reports each required secret that is absent, and no optional one' {
            Save @{ Name = 'here'; Value = 'made-up' }
            Enter-Repo '{"secrets":[{"name":"HERE"},{"name":"GONE"},{"name":"declared-only"},{"name":"elsewhere::other/repo","env":"E"},{"name":"MAYBE","optional":true}]}'
            Assert-Problems (Invoke-Check) "'GONE'", "'declared-only'", "'elsewhere::other/repo'"
        }

        It 'finds a required secret as the project''s, the global or another project''s one' {
            Save @{ Name = 'SCOPED::owner/repo'; Value = 'made-up' }
            Save @{ Name = 'GLOBAL'; Value = 'made-up' }
            Save @{ Name = 'other::Other/Repo'; Value = 'made-up' }
            Enter-Repo '{"secrets":[{"name":"SCOPED"},{"name":"GLOBAL"},{"name":"other::other/repo"}]}'
            $check = Invoke-Check
            Assert-Passed $check 3
            $check.Lines | Should -HaveCount 0
        }

        It 'counts a global secret and the project''s one of the same name as two' {
            Save @{ Name = 'KEY'; Value = 'made-up' }
            Save @{ Name = 'KEY::owner/repo'; Value = 'made-up' }
            Enter-Repo '{"secrets":[{"name":"KEY"}]}'
            $check = Invoke-Check
            Assert-Passed $check 2
            $check.Lines | Should -HaveCount 0
        }

        It 'does not take another project''s secret for this one''s' {
            Save @{ Name = 'KEY::other/repo'; Value = 'made-up' }
            Enter-Repo '{"secrets":[{"name":"KEY"}]}'
            Assert-Problems (Invoke-Check) "'KEY'"
        }

        It 'reports a required secret whose record is damaged once, as damaged' {
            Save @{ Name = 'KEY::owner/repo'; Value = 'made-up' }
            Set-Damage 'KEY::owner/repo'
            Enter-Repo '{"secrets":[{"name":"KEY"}]}'
            Assert-Problems (Invoke-Check) "'key::owner/repo' is damaged"
        }

        It 'reports a bad project file beside a bad record' {
            Save @{ Name = 'bad'; Value = 'made-up' }
            Set-Damage 'bad'
            Enter-Repo '{"secrets":'
            Assert-Problems (Invoke-Check) "'bad' is damaged", 'strongbox\.json is not valid JSON'
        }

        It 'reports that the required secrets cannot be told when git cannot name the project' {
            Save @{ Name = 'KEY'; Value = 'made-up' }
            Enter-Repo '{"secrets":[{"name":"KEY"}]}'
            $env:PATH = $script:store
            Assert-Problems (Invoke-Check) 'project of the current folder is unknown'
        }

        It 'passes in a repo without a project file, even when git cannot name the project' {
            Save @{ Name = 'KEY'; Value = 'made-up' }
            Enter-Repo
            $env:PATH = $script:store
            Assert-Passed (Invoke-Check) 1
        }
    }

    Context 'when what a target holds is unknown' {
        BeforeEach { Save @{ Name = 'x'; Value = 'made-up' }; Send 'x' 'api'; Send 'x' 'pi' }

        It 'passes with a note for a target whose own record is <Case>' -ForEach @(
            @{ Case = 'damaged'; Break = { [IO.File]::WriteAllText((Get-SentFile 'api'), '{') } }
            @{ Case = 'blocked'; Break = { Lock-File (Get-SentFile 'api') } }
        ) {
            . $Break
            $check = Invoke-Check
            Assert-Passed $check 1
            $check.Lines | Should -HaveCount 1
            $check.Lines[0] | Should -Match "note.*'api' of 'owner/repo'.*unknown"
        }

        It 'passes with a note for a row without a name of any other kind' {
            Mock -ModuleName Strongbox Get-StrongboxSentList { [pscustomobject]@{ Project = 'owner/repo'; Target = 'pi'; Name = $null; State = 'some new state' } }
            $check = Invoke-Check
            Assert-Passed $check 1
            $check.Lines | Should -HaveCount 1
            $check.Lines[0] | Should -Match "note.*'pi' of 'owner/repo'"
        }

        It 'passes with a note when the targets cannot be listed' {
            Mock -ModuleName Strongbox Get-StrongboxSentList { throw 'some reason' }
            $check = Invoke-Check
            Assert-Passed $check 1
            $check.Lines | Should -HaveCount 1
            $check.Lines[0] | Should -Match 'note.*some reason'
        }
    }
}

Describe 'What both say' {
    It 'mentions no age, expiry or rotation' {
        Use-NewStore
        try {
            $long = [datetime]::UtcNow.AddYears(-9)
            Save @{ Name = 'x'; Value = 'made-up'; Created = $long; Changed = $long }
            $check = Invoke-Check
            Assert-Passed $check 1
            $row = Get-StrongboxSecretList
            $said = @("$($check.Output)") + $check.Lines + $row.PSObject.Properties.Name
            Save @{ Name = 'y'; Value = 'made-up' }
            Set-Damage 'y'
            $check = Invoke-Check
            $said += $check.Lines + $check.Thrown.Exception.Message
            $said | Should -Not -Match '\bage\b|\bold\b|stale|expir|rotat|\bdays?\b'
        } finally { Clear-Test }
    }
}
