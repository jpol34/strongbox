#Requires -Version 7.0
#Requires -Modules Pester

# Everywhere but in the last block a copy of the module runs with Tests/fixtures/FakeStore.ps1 in place
# of the vault. The last block uses the real SecretStore, on Linux only and in a HOME of its own.

BeforeDiscovery {
    $passwords = 'moved away', 'another one', 'damaged'
    $stores = 'whole', 'cut off', 'without its store file', 'without its key file'
    $refusals = foreach ($password in $passwords) { foreach ($state in $stores) { @{ Password = $password; State = $state } } }
}

BeforeAll {
    $savedEnvironment = @{}
    foreach ($name in 'STRONGBOX_HOME', 'FAKE_STORE', 'FAKE_STORE_ORDERS', 'PATH') { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name) }
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

    $repoCopy = Join-Path $TestDrive 'repo'
    New-Item -ItemType Directory -Path $repoCopy | Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot 'Strongbox') -Destination $repoCopy -Recurse
    Copy-Item -LiteralPath (Join-Path $repoRoot 'Register-StrongboxVault.ps1') -Destination $repoCopy
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures' 'FakeStore.ps1') -Destination (Join-Path $repoCopy 'Strongbox')
    Add-Content -LiteralPath (Join-Path $repoCopy 'Strongbox' 'Strongbox.psm1') -Value '. (Join-Path $PSScriptRoot ''FakeStore.ps1'')'
    Get-Module Strongbox | Remove-Module -Force
    Import-Module (Join-Path $repoCopy 'Strongbox' 'Strongbox.psd1') -Force -DisableNameChecking

    $absentWords = 'not found|missing|unreadable'

    function Initialize-Folder {
        $root = Join-Path $TestDrive ([guid]::NewGuid())
        $env:STRONGBOX_HOME = Join-Path $root 'home'
        $env:FAKE_STORE = Join-Path $root 'store'
        $env:FAKE_STORE_ORDERS = Join-Path $root 'orders'
        New-Item -ItemType Directory -Path $env:STRONGBOX_HOME, $env:FAKE_STORE, $env:FAKE_STORE_ORDERS | Out-Null
    }
    function Save-KeptPassword([string] $Text) {
        # A plain file on Linux, because a test runner there may have no way to seal.
        InModuleScope Strongbox -Parameters @{ Text = $Text } {
            param($Text)
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
            if ($IsWindows) { Save-StrongboxLocalSecret -Name vault-password -Bytes $bytes; return }
            $path = Get-StrongboxLocalPath -Item 'local/vault-password.plain'
            [System.IO.Directory]::CreateDirectory((Split-Path $path)) | Out-Null
            [System.IO.File]::WriteAllBytes($path, $bytes)
        }
    }
    function Get-KeptFile { (Get-ChildItem -LiteralPath (Join-Path $env:STRONGBOX_HOME 'local') -File).FullName }
    function Close-Store { InModuleScope Strongbox { $script:FakePassword = '' } }
    function Initialize-PasswordStore {
        # A closed store with a password, one item and its last good copy.
        Set-Content -LiteralPath (Join-Path $env:FAKE_STORE 'storeconfig') -Value 'settings'
        Save-KeptPassword 'made-up-right'
        InModuleScope Strongbox {
            $script:FakePassword = 'made-up-right'
            Write-FakeStore @{ 'tools.One' = @{ value = '1'; metadata = @{} } }
            Open-StrongboxStore
        }
        Close-Store
    }
    function Get-Snapshot([string] $Folder) {
        (Get-ChildItem -LiteralPath $Folder -File -Force | Sort-Object Name | ForEach-Object {
            "$($_.Name) $((Get-FileHash -LiteralPath $_.FullName).Hash) $($_.LastWriteTimeUtc.Ticks)"
        }) -join "`n"
    }
    function Get-Failure([scriptblock] $Do) {
        try { & $Do 3>&1 | Out-Null } catch { return $_ }
        throw 'It did not throw.'
    }
}

AfterAll {
    Get-Module Strongbox | Remove-Module -Force
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name]) }
}

