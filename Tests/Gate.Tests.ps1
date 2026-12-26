#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeDiscovery {
    $script:allUses = foreach ($use in 'code', 'child', 'clipboard', 'print', 'page', 'target', 'backup', 'check', 'mask') { @{ Use = $use } }
}

BeforeAll {
    $script:repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:modulePath = Join-Path $script:repo 'Strongbox' 'Strongbox.psd1'
    Import-Module $script:modulePath -Force

    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedClaude = $env:CLAUDECODE
    $script:pwsh = (Get-Process -Id $PID).Path

    function Use-NewStore {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:CLAUDECODE = $null
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
        $script:log = Join-Path $env:STRONGBOX_HOME 'reads.log'
        InModuleScope Strongbox { Initialize-StrongboxStore }
    }
    function Save { $p = $args[0]; InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxRecord @P } }
    function Read-Record { $p = $args[0] ?? @{}; InModuleScope Strongbox -Parameters @{ P = $p } { Get-StrongboxRecord @P } }
    function Read-Value { $p = $args[0]; InModuleScope Strongbox -Parameters @{ P = $p } { Read-StrongboxValue @P } }
    function Read-Run($Records, [string] $Use) {
        InModuleScope Strongbox -Parameters @{ R = $Records; U = $Use } { $R | Read-StrongboxValue -Use $U }
    }
    function Set-Terminal([bool] $Present) {
        if ($Present) { Mock -ModuleName Strongbox Test-StrongboxInteractive { $true } }
        else { Mock -ModuleName Strongbox Test-StrongboxInteractive { $false } }
    }
    function Get-LogLine {
        if (-not [IO.File]::Exists($script:log)) { return }
        $text = [IO.File]::ReadAllText($script:log)
        $text | Should -Match '\n\z'
        $text.Substring(0, $text.Length - 1).Split("`n") | ForEach-Object { $_ | ConvertFrom-Json -DateKind String }
    }
    function Lock-Log { [IO.File]::Open($script:log, 'OpenOrCreate', 'ReadWrite', 'None') }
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
        $ErrorRecord.Exception.ToString() | Should -Not -Match 'made-up'
    }
    function Get-ErrorOutput([scriptblock] $Action) {
        # Returns what the action returned, then what it wrote to stderr.
        $saved = [Console]::Error
        $writer = [IO.StringWriter]::new()
        [Console]::SetError($writer)
        try { $result = & $Action } finally { [Console]::SetError($saved) }
        $result
        $writer.ToString()
    }
    function New-SealedValue([byte[]] $Bytes) {
        InModuleScope Strongbox -Parameters @{ B = $Bytes } { [Convert]::ToBase64String((Protect-StrongboxBytes -Bytes $B)) }
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $script:savedHome
    $env:CLAUDECODE = $script:savedClaude
}

