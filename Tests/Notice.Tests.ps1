#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    Import-Module (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path -Force
    $script:saved = @{}
    foreach ($name in 'STRONGBOX_HOME', 'CLAUDECODE', 'NOTICE_OUT', 'LOCALAPPDATA', 'USERPROFILE') { $script:saved[$name] = [Environment]::GetEnvironmentVariable($name) }

    function Get-Ago([double] $Days) { [datetime]::UtcNow.AddDays(-$Days).ToString('o', [cultureinfo]::InvariantCulture) }
    function Set-Json([string] $Name, $Content) {
        [IO.File]::WriteAllText((Join-Path $env:STRONGBOX_HOME $Name), ($Content -is [string] ? $Content : ($Content | ConvertTo-Json)))
    }
    function Set-Config([double] $Days) { Set-Json 'config.json' @{ backupHost = 'example-host'; backupFolder = 'strongbox-backups'; since = Get-Ago $Days } }
    function Get-Path([string] $Name) { Join-Path $env:STRONGBOX_HOME $Name }
    function Use-NewHome {
        # Healthy: set up ten days ago, with a good daily run an hour ago.
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:CLAUDECODE = $null
        InModuleScope Strongbox { Initialize-StrongboxStore }
        Set-Config 10
        Set-Json 'backup-keys.json' 'made-up'
        Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 0.04 }
        # Nothing here shows a real notification.
        Mock -ModuleName Strongbox Show-StrongboxNotification { }
    }
    function Get-Problem {
        $lines = @(InModuleScope Strongbox { Get-StrongboxBackupProblem })
        if (-not $lines) { return }
        $lines | Should -HaveCount 1
        $lines[0] | Should -BeOfType [string]
        $lines[0] | Should -Not -Match '[\r\n]'
        $lines[0] | Should -Not -Match 'rotate|expire|stale'
        $lines[0]
    }
}

