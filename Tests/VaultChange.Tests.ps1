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

    function Set-Order([string] $Name, [string] $Text) { Set-Content -LiteralPath (Join-Path $orders $Name) -Value $Text }
    function Initialize-Store([hashtable] $Values) {
        # A store with its last good copy, made in this process because each helper takes a second.
        InModuleScope Strongbox -Parameters @{ Values = $Values } {
            param($Values)
            $items = @{}
            foreach ($name in $Values.Keys) { $items[$name] = @{ value = $Values[$name]; metadata = @{ Owner = 'me' } } }
            Write-FakeStore $items
            Open-StrongboxStore
        }
    }
    function Get-StoreName { ((Get-Store).Keys | Sort-Object) -join ' ' }
    function Get-Told([object[]] $Changes) {
        # The warnings of a change and then its error, as texts.
        $told = [System.Collections.Generic.List[string]]::new()
        try { Invoke-Change $Changes 3>&1 | ForEach-Object { $told.Add("$_") } } catch { $told.Add("ERROR $_") }
        , $told.ToArray()
    }
    function Get-Kept([string] $Filter) { Get-ChildItem -LiteralPath $store -Filter $Filter | Sort-Object Name }
    function Remove-StoreFile([string[]] $Name) { foreach ($one in $Name) { Remove-Item -LiteralPath (Join-Path $store $one) } }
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

    It 'does not run the block without the lock when the caller silences errors' {
        # In a process of its own: inside a try, as in a test, no error is silenced.
        $child = Start-Child @'
$ErrorActionPreference = 'SilentlyContinue'
& (Get-Module Strongbox) {
    $script:StrongboxLockWait = [timespan]::FromSeconds(1)
    $other = Open-StrongboxFileAlone -Path (Get-StrongboxLocalPath -Item 'vault.lock')
    Invoke-StrongboxLocked -Do { 'block ran' }
    'went on'
}
'@
        $child.process.WaitForExit()
        $child.errors.Result | Should -Match 'in use by another Strongbox process and was not free'
        $child.output.Result | Should -Not -BeLike '*block ran*'
        $child.output.Result | Should -Not -BeLike '*went on*'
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
    # Notes when the ticket of a turn is open and locked. The fourth ticket of caller 1 comes late.
    `$script:openAlone = `${function:Open-StrongboxFileAlone}
    function script:Open-StrongboxFileAlone {
        param(`$Path, [System.IO.FileOptions] `$Options = 'None')
        if (`$Options -eq 'DeleteOnClose') {
            `$script:tries++
            if ($caller -eq 1 -and `$script:turn -eq 4) { Start-Sleep -Milliseconds 600 }
        }
        `$file = & `$script:openAlone -Path `$Path -Options `$Options
        if (`$file -and `$Options -eq 'DeleteOnClose' -and -not `$script:ticketAt) { `$script:ticketAt = [System.Diagnostics.Stopwatch]::GetTimestamp() }
        `$file
    }
    foreach (`$n in 1..12) {
        `$script:turn = `$n; `$script:tries = 0; `$script:ticketAt = 0
        `$asked = [System.Diagnostics.Stopwatch]::GetTimestamp()
        Invoke-StrongboxLocked -Do {
            [System.IO.File]::AppendAllText('$log', "$caller `$n `$asked `$script:ticketAt `$([System.Diagnostics.Stopwatch]::GetTimestamp()) `$script:tries``n")
            Start-Sleep -Milliseconds 40
        }
    }
}
"@
        }
        foreach ($child in $children) { Wait-Child $child | Out-Null }

        $turns = @(Get-Content -LiteralPath $log | ForEach-Object {
                $c, $n, $a, $t, $g, $tries = $_ -split ' '
                [pscustomobject]@{ Caller = $c; Turn = $n; Asked = [long]$a; Ticket = [long]$t; Got = [long]$g; Tries = $tries; BeforeTicket = 0; AfterTicket = 0 }
            })
        $turns.Count | Should -Be 96
        foreach ($turn in $turns) {
            $turn.BeforeTicket = @($turns | Where-Object { $_.Got -gt $turn.Asked -and $_.Got -le $turn.Ticket }).Count
            $turn.AfterTicket = @($turns | Where-Object { $_.Got -gt $turn.Ticket -and $_.Got -lt $turn.Got }).Count
        }
        $ms = [System.Diagnostics.Stopwatch]::Frequency / 1000
        Write-Host 'Fairness, the turns that saw the most others served since they asked:'
        foreach ($turn in $turns | Sort-Object { $_.BeforeTicket + $_.AfterTicket } -Descending | Select-Object -First 6) {
            Write-Host ('  caller {0} turn {1}: {2} before its ticket ({3:n0} ms), {4} after it ({5:n0} ms), ticket tries {6}' -f $turn.Caller, $turn.Turn,
                $turn.BeforeTicket, (($turn.Ticket - $turn.Asked) / $ms), $turn.AfterTicket, (($turn.Got - $turn.Ticket) / $ms), $turn.Tries)
        }
        $most = ($turns.AfterTicket | Measure-Object -Maximum).Maximum
        Write-Host "  most served after a ticket: $most; turns that needed more than one ticket try: $(@($turns | Where-Object Tries -ne '1').Count)"
        # Once the ticket is there, each of the seven others goes first at most once.
        $most | Should -BeLessOrEqual 7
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

    It 'accepts date notes, which the store gives back as dates' {
        $dates = '2026-01-02T03:04:05.1234567Z', '2026-01-02T03:04:05.1234560Z', '2026-01-02T03:04:05.0000000Z',
            '2026-01-02T03:04:05+05:30', '2026-01-02'
        $changes = @(foreach ($n in 0..4) { New-Set "tools.N$n" 'a' @{ LastRotated = $dates[$n] } })
        $lines = @(InModuleScope Strongbox -Parameters @{ Changes = $changes } {
                param($Changes)
                $VerbosePreference = 'Continue'
                Invoke-StrongboxVaultChange -Changes $Changes 4>&1 | Where-Object { "$_" -like 'Save run*' } | ForEach-Object { "$_" }
            })
        $lines.Count | Should -Be 1
        $lines[0] | Should -BeLike 'Save run 1 *all held'
        $held = Get-Store
        foreach ($n in 0..4) { $held["tools.N$n"].metadata.LastRotated | Should -BeExactly $dates[$n] }
    }

    It 'still sees a date note that is another moment' {
        InModuleScope Strongbox {
            $change = @{ action = 'set'; name = 'tools.A'; value = 'a'; metadata = @{ LastRotated = '2026-01-02T03:04:05.1234560Z' } }
            $item = @{ value = 'a'; metadata = @{ LastRotated = '2026-01-02T03:04:05.123457Z' } }
            Get-StrongboxChangeDifference -Change $change -Item $item | Should -Be 'the notes LastRotated differ'
        }
    }

    It 'names what differs: <Differs>' -ForEach @(
        @{ Order = 'spoil-value-always'; Differs = 'holds something else now: the value differs' }
        @{ Order = 'spoil-note-always'; Differs = 'was saved, but the notes Owner differ' }
        @{ Order = 'refuse-value'; Differs = 'was not saved: it is missing' }
    ) {
        Set-Order $Order
        $thrown = { Invoke-Change (New-Set 'tools.A' 'hidden-value' @{ Owner = 'hidden-note'; RotationDays = 30 }) } |
            Should -Throw "'tools.A' $Differs.*" -PassThru
        "$thrown" | Should -Not -Match 'hidden-|spoiled'
    }

    It 'tells the time and the difference of each run in the verbose stream' {
        Set-Order 'spoil-value-always'
        $lines = [System.Collections.Generic.List[string]]::new()
        { Set-StrongboxSecret -Name 'tools.A' -Value 'hidden-value' -Verbose 4>&1 | ForEach-Object { $lines.Add("$_") } } | Should -Throw
        $runs = @($lines | Where-Object { $_ -like 'Save run*' })
        $runs.Count | Should -Be 2
        $runs[1] | Should -Match "^Save run 2 took \d+ ms: 'tools.A' holds something else now: the value differs$"
        $lines -join "`n" | Should -Not -Match 'hidden-'
    }

    It 'takes objects as well as tables, and a text that came from a file' {
        $file = Join-Path $root 'value.txt'
        Set-Content -LiteralPath $file -Value 'from-file'
        Invoke-Change ([pscustomobject]@{ Action = 'set'; InternalName = 'tools.A'; Value = (Get-Content -LiteralPath $file); Metadata = $null })
        (Get-Store)['tools.A'].value | Should -BeExactly 'from-file'
        (Get-Store)['tools.A'].metadata.Count | Should -Be 0
    }

    It 'removes an item, also one that is gone already' {
        Initialize-Store @{ 'tools.A' = 'a'; 'tools.B' = 'b' }
        Invoke-Change @{ Action = 'remove'; InternalName = 'tools.A' }, @{ Action = 'remove'; InternalName = 'tools.Never' }
        (Get-Store).Keys | Should -Be 'tools.B'
    }

    It 'leaves out and names a change whose Expected no longer fits, and makes the others' {
        Initialize-Store @{ 'tools.A' = 'old'; 'tools.B' = 'old'; 'tools.C' = 'old' }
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

    It 'refuses a text that is not valid Unicode and names the item: <Case>' -ForEach @(
        @{ Case = 'value'; Name = 'tools.A'; Value = "hidden$([char]0xD83D)"; Note = 'n' }
        @{ Case = 'note'; Name = 'tools.A'; Value = 'hidden'; Note = "hidden$([char]0xDE00)" }
        @{ Case = 'name'; Name = "tools.A$([char]0xD83D)"; Value = 'hidden'; Note = 'n' }
    ) {
        $thrown = { Invoke-Change (New-Set $Name $Value @{ Owner = $Note }) } | Should -Throw "*'$Name'*not valid Unicode*" -PassThru
        "$thrown" | Should -Not -BeLike '*hidden*'
        Join-Path $store 'storefile' | Should -Not -Exist
    }

    It 'throws and writes nothing on the second try when the store then holds neither the expected value nor its own' {
        Set-Order 'spoil-value'
        { Invoke-Change ((New-Set 'tools.A' 'right') + @{ Expected = $null }) } | Should -Throw "'tools.A' holds something else now*"
        (Get-Store)['tools.A'].value | Should -Be 'spoiled'
    }

    It 'names in an error also what was left out' {
        Initialize-Store @{ 'tools.A' = 'old' }
        Set-Order 'refuse-value'
        { Invoke-Change ((New-Set 'tools.A' 'new') + @{ Expected = 'other' }), (New-Set 'tools.B' 'b') } |
            Should -Throw "'tools.B' was not saved*Left out*'tools.A'*"
    }

    It 'tells the true outcome when a process dies: <Point>' -ForEach @(
        @{ Point = 'write open'; Holds = 'old'; Told = "ERROR 'tools.A' was not saved. *exit code*" }
        @{ Point = 'cut write STATE'; Holds = 'old'; Told = "ERROR 'tools.A' was not saved. *exit code*" }
        @{ Point = 'write set'; Holds = 'old'; Told = "ERROR 'tools.A' was not saved: the value differs. *exit code*" }
        @{ Point = 'write noted'; Holds = 'new'; Told = $null }
        @{ Point = 'cut write REPLY'; Holds = 'new'; Told = $null }
        @{ Point = 'read open'; Holds = 'new'; Told = $null }
        @{ Point = 'cut read REPLY'; Holds = 'new'; Told = $null }
    ) {
        Initialize-Store @{ 'tools.A' = 'old' }
        Set-Order 'die-at' $Point
        $heard = Get-Told (New-Set 'tools.A' 'new')
        Join-Path $orders 'die-at' | Should -Not -Exist
        if ($Told) { $heard.Count | Should -Be 1; $heard[0] | Should -BeLike $Told } else { $heard | Should -BeNullOrEmpty }
        (Get-Store)['tools.A'].value | Should -Be $Holds
    }

    It 'says that a save could not be checked when no read-back works' {
        Set-Order 'die-at-always' 'read open'
        { Invoke-Change (New-Set 'tools.A' 'a') } | Should -Throw "'tools.A' may have been saved: it could not be checked*exit code*"
        (Get-Store)['tools.A'].value | Should -Be 'a'
    }

    It 'saves on the second try' {
        Set-Order 'spoil-value'
        Invoke-Change (New-Set 'tools.A' 'right')
        (Get-Store)['tools.A'].value | Should -BeExactly 'right'
    }

    It 'throws when the second try does not hold either, and shows no value' {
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
        Initialize-Store @{ 'tools.Before' = 'b' }
        Set-Order 'die-before-note'
        { Invoke-Change (New-Set 'tools.A' 'a') } | Should -Throw "'tools.A' was saved, but the notes Owner differ*exit code*"
        Invoke-Change (New-Set 'tools.A' 'a2')
        $held = Get-Store
        $held['tools.A'].value | Should -Be 'a2'
        $held['tools.A'].metadata.Owner | Should -Be 'me'
        $held['tools.Before'].metadata.Owner | Should -Be 'me'
    }

    It 'leaves a store that opens with every earlier item when the helper is killed while it writes the store' {
        Initialize-Store @{ 'tools.One' = '1'; 'tools.Two' = '2' }
        Invoke-Change (New-Set 'tools.Three' '3')
        Set-Order 'die-in-write'
        { Invoke-Change (New-Set 'tools.Four' '4') } | Should -Throw "'tools.Four' was not saved: it is missing*exit code*"
        $held = Get-Store
        ($held.Keys | Sort-Object) -join ' ' | Should -Be 'tools.One tools.Three tools.Two'
        $held['tools.Three'].metadata.Owner | Should -Be 'me'
    }

    It 'waits 5 seconds before it calls a store damaged' {
        InModuleScope Strongbox { $script:RealStoreWait.TotalSeconds | Should -Be 5 }
    }

    It 'puts the last good copy back when <Missing> is missing' -ForEach @(
        @{ Missing = 'storefile' }
        @{ Missing = 'storeaux' }
        @{ Missing = 'storefile and storeaux' }
    ) {
        Initialize-Store @{ 'tools.One' = '1' }
        Remove-StoreFile ($Missing -split ' and ')
        $told = Get-Told (New-Set 'tools.Two' '2')
        $told.Count | Should -Be 1
        $told[0] | Should -BeLike '*last good copy back*'
        Get-StoreName | Should -Be 'tools.One tools.Two'
        (Get-Store)['tools.One'].value | Should -Be '1'
    }

    It 'puts the last good copy back and saves again when the store file vanishes before the read-back' {
        Initialize-Store @{ 'tools.One' = '1' }
        Set-Order 'vanish-before-read'
        $told = Get-Told (New-Set 'tools.Two' '2')
        $told.Count | Should -Be 1
        $told[0] | Should -BeLike '*last good copy back*'
        Get-StoreName | Should -Be 'tools.One tools.Two'
    }

    It 'makes a new last good copy when the old one is <State>' -ForEach @(
        @{ State = 'missing' }
        @{ State = 'cut off' }
    ) {
        Initialize-Store @{ 'tools.One' = '1' }
        $copy = Join-Path $store 'last-good-copy'
        if ($State -eq 'missing') { Remove-Item -LiteralPath $copy }
        else { Set-Content -LiteralPath $copy -Value (Get-Content -LiteralPath $copy -Raw).Substring(0, 60) }
        # What a process that died while it wrote the copy leaves.
        Set-Content -LiteralPath (Join-Path $store 'new-last-good-copy') -Value 'half'
        Get-Told (New-Set 'tools.Two' '2') | Should -BeNullOrEmpty
        Remove-StoreFile 'storefile'
        Invoke-Change (New-Set 'tools.Three' '3') 3>$null
        Get-StoreName | Should -Be 'tools.One tools.Three tools.Two'
    }

    It 'warns and saves when the last good copy cannot be renewed' {
        Initialize-Store @{ 'tools.One' = '1' }
        $copy = Get-Content -LiteralPath (Join-Path $store 'last-good-copy') -Raw
        Set-Order 'fail-file' 'last-good-copy'
        $told = Get-Told (New-Set 'tools.Two' '2')
        $told.Count | Should -Be 1
        $told[0] | Should -BeLike '*could not renew its last good copy*no room*'
        Get-StoreName | Should -Be 'tools.One tools.Two'
        Get-Content -LiteralPath (Join-Path $store 'last-good-copy') -Raw | Should -BeExactly $copy
    }

    It 'makes no copy of files that changed while the store was opened' {
        Initialize-Store @{ 'tools.One' = '1' }
        InModuleScope Strongbox {
            $before = [System.IO.File]::ReadAllText((Join-Path (Get-StrongboxStoreFolder) 'last-good-copy'))
            $opened = Read-StrongboxStoreFiles
            $opened.storeaux = [byte[]](1, 2, 3)
            Save-StrongboxStoreCopy -Opened $opened -Count 5 -Copy (Read-StrongboxStoreCopy)
            [System.IO.File]::ReadAllText((Join-Path (Get-StrongboxStoreFolder) 'last-good-copy')) | Should -BeExactly $before
        }
    }

    It 'keeps the files it found when the last good ones do not open either' {
        Initialize-Store @{ 'tools.One' = '1' }
        Set-Content -LiteralPath (Join-Path $store 'storefile') -Value 'found' -NoNewline
        Set-Content -LiteralPath (Join-Path $store 'storeaux') -Value 'found-key' -NoNewline
        Set-Content -LiteralPath (Join-Path $store 'last-good-copy') -Value '{"format":1,"count":1,"storefile":"YmFk","storeaux":"YmFk"}'
        { Invoke-Change (New-Set 'tools.Two' '2') } | Should -Throw '*was not saved*integrity*'
        Get-Content -LiteralPath (Join-Path $store 'storefile') -Raw | Should -BeExactly 'found'
        Get-Content -LiteralPath (Join-Path $store 'storeaux') -Raw | Should -BeExactly 'found-key'
        Get-Kept 'before-repair-*' | Should -BeNullOrEmpty
        Get-Kept 'notice-*' | Should -BeNullOrEmpty
    }

    It 'still has the files it found when it dies while it puts them back' {
        Initialize-Store @{ 'tools.One' = '1' }
        Set-Content -LiteralPath (Join-Path $store 'storefile') -Value 'found' -NoNewline
        Set-Content -LiteralPath (Join-Path $store 'last-good-copy') -Value '{"format":1,"count":1,"storefile":"YmFk","storeaux":"YmFk"}'
        Set-Order 'pass-one'
        Set-Order 'die-at' 'file storeaux'
        $told = Get-Told (New-Set 'tools.Two' '2')
        Join-Path $orders 'die-at' | Should -Not -Exist
        $told.Count | Should -Be 1
        $told[0] | Should -BeLike "ERROR 'tools.Two' was not saved. *exit code*"
        Get-Content -LiteralPath (Get-Kept 'before-repair-*-storefile')[0].FullName -Raw | Should -BeExactly 'found'
        (Get-Kept 'before-repair-*-storeaux').Count | Should -Be 1
        Get-Kept 'notice-*' | Should -BeNullOrEmpty
    }

    It 'loses no item and tells of the repair when the repair dies after it wrote <Point>' -ForEach @(
        @{ Point = 'before-repair-*-storeaux' }
        @{ Point = 'before-repair-*-storefile' }
        @{ Point = 'notice-*' }
        @{ Point = 'storeaux' }
        @{ Point = 'storefile' }
    ) {
        Initialize-Store @{ 'tools.One' = '1'; 'tools.Two' = '2' }
        $file = Join-Path $store 'storefile'
        $damaged = [System.IO.File]::ReadAllBytes($file)[0..80]
        [System.IO.File]::WriteAllBytes($file, $damaged)
        Set-Content -LiteralPath (Join-Path $store 'storeaux') -Value 'another key'
        Set-Order 'die-at' "file $Point"
        $told = Get-Told (New-Set 'tools.Three' '3')
        Join-Path $orders 'die-at' | Should -Not -Exist
        $told[-1] | Should -BeLike "ERROR 'tools.Three' was not saved. *exit code*"
        $told[0] | Should -BeLike '*last good copy back*'
        Get-StoreName | Should -Be 'tools.One tools.Two'
        [System.IO.File]::ReadAllBytes((Get-Kept 'before-repair-*-storefile')[0].FullName) | Should -Be $damaged
        Get-Told (New-Set 'tools.Three' '3') | Should -BeNullOrEmpty
        Get-StoreName | Should -Be 'tools.One tools.Three tools.Two'
    }

    It 'refuses a bad change also when the caller silences errors' {
        $child = Start-Child @'
$ErrorActionPreference = 'SilentlyContinue'
& (Get-Module Strongbox) {
    Invoke-StrongboxVaultChange -Changes @{ Action = 'set'; InternalName = 'tools.A'; Value = 'a' }, @{ Action = 'set'; InternalName = 'TOOLS.A'; Value = 'b' }
}
'@
        $child.process.WaitForExit()
        $child.errors.Result | Should -BeLike "*'TOOLS.A' stands twice*"
        Join-Path $store 'storefile' | Should -Not -Exist
    }

    It 'removes the only item without a warning and keeps no copy of it' {
        Initialize-Store @{ 'tools.One' = '1' }
        Get-Told @{ Action = 'remove'; InternalName = 'tools.One' } | Should -BeNullOrEmpty
        (Get-Store).Count | Should -Be 0
        Get-Kept 'kept-*' | Should -BeNullOrEmpty
        InModuleScope Strongbox { (Read-StrongboxStoreCopy).count | Should -Be 0 }
        Get-Told (New-Set 'tools.Two' '2') | Should -BeNullOrEmpty
    }

    It 'keeps a last good copy that has more items than the ones removed' {
        Initialize-Store @{ 'tools.One' = '1'; 'tools.Two' = '2' }
        InModuleScope Strongbox { $items = Read-FakeStore; $items.Remove('tools.Two'); Write-FakeStore $items }
        Set-Order 'fail-file' 'last-good-copy'
        $told = Get-Told @{ Action = 'remove'; InternalName = 'tools.One' }
        @($told | Where-Object { $_ -like '*no items*had 2*' }).Count | Should -Be 1
        @(Get-Kept 'kept-*').Count | Should -Be 2
    }

    It 'tells the outcome also when warnings stop the caller' {
        Initialize-Store @{ 'tools.One' = '1' }
        $file = Join-Path $store 'storefile'
        $damaged = [System.IO.File]::ReadAllBytes($file)[0..80]
        $change = { param($Changes) Invoke-StrongboxVaultChange -Changes $Changes -WarningAction Stop }

        [System.IO.File]::WriteAllBytes($file, $damaged)
        { InModuleScope Strongbox $change -Parameters @{ Changes = (New-Set 'tools.Two' '2'), ((New-Set 'tools.One' 'x') + @{ Expected = 'y' }) } } |
            Should -Throw "*'tools.Two' was saved.*Left out*'tools.One'*last good copy back*"
        Get-StoreName | Should -Be 'tools.One tools.Two'
        Get-Kept 'notice-*' | Should -BeNullOrEmpty

        [System.IO.File]::WriteAllBytes($file, $damaged)
        Set-Order 'refuse-value'
        { InModuleScope Strongbox $change -Parameters @{ Changes = @(New-Set 'tools.Three' '3') } } | Should -Throw "'tools.Three' was not saved*refused*"
        Get-Kept 'notice-*' | Should -BeNullOrEmpty
    }

    It 'keeps the last good copy with items beside an empty store and warns once' {
        Initialize-Store @{ 'tools.One' = '1'; 'tools.Two' = '2' }
        Remove-StoreFile 'storefile', 'storeaux'
        (Get-Store).Count | Should -Be 0
        $told = Get-Told (New-Set 'tools.Three' '3')
        $told.Count | Should -Be 1
        $told[0] | Should -BeLike '*no items*had 2*'
        Get-Told (New-Set 'tools.Four' '4') | Should -BeNullOrEmpty
        Get-StoreName | Should -Be 'tools.Four tools.Three'
        $kept = Get-Kept 'kept-*'
        $kept.Count | Should -Be 2
        foreach ($one in $kept) {
            $told[0] | Should -BeLike "*$($one.FullName)*"
            Copy-Item -LiteralPath $one.FullName -Destination (Join-Path $store ($one.Name -split '-')[-1])
        }
        Get-StoreName | Should -Be 'tools.One tools.Two'
    }

    It 'keeps the last good copy when the store file vanishes just before SecretStore opens it' {
        Initialize-Store @{ 'tools.One' = '1' }
        Set-Order 'vanish-before-open'
        $told = Get-Told (New-Set 'tools.Two' '2')
        $told.Count | Should -Be 1
        $told[0] | Should -BeLike '*no items*had 1*'
        Get-StoreName | Should -Be 'tools.Two'
        foreach ($one in Get-Kept 'kept-*') { Copy-Item -LiteralPath $one.FullName -Destination (Join-Path $store ($one.Name -split '-')[-1]) }
        Get-StoreName | Should -Be 'tools.One'
    }

    It 'keeps the last good copy when it cannot be kept under another name' {
        Initialize-Store @{ 'tools.One' = '1' }
        $copy = Get-Content -LiteralPath (Join-Path $store 'last-good-copy') -Raw
        Remove-StoreFile 'storefile', 'storeaux'
        (Get-Store).Count | Should -Be 0
        Set-Order 'fail-file' '*-storefile'
        $told = Get-Told @{ Action = 'remove'; InternalName = 'tools.None' }
        $told.Count | Should -Be 1
        $told[0] | Should -BeLike '*could not renew*no room*'
        Get-Content -LiteralPath (Join-Path $store 'last-good-copy') -Raw | Should -BeExactly $copy
    }

    It 'still has the items of the last good copy when the helper dies after it wrote <Point>' -ForEach @(
        @{ Point = 'kept-*-storeaux' }
        @{ Point = 'kept-*-storefile' }
        @{ Point = 'notice-*' }
        @{ Point = 'last-good-copy' }
    ) {
        Initialize-Store @{ 'tools.One' = '1'; 'tools.Two' = '2' }
        Remove-StoreFile 'storefile', 'storeaux'
        (Get-Store).Count | Should -Be 0
        Set-Order 'die-at' "file $Point"
        $told = Get-Told (New-Set 'tools.Three' '3')
        Join-Path $orders 'die-at' | Should -Not -Exist
        $told[-1] | Should -BeLike "ERROR 'tools.Three' was not saved. *exit code*"
        $told[0] | Should -BeLike '*no items*had 2*'
        Get-Told (New-Set 'tools.Three' '3') | Should -BeNullOrEmpty
        foreach ($file in 'storefile', 'storeaux') {
            Copy-Item -LiteralPath (Get-Kept "kept-*-$file")[-1].FullName -Destination (Join-Path $store $file)
        }
        Get-StoreName | Should -Be 'tools.One tools.Two'
    }

    Context 'When a program outside Strongbox saved an item since the last good copy' {
        BeforeEach {
            Initialize-Store @{ 'tools.One' = '1' }
            InModuleScope Strongbox {
                $items = Read-FakeStore
                $items['tools.Outside'] = @{ value = 'hidden-outside'; metadata = @{} }
                Write-FakeStore $items
            }
        }

        It 'waits for a failure that passes and rolls nothing back' {
            Set-Content -LiteralPath (Join-Path $orders 'failures-left') -Value 2
            Invoke-Change (New-Set 'tools.Two' '2') 3>&1 | Should -BeNullOrEmpty
            ((Get-Store).Keys | Sort-Object) -join ' ' | Should -Be 'tools.One tools.Outside tools.Two'
            Get-ChildItem -LiteralPath $store -Filter 'before-repair-*' | Should -BeNullOrEmpty
        }

        It 'throws and rolls nothing back while another program holds the store file' {
            $holder = [System.IO.FileStream]::new((Join-Path $store 'storefile'), 'Open', 'ReadWrite', 'None')
            try { { Invoke-Change (New-Set 'tools.Two' '2') } | Should -Throw '*was not saved*Unable to read from local store file*' }
            finally { $holder.Dispose() }
            ((Get-Store).Keys | Sort-Object) -join ' ' | Should -Be 'tools.One tools.Outside'
            Get-ChildItem -LiteralPath $store -Filter 'before-repair-*' | Should -BeNullOrEmpty
        }

        It 'throws and rolls nothing back when the error is: <Text>' -ForEach @(
            @{ Text = 'Strongbox vault not registered.' }
            @{ Text = 'A valid password is required to access the Microsoft.PowerShell.SecretStore vault.' }
            @{ Text = 'The specified module was not loaded because no valid module file was found.' }
        ) {
            Set-Content -LiteralPath (Join-Path $orders 'refuse-with-outside-item') -Value $Text -NoNewline
            { Invoke-Change (New-Set 'tools.Two' '2') } | Should -Throw "*was not saved*$Text*"
            Remove-Item -LiteralPath (Join-Path $orders 'refuse-with-outside-item')
            ((Get-Store).Keys | Sort-Object) -join ' ' | Should -Be 'tools.One tools.Outside'
            Get-ChildItem -LiteralPath $store -Filter 'before-repair-*' | Should -BeNullOrEmpty
        }

        It 'warns after a repair, names the kept files and shows no value' {
            $file = Join-Path $store 'storefile'
            $damaged = [System.IO.File]::ReadAllBytes($file)[0..80]
            [System.IO.File]::WriteAllBytes($file, $damaged)
            $warning = @(Invoke-Change (New-Set 'tools.Two' 'hidden-two') 3>&1)
            $warning.Count | Should -Be 1
            $warning[0] | Should -BeOfType [System.Management.Automation.WarningRecord]
            $kept = @(Get-ChildItem -LiteralPath $store -Filter 'before-repair-*')
            $kept.Count | Should -Be 2
            foreach ($one in $kept) { "$($warning[0])" | Should -BeLike "*$($one.FullName)*" }
            [System.IO.File]::ReadAllBytes(($kept | Where-Object Name -Like '*-storefile').FullName) | Should -Be $damaged
            "$($warning[0])" | Should -BeLike '*may be missing*'
            "$($warning[0])" | Should -Not -BeLike '*hidden*'
        }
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
        Initialize-Store @{ 'tools.A' = 'a' }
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
        { Set-StrongboxSecret -Name 'tools.A' -Value 'a' } | Should -Throw '*holds something else now*'
    }
}