Describe 'Reading a value' {
    BeforeEach { Use-NewStore; Set-Terminal $true }

    It 'returns the value for use <Use>, character for character' -ForEach $script:allUses {
        $value = " line one`r`nline two`n`"quotes`" $([char]0x20AC) $([char]::ConvertFromUtf32(0x1F511)) "
        Save @{ Name = 'x'; Value = $value }
        $read = Read-Value @{ Record = (Read-Record @{ Name = 'x' }); Use = $Use }
        $read | Should -BeOfType [string]
        $read | Should -BeExactly $value
    }

    It 'logs the stored name, the use, the process and the folder of a project secret, and not the value' {
        Save @{ Name = 'KEY'; Project = 'owner/repo'; Value = 'made-up-1' }
        $record = Read-Record @{ Name = 'key::owner/repo' }
        $before = [datetime]::UtcNow
        Push-Location $script:store
        try { $null = Read-Value @{ Record = $record; Use = 'Child' } } finally { Pop-Location }

        $lines = @(Get-LogLine)
        $lines | Should -HaveCount 1
        $lines[0].PSObject.Properties.Name | Should -Be @('time', 'name', 'use', 'process', 'folder')
        $lines[0].name | Should -BeExactly 'KEY::owner/repo'
        $lines[0].use | Should -BeExactly 'child'
        $lines[0].process | Should -Be "$((Get-Process -Id $PID).ProcessName) ($PID)"
        $lines[0].folder | Should -Be $script:store
        $time = [datetime]::ParseExact($lines[0].time, 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind')
        $time.Kind | Should -Be 'Utc'
        $time | Should -BeGreaterOrEqual $before
        $time | Should -BeLessOrEqual ([datetime]::UtcNow)
        [IO.File]::ReadAllText($script:log) | Should -Not -Match 'made-up'
    }

    It 'keeps a name with quotes and line breaks on one line' {
        $name = "a`"b`nc$([char]0x20AC)"
        Save @{ Name = $name; Value = 'made-up' }
        $record = Read-Record @{ Name = $name }
        $null = Read-Value @{ Record = $record; Use = 'code' }
        $null = Read-Value @{ Record = $record; Use = 'code' }
        $lines = @(Get-LogLine)
        $lines | Should -HaveCount 2
        $lines[1].name | Should -BeExactly $name
    }

    It 'does not log use mask' {
        Save @{ Name = 'x'; Value = 'made-up' }
        Read-Value @{ Record = (Read-Record @{ Name = 'x' }); Use = 'mask' } | Should -BeExactly 'made-up'
        Test-Path -LiteralPath $script:log | Should -BeFalse
    }

    It 'logs one line without a name for a <Use> run, however many secrets it reads' -ForEach @(@{ Use = 'backup' }, @{ Use = 'check' }) {
        foreach ($n in 1..3) { Save @{ Name = "x$n"; Value = "made-up-$n" } }
        Read-Run (Read-Record) $Use | Should -Be @('made-up-1', 'made-up-2', 'made-up-3')
        $lines = @(Get-LogLine)
        $lines | Should -HaveCount 1
        $lines[0].name | Should -Be $null
        $lines[0].use | Should -Be $Use
        Read-Run (Read-Record) $Use | Should -HaveCount 3
        @(Get-LogLine) | Should -HaveCount 2
    }

    It 'logs every secret of a run with another use' {
        foreach ($n in 1..3) { Save @{ Name = "x$n"; Value = "made-up-$n" } }
        Read-Run (Read-Record) 'child' | Should -HaveCount 3
        (Get-LogLine).name | Should -Be @('x1', 'x2', 'x3')
    }

    It 'starts a new line after one that was cut short' {
        Save @{ Name = 'x'; Value = 'made-up' }
        [IO.File]::WriteAllText($script:log, '{"time":"20')
        $null = Read-Value @{ Record = (Read-Record @{ Name = 'x' }); Use = 'code' }
        $lines = [IO.File]::ReadAllText($script:log).Split("`n")
        $lines | Should -HaveCount 3
        ($lines[1] | ConvertFrom-Json).name | Should -Be 'x'
        $lines[2] | Should -BeExactly ''
    }
}

Describe 'Showing a value' {
    BeforeEach { Use-NewStore }

    It 'refuses <Use> without a terminal, names strongbox run, and logs nothing' -ForEach @(@{ Use = 'print' }, @{ Use = 'clipboard' }) {
        Set-Terminal $false
        Save @{ Name = 'tools.Example'; Value = 'made-up' }
        $thrown = Get-ThrownError { Read-Value @{ Record = (Read-Record @{ Name = 'tools.Example' }); Use = $Use } }
        Assert-Unusable $thrown 'StrongboxShowRefused'
        $thrown.Exception.Message | Should -Match 'strongbox run'
        $thrown.Exception.Message | Should -Match 'Git Bash.*PowerShell or Windows Terminal'
        $thrown.Exception.Message | Should -Not -Match '-Real'
        $thrown.Exception.Message | Should -Match 'tools\.Example'
        Test-Path -LiteralPath $script:log | Should -BeFalse
    }

    It 'allows <Use> without a terminal with -Real, and logs it' -ForEach @(@{ Use = 'print' }, @{ Use = 'clipboard' }) {
        Set-Terminal $false
        Save @{ Name = 'x'; Value = 'made-up' }
        Read-Value @{ Record = (Read-Record @{ Name = 'x' }); Use = $Use; Real = $true } | Should -BeExactly 'made-up'
        (Get-LogLine).use | Should -Be $Use
    }

    It 'allows the self-test secret without a terminal, but not a project secret of that name' {
        Set-Terminal $false
        Save @{ Name = 'Tools.strongboxselftest'; Value = 'made-up' }
        Save @{ Name = 'tools.StrongboxSelfTest::owner/repo'; Value = 'made-up' }
        Read-Value @{ Record = (Read-Record @{ Name = 'tools.StrongboxSelfTest' }); Use = 'print' } | Should -BeExactly 'made-up'
        Assert-Unusable (Get-ThrownError {
                Read-Value @{ Record = (Read-Record @{ Name = 'tools.StrongboxSelfTest::owner/repo' }); Use = 'print' }
            }) 'StrongboxShowRefused'
    }

    It 'allows <Use> without a terminal' -ForEach ($script:allUses | Where-Object { $_.Use -notin 'print', 'clipboard' }) {
        Set-Terminal $false
        Save @{ Name = 'x'; Value = 'made-up' }
        Read-Value @{ Record = (Read-Record @{ Name = 'x' }); Use = $Use } | Should -BeExactly 'made-up'
    }
}

