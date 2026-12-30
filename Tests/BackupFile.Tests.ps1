#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $moduleFile = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    $savedHome = $env:STRONGBOX_HOME
    $savedPath = $env:PATH
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'strongbox-home'
    Import-Module $moduleFile -Force

    function New-MadeUpText { "made-up-$([guid]::NewGuid().ToString('N'))" }

    function New-Key {
        $lines = & age-keygen 2>$null
        [pscustomobject]@{
            Public  = @($lines -match '^# public key: ')[0] -replace '^# public key: '
            Private = ConvertTo-SecureString @($lines -match '^AGE-SECRET-KEY-')[0] -AsPlainText -Force
        }
    }

    function New-Entry {
        param([string] $Name, $Value, [string] $Project)
        [pscustomobject]@{
            oldName = $null; newName = $Name; scope = $Project ? 'project' : 'global'; project = $Project ? $Project : $null
            value = $Value; usedBy = @('a script', 'another "one"'); purpose = "caf$([char]0xE9)"; rotationDays = 90
            status = 'keep'; owner = 'someone'; lastRotated = '2026-01-02T03:04:05.1000000Z'
        }
    }

    function Write-Backup {
        param([string] $Path, [string[]] $Recipients, [object[]] $Entries)
        InModuleScope Strongbox -Parameters @{ Splat = $PSBoundParameters } { param($Splat) Write-StrongboxBackupFile @Splat }
    }
    function Read-Backup {
        param([string] $Path, [securestring] $Key)
        InModuleScope Strongbox -Parameters @{ Splat = $PSBoundParameters } { param($Splat) Read-StrongboxBackupFile @Splat }
    }
    function Get-Config { InModuleScope Strongbox { Get-StrongboxBackupConfig } }
    function Update-Config {
        param([scriptblock] $Edit)
        InModuleScope Strongbox -Parameters @{ Edit = $Edit } { param($Edit) Update-StrongboxBackupConfig -Edit $Edit }
    }
    function ConvertTo-Text { param($Entries) $Entries | ForEach-Object { ConvertTo-Json -InputObject $_ -Compress } }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
    $env:PATH = $savedPath
}