Describe 'Open-StrongboxVault' {
    BeforeEach { Initialize-Folder; Close-Store }

    It 'opens a store with a password, in this process and in the helpers of a save' {
        Initialize-PasswordStore
        Get-StrongboxSecret -Name tools.One | Should -BeExactly '1'
        InModuleScope Strongbox {
            Invoke-StrongboxVaultChange -Changes @{ Action = 'set'; InternalName = 'tools.Two'; Value = '2' } 3>&1 | Should -BeNullOrEmpty
        }
        (Get-Content -LiteralPath (Join-Path $env:FAKE_STORE_ORDERS 'unlocks') | Where-Object { $_ -in 'write', 'read' }) -join ' ' | Should -Be 'write read'
    }

    It 'sees in an open process what <Who> stored, changed and removed' -ForEach @(
        @{ Who = 'its own save' }
        @{ Who = 'another process' }
    ) {
        Initialize-PasswordStore
        Get-StrongboxSecret -Name tools.One | Should -BeExactly '1'
        function Set-Items([hashtable] $Items) {
            if ($Who -eq 'its own save') {
                $changes = @(foreach ($name in 'tools.One', 'tools.Two') {
                        if ($Items.ContainsKey($name)) { @{ Action = 'set'; InternalName = $name; Value = $Items[$name] } }
                        else { @{ Action = 'remove'; InternalName = $name } }
                    })
                InModuleScope Strongbox -Parameters @{ Changes = $changes } { param($Changes) Invoke-StrongboxVaultChange -Changes $Changes }
                return
            }
            # Writes the file and leaves what this process holds as it was.
            InModuleScope Strongbox -Parameters @{ Items = $Items } {
                param($Items)
                $held = $script:FakeHeld
                $stored = @{}
                foreach ($name in $Items.Keys) { $stored[$name] = @{ value = $Items[$name]; metadata = @{} } }
                Write-FakeStore $stored
                $script:FakeHeld = $held
            }
        }
        Set-Items @{ 'tools.One' = '1'; 'tools.Two' = '2' }
        Get-StrongboxSecret -Name tools.Two | Should -BeExactly '2'
        # The file keeps its length.
        Set-Items @{ 'tools.One' = '1'; 'tools.Two' = '3' }
        Get-StrongboxSecret -Name tools.Two | Should -BeExactly '3'
        Set-Items @{ 'tools.Two' = '3' }
        Get-StrongboxSecret -Name tools.One -Optional | Should -BeNullOrEmpty
    }

    It 'reads a store again that was changed and changed back' {
        Initialize-PasswordStore
        Get-StrongboxSecret -Name tools.One | Should -BeExactly '1'
        # SecretStore's own watcher loaded the state in between, and the file holds its old bytes again.
        InModuleScope Strongbox { $script:FakeHeld = ConvertTo-StrongboxWire @{ 'tools.Gone' = @{ value = '2'; metadata = @{} } } }
        [System.IO.File]::SetLastWriteTimeUtc((Join-Path $env:FAKE_STORE 'storefile'), [datetime]::UtcNow.AddSeconds(5))
        Get-StrongboxSecret -Name tools.Gone -Optional | Should -BeNullOrEmpty
        Get-StrongboxSecret -Name tools.One | Should -BeExactly '1'
    }

    It 'opens an unchanged store once' {
        Initialize-PasswordStore
        Remove-Item -LiteralPath (Join-Path $env:FAKE_STORE_ORDERS 'unlocks')
        1..3 | ForEach-Object { Get-StrongboxSecret -Name tools.One | Should -BeExactly '1' }
        @(Get-Content -LiteralPath (Join-Path $env:FAKE_STORE_ORDERS 'unlocks')).Count | Should -Be 1
    }

    It 'waits when the store file is being replaced while the vault is open' {
        Initialize-PasswordStore
        Get-StrongboxSecret -Name tools.One | Should -BeExactly '1'
        $names = (Get-ChildItem -LiteralPath $env:FAKE_STORE).Name
        InModuleScope Strongbox {
            $script:WholeFile = [System.IO.File]::ReadAllBytes((Join-Path $env:FAKE_STORE 'storefile'))
            [System.IO.File]::WriteAllBytes((Join-Path $env:FAKE_STORE 'storefile'), $script:WholeFile[0..20])
            Mock Start-Sleep { [System.IO.File]::WriteAllBytes((Join-Path $env:FAKE_STORE 'storefile'), $script:WholeFile) }
            Get-StrongboxSecret -Name tools.One | Should -BeExactly '1'
            Should -Invoke Start-Sleep -Times 1 -Exactly
        }
        (Get-ChildItem -LiteralPath $env:FAKE_STORE).Name | Should -Be $names
    }

    It 'does nothing for a store without a password, and does not look for one' {
        InModuleScope Strongbox {
            Mock Read-StrongboxLocalSecret { throw 'It looked.' }
            Write-FakeStore @{ 'tools.One' = @{ value = '1'; metadata = @{} } }
            Open-StrongboxVault | Should -BeNullOrEmpty
        }
        Join-Path $env:FAKE_STORE_ORDERS 'unlocks' | Should -Not -Exist
    }

    It 'never writes, moves or copies a store file when the password is <Password> and the store is <State>' -ForEach $refusals {
        Initialize-PasswordStore
        $file = Join-Path $env:FAKE_STORE 'storefile'
        switch ($State) {
            'cut off' { [System.IO.File]::WriteAllBytes($file, [System.IO.File]::ReadAllBytes($file)[0..70]) }
            'without its store file' { Remove-Item -LiteralPath $file }
            'without its key file' { Remove-Item -LiteralPath (Join-Path $env:FAKE_STORE 'storeaux') }
        }
        switch ($Password) {
            'moved away' { Remove-Item -LiteralPath (Get-KeptFile) }
            'another one' { Save-KeptPassword 'made-up-wrong' }
            'damaged' { [System.IO.File]::WriteAllBytes((Get-KeptFile), [byte[]]@()) }
        }
        $before = Get-Snapshot $env:FAKE_STORE

        $failures = @(
            Get-Failure { InModuleScope Strongbox { Open-StrongboxStore } }
            Get-Failure { Get-StrongboxSecret -Name tools.One }
        )
        foreach ($failure in $failures) {
            $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxVaultLocked*'
            "$failure" | Should -Not -Match $absentWords
            "$failure" | Should -Not -Match 'made-up'
            $failure.Exception.GetBaseException().Message | Should -Not -Match $absentWords
        }
        Get-Snapshot $env:FAKE_STORE | Should -BeExactly $before
    }

    It 'tells a refused password through a save too, which changes nothing' {
        Initialize-PasswordStore
        Save-KeptPassword 'made-up-wrong'
        $before = Get-Snapshot $env:FAKE_STORE
        $failure = Get-Failure { InModuleScope Strongbox { Invoke-StrongboxVaultChange -Changes @{ Action = 'set'; InternalName = 'tools.Two'; Value = 'hidden-two' } } }
        "$failure" | Should -BeLike "*'tools.Two' was not saved*did not open*refused*"
        "$failure" | Should -Not -Match "$absentWords|hidden|made-up"
        Get-Snapshot $env:FAKE_STORE | Should -BeExactly $before
    }

    It 'puts the last good copy back when the password is right and the store is <State>' -ForEach @(
        @{ State = 'cut off' }
        @{ State = 'without its store file' }
    ) {
        Initialize-PasswordStore
        $file = Join-Path $env:FAKE_STORE 'storefile'
        if ($State -eq 'cut off') { [System.IO.File]::WriteAllBytes($file, [System.IO.File]::ReadAllBytes($file)[0..70]) }
        else { Remove-Item -LiteralPath $file }
        InModuleScope Strongbox {
            Open-StrongboxStore
            (Read-FakeStore)['tools.One'].value | Should -BeExactly '1'
        }
    }

    It 'puts no older copy back when the password was changed since that copy' {
        Initialize-PasswordStore
        InModuleScope Strongbox {
            $script:FakePassword = 'made-up-new'
            Write-FakeStore @{ 'tools.One' = @{ value = 'newer'; metadata = @{} } }
            $script:FakePassword = ''
        }
        [System.IO.File]::SetLastWriteTimeUtc((Join-Path $env:FAKE_STORE 'storeconfig'), [datetime]::UtcNow.AddSeconds(5))
        $before = Get-Snapshot $env:FAKE_STORE
        (Get-Failure { InModuleScope Strongbox { Open-StrongboxStore } }).FullyQualifiedErrorId | Should -BeLike 'StrongboxVaultLocked*'
        Get-Snapshot $env:FAKE_STORE | Should -BeExactly $before
    }

    It 'makes no store in place of one whose <Gone> is gone' -ForEach @(
        @{ Gone = 'storefile' }
        @{ Gone = 'storeconfig' }
    ) {
        Initialize-PasswordStore
        Remove-Item -LiteralPath (Join-Path $env:FAKE_STORE_ORDERS 'unlocks')
        Remove-Item -LiteralPath (Join-Path $env:FAKE_STORE $Gone)
        $before = Get-Snapshot $env:FAKE_STORE
        InModuleScope Strongbox { { Unlock-StrongboxStore -Password (ConvertTo-StrongboxPassword 'made-up-right') } | Should -Throw '*has no *' }
        Get-Snapshot $env:FAKE_STORE | Should -BeExactly $before
        Join-Path $env:FAKE_STORE_ORDERS 'unlocks' | Should -Not -Exist
    }
}

