#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $script:modulePath -Force
    $script:pwsh = (Get-Process -Id $PID).Path
    $script:saved = @{}
    foreach ($name in 'STRONGBOX_HOME', 'CLAUDECODE', 'PATH', 'TEMP', 'TMP') { $script:saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    # winget puts age on the user's PATH, which a shell opened earlier does not have.
    $env:PATH = "$env:PATH;$([Environment]::GetEnvironmentVariable('PATH', 'User'))"

    # Stands in for the clipboard and for the person at the terminal. Replaced for the whole file, so that no test,
    # also one that fails, reaches the real clipboard or waits for someone. The hashtable crosses runspaces.
    $script:standIns = @'
param($Fake)
$script:Fake = $Fake
$script:RealTool = ${function:Invoke-StrongboxTool}
function script:Test-StrongboxInteractive { $script:Fake.Interactive }
function script:Set-StrongboxClipboardWindows { throw 'The real clipboard is out of bounds.' }
function script:Set-Clipboard { throw 'The real clipboard is out of bounds.' }
function script:Get-Clipboard { throw 'The real clipboard is out of bounds.' }
function script:Set-StrongboxClipboard {
    param([string] $Value, [switch] $MarksRequired)
    if ($Value) { $script:Fake.MarksRequired = [bool]$MarksRequired }
    if ($script:Fake.SetFails) { $script:Fake.Clip = $Value; throw 'The clipboard broke.' }
    if ($Value) { $script:Fake.Copies.Add($Value) }
    if ($Value -or -not $script:Fake.Stuck) { $script:Fake.Clip = $Value }
}
function script:Get-StrongboxClipboard {
    if ($script:Fake.Held -gt 0) { $script:Fake.Held--; throw 'Another program is holding the clipboard.' }
    $script:Fake.Clip
}
function script:Start-Sleep { }
function script:Get-FakeAnswer {
    if (-not $script:Fake.Answers.Count) { throw 'The command asked once more than the test answers.' }
    & $script:Fake.Answers.Dequeue() $script:Fake
}
$script:RealAnswer = ${function:Read-StrongboxStepAnswer}
function script:Read-StrongboxStepAnswer {
    param([string] $Prompt)
    if ($Prompt -match 'copy the key') { $script:Fake.Asked.Add('ready'); return & $script:Fake.Ready $script:Fake }
    $script:Fake.Asked.Add('saved'); Get-FakeAnswer
}
function script:Read-StrongboxRecoveryKey { $script:Fake.Asked.Add('paste'); Get-FakeAnswer }
function script:Invoke-StrongboxTool {
    param($Tool, $Arguments, $InputBytes)
    $script:Fake.Arguments.Add("$Arguments")
    & $script:RealTool @PSBoundParameters
}
'@
    function New-Fake {
        @{
            Interactive = $true; Clip = 'something else'; Copies = [Collections.Generic.List[string]]::new(); Held = 0; Stuck = $false; SetFails = $false
            Answers = [Collections.Generic.Queue[scriptblock]]::new(); Asked = [Collections.Generic.List[string]]::new()
            Arguments = [Collections.Generic.List[string]]::new(); Manager = $null; Files = [Collections.Generic.List[string]]::new()
            Ready = { '' }; MarksRequired = $null
        }
    }
    $script:fake = New-Fake
    & (Get-Module Strongbox) ([scriptblock]::Create($script:standIns)) $script:fake

    # What the person does. The first two are the whole of a run that goes well.
    $script:save = { param($Fake) $Fake.Manager = $Fake.Clip; '' }
    $script:pasteSaved = { param($Fake) $Fake.Clip = $Fake.Manager; $Fake.Manager }
    $script:pasteClipboard = { param($Fake) "$($Fake.Clip)" }
    $script:pressEnter = { '' }
    $script:stop = { ' Stop ' }

    function Use-NewStore {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:CLAUDECODE = $null
        $env:TEMP = $env:TMP = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
        $script:keys = Join-Path $env:STRONGBOX_HOME 'backup-keys.json'
        InModuleScope Strongbox { Initialize-StrongboxStore }
        $fresh = New-Fake
        foreach ($name in $fresh.Keys) { $script:fake[$name] = $fresh[$name] }
    }
    function Set-Answers([scriptblock[]] $Answers) { $script:fake.Answers.Clear(); foreach ($answer in $Answers) { $script:fake.Answers.Enqueue($answer) } }
    function Invoke-KeyCommand([hashtable] $Options = @{}) {
        # Everything the command says on any stream, kept when it throws.
        $said = [Collections.Generic.List[object]]::new()
        $thrown = $null
        $console = [Console]::Error
        $writer = [IO.StringWriter]::new()
        [Console]::SetError($writer)
        try { New-StrongboxRecoveryKey @Options *>&1 | ForEach-Object { $said.Add($_) } } catch { $thrown = $_ } finally { [Console]::SetError($console) }
        [pscustomobject]@{ Said = ($said -join "`n"); Output = @($said | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }); Stderr = $writer.ToString(); Error = $thrown }
    }
    function New-Keys([hashtable] $Options = @{}) {
        Set-Answers $script:save, $script:pasteSaved
        $run = Invoke-KeyCommand $Options
        if ($run.Error) { throw $run.Error }
        $run
    }
    function Get-Entries([string] $Text) { @([regex]::Matches($Text, 'strongbox-recovery-\w[\w-]*').Value | Select-Object -Unique) }
    function Read-Keys { InModuleScope Strongbox { Read-StrongboxBackupKeys } }
    function Get-Public([string] $Key) { InModuleScope Strongbox -Parameters @{ K = $Key } { Get-StrongboxRecipient -Key $K } }
    function New-OtherKey {
        $made = InModuleScope Strongbox { Invoke-StrongboxTool -Tool age-keygen -Arguments @() }
        @([Text.Encoding]::UTF8.GetString($made.Output).Split("`n").Trim() -like 'AGE-SECRET-KEY-*')[0]
    }
    function Save-Secret([string] $Name, [string] $Value) {
        InModuleScope Strongbox -Parameters @{ N = $Name; V = $Value } { Save-StrongboxRecord -Name $N -Value $V }
    }
    function Get-Files { @(Get-ChildItem -LiteralPath $env:STRONGBOX_HOME, $env:TEMP -Recurse -File -Force | ForEach-Object FullName) }
    function Assert-NowhereOnDisk([string] $Text) {
        foreach ($file in Get-ChildItem -LiteralPath $TestDrive -Recurse -File -Force) {
            $content = [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($file.FullName))
            foreach ($encoding in [Text.Encoding]::UTF8, [Text.Encoding]::Unicode) {
                $content.Contains([Text.Encoding]::Latin1.GetString($encoding.GetBytes($Text)), 'Ordinal') | Should -BeFalse
            }
        }
    }
    function Get-ErrorText {
        foreach ($entry in $global:Error) {
            $entry | Format-List * -Force | Out-String -Width 4000
            if ($entry -is [Management.Automation.ErrorRecord]) { "$($entry.TargetObject) $($entry.InvocationInfo.BoundParameters.Values)" }
            for ($fault = $entry.Exception ?? $entry; $fault -is [Exception]; $fault = $fault.InnerException) { $fault.ToString() }
        }
    }
    function Get-ThrownError([scriptblock] $Action) {
        try { & $Action | Out-Null } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Assert-Refused($ErrorRecord, [string] $Id, [string] $Naming = '') {
        $ErrorRecord | Should -Not -BeNullOrEmpty
        $ErrorRecord.FullyQualifiedErrorId | Should -Match "^$Id(,|$)"
        $ErrorRecord.Exception.Message | Should -Not -Match 'AGE-SECRET-KEY-PQ-1'
        $ErrorRecord.Exception.Message | Should -Match $Naming
    }
}