Describe 'A backup file' {
    BeforeAll {
        $recovery = New-Key
        $check = New-Key
        $recipients = $recovery.Public, $check.Public
    }
    BeforeEach {
        $folder = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory -Path $folder | Out-Null
        $file = Join-Path $folder 'strongbox-1.age'
    }

    It 'comes back the same with the <Which> key' -ForEach @{ Which = 'recovery' }, @{ Which = 'check' } {
        $made = New-MadeUpText
        $entries = @(
            New-Entry 'lines' "$made`r`nsecond`n`tthird`n"
            New-Entry 'quotes' "'$made' `"x`" \n \\ {`"a`":[1]} `$x ``"
            New-Entry 'lines' "$made of a project" 'owner/project'
            New-Entry 'date' '2026-01-02T03:04:05+02:00'
            New-Entry 'digits' '007'
            New-Entry 'letters' "$([char]0xE9)$([char]::ConvertFromUtf32(0x1F511))$([char]0)$([char]0x2028)<&>"
            New-Entry 'blanks' '  '
            New-Entry 'empty' ''
        )
        $before = [datetime]::UtcNow
        Write-Backup $file $recipients $entries
        $backup = Read-Backup $file ($Which -eq 'recovery' ? $recovery.Private : $check.Private)

        $backup.Entries.Count | Should -Be $entries.Count
        for ($i = 0; $i -lt $entries.Count; $i++) {
            [string]::Equals($backup.Entries[$i].value, $entries[$i].value, 'Ordinal') | Should -BeTrue -Because $entries[$i].newName
        }
        ConvertTo-Text $backup.Entries | Should -BeExactly (ConvertTo-Text $entries)
        $backup.Device | Should -BeExactly ([Environment]::MachineName)
        $backup.MadeAt.Kind | Should -Be 'Utc'
        $backup.MadeAt | Should -BeGreaterOrEqual $before
        $backup.MadeAt | Should -BeLessOrEqual ([datetime]::UtcNow)
    }

    It 'holds one entry, and none, as a list' {
        Write-Backup $file $recipients @(@{ newName = 'a'; value = 'x' })
        $entries = (Read-Backup $file $check.Private).Entries
        , $entries | Should -BeOfType [array]
        $entries[0].value | Should -BeExactly 'x'
        $entries[0].owner | Should -BeNullOrEmpty

        $none = Join-Path $folder 'strongbox-2.age'
        Write-Backup $none $recipients @()
        , (Read-Backup $none $check.Private).Entries | Should -BeOfType [array]
        (Read-Backup $none $check.Private).Entries.Count | Should -Be 0
    }

    It 'is not written when an entry <Case>, and the error names it' -ForEach @(
        @{ Case = 'has no value'; Get = { $null }; Says = 'no readable value' }
        @{ Case = 'is a key pair'; Get = { [pscredential]::new('user', (ConvertTo-SecureString $made -AsPlainText -Force)) }; Says = 'PSCredential' }
        @{ Case = 'is a table'; Get = { @{ a = $made } }; Says = 'Hashtable' }
        @{ Case = 'is made of bytes'; Get = { , [byte[]](1, 2) }; Says = 'Byte\[\]' }
        @{ Case = 'is no valid text'; Get = { "$made$([char]0xD83D)" }; Says = 'Unicode' }
    ) {
        $made = New-MadeUpText
        $entries = (New-Entry 'good' $made), (New-Entry 'bad' (& $Get) 'owner/project'), (New-Entry 'worse' $null)
        $failure = { Write-Backup $file $recipients $entries } | Should -Throw -PassThru
        $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxBackupRefused*'
        $failure.Exception.Message | Should -Match "'bad::owner/project' \([^)]*$Says"
        $failure.Exception.Message | Should -Match "'worse'"
        $failure.Exception.Message | Should -Not -Match "'good'|$made"
        Get-ChildItem -LiteralPath $folder -Force | Should -BeNullOrEmpty
    }

    It 'is not written when it would drop a field or lack a name' {
        { Write-Backup $file $recipients @(@{ newName = 'a'; value = 'x'; note = 'y' }) } | Should -Throw "*'a'*'note'*"
        { Write-Backup $file $recipients @(@{ newName = 'a'; value = 'x' }, @{ name = 'b'; value = 'x' }) } | Should -Throw '*entry 2*'
        Get-ChildItem -LiteralPath $folder -Force | Should -BeNullOrEmpty
    }

    It 'never replaces a file' {
        Set-Content -LiteralPath $file -Value 'kept'
        { Write-Backup $file $recipients @(New-Entry 'a' 'x') } | Should -Throw '*exists already*'
        Get-Content -LiteralPath $file | Should -BeExactly 'kept'
    }

    It 'does not replace a file that appears during the write' {
        Mock -ModuleName Strongbox Move-StrongboxManifestFile {
            [System.IO.File]::WriteAllText($To, 'kept')
            [System.IO.File]::Move($From, $To, $Overwrite)
        }
        { Write-Backup $file $recipients @(New-Entry 'a' 'x') } | Should -Throw '*exists already*'
        Get-Content -LiteralPath $file | Should -BeExactly 'kept'
        (Get-ChildItem -LiteralPath $folder -Force).Name | Should -BeExactly 'strongbox-1.age'
    }

    It 'has no name and leaves nothing when the write stops half way' {
        Mock -ModuleName Strongbox Write-StrongboxPrivateFile { [System.IO.File]::WriteAllBytes($Path, $Bytes[0..20]); throw 'disk full' }
        { Write-Backup $file $recipients @(New-Entry 'a' 'x') } | Should -Throw '*disk full*'
        Get-ChildItem -LiteralPath $folder -Force | Should -BeNullOrEmpty
    }

    It 'is not written when age fails' {
        Mock -ModuleName Strongbox Invoke-StrongboxTool { [pscustomobject]@{ ExitCode = 1; Output = [byte[]](1, 2); ErrorText = 'age: no' } }
        { Write-Backup $file $recipients @(New-Entry 'a' 'x') } | Should -Throw '*exit code 1*age: no*'
        Get-ChildItem -LiteralPath $folder -Force | Should -BeNullOrEmpty
    }

    It 'is refused for a recipient that is no public key, without repeating it' {
        $private = [System.Net.NetworkCredential]::new('', $recovery.Private).Password
        $failure = { Write-Backup $file $recovery.Public, $private @(New-Entry 'a' 'x') } | Should -Throw '*public key*' -PassThru
        "$failure" | Should -Not -Match $private
    }

    It 'needs its folder' {
        { Write-Backup (Join-Path $folder 'none' 'a.age') $recipients @(New-Entry 'a' 'x') } | Should -Throw '*no folder*none*'
    }

    It 'takes a path from the current folder of PowerShell' {
        Push-Location -LiteralPath $folder
        try {
            Write-Backup 'strongbox-1.age' $recipients @(New-Entry 'a' 'x')
            (Read-Backup './strongbox-1.age' $check.Private).Entries[0].value | Should -BeExactly 'x'
        } finally { Pop-Location }
        $file | Should -Exist
    }

    It 'can be read by the user only on Linux' {
        if (-not $IsLinux) { Set-ItResult -Skipped -Because 'file modes are there on Linux only' }
        Write-Backup $file $recipients @(New-Entry 'a' 'x')
        & stat -c '%a' $file | Should -BeExactly '600'
    }

    It 'is refused with another key' {
        Write-Backup $file $recipients @(New-Entry 'a' 'x')
        { Read-Backup $file (New-Key).Private } | Should -Throw '*cannot be opened*does not fit*'
    }

    It 'is refused with a mistyped key, which is not repeated' {
        Write-Backup $file $recipients @(New-Entry 'a' 'x')
        $text = [System.Net.NetworkCredential]::new('', $check.Private).Password
        $last = $text.EndsWith('Q') ? 'P' : 'Q'
        foreach ($typed in "$($text.Substring(0, $text.Length - 1))$last", $text.Substring(4), 'x y') {
            $failure = { Read-Backup $file (ConvertTo-SecureString $typed -AsPlainText -Force) } | Should -Throw '*cannot be opened*' -PassThru
            "$failure" | Should -Not -Match ([regex]::Escape($typed))
        }
    }

    It 'is refused when a byte changed, wherever it is' {
        # Over 64 KB, so that age works on the values in more than one part.
        Write-Backup $file $recipients @(New-Entry 'a' ('x' * 100000))
        $bytes = [System.IO.File]::ReadAllBytes($file)
        foreach ($at in 0, 40, 400, 1000, 70000, ($bytes.Count - 1)) {
            $changed = $bytes.Clone()
            $changed[$at] = $changed[$at] -bxor 1
            $copy = Join-Path $folder "changed-$at.age"
            [System.IO.File]::WriteAllBytes($copy, $changed)
            { Read-Backup $copy $check.Private } | Should -Throw '*cannot be opened*' -Because "byte $at changed"
        }
    }

    It 'is refused when it is cut off, wherever that is' {
        Write-Backup $file $recipients @(New-Entry 'a' ('x' * 200000))
        $bytes = [System.IO.File]::ReadAllBytes($file)
        # The last part begins after the header, the 16 bytes of the nonce and whole parts of 65536 + 16 bytes.
        $text = [System.Text.Encoding]::Latin1.GetString($bytes)
        $start = $text.IndexOf("`n", $text.IndexOf("`n--- ", [StringComparison]::Ordinal) + 1, [StringComparison]::Ordinal) + 1 + 16
        $bytes.Count | Should -BeGreaterThan ($start + 3 * 65552)
        foreach ($length in 0, 10, 300, ($start + 65552), ($start + 2 * 65552), ($bytes.Count - 1)) {
            $copy = Join-Path $folder "cut-$length.age"
            [System.IO.File]::WriteAllBytes($copy, [System.ArraySegment[byte]]::new($bytes, 0, $length).ToArray())
            { Read-Backup $copy $check.Private } | Should -Throw '*cannot be opened*' -Because "$length bytes are left"
        }
    }

    It 'is refused when it opens but holds <Case>' -ForEach @(
        @{ Case = 'no JSON'; Text = 'hello' }
        @{ Case = 'half of a backup'; Text = '{"format":3,"madeAt":"2026-01-02T03:04:05.0000000Z","entries":[{"newName":"a"' }
        @{ Case = 'another format'; Text = '{"format":4,"madeAt":"2026-01-02T03:04:05.0000000Z","device":"d","entries":[]}' }
        @{ Case = 'no entries'; Text = '{"format":3,"madeAt":"2026-01-02T03:04:05.0000000Z","device":"d"}' }
        @{ Case = 'an entry without a value'; Text = '{"format":3,"madeAt":"2026-01-02T03:04:05.0000000Z","device":"d","entries":[{"newName":"a","value":null}]}' }
    ) {
        $Text | & age -e -r $check.Public -o $file
        { Read-Backup $file $check.Private } | Should -Throw '*cannot be opened*not a whole*'
    }

    It 'is refused when it is missing' {
        { Read-Backup $file $check.Private } | Should -Throw '*cannot be opened*no such file*'
    }

    It 'gives neither a value nor a key to a program as an argument' {
        $made = New-MadeUpText
        $seen = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Strongbox New-StrongboxToolStart -RemoveParameterType 'Arguments' {
            $seen.AddRange([string[]]$Arguments)
            throw 'not started'
        }
        { Write-Backup $file $recipients @(New-Entry 'a' $made) } | Should -Throw '*not started*'
        Set-Content -LiteralPath $file -Value 'x'
        { Read-Backup $file $check.Private } | Should -Throw '*not started*'
        $seen | Should -Contain '-e'
        $seen | Should -Contain '-d'
        "$seen" | Should -Not -Match "$made|AGE-SECRET-KEY"
    }

    It 'is written while other programs open the new file at once' {
        $watch = [hashtable]::Synchronized(@{ Path = (Join-Path $folder 'new'); Stop = $false; Read = 0 })
        $readers = foreach ($n in 1..3) {
            $shell = [powershell]::Create()
            $null = $shell.AddScript({
                param($watch)
                $path = $watch.Path
                while (-not $watch.Stop) {
                    if ([System.IO.File]::Exists($path)) {
                        try { [System.IO.FileStream]::new($path, 'Open', 'Read', 'ReadWrite, Delete').Dispose(); $watch.Read++ } catch { continue }
                    }
                }
            }).AddArgument($watch)
            @{ Shell = $shell; Run = $shell.BeginInvoke() }
        }
        try {
            InModuleScope Strongbox -Parameters @{ Path = $watch.Path } {
                param($Path)
                foreach ($n in 1..5000) {
                    Write-StrongboxPrivateFile -Path $Path -Bytes ([byte[]](1, 2, 3))
                    # On Windows a file that is deleted while a reader holds it keeps its name for a moment.
                    while ([System.IO.File]::Exists($Path)) { try { [System.IO.File]::Delete($Path) } catch [System.IO.IOException], [System.UnauthorizedAccessException] { } }
                }
            }
        } finally {
            $watch.Stop = $true
            foreach ($reader in $readers) { $null = $reader.Shell.EndInvoke($reader.Run); $reader.Shell.Dispose() }
        }
        $watch.Read | Should -BeGreaterThan 0
    }

    It 'never puts a value on the disk in plain text' {
        $made = New-MadeUpText
        $watch = [hashtable]::Synchronized(@{ Folder = $folder; Text = $made; Stop = $false; Looks = 0; Plain = @(); Fault = $null })
        $shell = [powershell]::Create()
        $null = $shell.AddScript({
            param($watch)
            try {
                while (-not $watch.Stop) {
                    foreach ($path in [System.IO.Directory]::GetFiles($watch.Folder, '*', 'AllDirectories')) {
                        try {
                            $stream = [System.IO.FileStream]::new($path, 'Open', 'Read', 'ReadWrite, Delete')
                            try { $text = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::Latin1).ReadToEnd() } finally { $stream.Dispose() }
                        } catch { continue }
                        if ($text.Contains($watch.Text)) { $watch.Plain += [System.IO.Path]::GetFileName($path) }
                    }
                    $watch.Looks++
                }
            } catch { $watch.Fault = "$_" }
        }).AddArgument($watch)
        $watcher = [System.IO.FileSystemWatcher]::new($folder)
        $watcher.IncludeSubdirectories = $true
        $watcher.InternalBufferSize = 65536
        $sourceId = "backup-$([guid]::NewGuid())"
        $temp = New-Item -ItemType Directory -Path (Join-Path $folder 'temp')
        # A program that keeps a copy of its input does so in the folder for temporary files.
        $savedTemp = @{}
        foreach ($name in 'TEMP', 'TMP', 'TMPDIR') { $savedTemp[$name] = [Environment]::GetEnvironmentVariable($name) }
        $stop = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            Register-ObjectEvent -InputObject $watcher -EventName Created -SourceIdentifier $sourceId
            $watcher.EnableRaisingEvents = $true
            $run = $shell.BeginInvoke()

            [System.IO.File]::WriteAllText((Join-Path $temp 'planted'), "x $made x")
            while (-not $watch.Plain -and -not $watch.Fault -and $stop.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 10 }
            $watch.Plain | Should -Contain 'planted' -Because "the watcher has to see a plain file $($watch.Fault)"
            [System.IO.File]::Delete((Join-Path $temp 'planted'))
            $looks = $watch.Looks
            while ($watch.Looks -lt $looks + 2 -and -not $watch.Fault) { Start-Sleep -Milliseconds 5 }
            $watch.Plain = @()

            foreach ($name in $savedTemp.Keys) { [Environment]::SetEnvironmentVariable($name, $temp.FullName) }
            $before = $watch.Looks
            foreach ($n in 1..5) {
                $path = Join-Path $folder "strongbox-$n.age"
                Write-Backup $path $recipients @(1..200 | ForEach-Object { New-Entry "entry-$_" ("$made " * 100) })
                $null = Read-Backup $path $check.Private
            }
            $looks = $watch.Looks
            while ($watch.Looks -lt $looks + 2 -and -not $watch.Fault) { Start-Sleep -Milliseconds 5 }
            $looks | Should -BeGreaterThan $before
            $watch.Fault | Should -BeNullOrEmpty
            $watch.Plain | Should -BeNullOrEmpty

            $names = @(Get-Event -SourceIdentifier $sourceId | ForEach-Object { $_.SourceEventArgs.Name })
            ($names -like 'strongbox-*').Count | Should -BeGreaterOrEqual 5
            $names | Where-Object { $_ -notmatch '^strongbox-\d\.age(\.[0-9a-f]{32}\.tmp)?$' -and $_ -notmatch '\bplanted$' } | Should -BeNullOrEmpty
        } finally {
            foreach ($name in $savedTemp.Keys) { [Environment]::SetEnvironmentVariable($name, $savedTemp[$name]) }
            $watch.Stop = $true
            if ($run) { $null = $run.AsyncWaitHandle.WaitOne(10000) }
            $shell.Dispose()
            Unregister-Event -SourceIdentifier $sourceId -ErrorAction Ignore
            Get-Event -SourceIdentifier $sourceId -ErrorAction Ignore | Remove-Event
            $watcher.Dispose()
        }
    }
}

Describe 'The backup settings' {
    BeforeEach {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid())
        $folder = $env:STRONGBOX_HOME
        New-Item -ItemType Directory -Path $folder | Out-Null
        $file = Join-Path $folder 'backup-config.json'
        InModuleScope Strongbox { $script:StrongboxBackupConfigLockSeconds = 60 }
    }

    It 'are empty without a file, and reading makes none' {
        $config = Get-Config
        $config.format | Should -Be 1
        $config.recoveryPublicKey | Should -BeNullOrEmpty
        $config.checkPublicKey | Should -BeNullOrEmpty
        , $config.places | Should -BeOfType [array]
        $config.places.Count | Should -Be 0
        $file | Should -Not -Exist
    }

    It 'keep every place that two processes add, and every other field' {
        $text = '{"format":1,"recoveryPublicKey":"made-up-one","checkPublicKey":"made-up-two","places":[{"id":"first","new":[1]}],"later":{"at":"2026-01-02T03:04:05+02:00","list":[]}}'
        Set-Content -LiteralPath $file -Value $text
        $script = Join-Path $folder 'add.ps1'
        Set-Content -LiteralPath $script -Value @'
param($ModuleFile, $Folder, $Id)
$ErrorActionPreference = 'Stop'
Import-Module $ModuleFile -DisableNameChecking
& (Get-Module Strongbox) {
    param($Folder, $Id)
    [System.IO.File]::WriteAllText((Join-Path $Folder "ready-$Id"), '')
    while (-not (Test-Path -LiteralPath (Join-Path $Folder 'go'))) { Start-Sleep -Milliseconds 5 }
    foreach ($n in 1..25) {
        Update-StrongboxBackupConfig -Edit { param($config) $config.places += [pscustomobject]@{ id = "$Id-$n" }; $config }
    }
} $Folder $Id
'@
        $processes = foreach ($id in 'a', 'b') {
            $start = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            '-NoProfile', '-File', $script, $moduleFile, $folder, $id | ForEach-Object { $start.ArgumentList.Add($_) }
            $start.RedirectStandardError = $true
            [System.Diagnostics.Process]::Start($start)
        }
        try {
            while (@(Get-ChildItem -LiteralPath $folder -Filter 'ready-*').Count -lt 2) {
                if ($processes.HasExited -contains $true) { throw "A process ended early: $($processes.Where({ $_.HasExited })[0].StandardError.ReadToEnd())" }
                Start-Sleep -Milliseconds 20
            }
            Set-Content -LiteralPath (Join-Path $folder 'go') -Value ''
            foreach ($process in $processes) {
                $errorText = $process.StandardError.ReadToEnd()
                $process.WaitForExit()
                $process.ExitCode | Should -Be 0 -Because $errorText
            }
        } finally {
            $processes | Where-Object { -not $_.HasExited } | ForEach-Object { $_.Kill() }
        }
        $expected = @('first') + @(foreach ($id in 'a', 'b') { 1..25 | ForEach-Object { "$id-$_" } })
        ((Get-Config).places.id | Sort-Object) -join ',' | Should -BeExactly (($expected | Sort-Object) -join ',')

        $saved = [System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText($file))
        $saved['recoveryPublicKey'].ToString() | Should -BeExactly 'made-up-one'
        $saved['checkPublicKey'].ToString() | Should -BeExactly 'made-up-two'
        $saved['places'][0].ToJsonString() | Should -BeExactly '{"id":"first","new":[1]}'
        $saved['later']['at'].ToString() | Should -BeExactly '2026-01-02T03:04:05+02:00'
        $saved['later']['list'].ToJsonString() | Should -BeExactly '[]'
    }

    It 'stay a list of places when the edit leaves <Left>' -ForEach @{ Left = 1 }, @{ Left = 0 } {
        Update-Config { param($config) $config.places = @([pscustomobject]@{ id = 'a' }, [pscustomobject]@{ id = 'b' }); $config }
        $names = @('a', 'b') | Select-Object -First $Left
        Update-Config ({ param($config) $config.places = $config.places | Where-Object id -in $names; $config }.GetNewClosure())
        $places = (Get-Config).places
        , $places | Should -BeOfType [array]
        $places.Count | Should -Be $Left
    }

    It 'do not change when the edit <Case>' -ForEach @(
        @{ Case = 'throws'; Block = { throw 'no' }; Says = 'no' }
        @{ Case = 'returns nothing'; Block = { param($config) $config.places = @() }; Says = '*must return*' }
        @{ Case = 'returns two things'; Block = { param($config) $config; 'x' }; Says = '*must return*' }
        @{ Case = 'drops a field'; Block = { [pscustomobject]@{ format = 1; checkPublicKey = 'x'; places = @() } }; Says = '*recoveryPublicKey*' }
        @{ Case = 'changes the format'; Block = { param($config) $config.format = 2; $config }; Says = '*format*' }
    ) {
        Update-Config { param($config) $config.recoveryPublicKey = 'made-up'; $config }
        $before = [System.IO.File]::ReadAllText($file)
        { Update-Config $Block } | Should -Throw $Says
        [System.IO.File]::ReadAllText($file) | Should -BeExactly $before
        "$file.tmp" | Should -Not -Exist
    }

    It 'do not change when the new file cannot take their place' {
        Update-Config { param($config) $config.recoveryPublicKey = 'made-up'; $config }
        $before = [System.IO.File]::ReadAllText($file)
        Mock -ModuleName Strongbox Move-StrongboxManifestFile { throw 'stopped' }
        { Update-Config { param($config) $config.recoveryPublicKey = 'other'; $config } } | Should -Throw '*stopped*'
        [System.IO.File]::ReadAllText($file) | Should -BeExactly $before
        "$file.tmp" | Should -Not -Exist
    }

    It 'can be changed after a process died and left half a new file' {
        Set-Content -LiteralPath "$file.tmp" -Value '{"form'
        Update-Config { param($config) $config.recoveryPublicKey = 'made-up'; $config }
        (Get-Config).recoveryPublicKey | Should -BeExactly 'made-up'
        "$file.tmp" | Should -Not -Exist
    }

    It 'throw and stay as they are when the file is <Case>' -ForEach @(
        @{ Case = 'cut off'; Text = '{"format":1,"pla' }
        @{ Case = 'empty'; Text = '' }
        @{ Case = 'a list'; Text = '[]' }
        @{ Case = 'of a later format'; Text = '{"format":2,"places":[]}' }
        @{ Case = 'without places'; Text = '{"format":1}' }
    ) {
        [System.IO.File]::WriteAllText($file, $Text)
        { Get-Config } | Should -Throw "*$file*damaged*"
        { Update-Config { param($config) $config } } | Should -Throw "*$file*damaged*"
        [System.IO.File]::ReadAllText($file) | Should -BeExactly $Text
    }

    It 'name the wait when the lock is not free' {
        InModuleScope Strongbox { $script:StrongboxBackupConfigLockSeconds = 0.3 }
        $held = [System.IO.FileStream]::new("$file.lock", 'OpenOrCreate', 'ReadWrite', 'None')
        try { { Update-Config { param($config) $config } } | Should -Throw '*backup-config.json.lock*0.3 seconds*' } finally { $held.Dispose() }
        $file | Should -Not -Exist
    }

    It 'can be read by the user only on Linux' {
        if (-not $IsLinux) { Set-ItResult -Skipped -Because 'file modes are there on Linux only' }
        Update-Config { param($config) $config }
        & stat -c '%a' $file | Should -BeExactly '600'
    }

    It 'reports the first error when the undo fails too, and leaves no lock and no file' {
        InModuleScope Strongbox {
            Mock Move-StrongboxManifestFile { throw 'the first error' }
            { Update-StrongboxBackupConfig -Edit { param($config) $config } -Undo { throw 'the second' } 3>$null } | Should -Throw '*the first error*'
            Mock Move-StrongboxManifestFile { [System.IO.File]::Move($From, $To, $Overwrite) }
            Get-StrongboxLocalPath -Item 'backup-config.json.tmp' | Should -Not -Exist
            { Update-StrongboxBackupConfig -Edit { param($config) $config } } | Should -Not -Throw
        }
    }
}

Describe 'Invoke-StrongboxTool' {
    BeforeAll {
        # STUB_MODE picks what the stub does:
        #   report    prints each argument and a line feed, a zero byte, then its stdin
        #   flood     fills stderr before it reads anything, then copies stdin to stdout
        #   leak      prints its stdin inside a message on stderr and exits 3
        #   values    prints STUB_TEXT on stderr and exits 4
        #   variable  prints STUB_TEXT on stdout
        #   folder    prints its current folder
        #   quit      exits 5 without reading stdin
        #   sleep     starts a second process, writes both process ids to STUB_FILE and waits a minute
        $stubs = Join-Path $TestDrive 'stub folder'
        $cmdStubs = Join-Path $TestDrive 'cmd folder'
        New-Item -ItemType Directory -Path $stubs, $cmdStubs | Out-Null
        $tools = 'age', 'age-keygen', 'ssh', 'rclone'
        if ($IsWindows) {
            $source = Join-Path $TestDrive 'stub.cs'
            Set-Content -LiteralPath $source -Value @'
using System;
using System.IO;
using System.Text;
static class Stub {
    static void Write(Stream to, string text) { var b = new UTF8Encoding(false).GetBytes(text); to.Write(b, 0, b.Length); }
    static int Main(string[] args) {
        var input = Console.OpenStandardInput();
        var output = Console.OpenStandardOutput();
        var error = Console.OpenStandardError();
        var text = Environment.GetEnvironmentVariable("STUB_TEXT") ?? "";
        switch (Environment.GetEnvironmentVariable("STUB_MODE")) {
            case "flood":
                Write(error, new string('e', 300000));
                input.CopyTo(output, 4096);
                return 0;
            case "leak":
                Write(error, "rejected <");
                input.CopyTo(error);
                Write(error, "> by the server");
                return 3;
            case "values":
                input.CopyTo(Stream.Null);
                Write(error, text);
                return 4;
            case "variable":
                Write(output, text);
                return 0;
            case "folder":
                Write(output, Environment.CurrentDirectory);
                return 0;
            case "quit":
                return 5;
            case "sleep":
                var self = System.Diagnostics.Process.GetCurrentProcess();
                var start = new System.Diagnostics.ProcessStartInfo(self.MainModule.FileName);
                start.UseShellExecute = false;
                start.EnvironmentVariables["STUB_MODE"] = "nap";
                var child = System.Diagnostics.Process.Start(start);
                File.WriteAllText(Environment.GetEnvironmentVariable("STUB_FILE"), self.Id + " " + child.Id + " end");
                System.Threading.Thread.Sleep(60000);
                return 0;
            case "nap":
                System.Threading.Thread.Sleep(60000);
                return 0;
            default:
                foreach (var arg in args) { Write(output, arg + "\n"); }
                output.WriteByte(0);
                input.CopyTo(output);
                return 0;
        }
    }
}
'@
            $program = Join-Path $cmdStubs 'program.exe'
            $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$program" $source
            if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }
            foreach ($name in $tools) {
                Copy-Item -LiteralPath $program -Destination (Join-Path $stubs "$name.exe")
                Set-Content -LiteralPath (Join-Path $cmdStubs "$name.cmd") -Value "@ECHO off`r`n`"%~dp0program.exe`" %*"
            }
        } else {
            $source = @'
#!/bin/sh
PATH=/usr/bin:/bin
case "$STUB_MODE" in
    flood) head -c 300000 /dev/zero | tr '\0' e >&2; cat ;;
    leak) printf 'rejected <' >&2; cat >&2; printf '> by the server' >&2; exit 3 ;;
    values) cat >/dev/null; printf '%s' "$STUB_TEXT" >&2; exit 4 ;;
    variable) printf '%s' "$STUB_TEXT" ;;
    folder) pwd -P | tr -d '\n' ;;
    quit) exit 5 ;;
    sleep) sleep 60 & printf '%s' "$$ $! end" >"$STUB_FILE"; wait ;;
    *) for argument in "$@"; do printf '%s\n' "$argument"; done; printf '\0'; cat ;;
