#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $moduleFile = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    $cliScript = (Resolve-Path (Join-Path $PSScriptRoot '..' 'bin' 'strongbox.ps1')).Path
    $savedHome = $env:STRONGBOX_HOME
    $savedPath = $env:PATH
    $savedClaude = $env:CLAUDECODE
    $savedOut = [Console]::Out
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'before-each-test'
    Import-Module $moduleFile -Force

    $clear = "`e[2J`e[3J`e[H"
    # The terminal and the person at it. An answer is a text, or a script block that gets the key read from the screen.
    $terminal = @{ Screen = $null; Answers = $null; Prompts = $null; Seen = $null }

    function ConvertTo-Secure { param([string] $Text) [System.Net.NetworkCredential]::new('', $Text).SecurePassword }
    function Get-ShownKey {
        param([string] $Screen)
        ($Screen.Split("`e")[0]) -replace '\s'
    }
    function Invoke-AtTerminal {
        # Runs the block with the answers and returns Result, Failure, Screen, Seen (the key) and Prompts.
        param([object[]] $Answers, [scriptblock] $Do)
        $terminal.Screen = [System.IO.StringWriter]::new()
        $terminal.Answers = [System.Collections.Generic.Queue[object]]::new($Answers)
        $terminal.Prompts = [System.Collections.Generic.List[string]]::new()
        $terminal.Seen = $null
        $result = $failure = $null
        [Console]::SetOut($terminal.Screen)
        try { $result = & $Do 6>$null } catch { $failure = $_ } finally { [Console]::SetOut($savedOut) }
        [pscustomobject]@{
            Result  = $result; Failure = $failure; Screen = $terminal.Screen.ToString()
            Seen    = $terminal.Seen; Prompts = $terminal.Prompts
        }
    }
    function Add-Key { param([switch] $Replace) InModuleScope Strongbox -Parameters @{ R = $Replace } { param($R) Add-StrongboxRecoveryKey -Replace:$R } }
    function Test-Typed { InModuleScope Strongbox { Test-StrongboxTypedRecoveryKey } }
    function Get-Config { InModuleScope Strongbox { Get-StrongboxBackupConfig } }
    function Get-CheckKey { InModuleScope Strongbox { $bytes = Read-StrongboxLocalSecret 'backup-check-key'; if ($bytes) { [System.Text.Encoding]::UTF8.GetString($bytes) } } }
    function Get-Fingerprint {
        param([string] $PublicKey)
        $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::ASCII.GetBytes($PublicKey))
        [System.Convert]::ToHexString($hash).ToLower().Substring(0, 16)
    }
    function New-TestKey {
        $lines = & age-keygen '-pq=false' 2>$null
        [pscustomobject]@{
            Public  = @($lines -match '^# public key: ')[0] -replace '^# public key: '
            Private = @($lines -match '^AGE-SECRET-KEY-')[0]
        }
    }
    function Find-InFile {
        # The files under the folder that hold the text, as it is or in groups, in UTF-8 or UTF-16.
        param([string] $Folder, [string] $Text)
        $piece = $Text.Substring(20, 24)
        $grouped = @([regex]::Matches($Text, '.{4}').Value)[5..8] -join ' '
        foreach ($file in Get-ChildItem -LiteralPath $Folder -File -Recurse -Force) {
            $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
            foreach ($encoding in [System.Text.Encoding]::UTF8, [System.Text.Encoding]::Unicode) {
                $content = $encoding.GetString($bytes)
                if ($content.Contains($piece, 'OrdinalIgnoreCase') -or $content.Contains($grouped, 'OrdinalIgnoreCase')) { $file.FullName }
            }
        }
    }
    function New-StubFolder {
        # An age-keygen that logs its arguments, gives the first key once and the second one from then on.
        param([object] $First, [object] $Second)
        $folder = Join-Path $TestDrive "stubs-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $folder | Out-Null
        foreach ($name in 'First', 'Second') {
            $key = (Get-Variable $name).Value
            [System.IO.File]::WriteAllText((Join-Path $folder $name), "# created: today`n# public key: $($key.Public)`n$($key.Private)`n")
        }
        if ($IsWindows) {
            Set-Content -LiteralPath (Join-Path $folder 'age-keygen.cmd') -Value @'
@echo off
echo %*>>"%~dp0log"
if not exist "%~dp0First" goto second
type "%~dp0First"
del "%~dp0First"
exit /b 0
:second
type "%~dp0Second"
'@
        } else {
            $file = Join-Path $folder 'age-keygen'
            [System.IO.File]::WriteAllText($file, @'
#!/bin/sh
PATH=/usr/bin:/bin
folder=$(dirname "$0")
echo "$*" >> "$folder/log"
if [ -e "$folder/First" ]; then cat "$folder/First"; rm "$folder/First"; else cat "$folder/Second"; fi
'@.Replace("`r", ''))
            & chmod +x $file
        }
        $folder
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
    $env:PATH = $savedPath
    $env:CLAUDECODE = $savedClaude
    [Console]::SetOut($savedOut)
}

Describe 'The recovery key' {
    BeforeEach {
        $env:PATH = $savedPath
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid())
        Mock -ModuleName Strongbox Read-Host {
            $terminal.Prompts.Add("$Prompt")
            if (-not $AsSecureString) { throw 'What a person types must stay hidden.' }
            if (-not $terminal.Answers.Count) { throw 'Nothing more should be asked here.' }
            # The key as the person copied it, while it was still on the screen.
            if (-not $terminal.Seen) { $terminal.Seen = Get-ShownKey $terminal.Screen.ToString() }
            $answer = $terminal.Answers.Dequeue()
            if ($answer -is [scriptblock]) { $answer = & $answer $terminal.Seen }
            ConvertTo-Secure $answer
        }
        $same = { param($Key) $Key }
        $wrong = { param($Key) $Key.Substring(0, 73) + ($Key[73] -eq 'Q' ? 'P' : 'Q') }
    }

    It 'is shown once in groups of four, wiped, and saved after two right answers' {
        $run = Invoke-AtTerminal '', $same, { param($Key) " $(($Key.ToLower() -replace '(.{4})', '$1 '))`t" } { Add-Key }
        $run.Failure | Should -BeNullOrEmpty

        $run.Seen | Should -MatchExactly '\AAGE-SECRET-KEY-1[0-9A-Z]{58}\z'
        $shown, $rest = $run.Screen -split [regex]::Escape($clear)
        $rest | Should -BeExactly ''
        $words = @($shown -split '\s+' | Where-Object { $_ })
        $words.Count | Should -Be 19
        $words[0..17] | ForEach-Object { $_.Length | Should -Be 4 }
        $run.Prompts.Count | Should -Be 3
        $run.Prompts[1] | Should -Match 'first sheet'
        $run.Prompts[2] | Should -Match 'second sheet'

        $config = Get-Config
        $config.recoveryPublicKey | Should -BeExactly ("$($run.Seen)" | & age-keygen -y)
        $config.checkPublicKey | Should -BeExactly (Get-CheckKey | & age-keygen -y)
        $config.checkPublicKey | Should -Not -BeExactly $config.recoveryPublicKey
        $run.Result.PublicKey | Should -BeExactly $config.recoveryPublicKey
        $run.Result.Fingerprint | Should -BeExactly (Get-Fingerprint $config.recoveryPublicKey)
        $run.Result.Replaced | Should -BeNullOrEmpty
    }

    It 'asks again after a wrong answer, shows nothing more, and saves once' {
        Mock -ModuleName Strongbox Save-StrongboxRecoveryPublicKey { 'saved' }
        $run = Invoke-AtTerminal '', $wrong, '', $same, $wrong, $same { Add-Key }
        $run.Failure | Should -BeNullOrEmpty
        $run.Result | Should -BeExactly 'saved'
        ($run.Prompts | Select-Object -Skip 1) -replace '^.* (first|second) .*$', '$1' -join ' ' | Should -Be 'first first first second second'
        $run.Screen | Should -BeLike "*$($clear.Replace('[', '`['))"
        Should -Invoke -ModuleName Strongbox Save-StrongboxRecoveryPublicKey -Times 1 -Exactly
    }

    It 'is not saved after "stop" <Case>' -ForEach @(
        @{ Case = 'on the screen with the key'; Answers = { , @('stop') } }
        @{ Case = 'at the first sheet'; Answers = { , @('', ' Stop ') } }
        @{ Case = 'after one right and one wrong answer'; Answers = { , @('', $same, $wrong, 'stop') } }
    ) {
        $run = Invoke-AtTerminal (& $Answers) { Add-Key }
        $run.Failure | Should -BeNullOrEmpty
        $run.Result | Should -BeNullOrEmpty
        $run.Screen.EndsWith($clear) | Should -BeTrue
        (Get-Config).recoveryPublicKey | Should -BeNullOrEmpty
        Get-CheckKey | Should -BeNullOrEmpty
    }

    It 'opens a backup made afterwards, with the key as it was typed' {
        $run = Invoke-AtTerminal '', $same, $same { Add-Key }
        $file = Join-Path $TestDrive "strongbox-$([guid]::NewGuid()).age"
        $made = "made-up-$([guid]::NewGuid())"
        $config = Get-Config
        InModuleScope Strongbox -Parameters @{ File = $file; Made = $made; Keys = $config.recoveryPublicKey, $config.checkPublicKey } {
            param($File, $Made, $Keys)
            Write-StrongboxBackupFile -Path $File -Recipients $Keys -Entries @(@{ newName = 'a.B'; value = $Made })
        }
        foreach ($key in $run.Seen, (Get-CheckKey)) {
            $backup = InModuleScope Strongbox -Parameters @{ File = $file; Key = (ConvertTo-Secure $key) } { param($File, $Key) Read-StrongboxBackupFile -Path $File -Key $Key }
            $backup.Entries[0].value | Should -BeExactly $made
        }
    }

    It 'leaves its private half in no file, argument, transcript or error when <Case>' -ForEach @(
        @{ Case = 'it is saved'; Answers = { , @('', $wrong, $same, $same) }; Fails = $false }
        @{ Case = 'saving fails'; Answers = { , @('', $same, $same) }; Fails = $true }
    ) {
        $first = New-TestKey
        $stubs = New-StubFolder -First $first -Second (New-TestKey)
        $env:PATH = $stubs
        if ($Fails) { Mock -ModuleName Strongbox Move-StrongboxManifestFile { throw 'the disk is full' } }
        $transcript = Join-Path $TestDrive "transcript-$([guid]::NewGuid()).txt"
        $Error.Clear()
        Start-Transcript -LiteralPath $transcript | Out-Null
        try { $run = Invoke-AtTerminal (& $Answers) { Add-Key } } finally { Stop-Transcript | Out-Null }

        $run.Seen | Should -BeExactly $first.Private
        [bool]$run.Failure | Should -Be $Fails
        Find-InFile $TestDrive $first.Private | Should -BeNullOrEmpty
        (Get-Content -LiteralPath (Join-Path $stubs 'log')) -replace '"' | Should -BeExactly '-pq=false', '-pq=false'
        "$($Error | ForEach-Object { $_ | Format-List * -Force | Out-String -Width 1000 })".Contains($first.Private.Substring(20, 24)) | Should -BeFalse
        [Environment]::GetEnvironmentVariables().Values -match $first.Private | Should -BeNullOrEmpty
    }

    It 'is wiped and saved nowhere after Ctrl+C while <Case>' -ForEach @(
        @{ Case = 'it is shown'; Answered = 0 }
        @{ Case = 'the second sheet is asked for'; Answered = 2 }
    ) {
        # Ctrl+C stops a pipeline the way Stop does.
        $first = New-TestKey
        $env:PATH = New-StubFolder -First $first -Second (New-TestKey)
        $shared = [hashtable]::Synchronized(@{ Left = $Answered; Key = $first.Private; Waits = [System.Threading.ManualResetEventSlim]::new() })
        $screen = [System.IO.StringWriter]::new()
        $shell = [powershell]::Create()
        [Console]::SetOut($screen)
        try {
            $null = $shell.AddScript({
                param($ModuleFile, $Shared)
                $module = Import-Module $ModuleFile -Force -PassThru
                & $module {
                    param($Shared)
                    $script:testShared = $Shared
                    function script:Read-StrongboxHiddenText {
                        if ($script:testShared.Left-- -gt 0) { return [System.Net.NetworkCredential]::new('', $script:testShared.Key).SecurePassword }
                        $script:testShared.Waits.Set()
                        while ($true) { Start-Sleep -Milliseconds 50 }
                    }
                    Add-StrongboxRecoveryKey
                } $Shared
            }).AddArgument($moduleFile).AddArgument($shared)
            $running = $shell.BeginInvoke()
            $shared.Waits.Wait(60000) | Should -BeTrue
            $shell.Stop()
        } finally {
            [Console]::SetOut($savedOut)
            # Going through the stream itself waits for ever while the pipeline runs.
            $errors = $shell.Streams.Error.ReadAll() | Out-String
            $state = $shell.InvocationStateInfo
            $shell.Dispose()
        }
        $state.State | Should -Be 'Stopped'
        Get-ShownKey $screen.ToString() | Should -BeExactly $first.Private
        $screen.ToString().EndsWith($clear) | Should -BeTrue
        "$errors $($state.Reason)".Contains($first.Private.Substring(20, 24)) | Should -BeFalse
        Find-InFile $TestDrive $first.Private | Should -BeNullOrEmpty
        (Get-Config).recoveryPublicKey | Should -BeNullOrEmpty
        Get-CheckKey | Should -BeNullOrEmpty
    }

    It 'is not replaced without -Replace, and names what older backups need' {
        $old = (Invoke-AtTerminal '', $same, $same { Add-Key }).Result
        $before = Get-CheckKey
        $run = Invoke-AtTerminal @() { Add-Key }
        $run.Failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxKeyExists*'
        $run.Failure.Exception.Message | Should -Match "$($old.Fingerprint).*older sheet"
        $run.Screen | Should -BeExactly ''

        $new = (Invoke-AtTerminal '', $same, $same { Add-Key -Replace }).Result
        $new.Replaced | Should -BeExactly $old.Fingerprint
        (Get-Config).recoveryPublicKey | Should -BeExactly $new.PublicKey
        $new.PublicKey | Should -Not -BeExactly $old.PublicKey
        Get-CheckKey | Should -Not -BeExactly $before
    }

    It 'keeps the key and the check key of before when saving fails' {
        $null = Invoke-AtTerminal '', $same, $same { Add-Key }
        $config = Get-Config | ConvertTo-Json
        $check = Get-CheckKey
        Mock -ModuleName Strongbox ConvertTo-StrongboxBackupConfigText { throw 'the disk is full' }
        (Invoke-AtTerminal '', $same, $same { Add-Key -Replace }).Failure.Exception.Message | Should -Match 'the disk is full'
        Get-Config | ConvertTo-Json | Should -BeExactly $config
        Get-CheckKey | Should -BeExactly $check
    }

    It 'puts the check key of before back while no other run can save' {
        $null = Set-StrongboxRecoveryKey -PublicKey (New-TestKey).Public
        $check = Get-CheckKey
        $seen = @{ Saves = [System.Collections.Generic.List[bool]]::new() }
        Mock -ModuleName Strongbox ConvertTo-StrongboxBackupConfigText { throw 'the disk is full' }
        Mock -ModuleName Strongbox Protect-StrongboxLocalBytes {
            $isLocked = try { [System.IO.File]::Open((Join-Path $env:STRONGBOX_HOME 'backup-config.json.lock'), 'Open', 'ReadWrite', 'None').Dispose(); $false } catch { $true }
            $seen.Saves.Add($isLocked)
            throw 'stopped here'
        } -ParameterFilter { $seen.Saves.Count -or [System.Text.Encoding]::UTF8.GetString($Bytes) -ceq $check }
        { Set-StrongboxRecoveryKey -PublicKey (New-TestKey).Public } | Should -Throw
        $seen.Saves | Should -Be $true
    }

    It 'says after a failed save which key to cross out and which sheets to keep' {
        Mock -ModuleName Strongbox Save-StrongboxRecoveryPublicKey { throw 'the disk is full' }
        $run = Invoke-AtTerminal '', $same, $same { Add-Key }
        $run.Failure.Exception.Message | Should -Match 'the disk is full'
        $run.Screen | Should -Match 'key you just wrote down opens nothing: cross it out'
        $run.Screen | Should -Not -Match 'still counts'

        $old = New-TestKey
        Mock -ModuleName Strongbox Get-StrongboxBackupConfig { [pscustomobject]@{ recoveryPublicKey = $old.Public } }
        $run = Invoke-AtTerminal '', $same, $same { Add-Key -Replace }
        $run.Screen | Should -Match "cross it out.*$(Get-Fingerprint $old.Public) still counts: keep its sheets"
    }

    It 'has no key crossed out when it is not known whether the key was saved' {
        InModuleScope Strongbox {
            Mock Get-StrongboxBackupConfig { [pscustomobject]@{ recoveryPublicKey = 'age1madeup' } }
            Get-StrongboxSheetAdvice -PublicKey 'age1madeup' | Should -Match 'Keep all sheets'
            Mock Get-StrongboxBackupConfig { throw 'damaged' }
            Get-StrongboxSheetAdvice -PublicKey 'age1madeup' | Should -Match 'Keep all sheets'
        }
    }

    It 'is made, replaced and checked through the public function' {
        Mock -ModuleName Strongbox Assert-StrongboxPersonAtTerminal { }
        $first = Invoke-AtTerminal '', $same, $same { New-StrongboxRecoveryKey }
        (Invoke-AtTerminal @() { New-StrongboxRecoveryKey }).Failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxKeyExists*'
        $second = Invoke-AtTerminal '', $same, $same { New-StrongboxRecoveryKey -Replace }
        $second.Result.Replaced | Should -BeExactly $first.Result.Fingerprint
        (Invoke-AtTerminal @($second.Seen) { New-StrongboxRecoveryKey -Check }).Result | Should -BeTrue
        (Invoke-AtTerminal @($first.Seen) { New-StrongboxRecoveryKey -Check }).Result | Should -BeFalse
        Should -Invoke -ModuleName Strongbox Assert-StrongboxPersonAtTerminal -Times 5 -Exactly
    }

    It 'is not saved when another run saved one in the meantime' {
        $other = New-TestKey
        $meanwhile = { param($Key) Set-StrongboxRecoveryKey -PublicKey $other.Public | Out-Null; $Key }
        $run = Invoke-AtTerminal '', $same, $meanwhile { Add-Key }
        $run.Failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxKeyExists*'
        (Get-Config).recoveryPublicKey | Should -BeExactly $other.Public
        (Get-CheckKey | & age-keygen -y) | Should -BeExactly (Get-Config).checkPublicKey
    }

    It 'needs age-keygen, and says so' {
        $env:PATH = Join-Path $TestDrive 'nowhere'
        $run = Invoke-AtTerminal @() { Add-Key }
        $run.Failure.Exception.Message | Should -Match '^age-keygen was not found'
        $run.Screen | Should -BeExactly ''
    }

    It 'repeats nothing of what a failing age-keygen wrote' {
        $key = New-TestKey
        Mock -ModuleName Strongbox Invoke-StrongboxTool {
            [pscustomobject]@{ ExitCode = 1; Output = [System.Text.Encoding]::UTF8.GetBytes($key.Private); ErrorText = $key.Private }
        }
        $run = Invoke-AtTerminal @() { Add-Key }
        $run.Failure.Exception.Message | Should -Match 'exit code 1'
        $run.Failure.Exception.Message | Should -Not -Match 'AGE-SECRET-KEY-1'
    }

    Context 'typed again to check it' {
        BeforeEach {
            $key = New-TestKey
            $null = Set-StrongboxRecoveryKey -PublicKey $key.Public
            $before = Get-Config | ConvertTo-Json
        }
        AfterEach { Get-Config | ConvertTo-Json | Should -BeExactly $before }

        It 'is told from another key' {
            (Invoke-AtTerminal @($key.Private.ToLower() -replace '(.{4})', '$1 ') { Test-Typed }).Result | Should -BeTrue
            $run = Invoke-AtTerminal @((New-TestKey).Private) { Test-Typed }
            $run.Result | Should -BeOfType [bool]
            $run.Result | Should -BeFalse
            $run.Screen | Should -BeExactly ''
        }

        It 'is asked for again when it is mistyped, until "stop"' {
            $run = Invoke-AtTerminal (& $wrong $key.Private), 'x', '', $key.Private { Test-Typed }
            $run.Result | Should -BeTrue
            $run.Prompts.Count | Should -Be 4
            (Invoke-AtTerminal 'x', 'stop' { Test-Typed }).Result | Should -BeNullOrEmpty
        }
    }

    It 'cannot be checked where there is none' {
        (Invoke-AtTerminal @() { Test-Typed }).Failure.Exception.Message | Should -Match 'no recovery key yet'
    }
}