AfterAll {
    foreach ($name in $script:saved.Keys) { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
    Remove-Module Strongbox -Force
}

Describe 'Making the keys' {
    BeforeEach { Use-NewStore }

    It 'writes one protected file, whose keys make backups that the saved key opens' {
        Save-Secret 'a' 'made-up-a'
        $before = Get-Files
        $run = New-Keys
        @(Get-Files | Where-Object { $_ -notin $before }) | Should -Be $script:keys
        $run.Output | Should -BeNullOrEmpty

        $keys = Read-Keys
        $keys.PSObject.Properties.Name | Should -Be 'CheckKey', 'RecoveryRecipient'
        $keys.RecoveryRecipient | Should -BeExactly (Get-Public $script:fake.Manager)
        $keys.CheckKey | Should -Not -Be $script:fake.Manager
        # Both of one type, because age may refuse to mix them.
        $script:fake.Manager | Should -Match '^AGE-SECRET-KEY-PQ-1'
        $keys.CheckKey | Should -Match '^AGE-SECRET-KEY-PQ-1'

        $file = Export-StrongboxBackup
        foreach ($key in $script:fake.Manager, $keys.CheckKey) {
            InModuleScope Strongbox -Parameters @{ P = $file; K = $key } { (Read-StrongboxBackup -Path $P -Key $K).Records.Value } | Should -Be 'made-up-a'
        }
    }

    It 'shows the key nowhere: no stream, error, argument, transcript or file' {
        $transcript = Join-Path $env:TEMP 'transcript.txt'
        $global:Error.Clear()
        $null = Start-Transcript -LiteralPath $transcript
        try {
            Set-Answers $script:save, { param($Fake) $Fake.Manager.Substring(0, $Fake.Manager.Length - 1) }, { param($Fake) "$($Fake.Manager) x" }, $script:pasteSaved
            $run = Invoke-KeyCommand
        } finally { $null = Stop-Transcript }
        $run.Error | Should -BeNullOrEmpty
        [IO.File]::ReadAllText($transcript) | Should -Match 'Step 1'
        $keys = Read-Keys
        foreach ($key in $script:fake.Manager, $keys.CheckKey) {
            # All but its end, so that a part of it counts too.
            $part = $key.Substring(0, 40)
            "$($run.Said) $($run.Stderr) $($script:fake.Arguments) $(Get-ErrorText)".Contains($part) | Should -BeFalse
            Assert-NowhereOnDisk $part
        }
    }

    It 'hides what is typed or pasted when it waits for the save' {
        Mock -ModuleName Strongbox Read-Host { ConvertTo-SecureString 'stop' -AsPlainText -Force } -ParameterFilter { $AsSecureString }
        Mock -ModuleName Strongbox Read-Host { throw 'This prompt shows what is typed.' }
        InModuleScope Strongbox { & $script:RealAnswer -Prompt 'x' } | Should -Be 'stop'
    }

    It 'takes the key off the clipboard before it asks for the paste, and again at the end' {
        Set-Answers $script:save, { param($Fake) $Fake.Before = $Fake.Clip; $Fake.Clip = "$($Fake.Manager)`r`n"; "$($Fake.Manager)" }
        $run = Invoke-KeyCommand
        $run.Error | Should -BeNullOrEmpty
        $script:fake.Copies | Should -HaveCount 1
        $script:fake.MarksRequired | Should -BeTrue
        $script:fake.Copies[0] | Should -BeExactly $script:fake.Manager
        $script:fake.Before | Should -BeNullOrEmpty
        $script:fake.Clip | Should -BeNullOrEmpty
        $run.Said | Should -Match 'cannot see where a paste comes from'
    }

    It 'names the entry after the key, and shows the name before the key goes on the clipboard' {
        $script:fake.Ready = { param($Fake) $Fake.AtReady = $Fake.Copies.Count; '' }
        $run = New-Keys
        $script:fake.Asked | Should -Be 'ready', 'saved', 'paste'
        $script:fake.AtReady | Should -Be 0
        $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes((Read-Keys).RecoveryRecipient)))
        Get-Entries $run.Said | Should -BeExactly "strongbox-recovery-$($hash.Substring(0, 8).ToLowerInvariant())"
        $run.Said.IndexOf('strongbox-recovery-') | Should -BeLessThan $run.Said.IndexOf('Step 2')
    }

    It 'copies no key when stopped before that, and speaks of no entry to delete' {
        $script:fake.Ready = $script:stop
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxKeyNotSaved' 'without saving'
        $run.Error.Exception.Message | Should -Not -Match 'delete'
        $script:fake.Copies | Should -HaveCount 0
        Test-Path -LiteralPath $script:keys | Should -BeFalse
    }

    It 'names only its own entry when stopped, while another run made the keys in use' {
        Set-Answers { param($Fake) $Fake.Inner = (New-StrongboxRecoveryKey *>&1) -join "`n"; '' }, $script:save, $script:pasteSaved, $script:stop
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxKeyNotSaved' 'delete it'
        (Read-Keys).RecoveryRecipient | Should -BeExactly (Get-Public $script:fake.Manager)
        $used = Get-Entries $script:fake.Inner
        $used | Should -HaveCount 1
        $unused = Get-Entries $run.Error.Exception.Message
        $unused | Should -HaveCount 1
        $unused | Should -Not -Be $used
        $run.Error.Exception.Message | Should -Not -Match 'No backup can be made'
    }

    It 'does not accept a key that was never saved, though it was on the clipboard' {
        Set-Answers $script:pressEnter, $script:pasteClipboard, $script:stop
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxKeyNotSaved' 'has not changed'
        Test-Path -LiteralPath $script:keys | Should -BeFalse
    }

    It 'writes nothing for a paste that is <Case>, and accepts the right one after it' -ForEach @(
        @{ Case = 'another key'; Paste = { param($Fake) $Fake.OtherKey } }
        @{ Case = 'cut short'; Paste = { param($Fake) $Fake.Manager.Substring(0, 30) } }
        @{ Case = 'the key with a wrong character'; Paste = { param($Fake) $k = $Fake.Manager; $k.Substring(0, 30) + ($k[30] -eq 'Q' ? 'P' : 'Q') + $k.Substring(31) } }
        @{ Case = 'in lower case'; Paste = { param($Fake) $Fake.Manager.ToLowerInvariant() } }
        @{ Case = 'empty'; Paste = { '' } }
    ) {
        $script:fake.OtherKey = New-OtherKey
        $before = Get-Files
        $look = { param($Fake) Get-ChildItem -LiteralPath $env:STRONGBOX_HOME -Recurse -File -Force | ForEach-Object { $Fake.Files.Add($_.FullName) }; $Fake.Clip = $Fake.Manager; $Fake.Manager }
        Set-Answers $script:save, $Paste, $look
        $run = Invoke-KeyCommand
        $run.Error | Should -BeNullOrEmpty
        @($script:fake.Files | Where-Object { $_ -notin $before }) | Should -BeNullOrEmpty
        $run.Said | Should -Match 'That is not the new key.*type stop'
        (Read-Keys).RecoveryRecipient | Should -BeExactly (Get-Public $script:fake.Manager)
    }

    It 'stops when asked, after <Case>, with an error, no file and a clear clipboard' -ForEach @(
        @{ Case = 'the copy'; Answers = { , @($script:stop) } }
        @{ Case = 'a wrong paste'; Answers = { $script:save, { param($Fake) $Fake.Clip = $Fake.Manager; 'wrong' }, $script:stop } }
    ) {
        $before = Get-Files
        Set-Answers (& $Answers)
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxKeyNotSaved' 'delete it'
        Get-Files | Should -Be $before
        $script:fake.Clip | Should -BeNullOrEmpty
        $script:fake.Answers.Count | Should -Be 0
    }

    It 'leaves on the clipboard what someone else put there' {
        Set-Answers { param($Fake) $Fake.Manager = $Fake.Clip; $Fake.Clip = 'theirs'; '' }, { param($Fake) $Fake.Manager }
        (Invoke-KeyCommand).Error | Should -BeNullOrEmpty
        $script:fake.Clip | Should -Be 'theirs'
    }

    It 'clears the clipboard when <Case>' -ForEach @(
        @{ Case = 'the copy fails halfway'; Prepare = { $script:fake.SetFails = $true; Set-Answers $script:save } }
        @{ Case = 'a prompt fails'; Prepare = { Set-Answers { throw 'The terminal broke.' } } }
    ) {
        & $Prepare
        # The failing copy leaves the key there, and the clearing works.
        InModuleScope Strongbox {
            $script:RealSet = ${function:Set-StrongboxClipboard}
            function script:Set-StrongboxClipboard { param([string] $Value, [switch] $MarksRequired) if (-not $Value) { $script:Fake.SetFails = $false }; & $script:RealSet -Value $Value -MarksRequired:$MarksRequired }
        }
        try { $run = Invoke-KeyCommand } finally { InModuleScope Strongbox { ${function:script:Set-StrongboxClipboard} = $script:RealSet } }
        $run.Error | Should -Match 'broke'
        $script:fake.Clip | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:keys | Should -BeFalse
    }

    It 'waits for a program that holds the clipboard for a moment' {
        Set-Answers { param($Fake) $Fake.Manager = $Fake.Clip; $Fake.Held = 3; '' }, $script:pasteSaved
        (Invoke-KeyCommand).Error | Should -BeNullOrEmpty
        $script:fake.Clip | Should -BeNullOrEmpty
    }

    It 'does not ask for the paste while the key may still be on the clipboard, and says so' {
        $script:fake.Stuck = $true
        Set-Answers $script:save, $script:pasteSaved
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxClipboardFailed' 'Nothing was written'
        $script:fake.Asked | Should -Be 'ready', 'saved'
        $run.Stderr | Should -Match 'may still hold the recovery key'
        Test-Path -LiteralPath $script:keys | Should -BeFalse
    }

    It 'says so when the key stays on the clipboard after the keys are written' {
        Set-Answers $script:save, { param($Fake) $Fake.Clip = $Fake.Manager; $Fake.Stuck = $true; $Fake.Manager }
        $run = Invoke-KeyCommand
        $run.Error | Should -BeNullOrEmpty
        $run.Stderr | Should -Match 'may still hold the recovery key'
        $run.Said | Should -Not -Match 'no longer on the clipboard'
        Test-Path -LiteralPath $script:keys | Should -BeTrue
    }

    It 'clears the clipboard and writes nothing when it is stopped with Ctrl+C' {
        $fake = New-Fake
        $fake.Waiting = [Threading.ManualResetEventSlim]::new()
        $fake.Answers.Enqueue({ param($Fake) $Fake.Waiting.Set(); while ($true) { [Threading.Thread]::Sleep(20) } })
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript({
                    param($Module, $StandIns, $Fake)
                    Import-Module $Module
                    & (Get-Module Strongbox) ([scriptblock]::Create($StandIns)) $Fake
                    New-StrongboxRecoveryKey
                }.ToString()).AddArgument($script:modulePath).AddArgument("$script:standIns").AddArgument($fake)
            $running = $shell.BeginInvoke()
            $fake.Waiting.Wait(60000) | Should -BeTrue
            $fake.Clip | Should -Match '^AGE-SECRET-KEY-'
            $shell.Stop()
            $running.AsyncWaitHandle.WaitOne(30000) | Should -BeTrue
        } finally { $shell.Dispose() }
        $fake.Clip | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:keys | Should -BeFalse
    }

    It 'says that nothing was saved when the file cannot be written' {
        Mock -ModuleName Strongbox Write-StrongboxFile { throw [IO.IOException]::new('full') }
        Set-Answers $script:save, $script:pasteSaved
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxWriteFailed' 'delete'
        $run.Said | Should -Not -Match 'Done'
        $script:fake.Clip | Should -BeNullOrEmpty
    }

    It 'says that the keys are no good when the file does not read back' {
        Mock -ModuleName Strongbox Write-StrongboxFile { [IO.File]::WriteAllBytes($Path, [byte[]](1, 2, 3)) }
        Set-Answers $script:save, $script:pasteSaved
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxKeysDamaged' 'Delete no entry.*-Replace'
        $run.Said | Should -Not -Match 'Done'
    }

    It 'has the entry kept when the write failed and the file changed all the same' {
        Mock -ModuleName Strongbox Write-StrongboxFile { [IO.File]::WriteAllBytes($Path, $Bytes); throw [IO.IOException]::new('late') }
        Set-Answers $script:save, $script:pasteSaved
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxWriteFailed' 'Delete no entry'
        $run.Error.Exception.Message | Should -Not -Match 'delete it|Nothing was written'
        Get-Entries $run.Error.Exception.Message | Should -Be (Get-Entries $run.Said)
    }

    It 'has the entry kept when the new file cannot be opened for the check' {
        Mock -ModuleName Strongbox Read-StrongboxBackupKeys { throw [Management.Automation.ErrorRecord]::new([Exception]::new('Try again.'), 'StrongboxKeysBlocked', 'ResourceBusy', $null) }
        Set-Answers $script:save, $script:pasteSaved
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxKeysBlocked' 'were written.*Delete no entry'
        $run.Error.Exception.Message | Should -Not -Match 'delete it|Try again'
        $run.Said | Should -Not -Match 'Done'
    }

    It 'makes no key when there is no store' {
        $env:STRONGBOX_HOME = Join-Path $TestDrive 'no-home'
        Assert-Refused (Invoke-KeyCommand).Error 'StrongboxStoreUnavailable'
        $script:fake.Copies | Should -HaveCount 0
        Test-Path -LiteralPath $env:STRONGBOX_HOME | Should -BeFalse
    }

    It 'stops when age-keygen gives no key' {
        Mock -ModuleName Strongbox Invoke-StrongboxTool { [pscustomobject]@{ ExitCode = 1; Output = [byte[]]@(); ErrorText = '' } }
        Assert-Refused (Invoke-KeyCommand).Error 'StrongboxKeyFailed'
        $script:fake.Copies | Should -HaveCount 0
    }
}