esac
'@
            foreach ($name in $tools) {
                [System.IO.File]::WriteAllText((Join-Path $stubs $name), $source.Replace("`r", ''))
                & chmod 755 (Join-Path $stubs $name)
            }
        }

        function Invoke-Tool {
            param([string] $Tool, [string[]] $Arguments, [byte[]] $InputBytes, [hashtable] $Environment)
            InModuleScope Strongbox -Parameters @{ Splat = $PSBoundParameters } { param($Splat) Invoke-StrongboxTool @Splat }
        }
        function Get-Bytes { param([string] $Text) , [System.Text.Encoding]::UTF8.GetBytes($Text) }
        function Read-Text { param($Result) [System.Text.Encoding]::UTF8.GetString($Result.Output) }
        function Read-Report {
            param($Result)
            $given, $stdin = (Read-Text $Result) -split "`0", 2
            [pscustomobject]@{ Arguments = @($given -split "`n" | Select-Object -SkipLast 1); Stdin = $stdin }
        }
        function Set-Kind {
            param([string] $Kind)
            if ($Kind -eq '.cmd' -and -not $IsWindows) { Set-ItResult -Skipped -Because 'a .cmd is there on Windows only' }
            $env:PATH = $Kind -eq '.cmd' ? $cmdStubs : $stubs
        }
    }
    BeforeEach {
        $env:PATH = $stubs
        $env:STUB_MODE = 'report'
        $made = New-MadeUpText
    }
    AfterEach {
        $env:PATH = $savedPath
        $env:STUB_MODE = $null
        $env:STUB_TEXT = $null
        $env:STUB_FILE = $null
    }

    Context 'through a <Kind>' -ForEach @{ Kind = 'program' }, @{ Kind = '.cmd' } {
        BeforeEach { Set-Kind $Kind }

        It 'shows the value on stdin only' {
            $report = Read-Report (Invoke-Tool rclone @('copy', 'a', 'b') (Get-Bytes $made))
            $report.Arguments | Should -Be @('copy', 'a', 'b')
            $report.Stdin | Should -BeExactly $made
        }

        It 'passes arguments with spaces, backslashes and brackets unchanged' {
            $arguments = 'a b', '', 'C:\some folder\', 'back\\slash\', '(x) [y] {z}', "it's", '*', 'a,b;c=d', "caf$([char]0xE9)"
            (Read-Report (Invoke-Tool rclone $arguments)).Arguments | Should -Be $arguments
        }

        It 'round-trips every byte' {
            $bytes = [byte[]](0..255)
            $output = (Invoke-Tool rclone @() $bytes).Output
            , $output | Should -BeOfType [byte[]]
            [Convert]::ToHexString($output) | Should -Be ('00' + [Convert]::ToHexString($bytes))
        }

        It 'round-trips large input while both output streams fill' {
            $env:STUB_MODE = 'flood'
            $bytes = [byte[]]::new(5MB)
            [Random]::new(1).NextBytes($bytes)
            $result = Invoke-Tool rclone @() $bytes
            $result.ErrorText.Length | Should -Be 300000
            [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($result.Output)) |
                Should -Be ([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)))
        }

        It 'returns the exit code with the value masked from the error text' {
            $env:STUB_MODE = 'leak'
            $result = Invoke-Tool rclone @('x') (Get-Bytes "$made-`$value.*")
            $result.ExitCode | Should -Be 3
            $result.ErrorText | Should -BeExactly 'rejected <[masked]> by the server'
        }

        It 'returns the exit code of a program that never reads its input' {
            $env:STUB_MODE = 'quit'
            (Invoke-Tool rclone @() ([byte[]]::new(5MB))).ExitCode | Should -Be 5
        }

        It 'connects over ssh without prompts and with a time limit' {
            (Read-Report (Invoke-Tool ssh @('example-host', 'true'))).Arguments |
                Should -Be @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', 'example-host', 'true')
        }

        It 'refuses an argument that contains the input, without repeating it' {
            $failure = { Invoke-Tool rclone @('set', "KEY=$made") (Get-Bytes "$made`n") } | Should -Throw 'Argument 2 for rclone contains*' -PassThru
            "$failure $($failure.Exception)" | Should -Not -Match $made
        }

        It 'leaves no process behind when the call is stopped midway' {
            $env:STUB_MODE = 'sleep'
            $env:STUB_FILE = Join-Path $TestDrive "ids-$([guid]::NewGuid()).txt"
            $processes = @()
            $shell = [powershell]::Create()
            try {
                $null = $shell.AddScript({
                    param($Module)
                    Import-Module $Module -DisableNameChecking
                    & (Get-Module Strongbox) { Invoke-StrongboxTool rclone @() }
                }).AddArgument($moduleFile)
                $null = $shell.BeginInvoke()
                $waited = [System.Diagnostics.Stopwatch]::StartNew()
                do {
                    Start-Sleep -Milliseconds 100
                    $ids = "$(Get-Content -LiteralPath $env:STUB_FILE -ErrorAction Ignore)"
                } until ($ids.EndsWith('end') -or $waited.Elapsed.TotalSeconds -gt 30)
                $ids | Should -Match '^\d+ \d+ end$'
                $processes = @($ids.Split(' ')[0, 1] | ForEach-Object { Get-Process -Id $_ })
                # An open handle keeps each id from being given to another process.
                $null = $processes.Handle

                $shell.Stop()
                foreach ($process in $processes) { $process.WaitForExit(5000) | Should -BeTrue }
            } finally {
                foreach ($process in $processes) { if (-not $process.HasExited) { $process.Kill() } }
                $shell.Dispose()
            }
        }
    }

    It 'passes shell characters to a program unchanged' {
        $arguments = 'a&b', '%PATH%', 'a^b', 'say "hi"', '\"', 'a|b>c<d', '!x!', '$HOME `x`', '~', "two`nlines"
        Read-Text (Invoke-Tool age $arguments) | Should -BeExactly (($arguments -join "`n") + "`n`0")
    }

    It 'passes arguments unchanged to a program that comes with Git' {
        $gitFolder = $IsWindows ? (Join-Path $env:ProgramFiles 'Git\usr\bin') : $null
        if (-not $gitFolder -or -not (Test-Path -LiteralPath (Join-Path $gitFolder 'printf.exe'))) {
            Set-ItResult -Skipped -Because 'Git for Windows is not installed here'
        }
        $folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'git')
        Copy-Item (Join-Path $gitFolder 'printf.exe') (Join-Path $folder 'age.exe')
        Copy-Item (Join-Path $gitFolder 'msys-*.dll') $folder
        $env:PATH = $folder.FullName
        $arguments = '*', "'q'", 'a "b" c', 'a\b', 'back\\slash\', '@file', '{a,b}', '$HOME `x`', '~', '\"', "two`nlines"
        Read-Text (Invoke-Tool age (@('%s\n') + $arguments)) | Should -BeExactly (($arguments -join "`n") + "`n")
    }

    It 'refuses <Text> in an argument to a .cmd and starts nothing' -ForEach @(
        'a&b', '%PATH%', 'a^b', 'a"b', 'a|b', 'a>b', 'a<b', 'a!b', "a`nb" | ForEach-Object { @{ Text = $_ } }
    ) {
        Set-Kind '.cmd'
        { Invoke-Tool rclone @('ok', $Text) } | Should -Throw '*rclone contains a character*rclone.cmd*'
    }

    It 'refuses a zero byte in an argument' {
        { Invoke-Tool age @("a`0b") } | Should -Throw 'Argument 1 for age contains a zero byte*'
    }

    It 'refuses input that is no byte array, without repeating it' {
        foreach ($value in $made, '123', @($made, '123')) {
            $failure = {
                InModuleScope Strongbox -Parameters @{ Value = $value } { param($Value) Invoke-StrongboxTool age @() -InputBytes $Value }
            } | Should -Throw 'InputBytes must be a byte array*' -PassThru
            "$failure $($failure.Exception)" | Should -Not -Match $made
        }
    }

    It 'masks each line and each value of a file sent as input' {
        $env:STUB_MODE = 'values'
        $env:STUB_TEXT = "line 2: $made-1, FIRST='$made-1'; $made-2; plain"
        $result = Invoke-Tool ssh @('example-host') (Get-Bytes "FIRST='$made-1'`nSECOND=$made-2`n")
        $result.ExitCode | Should -Be 4
        $result.ErrorText | Should -BeExactly 'line 2: [masked], [masked]; [masked]; plain'
    }

    It 'gives a program the variables asked for, and masks them' {
        $env:STUB_TEXT = 'of this process'
        Read-Text (Invoke-Tool rclone @() -Environment @{ STUB_MODE = 'variable'; STUB_TEXT = $made }) | Should -BeExactly $made
        Read-Text (Invoke-Tool rclone @() -Environment @{ STUB_MODE = 'variable'; STUB_TEXT = $null }) | Should -BeExactly ''
        Read-Text (Invoke-Tool rclone @() -Environment @{ STUB_MODE = 'variable' }) | Should -BeExactly 'of this process'
        (Invoke-Tool rclone @() -Environment @{ STUB_MODE = 'values'; STUB_TEXT = $made }).ErrorText | Should -BeExactly '[masked]'
        $env:STUB_TEXT | Should -BeExactly 'of this process'
    }

    It 'runs in the current PowerShell folder' {
        $folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'work')
        $env:STUB_MODE = 'folder'
        Push-Location $folder
        try { $result = Invoke-Tool age @() } finally { Pop-Location }
        Read-Text $result | Should -Be $folder.FullName
    }

    It 'does not start a program from the current folder' {
        $env:PATH = '.', '' -join [System.IO.Path]::PathSeparator
        Push-Location $stubs
        try { { Invoke-Tool age @() } | Should -Throw 'age was not found*' } finally { Pop-Location }
    }

    It 'finds a program through a link and passes over a file that cannot be run on Linux' {
        if (-not $IsLinux) { Set-ItResult -Skipped -Because 'only Linux marks a file as a program' }
        $plain = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'plain')
        $linked = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'linked')
        Set-Content -LiteralPath (Join-Path $plain 'age') -Value 'x'
        [System.IO.File]::SetUnixFileMode((Join-Path $plain 'age'), [System.IO.UnixFileMode]'UserRead, UserWrite')
        New-Item -ItemType SymbolicLink -Path (Join-Path $linked 'age') -Target (Join-Path $stubs 'age') | Out-Null
        $env:PATH = "${plain}:$linked"
        (Read-Report (Invoke-Tool age @('x'))).Arguments | Should -Be 'x'
        $env:PATH = $plain.FullName
        { Invoke-Tool age @() } | Should -Throw 'age was not found*'
    }

    It 'names a missing <Tool> and how to install it' -ForEach @(
        @{ Tool = 'ssh'; Windows = 'OpenSSH'; Linux = 'openssh-client' }
        @{ Tool = 'rclone'; Windows = 'winget install Rclone.Rclone'; Linux = 'package rclone' }
        @{ Tool = 'age'; Windows = 'winget install FiloSottile.age'; Linux = 'package age' }
        @{ Tool = 'age-keygen'; Windows = 'winget install FiloSottile.age'; Linux = 'package age' }
    ) {
        $env:PATH = Join-Path $TestDrive 'nowhere'
        { Invoke-Tool $Tool @() } | Should -Throw "$Tool was not found*$($IsWindows ? $Windows : $Linux)*"
    }

    It 'starts no program outside its list' {
        { Invoke-Tool cmd @('/c', 'exit') } | Should -Throw '*age,age-keygen,ssh,rclone*'
    }
}

Describe 'New-StrongboxError' {
    It 'carries an id, a category and a name' {
        $failure = InModuleScope Strongbox { New-StrongboxError -Id 'MadeUp' -Message 'It went wrong.' -Category InvalidData -Name 'a' }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'MadeUp'
        $failure.Exception.Message | Should -BeExactly 'It went wrong.'
        $failure.CategoryInfo.Category | Should -Be 'InvalidData'
        $failure.TargetObject | Should -BeExactly 'a'
    }
}