Describe 'New-StrongboxRecoveryKey' {
    BeforeEach {
        $env:PATH = $savedPath
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid())
        Mock -ModuleName Strongbox Invoke-StrongboxTool { throw 'No program should start.' }
        Mock -ModuleName Strongbox Read-Host { throw 'Nothing should be asked.' }
    }
    AfterEach { $env:CLAUDECODE = $savedClaude }

    It 'refuses <Case>, with <Switch>' -ForEach @(
        foreach ($switch in 'None', 'Replace', 'Check') {
            @{ Case = 'without a terminal'; Switch = $switch; IsTerminal = $false; IsUser = $true; Says = 'not a terminal' }
            @{ Case = 'without an interactive user'; Switch = $switch; IsTerminal = $true; IsUser = $false; Says = 'no interactive user' }
            @{ Case = 'in a session that Claude started'; Switch = $switch; IsTerminal = $true; IsUser = $true; Says = 'Claude started' }
        }
    ) {
        Mock -ModuleName Strongbox Test-StrongboxTerminal { $IsTerminal }
        Mock -ModuleName Strongbox Test-StrongboxInteractiveUser { $IsUser }
        if ($IsTerminal) { $env:CLAUDECODE = '1' }
        $given = $Switch -eq 'None' ? @{} : @{ $Switch = $true }
        $failure = { New-StrongboxRecoveryKey @given } | Should -Throw -PassThru
        $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxPersonNeeded*'
        $failure.Exception.Message | Should -Match $Says
        Test-Path -LiteralPath $env:STRONGBOX_HOME | Should -BeFalse
    }
}

