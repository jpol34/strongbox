#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $script:modulePath -Force

    $script:savedHome = $env:STRONGBOX_HOME

    function Use-NewHome {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
    }
    function Initialize-Store { $p = $args[0] ?? @{}; InModuleScope Strongbox -Parameters @{ P = $p } { Initialize-StrongboxStore @P } }
    function Use-NewStore { Use-NewHome; Initialize-Store }
    function Save { $p = $args[0]; InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxRecord @P } }
    function Read-Record { $p = $args[0] ?? @{}; InModuleScope Strongbox -Parameters @{ P = $p } { Get-StrongboxRecord @P } }
    function Remove { $n = $args[0]; InModuleScope Strongbox -Parameters @{ N = $n } { Remove-StrongboxRecord -Name $N } }
    function Open-Value($Record) {
        [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect(
                [Convert]::FromBase64String($Record.Value), $null, 'CurrentUser'))
    }
    function Get-ThrownError([scriptblock] $Action) {
        try { & $Action | Out-Null } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Get-ErrorText {
        # Everything $Error holds, inner exceptions included. Bytes and characters come out in hexadecimal, each in brackets.
        foreach ($entry in $global:Error) {
            $entry | Format-List * -Force | Out-String -Width 4000
            if ($entry -is [Management.Automation.ErrorRecord]) { "$($entry.TargetObject) $($entry.InvocationInfo.BoundParameters.Values)" }
            for ($fault = $entry.Exception ?? $entry; $fault -is [Exception]; $fault = $fault.InnerException) {
                $fault.ToString()
                foreach ($property in $fault.PSObject.Properties) {
                    if ($property.Value -is [byte[]]) { -join ($property.Value | ForEach-Object { '[{0:X2}]' -f $_ }) }
                    elseif ($property.Value -is [char]) { '[{0:X4}]' -f [int]$property.Value }
                }
            }
        }
    }
    function Assert-Unusable($ErrorRecord, [string] $Id) {
        $ErrorRecord.FullyQualifiedErrorId | Should -Match "^$Id(,|$)"
        $ErrorRecord.Exception.Message | Should -Not -Match 'not found|missing|unreadable'
    }
    function Break-Record([string] $FileName, [string] $Text = '{"format":1,"na') {
        [IO.File]::WriteAllText((Join-Path $script:store $FileName), $Text)
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $script:savedHome
}

Describe 'The home folder' {
    AfterEach { Use-NewHome }

    It 'is STRONGBOX_HOME when set' {
        $env:STRONGBOX_HOME = Join-Path $TestDrive 'elsewhere'
        InModuleScope Strongbox { Get-StrongboxHome } | Should -Be (Join-Path $TestDrive 'elsewhere')
    }

    It 'is Strongbox under LOCALAPPDATA otherwise' {
        $saved = $env:LOCALAPPDATA
        try {
            $env:STRONGBOX_HOME = $null
            $env:LOCALAPPDATA = Join-Path $TestDrive 'local'
            InModuleScope Strongbox { Get-StrongboxHome } | Should -Be (Join-Path $TestDrive 'local' 'Strongbox')
        } finally { $env:LOCALAPPDATA = $saved }
    }

    It 'refuses a relative STRONGBOX_HOME, which would name another store in each folder' {
        $env:STRONGBOX_HOME = 'some\folder'
        Assert-Unusable (Get-ThrownError { InModuleScope Strongbox { Get-StrongboxHome } }) 'StrongboxStoreUnavailable'
    }
}

Describe 'Creating the store folder' {
    BeforeEach { Use-NewHome }

    It 'makes an empty store that can be used' {
        Initialize-Store | Should -BeNullOrEmpty
        Read-Record @{ Name = 'x' } | Should -BeNullOrEmpty
        @(Read-Record) | Should -HaveCount 0
        Save @{ Name = 'x'; Value = 'made-up' }
        Open-Value (Read-Record @{ Name = 'x' }) | Should -BeExactly 'made-up'
    }

    It 'leaves a store that is there as it is' {
        Initialize-Store
        Save @{ Name = 'x'; Value = 'made-up' }
        Initialize-Store
        Open-Value (Read-Record @{ Name = 'x' }) | Should -BeExactly 'made-up'
    }

    It 'makes the store of the home it is given' {
        $target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Initialize-Store @{ StoreHome = $target }
        Test-Path -LiteralPath (Join-Path $target 'store') -PathType Container | Should -BeTrue
        Test-Path -LiteralPath $env:STRONGBOX_HOME | Should -BeFalse
    }

    It 'reports a folder that cannot be made as unusable' {
        $null = New-Item -ItemType Directory -Path $env:STRONGBOX_HOME
        [IO.File]::WriteAllText($script:store, '')
        Assert-Unusable (Get-ThrownError { Initialize-Store }) 'StrongboxStoreUnavailable'
    }
}

Describe 'Saving and reading a record' {
    BeforeEach { Use-NewStore }

    It 'stores the documented fields and returns them' {
        Save @{ Name = 'tools.Example'; Value = 'made-up-1'; Purpose = 'Testing'; Owner = 'tools' }

        $json = [Text.Json.JsonDocument]::Parse([IO.File]::ReadAllText((Join-Path $script:store 's_tools.example.json')), [Text.Json.JsonDocumentOptions]::new())
        $json.RootElement.EnumerateObject().Name | Should -Be @(
            'format', 'name', 'project', 'purpose', 'owner', 'created', 'changed', 'valueId', 'value')
        $json.RootElement.GetProperty('format').GetInt32() | Should -Be 1

        $record = Read-Record @{ Name = 'tools.Example' }
        $record.Name | Should -BeExactly 'tools.Example'
        $record.Project | Should -BeNullOrEmpty
        $record.Purpose | Should -Be 'Testing'
        $record.Owner | Should -Be 'tools'
        $record.Damaged | Should -BeFalse
        $record.Blocked | Should -BeExactly $false
        $record.Created | Should -Be $record.Changed
        $record.Created.Kind | Should -Be 'Utc'
        $record.ValueId | Should -Not -BeNullOrEmpty
        Open-Value $record | Should -BeExactly 'made-up-1'
    }

    It 'keeps every character of a value' {
        $value = " line one`r`nline two`n`ttab `"quotes`" 'single' \ %20 $([char]0x20AC) $([char]::ConvertFromUtf32(0x1F511)) "
        Save @{ Name = 'x'; Value = $value }
        Open-Value (Read-Record @{ Name = 'x' }) | Should -BeExactly $value
    }

    It 'returns null for a secret the store does not hold' {
        Save @{ Name = 'x'; Value = 'made-up' }
        Read-Record @{ Name = 'y' } | Should -BeNullOrEmpty
    }

    It 'throws for an absent store folder, and creates nothing' {
        Use-NewHome
        $actions = @(
            { Read-Record @{ Name = 'x' } }
            { Read-Record }
            { Remove 'x' }
            { Save @{ Name = 'x'; Purpose = 'P' } }
            { Save @{ Name = 'x'; Value = 'made-up' } }
            { Save @{ Name = 'x'; Value = 'made-up'; IfAbsent = $true } }
            { Save @{ Name = 'x'; Value = 'made-up'; Force = $true } }
        )
        foreach ($action in $actions) {
            Assert-Unusable (Get-ThrownError $action) 'StrongboxStoreUnavailable'
            Test-Path -LiteralPath $env:STRONGBOX_HOME | Should -BeFalse
        }
    }

    It 'never turns a lost store into an empty one' {
        Save @{ Name = 'x'; Value = 'made-up' }
        [IO.Directory]::Move($script:store, "$($script:store)-lost")
        Assert-Unusable (Get-ThrownError { Save @{ Name = 'y'; Value = 'made-up' } }) 'StrongboxStoreUnavailable'
        Assert-Unusable (Get-ThrownError { Save @{ Name = 'y'; Purpose = 'P' } }) 'StrongboxStoreUnavailable'
        Assert-Unusable (Get-ThrownError { Read-Record @{ Name = 'x' } }) 'StrongboxStoreUnavailable'
        Test-Path -LiteralPath $script:store | Should -BeFalse
    }

    It 'stops a caller that silences errors: <Case>' -ForEach @(
        @{ Case = 'an absent store'; Call = "Get-StrongboxRecord -Name 'x'"; Message = '*does not exist*' }
        @{ Case = 'a relative home'; Call = '$env:STRONGBOX_HOME = ''some\folder''; Get-StrongboxHome'; Message = '*must be a full path*' }
    ) {
        # A runspace of its own: a try anywhere up the stack, such as Pester's, makes every throw stop the function.
        Use-NewHome
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript("Import-Module '$script:modulePath'; `$ErrorActionPreference = 'SilentlyContinue'; & (Get-Module Strongbox) { $Call }")
            { $shell.Invoke() } | Should -Throw $Message
        } finally { $shell.Dispose() }
    }

    It 'keeps purpose and owner when a value is set, and renews changed and valueId' {
        Save @{ Name = 'x'; Value = 'made-up-1'; Purpose = 'P'; Owner = 'O' }
        $before = Read-Record @{ Name = 'x' }
        Start-Sleep -Milliseconds 20
        Save @{ Name = 'x'; Value = 'made-up-2' }
        $after = Read-Record @{ Name = 'x' }

        $after.Purpose | Should -Be 'P'
        $after.Owner | Should -Be 'O'
        $after.Created | Should -Be $before.Created
        $after.Changed | Should -BeGreaterThan $before.Changed
        $after.ValueId | Should -Not -Be $before.ValueId
        Open-Value $after | Should -BeExactly 'made-up-2'
    }

    It 'keeps the value, valueId, changed and the other note when one note is set' {
        Save @{ Name = 'x'; Value = 'made-up-1'; Purpose = 'P'; Owner = 'O' }
        $before = Read-Record @{ Name = 'x' }
        Save @{ Name = 'x'; Purpose = 'New' }
        $after = Read-Record @{ Name = 'x' }

        $after.Purpose | Should -Be 'New'
        foreach ($field in 'Owner', 'Created', 'Changed', 'ValueId', 'Value') { $after.$field | Should -Be $before.$field }
    }

    It 'clears a note given as empty' {
        Save @{ Name = 'x'; Value = 'made-up'; Purpose = 'P'; Owner = 'O' }
        Save @{ Name = 'x'; Purpose = '' }
        (Read-Record @{ Name = 'x' }).Purpose | Should -Be $null
        (Read-Record @{ Name = 'x' }).Owner | Should -Be 'O'
    }

    It 'takes created, changed and valueId from an import, to the last digit' {
        $created = [datetime]::new(2025, 1, 2, 3, 4, 5, [DateTimeKind]::Utc).AddTicks(1234567)
        $changed = $created.AddDays(3)
        $target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Use-NewHome
        Initialize-Store @{ StoreHome = $target }
        Save @{ Name = 'x'; Value = 'made-up'; Created = $created; Changed = $changed; ValueId = 'id-1'; StoreHome = $target }

        $record = Read-Record @{ Name = 'x'; StoreHome = $target }
        $record.Created | Should -Be $created
        $record.Changed | Should -Be $changed
        $record.ValueId | Should -Be 'id-1'
        Test-Path -LiteralPath $env:STRONGBOX_HOME | Should -BeFalse
    }

    It 'refuses a note for a secret that does not exist, as not found' {
        $thrown = Get-ThrownError { Save @{ Name = 'tools.Absent'; Purpose = 'P' } }
        $thrown.FullyQualifiedErrorId | Should -Match '^GetSecretNotFound(,|$)'
        $thrown.Exception.Message | Should -Match 'tools\.Absent.*not found'
    }

    It 'fails with -IfAbsent when the secret exists, and leaves it alone' {
        Save @{ Name = 'x'; Value = 'made-up-1'; IfAbsent = $true }
        Assert-Unusable (Get-ThrownError { Save @{ Name = 'X'; Value = 'made-up-2'; IfAbsent = $true } }) 'StrongboxSecretExists'
        Open-Value (Read-Record @{ Name = 'x' }) | Should -BeExactly 'made-up-1'
    }

    It 'refuses an empty value, and text that UTF-8 cannot hold, without showing it' {
        Assert-Unusable (Get-ThrownError { Save @{ Name = 'x'; Value = '' } }) 'StrongboxValueRefused'
        $thrown = Get-ThrownError { Save @{ Name = 'x'; Value = "made-up$([char]0xD800)" } }
        Assert-Unusable $thrown 'StrongboxValueRefused'
        ($thrown | Format-List * -Force | Out-String) | Should -Not -Match 'made-up|D800'
        Get-ChildItem -LiteralPath $script:store -Force | Should -BeNullOrEmpty
    }

    It 'leaves no part of a refused value in $Error' {
        foreach ($broken in [char]0xD83D, [char]0xDD11) {
            foreach ($value in "made-up$broken", "${broken}made-up") {
                $global:Error.Clear()
                $thrown = Get-ThrownError { Save @{ Name = 'x'; Value = $value } }
                $text = Get-ErrorText | Out-String
                Assert-Unusable $thrown 'StrongboxValueRefused'
                $text | Should -Match 'StrongboxValueRefused'
                # 6D 61 64 65 is 'made'.
                $text | Should -Not -Match 'made-up|(\\u|\[)(D83D|DD11)|6D\W*61\W*64\W*65'
            }
        }
    }

    It 'removes a record, and reports a second removal as not found' {
        Save @{ Name = 'x'; Value = 'made-up' }
        Remove 'X'
        Read-Record @{ Name = 'x' } | Should -BeNullOrEmpty
        (Get-ThrownError { Remove 'x' }).FullyQualifiedErrorId | Should -Match '^GetSecretNotFound(,|$)'
    }

    It 'writes nothing outside its home folder' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $saved = @{}
        foreach ($name in 'LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'TEMP', 'TMP') {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, (New-Item -ItemType Directory -Path (Join-Path $root "outside/$name")).FullName)
        }
        $env:STRONGBOX_HOME = Join-Path $root 'home'
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
        Push-Location (Join-Path $root 'outside')
        try {
            Initialize-Store
            Save @{ Name = 'x'; Value = 'made-up-1'; Purpose = 'P' }
            Break-Record 's_y.json'
            Save @{ Name = 'x'; Owner = 'O' }
            Save @{ Name = 'y'; Value = 'made-up-2'; Force = $true }
            Read-Record | Should -HaveCount 2
            Remove 'x'
        } finally {
            Pop-Location
            foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        }
        Get-ChildItem -LiteralPath $root -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($root, $_.FullName) } |
            Sort-Object | Should -Be @('home\store\s_y.json', 'home\store\s_y.json.damaged')
    }
}

