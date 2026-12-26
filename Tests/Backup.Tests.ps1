#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $script:modulePath -Force
    $script:saved = @{}
    foreach ($name in 'STRONGBOX_HOME', 'CLAUDECODE', 'PATH', 'TEMP', 'TMP', 'BACKUP_TEST_KEY') { $script:saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    # winget puts age on the user's PATH, which a shell opened earlier does not have.
    $env:PATH = "$env:PATH;$([Environment]::GetEnvironmentVariable('PATH', 'User'))"

    # The time limit of every test that runs age: a child of this process that is still there after a minute is stopped, and its call then fails.
    $script:watchdog = Start-ThreadJob {
        while ($true) {
            Start-Sleep -Seconds 2
            Get-Process -Name age, age-keygen -ErrorAction Ignore |
                Where-Object { $_.Parent.Id -eq $PID -and $_.StartTime -lt (Get-Date).AddMinutes(-1) } | Stop-Process -Force
        }
    }

    function New-Key {
        # Held in memory only.
        $made = InModuleScope Strongbox { Invoke-StrongboxTool -Tool age-keygen -Arguments @() }
        $made.ExitCode | Should -Be 0
        $lines = [Text.Encoding]::UTF8.GetString($made.Output).Split("`n").Trim()
        [pscustomobject]@{
            Secret = @($lines -like 'AGE-SECRET-KEY-*')[0]
            Public = @($lines -like '# public key: *')[0].Substring(14)
        }
    }
    function Use-NewHome {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:CLAUDECODE = $null
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
        $script:sent = Join-Path $env:STRONGBOX_HOME 'sent'
        $script:file = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).age"
    }
    function Use-NewStore { Use-NewHome; InModuleScope Strongbox { Initialize-StrongboxStore } }
    function Save { $p = $args[0]; InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxRecord @P } }
    function Read-Record { $p = $args[0] ?? @{}; InModuleScope Strongbox -Parameters @{ P = $p } { Get-StrongboxRecord @P } }
    function Read-Value([string] $Name, [string] $StoreHome = $env:STRONGBOX_HOME) {
        InModuleScope Strongbox -Parameters @{ N = $Name; H = $StoreHome } { Read-StrongboxValue -Record (Get-StrongboxRecord -Name $N -StoreHome $H) -Use mask }
    }
    function Send([string] $Name, [string] $Target = 'api', [string] $State = 'sent') {
        InModuleScope Strongbox -Parameters @{ N = $Name; T = $Target; S = $State } {
            Save-StrongboxSent -Project 'owner/repo' -Target $T -Place 'host:path' -Records @(Get-StrongboxRecord -Name $N) -State $S
        }
    }
    function Get-SentFile([string] $Target = 'api', [string] $StoreHome = $env:STRONGBOX_HOME) { Join-Path $StoreHome 'sent' "t_owner%2Frepo=$Target.json" }
    function Get-Picture([string] $StoreHome = $env:STRONGBOX_HOME) {
        # All that a home holds, values opened, as text to compare.
        InModuleScope Strongbox -Parameters @{ H = $StoreHome } {
            foreach ($record in Get-StrongboxRecord -StoreHome $H) {
                $record.Value = Read-StrongboxValue -Record $record -Use mask
                $record | ConvertTo-Json -Compress
            }
            foreach ($item in Get-StrongboxSentRecord -StoreHome $H) { $item | ConvertTo-Json -Compress -Depth 4 }
        }
    }
    function Get-Bytes([string] $Folder = $env:STRONGBOX_HOME) {
        # Every file's name and content, to show that nothing changed.
        foreach ($item in Get-ChildItem -LiteralPath $Folder -Recurse -File -Force -ErrorAction Ignore | Where-Object Name -NE 'reads.log' | Sort-Object FullName) {
            "$($item.FullName) $((Get-FileHash -LiteralPath $item.FullName).Hash)"
        }
    }
    function Set-RecoveryKey([string] $Key) {
        $script:typed = $Key
        Mock -ModuleName Strongbox Read-StrongboxRecoveryKey { $script:typed }
    }
    function Import { $p = $args[0] ?? @{}; "$(Import-StrongboxBackup -Path $script:file @p 6>&1)" }
    function Import-Noted([hashtable] $Options = @{}) {
        # What was said is kept when the import throws.
        $said = [Collections.Generic.List[string]]::new()
        $thrown = $null
        try { Import-StrongboxBackup -Path $script:file @Options 6>&1 | ForEach-Object { $said.Add("$_") } } catch { $thrown = $_ }
        [pscustomobject]@{ Said = $said -join "`n"; Error = $thrown }
    }
    function Get-States { @(Get-StrongboxSentList | ForEach-Object { "$($_.Name)=$($_.State)" }) }
    function Get-Payload { InModuleScope Strongbox { , (Get-StrongboxBackupPayload) } }
    function Restore-Payload([byte[]] $Bytes) {
        # An import without age and without the key.
        InModuleScope Strongbox -Parameters @{ B = $Bytes } { Restore-StrongboxBackup -Backup (ConvertFrom-StrongboxBackupPayload -Bytes $B) -StoreHome (Get-StrongboxHome) 6>$null }
    }
    function Open-Backup([string] $Key, [string] $Path = $script:file) {
        InModuleScope Strongbox -Parameters @{ P = $Path; K = $Key } { Read-StrongboxBackup -Path $P -Key $K }
    }
    function Write-Payload($Payload) {
        # An encrypted file with any content, for backups that Export-StrongboxBackup would not write.
        $made = InModuleScope Strongbox -Parameters @{ B = [Text.Encoding]::UTF8.GetBytes(($Payload | ConvertTo-Json -Depth 6 -Compress)); R = $script:recovery.Public } {
            Invoke-StrongboxTool -Tool age -Arguments '-r', $R -InputBytes $B
        }
        [IO.File]::WriteAllBytes($script:file, $made.Output)
    }
    function Break-File([string] $Path) { [IO.File]::WriteAllText($Path, '{"format":1,"na') }
    function Lock-Value([string] $Name) {
        # The record still parses, but Windows cannot open its value, as after a reset of the profile.
        $path = Join-Path $script:store "s_$Name.json"
        $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json -DateKind String
        $bytes = [Convert]::FromBase64String($record.value)
        $bytes[-1] = $bytes[-1] -bxor 1
        $record.value = [Convert]::ToBase64String($bytes)
        [IO.File]::WriteAllText($path, ($record | ConvertTo-Json))
    }
    function Get-ThrownError([scriptblock] $Action) {
        try { & $Action | Out-Null } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Get-ErrorText {
        foreach ($entry in $global:Error) {
            $entry | Format-List * -Force | Out-String -Width 4000
            if ($entry -is [Management.Automation.ErrorRecord]) { "$($entry.TargetObject) $($entry.InvocationInfo.BoundParameters.Values)" }
            for ($fault = $entry.Exception ?? $entry; $fault -is [Exception]; $fault = $fault.InnerException) { $fault.ToString() }
        }
    }
    function Assert-Refused($ErrorRecord, [string] $Id, [string] $Naming = '') {
        $ErrorRecord.FullyQualifiedErrorId | Should -Match "^$Id(,|$)"
        $ErrorRecord.Exception.Message | Should -Not -Match 'not found|missing|unreadable|made-up|AGE-SECRET'
        $ErrorRecord.Exception.Message | Should -Match ([regex]::Escape($Naming))
    }

    if (-not ('BackupTestLock' -as [type])) {
        # Another thread, because the one that owns a mutex can always take it again.
        Add-Type -TypeDefinition @'
using System.Threading;
public static class BackupTestLock {
    public static bool IsFree(string name) {
        return System.Threading.Tasks.Task.Run(() => {
            Mutex mutex;
            if (!Mutex.TryOpenExisting(name, out mutex)) return true;
            using (mutex) {
                if (!mutex.WaitOne(0)) return false;
                mutex.ReleaseMutex();
                return true;
            }
        }).Result;
    }
}
'@
    }
    function Test-LockFree([string] $Name) { [BackupTestLock]::IsFree($Name) }

    $script:recovery = New-Key
    $script:check = New-Key
    $script:other = New-Key
    # What the restore-check key and the recovery public key come from.
    InModuleScope Strongbox -Parameters @{ K = [pscustomobject]@{ CheckKey = $script:check.Secret; RecoveryRecipient = $script:recovery.Public } } {
        $script:TestBackupKeys = $K
        function script:Read-StrongboxBackupKeys { $script:TestBackupKeys }
    }
}