Describe 'Set-StrongboxRecoveryKey' {
    BeforeEach {
        $env:PATH = $savedPath
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid())
        $key = New-TestKey
    }

    It 'saves the key with a check key of this device, and changes nothing the second time' {
        $result = Set-StrongboxRecoveryKey -PublicKey " $($key.Public) "
        $result.Fingerprint | Should -BeExactly (Get-Fingerprint $key.Public)
        $result.Replaced | Should -BeNullOrEmpty
        $config = Get-Config
        $config.recoveryPublicKey | Should -BeExactly $key.Public
        (Get-CheckKey | & age-keygen -y) | Should -BeExactly $config.checkPublicKey

        (Set-StrongboxRecoveryKey -PublicKey $key.Public).Fingerprint | Should -BeExactly $result.Fingerprint
        (Get-Config).checkPublicKey | Should -BeExactly $config.checkPublicKey
    }

    It 'names the key it replaces and keeps the places' {
        $null = Set-StrongboxRecoveryKey -PublicKey $key.Public
        InModuleScope Strongbox { Update-StrongboxBackupConfig -Edit { param($config) $config.places += [pscustomobject]@{ id = 'a' }; $config } }
        (Set-StrongboxRecoveryKey -PublicKey (New-TestKey).Public).Replaced | Should -BeExactly (Get-Fingerprint $key.Public)
        (Get-Config).places.id | Should -BeExactly 'a'
    }

    It 'makes a new check key when the one of this device is lost' {
        $null = Set-StrongboxRecoveryKey -PublicKey $key.Public
        Remove-Item -Path (Join-Path $env:STRONGBOX_HOME 'local' 'backup-check-key.*')
        $null = Set-StrongboxRecoveryKey -PublicKey $key.Public
        (Get-CheckKey | & age-keygen -y) | Should -BeExactly (Get-Config).checkPublicKey
    }

    It 'refuses <Case> without repeating it' -ForEach @(
        @{ Case = 'a private key'; Get = { $key.Private }; Says = 'private key' }
        @{ Case = 'another text'; Get = { 'age1madeup' }; Says = '62 characters' }
        @{ Case = 'a mistyped key'; Get = { $key.Public.Substring(0, 61) + ($key.Public[61] -eq 'q' ? 'p' : 'q') }; Says = 'mistyped' }
    ) {
        $text = & $Get
        $failure = { Set-StrongboxRecoveryKey -PublicKey $text } | Should -Throw -PassThru
        $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxKeyRefused*'
        $failure.Exception.Message | Should -Match $Says
        $failure.Exception.Message.Contains($text) | Should -BeFalse
        (Get-Config).recoveryPublicKey | Should -BeNullOrEmpty
    }
}

