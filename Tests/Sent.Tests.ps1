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
    function Save-Sent([string] $State, $Records, [string] $Target = 'api', [string] $Project = 'owner/repo', [switch] $Replace) {
        $Records = @($Records | ForEach-Object { $_ -is [string] ? (Read-Record $_) : $_ })
        $p = @{ Project = $Project; Target = $Target; Records = @($Records); State = $State; Replace = $Replace }
        InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxSent @P }
    }
    function Send([string[]] $Names, [string] $Target = 'api', [switch] $Replace) {
        Save-Sent 'may-hold' $Names $Target -Replace:$Replace
        Save-Sent 'sent' $Names $Target -Replace:$Replace
    }
    function Get-States([string] $Target = 'api') {
        @(Get-StrongboxSentList | Where-Object Target -EQ $Target | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.State)" }) -join '; '
    }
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

    It 'is may hold before the send ends, and current after' {
        $before = [datetime]::UtcNow
        Save-Sent 'may-hold' 'x'
        Get-States | Should -BeExactly 'x=may hold'
        Save-Sent 'sent' 'x' | Should -BeNullOrEmpty

        $row = Get-StrongboxSentList
        $row.PSObject.Properties.Name | Should -Be @('Project', 'Target', 'Name', 'State', 'Time', 'Damaged', 'Blocked')
        $row.Project | Should -BeExactly 'owner/repo'
        $row.Target | Should -BeExactly 'api'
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

    It 'is may hold when sending the new value did not end' {
        Send 'x'
        Set-Value 'x' 'made-up-2'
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
        Get-States | Should -BeExactly 'x=may hold; y=current'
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
        @($json.secrets[0].Keys) | Should -Be @('name', 'valueId', 'state', 'time')
    }
}

Describe 'Senders that overlap' {
    BeforeEach { Use-NewStore; Set-Value 'x' 'made-up-1'; Set-Value 'y'; $script:old = Read-Record 'x' }

    It 'is not current while another sender may still deliver the old value' {
        Set-Value 'x' 'made-up-2'
        Save-Sent 'may-hold' 'x'
        Save-Sent 'may-hold' $script:old
        Save-Sent 'sent' 'x'
        Get-States | Should -BeExactly 'x=may hold'
        Save-Sent 'sent' $script:old
        Get-States | Should -BeExactly 'x=out of date'
        Send 'x'
        Get-States | Should -BeExactly 'x=current'
    }

    It 'is not current when the old value may have landed last' {
        Set-Value 'x' 'made-up-2'
        Save-Sent 'may-hold' $script:old
        Save-Sent 'may-hold' 'x'
        Save-Sent 'sent' $script:old
        Save-Sent 'sent' 'x'
        Get-States | Should -BeExactly 'x=may hold'
    }

    It 'keeps the entry of a sender that started after a replacing one' {
        Save-Sent 'may-hold' 'x' -Replace
        Save-Sent 'may-hold' 'y' -Replace
        Save-Sent 'sent' 'x' -Replace
        Get-States | Should -BeExactly 'x=current; y=may hold'
        Save-Sent 'sent' 'y' -Replace
        Get-States | Should -BeExactly 'x=may hold; y=current'
        Send 'y' -Replace
        Get-States | Should -BeExactly 'y=current'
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

    It 'ignores leftover temporary files' {
        [IO.File]::WriteAllText((Join-Path $script:sent 'left.tmp'), '{')
        @(Get-StrongboxSentList) | Should -HaveCount 3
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
        @{ Case = 'a save'; Call = "Save-StrongboxSent -Project p -Target t -State sent -Records ([pscustomobject]@{ Name = 'x'; ValueId = '1' })"; Message = '*was not saved*' }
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
    $to = @{ Project = 'owner/repo'; Target = 'api' }
    if ($Role -eq 'die') {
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

    It 'leaves may hold when a sender is killed between its two records' {
        $signals = New-SignalFolder
        [IO.File]::WriteAllText("$signals/go", '')
        $process = Start-Worker $signals 'die' 1
        try { Wait-Until { [IO.File]::Exists("$signals/recorded") -or $process.HasExited } } finally { Stop-Worker $process }
        Get-States | Should -BeExactly 'x=may hold'
    }

    It 'loses no entry when four senders record to one target at once' {
        $signals = New-SignalFolder
        $processes = [Collections.Generic.List[object]]::new()
        try {
            foreach ($id in 1..4) { $processes.Add((Start-Worker $signals 'send' $id)) }
            Wait-Until { [IO.Directory]::GetFiles($signals, 'ready-*').Count -eq 4 }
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