Describe 'New-StrongboxLinuxStore' {
    BeforeEach {
        Initialize-Folder
        Close-Store
        $savedManifest = $env:STRONGBOX_MANIFEST
        $env:STRONGBOX_MANIFEST = Join-Path $env:STRONGBOX_HOME 'manifest.json'
        $resets = Join-Path $env:FAKE_STORE_ORDERS 'resets'
        $marker = Join-Path $env:STRONGBOX_HOME 'making-store'
        function New-Store { InModuleScope Strongbox { New-StrongboxLinuxStore } }
    }
    AfterEach { $env:STRONGBOX_MANIFEST = $savedManifest }

    It 'makes a store without a password and lets nobody be asked' {
        New-Store | Should -BeExactly 'none'
        Get-Content -LiteralPath $resets | Should -Be 'Authentication=None Interaction=None Force=True'
        Join-Path $env:FAKE_STORE 'storefile' | Should -Exist
        $marker | Should -Not -Exist
        New-Store | Should -BeExactly 'exists'
        @(Get-Content -LiteralPath $resets).Count | Should -Be 1
    }

    It 'makes one store and one password when two processes start at once' {
        if (-not $IsWindows) { Set-ItResult -Skipped -Because 'the block with the real store does this on Linux' }
        foreach ($order in 'seals', 'slow-seal') { Set-Content -LiteralPath (Join-Path $env:FAKE_STORE_ORDERS $order) -Value '' }
        $script = Join-Path $env:FAKE_STORE_ORDERS 'make.ps1'
        Set-Content -LiteralPath $script -Value "& (Import-Module '$repoCopy/Strongbox/Strongbox.psd1' -PassThru -DisableNameChecking) { New-StrongboxLinuxStore }"
        $run = { param($Name) Start-Process (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-File', "`"$script`"" -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $env:FAKE_STORE_ORDERS $Name) }
        $slow = & $run 'slow'
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path (Join-Path $env:FAKE_STORE_ORDERS 'sealing')) -and $clock.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 50 }
        $fast = & $run 'fast'
        $slow.WaitForExit(); $fast.WaitForExit()

        Get-Content -LiteralPath (Join-Path $env:FAKE_STORE_ORDERS 'slow') | Should -BeExactly 'password'
        Get-Content -LiteralPath (Join-Path $env:FAKE_STORE_ORDERS 'fast') | Should -BeExactly 'exists'
        Get-Content -LiteralPath $resets | Should -Be 'Authentication=Password Interaction=None Password=System.Security.SecureString PasswordTimeout=-1 Force=True'
        InModuleScope Strongbox { { Open-StrongboxVault } | Should -Not -Throw }
    }

    It 'resets nothing where there is <Left>' -ForEach @(
        @{ Left = 'storefile'; Exists = $true }
        @{ Left = 'last-good-copy'; Exists = $true }
        @{ Left = 'storeaux' }
        @{ Left = 'kept-20260101T000000000Z-storefile' }
        @{ Left = 'manifest.json' }
    ) {
        # Not even when an earlier making was stopped.
        Set-Content -LiteralPath $marker -Value $env:FAKE_STORE -NoNewline
        $path = Join-Path ($Left -eq 'manifest.json' ? $env:STRONGBOX_HOME : $env:FAKE_STORE) $Left
        Set-Content -LiteralPath $path -Value 'made up'
        if ($Exists) { New-Store | Should -BeExactly 'exists' }
        else { { New-Store } | Should -Throw "*No new secret store was made*$Left*move these files away*" }
        $resets | Should -Not -Exist
        Get-Content -LiteralPath $path | Should -BeExactly 'made up'
    }

    It 'goes on after a stop that left empty files' {
        Set-Content -LiteralPath (Join-Path $env:FAKE_STORE_ORDERS 'stop-in-reset') -Value ''
        { New-Store } | Should -Throw '*without an answer*'
        (Get-Item -LiteralPath (Join-Path $env:FAKE_STORE 'storefile')).Length | Should -Be 0
        New-Store | Should -BeExactly 'none'
        $marker | Should -Not -Exist
        (Get-Item -LiteralPath (Join-Path $env:FAKE_STORE 'storefile')).Length | Should -BeGreaterThan 0
    }

    It 'takes no empty file for its own <Case>' -ForEach @(
        @{ Case = 'without the marker'; Marked = '' }
        @{ Case = 'when the marker names another store'; Marked = '/made/up' }
    ) {
        if ($Marked) { Set-Content -LiteralPath $marker -Value $Marked -NoNewline }
        $path = Join-Path $env:FAKE_STORE 'storeaux'
        [System.IO.File]::WriteAllText($path, '')
        { New-Store } | Should -Throw '*No new secret store was made*storeaux*'
        $resets | Should -Not -Exist
        $path | Should -Exist
    }

    It 'is the only code of Strongbox that resets a store, in no function' {
        $files = @(Get-ChildItem -LiteralPath $repoRoot -File -Filter '*.ps1') +
            @('Strongbox', 'bin', 'ui', 'server' | ForEach-Object { Get-ChildItem -LiteralPath (Join-Path $repoRoot $_) -Recurse -File -Filter '*.ps1' })
        $found = @(foreach ($file in $files) {
                $tree = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
                foreach ($call in $tree.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] -and $args[0].GetCommandName() -eq 'Reset-SecretStore' }, $true)) {
                    for ($around = $call.Parent; $around -and $around -isnot [System.Management.Automation.Language.FunctionDefinitionAst]; $around = $around.Parent) { }
                    "$($file.Name)$($around ? " in $($around.Name)" : '')"
                }
            })
        $found | Should -Be 'Resolve-StrongboxVault.ps1'
    }

    It 'resets nothing in a process that was not started for it' {
        { & (Join-Path $repoCopy 'Strongbox' 'Private' 'Resolve-StrongboxVault.ps1') -MakeStore } | Should -Throw '*process of its own*'
        $resets | Should -Not -Exist
    }
}

