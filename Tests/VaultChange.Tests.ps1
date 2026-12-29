#Requires -Version 7.0
#Requires -Modules Pester

# These tests run a copy of the module in which Tests/fixtures/FakeStore.ps1 stands in for the vault,
# in this process and in every helper process. The real SecretStore is tested by Tests/probe.

BeforeAll {
    $savedEnvironment = @{}
    foreach ($name in 'STRONGBOX_HOME', 'FAKE_STORE', 'FAKE_STORE_ORDERS') { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name) }

    $moduleCopy = Join-Path $TestDrive 'module' 'Strongbox'
    New-Item -ItemType Directory -Path (Split-Path $moduleCopy) | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..' 'Strongbox') -Destination $moduleCopy -Recurse
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures' 'FakeStore.ps1') -Destination $moduleCopy
    Add-Content -LiteralPath (Join-Path $moduleCopy 'Strongbox.psm1') -Value '. (Join-Path $PSScriptRoot ''FakeStore.ps1'')'
    $moduleFile = Join-Path $moduleCopy 'Strongbox.psd1'
    Get-Module Strongbox | Remove-Module -Force
    Import-Module $moduleFile -Force

    $letters = -join [char[]](0xE6, 0xDF, 0x17D, 0x3A9, 0x65E5, 0xD83D, 0xDE00)

    function Set-Order([string] $Name) { Set-Content -LiteralPath (Join-Path $orders $Name) -Value '' }
    function Get-Store { InModuleScope Strongbox { Read-FakeStore } }
    function Invoke-Change([object[]] $Changes) {
        InModuleScope Strongbox -Parameters @{ Changes = $Changes } { param($Changes) Invoke-StrongboxVaultChange -Changes $Changes }
    }
    function New-Set([string] $Name, [string] $Value, [hashtable] $Metadata = @{ Owner = 'me' }) {
        @{ Action = 'set'; InternalName = $Name; Value = $Value; Metadata = $Metadata }
    }
    function Get-Trace { Get-Content -LiteralPath (Join-Path $orders 'trace') | ConvertFrom-Json }
    function Start-Child([string] $Code) {
        $script = Join-Path $TestDrive "$([guid]::NewGuid()).ps1"
        Set-Content -LiteralPath $script -Value 'param($ModuleFile)', '$ErrorActionPreference = "Stop"', 'Import-Module $ModuleFile', $Code
        $start = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $script, $moduleFile) { $start.ArgumentList.Add($argument) }
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $start.RedirectStandardError = $start.RedirectStandardInput = $true
        $process = [System.Diagnostics.Process]::Start($start)
        @{ process = $process; output = $process.StandardOutput.ReadToEndAsync(); errors = $process.StandardError.ReadToEndAsync() }
    }
    function Wait-Child($Child) {
        $Child.process.WaitForExit()
        $Child.process.ExitCode | Should -Be 0 -Because $Child.errors.Result
        $Child.output.Result
    }
    function Wait-Until([scriptblock] $Condition) {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not (& $Condition)) {
            if ($clock.Elapsed.TotalSeconds -gt 60) { throw "This did not come true: $Condition" }
            Start-Sleep -Milliseconds 20
        }
    }
}

AfterAll {
    Get-Module Strongbox | Remove-Module -Force
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name]) }
}