Describe 'Whether a person is at a terminal' {
    # cmd gets a hidden console of its own, so what is not redirected is a real console.
    It 'is <Expected> with <Case>' -ForEach @(
        @{ Case = 'a console'; Options = ''; Redirect = ''; Expected = $true }
        @{ Case = 'stdin redirected'; Options = ''; Redirect = '< nul'; Expected = $false }
        @{ Case = 'stdout redirected'; Options = ''; Redirect = '> nul'; Expected = $false }
        @{ Case = 'a session started with -NonInteractive'; Options = '-NonInteractive'; Redirect = ''; Expected = $false }
        @{ Case = 'a session started with -noni'; Options = '-noni'; Redirect = ''; Expected = $false }
    ) {
        $answer = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).txt"
        $probe = Join-Path $TestDrive 'probe.ps1'
        [IO.File]::WriteAllText($probe, @'
param($Module, $Answer)
Import-Module $Module
[IO.File]::WriteAllText($Answer, (& (Get-Module Strongbox) { Test-StrongboxInteractive }))
'@)
        $line = "`"$script:pwsh`" -NoProfile $Options -File `"$probe`" `"$script:modulePath`" `"$answer`" $Redirect"
        $process = Start-Process -FilePath $env:ComSpec -ArgumentList "/d /s /c `"$line`"" -WindowStyle Hidden -PassThru
        $process.WaitForExit()
        $process.Dispose()
        [IO.File]::ReadAllText($answer) | Should -Be "$Expected"
    }
}