Describe 'Names' {
    BeforeEach { Use-NewStore }

    It 'round-trips <Name>' -ForEach @(
        @{ Name = 'NAME::owner/repo'; Project = 'owner/repo' }
        @{ Name = 'a::group/sub/repo::x'; Project = 'group/sub/repo::x' }
        @{ Name = 'a/b\c'; Project = $null }
        @{ Name = '..'; Project = $null }
        @{ Name = 'dots.in.name.'; Project = $null }
        @{ Name = 'it''s "quoted"'; Project = $null }
        @{ Name = ' spaces around '; Project = $null }
        @{ Name = '100%25 *?<>|:'; Project = $null }
        @{ Name = 'con'; Project = $null }
        @{ Name = 'nul'; Project = $null }
        @{ Name = "$([char]0x00DC)ber"; Project = $null }
    ) {
        Save @{ Name = $Name; Value = "made-up for $Name" }
        $record = Read-Record @{ Name = $Name }
        $record.Name | Should -BeExactly $Name
        $record.Project | Should -Be $Project
        Open-Value $record | Should -BeExactly "made-up for $Name"
        $all = @(Read-Record)
        $all | Should -HaveCount 1
        $all[0].Name | Should -BeExactly $Name

        $file = Get-ChildItem -LiteralPath $script:store -Force
        $file | Should -HaveCount 1
        $file.Name | Should -BeLike 's_*.json'
        Remove $Name
        Get-ChildItem -LiteralPath $script:store -Force | Should -BeNullOrEmpty
    }

    It 'treats names that differ only in case as one secret, and keeps the first spelling' {
        Save @{ Name = 'Tools.Example'; Value = 'made-up-1' }
        Save @{ Name = 'tools.EXAMPLE'; Value = 'made-up-2' }
        @(Read-Record) | Should -HaveCount 1
        $record = Read-Record @{ Name = 'TOOLS.example' }
        $record.Name | Should -BeExactly 'Tools.Example'
        Open-Value $record | Should -BeExactly 'made-up-2'
    }

    It 'joins -Name and -Project, and lets a project in the name win' {
        Save @{ Name = 'KEY'; Project = 'owner/repo'; Value = 'made-up-1' }
        Save @{ Name = 'KEY::other/repo'; Project = 'owner/repo'; Value = 'made-up-2' }
        Save @{ Name = 'KEY'; Value = 'made-up-3' }
        (Read-Record).Name | Sort-Object | Should -Be @('KEY', 'KEY::other/repo', 'KEY::owner/repo')
        Open-Value (Read-Record @{ Name = 'KEY::owner/repo' }) | Should -BeExactly 'made-up-1'
    }

    It 'accepts an encoded name of 200 characters and refuses 201' {
        Save @{ Name = ('a' * 197) + '/'; Value = 'made-up' }
        Read-Record @{ Name = ('a' * 197) + '/' } | Should -Not -BeNullOrEmpty
        Assert-Unusable (Get-ThrownError { Save @{ Name = ('a' * 198) + '/'; Value = 'made-up' } }) 'StrongboxNameRefused'
    }

    It 'refuses a name that has an empty part or cannot be encoded' {
        # Not -ForEach data: Pester's XML report cannot hold half a surrogate pair.
        foreach ($refused in '::owner/repo', 'KEY::', "a$([char]0xD800)") {
            Assert-Unusable (Get-ThrownError { Save @{ Name = $refused; Value = 'made-up' } }) 'StrongboxNameRefused'
        }
    }

    It 'leaves the plaintext value in no file' {
        $value = 'made-up-plaintext-marker'
        Save @{ Name = 'x'; Value = $value; Purpose = 'P' }
        Save @{ Name = 'x'; Value = $value }
        $forms = @([Text.Encoding]::UTF8.GetBytes($value), [Text.Encoding]::Unicode.GetBytes($value)) |
            ForEach-Object { [Convert]::ToHexString($_) }
        $forms += [Convert]::ToHexString([Text.Encoding]::UTF8.GetBytes([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($value))))
        $files = Get-ChildItem -LiteralPath $env:STRONGBOX_HOME -Recurse -File -Force
        $files | Should -Not -BeNullOrEmpty
        foreach ($file in $files) {
            $hex = [Convert]::ToHexString([IO.File]::ReadAllBytes($file.FullName))
            foreach ($form in $forms) { $hex.Contains($form) | Should -BeFalse }
        }
    }
}