AfterAll {
    $script:watchdog | Remove-Job -Force
    foreach ($name in $script:saved.Keys) { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
    Remove-Module Strongbox -Force
}

Describe 'Exporting' {
    BeforeEach { Use-NewStore; Save @{ Name = 'a'; Value = 'made-up-a' }; Save @{ Name = 'b'; Value = 'made-up-b' } }

    It 'puts a new file in backups, named by its time, and returns its path' {
        $first = Export-StrongboxBackup
        $second = Export-StrongboxBackup
        Split-Path $first | Should -Be (Join-Path $env:STRONGBOX_HOME 'backups')
        Split-Path $first -Leaf | Should -Match '^strongbox-\d{8}T\d{13}Z\.age$'
        [string]::CompareOrdinal($second, $first) | Should -BeGreaterThan 0
        @(Get-ChildItem -LiteralPath (Split-Path $first)) | Should -HaveCount 2
        (Open-Backup $script:check.Secret $first).Records.Name | Should -Be 'a', 'b'
    }

    It 'opens with the recovery key and with the restore-check key, and not with a third' {
        $null = Export-StrongboxBackup -Path $script:file
        (Open-Backup $script:recovery.Secret).Records.Value | Should -Be 'made-up-a', 'made-up-b'
        (Open-Backup $script:check.Secret).Records.Value | Should -Be 'made-up-a', 'made-up-b'
        Assert-Refused (Get-ThrownError { Open-Backup $script:other.Secret }) 'StrongboxBackupUnusable' 'key'
    }

    It 'logs one line for the run, without a name' {
        $null = Export-StrongboxBackup -Path $script:file
        $lines = @([IO.File]::ReadAllLines((Join-Path $env:STRONGBOX_HOME 'reads.log')) | ConvertFrom-Json)
        $lines | Should -HaveCount 1
        $lines[0].use | Should -Be 'backup'
        $lines[0].name | Should -BeNullOrEmpty
    }

    It 'fails with the name of a record that is <Case>, and leaves no file' -ForEach @(
        @{ Case = 'damaged'; Id = 'StrongboxBackupRefused' }, @{ Case = 'blocked'; Id = 'StrongboxBackupRefused' }, @{ Case = 'locked'; Id = 'StrongboxValueLocked' }
    ) {
        $path = Join-Path $script:store 's_b.json'
        $held = $null
        try {
            switch ($Case) {
                'damaged' { Break-File $path }
                'blocked' { $held = [IO.File]::Open($path, 'Open', 'ReadWrite', 'None') }
                'locked' { Lock-Value 'b' }
            }
            Assert-Refused (Get-ThrownError { Export-StrongboxBackup }) $Id "'b'"
            Assert-Refused (Get-ThrownError { Export-StrongboxBackup -Path $script:file }) $Id "'b'"
        } finally { if ($held) { $held.Dispose() } }
        Get-ChildItem -LiteralPath $TestDrive -Recurse -File -Include '*.age', '*.tmp' | Where-Object FullName -Like "$env:STRONGBOX_HOME*" | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:file | Should -BeFalse
    }

    It 'fails with the name of a target whose sent record is damaged' {
        Send 'a'
        Break-File (Get-SentFile)
        Assert-Refused (Get-ThrownError { Export-StrongboxBackup -Path $script:file }) 'StrongboxBackupRefused' "'api'"
        Test-Path -LiteralPath $script:file | Should -BeFalse
    }

    It 'gives the file of a damaged sent record, what is lost with it and the way on, which works' {
        Send 'a'
        Break-File (Get-SentFile)
        $thrown = Get-ThrownError { Export-StrongboxBackup -Path $script:file }
        Assert-Refused $thrown 'StrongboxBackupRefused' "'$(Get-SentFile)'"
        $thrown.Exception.Message | Should -Match 'move its file out of the folder.*lost'
        [IO.File]::Move((Get-SentFile), (Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"))
        Export-StrongboxBackup -Path $script:file | Should -Be $script:file
    }

    It 'does not replace a file that appears while it runs' {
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($folder)
        $script:file = Join-Path $folder 'x.age'
        Mock -ModuleName Strongbox Get-StrongboxRecipient { $script:check.Public }
        Mock -ModuleName Strongbox Invoke-StrongboxTool -ParameterFilter { $Tool -eq 'age' } {
            [IO.File]::WriteAllText($script:file, 'theirs')
            [pscustomobject]@{ ExitCode = 0; Output = [byte[]](1, 2, 3); ErrorText = '' }
        }
        Assert-Refused (Get-ThrownError { Export-StrongboxBackup -Path $script:file }) 'StrongboxBackupRefused' $script:file
        [IO.File]::ReadAllText($script:file) | Should -Be 'theirs'
        @(Get-ChildItem -LiteralPath $folder -Force) | Should -HaveCount 1
    }

    It 'fails without a store folder' {
        Use-NewHome
        Assert-Refused (Get-ThrownError { Export-StrongboxBackup }) 'StrongboxStoreUnavailable'
        Test-Path -LiteralPath $env:STRONGBOX_HOME | Should -BeFalse
    }

    It 'fails when the log refuses the read' {
        $env:CLAUDECODE = '1'
        $held = [IO.File]::Open((Join-Path $env:STRONGBOX_HOME 'reads.log'), 'OpenOrCreate', 'ReadWrite', 'None')
        try { Assert-Refused (Get-ThrownError { Export-StrongboxBackup -Path $script:file }) 'StrongboxReadNotLogged' } finally { $held.Dispose() }
        Test-Path -LiteralPath $script:file | Should -BeFalse
    }

    It 'never replaces a file, and says when it cannot write one' {
        [IO.File]::WriteAllText($script:file, 'an older backup')
        Assert-Refused (Get-ThrownError { Export-StrongboxBackup -Path $script:file }) 'StrongboxBackupRefused' $script:file
        [IO.File]::ReadAllText($script:file) | Should -Be 'an older backup'
        $nowhere = Join-Path $TestDrive 'no-such-folder' 'x.age'
        Assert-Refused (Get-ThrownError { Export-StrongboxBackup -Path $nowhere }) 'StrongboxWriteFailed' $nowhere
    }

    It 'writes nothing when age fails, or gives nothing back' {
        Mock -ModuleName Strongbox Get-StrongboxRecipient { $script:check.Public }
        foreach ($code in 1, 0) {
            $script:code = $code
            Mock -ModuleName Strongbox Invoke-StrongboxTool -ParameterFilter { $Tool -eq 'age' } { [pscustomobject]@{ ExitCode = $script:code; Output = [byte[]]@(); ErrorText = 'no luck' } }
            Assert-Refused (Get-ThrownError { Export-StrongboxBackup -Path $script:file }) 'StrongboxBackupFailed'
            Test-Path -LiteralPath $script:file | Should -BeFalse
        }
    }

    It 'refuses a private key where a public one belongs, before it can become an argument' {
        Mock -ModuleName Strongbox Invoke-StrongboxTool { throw 'started' }
        $global:Error.Clear()
        $thrown = Get-ThrownError { InModuleScope Strongbox -Parameters @{ F = $script:file; K = $script:other.Secret } { Write-StrongboxBackup -Path $F -Recipients $K } }
        Assert-Refused $thrown 'StrongboxKeyRefused'
        Get-ErrorText | Should -Not -Match $script:other.Secret
    }

    It 'takes a path relative to the current folder, with characters that are wildcards elsewhere' {
        Push-Location -LiteralPath $TestDrive
        try { $made = Export-StrongboxBackup -Path '.\back [1] up.age' } finally { Pop-Location }
        $made | Should -Be (Join-Path $TestDrive 'back [1] up.age')
        (Open-Backup $script:check.Secret $made).Records | Should -HaveCount 2
    }

    It 'holds the store while it reads the files, so that it sees one state' {
        $script:lockName = InModuleScope Strongbox { Get-StrongboxLockName -StoreHome (Get-StrongboxHome) }
        Mock -ModuleName Strongbox Get-StrongboxSentRecord { $script:free = Test-LockFree $script:lockName }
        $null = Export-StrongboxBackup -Path $script:file
        $script:free | Should -BeExactly $false
        Test-LockFree $script:lockName | Should -BeTrue
    }

    It 'leaves no value and no key on the disk or in $Error' {
        $env:TEMP = $env:TMP = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "temp-$([guid]::NewGuid().ToString('N'))")).FullName
        try {
            Set-RecoveryKey $script:recovery.Secret
            $global:Error.Clear()
            $made = Export-StrongboxBackup
            $script:file = $made
            $null = Import @{ Into = (Join-Path $env:STRONGBOX_HOME 'other') }
            $null = Get-ThrownError { Open-Backup $script:other.Secret }
            $files = @(Get-ChildItem -LiteralPath $env:STRONGBOX_HOME, $env:TEMP -Recurse -File -Force)
            $files.FullName | Should -Contain $made
            foreach ($item in $files) {
                $bytes = [IO.File]::ReadAllBytes($item.FullName)
                foreach ($encoding in [Text.Encoding]::Latin1, [Text.Encoding]::Unicode) {
                    $text = $encoding.GetString($bytes)
                    foreach ($hidden in 'made-up', [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('made-up-a')), 'AGE-SECRET-KEY') {
                        $text.Contains($hidden) | Should -BeFalse -Because "$($item.Name) must not hold it"
                    }
                }
            }
            Get-ErrorText | Should -Not -Match "made-up-[ab]|$($script:other.Secret)|$($script:recovery.Secret)|$($script:check.Secret)"
        } finally { $env:TEMP = $script:saved.TEMP; $env:TMP = $script:saved.TMP }
    }
}

Describe 'Importing into a home without a store' {
    BeforeEach {
        Use-NewStore
        Set-RecoveryKey $script:recovery.Secret
        Save @{ Name = 'Tools.Example'; Value = 'made-up-1'; Purpose = 'Testing "it"'; Owner = 'tools' }
        Save @{ Name = 'X'; Value = 'made-up-global' }
        Save @{ Name = 'X::owner/repo'; Value = " line`r`ntwo`t\ `"q`" $([char]0x20AC)$([char]::ConvertFromUtf32(0x1F511))$([char]0xFEFF)$([char]0x2028) " }
        Save @{ Name = '2026-12-25T10:00:00Z'; Value = '2026-12-25T10:00:00.0000000Z' }
        Save @{ Name = 'Tools.Example'; Purpose = 'Changed "it"' }
        Send 'Tools.Example'
        Send 'X::owner/repo' 'pi' 'may-hold'
        $null = Export-StrongboxBackup -Path $script:file
        $script:before = @(Get-Picture)
    }

    It 'gives identical records, valueIds and sent records in an empty home' {
        $script:before | Should -HaveCount 6
        $backup = $script:file
        Use-NewHome
        $script:file = $backup
        Import | Should -Match 'Restored 4 secrets'
        Get-Picture | Should -BeExactly $script:before
        @(Get-ChildItem -LiteralPath $env:STRONGBOX_HOME).Name | Sort-Object | Should -Be 'sent', 'store'
    }

    It 'restores into the folder given with -Into, and leaves the home alone' {
        $home1 = @(Get-Bytes)
        $target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = Import @{ Into = $target }
        Get-Picture $target | Should -BeExactly $script:before
        Get-Bytes | Should -BeExactly $home1
    }

    It 'refuses an empty -Into, which must not mean the real home' {
        $home1 = @(Get-Bytes)
        { Import-StrongboxBackup -Path $script:file -Into '' } | Should -Throw
        Get-Bytes | Should -BeExactly $home1
    }

    It 'brings back a lost store beside sent records that are still there, and keeps those' {
        Send 'X::owner/repo'
        $kept = @(Get-Bytes $script:sent)
        [IO.Directory]::Delete($script:store, $true)
        $null = Import
        Read-Value 'Tools.Example' | Should -Be 'made-up-1'
        Get-Bytes $script:sent | Should -BeExactly $kept
    }

    It 'leaves no store folder when a record cannot be written, and says so' {
        $target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Mock -ModuleName Strongbox Move-StrongboxFile { if ($Destination -like '*s_x*') { throw [IO.IOException]::new('disk') }; [IO.File]::Move($Source, $Destination, $true) }
        Assert-Refused (Get-ThrownError { Import @{ Into = $target } }) 'StrongboxWriteFailed' 'No secret was restored'
        Get-ChildItem -LiteralPath $target | Should -BeNullOrEmpty
    }

    It 'gives way to a store that appears while it runs' {
        $target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $made = Join-Path $target 'store'
        Mock -ModuleName Strongbox Move-StrongboxStore { $null = [IO.Directory]::CreateDirectory($Destination); [IO.File]::WriteAllText("$Destination\s_new.json", 'theirs'); [IO.Directory]::Move($Source, $Destination) }
        Assert-Refused (Get-ThrownError { Import @{ Into = $target } }) 'StrongboxWriteFailed' 'No secret was restored'
        [IO.File]::ReadAllText((Join-Path $made 's_new.json')) | Should -Be 'theirs'
        @(Get-ChildItem -LiteralPath $made) | Should -HaveCount 1
    }

    It 'leaves no store folder when it is killed halfway, and the next import completes' {
        $target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $signal = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script = Join-Path $TestDrive 'halfway.ps1'
        [IO.File]::WriteAllText($script, @'
param([string] $Module, [string] $Backup, [string] $Target, [string] $Signal)
$ErrorActionPreference = 'Stop'
Import-Module $Module
& (Get-Module Strongbox) {
    param($Backup, $Target, $Signal)
    $script:moves = 0
    function script:Read-StrongboxRecoveryKey { $env:BACKUP_TEST_KEY }
    function script:Move-StrongboxFile {
        param($Source, $Destination)
        if ($script:moves++ -eq 1) {
            [IO.File]::WriteAllText($Signal, '')
            Start-Sleep -Seconds 120
        }
        [IO.File]::Move($Source, $Destination, $true)
    }
    Import-StrongboxBackup -Path $Backup -Into $Target
} $Backup $Target $Signal
'@)
        $env:BACKUP_TEST_KEY = $script:recovery.Secret
        try {
            $process = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-NonInteractive', '-File', "`"$script`"", '-Module', "`"$script:modulePath`"", '-Backup', "`"$script:file`"", '-Target', "`"$target`"", '-Signal', "`"$signal`"")
        } finally { $env:BACKUP_TEST_KEY = $null }
        try {
            $limit = [datetime]::UtcNow.AddSeconds(90)
            while (-not [IO.File]::Exists($signal)) {
                if ($process.HasExited -or [datetime]::UtcNow -gt $limit) { throw 'The import did not get halfway within 90 seconds.' }
                Start-Sleep -Milliseconds 50
            }
        } finally {
            if (-not $process.HasExited) { $process.Kill($true) }
            $process.WaitForExit(10000) | Should -BeTrue
            $process.Dispose()
        }
        @(Get-ChildItem -LiteralPath $target -Recurse -File -Filter 's_*.json') | Should -HaveCount 1
        Test-Path -LiteralPath (Join-Path $target 'store') | Should -BeFalse

        $null = Import @{ Into = $target }
        Get-Picture $target | Should -BeExactly $script:before
        @(Get-ChildItem -LiteralPath $target).Name | Sort-Object | Should -Be 'sent', 'store'
    }
}