AfterAll {
    foreach ($name in $script:saved.Keys) { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
    Remove-Module Strongbox -Force
}

Describe 'Get-StrongboxBackupProblem' {
    BeforeEach { Use-NewHome }

    It 'gives nothing for a home that is <Case>' -ForEach @(
        @{ Case = 'healthy'; Change = { } }
        @{ Case = 'set up today, before any run'; Change = { Set-Config 0; Remove-Item (Get-Path 'backup-state.json') } }
        @{ Case = 'set up again today after a pause'; Change = { Set-Config 0; Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 30 } } }
        @{ Case = 'never set up'; Change = { 'config.json', 'backup-keys.json', 'backup-state.json' | ForEach-Object { Remove-Item (Get-Path $_) } } }
        @{ Case = 'owed a backup for some hours'; Change = { Set-Json 'backup-due' @{ since = Get-Ago 0.9; id = 'x' } } }
        @{ Case = 'without a daily run for almost three days'; Change = { Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 2.9 } } }
        @{ Case = 'left with the error of an ordinary run'; Change = { Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 0; lastError = 'Offline.' } } }
        @{ Case = 'left with the note of a daily run from before the last good one'; Change = { Set-Json 'backup-daily-error.json' @{ at = Get-Ago 0.05; lastDailyError = 'No lock.' } } }
        @{ Case = 'left with such a note, damaged'; Change = { Set-Json 'backup-daily-error.json' '{'; [IO.File]::SetLastWriteTimeUtc((Get-Path 'backup-daily-error.json'), [datetime]::UtcNow.AddDays(-0.05)) } }
    ) {
        . $Change
        Get-Problem | Should -BeNullOrEmpty
    }

    It 'gives a line when <Case>' -ForEach @(
        @{ Case = 'a backup is owed for more than a day'; Says = 'owed since .*The last try failed: Off line\.$'
            Change = { Set-Json 'backup-due' @{ since = Get-Ago 1.1; id = 'x' }; Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 0; lastError = "Off`r`nline." } }; Not = 'stuck' }
        @{ Case = 'a backup is owed and no run has failed'; Says = 'owed since .*may be stuck'; Change = { Set-Json 'backup-due' @{ since = Get-Ago 1.1; id = 'x' } } }
        @{ Case = 'the last daily run is over three days ago'; Says = 'No daily backup run has gone well since \d{4}-'; Change = { Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 3.1 } } }
        @{ Case = 'no daily run came in the four days since the set-up'; Says = 'No daily backup run has gone well since backups were set up'; Change = { Set-Config 4; Remove-Item (Get-Path 'backup-state.json') } }
        @{ Case = 'the last daily run failed'; Says = 'last daily backup run failed: Offline\.$'; Change = { Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 0.5; lastDailyError = 'Offline.' } } }
        @{ Case = 'a daily run could not start'; Says = 'last daily backup run failed: No lock\.$'; Change = { Set-Json 'backup-daily-error.json' @{ lastDailyError = 'No lock.' } } }
        @{ Case = 'a daily run could not start and a backup is owed'; Says = 'run failed: No lock\. A backup has been owed since [-\d: ]+\.$'; Not = 'stuck'
            Change = { Set-Json 'backup-daily-error.json' @{ lastDailyError = 'No lock.' }; Set-Json 'backup-due' @{ since = Get-Ago 1.1; id = 'x' } } }
        @{ Case = 'the note of a daily run that could not start is damaged'; Says = 'last daily backup run failed.*backup-daily-error\.json.*damaged'; Change = { Set-Json 'backup-daily-error.json' '{' } }
        @{ Case = 'that note and the state file are damaged and a backup is owed'; Says = 'backup-daily-error\.json.*damaged.*owed since [-\d: ]+\.$'
            Change = { 'backup-daily-error.json', 'backup-state.json' | ForEach-Object { Set-Json $_ '{' }; Set-Json 'backup-due' @{ since = Get-Ago 1.1; id = 'x' } } }
        @{ Case = 'a daily run could not start and the last good one is noted in the future'; Says = 'run failed: No lock\.$'
            Change = { Set-Json 'backup-daily-error.json' @{ at = Get-Ago 0.01; lastDailyError = 'No lock.' }; Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago -1 } } }
        @{ Case = 'a daily run could not start after another try had failed'; Says = 'run failed: No lock\. A backup has been owed since [-\d: ]+\.$'; Not = 'Offline'
            Change = {
                Set-Json 'backup-daily-error.json' @{ at = Get-Ago 0.01; lastDailyError = 'No lock.'; olderDailyError = 'Offline.'; olderError = 'Offline.' }
                Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 2; lastDailyError = 'Offline.'; lastError = 'Offline.' }
                Set-Json 'backup-due' @{ since = Get-Ago 1.1; id = 'x' }
            } }
        @{ Case = 'another try failed after a daily run that could not start'; Says = 'run failed: No lock\. A backup has been owed since [-\d: ]+\. The last try failed: Offline\.$'
            Change = {
                Set-Json 'backup-daily-error.json' @{ at = Get-Ago 0.01; lastDailyError = 'No lock.' }
                Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 2; lastError = 'Offline.' }
                Set-Json 'backup-due' @{ since = Get-Ago 1.1; id = 'x' }
            } }
        @{ Case = 'the backup keys are gone';Says = 'no backup keys'; Change = { Remove-Item (Get-Path 'backup-keys.json') } }
        @{ Case = 'the state file is damaged'; Says = 'backup-state\.json.*damaged'; Change = { Set-Json 'backup-state.json' '{"lastDai' } }
        @{ Case = 'the state file holds no time where one belongs'; Says = 'backup-state\.json.*damaged'; Change = { Set-Json 'backup-state.json' @{ lastDailyAt = 'made-up' } } }
        @{ Case = 'the config file is damaged'; Says = 'config\.json.*damaged'; Change = { Set-Json 'config.json' '' } }
        @{ Case = 'the config file has no set-up time'; Says = 'config\.json.*does not say when'; Change = { Set-Json 'config.json' @{ backupHost = 'example-host'; backupFolder = 'f' } } }
        @{ Case = 'the mark of an owed backup is damaged'; Says = 'backup-due.*damaged'; Change = { Set-Json 'backup-due' '{' } }
        @{ Case = 'every time noted lies far ahead'; Says = 'lie in the future'; Change = { Set-Config -900; Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago -900 } } }
    ) {
        . $Change
        $line = Get-Problem
        $line | Should -Match $Says
        if ($Not) { $line | Should -Not -Match $Not }
    }

    It 'reports a state file that another program holds, and does not throw' {
        $held = [IO.File]::Open((Get-Path 'backup-state.json'), 'Open', 'ReadWrite', 'None')
        try { Get-Problem | Should -Match 'backup-state\.json.*cannot be opened' } finally { $held.Dispose() }
    }

    It 'names every reason in the one line, and the same error once' {
        Set-Json 'backup-state.json' @{ lastDailyAt = Get-Ago 5; lastError = 'Offline.'; lastDailyError = 'Offline.' }
        Set-Json 'backup-due' @{ since = Get-Ago 4; id = 'x' }
        $line = Get-Problem
        $line | Should -Match 'daily backup run failed.*has gone well since.*owed since'
        [regex]::Matches($line, 'Offline') | Should -HaveCount 1
    }
}