Describe 'Test-StrongboxStoreNeedsPassword' {
    It 'says no on Windows without a look at the store' {
        if (-not $IsWindows) { Set-ItResult -Skipped -Because 'a store on Linux can have a password' }
        # Outside the module, where the stand-in hides this function.
        . (Join-Path $repoRoot 'Strongbox' 'Private' 'Resolve-StrongboxVault.ps1')
        function Get-StrongboxStoreFolder { throw 'It looked for the store.' }
        function Import-Module { throw 'It loaded SecretStore.' }
        Test-StrongboxStoreNeedsPassword | Should -BeFalse
    }
}

Describe 'Test-StrongboxCopyPassword' {
    It 'knows the password of a store file as SecretStore 1.0.6 writes it' {
        # Outside the module, where the stand-in hides this function.
        . (Join-Path $repoRoot 'Strongbox' 'Private' 'Resolve-StrongboxVault.ps1')
        $salt = [byte[]](154, 146, 58, 204, 7, 124, 237, 132, 248, 95, 158, 243, 108, 235, 163, 103, 148, 95, 205, 190, 109, 184, 116, 92, 155, 12, 6, 99, 0, 91, 54, 250)
        $derive = [System.Security.Cryptography.Rfc2898DeriveBytes]::new([System.Text.Encoding]::Unicode.GetBytes('made-up'), $salt, 1000, [System.Security.Cryptography.HashAlgorithmName]::SHA1)
        $body = [byte[]](1..200)
        $hash = [System.Security.Cryptography.HMACSHA256]::new($derive.GetBytes(64)).ComputeHash($body)
        $file = [byte[]]([System.BitConverter]::GetBytes(32) + $hash + $body)

        Test-StrongboxCopyPassword -Copy @{ storefile = $file } -Password (ConvertTo-StrongboxPassword 'made-up') | Should -BeTrue
        Test-StrongboxCopyPassword -Copy @{ storefile = $file } -Password (ConvertTo-StrongboxPassword 'made-uP') | Should -BeFalse
        Test-StrongboxCopyPassword -Copy @{ storefile = [byte[]]$file[0..150] } -Password (ConvertTo-StrongboxPassword 'made-up') | Should -BeFalse
        Test-StrongboxCopyPassword -Copy @{ storefile = [byte[]]$file[0..20] } -Password (ConvertTo-StrongboxPassword 'made-up') | Should -BeFalse
    }
}