Describe 'Keys that exist' {
    BeforeEach { Use-NewStore }

    It 'refuses to replace them without -Replace, and says what that would mean' {
        $null = New-Keys
        $before = [IO.File]::ReadAllBytes($script:keys)
        $script:fake.Copies.Clear()
        $run = Invoke-KeyCommand
        Assert-Refused $run.Error 'StrongboxKeysExist' '-Replace.*older key'
        $script:fake.Copies | Should -HaveCount 0
        [IO.File]::ReadAllBytes($script:keys) | Should -Be $before
    }

    It 'refuses without -Replace when the file is damaged too' {
        [IO.File]::WriteAllText($script:keys, 'x')
        Assert-Refused (Invoke-KeyCommand).Error 'StrongboxKeysExist'
    }

    It 'replaces them with -Replace, and says first and last to keep the entry of the older key' {
        $old = Get-Entries (New-Keys).Said
        $first = Read-Keys
        $run = New-Keys @{ Replace = $true }
        [regex]::Matches($run.Said, "Keep the entry '$old' too").Count | Should -Be 2
        [regex]::Matches($run.Said, 'Keep any other strongbox-recovery entry').Count | Should -Be 2
        Get-Entries $run.Said | Should -HaveCount 2
        $second = Read-Keys
        $second.RecoveryRecipient | Should -Not -Be $first.RecoveryRecipient
        $second.CheckKey | Should -Not -Be $first.CheckKey
    }

    It 'keeps the keys in use when a replacement is stopped' {
        $null = New-Keys
        $before = [IO.File]::ReadAllBytes($script:keys)
        Set-Answers $script:save, $script:stop
        $run = Invoke-KeyCommand @{ Replace = $true }
        Assert-Refused $run.Error 'StrongboxKeyNotSaved' 'has not changed'
        [IO.File]::ReadAllBytes($script:keys) | Should -Be $before
    }

    It 'speaks of older backups when only the backups are left' {
        $null = New-Item -ItemType File -Force -Path (Join-Path $env:STRONGBOX_HOME 'backups' 'strongbox-x.age')
        [regex]::Matches((New-Keys).Said, 'Keep any other strongbox-recovery entry').Count | Should -Be 2
    }

    It 'says to keep other entries when this PC shows no older keys, and when it cannot tell which' {
        (New-Keys).Said | Should -Match 'Keep any other strongbox-recovery entry'
        [IO.File]::WriteAllText($script:keys, 'x')
        (New-Keys @{ Replace = $true }).Said | Should -Match 'Keep any other strongbox-recovery entry'
    }

    It 'has both entries kept when a replacement does not read back' {
        $old = Get-Entries (New-Keys).Said
        Mock -ModuleName Strongbox Write-StrongboxFile { [IO.File]::WriteAllBytes($Path, [byte[]](1, 2, 3)) }
        Set-Answers $script:save, $script:pasteSaved
        $run = Invoke-KeyCommand @{ Replace = $true }
        Assert-Refused $run.Error 'StrongboxKeysDamaged' "Keep the entry '$old' too"
        Get-Entries $run.Error.Exception.Message | Should -HaveCount 2
        $run.Error.Exception.Message | Should -Not -Match 'delete it|still opens the backups you have'
    }

    It 'says that nothing was written when another program holds the file at the write' {
        $old = Get-Entries (New-Keys).Said
        $script:fake.Path = $script:keys
        Set-Answers $script:save, { param($Fake) $Fake.Hold = [IO.File]::Open($Fake.Path, 'Open', 'ReadWrite', 'None'); $Fake.Manager }
        try { $run = Invoke-KeyCommand @{ Replace = $true } } finally { $script:fake.Hold.Dispose() }
        Assert-Refused $run.Error 'StrongboxKeysBlocked' 'Nothing was written.*delete it'
        Get-Entries $run.Error.Exception.Message | Should -Not -Contain $old
    }

    It 'does not replace keys that another run wrote meanwhile <Case>' -ForEach @(@{ Case = 'without -Replace'; Options = @{} }, @{ Case = 'with -Replace'; Options = @{ Replace = $true } }) {
        if ($Options.Count) { $null = New-Keys }
        $script:fake.Path = $script:keys
        Set-Answers $script:save, { param($Fake) [IO.File]::WriteAllText($Fake.Path, 'theirs'); $Fake.Manager }
        $run = Invoke-KeyCommand $Options
        Assert-Refused $run.Error 'StrongboxKeysExist'
        [IO.File]::ReadAllText($script:keys) | Should -Be 'theirs'
    }
}

