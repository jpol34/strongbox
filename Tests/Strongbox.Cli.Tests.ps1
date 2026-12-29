#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    # bin/strongbox.ps1 is a script, not a module - dot-sourcing it with no args runs the full
    # command dispatch once (harmlessly hits the 'help' default branch) and leaves its functions
    # defined in this scope, so they can be called/mocked directly, the same way the module's own
    # tests mock Strongbox's public functions.
    $cliScript = Join-Path $PSScriptRoot '..' 'bin' 'strongbox.ps1'
    . $cliScript
}

Describe 'Resolve-StrongboxSetValue' {
    It 'returns the positional value unchanged when one is given' {
        Resolve-StrongboxSetValue -Name 'tools.Example' -PositionalValue 'abc' `
            -ArgList @('tools.Example', 'abc') -PositionalValueGiven | Should -Be 'abc'
    }

    It "reads from stdin when the positional value is '-'" {
        Mock Read-StrongboxStdinValue { 'piped-value' }
        Resolve-StrongboxSetValue -Name 'tools.Example' -PositionalValue '-' `
            -ArgList @('tools.Example', '-') -PositionalValueGiven | Should -Be 'piped-value'
        Should -Invoke Read-StrongboxStdinValue -Times 1
    }

    It 'prompts interactively when no value is given at all' {
        Mock Test-InteractiveTerminal { $true }
        $secure = ConvertTo-SecureString -String 'typed-value' -AsPlainText -Force
        Mock Read-Host { $secure }
        Resolve-StrongboxSetValue -Name 'tools.Example' -ArgList @('tools.Example') | Should -Be 'typed-value'
        Should -Invoke Read-Host -Times 1
    }

    It 'refuses to prompt in a non-interactive session without --real' {
        Mock Test-InteractiveTerminal { $false }
        Mock Read-Host { }
        { Resolve-StrongboxSetValue -Name 'personal.Example' -ArgList @('personal.Example') } |
            Should -Throw '*--real*'
        Should -Invoke Read-Host -Times 0
    }

    It 'reads from the clipboard when --from-clipboard is passed, and clears it after' {
        Mock Assert-ClipboardReadAllowed { }
        Mock Get-StrongboxClipboard { 'clipboard-value' }
        Mock Set-StrongboxClipboard { }

        Resolve-StrongboxSetValue -Name 'tools.Example' -ArgList @('tools.Example', '--from-clipboard') |
            Should -Be 'clipboard-value'

        Should -Invoke Set-StrongboxClipboard -Times 1 -ParameterFilter { $Value -eq '' }
    }

    It "does not mistake '--from-clipboard' sitting where a positional value would be for a literal value" {
        # $Rest = @('tools.Example', '--from-clipboard') - the '--from-clipboard' token must route
        # to the clipboard branch, not be treated as PositionalValue. Exercises the real dispatch
        # helper (Test-StrongboxPositionalValueGiven), not a duplicated expression.
        Mock Assert-ClipboardReadAllowed { }
        Mock Get-StrongboxClipboard { 'clipboard-value' }
        Mock Set-StrongboxClipboard { }
        $rest = @('tools.Example', '--from-clipboard')
        $positionalGiven = Test-StrongboxPositionalValueGiven -Rest $rest

        $positionalGiven | Should -BeFalse
        Resolve-StrongboxSetValue -Name 'tools.Example' `
            -PositionalValue $(if ($positionalGiven) { $rest[1] }) `
            -ArgList $rest -PositionalValueGiven:$positionalGiven | Should -Be 'clipboard-value'
    }

    It 'throws when the clipboard is empty' {
        Mock Assert-ClipboardReadAllowed { }
        Mock Get-StrongboxClipboard { $null }
        { Resolve-StrongboxSetValue -Name 'tools.Example' -ArgList @('tools.Example', '--from-clipboard') } |
            Should -Throw
    }

    It 'enforces the clipboard-read gate via Assert-ClipboardReadAllowed' {
        Mock Assert-ClipboardReadAllowed { throw "Refusing to read the clipboard for 'personal.Example' in a non-interactive session without --real." }
        { Resolve-StrongboxSetValue -Name 'personal.Example' -ArgList @('personal.Example', '--from-clipboard') } |
            Should -Throw '*without --real*'
    }
}