Describe 'Values that cannot be given out' {
    BeforeEach { Use-NewStore; Set-Terminal $true }

    It 'refuses a damaged record for use <Use>' -ForEach $script:allUses {
        [IO.File]::WriteAllText((Join-Path $script:store 's_x.json'), '{"format":1,"na')
        $thrown = Get-ThrownError { Read-Value @{ Record = (Read-Record); Use = $Use } }
        Assert-Unusable $thrown 'StrongboxRecordDamaged'
        $thrown.Exception.Message | Should -Match "'x'"
        Test-Path -LiteralPath $script:log | Should -BeFalse
    }

    It 'refuses a blocked record for use <Use>, and does not call it damaged' -ForEach $script:allUses {
        Save @{ Name = 'x'; Value = 'made-up' }
        $record = Read-Record @{ Name = 'x' }
        $record.Value = $null
        $record.Blocked = $true
        $thrown = Get-ThrownError { Read-Value @{ Record = $record; Use = $Use } }
        Assert-Unusable $thrown 'StrongboxRecordBlocked'
        $thrown.Exception.Message | Should -Match "'x'"
        $thrown.Exception.Message | Should -Not -Match 'damaged'
        Test-Path -LiteralPath $script:log | Should -BeFalse
    }

    It 'refuses a record the store lists as blocked' {
        Save @{ Name = 'x'; Value = 'made-up' }
        $blocker = [IO.File]::Open((Join-Path $script:store 's_x.json'), 'Open', 'ReadWrite', 'None')
        try { $record = Read-Record } finally { $blocker.Dispose() }
        Assert-Unusable (Get-ThrownError { Read-Value @{ Record = $record; Use = 'code' } }) 'StrongboxRecordBlocked'
    }

    It 'names the secret and a backup when Windows cannot open the value' {
        Save @{ Name = 'tools.Example'; Value = 'made-up' }
        $record = Read-Record @{ Name = 'tools.Example' }
        $bytes = [Convert]::FromBase64String($record.Value)
        $bytes[-1] = $bytes[-1] -bxor 1
        $record.Value = [Convert]::ToBase64String($bytes)
        $thrown = Get-ThrownError { Read-Value @{ Record = $record; Use = 'code' } }
        Assert-Unusable $thrown 'StrongboxValueLocked'
        $thrown.Exception.Message | Should -Match 'tools\.Example.*backup'
        Test-Path -LiteralPath $script:log | Should -BeFalse
    }

    It 'reports a value that is <Case> as damaged' -ForEach @(
        @{ Case = 'empty'; Make = { '' } }
        @{ Case = 'not base64'; Make = { '!' } }
        @{ Case = 'not text once opened'; Make = { New-SealedValue ([byte[]](0x6D, 0xFF, 0x6D)) } }
    ) {
        $record = [pscustomobject]@{ Name = 'x'; Value = (& $Make); Damaged = $false; Blocked = $false }
        $thrown = Get-ThrownError { Read-Value @{ Record = $record; Use = 'code' } }
        Assert-Unusable $thrown 'StrongboxRecordDamaged'
        $thrown.Exception.ToString() | Should -Not -Match '\[FF\]'
        Test-Path -LiteralPath $script:log | Should -BeFalse
    }

    It 'leaves no part of the value in $Error when it is <Case>' -ForEach @(
        @{ Case = 'not base64'; Id = 'StrongboxRecordDamaged'; Make = { 'made-up!' } }
        @{ Case = 'sealed by another account'; Id = 'StrongboxValueLocked'; Make = { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('made-up')) } }
        @{ Case = 'cut off inside a character'; Id = 'StrongboxRecordDamaged'; Make = { New-SealedValue ([Text.Encoding]::UTF8.GetBytes('made-up') + [byte[]](0xF0, 0x9F, 0x94)) } }
        @{ Case = 'half a surrogate pair'; Id = 'StrongboxRecordDamaged'; Make = { New-SealedValue ([Text.Encoding]::UTF8.GetBytes('made-up') + [byte[]](0xED, 0xA0, 0x80)) } }
    ) {
        $record = [pscustomobject]@{ Name = 'x'; Value = (& $Make); Damaged = $false; Blocked = $false }
        $global:Error.Clear()
        $thrown = Get-ThrownError { Read-Value @{ Record = $record; Use = 'code' } }
        $text = Get-ErrorText | Out-String
        Assert-Unusable $thrown $Id
        $text | Should -Match $Id
        # 6D 61 64 65 is 'made', and bWFkZS is the start of 'made-up' in base64.
        $text | Should -Not -Match 'made-up|bWFkZS|\[(F0|9F|94|ED|A0|80)\]|6D\W*61\W*64\W*65'
    }

    It 'gives out valid text that holds a replacement character, a byte order mark and a zero-width joiner' {
        $value = -join [char[]](0xFEFF, 0x61, 0xFFFD, 0x200D, 0x62)
        Save @{ Name = 'x'; Value = $value }
        $read = Read-Value @{ Record = (Read-Record @{ Name = 'x' }); Use = 'code' }
        [string]::Equals($read, $value, 'Ordinal') | Should -BeTrue
    }

    It 'refuses <Case> without asking for anything' -ForEach @(
        @{ Case = 'no record'; Arguments = @{ Use = 'code' }; Id = 'StrongboxRecordRefused' }
        @{ Case = 'a null record'; Arguments = @{ Use = 'code'; Record = $null }; Id = 'StrongboxRecordRefused' }
        @{ Case = 'text in place of a record'; Arguments = @{ Use = 'code'; Record = 'made-up' }; Id = 'StrongboxRecordRefused' }
        @{ Case = 'no use'; Arguments = @{ Record = [pscustomobject]@{ Name = 'x' } }; Id = 'StrongboxUseRefused' }
        @{ Case = 'an unknown use'; Arguments = @{ Use = 'made-up'; Record = [pscustomobject]@{ Name = 'x' } }; Id = 'StrongboxUseRefused' }
    ) {
        Assert-Unusable (Get-ThrownError { Read-Value $Arguments }) $Id
    }

    It 'stops a caller that silences errors: <Case>' -ForEach @(
        @{ Case = 'a damaged record'; Call = '$r.Damaged = $true; Read-StrongboxValue -Record $r -Use code'; Message = '*is damaged*' }
        @{ Case = 'a blocked record'; Call = '$r.Blocked = $true; Read-StrongboxValue -Record $r -Use code'; Message = '*cannot be opened*' }
        @{ Case = 'a value Windows refuses'; Call = '$r.Value = "AAAA"; Read-StrongboxValue -Record $r -Use code'; Message = '*Windows cannot open*' }
        @{ Case = 'a refused print'; Call = 'function Test-StrongboxInteractive { $false }; Read-StrongboxValue -Record $r -Use print'; Message = '*strongbox run*' }
        @{ Case = 'no record'; Call = 'Read-StrongboxValue -Record $null -Use code'; Message = '*no record*' }
        @{ Case = 'an unknown use'; Call = 'Read-StrongboxValue -Record $r -Use other'; Message = '*no such use*' }
        @{ Case = 'a read that cannot be logged'; Call = '$null = [IO.Directory]::CreateDirectory("$(Get-StrongboxHome)\reads.log"); Read-StrongboxValue -Record $r -Use page'; Message = '*could not be recorded*' }
        @{ Case = 'a damaged record, silenced on the call'; Call = '$r.Damaged = $true; Read-StrongboxValue -Record $r -Use code -ErrorAction SilentlyContinue'; Message = '*is damaged*' }
    ) {
        # A runspace of its own: a try anywhere up the stack, such as Pester's, makes every throw stop the function.
        Save @{ Name = 'x'; Value = 'made-up' }
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript("Import-Module '$script:modulePath'; `$ErrorActionPreference = 'SilentlyContinue'; & (Get-Module Strongbox) { `$r = Get-StrongboxRecord -Name 'x'; $Call }")
            { $shell.Invoke() } | Should -Throw $Message
        } finally { $shell.Dispose() }
    }
}