Describe 'Invoke-StrongboxLocked' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid())
        $localHome = Join-Path $root 'home'
        $store = Join-Path $root 'store'
        $orders = Join-Path $root 'orders'
        New-Item -ItemType Directory -Path $localHome, $store, $orders | Out-Null
        $env:STRONGBOX_HOME = $localHome
        $env:FAKE_STORE = $store
        $env:FAKE_STORE_ORDERS = $orders
    }

    It 'holds vault.lock while the block runs, returns its output and frees the lock' {
        InModuleScope Strongbox {
            $path = Get-StrongboxLocalPath -Item 'vault.lock'
            Invoke-StrongboxLocked -Do { [bool](Open-StrongboxFileAlone -Path $path); 'out' } | Should -Be $false, 'out'
            $free = Open-StrongboxFileAlone -Path $path
            $free | Should -Not -BeNullOrEmpty
            $free.Dispose()
        }
    }

    It 'does not wait for itself, and an inner call does not free the lock' {
        InModuleScope Strongbox {
            $path = Get-StrongboxLocalPath -Item 'vault.lock'
            Invoke-StrongboxLocked -Do {
                Invoke-StrongboxLocked -Do { 'inner' }
                [bool](Open-StrongboxFileAlone -Path $path)
            } | Should -Be 'inner', $false
        }
    }

    It 'frees the lock after an error in the block' {
        InModuleScope Strongbox {
            { Invoke-StrongboxLocked -Do { throw 'broken' } } | Should -Throw 'broken'
            $script:StrongboxLockDepth | Should -Be 0
            Invoke-StrongboxLocked -Do { 'again' } | Should -Be 'again'
        }
    }

    It 'waits 60 seconds, then throws and names the wait' {
        InModuleScope Strongbox {
            $script:StrongboxLockWait.TotalSeconds | Should -Be 60
            $script:StrongboxLockWait = [timespan]::FromSeconds(1)
            $other = Open-StrongboxFileAlone -Path (Get-StrongboxLocalPath -Item 'vault.lock')
            try { { Invoke-StrongboxLocked -Do { 'ran' } } | Should -Throw '*not free within 1 seconds*' }
            finally { $other.Dispose(); $script:StrongboxLockWait = [timespan]::FromSeconds(60) }
        }
    }

    It 'waits for a helper that still writes after its caller died' {
        InModuleScope Strongbox {
            $script:StrongboxLockWait = [timespan]::FromSeconds(1)
            $writing = Open-StrongboxFileAlone -Path (Get-StrongboxLocalPath -Item 'vault.write.lock')
            try { { Invoke-StrongboxLocked -Do { 'ran' } } | Should -Throw '*not free*' }
            finally { $writing.Dispose(); $script:StrongboxLockWait = [timespan]::FromSeconds(60) }
            Invoke-StrongboxLocked -Do { 'ran' } | Should -Be 'ran'
        }
    }

    It 'lets an older ticket go first, unless its process is gone or past its waiting time' {
        InModuleScope Strongbox {
            $queue = Get-StrongboxLocalPath -Item 'vault.queue'
            New-Item -ItemType Directory -Path $queue | Out-Null
            $now = [System.Diagnostics.Stopwatch]::GetTimestamp()
            $second = [System.Diagnostics.Stopwatch]::Frequency
            $mine = '{0:D19}-mine' -f $now

            $gone = Join-Path $queue ('{0:D19}-gone' -f ($now - $second))
            Set-Content -LiteralPath $gone -Value ''
            Test-StrongboxFirstInLine -Queue $queue -TicketName $mine | Should -BeTrue
            $gone | Should -Not -Exist

            $younger = Open-StrongboxFileAlone -Path (Join-Path $queue ('{0:D19}-younger' -f ($now + $second)))
            Test-StrongboxFirstInLine -Queue $queue -TicketName $mine | Should -BeTrue

            $older = Open-StrongboxFileAlone -Path (Join-Path $queue ('{0:D19}-older' -f ($now - $second)))
            Test-StrongboxFirstInLine -Queue $queue -TicketName $mine | Should -BeFalse
            $older.Dispose()

            $stuck = Open-StrongboxFileAlone -Path (Join-Path $queue ('{0:D19}-stuck' -f ($now - 61 * $second)))
            Remove-Item -LiteralPath $older.Name
            Test-StrongboxFirstInLine -Queue $queue -TicketName $mine | Should -BeTrue
            $stuck.Dispose(); $younger.Dispose()
        }
    }

    It 'serves eight processes that ask without a pause in the order they came' {
        $log = Join-Path $root 'log'
        $children = foreach ($caller in 1..8) {
            Start-Child @"
& (Get-Module Strongbox) {
    foreach (`$n in 1..12) {
        `$asked = [System.Diagnostics.Stopwatch]::GetTimestamp()
        Invoke-StrongboxLocked -Do {
            [System.IO.File]::AppendAllText('$log', "$caller `$asked `$([System.Diagnostics.Stopwatch]::GetTimestamp())``n")
            Start-Sleep -Milliseconds 40
        }
    }
}
"@
        }
        foreach ($child in $children) { Wait-Child $child | Out-Null }

        $turns = @(Get-Content -LiteralPath $log | ForEach-Object { $c, $a, $g = $_ -split ' '; [pscustomobject]@{ Caller = $c; Asked = [long]$a; Got = [long]$g } })
        $turns.Count | Should -Be 96
        $most = ($turns | ForEach-Object {
                $turn = $_
                @($turns | Where-Object { $_.Got -gt $turn.Asked -and $_.Got -lt $turn.Got }).Count
            } | Measure-Object -Maximum).Maximum
        # Seven others wait at most. A process that is slow to take its ticket can see a few more.
        $most | Should -BeLessOrEqual 14
        Get-ChildItem -LiteralPath (Join-Path $localHome 'vault.queue') | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-StrongboxVaultChange' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid())
        $localHome = Join-Path $root 'home'
        $store = Join-Path $root 'store'
        $orders = Join-Path $root 'orders'
        New-Item -ItemType Directory -Path $localHome, $store, $orders | Out-Null
        $env:STRONGBOX_HOME = $localHome
        $env:FAKE_STORE = $store
        $env:FAKE_STORE_ORDERS = $orders
    }

    It 'saves values and notes unchanged, also when they look like something else' {
        $values = @{
            'tools.Letters' = "v-$letters"
            'tools.Date' = '2026-01-02T03:04:05.0000000Z'
            'tools.Lines' = "a`r`nb`t`"'`$x\ "
            'tools.Json' = '{"a":[1]}'
            'tools.Empty' = ''
        }
        $notes = @{ Owner = "n-$letters"; RotationDays = 90; LastRotated = '2026-01-02T03:04:05.0000000Z' }
        Invoke-Change @($values.Keys | ForEach-Object { New-Set $_ $values[$_] $notes }) | Should -BeNullOrEmpty

        $held = Get-Store
        $held.Count | Should -Be $values.Count
        foreach ($name in $values.Keys) {
            $held[$name].value | Should -BeExactly $values[$name]
            $held[$name].metadata.Owner | Should -BeExactly $notes.Owner
            $held[$name].metadata.RotationDays | Should -Be 90
            $held[$name].metadata.LastRotated | Should -BeExactly $notes.LastRotated
        }
    }

    It 'takes objects as well as tables, and a text that came from a file' {
        $file = Join-Path $root 'value.txt'
        Set-Content -LiteralPath $file -Value 'from-file'
        Invoke-Change ([pscustomobject]@{ Action = 'set'; InternalName = 'tools.A'; Value = (Get-Content -LiteralPath $file); Metadata = $null })
        (Get-Store)['tools.A'].value | Should -BeExactly 'from-file'
        (Get-Store)['tools.A'].metadata.Count | Should -Be 0
    }

    It 'removes an item, also one that is gone already' {
        Invoke-Change (New-Set 'tools.A' 'a'), (New-Set 'tools.B' 'b')
        Invoke-Change @{ Action = 'remove'; InternalName = 'tools.A' }, @{ Action = 'remove'; InternalName = 'tools.Never' }
        (Get-Store).Keys | Should -Be 'tools.B'
    }

    It 'leaves out and names a change whose Expected no longer fits, and makes the others' {
        Invoke-Change (New-Set 'tools.A' 'old'), (New-Set 'tools.B' 'old'), (New-Set 'tools.C' 'old')
        $leftOut = Invoke-Change @(
            (New-Set 'tools.A' 'new') + @{ Expected = 'old' }
            (New-Set 'tools.B' 'new') + @{ Expected = 'OLD' }
            (New-Set 'tools.C' 'new') + @{ Expected = $null }
            (New-Set 'tools.D' 'new') + @{ Expected = $null }
            (New-Set 'tools.E' 'new') + @{ Expected = 'old' }
            @{ Action = 'remove'; InternalName = 'tools.F'; Expected = 'old' }
        )
        $leftOut | Should -Be 'tools.B', 'tools.C', 'tools.E', 'tools.F'
        $held = Get-Store
        $held['tools.A'].value | Should -Be 'new'
        $held['tools.B'].value | Should -Be 'old'
        $held['tools.C'].value | Should -Be 'old'
        $held['tools.D'].value | Should -Be 'new'
        $held.ContainsKey('tools.E') | Should -BeFalse
    }

    It 'refuses <Case> and changes nothing' -ForEach @(
        @{ Case = 'an unknown action'; Change = @{ Action = 'move'; InternalName = 'tools.A' } }
        @{ Case = 'a missing name'; Change = @{ Action = 'set'; Value = 'a' } }
        @{ Case = 'a missing value'; Change = @{ Action = 'set'; InternalName = 'tools.A'; Value = $null } }
        @{ Case = 'one name twice'; Change = @(@{ Action = 'remove'; InternalName = 'tools.A' }, @{ Action = 'remove'; InternalName = 'TOOLS.a' }) }
    ) {
        { Invoke-Change $Change } | Should -Throw
        Join-Path $store 'storefile' | Should -Not -Exist
    }

    It 'names a change on the second try when the store then holds neither the expected value nor its own' {
        Set-Order 'spoil-value'
        Invoke-Change ((New-Set 'tools.A' 'right') + @{ Expected = $null }) | Should -Be 'tools.A'
    }

    It 'saves on the second try' {
        Set-Order 'spoil-value'
        Invoke-Change (New-Set 'tools.A' 'right')
        (Get-Store)['tools.A'].value | Should -BeExactly 'right'
    }

    It 'throws "was not saved" when the second try does not hold either' {
        Set-Order 'spoil-value-always'
        { Invoke-Change (New-Set 'tools.A' 'secret-one'), @{ Action = 'remove'; InternalName = 'tools.B' } } |
            Should -Throw "'tools.A' was not saved*"
        Set-Order 'refuse-value'
        $thrown = { Invoke-Change (New-Set 'tools.A' 'secret-one') } | Should -Throw "'tools.A' was not saved*refused*" -PassThru
        "$thrown" | Should -Not -BeLike '*secret-one*'
    }

    It 'gets through a long list when one process can write only two notes' {
        Set-Order 'two-notes-only'
        $changes = foreach ($n in 1..5) { (New-Set "tools.N$n" "v$n") + @{ Expected = $null } }
        Invoke-Change $changes | Should -BeNullOrEmpty
        $held = Get-Store
        foreach ($n in 1..5) { $held["tools.N$n"].metadata.Owner | Should -Be 'me' }
    }

    It 'throws when the helper is killed between the value and the note, and the next save works' {
        Invoke-Change (New-Set 'tools.Before' 'b')
        Set-Order 'die-before-note'
        { Invoke-Change (New-Set 'tools.A' 'a') } | Should -Throw "'tools.A' was not saved*exit code*"
        Invoke-Change (New-Set 'tools.A' 'a2')
        $held = Get-Store
        $held['tools.A'].value | Should -Be 'a2'
        $held['tools.A'].metadata.Owner | Should -Be 'me'
        $held['tools.Before'].metadata.Owner | Should -Be 'me'
    }

    It 'leaves a store that opens with every earlier item when the helper is killed while it writes the store' {
        Invoke-Change (New-Set 'tools.One' '1'), (New-Set 'tools.Two' '2')
        Invoke-Change (New-Set 'tools.Three' '3')
        Set-Order 'die-in-write'
        { Invoke-Change (New-Set 'tools.Four' '4') } | Should -Throw "'tools.Four' was not saved*"
        $held = Get-Store
        ($held.Keys | Sort-Object) -join ' ' | Should -Be 'tools.One tools.Three tools.Two'
        $held['tools.Three'].metadata.Owner | Should -Be 'me'
    }

    It 'mends a store that another process left cut off, before the next save' {
        Invoke-Change (New-Set 'tools.One' '1')
        Invoke-Change (New-Set 'tools.Two' '2')
        $file = Join-Path $store 'storefile'
        [System.IO.File]::WriteAllBytes($file, [System.IO.File]::ReadAllBytes($file)[0..80])
        Invoke-Change (New-Set 'tools.Three' '3')
        ((Get-Store).Keys | Sort-Object) -join ' ' | Should -Be 'tools.One tools.Three tools.Two'
    }

    It 'keeps the files it found when the last good ones do not open either' {
        Invoke-Change (New-Set 'tools.One' '1')
        Set-Content -LiteralPath (Join-Path $store 'storefile') -Value 'found' -NoNewline
        Set-Content -LiteralPath (Join-Path $store 'last-good-storefile') -Value 'bad' -NoNewline
        { Invoke-Change (New-Set 'tools.Two' '2') } | Should -Throw '*was not saved*integrity*'
        Get-Content -LiteralPath (Join-Path $store 'storefile') -Raw | Should -BeExactly 'found'
    }

    It 'shows no value in the arguments or the environment of its processes, nor in the local folder' {
        $value = "hidden-$([guid]::NewGuid())"
        Invoke-Change (New-Set 'tools.A' $value)
        $trace = @(Get-Trace)
        $trace.call | Should -Contain 'set'
        $trace.call | Should -Contain 'get'
        @($trace.process | Select-Object -Unique).Count | Should -Be 2
        $trace.process | Should -Not -Contain $PID
        foreach ($seen in $trace) {
            $seen.arguments -join ' ' | Should -BeLike '*VaultChange.ps1*'
            ($seen.arguments + $seen.environment) -join "`n" | Should -Not -BeLike "*$value*"
        }
        Get-ChildItem -LiteralPath $localHome -Recurse -File | Get-Content -Raw | Should -Not -BeLike "*$value*"
    }

    It 'keeps every value of two processes that save at once' {
        $children = foreach ($caller in 1, 2) {
            Start-Child "foreach (`$n in 1..3) { Set-StrongboxSecret -Name `"tools.C$caller.`$n`" -Value `"v$caller-`$n`" -Owner 'c$caller' }"
        }
        foreach ($child in $children) { Wait-Child $child | Out-Null }
        $held = Get-Store
        $held.Count | Should -Be 6
        foreach ($caller in 1, 2) {
            foreach ($n in 1..3) {
                $held["tools.C$caller.$n"].value | Should -BeExactly "v$caller-$n"
                $held["tools.C$caller.$n"].metadata.Owner | Should -BeExactly "c$caller"
            }
        }
    }

    It 'gives a helper whose caller died before the request nothing to write' {
        Invoke-Change (New-Set 'tools.A' 'a')
        $child = Start-Child "& (Join-Path (Split-Path `$ModuleFile) 'Private' 'VaultChange.ps1') -HelperRole write"
        Wait-Until { $child.output.IsCompleted -or -not (InModuleScope Strongbox { $f = Open-StrongboxFileAlone -Path (Get-StrongboxLocalPath -Item 'vault.write.lock'); if ($f) { $f.Dispose(); $true } }) }
        $child.process.StandardInput.Close()
        Wait-Child $child | Should -Not -BeLike '*REPLY*'
        (Get-Store).Count | Should -Be 1
    }
}

Describe 'Set-StrongboxSecret' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid())
        $localHome = Join-Path $root 'home'
        $store = Join-Path $root 'store'
        $orders = Join-Path $root 'orders'
        New-Item -ItemType Directory -Path $localHome, $store, $orders | Out-Null
        $env:STRONGBOX_HOME = $localHome
        $env:FAKE_STORE = $store
        $env:FAKE_STORE_ORDERS = $orders
    }

    It 'saves through the helper with its notes and returns nothing' {
        $before = [datetime]::UtcNow
        Set-StrongboxSecret -Name 'tools.A' -Value "v-$letters" -Owner 'me' -RotationDays 30 | Should -BeNullOrEmpty
        $item = (Get-Store)['tools.A']
        $item.value | Should -BeExactly "v-$letters"
        $item.metadata.Owner | Should -Be 'me'
        $item.metadata.RotationDays | Should -Be 30
        [datetime]::Parse($item.metadata.LastRotated).ToUniversalTime() | Should -BeGreaterOrEqual $before
    }

    It 'throws when the save does not hold' {
        Set-Order 'spoil-value-always'
        { Set-StrongboxSecret -Name 'tools.A' -Value 'a' } | Should -Throw '*was not saved*'
    }
}