Describe 'Reading the keys back' {
    BeforeEach { Use-NewStore }

    It 'fails, and so does the next backup, whichever byte of the file is changed' {
        # Before the keys: a write in a home that has them starts a backup.
        Save-Secret 'a' 'made-up-a'
        $null = New-Keys
        $good = [IO.File]::ReadAllBytes($script:keys)
        $opened = InModuleScope Strongbox -Parameters @{ G = $good; P = $script:keys } {
            for ($i = 0; $i -lt $G.Length; $i++) {
                $bytes = [byte[]]$G.Clone()
                $bytes[$i] = $bytes[$i] -bxor 1
                [IO.File]::WriteAllBytes($P, $bytes)
                try { $null = Read-StrongboxBackupKeys; $i } catch { if ($_.FullyQualifiedErrorId -notlike 'StrongboxKeysDamaged*') { throw } }
            }
        }
        $opened | Should -BeNullOrEmpty

        Assert-Refused (Get-ThrownError { Export-StrongboxBackup }) 'StrongboxKeysDamaged' '-Replace'
        Test-Path -LiteralPath (Join-Path $env:STRONGBOX_HOME 'backups') | Should -BeFalse
        [IO.File]::WriteAllBytes($script:keys, $good)
        Export-StrongboxBackup | Should -Exist
    }

    It 'fails for a file that is <Case>' -ForEach @(@{ Case = 'empty'; Change = { param($b) , [byte[]]@() } }, @{ Case = 'cut short'; Change = { param($b) , [byte[]]$b[0..99] } }, @{ Case = 'longer'; Change = { param($b) , [byte[]]($b + [byte]1) } }) {
        $null = New-Keys
        [IO.File]::WriteAllBytes($script:keys, (& $Change ([IO.File]::ReadAllBytes($script:keys))))
        Assert-Refused (Get-ThrownError { Read-Keys }) 'StrongboxKeysDamaged'
    }

    It 'says that none were made yet' {
        Assert-Refused (Get-ThrownError { Read-Keys }) 'StrongboxKeysAbsent' 'strongbox backup key'
    }

    It 'does not call keys damaged that another program holds' {
        $null = New-Keys
        $held = [IO.File]::Open($script:keys, 'Open', 'ReadWrite', 'None')
        try { Assert-Refused (Get-ThrownError { Read-Keys }) 'StrongboxKeysBlocked' } finally { $held.Dispose() }
    }
}

