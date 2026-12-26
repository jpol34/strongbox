#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $script:modulePath -Force

    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedClaude = $env:CLAUDECODE

    # Replaced for the whole file, so that no test, also one that fails, reaches the real clipboard or waits. The
    # hashtable crosses runspaces.
    $script:standIns = @'
param($Fake)
$script:Fake = $Fake
function script:Test-StrongboxInteractive { $script:Fake.Interactive }
function script:Set-StrongboxClipboardWindows { throw 'The real clipboard is out of bounds.' }
function script:Set-Clipboard { throw 'The real clipboard is out of bounds.' }
function script:Get-Clipboard { throw 'The real clipboard is out of bounds.' }
function script:Set-StrongboxClipboard {
    param([string] $Value, [switch] $MarksRequired)
    if ($Value -and $script:Fake.SetFails) { throw (New-StrongboxClipboardError 'Nothing was copied: the clipboard is held.') }
    if ($Value) { $script:Fake.Copies.Add($Value); $script:Fake.MarksRequired = [bool]$MarksRequired }
    $script:Fake.Clip = $Value
}
function script:Get-StrongboxClipboard { $script:Fake.Clip }
function script:Start-StrongboxClipboardClearing {
    param([hashtable] $Shared)
    $script:Fake.Clearing = $Shared
    $Shared.Started.Set()
    [powershell]::Create()
}
function script:Start-Sleep {
    param([double] $Seconds, [int] $Milliseconds)
    $script:Fake.Sleeps.Add($Seconds)
    & $script:Fake.OnSleep $script:Fake
}
'@
    function New-Fake {
        @{
            Interactive = $true; Clip = 'something else'; Copies = [Collections.Generic.List[string]]::new(); MarksRequired = $null; SetFails = $false
            Clearing = $null; Sleeps = [Collections.Generic.List[double]]::new(); OnSleep = { }
        }
    }
    $script:fake = New-Fake
    & (Get-Module Strongbox) ([scriptblock]::Create($script:standIns)) $script:fake

    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function New-Repo {
        $repo = New-Folder
        git init --quiet $repo
        git -C $repo remote add origin 'https://example.invalid/owner/repo.git'
        $repo
    }
    function Use-NewStore {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:CLAUDECODE = $null
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
        $script:readLog = Join-Path $env:STRONGBOX_HOME 'reads.log'
        $script:pageLog = Join-Path $env:STRONGBOX_HOME 'page.log'
        $script:tokenFile = Join-Path $env:STRONGBOX_HOME 'page-token.json'
        $script:held = $null
        InModuleScope Strongbox { Initialize-StrongboxStore }
        $fresh = New-Fake
        foreach ($name in $fresh.Keys) { $script:fake[$name] = $fresh[$name] }
        Push-Location (New-Folder)
    }
    function Clear-Test {
        if ($script:held) { $script:held.Dispose() }
        Pop-Location
    }
    function Save { $p = $args[0]; InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxRecord @P } }
    function Get-Record([string] $Name) { InModuleScope Strongbox -Parameters @{ N = $Name } { Get-StrongboxRecord -Name $N } }
    function Get-Value([string] $Name) { InModuleScope Strongbox -Parameters @{ N = $Name } { Read-StrongboxValue -Record (Get-StrongboxRecord -Name $N) -Use mask } }
    function Get-RecordFile([string] $Name) {
        InModuleScope Strongbox -Parameters @{ N = $Name } { Get-StrongboxRecordPath -Name $N -StoreHome (Get-StrongboxHome) }
    }
    function Set-Damage([string] $Name) { [IO.File]::WriteAllText((Get-RecordFile $Name), '{"format":1,"na') }
    function Set-SealedValue([string] $Name, [string] $Sealed) {
        $path = Get-RecordFile $Name
        $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json -DateKind String
        $record.value = $Sealed
        [IO.File]::WriteAllText($path, ($record | ConvertTo-Json))
    }
    # Bytes that Windows did not protect are refused as those of another account are.
    function Set-Foreign([string] $Name) { Set-SealedValue $Name ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('made-up'))) }
    function Lock-File([string] $Path) { $script:held = [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') }
    function Send([string] $Name, [string] $Target, [string] $Place = 'host:path', [string] $State = 'sent') {
        InModuleScope Strongbox -Parameters @{ N = $Name; T = $Target; P = $Place; S = $State } {
            Save-StrongboxSent -Project 'owner/repo' -Target $T -Place $P -Records @(Get-StrongboxRecord -Name $N) -State $S
        }
    }
    function Invoke-Captured([scriptblock] $CapturedBlock) {
        # What the action said on any stream and on stderr, kept when it throws.
        $said = [Collections.Generic.List[object]]::new()
        $thrown = $null
        $console = [Console]::Error
        $writer = [IO.StringWriter]::new()
        [Console]::SetError($writer)
        try { & $CapturedBlock *>&1 | ForEach-Object { $said.Add($_) } } catch { $thrown = $_ } finally { [Console]::SetError($console) }
        [pscustomobject]@{ Said = $said; Stderr = $writer.ToString(); Error = $thrown }
    }
    function Invoke-Page([string] $Action, [string] $Name, $Body) {
        $run = Invoke-Captured { InModuleScope Strongbox -Parameters @{ A = $Action; N = $Name; B = $Body } { Invoke-StrongboxPageAction -Action $A -Name $N -Body $B } }
        if ($run.Error) { throw $run.Error }
        $run.Said | Should -HaveCount 1
        $script:stderr = $run.Stderr
        $script:json = $run.Said[0] | ConvertTo-Json -Depth 10
        $run.Said[0]
    }
    function Assert-Refused($Result, [int] $Status, [string] $Pattern) {
        $Result.Status | Should -Be $Status
        @($Result.Body.Keys) | Should -Be @('error')
        $Result.Body.error | Should -Match $Pattern
        # The words by which callers take a secret for a missing one.
        if ($Status -ne 404) { $Result.Body.error | Should -Not -Match 'not found|missing|unreadable' }
        "$script:json $script:stderr" | Should -Not -Match 'made-up'
    }
    function Get-Log([string] $Path) {
        if ([IO.File]::Exists($Path)) { [IO.File]::ReadAllLines($Path) | ForEach-Object { $_ | ConvertFrom-Json -DateKind String } }
    }
    function Test-Token([string] $Header) { InModuleScope Strongbox -Parameters @{ H = $Header } { Test-StrongboxPageToken -Header $H } }
    function New-Token {
        $run = Invoke-Captured { New-StrongboxPageToken }
        if ($run.Error) { throw $run.Error }
        $script:fake.Copies[-1]
    }
    function Get-ThrownError([scriptblock] $Action) {
        try { $null = & $Action } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $script:savedHome
    $env:CLAUDECODE = $script:savedClaude
    Remove-Module Strongbox -Force
}

Describe 'The page''s list' {
    BeforeEach { Use-NewStore }
    AfterEach { Clear-Test }

    It 'returns global, project, damaged and blocked records, and no value' {
        Save @{ Name = 'KEY'; Value = 'made-up-1'; Purpose = 'Calls'; Owner = 'someone' }
        Save @{ Name = 'KEY::owner/repo'; Value = 'made-up-2' }
        Save @{ Name = 'BAD'; Value = 'made-up-3' }
        Save @{ Name = 'HELD'; Value = 'made-up-4' }
        Set-Damage 'BAD'
        Lock-File (Get-RecordFile 'HELD')
        $sealed = (Get-Record 'KEY').Value

        $result = Invoke-Page list
        $result.Status | Should -Be 200
        @($result.Body.Keys) | Should -Be @('secrets', 'warning')
        $result.Body.warning | Should -Be $null
        $rows = @{}
        foreach ($row in $result.Body.secrets) { $rows[$row.name] = $row }
        $rows.Keys | Sort-Object | Should -Be @('bad', 'held', 'KEY', 'KEY::owner/repo')
        @($rows['KEY'].Keys) | Should -Be @('name', 'project', 'purpose', 'owner', 'created', 'changed', 'damaged', 'blocked', 'targets')
        $rows['KEY'].purpose | Should -BeExactly 'Calls'
        $rows['KEY'].owner | Should -BeExactly 'someone'
        $rows['KEY'].project | Should -Be $null
        $rows['KEY'].created | Should -Match '^\d{4}-\d\d-\d\dT.*Z$'
        $rows['KEY'].changed | Should -BeExactly $rows['KEY'].created
        $rows['KEY'].damaged | Should -BeFalse
        $rows['KEY::owner/repo'].project | Should -BeExactly 'owner/repo'
        $rows['bad'].damaged | Should -BeTrue
        $rows['bad'].blocked | Should -BeFalse
        $rows['held'].blocked | Should -BeTrue
        $rows['held'].damaged | Should -BeFalse
        $script:json | Should -Not -Match 'made-up'
        $script:json.Contains($sealed) | Should -BeFalse
        Test-Path -LiteralPath $script:readLog | Should -BeFalse
    }

    It 'has an empty list for an empty store, and a list for one secret' {
        $null = Invoke-Page list
        $script:json | Should -Match '"secrets": \[\]'
        Save @{ Name = 'KEY'; Value = 'made-up' }
        $null = Invoke-Page list
        ($script:json | ConvertFrom-Json -NoEnumerate).Body.secrets -is [array] | Should -BeTrue
    }

    It 'names each target once, and says when its copy is out of date' {
        Save @{ Name = 'KEY'; Value = 'made-up-1' }
        Send 'KEY' 'api'
        Send 'KEY' 'api' 'host:other'
        Save @{ Name = 'KEY'; Value = 'made-up-2' }
        Send 'KEY' 'api' 'host:other'
        Send 'KEY' 'pi'
        $targets = @((Invoke-Page list).Body.secrets[0].targets)
        $targets | Should -HaveCount 2
        @($targets[0].Keys) | Should -Be @('name', 'project', 'outOfDate', 'mayHold', 'unknown')
        ($targets | Where-Object { $_.name -eq 'api' }).outOfDate | Should -BeTrue
        ($targets | Where-Object { $_.name -eq 'pi' }).outOfDate | Should -BeFalse
        $targets.unknown | Should -Be @($false, $false)
    }

    It 'says that a target may hold a copy when a send was cut off: <Case>' -ForEach @(
        @{ Case = 'the first send'; Sent = $false; Changed = $false; Cut = 'host:path'; OutOfDate = $false; MayHold = $true }
        @{ Case = 'the send of a new value'; Sent = $true; Changed = $true; Cut = 'host:path'; OutOfDate = $true; MayHold = $true }
        @{ Case = 'a send to a second place'; Sent = $true; Changed = $false; Cut = 'host:other'; OutOfDate = $false; MayHold = $true }
        @{ Case = 'none'; Sent = $true; Changed = $false; Cut = $null; OutOfDate = $false; MayHold = $false }
    ) {
        Save @{ Name = 'KEY'; Value = 'made-up-1' }
        if ($Sent) { Send 'KEY' 'api' }
        if ($Changed) { Save @{ Name = 'KEY'; Value = 'made-up-2' } }
        if ($Cut) { Send 'KEY' 'api' $Cut 'may-hold' }
        $targets = @((Invoke-Page list).Body.secrets[0].targets)
        $targets | Should -HaveCount 1
        $targets[0].mayHold | Should -BeExactly $MayHold
        $targets[0].outOfDate | Should -BeExactly $OutOfDate
        $targets[0].unknown | Should -BeExactly $false
    }

    It 'calls a copy in a state it has no field for unknown, as when the secret is removed while the list is read' {
        Mock -ModuleName Strongbox Get-StrongboxSecretList {
            [pscustomobject]@{ Name = 'KEY'; Targets = @([pscustomobject]@{ Project = 'owner/repo'; Target = 'api'; State = 'removed' }) }
        }
        (Invoke-Page list).Body.secrets[0].targets[0].unknown | Should -BeExactly $true
    }

    It 'tells two projects'' targets of one name apart, and marks the one whose file is damaged as unknown' {
        Save @{ Name = 'KEY'; Value = 'made-up' }
        Send 'KEY' 'api'
        InModuleScope Strongbox { Save-StrongboxSent -Project 'owner/other' -Target 'api' -Place 'host:path' -Records @(Get-StrongboxRecord -Name KEY) -State sent }
        [IO.File]::WriteAllText((InModuleScope Strongbox { Get-StrongboxSentPath -Project 'owner/other' -Target 'api' -StoreHome (Get-StrongboxHome) }), '{')
        $targets = @((Invoke-Page list).Body.secrets[0].targets)
        $targets | Should -HaveCount 2
        $targets.name | Should -Be @('api', 'api')
        ($targets | Where-Object { $_.project -eq 'owner/repo' }).unknown | Should -BeExactly $false
        ($targets | Where-Object { $_.project -eq 'owner/other' }).unknown | Should -BeExactly $true
    }

    It 'has the line about stopped backups as its warning' {
        [IO.File]::WriteAllText((Join-Path $env:STRONGBOX_HOME 'config.json'), '{')
        $line = InModuleScope Strongbox { Get-StrongboxBackupProblem }
        $line | Should -Not -BeNullOrEmpty
        (Invoke-Page list).Body.warning | Should -BeExactly $line
    }
}

Describe 'Revealing and copying' {
    BeforeEach { Use-NewStore; Save @{ Name = 'KEY'; Value = 'made-up-1' } }
    AfterEach { Clear-Test }

    It 'reveals a value and logs the stored name with use page' {
        $result = Invoke-Page reveal 'key'
        $result.Status | Should -Be 200
        $result.Body.name | Should -BeExactly 'KEY'
        $result.Body.value | Should -BeExactly 'made-up-1'
        $lines = @(Get-Log $script:readLog)
        $lines | Should -HaveCount 1
        $lines[0].name | Should -BeExactly 'KEY'
        $lines[0].use | Should -BeExactly 'page'
        [IO.File]::ReadAllText($script:readLog) | Should -Not -Match 'made-up'
    }

    It 'reveals a project''s secret with quotes, line breaks and other letters unchanged' {
        $value = "made-up `"quoted`"`r`nsecond 'line' caf$([char]0xE9) $([char]::ConvertFromUtf32(0x1F511))"
        Save @{ Name = 'X::owner/repo'; Value = $value }
        [string]::Equals((Invoke-Page reveal 'X::owner/repo').Body.value, $value, 'Ordinal') | Should -BeTrue
        (Get-Log $script:readLog).name | Should -BeExactly 'X::owner/repo'
    }

    It 'copies a value outside the clipboard history, returns none, and has it cleared after 30 seconds' {
        $before = [datetime]::UtcNow
        $result = Invoke-Page copy 'KEY'
        $after = [datetime]::UtcNow
        $result.Status | Should -Be 200
        @($result.Body.Keys) | Should -Be @('name')
        "$script:json $script:stderr" | Should -Not -Match 'made-up'
        $script:fake.Copies | Should -Be @('made-up-1')
        $script:fake.MarksRequired | Should -BeTrue
        $script:fake.Clearing.Value | Should -BeExactly 'made-up-1'
        $script:fake.Clearing.Copied.IsSet | Should -BeTrue
        $script:fake.Clearing.Deadline | Should -BeGreaterOrEqual $before.AddSeconds(30)
        $script:fake.Clearing.Deadline | Should -BeLessOrEqual $after.AddSeconds(30)
        $lines = @(Get-Log $script:readLog)
        $lines | Should -HaveCount 1
        $lines[0].name | Should -BeExactly 'KEY'
        $lines[0].use | Should -BeExactly 'page'
    }

    It 'gives no value to <Action> while the log is locked' -ForEach @(@{ Action = 'reveal' }, @{ Action = 'copy' }) {
        Lock-File $script:readLog
        Assert-Refused (Invoke-Page $Action 'KEY') 500 'reads\.log'
        $script:fake.Copies | Should -HaveCount 0
    }

    It 'says so when the clipboard refuses the copy' {
        $script:fake.SetFails = $true
        Assert-Refused (Invoke-Page copy 'KEY') 500 'Nothing was copied'
    }

    It 'empties the clipboard at the end of the server: <Case>' -ForEach @(
        @{ Case = 'the value is still there'; Change = { }; Left = '' }
        @{ Case = 'something else was copied'; Change = { $script:fake.Clip = 'copied later' }; Left = 'copied later' }
        @{ Case = 'the time of the copy is over'; Change = { [AppDomain]::CurrentDomain.GetData('StrongboxPageCopy').Time = [datetime]::UtcNow.AddSeconds(-41) }; Left = 'made-up-1' }
    ) {
        $null = Invoke-Page copy 'KEY'
        . $Change
        $run = Invoke-Captured { InModuleScope Strongbox { Clear-StrongboxPageCopy } }
        $run.Error | Should -Be $null
        $run.Stderr | Should -Be ''
        $script:fake.Clip | Should -BeExactly $Left
    }

    It 'says so when the clipboard cannot be emptied at the end of the server' {
        $null = Invoke-Page copy 'KEY'
        Mock -ModuleName Strongbox Get-StrongboxClipboard { throw 'held' }
        $run = Invoke-Captured { InModuleScope Strongbox { Clear-StrongboxPageCopy } }
        $run.Error | Should -Be $null
        $run.Stderr | Should -Match 'could not be cleared'
        $run.Stderr | Should -Not -Match 'made-up'
    }
}

Describe 'Saving and removing' {
    BeforeEach { Use-NewStore }
    AfterEach { Clear-Test }

    It 'adds a secret with its notes' {
        $result = Invoke-Page save '' @{ name = 'X::owner/repo'; mode = 'add'; value = 'made-up-1'; purpose = 'Calls'; owner = 'someone' }
        $result.Status | Should -Be 200
        $result.Body.name | Should -BeExactly 'X::owner/repo'
        $script:json | Should -Not -Match 'made-up'
        Get-Value 'X::owner/repo' | Should -BeExactly 'made-up-1'
        $record = Get-Record 'X::owner/repo'
        $record.Purpose | Should -BeExactly 'Calls'
        $record.Owner | Should -BeExactly 'someone'
    }

    It 'leaves an existing secret as it is on add' {
        Save @{ Name = 'KEY'; Value = 'made-up-1'; Purpose = 'Calls' }
        $before = Get-Record 'KEY'
        Assert-Refused (Invoke-Page save '' @{ name = 'key'; mode = 'add'; value = 'made-up-2'; purpose = 'Other' }) 409 "'key' already exists"
        $after = Get-Record 'KEY'
        $after.ValueId | Should -BeExactly $before.ValueId
        $after.Value | Should -BeExactly $before.Value
        $after.Purpose | Should -BeExactly 'Calls'
        Test-Path -LiteralPath $script:pageLog | Should -BeFalse
    }

    It 'creates nothing when a removed secret is edited, <Case>' -ForEach @(@{ Case = 'with a value'; Value = 'made-up' }, @{ Case = 'without one'; Value = '' }) {
        Assert-Refused (Invoke-Page save '' @{ name = 'GONE'; mode = 'edit'; value = $Value; purpose = 'x' }) 404 "'GONE' was not found"
        [IO.Directory]::GetFiles($script:store) | Should -HaveCount 0
        Test-Path -LiteralPath $script:pageLog | Should -BeFalse
    }

    It 'holds the store''s lock from finding the secret to writing it' {
        Save @{ Name = 'KEY'; Value = 'made-up-1' }
        InModuleScope Strongbox { $script:RealSave = ${function:Save-StrongboxRecord} }
        Mock -ModuleName Strongbox Save-StrongboxRecord {
            # Another thread stands for another program.
            $script:free = Start-ThreadJob -ArgumentList $script:modulePath, $env:STRONGBOX_HOME {
                Import-Module $args[0]
                & (Get-Module Strongbox) { param($At) $lock = Enter-StrongboxLock -StoreHome $At -Milliseconds 0; if ($lock) { Exit-StrongboxLock -Lock $lock }; [bool]$lock } $args[1]
            } | Receive-Job -Wait -AutoRemoveJob
            $given = $PesterBoundParameters
            InModuleScope Strongbox -Parameters @{ P = $given } { & $script:RealSave @P }
        }
        (Invoke-Page save '' @{ name = 'KEY'; mode = 'edit'; value = 'made-up-2' }).Status | Should -Be 200
        $script:free | Should -BeExactly $false
        Get-Value 'KEY' | Should -BeExactly 'made-up-2'
    }

    It 'keeps the value and clears the purpose on an edit with both empty' {
        Save @{ Name = 'KEY'; Value = 'made-up-1'; Purpose = 'Calls'; Owner = 'someone' }
        $before = Get-Record 'KEY'
        # As it comes from JSON.
        $body = '{ "name": "KEY", "mode": "edit", "value": "", "purpose": "", "owner": "other" }' | ConvertFrom-Json
        (Invoke-Page save '' $body).Status | Should -Be 200
        $after = Get-Record 'KEY'
        $after.ValueId | Should -BeExactly $before.ValueId
        $after.Value | Should -BeExactly $before.Value
        $after.Purpose | Should -Be $null
        $after.Owner | Should -BeExactly 'other'
    }

    It 'stores a new value on an edit, and keeps the notes it was not sent' {
        Save @{ Name = 'KEY'; Value = 'made-up-1'; Purpose = 'Calls' }
        (Invoke-Page save '' @{ name = 'key'; mode = 'edit'; value = 'made-up-2' }).Body.name | Should -BeExactly 'KEY'
        Get-Value 'KEY' | Should -BeExactly 'made-up-2'
        (Get-Record 'KEY').Purpose | Should -BeExactly 'Calls'
    }

    It 'refuses <Case>' -ForEach @(
        @{ Case = 'an add without a value'; Body = @{ name = 'KEY'; mode = 'add'; value = '' }; Pattern = 'needs a value' }
        @{ Case = 'another mode'; Body = @{ name = 'KEY'; mode = 'replace'; value = 'made-up' }; Pattern = 'add or edit' }
        @{ Case = 'no mode'; Body = @{ name = 'KEY'; value = 'made-up' }; Pattern = 'add or edit' }
        @{ Case = 'no name'; Body = @{ mode = 'add'; value = 'made-up' }; Pattern = 'must not be empty' }
        @{ Case = 'an empty project'; Body = @{ name = 'KEY::'; mode = 'add'; value = 'made-up' }; Pattern = 'must not be empty' }
        @{ Case = 'a value that is no text'; Body = @{ name = 'KEY'; mode = 'add'; value = @('made-up') }; Pattern = "'value' must be text" }
        @{ Case = 'a value that is not valid Unicode'; Body = @{ name = 'KEY'; mode = 'add'; value = "made-up$([char]0xD800)" }; Pattern = 'not valid Unicode' }
        @{ Case = 'no body'; Body = $null; Pattern = 'must not be empty' }
    ) {
        Assert-Refused (Invoke-Page save '' $Body) 400 $Pattern
        [IO.Directory]::GetFiles($script:store) | Should -HaveCount 0
    }

    It 'removes a secret, also a damaged one' {
        Save @{ Name = 'KEY'; Value = 'made-up-1' }
        Save @{ Name = 'BAD'; Value = 'made-up-2' }
        Set-Damage 'BAD'
        $result = Invoke-Page remove 'key'
        $result.Status | Should -Be 200
        $result.Body.name | Should -BeExactly 'KEY'
        (Invoke-Page remove 'BAD').Status | Should -Be 200
        [IO.Directory]::GetFiles($script:store) | Should -HaveCount 0
    }

    It 'writes a line to page.log for each save and removal, without the value' {
        $null = Invoke-Page save '' @{ name = 'KEY'; mode = 'add'; value = 'made-up-1' }
        $null = Invoke-Page save '' @{ name = 'key'; mode = 'edit'; value = 'made-up-2' }
        $null = Invoke-Page remove 'key'
        $null = Invoke-Page remove 'key'
        $lines = @(Get-Log $script:pageLog)
        $lines.action | Should -Be @('save', 'save', 'remove')
        $lines.name | Should -BeExactly @('KEY', 'KEY', 'KEY')
        $lines[0].time | Should -Match '^\d{4}-\d\d-\d\dT.*Z$'
        @($lines[0].PSObject.Properties.Name) | Should -Be @('time', 'action', 'name')
        [IO.File]::ReadAllText($script:pageLog) | Should -Not -Match 'made-up'
    }

    It 'saves all the same when page.log is locked, and says so on stderr' {
        Lock-File $script:pageLog
        (Invoke-Page save '' @{ name = 'KEY'; mode = 'add'; value = 'made-up-1' }).Status | Should -Be 200
        $script:stderr | Should -Match 'page\.log'
        $script:stderr | Should -Not -Match 'made-up'
        Get-Value 'KEY' | Should -BeExactly 'made-up-1'
    }
}

Describe 'A page started inside a repo' {
    BeforeEach {
        Use-NewStore
        Save @{ Name = 'KEY'; Value = 'made-up-global' }
        Save @{ Name = 'KEY::owner/repo'; Value = 'made-up-project' }
        $script:repo = New-Repo
        Set-Location -LiteralPath $script:repo
    }
    AfterEach { Clear-Test }

    It 'touches only the global secret of that name' {
        $project = Get-Record 'KEY::owner/repo'
        (Invoke-Page reveal 'KEY').Body.value | Should -BeExactly 'made-up-global'
        $line = Get-Log $script:readLog
        $line.name | Should -BeExactly 'KEY'
        $line.folder | Should -Be $env:STRONGBOX_HOME
        $null = Invoke-Page save '' @{ name = 'KEY'; mode = 'edit'; value = 'made-up-new'; purpose = 'x' }
        Get-Value 'KEY' | Should -BeExactly 'made-up-new'
        (Invoke-Page remove 'KEY').Status | Should -Be 200
        Get-Record 'KEY' | Should -Be $null
        Assert-Refused (Invoke-Page remove 'KEY') 404 "'KEY' was not found"
        Assert-Refused (Invoke-Page reveal 'KEY') 404 "'KEY' was not found"
        $after = Get-Record 'KEY::owner/repo'
        $after.ValueId | Should -BeExactly $project.ValueId
        $after.Changed | Should -Be $project.Changed
        (Get-Location).ProviderPath | Should -Be $script:repo
    }

    It 'does so with a home inside that repo too' {
        $env:STRONGBOX_HOME = Join-Path $script:repo 'home'
        InModuleScope Strongbox { Initialize-StrongboxStore }
        Save @{ Name = 'KEY'; Value = 'made-up-1' }
        Save @{ Name = 'KEY::owner/repo'; Value = 'made-up-2' }
        (Invoke-Page reveal 'KEY').Body.value | Should -BeExactly 'made-up-1'
        $null = Invoke-Page remove 'KEY'
        Get-Value 'KEY::owner/repo' | Should -BeExactly 'made-up-2'
    }
}

Describe 'A page action that fails' {
    BeforeEach { Use-NewStore }
    AfterEach { Clear-Test }

    It 'is 404 with the name for a missing secret: <Action>' -ForEach @(@{ Action = 'reveal' }, @{ Action = 'copy' }, @{ Action = 'remove' }) {
        Assert-Refused (Invoke-Page $Action 'NONE') 404 "'NONE' was not found"
        Test-Path -LiteralPath $script:readLog | Should -BeFalse
    }

    It 'is 500 for a damaged record: <Action>' -ForEach @(@{ Action = 'reveal' }, @{ Action = 'copy' }, @{ Action = 'add' }, @{ Action = 'edit' }) {
        Save @{ Name = 'KEY'; Value = 'made-up' }
        Set-Damage 'KEY'
        $before = [IO.File]::ReadAllText((Get-RecordFile 'KEY'))
        $result = $Action -in 'add', 'edit' ? (Invoke-Page save '' @{ name = 'KEY'; mode = $Action; value = 'made-up' }) : (Invoke-Page $Action 'KEY')
        Assert-Refused $result 500 "'KEY' is damaged"
        [IO.File]::ReadAllText((Get-RecordFile 'KEY')) | Should -BeExactly $before
    }

    It 'is 500 when Windows refuses the value: <Action>' -ForEach @(@{ Action = 'reveal' }, @{ Action = 'copy' }) {
        Save @{ Name = 'KEY'; Value = 'made-up' }
        Set-Foreign 'KEY'
        Assert-Refused (Invoke-Page $Action 'KEY') 500 'Restore it from a backup'
    }

    It 'is 500 for <Case>: <Action>' -ForEach @(
        foreach ($action in 'list', 'reveal', 'copy', 'add', 'edit', 'remove') {
            @{ Action = $action; Case = 'an absent store'; Break = { [IO.Directory]::Delete($script:store, $true) } }
            @{ Action = $action; Case = 'an absent home'; Break = { [IO.Directory]::Delete($env:STRONGBOX_HOME, $true) } }
            @{ Action = $action; Case = 'a home that is no full path'; Break = { $env:STRONGBOX_HOME = 'some\folder' } }
        }
    ) {
        . $Break
        $there = Test-Path -LiteralPath $script:store
        $result = $Action -in 'add', 'edit' ? (Invoke-Page save '' @{ name = 'KEY'; mode = $Action; value = 'made-up' }) : (Invoke-Page $Action 'KEY')
        Assert-Refused $result 500 'does not exist|full path'
        Test-Path -LiteralPath $script:store | Should -Be $there
    }

    It 'is 400 for <Case>' -ForEach @(
        @{ Case = 'another action'; Action = 'print'; Pattern = 'does not exist' }
        @{ Case = 'a reveal without a name'; Action = 'reveal'; Pattern = 'must not be empty' }
        @{ Case = 'a removal without a name'; Action = 'remove'; Pattern = 'must not be empty' }
    ) {
        Assert-Refused (Invoke-Page $Action '') 400 $Pattern
    }

    It 'quotes nothing of an error that is not the module''s own' {
        Mock -ModuleName Strongbox Save-StrongboxRecord { throw [FormatException]::new('bad text: made-up') }
        Assert-Refused (Invoke-Page save '' @{ name = 'KEY'; mode = 'add'; value = 'made-up' }) 500 '^Strongbox could not do this \(FormatException\)\.$'
    }
}

Describe 'The page''s token' {
    BeforeEach { Use-NewStore }
    AfterEach { Clear-Test }

    It 'is refused with the command to run when none was made yet' {
        $thrown = Get-ThrownError { Test-Token 'Bearer x' }
        $thrown.FullyQualifiedErrorId | Should -Match '^StrongboxPageTokenAbsent(,|$)'
        $thrown.Exception.Message | Should -Match 'strongbox serve token'
    }

    It 'goes to the clipboard for 60 seconds, and to no file or stream' {
        $script:fake.OnSleep = { param($Fake) $Fake.HeldWhileWaiting = $Fake.Clip }
        $run = Invoke-Captured { New-StrongboxPageToken }
        $run.Error | Should -Be $null
        $token = $script:fake.Copies[0]
        $token | Should -MatchExactly '^[0-9a-f]{64}$'
        $script:fake.Copies | Should -HaveCount 1
        $script:fake.MarksRequired | Should -BeTrue
        $script:fake.Sleeps | Should -Be @(60)
        $script:fake.HeldWhileWaiting | Should -BeExactly $token
        $script:fake.Clip | Should -BeExactly ''
        "$($run.Said) $($run.Stderr)".Contains($token) | Should -BeFalse
        @($run.Said | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }) | Should -HaveCount 0
        $files = @(Get-ChildItem -LiteralPath $env:STRONGBOX_HOME -Recurse -File -Force)
        $files.Name | Should -Be @('page-token.json')
        $kept = [IO.File]::ReadAllText($script:tokenFile) | ConvertFrom-Json -DateKind String
        @($kept.PSObject.Properties.Name) | Should -Be @('hash', 'made')
        $kept.hash | Should -Be ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($token))))
        [IO.File]::ReadAllText($script:tokenFile) | Should -Not -Match $token
    }

    It 'is accepted, and the one before it is not' {
        $old = New-Token
        Test-Token "Bearer $old" | Should -BeExactly $true
        $new = New-Token
        $new | Should -Not -Be $old
        Test-Token "Bearer $new" | Should -BeExactly $true
        Test-Token "Bearer $old" | Should -BeExactly $false
    }

    It 'is not accepted in another shape: <Case>' -ForEach @(
        @{ Case = 'no header'; Shape = { '' } }
        @{ Case = 'no scheme'; Shape = { $args[0] } }
        @{ Case = 'another scheme'; Shape = { "Basic $($args[0])" } }
        @{ Case = 'an empty token'; Shape = { 'Bearer ' } }
        @{ Case = 'a part'; Shape = { "Bearer $($args[0].Substring(1))" } }
        @{ Case = 'text after it'; Shape = { "Bearer $($args[0]) x" } }
        @{ Case = 'a line break after it'; Shape = { "Bearer $($args[0])`n" } }
        @{ Case = 'its hash'; Shape = { "Bearer $(([IO.File]::ReadAllText($script:tokenFile) | ConvertFrom-Json).hash)" } }
    ) {
        $token = New-Token
        Test-Token (& $Shape $token) | Should -BeExactly $false
    }

    It 'is refused when its file is <Case>' -ForEach @(
        @{ Case = 'damaged'; Break = { [IO.File]::WriteAllText($script:tokenFile, '{') }; Id = 'StrongboxPageTokenDamaged' }
        @{ Case = 'without a hash'; Break = { [IO.File]::WriteAllText($script:tokenFile, '{}') }; Id = 'StrongboxPageTokenDamaged' }
        @{ Case = 'held by another program'; Break = { Lock-File $script:tokenFile }; Id = 'StrongboxPageTokenBlocked' }
    ) {
        $token = New-Token
        . $Break
        (Get-ThrownError { Test-Token "Bearer $token" }).FullyQualifiedErrorId | Should -Match "^$Id(,|$)"
    }

    It 'is not made <Case>, and nothing is created' -ForEach @(
        @{ Case = 'without a terminal'; Break = { $script:fake.Interactive = $false }; Id = 'StrongboxPageTokenRefused' }
        @{ Case = 'inside Claude Code'; Break = { $env:CLAUDECODE = '1' }; Id = 'StrongboxPageTokenRefused' }
        @{ Case = 'without a store'; Break = { [IO.Directory]::Delete($env:STRONGBOX_HOME, $true) }; Id = 'StrongboxStoreUnavailable' }
    ) {
        . $Break
        $run = Invoke-Captured { New-StrongboxPageToken }
        $run.Error.FullyQualifiedErrorId | Should -Match "^$Id(,|$)"
        $script:fake.Copies | Should -HaveCount 0
        $script:fake.Clip | Should -BeExactly 'something else'
        Test-Path -LiteralPath $script:tokenFile | Should -BeFalse
    }

    It 'has no switch that lifts the need for a terminal' {
        $own = (Get-Command New-StrongboxPageToken).Parameters.Keys | Where-Object { $_ -notin [Management.Automation.PSCmdlet]::CommonParameters }
        $own | Should -BeNullOrEmpty
    }

    It 'leaves the earlier token working when <Case>' -ForEach @(
        @{ Case = 'the clipboard refuses the new one'; Break = { $script:fake.SetFails = $true }; Id = 'StrongboxClipboardFailed' }
        @{ Case = 'the hash cannot be written'; Break = { Lock-File $script:tokenFile }; Id = 'StrongboxWriteFailed' }
    ) {
        $old = New-Token
        . $Break
        $run = Invoke-Captured { New-StrongboxPageToken }
        $run.Error.FullyQualifiedErrorId | Should -Match "^$Id(,|$)"
        if ($script:held) { $script:held.Dispose() }
        $script:fake.Clip | Should -BeExactly ''
        Test-Token "Bearer $old" | Should -BeTrue
    }

    It 'leaves what was copied after it on the clipboard' {
        $script:fake.OnSleep = { param($Fake) $Fake.Clip = 'copied later' }
        $null = New-Token
        $script:fake.Clip | Should -BeExactly 'copied later'
    }

    It 'is taken off the clipboard when the wait is interrupted' {
        # Stopping a pipeline is what Ctrl+C does.
        $script:fake.OnSleep = { param($Fake) $Fake.Waiting = $true; while ($true) { [Threading.Thread]::Sleep(20) } }
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript({
                    param($Module, $StandIns, $Fake)
                    Import-Module $Module
                    # Made here, because a script block runs in the runspace that made it.
                    $Fake.OnSleep = [scriptblock]::Create("$($Fake.OnSleep)")
                    & (Get-Module Strongbox) ([scriptblock]::Create($StandIns)) $Fake
                    New-StrongboxPageToken
                }.ToString()).AddArgument($script:modulePath).AddArgument($script:standIns).AddArgument($script:fake)
            $null = $shell.BeginInvoke()
            for ($i = 0; $i -lt 600 -and -not $script:fake.Waiting; $i++) { Start-Sleep -Milliseconds 50 }
            $script:fake.Waiting | Should -BeTrue
            $script:fake.Clip | Should -BeExactly $script:fake.Copies[0]
            $shell.Stop()
        } finally { $shell.Dispose() }
        $script:fake.Clip | Should -BeExactly ''
    }
}