Describe 'Test-StrongboxPositionalValueGiven' {
    It 'is true for an ordinary literal value' {
        Test-StrongboxPositionalValueGiven -Rest @('tools.Example', 'abc') | Should -BeTrue
    }

    It "is true for the '-' stdin sentinel" {
        Test-StrongboxPositionalValueGiven -Rest @('tools.Example', '-') | Should -BeTrue
    }

    It 'is true for a literal value that happens to start with -- (not a recognized flag name)' {
        Test-StrongboxPositionalValueGiven -Rest @('tools.Example', '--abc123token') | Should -BeTrue
    }

    It 'is false when the next token is a recognized flag (value omitted)' {
        Test-StrongboxPositionalValueGiven -Rest @('tools.Example', '--owner') | Should -BeFalse
        Test-StrongboxPositionalValueGiven -Rest @('tools.Example', '--from-clipboard') | Should -BeFalse
    }

    It 'is false when no second element exists at all' {
        Test-StrongboxPositionalValueGiven -Rest @('tools.Example') | Should -BeFalse
    }
}

Describe 'Assert-ClipboardReadAllowed' {
    It 'always allows the sandbox secret name' {
        Mock Test-InteractiveTerminal { $false }
        { Assert-ClipboardReadAllowed -Name 'tools.StrongboxSelfTest' -ArgList @() } | Should -Not -Throw
    }

    It 'allows a real name in an interactive terminal' {
        Mock Test-InteractiveTerminal { $true }
        { Assert-ClipboardReadAllowed -Name 'personal.Example' -ArgList @() } | Should -Not -Throw
    }

    It 'throws for a real name non-interactively without --real' {
        Mock Test-InteractiveTerminal { $false }
        { Assert-ClipboardReadAllowed -Name 'personal.Example' -ArgList @() } | Should -Throw '*--real*'
    }

    It 'allows a real name non-interactively with --real' {
        Mock Test-InteractiveTerminal { $false }
        { Assert-ClipboardReadAllowed -Name 'personal.Example' -ArgList @('--real') } | Should -Not -Throw
    }
}

Describe 'ConvertFrom-StrongboxSecureString' {
    It 'round-trips a known value' {
        $secure = ConvertTo-SecureString -String 'round-trip-me' -AsPlainText -Force
        ConvertFrom-StrongboxSecureString -SecureString $secure | Should -Be 'round-trip-me'
    }
}