Describe 'Importing into a store that is there' {
    BeforeEach {
        Use-NewStore
        Set-RecoveryKey $script:recovery.Secret
        foreach ($name in 'a', 'b', 'c') { Save @{ Name = $name; Value = "made-up-$name"; Purpose = "for $name" } }
        Send 'a'
        $null = Export-StrongboxBackup -Path $script:file
    }

    It 'brings a damaged record back and keeps a newer value, and export then succeeds' {
        $id = (Read-Record @{ Name = 'a' }).ValueId
        Break-File (Join-Path $script:store 's_a.json')
        Save @{ Name = 'b'; Value = 'made-up-newer' }
        $said = Import
        $said | Should -Match 'Restored 1 secret'
        $said | Should -Not -Match "'b'"
        Read-Value 'a' | Should -Be 'made-up-a'
        (Read-Record @{ Name = 'a' }).ValueId | Should -Be $id
        (Read-Record @{ Name = 'a' }).Purpose | Should -Be 'for a'
        Read-Value 'b' | Should -Be 'made-up-newer'
        $again = Export-StrongboxBackup
        (Open-Backup $script:check.Secret $again).Records.Value | Should -Be 'made-up-a', 'made-up-newer', 'made-up-c'
    }

    It 'replaces healthy records with -Force, and names each that was changed after the backup' {
        Save @{ Name = 'b'; Value = 'made-up-newer'; Purpose = 'other' }
        Save @{ Name = 'd'; Value = 'made-up-d' }
        $said = Import @{ Force = $true }
        $said | Should -Match "'b'"
        $said | Should -Not -Match "'a'|'c'|'d'"
        Read-Value 'b' | Should -Be 'made-up-b'
        (Read-Record @{ Name = 'b' }).Purpose | Should -Be 'for b'
        Read-Value 'd' | Should -Be 'made-up-d'
    }

    It 'replaces records whose value Windows cannot open, without -Force' {
        Lock-Value 'a'
        Lock-Value 'c'
        Save @{ Name = 'b'; Value = 'made-up-newer' }
        Import | Should -Match 'Restored 2 secrets'
        Read-Value 'a' | Should -Be 'made-up-a'
        Read-Value 'b' | Should -Be 'made-up-newer'
        Read-Value 'c' | Should -Be 'made-up-c'
    }

    It 'names a newer value before it replaces it, so that an import that fails later has shown it' {
        Save @{ Name = 'b'; Value = 'made-up-newer' }
        Mock -ModuleName Strongbox Move-StrongboxFile { if ($Destination -like '*s_c.json') { throw [IO.IOException]::new('disk') }; [IO.File]::Move($Source, $Destination, $true) }
        $first = Import-Noted @{ Force = $true }
        Assert-Refused $first.Error 'StrongboxWriteFailed' '2 of 3'
        $first.Said | Should -Match "'b'"
        $first.Said | Should -Not -Match "'a'|'c'"
        Read-Value 'b' | Should -Be 'made-up-b'
    }

    It 'names a record it replaces that was changed after the backup and could not be opened' {
        Save @{ Name = 'c'; Value = 'made-up-newer' }
        Lock-Value 'c'
        Import | Should -Match "'c'"
        Read-Value 'c' | Should -Be 'made-up-c'
    }

    It 'names damaged records that the backup does not hold, and leaves them' {
        Break-File (Join-Path $script:store 's_z.json')
        $home1 = @(Get-Bytes)
        Import | Should -Match "'z'"
        Get-Bytes | Should -BeExactly $home1
    }

    It 'adds a record the store does not hold, whatever the case of its name' {
        InModuleScope Strongbox { Remove-StrongboxRecord -Name 'a' }
        Save @{ Name = 'a'; Value = 'made-up-mine' }
        InModuleScope Strongbox { Remove-StrongboxRecord -Name 'b' }
        Import | Should -Match 'Restored 1 secret'
        Read-Value 'A' | Should -Be 'made-up-mine'
        Read-Value 'b' | Should -Be 'made-up-b'
    }

    It 'writes nothing and names the record when one is blocked<Case>' -ForEach @(
        @{ Case = ''; Options = @{} }, @{ Case = ', with -Force'; Options = @{ Force = $true } }
    ) {
        Break-File (Join-Path $script:store 's_a.json')
        $path = Join-Path $script:store 's_c.json'
        $hash = @(Get-Bytes)
        $held = [IO.File]::Open($path, 'Open', 'ReadWrite', 'None')
        try { $thrown = Get-ThrownError { Import $Options } } finally { $held.Dispose() }
        Assert-Refused $thrown 'StrongboxRecordBlocked' "'c'"
        Get-Bytes | Should -BeExactly $hash
    }

    It 'writes nothing when a sent record is blocked' {
        Break-File (Join-Path $script:store 's_a.json')
        $hash = @(Get-Bytes)
        $held = [IO.File]::Open((Get-SentFile), 'Open', 'ReadWrite', 'None')
        try { $thrown = Get-ThrownError { Import } } finally { $held.Dispose() }
        Assert-Refused $thrown 'StrongboxRecordBlocked' "'api'"
        Get-Bytes | Should -BeExactly $hash
    }

    It 'writes nothing when the log refuses the reads that tell healthy records apart' {
        Break-File (Join-Path $script:store 's_a.json')
        Lock-Value 'b'
        $hash = @(Get-Bytes)
        $env:CLAUDECODE = '1'
        $held = [IO.File]::Open((Join-Path $env:STRONGBOX_HOME 'reads.log'), 'OpenOrCreate', 'ReadWrite', 'None')
        try { $thrown = Get-ThrownError { Import } } finally { $held.Dispose() }
        Assert-Refused $thrown 'StrongboxReadNotLogged'
        Get-Bytes | Should -BeExactly $hash
    }

    It 'adds what only the backup has to a healthy sent record, as may hold<Case>' -ForEach @(
        @{ Case = ''; Options = @{}; States = 'a=may hold', 'a=out of date', 'b=may hold' }
        @{ Case = ', with -Force'; Options = @{ Force = $true }; States = 'a=out of date', 'a=may hold', 'b=may hold' }
    ) {
        $monday = $script:file
        Save @{ Name = 'a'; Value = 'made-up-later' }
        Send 'a'
        Send 'b'
        $friday = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).age"
        $null = Export-StrongboxBackup -Path $friday
        Use-NewHome
        $script:file = $monday
        $null = Import
        Get-States | Should -Be 'a=current'
        $script:file = $friday
        $null = Import $Options
        Get-States | Should -Be $States
        # The home now knows more than the earlier backup.
        $merged = @(Get-Bytes $script:sent)
        $script:file = $monday
        $null = Import
        Get-Bytes $script:sent | Should -BeExactly $merged
    }

    It 'adds the later backup to the sent records that a failed import of an earlier one left' {
        $monday = $script:file
        Send 'b'
        $friday = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).age"
        $null = Export-StrongboxBackup -Path $friday
        Use-NewHome
        $script:file = $monday
        Mock -ModuleName Strongbox Move-StrongboxStore { throw [IO.IOException]::new('disk') }
        Assert-Refused (Get-ThrownError { Import }) 'StrongboxWriteFailed' 'No secret was restored'
        Mock -ModuleName Strongbox Move-StrongboxStore { [IO.Directory]::Move($Source, $Destination) }
        $script:file = $friday
        $null = Import
        Get-States | Should -Be 'a=current', 'b=may hold'
    }

    It 'says may hold for a value whose file was emptied later, in either order of import, when the target <Case>' -ForEach @(
        @{ Case = 'had one place'; Place = $null; Rest = @() }
        @{ Case = 'has a copy at another place too'; Place = 'other:path'; Rest = 'b=current', 'b=may hold' }
    ) {
        $to = @{ Project = 'owner/repo'; Target = 'api' }
        InModuleScope Strongbox -Parameters @{ T = $to; P = $Place } {
            Save-StrongboxSent @T -Place 'host:path' -Records (Get-StrongboxRecord -Name 'a') -State sent -Replace
            if ($P) { Save-StrongboxSent @T -Place $P -Records (Get-StrongboxRecord -Name 'b') -State sent -Replace }
        }
        $full = Get-Payload
        InModuleScope Strongbox -Parameters @{ T = $to } {
            foreach ($state in 'may-hold', 'sent') { Save-StrongboxSent @T -Place 'host:path' -Records @() -State $state -Replace }
        }
        $emptied = Get-Payload
        foreach ($order in @($full, $emptied), @($emptied, $full)) {
            Use-NewHome
            foreach ($payload in $order) { Restore-Payload $payload }
            $states = @(Get-States)
            $states | Should -Contain 'a=may hold'
            $states | Should -Not -Contain 'a=current'
            foreach ($state in $states -notlike 'a=*') { $state | Should -BeIn $Rest }
            $states | Should -HaveCount ($Place ? 2 : 1)
        }
    }

    It 'has a backup give a time that no send it lacks is older than' {
        # A send that ends while the values are read is not in the backup.
        Mock -ModuleName Strongbox Read-StrongboxValue {
            if (-not $script:late) { $script:late = [datetime]::UtcNow }
            'made-up'
        }
        $script:late = $null
        $payload = Get-Payload
        $made = InModuleScope Strongbox -Parameters @{ B = $payload } { (ConvertFrom-StrongboxBackupPayload -Bytes $B).Made }
        $made | Should -BeLessThan $script:late
    }

    It 'takes the later time of an entry that both have, so that no send in between hides it' {
        # The target got value 1, then value 2, then value 1 again.
        $one = Read-Record @{ Name = 'a' }
        $first = Get-Payload
        Save @{ Name = 'a'; Value = 'made-up-2' }
        Send 'a'
        $second = Get-Payload
        InModuleScope Strongbox -Parameters @{ R = $one } { Save-StrongboxSent -Project 'owner/repo' -Target 'api' -Place 'host:path' -Records $R -State sent }
        $third = Get-Payload
        Use-NewHome
        Restore-Payload $first
        Restore-Payload $third
        $fourth = Get-Payload
        Use-NewHome
        Restore-Payload $second
        Restore-Payload $fourth
        (InModuleScope Strongbox { Get-StrongboxSentRecord }).Entries.ValueId | Should -Contain $one.ValueId
    }

    It 'does not call a value current that it brings back after a send of a later one began, <Case>' -ForEach @(
        @{ Case = 'with a backup that knows of an earlier send'; Empty = $false }, @{ Case = 'with a backup that knows of none'; Empty = $true }
    ) {
        if ($Empty) {
            [IO.File]::Delete((Get-SentFile))
            $script:file = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).age"
            $null = Export-StrongboxBackup -Path $script:file
            Send 'a'
        }
        Save @{ Name = 'a'; Value = 'made-up-later' }
        Send 'a' -State 'may-hold'
        $null = Import @{ Force = $true }
        Get-States | Should -Be 'a=may hold', 'a=out of date'
    }

    It 'names the real path of a damaged sent record made by hand, in an import and in an export: <File>' -ForEach @(
        @{ File = 't_owner%2Frepo=api - Copy.json' }, @{ File = 't_x.json' }, @{ File = 't_owner%2Frepo=a%70i.json' }
    ) {
        $path = Join-Path $script:sent $File
        Break-File $path
        Import | Should -Match ([regex]::Escape("'$path'"))
        Get-States | Should -Contain 'a=current'
        Assert-Refused (Get-ThrownError { Export-StrongboxBackup }) 'StrongboxBackupRefused' "'$path'"
    }

    It 'gives the time where the known part ends, when the backup has unknown sends itself' {
        Break-File (Get-SentFile)
        $null = Import
        $since = (Get-StrongboxSentList | Where-Object { -not $_.Name }).Time
        # The message gives whole seconds.
        Start-Sleep -Milliseconds 1100
        $script:file = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).age"
        $null = Export-StrongboxBackup -Path $script:file
        Break-File (Get-SentFile)
        Import | Should -Match "sent to it after $([regex]::Escape($since.ToString('u')))"
        (Get-StrongboxSentList | Where-Object { -not $_.Name }).Time | Should -Be $since
    }

    It 'says that sends since the backup are unknown when it replaces a damaged sent record' {
        Send 'b'
        Break-File (Get-SentFile)
        $said = Import
        $said | Should -Match "'api' of 'owner/repo'"
        $said | Should -Match 'sent to it after \d{4}-.*learned from other backups may be older.*may hold any secret'
        Get-States | Should -Be 'a=may hold', '=unknown'
        $row = Get-StrongboxSentList | Where-Object { -not $_.Name }
        $row.Time | Should -Be (Open-Backup $script:check.Secret).Made
        $row.Damaged | Should -BeFalse

        # The row outlives later sends, another import and a later backup, and a change of any secret names the target.
        Send 'c'
        $null = Import @{ Force = $true }
        Get-States | Should -Be 'a=may hold', 'c=current', '=unknown'
        "$(Set-StrongboxSecret -Name 'b' -Value 'made-up-next' 6>&1)" | Should -Match "'api'.*may hold an old copy of 'b'"
        $later = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).age"
        $null = Export-StrongboxBackup -Path $later
        Use-NewHome
        $script:file = $later
        $null = Import
        Get-States | Should -Be 'a=may hold', 'c=current', '=unknown'
    }

    It 'names a damaged sent record that the backup does not hold, with its file and the way on' {
        Send 'b' 'web'
        Break-File (Get-SentFile 'web')
        $home1 = @(Get-Bytes)
        $said = Import
        $said | Should -Match ([regex]::Escape("'$(Get-SentFile 'web')'"))
        $said | Should -Match 'move its file out of the folder'
        Get-Bytes | Should -BeExactly $home1
    }

    It 'clears what a killed import left, also beside a store' {
        $left = Join-Path $env:STRONGBOX_HOME '.strongbox-restoring'
        $null = [IO.Directory]::CreateDirectory((Join-Path $left 'store'))
        [IO.File]::WriteAllText((Join-Path $left 'store' 's_a.json'), 'x')
        $null = Import
        Test-Path -LiteralPath $left | Should -BeFalse
    }

    It 'leaves a sent record that knows more than the backup as it is, even with -Force, and brings back absent and damaged ones' {
        Save @{ Name = 'b'; Value = 'made-up-newer' }
        Send 'b'
        $kept = @(Get-Bytes $script:sent)
        $null = Import @{ Force = $true }
        Get-Bytes $script:sent | Should -BeExactly $kept

        # Later sends that the damaged file knew of are lost, so what it held is no longer certain.
        Break-File (Get-SentFile)
        $null = Import
        Get-States | Should -Be 'a=may hold', '=unknown'
        [IO.File]::Exists("$(Get-SentFile).damaged") | Should -BeTrue

        [IO.File]::Delete((Get-SentFile))
        $null = Import
        Get-States | Should -Be 'a=current'
    }

    It 'says how far it got when a write fails, and can be run again' {
        foreach ($name in 'a', 'b', 'c') { Break-File (Join-Path $script:store "s_$name.json") }
        Mock -ModuleName Strongbox Move-StrongboxFile { if ($Destination -like '*s_b.json') { throw [IO.IOException]::new('disk') }; [IO.File]::Move($Source, $Destination, $true) }
        Assert-Refused (Get-ThrownError { Import }) 'StrongboxWriteFailed' '1 of 3'
        Mock -ModuleName Strongbox Move-StrongboxFile { [IO.File]::Move($Source, $Destination, $true) }
        Import | Should -Match 'Restored 2 secrets'
        Read-Value 'c' | Should -Be 'made-up-c'
    }

    It 'holds the store until it has ended, so no other write lands in between' {
        $script:lockName = InModuleScope Strongbox { Get-StrongboxLockName -StoreHome (Get-StrongboxHome) }
        Mock -ModuleName Strongbox Move-StrongboxFile {
            $script:free = Test-LockFree $script:lockName
            [IO.File]::Move($Source, $Destination, $true)
        }
        Break-File (Join-Path $script:store 's_a.json')
        $null = Import
        $script:free | Should -BeExactly $false
        Test-LockFree $script:lockName | Should -BeTrue
    }
}