Describe 'Damaged records' {
    BeforeEach {
        Use-NewStore
        Save @{ Name = 'good'; Value = 'made-up-1' }
        Save @{ Name = 'Bad::owner/repo'; Value = 'made-up-2' }
        $script:badFile = 's_bad%3A%3Aowner%2Frepo.json'
        $script:goodText = [IO.File]::ReadAllText((Join-Path $script:store $script:badFile))
    }

    It 'reports <Case> as damaged and shows the other records' -ForEach @(
        @{ Case = 'half a file'; Change = { param($t) $t.Substring(0, $t.Length / 2) } }
        @{ Case = 'an empty file'; Change = { '' } }
        @{ Case = 'JSON that is not a record'; Change = { '[]' } }
        @{ Case = 'another format'; Change = { param($t) $t -replace '("format":\s*)1', '${1}2' } }
        @{ Case = 'a record of another name'; Change = { param($t) $t -replace 'Bad::', 'Other::' } }
        @{ Case = 'a value that is not base64'; Change = { param($t) $t -replace '("value":\s*)"[^"]+"', '$1"###"' } }
        @{ Case = 'no value'; Change = { param($t) $t -replace '("value":\s*)"[^"]+"', '$1null' } }
        @{ Case = 'a bad time'; Change = { param($t) $t -replace '("changed":\s*)"[^"]+"', '$1"yesterday"' } }
    ) {
        $text = & $Change $script:goodText
        $text | Should -Not -BeExactly $script:goodText
        Break-Record $script:badFile $text

        $all = @(Read-Record)
        $all | Should -HaveCount 2
        $damaged = $all | Where-Object Damaged
        $damaged.Name | Should -Be 'bad::owner/repo'
        $damaged.Project | Should -Be 'owner/repo'
        $damaged.Blocked | Should -BeExactly $false
        ($all | Where-Object { -not $_.Damaged }).Name | Should -Be 'good'

        $thrown = Get-ThrownError { Read-Record @{ Name = 'Bad::owner/repo' } }
        Assert-Unusable $thrown 'StrongboxRecordDamaged'
        $thrown.Exception.Message | Should -Match 'Bad::owner/repo'
        $thrown.Exception.Message | Should -Match 'Restore it from a backup, or remove it and set it again\.'
    }

    It 'blocks a plain write, a note and -IfAbsent, and leaves the file as it is' {
        Break-Record $script:badFile 'garbage'
        foreach ($write in @{ Value = 'made-up-3' }, @{ Purpose = 'P' }, @{ Value = 'made-up-3'; IfAbsent = $true }) {
            Assert-Unusable (Get-ThrownError { Save (@{ Name = 'Bad::owner/repo' } + $write) }) 'StrongboxRecordDamaged'
        }
        [IO.File]::ReadAllText((Join-Path $script:store $script:badFile)) | Should -BeExactly 'garbage'
    }

    It 'is set aside and replaced with -Force' {
        Break-Record $script:badFile 'garbage'
        Save @{ Name = 'Bad::owner/repo'; Value = 'made-up-3'; Force = $true }
        Open-Value (Read-Record @{ Name = 'Bad::owner/repo' }) | Should -BeExactly 'made-up-3'
        [IO.File]::ReadAllText((Join-Path $script:store "$($script:badFile).damaged")) | Should -BeExactly 'garbage'
        @(Read-Record) | Should -HaveCount 2
    }

    It 'is not given up for a forced write without a value' {
        Break-Record $script:badFile 'garbage'
        Assert-Unusable (Get-ThrownError { Save @{ Name = 'Bad::owner/repo'; Purpose = 'P'; Force = $true } }) 'StrongboxRecordDamaged'
        [IO.File]::ReadAllText((Join-Path $script:store $script:badFile)) | Should -BeExactly 'garbage'
    }

    It 'never leaves the name without a file when a forced write fails' {
        Break-Record $script:badFile 'garbage'
        Mock -ModuleName Strongbox Move-StrongboxFile {
            if ($Destination -like '*.json') { throw 'made-up fault' }
            [IO.File]::Move($Source, $Destination, $true)
        }
        { Save @{ Name = 'Bad::owner/repo'; Value = 'made-up-3'; Force = $true } } | Should -Throw '*made-up fault*'
        [IO.File]::ReadAllText((Join-Path $script:store $script:badFile)) | Should -BeExactly 'garbage'
    }

    It 'is removed by name' {
        Break-Record $script:badFile 'garbage'
        Remove 'Bad::owner/repo'
        Read-Record @{ Name = 'Bad::owner/repo' } | Should -BeNullOrEmpty
        (Read-Record).Name | Should -Be 'good'
    }

    It 'does not count leftover temporary files or records set aside' {
        Break-Record 'leftover.tmp' 'garbage'
        Break-Record 's_old.json.damaged' 'garbage'
        @(Read-Record) | Should -HaveCount 2
        Read-Record @{ Name = 'old' } | Should -BeNullOrEmpty
        Read-Record @{ Name = 'leftover' } | Should -BeNullOrEmpty
    }
}

