#Requires -Version 7.0
#Requires -Modules Pester

BeforeDiscovery {
    $ways = @(
        @{ Way = 'the way of this system' }
        @{ Way = 'systemd-creds, played by a stub' }
        @{ Way = 'a plain file, with systemd-creds hidden' }
    )
}

BeforeAll {
    $moduleFile = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    $savedHome = $env:STRONGBOX_HOME
    $savedPath = $env:PATH
    $savedLibraries = $env:LD_LIBRARY_PATH
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'before-each-test'
    Import-Module $moduleFile -Force

    # The stub seals with a checksum over the name and the bytes, and logs its arguments and its stdin.
    # STUB_MODE: 'broken' never seals, 'refuses' seals only the module's trial text, 'forgets' seals other bytes,
    # 'old' has no --user, 'dead' fails at everything.
    $stubs = Join-Path $TestDrive 'stub folder'
    $nowhere = Join-Path $TestDrive 'empty folder'
    New-Item -ItemType Directory -Path $stubs, $nowhere | Out-Null
    $stubScript = Join-Path $stubs 'stub.ps1'
    Set-Content -LiteralPath $stubScript -Value @'
$ErrorActionPreference = 'Stop'
$stdin = [System.IO.MemoryStream]::new()
[Console]::OpenStandardInput().CopyTo($stdin)
$in = $stdin.ToArray()
[System.IO.File]::AppendAllText($env:STUB_LOG, ($args -join ' ') + '|' + [Convert]::ToBase64String($in) + "`n")
if ($env:LD_LIBRARY_PATH -or $env:STUB_MODE -eq 'dead') { [Console]::Error.Write('a library was not found'); exit 1 }
if ($args[0] -eq '--help') {
    '  -h --help            Show this help'
    if ($env:STUB_MODE -ne 'old') { '     --user            Select user-scoped credential encryption' }
    exit 0
}
if ($env:STUB_MODE -eq 'old' -or $args.Count -ne 5 -or $args[1] -ne '--user' -or $args[2] -notlike '--name=?*' -or $args[3] -ne '-' -or $args[4] -ne '-') { exit 9 }
$name = $args[2].Substring(7)
function Get-Sum([byte[]] $Data) { , [System.Security.Cryptography.SHA256]::HashData([byte[]]([System.Text.Encoding]::UTF8.GetBytes("$name|") + $Data)) }
function Edit-Bytes([byte[]] $Data) { , [byte[]]@($Data | ForEach-Object { $_ -bxor 0x5A }) }
$out = [Console]::OpenStandardOutput()
if ($args[0] -eq 'encrypt') {
    if ($env:STUB_MODE -eq 'broken' -or ($env:STUB_MODE -eq 'refuses' -and $name -ne 'strongbox-test')) {
        [Console]::Error.Write('no service: ' + [System.Text.Encoding]::UTF8.GetString($in))
        exit 1
    }
    if ($env:STUB_MODE -eq 'forgets') { $in = [byte[]](1, 2, 3) }
    $text = [Convert]::ToBase64String([byte[]]((Get-Sum $in) + (Edit-Bytes $in)), 'InsertLineBreaks').Replace("`r", '') + "`n"
    $out.Write([System.Text.Encoding]::ASCII.GetBytes($text))
    exit 0
}
$blob = [Convert]::FromBase64String([System.Text.Encoding]::ASCII.GetString($in))
$data = Edit-Bytes $blob[32..($blob.Length - 1)]
if ([Convert]::ToBase64String((Get-Sum $data)) -cne [Convert]::ToBase64String($blob[0..31])) { exit 1 }
$out.Write($data)
'@
    $pwsh = (Get-Process -Id $PID).Path
    if ($IsWindows) {
        Set-Content -LiteralPath (Join-Path $stubs 'systemd-creds.cmd') -Value "@`"$pwsh`" -NoProfile -File `"%~dp0stub.ps1`" %*"
    } else {
        $program = Join-Path $stubs 'systemd-creds'
        [System.IO.File]::WriteAllText($program, "#!/bin/sh`nexec '$pwsh' -NoProfile -File '$stubScript' `"`$@`"`n")
        [System.IO.File]::SetUnixFileMode($program, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
    }

    function Save-Secret {
        param([string] $Name, $Bytes)
        InModuleScope Strongbox -Parameters @{ Splat = @{ Name = $Name; Bytes = $Bytes } } { param($Splat) Save-StrongboxLocalSecret @Splat }
    }
    function Read-Secret {
        param([string] $Name)
        $kept = InModuleScope Strongbox -Parameters @{ Name = $Name } { param($Name) , (Read-StrongboxLocalSecret -Name $Name) }
        , $kept
    }
    function Use-Way {
        param([string] $Way)
        if ($Way -like 'the way*') { return }
        Mock -ModuleName Strongbox Get-StrongboxLocalSecretForm { 'cred', 'plain' }
        $env:PATH = $Way -like 'systemd-creds*' ? $stubs : $nowhere
    }
    function New-MadeUpBytes { , [System.Text.Encoding]::UTF8.GetBytes("made-up-$([guid]::NewGuid().ToString('N'))") }
    function Get-Hex { param($Bytes) [Convert]::ToHexString([byte[]]$Bytes) }
    function Get-FileName { @(Get-ChildItem -LiteralPath $local -Force | Sort-Object Name).Name -join ' ' }
    function Get-Failure {
        param([scriptblock] $Do)
        try { & $Do | Out-Null } catch { return $_ }
        throw 'It did not throw.'
    }
    function Edit-OneByte {
        param([string] $Path, [int] $At)
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $bytes[$At] = $bytes[$At] -eq 0x41 ? 0x42 : 0x41
        [System.IO.File]::WriteAllBytes($Path, $bytes)
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
    $env:PATH = $savedPath
    $env:STUB_LOG = $env:STUB_MODE = $null
    $env:LD_LIBRARY_PATH = $savedLibraries
}

Describe 'A device secret' {
    BeforeEach {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid())
        $local = Join-Path $env:STRONGBOX_HOME 'local'
        $env:PATH = $savedPath
        $env:STUB_LOG = Join-Path $TestDrive "$([guid]::NewGuid()).log"
        $env:STUB_MODE = $null
        $made = New-MadeUpBytes
        $madeText = [System.Text.Encoding]::UTF8.GetString($made)
    }

    Context 'kept by <Way>' -ForEach $ways {
        BeforeEach { Use-Way $Way }

        It 'comes back byte for byte' {
            $every = [byte[]](@(0..255) + @(13, 10, 0, 10))
            Save-Secret 'sync-device-key' $every
            Save-Secret 'sync-token' $made
            $back = Read-Secret 'sync-device-key'
            , $back | Should -BeOfType [byte[]]
            Get-Hex $back | Should -BeExactly (Get-Hex $every)
            Get-Hex (Read-Secret 'sync-token') | Should -BeExactly (Get-Hex $made)
        }

        It 'of one byte comes back as an array' {
            Save-Secret 'sync-token' ([byte[]](, 7))
            , (Read-Secret 'sync-token') | Should -BeOfType [byte[]]
        }

        It 'is null when there is none' {
            Read-Secret 'sync-token' | Should -Be $null
            Save-Secret 'change-key' $made
            Read-Secret 'sync-token' | Should -Be $null
        }

        It 'is replaced by a later save, which leaves one file' {
            Save-Secret 'sync-token' (New-MadeUpBytes)
            $first = Get-FileName
            Save-Secret 'sync-token' $made
            Get-Hex (Read-Secret 'sync-token') | Should -BeExactly (Get-Hex $made)
            Get-FileName | Should -BeExactly $first
        }

        It 'keeps the older file when the new one cannot be put in place' {
            Save-Secret 'sync-token' $made
            Mock -ModuleName Strongbox Move-StrongboxManifestFile { throw 'the disk is gone' }
            $new = New-MadeUpBytes
            $failure = Get-Failure { Save-Secret 'sync-token' $new }
            $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxLocalSecretFailed*'
            "$failure" | Should -BeLike "*'sync-token'*the disk is gone*"
            "$failure" | Should -Not -Match ([System.Text.Encoding]::UTF8.GetString($new))
            Get-Hex (Read-Secret 'sync-token') | Should -BeExactly (Get-Hex $made)
            @(Get-ChildItem -LiteralPath $local -Force).Count | Should -Be 1
        }

        It 'throws, names the item and shows no content when its file is <Case>' -ForEach @(
            @{ Case = 'empty'; Do = { [System.IO.File]::WriteAllBytes($file, [byte[]]@()) } }
            @{ Case = 'a folder'; Do = { [System.IO.File]::Delete($file); New-Item -ItemType Directory -Path $file | Out-Null } }
        ) {
            Save-Secret 'sync-token' $made
            $file = (Get-ChildItem -LiteralPath $local -Force).FullName
            & $Do
            InModuleScope Strongbox { $script:StrongboxManifestFileSeconds = 0.1 }
            try { $failure = Get-Failure { Read-Secret 'sync-token' } }
            finally { InModuleScope Strongbox { $script:StrongboxManifestFileSeconds = 10 } }
            $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxLocalSecretUnusable*'
            "$failure" | Should -BeLike "*'sync-token'*"
            "$failure" | Should -Not -Match $madeText
        }

        It 'has mode 0600 in a folder of mode 0700 on Linux' {
            if (-not $IsLinux) { Set-ItResult -Skipped -Because 'file modes are there on Linux only' }
            Save-Secret 'sync-token' $made
            (Get-Item -LiteralPath $local).UnixFileMode | Should -Be ([System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
            foreach ($file in Get-ChildItem -LiteralPath $local -Force) {
                $file.UnixFileMode | Should -Be ([System.IO.UnixFileMode]'UserRead, UserWrite')
            }
        }
    }

    It 'is refused when it is <Case>, and the error does not show it' -ForEach @(
        @{ Case = 'text'; Get = { $madeText } }
        @{ Case = 'null'; Get = { $null } }
        @{ Case = 'empty'; Get = { , [byte[]]@() } }
    ) {
        $failure = Get-Failure { Save-Secret 'sync-token' (& $Get) }
        "$failure" | Should -BeLike "*'sync-token' was not saved*"
        "$failure" | Should -Not -Match $madeText
        Join-Path $local 'sync-token.dpapi' | Should -Not -Exist
    }

    It 'refuses the name <_>' -ForEach '../x', 'a/b', 'a\b', '.', 'a.b', "a`n", 'Sync-Token' {
        { Save-Secret $_ $made } | Should -Throw
        { Read-Secret $_ } | Should -Throw
        $env:STRONGBOX_HOME | Should -Not -Exist
    }

    Context 'sealed by <Way>' -ForEach @($ways | Where-Object { $_.Way -notlike 'a plain*' }) {
        BeforeEach {
            Use-Way $Way
            if ($Way -like 'the way*' -and $IsLinux) {
                $state = InModuleScope Strongbox { (Get-StrongboxSealing).State }
                if ($state -eq 'none') { Set-ItResult -Skipped -Because 'this system has no systemd-creds --user' }
            }
            Save-Secret 'sync-token' $made
            $file = (Get-ChildItem -LiteralPath $local -Force).FullName
        }

        It 'does not stand in its file' {
            $bytes = [System.IO.File]::ReadAllBytes($file)
            Get-Hex $bytes | Should -Not -Match (Get-Hex $made)
            [System.Text.Encoding]::Latin1.GetString($bytes) | Should -Not -Match ([Convert]::ToBase64String($made).Substring(0, 20))
        }

        It 'does not open after a changed byte' {
            $good = [System.IO.File]::ReadAllBytes($file)
            # Every byte where a read starts no program.
            $places = $file -like '*.dpapi' ? @(0..($good.Length - 1)) : @(0, 0.3, 0.6, 0.9 | ForEach-Object { [int][Math]::Floor($good.Length * $_) })
            foreach ($at in $places) {
                [System.IO.File]::WriteAllBytes($file, $good)
                Edit-OneByte $file $at
                $failure = Get-Failure { Read-Secret 'sync-token' }
                $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxLocalSecretUnusable*'
                "$failure" | Should -BeLike "*'sync-token'*"
                "$failure" | Should -Not -Match $madeText
            }
        }

        It 'does not open under another name' {
            Move-Item -LiteralPath $file -Destination ($file -replace 'sync-token', 'change-key')
            { Read-Secret 'change-key' } | Should -Throw "*'change-key'*"
        }
    }

    It 'is a .dpapi file on Windows, for this user' {
        if (-not $IsWindows) { Set-ItResult -Skipped -Because 'DPAPI is there on Windows only' }
        Save-Secret 'sync-token' $made
        Get-FileName | Should -BeExactly 'sync-token.dpapi'
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $rules = (Get-Acl -LiteralPath (Join-Path $local 'sync-token.dpapi')).GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
        $rules.IdentityReference.Value | Sort-Object -Unique | Should -BeExactly $me
    }

    It 'goes through the real systemd-creds on Linux' {
        if (-not $IsLinux) { Set-ItResult -Skipped -Because 'systemd-creds is there on Linux only' }
        $sealing = InModuleScope Strongbox { Get-StrongboxSealing }
        if ($sealing.State -eq 'none') { Set-ItResult -Skipped -Because "this system has no systemd-creds --user: $($sealing.Why)" }
        Save-Secret 'sync-token' $made
        Get-FileName | Should -BeExactly 'sync-token.cred'
        $direct = & systemd-creds decrypt --user --name=sync-token (Join-Path $local 'sync-token.cred') -
        $direct | Should -BeExactly $madeText
    }

    It 'goes to systemd-creds by stdin and never in an argument' {
        Use-Way 'systemd-creds, played by a stub'
        Save-Secret 'sync-token' $made
        Read-Secret 'sync-token' | Out-Null
        Get-FileName | Should -BeExactly 'sync-token.cred'
        $calls = [System.IO.File]::ReadAllLines($env:STUB_LOG) | ForEach-Object {
            $given, $stdin = $_ -split '\|'
            [pscustomobject]@{ Arguments = $given; Stdin = $stdin }
        }
        $calls.Arguments | Should -Not -Match $madeText
        $calls.Arguments | Should -Not -Match ([regex]::Escape([Convert]::ToBase64String($made)))
        $sealed = @($calls | Where-Object Arguments -EQ 'encrypt --user --name=sync-token - -')
        $sealed.Count | Should -Be 1
        $sealed[0].Stdin | Should -BeExactly ([Convert]::ToBase64String($made))
        @($calls | Where-Object Arguments -EQ 'decrypt --user --name=sync-token - -').Count | Should -Be 2
    }

    Context 'on a Linux device' {
        BeforeEach { Use-Way 'systemd-creds, played by a stub' }

        It 'is a plain file where systemd-creds is <Case>' -ForEach @(
            @{ Case = 'missing'; Do = { $env:PATH = $nowhere } }
            @{ Case = 'too old for --user'; Do = { $env:STUB_MODE = 'old' } }
        ) {
            & $Do
            Save-Secret 'sync-token' $made
            Get-FileName | Should -BeExactly 'sync-token.plain'
            InModuleScope Strongbox { (Get-StrongboxSealing).State } | Should -BeExactly 'none'
            Get-Hex ([System.IO.File]::ReadAllBytes((Join-Path $local 'sync-token.plain'))) | Should -BeExactly (Get-Hex $made)
        }

        It 'is not saved at all where systemd-creds <Case>' -ForEach @(
            @{ Case = 'cannot seal'; Mode = 'broken'; Says = 'exit code 1*no service' }
            @{ Case = 'fails at --help'; Mode = 'dead'; Says = 'exit code 1*a library was not found' }
        ) {
            $env:STUB_MODE = $Mode
            $failure = Get-Failure { Save-Secret 'sync-token' $made }
            $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxLocalSecretFailed*'
            "$failure" | Should -BeLike "*'sync-token' was not saved*$Says*"
            "$failure" | Should -Not -Match $madeText
            Get-FileName | Should -BeNullOrEmpty
            InModuleScope Strongbox { (Get-StrongboxSealing).State } | Should -BeExactly 'broken'
        }

        It 'is sealed and opened by a systemd-creds that LD_LIBRARY_PATH would break' {
            $env:LD_LIBRARY_PATH = Join-Path $TestDrive 'libraries'
            try {
                Save-Secret 'sync-token' $made
                Get-Hex (Read-Secret 'sync-token') | Should -BeExactly (Get-Hex $made)
                InModuleScope Strongbox { (Get-StrongboxSealing).State } | Should -BeExactly 'works'
            } finally {
                $env:LD_LIBRARY_PATH = $savedLibraries
            }
            Get-FileName | Should -BeExactly 'sync-token.cred'
        }

        It 'says that it was saved when only the plain file cannot be removed' {
            New-Item -ItemType Directory -Path (Join-Path $local 'sync-token.plain') | Out-Null
            $failure = Get-Failure { Save-Secret 'sync-token' $made }
            $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxLocalSecretPlainLeft*'
            "$failure" | Should -BeLike "*'sync-token' was saved*sync-token.plain*"
            Get-Hex (Read-Secret 'sync-token') | Should -BeExactly (Get-Hex $made)
        }

        It 'is sealed by the next save once the device can seal, and the plain file goes, with what a killed save left' {
            $env:PATH = $nowhere
            Save-Secret 'sync-token' (New-MadeUpBytes)
            Copy-Item -LiteralPath (Join-Path $local 'sync-token.plain') -Destination (Join-Path $local 'sync-token.plain.0.tmp')
            $env:PATH = $stubs
            Save-Secret 'sync-token' $made
            Get-FileName | Should -BeExactly 'sync-token.cred'
            Get-Hex (Read-Secret 'sync-token') | Should -BeExactly (Get-Hex $made)
        }

        It 'never becomes a plain file on a device that has sealed before' {
            Save-Secret 'change-key' $made
            $env:PATH = $nowhere
            foreach ($name in 'change-key', 'sync-token') {
                $failure = Get-Failure { Save-Secret $name (New-MadeUpBytes) }
                "$failure" | Should -BeLike "*'$name' was not saved*has sealed secrets before*systemd-creds was not found*"
            }
            Get-FileName | Should -BeExactly 'change-key.cred'
            $env:PATH = $stubs
            Get-Hex (Read-Secret 'change-key') | Should -BeExactly (Get-Hex $made)
        }

        It 'throws and leaves the older file when systemd-creds <Mode> the bytes' -ForEach @(
            @{ Mode = 'refuses'; Says = 'exit code 1' }, @{ Mode = 'forgets'; Says = 'does not open again' }
        ) {
            Save-Secret 'sync-token' $made
            $env:STUB_MODE = $Mode
            $new = New-MadeUpBytes
            $failure = Get-Failure { Save-Secret 'sync-token' $new }
            "$failure" | Should -BeLike "*'sync-token' was not saved*$Says*"
            "$failure" | Should -Not -Match ([System.Text.Encoding]::UTF8.GetString($new))
            Get-FileName | Should -BeExactly 'sync-token.cred'
            Get-Hex (Read-Secret 'sync-token') | Should -BeExactly (Get-Hex $made)
        }

        It 'cannot be opened without systemd-creds, and the error says so' {
            Save-Secret 'sync-token' $made
            $env:PATH = $nowhere
            { Read-Secret 'sync-token' } | Should -Throw "*'sync-token'*systemd-creds was not found*"
        }

        It 'is found when a save seals it between the two looks' {
            Save-Secret 'sync-token' $made
            $sealed = Join-Path $local 'sync-token.cred'
            $aside = Join-Path $env:STRONGBOX_HOME 'aside'
            Move-Item -LiteralPath $sealed -Destination $aside
            Mock -ModuleName Strongbox Get-StrongboxLocalPath {
                if ($Item -like '*.plain') { Move-Item -LiteralPath $aside -Destination $sealed }
                Join-Path $env:STRONGBOX_HOME $Item
            }
            Get-Hex (Read-Secret 'sync-token') | Should -BeExactly (Get-Hex $made)
        }
    }
}