Describe 'Who may start it' {
    BeforeAll {
        # Reports how far the command came. It never reaches a key or the clipboard: the first tool call ends it.
        $script:probe = Join-Path $TestDrive 'probe.ps1'
        [IO.File]::WriteAllText($script:probe, @'
param($Module, $Answer, [switch] $Replace)
Import-Module $Module
& (Get-Module Strongbox) {
    function script:Invoke-StrongboxTool { throw 'reached age-keygen' }
    function script:Set-StrongboxClipboard { throw 'reached the clipboard' }
}
try { New-StrongboxRecoveryKey -Replace:$Replace } catch { [IO.File]::WriteAllText($Answer, "$($_.FullyQualifiedErrorId) $_"); throw }
'@)
    }
    BeforeEach { Use-NewStore }

    # cmd gets a hidden console of its own, so what is not redirected is a real console.
    It '<Outcome> with <Case>, -Replace <Replace>' -ForEach @(
        foreach ($replace in $false, $true) {
            @{ Case = 'a console'; Options = ''; Redirect = ''; Claude = $null; Outcome = 'starts'; Expected = 'reached age-keygen'; Replace = $replace }
            @{ Case = 'stdin redirected'; Options = ''; Redirect = '< nul'; Claude = $null; Outcome = 'is refused'; Expected = '^StrongboxKeyRefused.*person at a terminal'; Replace = $replace }
            @{ Case = 'stdout redirected'; Options = ''; Redirect = '> nul'; Claude = $null; Outcome = 'is refused'; Expected = '^StrongboxKeyRefused.*person at a terminal'; Replace = $replace }
            @{ Case = '-NonInteractive'; Options = '-NonInteractive'; Redirect = ''; Claude = $null; Outcome = 'is refused'; Expected = '^StrongboxKeyRefused.*person at a terminal'; Replace = $replace }
            @{ Case = 'a console that Claude Code opened'; Options = ''; Redirect = ''; Claude = '1'; Outcome = 'is refused'; Expected = '^StrongboxKeyRefused.*Claude Code'; Replace = $replace }
        }
    ) {
        $env:CLAUDECODE = $Claude
        $answer = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).txt"
        $before = Get-Files
        $line = "`"$script:pwsh`" -NoProfile $Options -File `"$script:probe`" `"$script:modulePath`" `"$answer`" $($Replace ? '-Replace' : '') $Redirect"
        $process = Start-Process -FilePath $env:ComSpec -ArgumentList "/d /s /c `"$line`"" -WindowStyle Hidden -PassThru
        # Read now, because the exit code of a process that ended is kept only for an open handle.
        $null = $process.Handle
        $process.WaitForExit()
        $process.ExitCode | Should -Not -Be 0
        $process.Dispose()
        [IO.File]::ReadAllText($answer) | Should -Match $Expected
        Get-Files | Should -Be $before
    }

    It 'has no parameter that lifts the refusal' {
        $common = [Management.Automation.PSCmdlet]::CommonParameters
        (Get-Command New-StrongboxRecoveryKey).Parameters.Keys | Where-Object { $_ -notin $common } | Should -Be 'Replace'
    }
}