Describe 'Faults while writing' {
    BeforeEach {
        Use-NewStore
        Save @{ Name = 'x'; Value = 'made-up-1'; Purpose = 'P' }
        $script:file = Join-Path $script:store 's_x.json'
    }

    It 'leaves the old record when the move throws' {
        Mock -ModuleName Strongbox Move-StrongboxFile { throw 'made-up fault' }
        { Save @{ Name = 'x'; Value = 'made-up-2'; Purpose = 'Q' } } | Should -Throw '*made-up fault*'
        $record = Read-Record @{ Name = 'x' }
        $record.Purpose | Should -Be 'P'
        Open-Value $record | Should -BeExactly 'made-up-1'
        Get-ChildItem -LiteralPath $script:store | Should -HaveCount 1
    }

    It 'retries a refused move and succeeds once it is allowed' {
        $script:tries = 0
        Mock -ModuleName Strongbox Move-StrongboxFile {
            if (++$script:tries -lt 4) { throw [IO.IOException]::new('made-up sharing fault') }
            [IO.File]::Move($Source, $Destination, $true)
        }
        Save @{ Name = 'x'; Value = 'made-up-2' }
        Open-Value (Read-Record @{ Name = 'x' }) | Should -BeExactly 'made-up-2'
        Should -Invoke -ModuleName Strongbox Move-StrongboxFile -Times 4 -Exactly
    }

    It 'gives up after about two seconds while a reader blocks the file, and names the secret' {
        $reader = [IO.File]::Open($script:file, 'Open', 'Read', 'Read')
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $thrown = Get-ThrownError { Save @{ Name = 'x'; Value = 'made-up-2' } }
            $clock.Elapsed.TotalSeconds | Should -BeGreaterThan 1.9
            Assert-Unusable $thrown 'StrongboxWriteFailed'
            $thrown.Exception.Message | Should -Match "'x'"
            Assert-Unusable (Get-ThrownError { Remove 'x' }) 'StrongboxWriteFailed'
        } finally { $reader.Dispose() }
        Open-Value (Read-Record @{ Name = 'x' }) | Should -BeExactly 'made-up-1'
        Get-ChildItem -LiteralPath $script:store | Should -HaveCount 1
    }

    It 'replaces a record as soon as a store reader closes it' {
        $script:tries = 0
        $script:reader = InModuleScope Strongbox -Parameters @{ F = $script:file } { Open-StrongboxFile -Path $F }
        Mock -ModuleName Strongbox Move-StrongboxFile {
            if (++$script:tries -eq 3) { $script:reader.Dispose() }
            [IO.File]::Move($Source, $Destination, $true)
        }
        try {
            Save @{ Name = 'x'; Value = 'made-up-2' }
        } finally { $script:reader.Dispose() }
        Open-Value (Read-Record @{ Name = 'x' }) | Should -BeExactly 'made-up-2'
    }

    It 'removes a record while a store reader has it open' {
        $reader = InModuleScope Strongbox -Parameters @{ F = $script:file } { Open-StrongboxFile -Path $F }
        try {
            Remove 'x'
            Read-Record @{ Name = 'x' } | Should -BeNullOrEmpty
        } finally { $reader.Dispose() }
    }

    It 'lists a record <Case> as blocked, beside the others' -ForEach @(
        @{ Case = 'it cannot open'; Block = {
                $stream = [IO.File]::Open($script:file, 'Open', 'ReadWrite', 'None')
                $stream
            }
        }
        @{ Case = 'it can open but not read'; Block = {
                $stream = [IO.File]::Open($script:file, 'Open', 'ReadWrite', 'ReadWrite')
                $stream.Lock(0, $stream.Length)
                $stream
            }
        }
    ) {
        Save @{ Name = 'y'; Value = 'made-up-2' }
        $blocker = & $Block
        try {
            Assert-Unusable (Get-ThrownError { Read-Record @{ Name = 'x' } }) 'StrongboxStoreUnavailable'
            Assert-Unusable (Get-ThrownError { Save @{ Name = 'x'; Value = 'made-up-3'; Force = $true } }) 'StrongboxStoreUnavailable'
            $all = @(Read-Record)
            $all | Should -HaveCount 2
            $x = $all | Where-Object Name -EQ 'x'
            $x.Blocked | Should -BeExactly $true
            $x.Damaged | Should -BeExactly $false
            $x.Value | Should -BeNullOrEmpty
            $y = $all | Where-Object Name -EQ 'y'
            $y.Blocked | Should -BeExactly $false
            Open-Value $y | Should -BeExactly 'made-up-2'
        } finally { $blocker.Dispose() }
        Open-Value (Read-Record @{ Name = 'x' }) | Should -BeExactly 'made-up-1'
    }

    It 'gives one lock name to one home folder, whatever its spelling' {
        $junction = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Junction -Path $junction -Target $env:STRONGBOX_HOME | Out-Null
        try {
            $names = InModuleScope Strongbox -Parameters @{ J = $junction } {
                $h = Get-StrongboxHome
                foreach ($path in $h, "$h\", $h.ToUpperInvariant(), "$h\store\..", $J) { Get-StrongboxLockName -StoreHome $path }
                Get-StrongboxLockName -StoreHome (Split-Path $h)
            }
            $names[0] | Should -BeLike 'Global\*'
            $names[0..4] | Sort-Object -Unique | Should -HaveCount 1
            $names[5] | Should -Not -Be $names[0]
        } finally { [IO.Directory]::Delete($junction) }
    }
}