Describe 'A log that cannot be written' {
    BeforeEach {
        Use-NewStore
        Set-Terminal $true
        Save @{ Name = 'x'; Value = 'made-up' }
        $script:record = Read-Record @{ Name = 'x' }
    }

    It 'refuses a read inside Claude Code' {
        $env:CLAUDECODE = '1'
        $lock = Lock-Log
        try {
            $thrown = Get-ThrownError { Read-Value @{ Record = $script:record; Use = 'code' } }
        } finally { $lock.Dispose() }
        Assert-Unusable $thrown 'StrongboxReadNotLogged'
        $thrown.Exception.Message | Should -Match "'x'.*reads\.log"
        Read-Value @{ Record = $script:record; Use = 'code' } | Should -BeExactly 'made-up'
    }

    It 'goes ahead elsewhere, with one line on stderr' {
        $lock = Lock-Log
        try {
            $value, $errors = Get-ErrorOutput { Read-Value @{ Record = $script:record; Use = 'code' } }
        } finally { $lock.Dispose() }
        $value | Should -BeExactly 'made-up'
        $errors.Trim().Split("`n") | Should -HaveCount 1
        $errors | Should -Match "'x'"
        $errors | Should -Not -Match 'made-up'
    }

    It 'refuses use page in any session' {
        $lock = Lock-Log
        try {
            Assert-Unusable (Get-ThrownError { Read-Value @{ Record = $script:record; Use = 'page' } }) 'StrongboxReadNotLogged'
        } finally { $lock.Dispose() }
    }

    It 'does not stop use mask, which needs no log' {
        $env:CLAUDECODE = '1'
        $lock = Lock-Log
        try {
            Read-Value @{ Record = $script:record; Use = 'mask' } | Should -BeExactly 'made-up'
        } finally { $lock.Dispose() }
    }

    It 'warns once for a whole run' {
        Save @{ Name = 'y'; Value = 'made-up' }
        $lock = Lock-Log
        try {
            $output = @(Get-ErrorOutput { Read-Run (Read-Record) 'check' })
        } finally { $lock.Dispose() }
        $output | Should -HaveCount 3
        $output[2].Trim().Split("`n") | Should -HaveCount 1
    }

    It 'waits for a program that holds the log for a moment' {
        $env:CLAUDECODE = '1'
        $script:lock = Lock-Log
        $script:tries = 0
        Mock -ModuleName Strongbox Open-StrongboxReadLog {
            if (++$script:tries -eq 3) { $script:lock.Dispose() }
            [IO.FileStream]::new($Path, 'OpenOrCreate', 'ReadWrite', 'Read', 1)
        }
        try {
            Read-Value @{ Record = $script:record; Use = 'code' } | Should -BeExactly 'made-up'
        } finally { $script:lock.Dispose() }
        $script:tries | Should -Be 3
        @(Get-LogLine) | Should -HaveCount 1
    }

    It 'keeps stdout to the value alone in a process of its own' {
        $start = [Diagnostics.ProcessStartInfo]::new($script:pwsh)
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        foreach ($argument in '-NoProfile', '-NonInteractive', '-Command',
            "Import-Module '$script:modulePath'; & (Get-Module Strongbox) { Read-StrongboxValue -Record (Get-StrongboxRecord -Name x) -Use code }") {
            $start.ArgumentList.Add($argument)
        }
        $lock = Lock-Log
        try {
            $process = [Diagnostics.Process]::Start($start)
            $errors = $process.StandardError.ReadToEndAsync()
            $output = $process.StandardOutput.ReadToEnd()
            $process.WaitForExit()
            $process.Dispose()
        } finally { $lock.Dispose() }
        $output.TrimEnd() | Should -BeExactly 'made-up'
        $errors.Result | Should -Match 'reads\.log'
    }
}