Describe 'Register-StrongboxVault.ps1 on a device that seals no password' {
    BeforeAll {
        # Functions of this scope hide the cmdlets from the script and note each call.
        function Add-Call([string] $Name, $Bound) {
            $calls.Add("$Name$(($Bound.Keys | Sort-Object | ForEach-Object { " -$_ $($Bound[$_] -is [hashtable] ? "Owner=$($Bound[$_].Owner)" : $Bound[$_])" }) -join '')")
        }
        function Get-SecretVault { [CmdletBinding()] param($Name) if ($Name) { Add-Call 'Get-SecretVault' $PSBoundParameters }; if ($registered) { [pscustomobject]@{ Name = 'Strongbox'; ModuleName = 'made up'; IsDefault = $true } } }
        function Register-SecretVault { [CmdletBinding()] param($Name, $ModuleName) Add-Call 'Register-SecretVault' $PSBoundParameters }
        function Set-SecretStoreConfiguration { [CmdletBinding()] param($Authentication, $Interaction, $Password, $PasswordTimeout, [switch] $Confirm) Add-Call 'Set-SecretStoreConfiguration' $PSBoundParameters }
        function Get-SecretInfo { [CmdletBinding()] param($Name, $Vault) Add-Call 'Get-SecretInfo' $PSBoundParameters }
        function Set-Secret { [CmdletBinding()] param($Name, $Secret, $Vault) Add-Call 'Set-Secret' $PSBoundParameters }
        function Set-SecretInfo { [CmdletBinding()] param($Name, $Vault, $Metadata) Add-Call 'Set-SecretInfo' $PSBoundParameters }

        function Invoke-Registration {
            foreach ($name in 'Get-SecretVault', 'Register-SecretVault', 'Set-SecretStoreConfiguration', 'Get-SecretInfo', 'Set-Secret', 'Set-SecretInfo') {
                (Get-Command $name).CommandType | Should -Be 'Function' -Because 'a real store must stay out of reach'
            }
            # In this process, where the functions above stand in for the vault.
            & (Join-Path $repoCopy 'Register-StrongboxVault.ps1') -InFreshProcess 6>&1 | Out-Null
        }
    }
    BeforeEach {
        Initialize-Folder
        Close-Store
        $calls = [System.Collections.Generic.List[string]]::new()
        $registered = $false
        # Linux finds no systemd-creds here.
        $env:PATH = $TestDrive
    }
    AfterEach { $env:PATH = $savedEnvironment.PATH }

    It 'makes a new store on Windows with these calls' {
        if (-not $IsWindows) { Set-ItResult -Skipped -Because 'Linux makes its store with New-StrongboxLinuxStore' }
        Invoke-Registration
        $calls | Should -Be @(
            'Get-SecretVault -ErrorAction SilentlyContinue -Name Strongbox'
            'Register-SecretVault -ModuleName Microsoft.PowerShell.SecretStore -Name Strongbox'
            'Set-SecretStoreConfiguration -Authentication None -Confirm False -ErrorAction Stop -Interaction None'
            'Get-SecretInfo -ErrorAction SilentlyContinue -Name tools.StrongboxSelfTest -Vault Strongbox'
            'Set-Secret -Name tools.StrongboxSelfTest -Secret THIS IS A SAFE TEST VALUE - NOT A REAL SECRET -Vault Strongbox'
            'Set-SecretInfo -ErrorAction SilentlyContinue -Metadata Owner=tools -Name tools.StrongboxSelfTest -Vault Strongbox'
        )
    }

    It 'configures no store that exists, whether the vault is registered (<Known>) or not' -ForEach @(
        @{ Known = $true }
        @{ Known = $false }
    ) {
        $registered = $Known
        InModuleScope Strongbox { Write-FakeStore @{} }
        Invoke-Registration
        $calls | Should -Not -BeLike 'Set-SecretStoreConfiguration*'
        @($calls | Where-Object { $_ -like 'Register-SecretVault*' }).Count | Should -Be ($Known ? 0 : 1)
    }

    It 'configures no store with a password, and adds the self-test secret through the helper' {
        $registered = $true
        Initialize-PasswordStore
        Invoke-Registration
        Invoke-Registration
        $calls | Should -Not -BeLike 'Set-*'
        $env:PATH = $savedEnvironment.PATH
        Get-StrongboxSecret -Name tools.StrongboxSelfTest | Should -BeLike 'THIS IS A SAFE TEST VALUE*'
        Get-StrongboxSecret -Name tools.One | Should -BeExactly '1'
    }
}