Describe 'Several processes' {
    BeforeAll {
        $script:worker = Join-Path $TestDrive 'worker.ps1'
        [IO.File]::WriteAllText($script:worker, @'
param([string] $Module, [string] $Signals, [string] $Role, [int] $Id)
$ErrorActionPreference = 'Stop'
Import-Module $Module
$result = [ordered]@{ role = $Role; id = $Id; problems = @(); rounds = 0; first = $null; last = $null }
& (Get-Module Strongbox) {
    param($Signals, $Role, $Id, $result)
    function Open-Value($Record) {
        [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect(
                [Convert]::FromBase64String($Record.Value), $null, 'CurrentUser'))
    }
    [IO.File]::WriteAllText("$Signals/ready-$Role-$Id", '')
    while (-not [IO.File]::Exists("$Signals/go")) { Start-Sleep -Milliseconds 10 }
    $result.first = [datetime]::UtcNow.Ticks
    try {
        switch ($Role) {
            'own' {
                foreach ($n in 1..50) {
                    Save-StrongboxRecord -Name "own.$Id.$n" -Value "own.$Id.$n#made-up"
                    Save-StrongboxRecord -Name "own.$Id.$n" -Purpose "own.$Id.$n#purpose"
                    $result.rounds++
                }
            }
            'same' {
                foreach ($n in 1..50) {
                    Save-StrongboxRecord -Name 'shared' -Value "shared#$Id-$n"
                    # One process alone writes each note, so a note it cannot read back was lost to another write.
                    if ($Id -le 2) {
                        $note = @{ 1 = 'Purpose'; 2 = 'Owner' }[$Id]
                        $text = @{ $note = "$n" }
                        Save-StrongboxRecord -Name 'shared' @text
                        if ((Get-StrongboxRecord -Name 'shared').$note -ne "$n") { $result.problems += "lost $note $n" }
                    }
                    $result.rounds++
                }
            }
            'read' {
                while (-not [IO.File]::Exists("$Signals/stop")) {
                    $all = @(Get-StrongboxRecord)
                    if (@($all | Where-Object Name -like 'seed.*').Count -ne 5) { $result.problems += 'a seed is not in the list' }
                    foreach ($record in $all) {
                        if ($record.Blocked) { $result.problems += "blocked $($record.Name)"; continue }
                        if ($record.Damaged) { $result.problems += "damaged $($record.Name)"; continue }
                        if (-not (Open-Value $record).StartsWith("$($record.Name)#")) { $result.problems += "wrong value in $($record.Name)" }
                    }
                    foreach ($name in 'seed.1', 'shared') {
                        if ($null -eq (Get-StrongboxRecord -Name $name)) { $result.problems += "$name read as absent" }
                    }
                    $result.rounds++
                }
            }
            'die' {
                $null = Enter-StrongboxLock -StoreHome (Get-StrongboxHome)
                [IO.File]::WriteAllText("$Signals/held", '')
                Start-Sleep -Seconds 600
            }
        }
    } catch { $result.problems += "$($_.FullyQualifiedErrorId): $($_.Exception.Message)" }
    $result.last = [datetime]::UtcNow.Ticks
} $Signals $Role $Id $result
[IO.File]::WriteAllText("$Signals/result-$Role-$Id.json", ($result | ConvertTo-Json))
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
                $process.Dispose()
            }
        }
        function Invoke-Writers([string] $Role) {
            $signals = New-SignalFolder
            $processes = [Collections.Generic.List[object]]::new()
            try {
                $writers = foreach ($id in 1..8) { $p = Start-Worker $signals $Role $id; $processes.Add($p); $p }
                foreach ($id in 1..2) { $processes.Add((Start-Worker $signals 'read' $id)) }
                Wait-Until { [IO.Directory]::GetFiles($signals, 'ready-*').Count -eq 10 }
                [IO.File]::WriteAllText("$signals/go", '')
                Wait-Until { -not ($writers | Where-Object { -not $_.HasExited }) }
                [IO.File]::WriteAllText("$signals/stop", '')
                Wait-Until { -not ($processes | Where-Object { -not $_.HasExited }) }
            } finally { Stop-Worker $processes }
            foreach ($file in [IO.Directory]::GetFiles($signals, 'result-*.json')) { [IO.File]::ReadAllText($file) | ConvertFrom-Json }
        }
        function Assert-Overlap($Results, [string] $Role) {
            $Results | Should -HaveCount 10
            $Results.problems | Should -BeNullOrEmpty
            $writers = $Results | Where-Object role -EQ $Role
            $writers.rounds | Should -Be (@(50) * 8)
            ($writers.first | Measure-Object -Maximum).Maximum | Should -BeLessThan ($writers.last | Measure-Object -Minimum).Minimum
            foreach ($reader in $Results | Where-Object role -EQ 'read') {
                $reader.rounds | Should -BeGreaterThan 1
                $reader.last | Should -BeGreaterThan ($writers.last | Measure-Object -Maximum).Maximum
            }
        }
    }

    BeforeEach {
        Use-NewStore
        foreach ($n in 1..5) { Save @{ Name = "seed.$n"; Value = "seed.$n#made-up" } }
        Save @{ Name = 'shared'; Value = 'shared#0-0'; Purpose = '0'; Owner = '0' }
    }

    It 'loses no value and no note when eight write 50 secrets each' {
        Assert-Overlap @(Invoke-Writers 'own') 'own'

        $records = @{}
        foreach ($record in Read-Record) { $records[$record.Name] = $record }
        $records.Count | Should -Be 406
        $wrong = foreach ($id in 1..8) {
            foreach ($n in 1..50) {
                $name = "own.$id.$n"
                if ((Open-Value $records[$name]) -cne "$name#made-up" -or $records[$name].Purpose -cne "$name#purpose") { $name }
            }
        }
        $wrong | Should -BeNullOrEmpty
        [IO.Directory]::GetFiles($script:store).Count | Should -Be 406
    }

    It 'loses no value and no note when eight write the same secret' {
        Assert-Overlap @(Invoke-Writers 'same') 'same'

        $record = Read-Record @{ Name = 'shared' }
        $record.Purpose | Should -Be '50'
        $record.Owner | Should -Be '50'
        # The last write overall is some process's last value.
        Open-Value $record | Should -Match '^shared#[1-8]-50$'
        [IO.Directory]::GetFiles($script:store).Count | Should -Be 6
    }

    It 'takes over the lock of a process that died holding it' {
        $signals = New-SignalFolder
        [IO.File]::WriteAllText("$signals/go", '')
        # An open handle keeps the mutex alive after its owner dies; without one it would vanish instead of being abandoned.
        $name = InModuleScope Strongbox { Get-StrongboxLockName -StoreHome (Get-StrongboxHome) }
        $handle = [Threading.Mutex]::new($false, $name)
        $process = Start-Worker $signals 'die' 1
        try {
            Wait-Until { [IO.File]::Exists("$signals/held") }
            $handle.WaitOne(0) | Should -BeFalse
            Stop-Worker $process
            Save @{ Name = 'shared'; Value = 'shared#after' }
            Save @{ Name = 'shared'; Purpose = 'again' }
        } finally {
            try { if (-not $process.HasExited) { $process.Kill() } } catch [InvalidOperationException] { }
            $handle.Dispose()
        }
        Open-Value (Read-Record @{ Name = 'shared' }) | Should -BeExactly 'shared#after'
    }
}