Describe 'strongbox backup' {
    BeforeAll {
        . $cliScript help 6>$null
        function Invoke-Cli {
            param([string[]] $Words)
            $global:LASTEXITCODE = 0
            $message = $null
            $output = try { & $cliScript @Words 6>&1 } catch { $message = $_.Exception.Message }
            [pscustomobject]@{ Shown = ($output | Out-String -Width 1000); Message = $message; ExitCode = $global:LASTEXITCODE }
        }
    }
    BeforeEach {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid())
        Mock Read-Host { throw 'Nothing should be asked here.' }
        Mock Set-StrongboxRecoveryKey { }
    }

    It 'key prints the fingerprint, and with --replace what to do on the other devices' {
        Mock New-StrongboxRecoveryKey { [pscustomobject]@{ PublicKey = 'age1madeup'; Fingerprint = 'f00d'; Replaced = $Replace ? 'beef' : $null } }
        $run = Invoke-Cli 'backup', 'key'
        $run.Shown | Should -Match 'f00d'
        $run.Shown | Should -Match 'backup trust age1madeup'
        $run.Shown | Should -Not -Match 'old'
        $run.ExitCode | Should -Be 0
        $run = Invoke-Cli 'backup', 'key', '--replace'
        $run.Shown | Should -Match 'Every other device still has the old key'
        $run.Shown | Should -Match 'strongbox check'
        $run.Shown | Should -Match 'Keep the old sheets until all devices agree and each place has a new file'
    }

    It 'key says when it was stopped and exits 1' {
        Mock New-StrongboxRecoveryKey { }
        $run = Invoke-Cli 'backup', 'key'
        $run.Shown | Should -Match 'Nothing was saved'
        $run.Shown | Should -Not -Match 'from before'
        $run.ExitCode | Should -Be 1
        (Invoke-Cli 'backup', 'key', '--replace').Shown | Should -Match 'from before still counts: keep its sheets'
    }

    It 'key --check exits <ExitCode> for <Answer>' -ForEach @(
        @{ Answer = $true; ExitCode = 0; Says = 'the right key' }
        @{ Answer = $false; ExitCode = 1; Says = 'not the one' }
        @{ Answer = $null; ExitCode = 1; Says = 'Stopped' }
    ) {
        Mock New-StrongboxRecoveryKey { $Answer }
        $run = Invoke-Cli 'backup', 'key', '--check'
        $run.Shown | Should -Match $Says
        $run.ExitCode | Should -Be $ExitCode
        Should -Invoke New-StrongboxRecoveryKey -Times 1 -Exactly -ParameterFilter { $Check -and -not $Replace }
    }

    It 'trust passes the key on and prints the fingerprint' {
        Mock Set-StrongboxRecoveryKey { [pscustomobject]@{ Fingerprint = 'f00d'; Replaced = 'beef' } }
        $run = Invoke-Cli 'backup', 'trust', 'age1madeup'
        $run.Shown | Should -Match 'f00d'
        $run.Shown | Should -Match 'beef'
        $run.Shown | Should -Match 'If it differs, do not go on.*Run this command again with the public key as the first device printed it'
        Should -Invoke Set-StrongboxRecoveryKey -Times 1 -Exactly -ParameterFilter { $PublicKey -ceq 'age1madeup' }
    }

    It 'refuses <Words> with its usage, and does not repeat it' -ForEach @(
        @{ Words = 'key', 'MADEUP' }, @{ Words = 'key', '--check', 'MADEUP' }, @{ Words = 'key', '--check', '--replace' }
        @{ Words = , 'trust' }, @{ Words = 'trust', 'age1x', 'MADEUP' }
    ) {
        Mock New-StrongboxRecoveryKey { }
        $run = Invoke-Cli (@('backup') + $Words)
        $run.Message | Should -Match "^Usage: strongbox backup $($Words[0])"
        $run.Message | Should -Not -Match 'MADEUP'
        Should -Invoke New-StrongboxRecoveryKey -Times 0
        Should -Invoke Set-StrongboxRecoveryKey -Times 0
    }

    It '<Sub> says that it is not built and exits 1, where its function is missing' -ForEach @(
        @{ Sub = 'run' }, @{ Sub = 'status' }, @{ Sub = 'restore' }, @{ Sub = 'send' }, @{ Sub = 'place' }
    ) {
        Mock Get-Command { } -ParameterFilter { $ListImported }
        $run = Invoke-Cli 'backup', $Sub, 'f'
        $run.Message | Should -BeNullOrEmpty
        $run.Shown | Should -Match "'strongbox backup $Sub' is not built yet"
        $run.ExitCode | Should -Be 1
    }

    Context 'with stand-ins for the functions of other tasks' {
        BeforeAll {
            $calls = [System.Collections.Generic.List[string]]::new()
            function Add-Call {
                param([string] $Name, $Given)
                $calls.Add((@($Name) + ($Given.Keys | Sort-Object | ForEach-Object { "$_=$($Given[$_] -join ',')" })) -join ' ')
            }
            function Invoke-StrongboxBackup { param([switch] $Verify) Add-Call 'run' $PSBoundParameters }
            function Get-StrongboxHealth { [pscustomobject]@{ Name = 'made-up check'; Level = 'ok' } }
            function Restore-StrongboxBackup { param([string] $Path, [switch] $Force, [string[]] $Only) Add-Call 'restore' $PSBoundParameters }
            function Send-StrongboxBackupFile { param([string] $Path) Add-Call 'send' $PSBoundParameters }
            function Set-StrongboxBackupPlace { param([string] $Kind, [string] $Target, [string] $Folder, [switch] $FetchOnly) Add-Call 'place' $PSBoundParameters }
        }
        BeforeEach { $calls.Clear() }

        It '<Words> calls its function' -ForEach @(
            @{ Words = , 'run'; Call = 'run Verify=False' }
            @{ Words = 'run', '--verify'; Call = 'run Verify=True' }
            @{ Words = 'restore', 'f'; Call = 'restore Force=False Path=f' }
            @{ Words = 'restore', '--only', 'a.B', 'f', '--only', 'c.D', '--force'; Call = 'restore Force=True Only=a.B,c.D Path=f' }
            @{ Words = 'send', 'f'; Call = 'send Path=f' }
            @{ Words = 'place', 'ssh', 'host', 'folder', '--fetch-only'; Call = 'place FetchOnly=True Folder=folder Kind=ssh Target=host' }
        ) {
            (Invoke-Cli (@('backup') + $Words)).Message | Should -BeNullOrEmpty
            $calls | Should -BeExactly $Call
        }

        It 'status shows the checks' {
            (Invoke-Cli 'backup', 'status').Shown | Should -Match 'made-up check'
        }

        It '<Words> fails with its usage' -ForEach @(
            @{ Words = 'run', 'x' }, @{ Words = , 'restore' }, @{ Words = 'restore', 'f', '--only' }
            @{ Words = 'restore', '--only', '--force', 'f' }, @{ Words = 'send', '--force' }, @{ Words = 'place', 'ssh', 'host' }
        ) {
            (Invoke-Cli (@('backup') + $Words)).Message | Should -Match "^Usage: strongbox backup $($Words[0]) ?"
            $calls | Should -BeNullOrEmpty
        }
    }
}