Describe 'Any order of sends, backups, damage and imports' {
    BeforeAll { $script:cases = [Collections.Generic.HashSet[string]]::new() }

    It 'leaves out no value that a target may hold, and calls none current that a known send replaced (seed <_>)' -ForEach (1..24 + 100, 133, 1136) {
        Use-NewStore
        InModuleScope Strongbox -Parameters @{ Seed = $_; Cases = $script:cases } {
            $random = [Random]::new($Seed)
            $storeHome = Get-StrongboxHome
            $file = Get-StrongboxSentPath -Project 'owner/repo' -Target 'api' -StoreHome $storeHome
            $to = @{ Project = 'owner/repo'; Target = 'api' }
            $names = 'a', 'b', 'c'
            foreach ($name in $names) { Save-StrongboxRecord -Name $name -Value 'made-up' }

            # The model: each send whose value the target may still hold, and the numbers of the sends this home was told
            # of, by the send itself or by a backup. Deleting the file loses those, and only a backup brings them back.
            $held = @()
            $sends = [Collections.Generic.List[object]]::new()
            $known = [Collections.Generic.HashSet[int]]::new()
            $backups = [Collections.Generic.List[object]]::new()
            $number = 0
            $damaged = $false
            $log = [Collections.Generic.List[string]]::new()
            for ($step = 0; $step -lt 40; $step++) {
                $act = ('save', 'send', 'send', 'send', 'send', 'export', 'export', 'damage', 'delete', 'lose', 'import', 'import', 'import')[$random.Next(13)]
                # Seeds from 1000 on empty places often, and lose the home instead of damaging it: the unknown sends that a
                # repair leaves turn nearly every entry to may-hold, whatever else the merge does.
                if ($Seed -ge 1000 -and $act -eq 'damage') { $act = 'lose' }
                if ($act -in 'lose', 'import' -and -not $backups.Count) { continue }
                if ($act -in 'send', 'export' -and $damaged) { continue }
                if ($act -in 'damage', 'delete' -and -not [IO.File]::Exists($file)) { continue }
                switch ($act) {
                    'save' {
                        $name = $names[$random.Next(3)]
                        Save-StrongboxRecord -Name $name -Value "made-up-$step"
                        $log.Add("save $name")
                    }
                    'send' {
                        $place = ('one', 'two')[$random.Next(2)]
                        $replace = $random.Next(2) -eq 0
                        $ends = $random.Next(3) -gt 0
                        $records = @($names | Where-Object { $random.Next(2) } | ForEach-Object { Get-StrongboxRecord -Name $_ })
                        if ($Seed -ge 1000 -and $random.Next(2)) { $records = @() }
                        Save-StrongboxSent @to -Place $place -Records $records -State may-hold -Replace:$replace
                        if ($ends) {
                            Save-StrongboxSent @to -Place $place -Records $records -State sent -Replace:$replace
                            $gone, $held = $held.Where({ $_.Place -eq $place -and ($replace -or $_.Name -in $records.Name) }, 'Split')
                            # The first number of the send that replaced it.
                            foreach ($item in $gone) { $item.ReplacedBy = $number + 1 }
                            # A send of no secret has a number too, so that a backup can know of it.
                            if ($replace -and -not $records) { $null = $known.Add(++$number) }
                        }
                        foreach ($record in $records) {
                            $null = $known.Add(++$number)
                            $item = [pscustomobject]@{ Number = $number; Name = $record.Name; Place = $place; ValueId = $record.ValueId; ReplacedBy = $null }
                            $held = @($held) + $item
                            $sends.Add($item)
                        }
                        $log.Add("send $($records.Name) to $place, replace $replace, ends $ends")
                    }
                    'export' {
                        $backups.Add([pscustomobject]@{ Bytes = (Get-StrongboxBackupPayload); Known = @($known) })
                        $log.Add("export $($backups.Count - 1)")
                    }
                    'damage' { [IO.File]::WriteAllText($file, '{'); $damaged = $true; $log.Add('damage') }
                    'delete' { [IO.File]::Delete($file); $damaged = $false; $known.Clear(); $log.Add('delete') }
                    default {
                        if ($act -eq 'lose') {
                            foreach ($folder in 'store', 'sent') {
                                $path = [IO.Path]::Combine($storeHome, $folder)
                                if ([IO.Directory]::Exists($path)) { [IO.Directory]::Delete($path, $true) }
                            }
                            $damaged = $false
                            $known.Clear()
                        }
                        $state = $damaged ? 'damaged' : [IO.File]::Exists($file) ? 'healthy' : 'absent'
                        $force = $random.Next(2) -eq 0
                        $which = $random.Next($backups.Count)
                        $log.Add("$act, import $which over $state, force $force")
                        Restore-StrongboxBackup -Backup (ConvertFrom-StrongboxBackupPayload -Bytes $backups[$which].Bytes) -StoreHome $storeHome -Force:$force 6>$null
                        foreach ($item in $backups[$which].Known) { $null = $known.Add($item) }
                        # A backup from before the first send has nothing to repair the file with.
                        $damaged = [bool]@(Get-StrongboxSentRecord | Where-Object Damaged)
                        $null = $Cases.Add("$state $force")
                    }
                }
                $rows = @(Get-StrongboxSentList)
                $entries = @(Get-StrongboxSentRecord | ForEach-Object Entries)
                foreach ($item in $held | Where-Object { $known.Contains($_.Number) }) {
                    $shown = $entries | Where-Object { $_.Name -eq $item.Name -and $_.Place -ceq $item.Place -and $_.ValueId -ceq $item.ValueId }
                    $any = $rows | Where-Object { -not $_.Name -and ($_.Damaged -or $item.Place -cnotin $_.Settled) }
                    if (-not $shown -and -not $any) { throw "Send $($item.Number) of $($item.Name) to $($item.Place) is not listed after:`n$($log -join "`n")" }
                }
                foreach ($row in $rows | Where-Object State -EQ 'current') {
                    $id = (Get-StrongboxRecord -Name $row.Name).ValueId
                    $there = $sends | Where-Object { $known.Contains($_.Number) -and $_.Name -eq $row.Name -and $_.Place -ceq $row.Place -and $_.ValueId -ceq $id -and -not ($_.ReplacedBy -and $known.Contains($_.ReplacedBy)) }
                    if (-not $there) { throw "$($row.Name) at $($row.Place) is called current after:`n$($log -join "`n")" }
                }
            }
        }
    }

    It 'has tried imports over a healthy, a damaged and an absent record, forced or not' {
        $script:cases | Sort-Object | Should -Be 'absent False', 'absent True', 'damaged False', 'damaged True', 'healthy False', 'healthy True'
    }
}

Describe 'Backups that cannot be used' {
    BeforeEach {
        Use-NewStore
        Set-RecoveryKey $script:recovery.Secret
        Save @{ Name = 'a'; Value = 'made-up-a' }
        $null = Export-StrongboxBackup -Path $script:file
        Break-File (Join-Path $script:store 's_a.json')
        $script:before = @(Get-Bytes)
    }
    AfterEach { Get-Bytes | Should -BeExactly $script:before }

    It 'imports nothing with a key that does not fit' {
        Set-RecoveryKey $script:other.Secret
        $global:Error.Clear()
        Assert-Refused (Get-ThrownError { Import @{ Force = $true } }) 'StrongboxBackupUnusable' 'key does not open'
        Get-ErrorText | Should -Not -Match $script:other.Secret
    }

    It 'imports nothing with text that is not a key, and does not show it' {
        foreach ($text in '', 'made-up-typo', "$($script:recovery.Secret)X", $script:recovery.Public) {
            Set-RecoveryKey $text
            $global:Error.Clear()
            Get-ThrownError { Import } | ForEach-Object { $_.FullyQualifiedErrorId | Should -Match 'StrongboxKeyRefused|StrongboxBackupUnusable' }
            if ($text) { Get-ErrorText | Should -Not -Match $text }
        }
    }

    It 'imports nothing from a file with one byte changed or cut short' {
        $bytes = [IO.File]::ReadAllBytes($script:file)
        $changed = $bytes.Clone()
        $changed[-1] = $changed[-1] -bxor 1
        foreach ($broken in $changed, $bytes[0..($bytes.Length - 2)], [byte[]]@()) {
            [IO.File]::WriteAllBytes($script:file, $broken)
            Assert-Refused (Get-ThrownError { Import @{ Force = $true } }) 'StrongboxBackupUnusable' $script:file
        }
    }

    It 'refuses a path without a file before it asks for the key' {
        Mock -ModuleName Strongbox Read-StrongboxRecoveryKey { throw 'asked' }
        [IO.File]::Delete($script:file)
        Assert-Refused (Get-ThrownError { Import }) 'StrongboxBackupUnusable' $script:file
    }

    It 'imports nothing from a payload with <Case>' -ForEach @(
        @{ Case = 'another format'; Change = { $args[0].format = 4 } }
        @{ Case = 'no list of records'; Change = { $args[0].Remove('records') } }
        @{ Case = 'no list of sent records'; Change = { $args[0].Remove('sent') } }
        @{ Case = 'a record without a value'; Change = { $args[0].records[1].value = '' } }
        @{ Case = 'a record without a valueId'; Change = { $args[0].records[1].valueId = $null } }
        @{ Case = 'a record whose name is refused'; Change = { $args[0].records[1].name = '::x' } }
        @{ Case = 'a record whose project is not the one in its name'; Change = { $args[0].records[1].project = 'owner/repo' } }
        @{ Case = 'a record whose time is not one'; Change = { $args[0].records[1].changed = 'yesterday' } }
        @{ Case = 'one name twice'; Change = { $args[0].records[1].name = 'A' } }
        @{ Case = 'unknown sends without a time'; Change = { $args[0].sent[0].unknown = @{ since = $null; until = $null; settled = @() } } }
        @{ Case = 'a sent record that does not parse'; Change = { $args[0].sent[0].secrets[0].state = 'perhaps' } }
    ) {
        $now = [datetime]::UtcNow.ToString('o')
        $payload = [ordered]@{
            format  = 3
            made    = $now
            records = @(foreach ($name in 'a', 'b') {
                    [ordered]@{ name = $name; project = $null; purpose = $null; owner = $null; created = $now; changed = $now; valueId = 'id'; value = 'made-up' }
                })
            sent    = @([ordered]@{ format = 1; project = 'owner/repo'; target = 'api'; secrets = @([ordered]@{ name = 'a'; place = ''; valueId = 'id'; state = 'sent'; time = $now }) })
        }
        Write-Payload $payload
        (Open-Backup $script:recovery.Secret).Records | Should -HaveCount 2
        & $Change $payload
        Write-Payload $payload
        $global:Error.Clear()
        Assert-Refused (Get-ThrownError { Import @{ Force = $true } }) 'StrongboxBackupUnusable' $script:file
        Get-ErrorText | Should -Not -Match 'made-up'
    }
}

Describe 'Asking for the recovery key' {
    It 'refuses when nobody is at a terminal, without prompting' {
        Mock -ModuleName Strongbox Test-StrongboxInteractive { $false }
        Mock -ModuleName Strongbox Read-Host { throw 'asked' }
        Assert-Refused (Get-ThrownError { InModuleScope Strongbox { Read-StrongboxRecoveryKey } }) 'StrongboxKeyRefused' 'terminal'
    }

    It 'reads it masked, and drops blanks around it' {
        Mock -ModuleName Strongbox Test-StrongboxInteractive { $true }
        $script:secure = ConvertTo-SecureString ' made-up-key ' -AsPlainText -Force
        Mock -ModuleName Strongbox Read-Host { $script:secure } -ParameterFilter { $AsSecureString }
        InModuleScope Strongbox { Read-StrongboxRecoveryKey } | Should -BeExactly 'made-up-key'
        Should -Invoke -ModuleName Strongbox Read-Host -Times 1 -Exactly
    }

    It 'offers no parameter that takes a key' {
        (Get-Command Import-StrongboxBackup).Parameters.Keys | Where-Object { $_ -notin [Management.Automation.PSCmdlet]::CommonParameters } | Sort-Object | Should -Be 'Force', 'Into', 'Path'
        (Get-Command Export-StrongboxBackup).Parameters.Keys | Where-Object { $_ -notin [Management.Automation.PSCmdlet]::CommonParameters } | Should -Be 'Path'
    }
}