# The numbered list of what the command line does: its words, options, messages and exit codes.
Describe 'The command line' {
    BeforeAll {
        $savedHome = $env:STRONGBOX_HOME
        $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
        . (Join-Path $PSScriptRoot '..' 'Get-StrongboxListeningProcess.ps1')

        # Every module function is mocked, so that no case reaches a vault.
        $moduleFunctions = (Get-ChildItem -Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Public') -Filter '*.ps1').BaseName
        foreach ($name in $moduleFunctions) { Mock $name { } }
        Mock Test-InteractiveTerminal { $false }
        Mock Read-Host { throw 'Nothing should be asked here.' }
        Mock Start-ThreadJob { }
        Mock Set-StrongboxClipboard { }

        function Invoke-Cli {
            param([string[]] $Words = @())
            $global:LASTEXITCODE = 0
            $output = [System.Collections.Generic.List[object]]::new()
            $message = $null
            try { & $cliScript @Words 6>&1 | ForEach-Object { $output.Add($_) } } catch { $message = $_.Exception.Message }
            $shown = $output | Where-Object { $_ -is [System.Management.Automation.InformationRecord] }
            [pscustomobject]@{
                Output   = @($output | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })
                Shown    = ($shown -join "`n") -replace "`r"
                Message  = $message
                ExitCode = $global:LASTEXITCODE
            }
        }

        function Format-Given {
            param([System.Collections.IDictionary] $Given)
            ($Given.Keys | Sort-Object | ForEach-Object { "$_=$($Given[$_])" }) -join '; '
        }

        function ConvertTo-TestSecureString {
            param([string] $Text)
            ConvertTo-SecureString -String $Text -AsPlainText -Force
        }
    }

    AfterAll {
        $env:STRONGBOX_HOME = $savedHome
    }

    It '1. shows the help and exits 0 for <Case>' -ForEach @(
        @{ Case = 'no word'; Words = @() }
        @{ Case = 'an empty word'; Words = @('') }
        @{ Case = 'help'; Words = @('help') }
        @{ Case = 'HELP'; Words = @('HELP') }
        @{ Case = '-h'; Words = @('-h') }
        @{ Case = '--help'; Words = @('--help') }
    ) {
        $run = Invoke-Cli $Words
        $run.Message | Should -BeNullOrEmpty
        $run.ExitCode | Should -Be 0
        $run.Output | Should -BeNullOrEmpty
        $run.Shown | Should -BeLike 'strongbox <command> `[args`]*'
    }

    It '2. shows the help for a word with one dash typed first' {
        $global:LASTEXITCODE = 0
        $shown = (& $cliScript -help 6>&1) -join "`n"
        $global:LASTEXITCODE | Should -Be 0
        $shown | Should -BeLike 'strongbox <command> `[args`]*'
    }

    It '3. names every command in the help, in this order' {
        $words = [regex]::Matches((Invoke-Cli 'help').Shown, '(?m)^  ([a-z]+)\b.*').ForEach({ $_.Groups[1].Value }) | Select-Object -Unique
        $known = 'list', 'stale', 'check', 'get', 'set', 'generate', 'remove', 'reveal', 'backup', 'sync', 'serve', 'help'
        @($words | Where-Object { $_ -in $known }) -join ' ' | Should -Be ($known -join ' ')
    }

    It '4. says in the help when get, reveal and set --from-clipboard refuse' {
        (Invoke-Cli 'help').Shown | Should -Match "'get'/'reveal'/'set --from-clipboard' refuse to touch anything but tools\.StrongboxSelfTest"
    }

    It '5. names an unknown command, shows the help and exits 1' {
        $run = Invoke-Cli 'nonsense', 'x'
        $run.ExitCode | Should -Be 1
        $run.Shown | Should -BeLike "Unknown command: nonsense`nstrongbox <command> *"
    }

    It '6. takes a command in any case' {
        (Invoke-Cli 'CHECK').ExitCode | Should -Be 0
        Should -Invoke Test-Strongbox -Times 1 -Exactly
    }

    It '<Id>. <Case>' -ForEach @(
        @{ Id = 7; Case = 'check runs the drift check'; Words = @('check')
            Function = 'Test-Strongbox'; Given = @{} }
        @{ Id = 8; Case = 'get asks for the self-test secret'; Words = 'get', 'tools.StrongboxSelfTest'
            Function = 'Get-StrongboxSecret'; Given = @{ Name = 'tools.StrongboxSelfTest' } }
        @{ Id = 9; Case = 'get --real asks for another secret'; Words = 'get', 'a.B', '--real'
            Function = 'Get-StrongboxSecret'; Given = @{ Name = 'a.B' } }
        @{ Id = 10; Case = 'set stores a value'; Words = 'set', 'a.B', 'v'; Shown = "Set 'a.B'."
            Function = 'Set-StrongboxSecret'; Given = @{ Name = 'a.B'; Value = 'v' } }
        @{ Id = 11; Case = 'set takes every option'
            Words = 'set', 'a.B', 'v', '--rotation-days', '30', '--owner', 'me', '--scope', 'project', '--project', 'o/r'; Shown = "Set 'a.B'."
            Function = 'Set-StrongboxSecret'; Given = @{ Name = 'a.B'; Value = 'v'; RotationDays = 30; Owner = 'me'; Scope = 'project'; Project = 'o/r' } }
        @{ Id = 12; Case = 'set leaves out an option that has nothing after it'; Words = 'set', 'a.B', 'v', '--owner'; Shown = "Set 'a.B'."
            Function = 'Set-StrongboxSecret'; Given = @{ Name = 'a.B'; Value = 'v' } }
        @{ Id = 13; Case = 'set stores a value that starts with dashes'; Words = 'set', 'a.B', '--v'; Shown = "Set 'a.B'."
            Function = 'Set-StrongboxSecret'; Given = @{ Name = 'a.B'; Value = '--v' } }
        @{ Id = 14; Case = 'generate makes a password'; Words = 'generate', 'a.B'
            Shown = "Generated and stored 'a.B'. Copy it with: strongbox reveal a.B"
            Function = 'New-StrongboxPassword'; Given = @{ Name = 'a.B'; Force = $false } }
        @{ Id = 15; Case = 'generate takes every option'
            Words = 'generate', 'a.B', '--length', '40', '--rotation-days', '30', '--owner', 'me', '--force'
            Shown = "Generated and stored 'a.B'. Copy it with: strongbox reveal a.B"
            Function = 'New-StrongboxPassword'; Given = @{ Name = 'a.B'; Length = 40; RotationDays = 30; Owner = 'me'; Force = $true } }
        @{ Id = 16; Case = 'remove --force removes without asking'; Words = 'remove', 'a.B', '--force'; Shown = "Removed 'a.B'."
            Function = 'Remove-StrongboxSecret'; Given = @{ Name = 'a.B' } }
        @{ Id = 17; Case = 'sync push sends everything'; Words = 'sync', 'push'
            Function = 'Push-StrongboxSecret'; Given = @{ Name = '' } }
        @{ Id = 18; Case = 'sync push sends one secret'; Words = 'sync', 'push', 'a.B'
            Function = 'Push-StrongboxSecret'; Given = @{ Name = 'a.B' } }
        @{ Id = 19; Case = 'sync pull fetches everything'; Words = 'sync', 'pull'
            Function = 'Pull-StrongboxSecret'; Given = @{} }
        @{ Id = 20; Case = 'sync pull fetches one secret of a project'; Words = 'sync', 'pull', 'a.B', '--scope', 'project', '--project', 'o/r'
            Function = 'Pull-StrongboxSecret'; Given = @{ Name = 'a.B'; Scope = 'project'; Project = 'o/r' } }
        @{ Id = 21; Case = 'sync pull does not take an option for a name'; Words = 'sync', 'pull', '--scope', 'project'
            Function = 'Pull-StrongboxSecret'; Given = @{ Scope = 'project' } }
    ) {
        $expected = Format-Given $Given
        $run = Invoke-Cli $Words
        $run.Message | Should -BeNullOrEmpty
        $run.ExitCode | Should -Be 0
        $run.Shown | Should -BeExactly "$Shown"
        $run.Output | Should -BeNullOrEmpty
        Should -Invoke $Function -Times 1 -Exactly
        Should -Invoke $Function -Times 1 -Exactly -ParameterFilter { (Format-Given $PesterBoundParameters) -ceq $expected }
    }

    It '<Id>. <Words> fails with its usage' -ForEach @(
        @{ Id = 22; Words = @('get'); Usage = 'Usage: strongbox get <name> [--real]' }
        @{ Id = 23; Words = @('set')
            Usage = 'Usage: strongbox set <name> [<value>|-|--from-clipboard] [--rotation-days N] [--owner X] [--scope project [--project X]]' }
        @{ Id = 24; Words = 'set', 'a.B', ''
            Usage = 'Usage: strongbox set <name> [<value>|-|--from-clipboard] [--rotation-days N] [--owner X] [--scope project [--project X]]' }
        @{ Id = 25; Words = @('generate'); Usage = 'Usage: strongbox generate <name> [--length N] [--rotation-days N] [--owner X] [--force]' }
        @{ Id = 26; Words = 'generate', '--force'; Usage = 'Usage: strongbox generate <name> [--length N] [--rotation-days N] [--owner X] [--force]' }
        @{ Id = 27; Words = @('remove'); Usage = 'Usage: strongbox remove <name> [--force]' }
        @{ Id = 28; Words = @('reveal'); Usage = 'Usage: strongbox reveal <name> [--stdout] [--real]' }
        @{ Id = 29; Words = 'backup', 'export'; Usage = 'Usage: strongbox backup export|import <path> [--force]' }
        @{ Id = 30; Words = @('sync'); Usage = 'Usage: strongbox sync init|push|pull|status ...' }
        @{ Id = 31; Words = 'sync', 'init'; Usage = 'Usage: strongbox sync init <server-url> [--device-name X]' }
        @{ Id = 32; Words = 'serve', 'x'; Usage = 'Usage: strongbox serve start|stop|status' }
    ) {
        $run = Invoke-Cli $Words
        $run.Message | Should -BeExactly $Usage
        $run.Shown | Should -BeNullOrEmpty
        foreach ($name in $moduleFunctions) { Should -Invoke $name -Times 0 }
    }

    It '33. <Command> refuses another secret when nobody is at a terminal' -ForEach @(
        @{ Command = 'get' }, @{ Command = 'reveal' }
    ) {
        $run = Invoke-Cli $Command, 'a.B'
        $run.Message | Should -BeExactly "Refusing to reveal 'a.B' in a non-interactive session without --real. Use 'tools.StrongboxSelfTest' to test commands safely, or pass --real if you genuinely mean this one."
        Should -Invoke Get-StrongboxSecret -Times 0
    }

    It '34. set refuses <Case> when nobody is at a terminal' -ForEach @(
        @{ Case = 'to ask for a value'; Words = 'set', 'a.B'; Verb = 'prompt for' }
        @{ Case = 'the clipboard'; Words = 'set', 'a.B', '--from-clipboard'; Verb = 'read the clipboard for' }
    ) {
        (Invoke-Cli $Words).Message | Should -BeLike "Refusing to $Verb 'a.B' in a non-interactive session without --real.*"
        Should -Invoke Set-StrongboxSecret -Times 0
    }

    It '35. get prints the value and nothing else' {
        Mock Get-StrongboxSecret { 'made-up' }
        $run = Invoke-Cli 'get', 'tools.StrongboxSelfTest'
        $run.Output | Should -BeExactly 'made-up'
        $run.Shown | Should -BeNullOrEmpty
    }

    It '36. reveal --stdout prints the value and leaves the clipboard alone' {
        Mock Get-StrongboxSecret { 'made-up' }
        $run = Invoke-Cli 'reveal', 'tools.StrongboxSelfTest', '--stdout'
        $run.Output | Should -BeExactly 'made-up'
        $run.Shown | Should -BeNullOrEmpty
        Should -Invoke Set-StrongboxClipboard -Times 0
    }

    It '37. reveal copies the value, clears it later and does not print it' {
        Mock Get-StrongboxSecret { 'made-up' }
        $run = Invoke-Cli 'reveal', 'tools.StrongboxSelfTest'
        $run.Output | Should -BeNullOrEmpty
        $run.Shown | Should -BeExactly "Copied to clipboard (clears in 30s - best-effort: won't fire if you close this shell first)."
        Should -Invoke Set-StrongboxClipboard -Times 1 -Exactly -ParameterFilter { $Value -ceq 'made-up' }
        Should -Invoke Start-ThreadJob -Times 1 -Exactly -ParameterFilter { $ArgumentList[0] -ceq 'made-up' -and $ArgumentList[1] -eq 30 }
    }

    It '38. set - stores what stdin holds' {
        Mock Read-StrongboxStdinValue { 'piped' }
        (Invoke-Cli 'set', 'a.B', '-').Shown | Should -BeExactly "Set 'a.B'."
        Should -Invoke Set-StrongboxSecret -Times 1 -Exactly -ParameterFilter { $Value -ceq 'piped' }
    }

    It '39. set asks a person for the value and does not show it' {
        Mock Test-InteractiveTerminal { $true }
        Mock Read-Host { ConvertTo-TestSecureString 'typed' }
        (Invoke-Cli 'set', 'a.B', '--owner', 'me').Shown | Should -BeExactly "Set 'a.B'."
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $AsSecureString -and "$Prompt" -ceq "Value for 'a.B'" }
        Should -Invoke Set-StrongboxSecret -Times 1 -Exactly -ParameterFilter { $Value -ceq 'typed' -and $Owner -ceq 'me' }
    }

    It '40. set --from-clipboard --real stores the clipboard, clears it and warns about its history' {
        Mock Get-StrongboxClipboard { 'copied' }
        $run = Invoke-Cli 'set', 'a.B', '--from-clipboard', '--real'
        $run.Shown | Should -BeExactly "Note: the app you copied 'a.B' from may already have left its own copy in Windows Clipboard History / cloud clipboard sync - Strongbox cannot retroactively scrub that.`nSet 'a.B'."
        Should -Invoke Set-StrongboxClipboard -Times 1 -Exactly -ParameterFilter { $Value -eq '' }
        Should -Invoke Set-StrongboxSecret -Times 1 -Exactly -ParameterFilter { $Value -ceq 'copied' }
    }

    It '41. set --from-clipboard fails on an empty clipboard' {
        Mock Get-StrongboxClipboard { }
        (Invoke-Cli 'set', 'a.B', '--from-clipboard', '--real').Message | Should -BeExactly 'Clipboard is empty or unreadable.'
        Should -Invoke Set-StrongboxSecret -Times 0
    }

    It '42. generate refuses <_>' -ForEach '--scope', '--project' {
        (Invoke-Cli 'generate', 'a.B', $_, 'project').Message |
            Should -BeExactly "strongbox generate stores global secrets only. Use 'strongbox set' for a project secret."
        Should -Invoke New-StrongboxPassword -Times 0
    }

    It '43. remove asks for the name, and <Case>' -ForEach @(
        @{ Case = 'removes when it fits'; Answer = 'a.B'; Shown = "Removed 'a.B'."; Times = 1 }
        @{ Case = 'cancels when it does not'; Answer = 'no'; Shown = 'Cancelled.'; Times = 0 }
    ) {
        Mock Read-Host { $Answer }
        $run = Invoke-Cli 'remove', 'a.B'
        $run.Shown | Should -BeExactly $Shown
        $run.ExitCode | Should -Be 0
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { "$Prompt" -ceq "Delete 'a.B'? Type the name again to confirm" }
        Should -Invoke Remove-StrongboxSecret -Times $Times -Exactly
    }

    It '44. <Words> shows a table, or JSON with --json' -ForEach @(
        @{ Words = @('list'); Function = 'Get-StrongboxSecretList' }
        @{ Words = @('stale'); Function = 'Get-StrongboxStaleSecrets' }
        @{ Words = 'sync', 'status'; Function = 'Get-StrongboxSyncStatus' }
    ) {
        Mock $Function { [pscustomobject]@{ Name = 'a.B'; Owner = 'me' } }
        $table = Invoke-Cli $Words
        $table.Output | Should -BeNullOrEmpty
        $table.Shown | Should -Match 'Name\s+Owner'
        $table.Shown | Should -Match 'a\.B\s+me'

        $json = Invoke-Cli ($Words + '--json')
        $json.Shown | Should -BeNullOrEmpty
        $row = $json.Output -join "`n" | ConvertFrom-Json
        "$($row.Name) $($row.Owner)" | Should -BeExactly 'a.B me'
    }

    It '45. backup <Sub> asks for the passphrase and passes it on' -ForEach @(
        @{ Sub = 'export'; Words = 'backup', 'export', 'f'; Function = 'Export-StrongboxBackup'; Given = @{ Path = 'f' } }
        @{ Sub = 'import'; Words = 'backup', 'import', 'f'; Function = 'Import-StrongboxBackup'; Given = @{ Path = 'f'; Force = $false } }
        @{ Sub = 'import --force'; Words = 'backup', 'import', 'f', '--force'; Function = 'Import-StrongboxBackup'; Given = @{ Path = 'f'; Force = $true } }
    ) {
        Mock Read-Host { ConvertTo-TestSecureString 'phrase' }
        $expected = Format-Given ($Given + @{ Passphrase = 'System.Security.SecureString' })
        (Invoke-Cli $Words).Message | Should -BeNullOrEmpty
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $AsSecureString -and "$Prompt" -ceq 'Passphrase' }
        Should -Invoke $Function -Times 1 -Exactly -ParameterFilter {
            (Format-Given $PesterBoundParameters) -ceq $expected -and (ConvertFrom-StrongboxSecureString $Passphrase) -ceq 'phrase'
        }
    }

    It '46. backup with an unknown word asks, then fails with its usage' {
        Mock Read-Host { ConvertTo-TestSecureString 'phrase' }
        (Invoke-Cli 'backup', 'x', 'f').Message | Should -BeExactly 'Usage: strongbox backup export|import <path> [--force]'
    }

    It '47. sync init asks for both secrets and names the device <Case>' -ForEach @(
        @{ Case = 'as told'; Words = 'sync', 'init', 'https://s', '--device-name', 'd'; Device = 'd' }
        @{ Case = 'as the computer'; Words = 'sync', 'init', 'https://s'; Device = 'made-up-pc' }
    ) {
        Mock Read-Host { ConvertTo-TestSecureString ("$Prompt" -like 'Sync passphrase*' ? 'phrase' : 'token') }
        $savedName = $env:COMPUTERNAME
        $env:COMPUTERNAME = 'made-up-pc'
        try { $run = Invoke-Cli $Words } finally { $env:COMPUTERNAME = $savedName }
        $run.Message | Should -BeNullOrEmpty
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $AsSecureString -and "$Prompt" -ceq "Sync passphrase (separate from your backup passphrase - you'll need this exact value on every other device)" }
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $AsSecureString -and "$Prompt" -ceq 'Server admin bootstrap token' }
        Should -Invoke Initialize-StrongboxSync -Times 1 -Exactly -ParameterFilter {
            $ServerUrl -ceq 'https://s' -and $DeviceName -ceq $Device -and
            (ConvertFrom-StrongboxSecureString $SyncPassphrase) -ceq 'phrase' -and
            (ConvertFrom-StrongboxSecureString $BootstrapToken) -ceq 'token'
        }
    }

    It '48. an error of the module reaches the caller' {
        Mock Get-StrongboxSecret { throw 'the vault is closed' }
        (Invoke-Cli 'get', 'tools.StrongboxSelfTest').Message | Should -BeExactly 'the vault is closed'
    }

    It '65. refuses a word that PowerShell made a list of: <Case>' -ForEach @(
        @{ Case = 'the value of set'; Call = { & $cliScript set a.B left,right } }
        @{ Case = 'a number as the value of set'; Call = { & $cliScript set a.B 1,2 } }
        @{ Case = 'an option of set'; Call = { & $cliScript set a.B v --owner left,right } }
        @{ Case = 'the name for get'; Call = { & $cliScript get left,right --real } }
        @{ Case = 'the name for generate'; Call = { & $cliScript generate left,right } }
        @{ Case = 'the command'; Call = { & $cliScript left,right } }
    ) {
        $shown = $null
        $failure = $null
        try { $shown = & $Call *>&1 } catch { $failure = $_ }
        $failure.Exception.Message | Should -BeExactly 'Nothing was done: PowerShell made a list of a word with a comma or parentheses. Put single quotes around that word.'
        "$shown $($failure | Out-String)" | Should -Not -Match 'left|right'
        foreach ($name in $moduleFunctions) { Should -Invoke $name -Times 0 }
    }

    It '66. takes a word with a comma in quotes' {
        & $cliScript set a.B 'left,right' 6>$null
        Should -Invoke Set-StrongboxSecret -Times 1 -Exactly -ParameterFilter { $Value -ceq 'left,right' }
    }

    Context 'serve' {
        BeforeAll {
            Mock Start-Process { }
            Mock Stop-Process { }
            Mock Start-Sleep { }
            Mock Get-StrongboxListeningProcess { }
        }

        It '49. serve <Sub> says when nothing runs' -ForEach @(@{ Sub = 'stop' }, @{ Sub = 'status' }) {
            (Invoke-Cli 'serve', $Sub).Shown | Should -BeExactly 'Not running.'
            Should -Invoke Stop-Process -Times 0
        }

        It '50. serve status shows the address on port <Port>' -ForEach @(
            @{ Port = 443; Scheme = 'https' }, @{ Port = 80; Scheme = 'http' }
        ) {
            $open = $Port
            Mock Get-StrongboxListeningProcess { [pscustomobject]@{ Id = 42; ProcessName = 'pwsh' } } -ParameterFilter { $Port -eq $open }
            (Invoke-Cli 'serve', 'status').Shown | Should -BeExactly "Running on ${Scheme}://strongbox.local (PID 42, port $open)."
        }

        It '51. serve stop stops a pwsh process' {
            Mock Get-StrongboxListeningProcess { [pscustomobject]@{ Id = 42; ProcessName = 'pwsh' } }
            (Invoke-Cli 'serve', 'stop').Shown | Should -BeExactly 'Stopped (was PID 42 on port 443).'
            Should -Invoke Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -eq 42 -and $Force }
        }

        It '52. serve stop leaves another program alone' {
            Mock Get-StrongboxListeningProcess { [pscustomobject]@{ Id = 42; ProcessName = 'other' } }
            (Invoke-Cli 'serve', 'stop').Shown | Should -BeExactly 'Port 443 is held by other (PID 42), not a pwsh process - not stopping something that might not be Strongbox.'
            Should -Invoke Stop-Process -Times 0
        }

        It '53. serve start does not start a second server' {
            Mock Get-StrongboxListeningProcess { [pscustomobject]@{ Id = 42; ProcessName = 'pwsh' } }
            (Invoke-Cli 'serve', 'start').Shown | Should -BeExactly 'Already running on port 443 (PID 42).'
            Should -Invoke Start-Process -Times 0
        }

        It '54. serve start starts the page and waits until it listens' {
            $state = @{ Started = $false }
            Mock Start-Process { $state.Started = $true }
            Mock Get-StrongboxListeningProcess { if ($state.Started) { [pscustomobject]@{ Id = 42; ProcessName = 'pwsh' } } }
            (Invoke-Cli 'serve', 'start').Shown | Should -BeExactly 'Started on https://strongbox.local (PID 42).'
            $page = (Resolve-Path (Join-Path $PSScriptRoot '..' 'ui' 'Start-StrongboxUi.ps1')).Path
            Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'pwsh' -and $ArgumentList[-1] -eq $page }
        }

        It '55. serve start says when the page does not answer in ten seconds' {
            (Invoke-Cli 'serve', 'start').Shown | Should -BeExactly "Started, but couldn't confirm it's listening yet - check 'strongbox serve status' shortly."
            Should -Invoke Start-Sleep -Times 10 -Exactly
        }
    }
}