Describe 'A real store on Linux' {
    BeforeAll {
        if ($IsLinux) {
            $linuxRoot = "/tmp/strongbox-open-$([guid]::NewGuid().ToString('N'))"
            $stubs = "$linuxRoot/stubs"
            New-Item -ItemType Directory -Path $stubs, "$linuxRoot/empty" | Out-Null
            $pwsh = (Get-Process -Id $PID).Path

            function New-Home {
                $folder = "$linuxRoot/$([guid]::NewGuid().ToString('N'))"
                [System.IO.Directory]::CreateDirectory($folder, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute') | Out-Null
                $folder
            }
            function Invoke-Fresh([string] $HomeFolder, [string] $Code, [string] $Path = $linuxPath) {
                # A new process with nobody present: its input is closed, and one that waits for a person is killed.
                $script = "$linuxRoot/$([guid]::NewGuid().ToString('N')).ps1"
                Set-Content -LiteralPath $script -Value @(
                    'param($Repo)', '$ErrorActionPreference = "Stop"'
                    'if (-not $IsLinux -or -not $env:HOME.StartsWith("/tmp/strongbox-open-") -or $HOME -ne $env:HOME -or -not $env:STRONGBOX_HOME.StartsWith($env:HOME)) { throw "HOME is no folder of this test." }'
                    'Import-Module (Join-Path $Repo "Strongbox/Strongbox.psd1") -DisableNameChecking', $Code)
                $start = [System.Diagnostics.ProcessStartInfo]::new($pwsh)
                foreach ($argument in '-NoProfile', '-File', $script, $repoRoot) { $start.ArgumentList.Add($argument) }
                $start.WorkingDirectory = $HomeFolder
                $start.UseShellExecute = $false
                $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
                $start.Environment['HOME'] = $HomeFolder
                $start.Environment['STRONGBOX_HOME'] = "$HomeFolder/.strongbox"
                $start.Environment['STRONGBOX_MANIFEST'] = "$HomeFolder/manifest.json"
                $start.Environment['PSModulePath'] = $env:PSModulePath
                $start.Environment['PATH'] = $Path
                $start.Environment['NO_COLOR'] = '1'
                foreach ($name in 'XDG_DATA_HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME') { $start.Environment.Remove($name) | Out-Null }
                $process = [System.Diagnostics.Process]::Start($start)
                $process.StandardInput.Close()
                $output, $errors = $process.StandardOutput.ReadToEndAsync(), $process.StandardError.ReadToEndAsync()
                if (-not $process.WaitForExit(180000)) { $process.Kill($true); throw "It waited for a person. $($output.Result) $($errors.Result)" }
                $process.WaitForExit()
                [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $output.Result.Trim(); Errors = $errors.Result -replace '\s+', ' ' }
            }
            function Invoke-Good([string] $HomeFolder, [string] $Code, [string] $Path = $linuxPath) {
                $result = Invoke-Fresh $HomeFolder $Code $Path
                $result.ExitCode | Should -Be 0 -Because "$($result.Output) $($result.Errors)"
                $result.Output
            }
            function Get-StoreFolder([string] $HomeFolder) { "$HomeFolder/.secretmanagement/localstore" }
            # Lets the code of a test speak to the module without its private names.
            $tell = 'try { & (Get-Module Strongbox) { DO } 3>$null | Out-Null; "went through" } catch { "$($_.FullyQualifiedErrorId)|$_" }'
            $readSelfTest = 'Get-StrongboxSecret -Name tools.StrongboxSelfTest'

            # Seals with nothing but the name, for a runner where systemd-creds --user does not work. The name is
            # coded, because Invoke-StrongboxTool refuses an argument that stands in the input.
            [System.IO.File]::WriteAllText("$stubs/systemd-creds", @'
#!/bin/sh
case "$1" in
  --help) echo '     --user   made up' ;;
  encrypt) printf %s "$3" | base64; base64 ;;
  decrypt) read -r name; [ "$name" = "$(printf %s "$3" | base64)" ] || exit 1; base64 -d ;;
esac
'@.Replace("`r", ''))
            [System.IO.File]::SetUnixFileMode("$stubs/systemd-creds", [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
            $linuxPath = $env:PATH
            $sealing = Invoke-Good (New-Home) '(& (Get-Module Strongbox) { Get-StrongboxSealing }).State'
            if ($sealing -ne 'works') { $linuxPath = "${stubs}:$env:PATH" }
            Write-Host "Sealing on this runner: $sealing"

            $vaultHome = New-Home
            $registration = Invoke-Good $vaultHome '& (Join-Path $Repo "Register-StrongboxVault.ps1") 6>&1 | Out-String'
        }
    }
    BeforeEach {
        if (-not $IsLinux) { Set-ItResult -Skipped -Because 'a real store is opened on Linux only, in a HOME of its own' }
    }
    AfterAll {
        if ($IsLinux -and $linuxRoot) { Remove-Item -LiteralPath $linuxRoot -Recurse -Force }
    }

    It 'gets a random password at registration, sealed and never shown' {
        Join-Path $vaultHome '.strongbox/local/vault-password.cred' | Should -Exist
        Join-Path $vaultHome '.strongbox/local/vault-password.plain' | Should -Not -Exist
        $password = Invoke-Good $vaultHome '[Text.Encoding]::UTF8.GetString((& (Get-Module Strongbox) { Read-StrongboxLocalSecret -Name vault-password }))'
        $password.Length | Should -Be 48
        $registration.Contains($password) | Should -BeFalse
        $settings = Invoke-Good $vaultHome '& (Get-Module Strongbox) { Open-StrongboxVault }; $c = Get-SecretStoreConfiguration; "$($c.Authentication) $($c.Interaction) $($c.PasswordTimeout)"'
        $settings | Should -Be 'Password None -1'
    }

    It 'opens in a fresh process with nobody present' {
        Invoke-Good $vaultHome $readSelfTest | Should -BeExactly 'THIS IS A SAFE TEST VALUE - NOT A REAL SECRET'
    }

    It 'saves and removes a secret' {
        Invoke-Good $vaultHome 'Set-StrongboxSecret -Name tools.Made -Value "made-up-1" | Out-Null; Get-StrongboxSecret -Name tools.Made' | Should -BeExactly 'made-up-1'
        Invoke-Good $vaultHome 'Get-StrongboxSecret -Name tools.Made' | Should -BeExactly 'made-up-1'
        Invoke-Good $vaultHome 'Remove-StrongboxSecret -Name tools.Made' | Out-Null
        Invoke-Good $vaultHome '"[$(Get-StrongboxSecret -Name tools.Made -Optional)]"' | Should -BeExactly '[]'
        Invoke-Good $vaultHome $tell.Replace('DO', 'Invoke-StrongboxVaultChange -Changes @{ Action = "set"; InternalName = "tools.Made"; Value = "2" }; Invoke-StrongboxVaultChange -Changes @{ Action = "remove"; InternalName = "tools.Made" }') | Should -Be 'went through'
    }

    It 'sees in an open process what another process stored, changed and removed' {
        Invoke-Good $vaultHome @'
$other = {
    param($Do)
    $told = & (Get-Process -Id $PID).Path -NoProfile -Command "`$ErrorActionPreference = 'Stop'; Import-Module '$Repo/Strongbox/Strongbox.psd1' -DisableNameChecking; $Do" 2>&1
    if ($LASTEXITCODE) { throw "$told" }
}
Get-StrongboxSecret -Name tools.StrongboxSelfTest | Out-Null
& $other 'Set-StrongboxSecret -Name tools.Other -Value made-up-1'
$seen = @(Get-StrongboxSecret -Name tools.Other)
& $other 'Set-StrongboxSecret -Name tools.Other -Value made-up-2'
$seen += Get-StrongboxSecret -Name tools.Other
& $other 'Remove-StrongboxSecret -Name tools.Other'
$seen += "[$(Get-StrongboxSecret -Name tools.Other -Optional)]"
$seen -join ' '
'@ | Should -BeExactly 'made-up-1 made-up-2 []'
    }

    It 'can be read by an open process while its file is being replaced' {
        Invoke-Good $vaultHome @'
Get-StrongboxSecret -Name tools.StrongboxSelfTest | Out-Null
$file = "$HOME/.secretmanagement/localstore/storefile"
Copy-Item -LiteralPath $file -Destination "$HOME/whole"
[IO.File]::WriteAllBytes($file, [IO.File]::ReadAllBytes($file)[0..20])
$copying = Start-Process sh -ArgumentList '-c', "`"sleep 0.4; cat $HOME/whole > $file`"" -PassThru
Get-StrongboxSecret -Name tools.StrongboxSelfTest
$copying.WaitForExit()
'@ | Should -BeExactly 'THIS IS A SAFE TEST VALUE - NOT A REAL SECRET'
        Get-ChildItem -LiteralPath (Get-StoreFolder $vaultHome) -Filter 'before-repair-*' | Should -BeNullOrEmpty
    }

    It 'can be read by an open process while another one saves again and again' {
        Invoke-Good $vaultHome @'
$code = "`$ErrorActionPreference = 'Stop'; Import-Module '$Repo/Strongbox/Strongbox.psd1' -DisableNameChecking; 1..5 | ForEach-Object { Set-StrongboxSecret -Name tools.Busy -Value made-up-`$_ }; Remove-StrongboxSecret -Name tools.Busy"
$coded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
$saving = Start-Process (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-EncodedCommand', $coded -PassThru
$reads = 0
while (-not $saving.HasExited) {
    if ((Get-StrongboxSecret -Name tools.StrongboxSelfTest) -notlike 'THIS IS A SAFE*') { throw 'It read something else.' }
    $reads++
}
if ($saving.ExitCode) { throw 'The other process failed.' }
$reads -gt 5
'@ | Should -Be 'True'
    }

    It 'stays as it is, with a clear error and no prompt, when the sealed password is <State>' -ForEach @(
        @{ State = 'moved away' }
        @{ State = 'another one' }
        @{ State = 'damaged' }
    ) {
        $kept = Join-Path $vaultHome '.strongbox/local/vault-password.cred'
        $aside = "$linuxRoot/aside"
        Move-Item -LiteralPath $kept -Destination $aside
        try {
            if ($State -eq 'another one') {
                Invoke-Good $vaultHome '& (Get-Module Strongbox) { Save-StrongboxLocalSecret -Name vault-password -Bytes ([Text.Encoding]::UTF8.GetBytes("made-up-wrong")) }' | Out-Null
            }
            if ($State -eq 'damaged') { [System.IO.File]::WriteAllText($kept, 'x') }
            $before = Get-Snapshot (Get-StoreFolder $vaultHome)
            foreach ($do in 'Get-StrongboxSecret -Name tools.StrongboxSelfTest', 'Open-StrongboxStore') {
                $told = Invoke-Good $vaultHome $tell.Replace('DO', $do)
                $told | Should -BeLike 'StrongboxVaultLocked*'
                $told | Should -Not -Match $absentWords
            }
            $told = Invoke-Good $vaultHome $tell.Replace('DO', 'Set-StrongboxSecret -Name tools.Made -Value "hidden-one"')
            $told | Should -BeLike 'StrongboxVaultLocked*did not open*'
            $told | Should -Not -Match "$absentWords|hidden"
            Get-Snapshot (Get-StoreFolder $vaultHome) | Should -BeExactly $before
        } finally {
            Move-Item -LiteralPath $aside -Destination $kept -Force
        }
        Invoke-Good $vaultHome $readSelfTest | Should -BeLike 'THIS IS A SAFE TEST VALUE*'
    }

    It 'keeps its settings when it is registered again' {
        # The first run brings the last good copy up to date, which a removal leaves behind.
        Invoke-Good $vaultHome '& (Join-Path $Repo "Register-StrongboxVault.ps1") 6>&1 | Out-Null'
        $before = Get-Snapshot (Get-StoreFolder $vaultHome)
        Invoke-Good $vaultHome '& (Join-Path $Repo "Register-StrongboxVault.ps1") 6>&1 | Out-String' | Should -BeLike '*keeps its settings*already exists*'
        Get-Snapshot (Get-StoreFolder $vaultHome) | Should -BeExactly $before
    }

    It 'without a password keeps its settings when it is registered again on a device that seals' {
        $plainHome = New-Home
        Invoke-Good $plainHome '& (Join-Path $Repo "Register-StrongboxVault.ps1") 6>&1 | Out-String' "$linuxRoot/empty" | Should -BeLike '*cannot seal a password*'
        $settings = Join-Path (Get-StoreFolder $plainHome) 'storeconfig'
        $before = (Get-FileHash -LiteralPath $settings).Hash, (Get-Item -LiteralPath $settings).LastWriteTimeUtc.Ticks
        Invoke-Good $plainHome '& (Join-Path $Repo "Register-StrongboxVault.ps1") 6>&1 | Out-String' | Out-Null
        (Get-FileHash -LiteralPath $settings).Hash, (Get-Item -LiteralPath $settings).LastWriteTimeUtc.Ticks | Should -Be $before
        Join-Path $plainHome '.strongbox/local/vault-password.cred' | Should -Not -Exist
        Invoke-Good $plainHome $readSelfTest | Should -BeLike 'THIS IS A SAFE TEST VALUE*'
    }

    It 'is repaired from the last good copy when it is cut off and the password is right' {
        $file = Join-Path (Get-StoreFolder $vaultHome) 'storefile'
        Invoke-Good $vaultHome $tell.Replace('DO', 'Open-StrongboxStore') | Should -Be 'went through'
        [System.IO.File]::WriteAllBytes($file, [System.IO.File]::ReadAllBytes($file)[0..99])
        Invoke-Good $vaultHome $tell.Replace('DO', 'Open-StrongboxStore') | Should -Be 'went through'
        Invoke-Good $vaultHome $readSelfTest | Should -BeLike 'THIS IS A SAFE TEST VALUE*'
        Get-ChildItem -LiteralPath (Get-StoreFolder $vaultHome) -Filter 'before-repair-*' | Should -Not -BeNullOrEmpty
    }

    It 'resets no store that this process opened under another HOME' {
        $live = New-Home
        Invoke-Good $live '& (Join-Path $Repo "Register-StrongboxVault.ps1") 6>&1 | Out-Null'
        $trial = New-Home
        $before = Get-Snapshot (Get-StoreFolder $live)
        Invoke-Good $live @"
Get-StrongboxSecret -Name tools.StrongboxSelfTest | Out-Null
`$env:HOME = '$trial'; `$env:STRONGBOX_HOME = '$trial/.strongbox'; `$env:STRONGBOX_MANIFEST = '$trial/manifest.json'
& (Join-Path `$Repo 'Register-StrongboxVault.ps1') 6>&1 | Out-Null
"@ | Out-Null
        Get-Snapshot (Get-StoreFolder $live) | Should -BeExactly $before
        Invoke-Good $live $readSelfTest | Should -BeLike 'THIS IS A SAFE TEST VALUE*'
        Invoke-Good $trial $readSelfTest | Should -BeLike 'THIS IS A SAFE TEST VALUE*'
    }

    It 'opens after two registrations at once' {
        $both = New-Home
        $slow = "$linuxRoot/slow"
        New-Item -ItemType Directory -Path $slow | Out-Null
        [System.IO.File]::WriteAllText("$slow/systemd-creds", @"
#!/bin/sh
if [ "`$1 `$3" = 'encrypt --name=vault-password' ]; then touch '$both/sealing'; sleep 25; fi
exec '$stubs/systemd-creds' "`$@"
"@.Replace("`r", ''))
        [System.IO.File]::SetUnixFileMode("$slow/systemd-creds", [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        $path = "${stubs}:$env:PATH"
        Invoke-Good $both @"
`$run = { param(`$Path) `$env:PATH = `$Path; Start-Process (Get-Process -Id `$PID).Path -ArgumentList '-NoProfile', '-File', "`$Repo/Register-StrongboxVault.ps1" -PassThru }
`$slow = & `$run '${slow}:$path'
while (-not (Test-Path '$both/sealing')) { Start-Sleep -Milliseconds 100 }
`$fast = & `$run '$path'
`$fast.WaitForExit(); `$slow.WaitForExit()
if (`$fast.ExitCode -or `$slow.ExitCode) { throw "One failed: `$(`$fast.ExitCode) `$(`$slow.ExitCode)" }
"@ $path | Out-Null
        Invoke-Good $both $readSelfTest $path | Should -BeLike 'THIS IS A SAFE TEST VALUE*'
    }

    It 'is made after a stop that left empty files' {
        $stopped = New-Home
        $folder = Get-StoreFolder $stopped
        New-Item -ItemType Directory -Path $folder, "$stopped/.strongbox" | Out-Null
        foreach ($file in 'storeaux', 'storefile') { [System.IO.File]::WriteAllText("$folder/$file", '') }
        [System.IO.File]::WriteAllText("$stopped/.strongbox/making-store", $folder)
        Invoke-Good $stopped '& (Join-Path $Repo "Register-StrongboxVault.ps1") 6>&1 | Out-Null'
        Invoke-Good $stopped $readSelfTest | Should -BeLike 'THIS IS A SAFE TEST VALUE*'
        "$stopped/.strongbox/making-store" | Should -Not -Exist
    }

    It 'is not rolled back after a person gave it another password' {
        $otherHome = New-Home
        Invoke-Good $otherHome '& (Join-Path $Repo "Register-StrongboxVault.ps1") 6>&1 | Out-String' | Out-Null
        Invoke-Good $otherHome @'
$old = & (Get-Module Strongbox) { Open-StrongboxVault; Read-StrongboxVaultPassword }
$new = & (Get-Module Strongbox) { ConvertTo-StrongboxPassword 'made-up-new' }
Set-SecretStorePassword -NewPassword $new -Password $old
'@ | Out-Null
        $before = Get-Snapshot (Get-StoreFolder $otherHome)
        Invoke-Good $otherHome $tell.Replace('DO', 'Open-StrongboxStore') | Should -BeLike 'StrongboxVaultLocked*'
        Get-Snapshot (Get-StoreFolder $otherHome) | Should -BeExactly $before
    }
}