Describe 'Several processes' {
    It 'leaves every log line whole when eight read at once' {
        Use-NewStore
        # Inside Claude Code a read that is not logged fails, so none can go unnoticed here.
        $env:CLAUDECODE = '1'
        foreach ($id in 1..8) { Save @{ Name = "x$id"; Value = 'made-up' } }
        $signals = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'signals')).FullName
        $worker = Join-Path $TestDrive 'reader.ps1'
        [IO.File]::WriteAllText($worker, @'
param([string] $Module, [string] $Signals, [int] $Id)
$ErrorActionPreference = 'Stop'
Import-Module $Module
$result = & (Get-Module Strongbox) {
    param($Signals, $Id)
    $record = Get-StrongboxRecord -Name "x$Id"
    [IO.File]::WriteAllText("$Signals/ready-$Id", '')
    while (-not [IO.File]::Exists("$Signals/go")) { Start-Sleep -Milliseconds 5 }
    $first = [datetime]::UtcNow.Ticks
    $problem = $null
    $count = 0
    $deadline = [datetime]::UtcNow.AddMinutes(2)
    try {
        # A fast reader goes on until the slowest has begun, so that all eight overlap.
        while ($count -lt 100 -or [IO.Directory]::GetFiles($Signals, 'began-*').Count -lt 8) {
            if ([datetime]::UtcNow -gt $deadline) { throw 'The other readers did not begin within two minutes.' }
            $null = Read-StrongboxValue -Record $record -Use code
            $count++
            if ($count -eq 1) { [IO.File]::WriteAllText("$Signals/began-$Id", '') }
        }
    } catch { $problem = "$_" }
    [ordered]@{ problem = $problem; name = "x$Id"; reads = $count; first = $first; last = [datetime]::UtcNow.Ticks }
} $Signals $Id
[IO.File]::WriteAllText("$Signals/result-$Id.json", ($result | ConvertTo-Json))
'@)
        $processes = foreach ($id in 1..8) {
            Start-Process -FilePath $script:pwsh -PassThru -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-NonInteractive', '-File', "`"$worker`"", '-Module', "`"$script:modulePath`"", '-Signals', "`"$signals`"", '-Id', $id)
        }
        try {
            $deadline = [datetime]::UtcNow.AddMinutes(5)
            while ([IO.Directory]::GetFiles($signals, 'ready-*').Count -lt 8) {
                if ([datetime]::UtcNow -gt $deadline) { throw 'The readers did not start within five minutes.' }
                Start-Sleep -Milliseconds 50
            }
            [IO.File]::WriteAllText("$signals/go", '')
            foreach ($process in $processes) { $process.WaitForExit(300000) | Should -BeTrue }
        } finally {
            foreach ($process in $processes) {
                if (-not $process.HasExited) { $process.Kill() }
                $process.WaitForExit()
                $process.Dispose()
            }
        }
        $results = foreach ($file in [IO.Directory]::GetFiles($signals, 'result-*.json')) { [IO.File]::ReadAllText($file) | ConvertFrom-Json }
        $results | Should -HaveCount 8
        $results.problem | Where-Object { $_ } | Should -BeNullOrEmpty
        ($results.first | Measure-Object -Maximum).Maximum | Should -BeLessThan ($results.last | Measure-Object -Minimum).Minimum
        $lines = @(Get-LogLine)
        $lines | Should -HaveCount ($results.reads | Measure-Object -Sum).Sum
        foreach ($result in $results) {
            $own = @($lines | Where-Object name -CEQ $result.name)
            $own | Should -HaveCount $result.reads
            @($own.process | Sort-Object -Unique) | Should -HaveCount 1
        }
        @($lines.process | Sort-Object -Unique) | Should -HaveCount 8
    }
}