Describe 'A daily run' {
    BeforeEach {
        Use-NewHome
        Mock -ModuleName Strongbox Invoke-StrongboxBackupRound {
            if ($script:away) { throw 'The host is away.' }
            if ($Daily) { InModuleScope Strongbox { Set-StrongboxBackupState -StoreHome (Get-StrongboxHome) -Change @{ lastDailyAt = Get-StrongboxNow } } }
            $true
        }
        $script:away = $false
    }

    It 'leaves its failure in the line until a daily run goes well' {
        $script:away = $true
        { Invoke-StrongboxBackup -Daily } | Should -Throw 'The host is away.'
        Get-Problem | Should -Match 'daily backup run failed: The host is away\.$'
        $script:away = $false
        Invoke-StrongboxBackup
        ([IO.File]::ReadAllText((Get-Path 'backup-state.json')) | ConvertFrom-Json).lastError | Should -BeNullOrEmpty
        Get-Problem | Should -Match 'daily backup run failed: The host is away\.$'
        Invoke-StrongboxBackup -Daily
        Get-Problem | Should -BeNullOrEmpty
    }

    It 'shows one notification when it fails, and none when it goes well or was no daily run' {
        Invoke-StrongboxBackup -Daily
        $script:away = $true
        { Invoke-StrongboxBackup } | Should -Throw 'The host is away.'
        Get-Problem | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Strongbox Show-StrongboxNotification -Times 0 -Exactly
        { Invoke-StrongboxBackup -Daily } | Should -Throw 'The host is away.'
        Should -Invoke -ModuleName Strongbox Show-StrongboxNotification -Times 1 -Exactly -ParameterFilter {
            $Text -match 'backup' -and $Text -notmatch 'rotate|expire|stale'
        }
        Should -Invoke -ModuleName Strongbox Show-StrongboxNotification -Times 1 -Exactly
    }

    It 'shows one also when it cannot take its lock' {
        Mock -ModuleName Strongbox Enter-StrongboxLock { throw 'No lock.' }
        { Invoke-StrongboxBackup -Daily } | Should -Throw 'No lock.'
        Should -Invoke -ModuleName Strongbox Show-StrongboxNotification -Times 1 -Exactly
    }

    Context 'that cannot start' {
        BeforeEach {
            # Windows refuses a mutex whose name another kind of object has.
            function Block-Lock([string] $Suffix) {
                $name = InModuleScope Strongbox { Get-StrongboxLockName -StoreHome (Get-StrongboxHome) }
                $script:block = [Threading.EventWaitHandle]::new($false, 'ManualReset', "$name-$Suffix")
            }
            function Unblock-Lock { if ($script:block) { $script:block.Dispose(); $script:block = $null } }
            function Get-Failure { try { Invoke-StrongboxBackup -Daily } catch { return $_.Exception.Message }; throw 'The run did not fail.' }
            $script:block = $null
        }
        AfterEach {
            Unblock-Lock
            foreach ($name in 'LOCALAPPDATA', 'USERPROFILE') { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
        }

        It 'leaves its reason in the line when Windows refuses the lock <_>, until a daily run goes well' -ForEach 'backup', 'due' {
            $before = [IO.File]::ReadAllText((Get-Path 'backup-state.json'))
            Block-Lock $_
            $why = Get-Failure
            $why | Should -Match 'handle'
            Get-Problem | Should -Match "daily backup run failed: $([regex]::Escape($why))$"
            [IO.File]::ReadAllText((Get-Path 'backup-state.json')) | Should -BeExactly $before
            Should -Invoke -ModuleName Strongbox Show-StrongboxNotification -Times 1 -Exactly
            Unblock-Lock
            Invoke-StrongboxBackup
            Get-Problem | Should -Match 'daily backup run failed: '
            Invoke-StrongboxBackup -Daily
            Get-Problem | Should -BeNullOrEmpty
            Get-Path 'backup-daily-error.json' | Should -Not -Exist
        }

        It 'gives way to the reason of a later daily run' {
            Block-Lock backup
            $null = Get-Failure
            Unblock-Lock
            $script:away = $true
            $null = Get-Failure
            Get-Problem | Should -Match 'daily backup run failed: The host is away\.$'
        }

        It 'leaves a note that cannot be removed and does not fail a good daily run (shared for: <_>)' -ForEach 'Read', 'None' {
            $culture = [cultureinfo]::CurrentCulture
            $held = $null
            try {
                # Its calendar counts other years.
                [cultureinfo]::CurrentCulture = 'th-TH'
                Block-Lock backup
                $null = Get-Failure
                Unblock-Lock
                $note = Get-Path 'backup-daily-error.json'
                Set-Json 'backup-due' @{ since = Get-Ago 0; id = 'x' }
                $held = [IO.File]::Open($note, 'Open', 'Read', $_)
                { Invoke-StrongboxBackup -Daily } | Should -Not -Throw
                Get-Path 'backup-due' | Should -Not -Exist
                Should -Invoke -ModuleName Strongbox Show-StrongboxNotification -Times 1 -Exactly
                Get-Problem | Should -BeNullOrEmpty
                $held.Dispose()
                $note | Should -Exist
                Get-Problem | Should -BeNullOrEmpty
                [IO.File]::ReadAllText($note) | Should -Match "`"at`": *`"$([datetime]::UtcNow.Year)-"
            } finally {
                if ($held) { $held.Dispose() }
                [cultureinfo]::CurrentCulture = $culture
            }
        }

        It 'gives way to the reason of a later daily run also when its note cannot be removed' {
            Block-Lock backup
            $null = Get-Failure
            Unblock-Lock
            $script:away = $true
            $held = [IO.File]::Open((Get-Path 'backup-daily-error.json'), 'Open', 'Read', 'Read')
            try { $null = Get-Failure } finally { $held.Dispose() }
            Get-Problem | Should -Match 'daily backup run failed: The host is away\.$'
        }

        It 'does not name an older try as the last one' {
            $script:away = $true
            $null = Get-Failure
            Set-Json 'backup-due' @{ since = Get-Ago 1.1; id = 'x' }
            Block-Lock backup
            $why = Get-Failure
            Get-Problem | Should -Match "daily backup run failed: $([regex]::Escape($why)) A backup has been owed since [-\d: ]+\.$"
        }

        It 'leaves its reason in the usual home when <Case>' -ForEach @(
            @{ Case = 'no variable names the home'; Break = { $env:STRONGBOX_HOME = $null; $env:LOCALAPPDATA = $null } }
            @{ Case = 'STRONGBOX_HOME is no full path'; Break = { $env:STRONGBOX_HOME = 'made-up' } }
        ) {
            $env:USERPROFILE = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $env:LOCALAPPDATA = Join-Path $env:USERPROFILE 'AppData\Local'
            $usual = Join-Path $env:LOCALAPPDATA 'Strongbox'
            $null = [IO.Directory]::CreateDirectory($env:LOCALAPPDATA)
            [IO.Directory]::Move($env:STRONGBOX_HOME, $usual)
            . $Break
            $why = Get-Failure
            $why | Should -Match 'home folder'
            $env:STRONGBOX_HOME = $usual
            Get-Problem | Should -Match "daily backup run failed: $([regex]::Escape($why))$"
            Invoke-StrongboxBackup -Daily
            Get-Problem | Should -BeNullOrEmpty
        }

        It 'keeps its error and notifies when the reason cannot be kept either' {
            Block-Lock backup
            Mock -ModuleName Strongbox Write-StrongboxFile { throw 'Disk full.' }
            Get-Failure | Should -Match 'handle'
            Should -Invoke -ModuleName Strongbox Write-StrongboxFile -Times 1 -Exactly
            Should -Invoke -ModuleName Strongbox Show-StrongboxNotification -Times 1 -Exactly
        }

        It 'leaves nothing in a home without backups set up, or after an ordinary run' {
            Block-Lock backup
            { Invoke-StrongboxBackup } | Should -Throw
            Remove-Item (Get-Path 'config.json')
            $null = Get-Failure
            Get-Path 'backup-daily-error.json' | Should -Not -Exist
        }
    }

    It 'keeps its failure and its error when no notification can be shown' {
        Mock -ModuleName Strongbox Show-StrongboxNotification { throw 'No desktop.' }
        $script:away = $true
        { Invoke-StrongboxBackup -Daily } | Should -Throw 'The host is away.'
        Get-Problem | Should -Match 'daily backup run failed: The host is away\.$'
    }
}

Describe 'Test-Strongbox' {
    BeforeEach {
        Use-NewHome
        Push-Location $env:STRONGBOX_HOME
        function Invoke-Check {
            $before = [Console]::Error
            $writer = [IO.StringWriter]::new()
            [Console]::SetError($writer)
            $thrown = $null
            try { $null = Test-Strongbox } catch { $thrown = $_ } finally { [Console]::SetError($before) }
            [pscustomobject]@{ Thrown = $thrown; Text = $writer.ToString() }
        }
    }
    AfterEach { Pop-Location }

    It 'throws and prints the line when backups have a problem, and passes without one' {
        (Invoke-Check).Thrown | Should -BeNullOrEmpty
        Remove-Item (Get-Path 'backup-keys.json')
        $check = Invoke-Check
        $check.Thrown.FullyQualifiedErrorId | Should -Match '^StrongboxCheckFailed(,|$)'
        $check.Text | Should -Be "Strongbox: $(Get-Problem)$([Environment]::NewLine)"
    }
}

Describe 'Show-StrongboxNotification' {
    BeforeAll {
        # The real script in the real Windows PowerShell, with the one call that shows something put aside.
        function Use-Script([string] $InsteadOfShow) {
            InModuleScope Strongbox -Parameters @{ I = $InsteadOfShow } {
                $script:RealToast ??= $script:StrongboxToastScript
                $new = $script:RealToast -replace '(?m)^.*\.Show\(.*$', $I.Replace('$', '$$')
                if ($new -ceq $script:RealToast -or $new -match 'Show\(') { throw 'The call that shows was not put aside.' }
                $script:StrongboxToastScript = $new
            }
        }
    }
    AfterAll { InModuleScope Strongbox { $script:StrongboxToastScript = $script:RealToast } }

    It 'gives Windows the text as it is' {
        $env:NOTICE_OUT = Join-Path $TestDrive 'toast.xml'
        Use-Script '$null = $toast.Content; [IO.File]::WriteAllText($env:NOTICE_OUT, $toast.Content.GetXml())'
        $text = "Backup <failed> & 'so' `"on`" `$env:PATH caf$([char]0xe9)"
        InModuleScope Strongbox -Parameters @{ T = $text } { Show-StrongboxNotification -Text $T }
        $xml = [xml][IO.File]::ReadAllText($env:NOTICE_OUT)
        $xml.toast.visual.binding.text | Should -Be 'Strongbox', $text
    }

    It 'throws when Windows refuses' {
        Use-Script 'throw "refused"'
        { InModuleScope Strongbox { Show-StrongboxNotification -Text 'x' } } | Should -Throw '*notification could not be shown*'
    }
}