Describe 'The command line in its own process' {
    BeforeAll {
        # A copy of the command with a made-up module beside it, and another version of that module as the installed one.
        function New-StubModule {
            param([string] $Folder, [string] $Version)
            New-Item -ItemType Directory -Path $Folder -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $Folder 'Strongbox.psd1') -Value "@{ RootModule = 'Strongbox.psm1'; ModuleVersion = '$Version'; FunctionsToExport = '*' }"
            Set-Content -LiteralPath (Join-Path $Folder 'Strongbox.psm1') -Value @'
function Get-StrongboxSecret { param([string] $Name) Write-Warning 'a warning'; "value of $Name" }
function Get-StubVersion { "$($MyInvocation.MyCommand.Module.Version)" }
'@
        }
        $root = Join-Path $TestDrive 'copy'
        $installed = Join-Path $TestDrive 'installed'
        New-Item -ItemType Directory -Path $root | Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..' 'bin') -Destination $root -Recurse
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..' 'Get-StrongboxListeningProcess.ps1') -Destination $root
        New-StubModule -Folder (Join-Path $root 'Strongbox') -Version '1.2.3'
        New-StubModule -Folder (Join-Path $installed 'Strongbox' '9.9.9') -Version '9.9.9'
        $copy = Join-Path $root 'bin' 'strongbox.ps1'

        $commands = Join-Path $root 'bin' 'commands'
        New-Item -ItemType Directory -Path $commands -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $commands 'madeup.ps1') -Value @'