Describe 'The one gate' {
    BeforeAll {
        function Get-GateBreach([string] $Root) {
            foreach ($file in Get-ChildItem -LiteralPath $Root -Recurse -File | Where-Object Extension -In '.ps1', '.psm1', '.psd1') {
                $path = [IO.Path]::GetRelativePath($Root, $file.FullName).Replace('\', '/')
                if ($path -like 'Tests/*') { continue }
                $text = [IO.File]::ReadAllText($file.FullName)
                $gate = $path -eq 'Strongbox/Private/Gate.ps1'
                if (-not $gate -and $text -match 'Unprotect') { "Unprotect in $path" }
                if (-not $gate -and $path -ne 'Strongbox/Private/Store.ps1' -and $text -match 'ProtectedData') { "ProtectedData in $path" }
                if ($gate -or $path -eq 'Strongbox/Private/Page.ps1') { continue }
                # Any string that is exactly 'page' counts, so splatting, a variable or a shortened parameter name is caught too.
                $tree = [Management.Automation.Language.Parser]::ParseInput($text, [ref] $null, [ref] $null)
                if ($tree.Find({ $args[0] -is [Management.Automation.Language.StringConstantExpressionAst] -and $args[0].Value -eq 'page' }, $true)) { "page in $path" }
            }
        }
    }

    It 'is the only code that opens a protected value or reads for the page' {
        Test-Path -LiteralPath (Join-Path $script:repo 'Strongbox/Private/Gate.ps1') | Should -BeTrue
        Get-GateBreach $script:repo | Should -BeNullOrEmpty
    }

    It 'has a scan that catches each breach and allows the files that may' {
        $root = Join-Path $TestDrive 'source'
        $files = @{
            'Strongbox/Private/Gate.ps1'  = "[ProtectedData]::Unprotect(`$b); if (`$Use -eq 'page') { }"
            'Strongbox/Private/Store.ps1' = '[ProtectedData]::Protect($b)'
            'Strongbox/Private/Page.ps1'  = 'Read-StrongboxValue -Record $r -Use page'
            'Tests/Any.Tests.ps1'         = '[ProtectedData]::Unprotect($b)'
            'Strongbox/Public/A.ps1'      = '$m = "unprotect"'
            'Strongbox/Public/B.ps1'      = '[ProtectedData]::Protect($b)'
            'Strongbox/Public/C.ps1'      = 'Read-StrongboxValue -Record $r -Use page'
            'Strongbox/Public/D.ps1'      = '$p = @{ Use = "Page" }; Read-StrongboxValue @p'
            'ui/E.ps1'                    = 'Read-StrongboxValue $r -U:page'
            'Strongbox/Public/F.ps1'      = '# The page is opened elsewhere.'
        }
        foreach ($path in $files.Keys) {
            $null = New-Item -ItemType Directory -Force -Path (Split-Path (Join-Path $root $path))
            [IO.File]::WriteAllText((Join-Path $root $path), $files[$path])
        }
        Get-GateBreach $root | Sort-Object | Should -Be @(
            'page in Strongbox/Public/C.ps1', 'page in Strongbox/Public/D.ps1', 'page in ui/E.ps1',
            'ProtectedData in Strongbox/Public/B.ps1', 'Unprotect in Strongbox/Public/A.ps1')
    }
}