@{
    Usage = '  madeup [word]                    A made-up command'
    Run   = { param([string[]] $Rest) "$(Get-StubVersion):$(($Rest | ForEach-Object { "<$_>" }) -join '')"; exit 3 }
}
'@
        Set-Content -LiteralPath (Join-Path $root 'bin' 'outside.ps1') -Value "@{ Usage = ''; Run = { 'ran outside' } }"

        $pwsh = (Get-Process -Id $PID).Path
        $setPath = "`$env:PSModulePath = '$installed' + [IO.Path]::PathSeparator + `$env:PSModulePath"

        function Invoke-Pwsh {
            param([string[]] $Words)
            $errorFile = Join-Path $TestDrive 'stderr.txt'
            $output = & $pwsh -NoProfile @Words 2>$errorFile
            [pscustomobject]@{
                Output    = $output -join "`n"
                ErrorText = "$(Get-Content -LiteralPath $errorFile -Raw)"
                ExitCode  = $LASTEXITCODE
            }
        }
    }

    It '56. get prints only the value to a pipe' {
        $run = Invoke-Pwsh '-Command', "$setPath; . '$copy' get tools.StrongboxSelfTest"
        $run.Output | Should -BeExactly 'value of tools.StrongboxSelfTest'
        $run.ExitCode | Should -Be 0
    }

    It '57. get refuses another name without --real and exits 1' {
        $run = Invoke-Pwsh '-Command', "$setPath; . '$copy' get a.B"
        $run.Output | Should -Not -Match 'value of'
        $run.ErrorText | Should -Match "Refusing to reveal 'a\.B'"
        $run.ExitCode | Should -Be 1
    }

    It '58. an unknown command exits 1' {
        (Invoke-Pwsh '-File', $copy, 'nonsense').ExitCode | Should -Be 1
    }

    It '59. finds a new command by its file, with its help and exit code' {
        $run = Invoke-Pwsh '-File', $copy, 'madeup', 'x'
        $run.Output | Should -BeExactly '1.2.3:<x>'
        $run.ExitCode | Should -Be 3
        (Invoke-Pwsh '-File', $copy, 'help').Output | Should -Match '(?m)^  madeup \[word\] +A made-up command'
    }

    It '60. uses the module beside it when <Case>' -ForEach @(
        @{ Case = 'another version is installed'; Before = '' }
        @{ Case = 'another version is loaded'; Before = 'Import-Module Strongbox' }
        @{ Case = 'another version was loaded after it'; Before = "& '{0}' help *> `$null; Import-Module Strongbox" }
    ) {
        $run = Invoke-Pwsh '-Command', "$setPath; $($Before.Replace('{0}', $copy)); & '$copy' madeup"
        $run.Output | Should -BeExactly '1.2.3:'
    }

    It '61. refuses the command name <_>' -ForEach '../outside', '..\outside', 'commands/../madeup', '*', 'made*', 'madeup.ps1' {
        # On Linux the shell of this test turns '*' into file names, unless the folder is empty.
        $empty = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'empty') -Force
        Push-Location -LiteralPath $empty
        try { $run = Invoke-Pwsh '-File', $copy, $_ } finally { Pop-Location }
        $run.Output | Should -Match ('Unknown command: ' + [regex]::Escape($_))
        $run.Output | Should -Not -Match 'ran outside|1\.2\.3:'
        $run.ExitCode | Should -Be 1
    }

    It '62. refuses the full path of a command file' {
        $run = Invoke-Pwsh '-File', $copy, (Join-Path $commands 'madeup')
        $run.Output | Should -Match 'Unknown command: '
        $run.ExitCode | Should -Be 1
    }

    It '63. passes on words that PowerShell could take for itself' {
        $run = Invoke-Pwsh '-File', $copy, 'madeup', '--', '-c', '-Verbose', '-Rest', '', 'a b', '007'
        $run.Output | Should -BeExactly '1.2.3:<--><-c><-Verbose><-Rest><><a b><007>'
    }

    It '67. exits 1 for a word that PowerShell made a list of' {
        $run = Invoke-Pwsh '-Command', "& '$copy' madeup left,right"
        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeNullOrEmpty
        $run.ErrorText -replace '[\s|]+', ' ' | Should -Match 'Put single quotes around that word'
        $run.ErrorText | Should -Not -Match 'left|right'
    }

    It '64. passes on a number as it was typed' {
        (Invoke-Pwsh '-Command', "& '$copy' madeup 007 1.50 0x10").Output | Should -BeExactly '1.2.3:<007><1.50><0x10>'
    }
}
