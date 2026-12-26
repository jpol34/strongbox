function Resolve-StrongboxFullPath {
    # From the current folder of PowerShell, which .NET does not follow. Wildcard characters stand for themselves.
    param([Parameter(Mandatory)][string] $Path)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if (-not [IO.Path]::IsPathFullyQualified($full)) {
        throw (New-StrongboxError -Id 'StrongboxBackupRefused' -Category InvalidArgument -Message "'$Path' is not the path of a file or folder.")
    }
    [IO.Path]::GetFullPath($full)
}

function Read-StrongboxRecoveryKey {
    # A secure string, because PowerShell writes other prompts' answers to a running transcript.
    $ErrorActionPreference = 'Stop'
    if (-not (Test-StrongboxInteractive)) {
        throw (New-StrongboxError -Id 'StrongboxKeyRefused' -Category PermissionDenied -Message 'The recovery key can only be entered by a person at a terminal, and nobody is at one.')
    }
    $typed = Read-Host -Prompt 'Recovery key' -AsSecureString
    [Net.NetworkCredential]::new('', $typed).Password.Trim()
}

function Assert-StrongboxPrivateKey {
    # What age says about a malformed key can hold parts of it, so the shape is checked first.
    param([AllowEmptyString()][string] $Key)
    if ($Key -cnotmatch '\AAGE-SECRET-KEY-(PQ-)?1[0-9A-Z]+\z') {
        throw (New-StrongboxError -Id 'StrongboxKeyRefused' -Category InvalidArgument -Message 'That is not an age private key. One starts with AGE-SECRET-KEY- and has no blanks in it.')
    }
}

function Get-StrongboxRecipient {
    # Returns the public key that belongs to a private one.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Key)
    $ErrorActionPreference = 'Stop'
    Assert-StrongboxPrivateKey -Key $Key
    $result = Invoke-StrongboxTool -Tool age-keygen -Arguments '-y' -InputBytes $script:StrongboxUtf8.GetBytes("$Key`n")
    $public = $script:StrongboxValueUtf8.GetString($result.Output).Trim()
    if ($result.ExitCode -ne 0 -or -not $public) {
        throw (New-StrongboxError -Id 'StrongboxKeyRefused' -Category InvalidArgument -Message 'age does not accept that private key. A character may be wrong or left out.')
    }
    $public
}

function Get-StrongboxSentLabel {
    # A damaged one comes with its file, because only moving that away helps when no backup has it.
    param([Parameter(Mandatory)][object] $Sent)
    $label = "what target '$($Sent.Target)' of '$($Sent.Project)' holds"
    if ($Sent.Damaged) { "$label (damaged, in '$($Sent.Path)')" }
    elseif ($Sent.Blocked) { "$label (cannot be opened)" }
    else { $label }
}

$script:StrongboxSentAdvice = 'If no backup has what a target holds, move its file out of the folder, and exports work again. The record of which secrets that target was sent is then lost: it may hold any of them, and no list or notice names it until it is sent to again.'

function Get-StrongboxBackupPayload {
    <#
    .SYNOPSIS
        Returns the whole store and the sent records as the JSON bytes of a backup, values in plain text.
    .DESCRIPTION
        For age's stdin only. Throws when any record cannot be read, and names each one.
        With -NoLock no writer waits, and the caller must check afterwards that the store did not change meanwhile.
    #>
    param([switch] $NoLock)
    $ErrorActionPreference = 'Stop'
    $storeHome = Get-StrongboxHome
    # Writers wait while the files are read, so that a backup holds one state of the store.
    $lock = $NoLock ? $null : (Enter-StrongboxLock -StoreHome $storeHome)
    try {
        # Taken before the files are read, so that whatever the backup lacks is later than the time it gives.
        $made = [datetime]::UtcNow
        $records = @(Get-StrongboxRecord -StoreHome $storeHome)
        $sent = @(Get-StrongboxSentRecord -StoreHome $storeHome)
    } finally { if ($lock) { Exit-StrongboxLock -Lock $lock } }

    $unusable = @(
        foreach ($record in $records) {
            if ($record.Damaged) { "secret '$($record.Name)' (damaged)" }
            if ($record.Blocked) { "secret '$($record.Name)' (cannot be opened)" }
        }
        foreach ($item in $sent) { if ($item.Damaged -or $item.Blocked) { Get-StrongboxSentLabel -Sent $item } }
    )
    if ($unusable) {
        $advice = @(
            if ($records.Damaged -contains $true) { 'Restore a damaged secret from an earlier backup, or remove it.' }
            if ($sent.Damaged -contains $true) { "Restore what a target holds from an earlier backup. $script:StrongboxSentAdvice" }
            if (@($records.Blocked) + @($sent.Blocked) -contains $true) { 'One that cannot be opened may be in use by another program.' }
        )
        throw (New-StrongboxError -Id 'StrongboxBackupRefused' -Category InvalidData -Message "No backup was written, because it would lack these records: $($unusable -join ', '). $($advice -join ' ')")
    }

    $values = @($records | Read-StrongboxValue -Use backup)
    if ($values.Count -ne $records.Count) {
        throw (New-StrongboxError -Id 'StrongboxBackupRefused' -Message "No backup was written: the store holds $($records.Count) secrets, and $($values.Count) values were read.")
    }
    $time = { param($Value) $Value.ToString('o', [cultureinfo]::InvariantCulture) }
    $json = [ordered]@{
        format  = 3
        made    = & $time $made
        records = @(for ($i = 0; $i -lt $records.Count; $i++) {
                $record = $records[$i]
                [ordered]@{
                    name    = $record.Name
                    project = $record.Project
                    purpose = $record.Purpose
                    owner   = $record.Owner
                    created = & $time $record.Created
                    changed = & $time $record.Changed
                    valueId = $record.ValueId
                    value   = $values[$i]
                }
            })
        sent    = @($sent | ForEach-Object { ConvertTo-StrongboxSentItem -Project $_.Project -Target $_.Target -Entries $_.Entries -Unknown $_.Unknown })
    } | ConvertTo-Json -Depth 8 -Compress
    , $script:StrongboxUtf8.GetBytes($json)
}

function Write-StrongboxNewFile {
    # The whole file appears at Path, or none. Fails when there is one already.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][byte[]] $Bytes)
    $whole = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        Write-StrongboxFile -Path $whole -Bytes $Bytes
        Invoke-StrongboxFileAction { [IO.File]::Move($whole, $Path) }
    } finally { try { [IO.File]::Delete($whole) } catch { } }
}

function Write-StrongboxBackup {
    # Writes a backup that each of the recipients' private keys opens. The whole file appears at Path, or none.
    # -Payload is what Get-StrongboxBackupPayload returned. Without it the store is read here.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string[]] $Recipients, [switch] $MakeFolder, [byte[]] $Payload)
    $ErrorActionPreference = 'Stop'
    foreach ($recipient in $Recipients) {
        if ($recipient -cnotmatch '\Aage1[0-9a-z]+\z') {
            throw (New-StrongboxError -Id 'StrongboxKeyRefused' -Category InvalidArgument -Message 'No backup was written: one of the keys to encrypt to is not an age public key. One starts with age1.')
        }
    }
    $exists = New-StrongboxError -Id 'StrongboxBackupRefused' -Category ResourceExists -Message "No backup was written: '$Path' exists already, and a backup never replaces a file."
    if ([IO.Path]::Exists($Path)) { throw $exists }
    $arguments = @('-e') + @($Recipients | ForEach-Object { '-r', $_ })
    $result = Invoke-StrongboxTool -Tool age -Arguments $arguments -InputBytes ($Payload ? $Payload : (Get-StrongboxBackupPayload))
    if ($result.ExitCode -ne 0 -or -not $result.Output.Length) {
        throw (New-StrongboxError -Id 'StrongboxBackupFailed' -Message "No backup was written: age ended with exit code $($result.ExitCode) and $($result.Output.Length) bytes. $($result.ErrorText)".Trim())
    }
    try {
        if ($MakeFolder) { $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path)) }
        # Fails when a file has appeared at Path since the check above.
        Write-StrongboxNewFile -Path $Path -Bytes $result.Output
    } catch {
        if ([IO.Path]::Exists($Path)) { throw $exists }
        throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Message "No backup was written: '$Path' could not be written ($($_.Exception.GetBaseException().GetType().Name)).")
    }
}

function ConvertFrom-StrongboxBackupPayload {
    # Throws when the bytes are not a whole backup, so that nothing is restored from half of one.
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)
    # Stands for any home: names are checked against the path they lead to.
    $anyHome = [IO.Path]::GetPathRoot([Environment]::SystemDirectory)
    $document = [Text.Json.JsonDocument]::Parse($script:StrongboxValueUtf8.GetString($Bytes), [Text.Json.JsonDocumentOptions]::new())
    try {
        $root = $document.RootElement
        if ($root.GetProperty('format').GetInt32() -ne 3) { throw 'format' }
        $parse = { param($Text) [datetime]::ParseExact($Text, 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind').ToUniversalTime() }
        $made = & $parse $root.GetProperty('made').GetString()

        $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $records = @(foreach ($item in $root.GetProperty('records').EnumerateArray()) {
                $record = [pscustomobject]@{
                    Name    = $item.GetProperty('name').GetString()
                    Project = $item.GetProperty('project').GetString()
                    Purpose = $item.GetProperty('purpose').GetString()
                    Owner   = $item.GetProperty('owner').GetString()
                    Created = & $parse $item.GetProperty('created').GetString()
                    Changed = & $parse $item.GetProperty('changed').GetString()
                    ValueId = $item.GetProperty('valueId').GetString()
                    Value   = $item.GetProperty('value').GetString()
                }
                if (-not $record.Name -or -not $record.ValueId -or -not $record.Value) { throw 'record' }
                if ((Split-StrongboxStoredName -Name $record.Name).Project -cne $record.Project) { throw 'project' }
                if (-not $paths.Add((Get-StrongboxRecordPath -Name $record.Name -StoreHome $anyHome))) { throw 'twice' }
                $record
            })
        $sent = @(foreach ($item in $root.GetProperty('sent').EnumerateArray()) {
                $path = Get-StrongboxSentPath -Project $item.GetProperty('project').GetString() -Target $item.GetProperty('target').GetString() -StoreHome $anyHome
                if (-not $paths.Add($path)) { throw 'twice' }
                ConvertFrom-StrongboxSentBytes -Bytes $script:StrongboxUtf8.GetBytes($item.GetRawText()) -Path $path
            })
    } finally { $document.Dispose() }
    [pscustomobject]@{ Made = $made; Records = $records; Sent = $sent }
}

function Read-StrongboxBackup {
    <#
    .SYNOPSIS
        Opens a backup with a private key and returns Made, Records (values in plain text) and Sent.
    .DESCRIPTION
        Throws for a key that does not open it and for a file that is damaged or not a whole backup.
    #>
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][AllowEmptyString()][string] $Key)
    $ErrorActionPreference = 'Stop'
    Assert-StrongboxPrivateKey -Key $Key
    $result = Invoke-StrongboxTool -Tool age -Arguments '-d', '-i', '-', $Path -InputBytes $script:StrongboxUtf8.GetBytes("$Key`n")
    if ($result.ExitCode -ne 0) {
        $why = $result.ErrorText -match 'no identity matched' ? 'this key does not open it.' : "the file may be damaged, or the key mistyped. $($result.ErrorText)".Trim()
        throw (New-StrongboxError -Id 'StrongboxBackupUnusable' -Category InvalidData -Message "The backup '$Path' cannot be used: $why")
    }
    $backup = try { ConvertFrom-StrongboxBackupPayload -Bytes $result.Output } catch { $null }
    if (-not $backup) {
        throw (New-StrongboxError -Id 'StrongboxBackupUnusable' -Category InvalidData -Message "The backup '$Path' cannot be used: the key opens it, but what it holds is not a whole Strongbox backup.")
    }
    $backup
}

function Get-StrongboxLockedName {
    # Returns the names of the records whose value cannot be opened. Any other refusal, such as a log that cannot be written, throws.
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Records)
    $left = $Records
    while ($left.Count) {
        $script:StrongboxChecked = 0
        try {
            # One pipeline is one run in the log. It ends at the first record that is refused, and the next starts after that one.
            $left | ForEach-Object { $script:StrongboxChecked++; $_ } | Read-StrongboxValue -Use check | Out-Null
            return
        } catch {
            if ($_.FullyQualifiedErrorId -notmatch '^StrongboxValueLocked|^StrongboxRecordDamaged') { throw }
        }
        $left[$script:StrongboxChecked - 1].Name
        $left = @($left | Select-Object -Skip $script:StrongboxChecked)
    }
}

function Move-StrongboxStore {
    # Fails when the destination exists.
    param([Parameter(Mandatory)][string] $Source, [Parameter(Mandatory)][string] $Destination)
    [IO.Directory]::Move($Source, $Destination)
}

function Restore-StrongboxBackup {
    <#
    .SYNOPSIS
        Writes what Read-StrongboxBackup returned into a home, and says on the information stream what it did.
    .DESCRIPTION
        Holds the store's lock from its first look at the store until its last write, so other writers wait and what it
        decided on stays true. Without a store folder it fills one under '.strongbox-restoring' and moves it into place last.
        Records that are damaged, or that Windows cannot open, are replaced. Healthy ones are replaced only with -Force.
        Sent records are merged, with -Force or without, so that no target that may hold a value drops out of the list.
    #>
    param([Parameter(Mandatory)][object] $Backup, [Parameter(Mandatory)][string] $StoreHome, [switch] $Force)
    $ErrorActionPreference = 'Stop'
    # The form in which sent records give their paths.
    $StoreHome = [IO.Path]::GetFullPath($StoreHome)
    $store = [IO.Path]::Combine($StoreHome, 'store')
    $staging = [IO.Path]::Combine($StoreHome, '.strongbox-restoring')
    $done = 0
    $write = $null
    $lock = Enter-StrongboxLock -StoreHome $StoreHome
    try {
        $isNew = -not [IO.Directory]::Exists($store)
        $there = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        if (-not $isNew) { foreach ($record in Get-StrongboxRecord -StoreHome $StoreHome) { $there[$record.Name.ToLowerInvariant()] = $record } }
        $sentThere = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in Get-StrongboxSentRecord -StoreHome $StoreHome) {
            $sentThere[($item.Path ?? (Get-StrongboxSentPath -Project $item.Project -Target $item.Target -StoreHome $StoreHome))] = $item
        }

        $blocked = @(
            foreach ($record in $there.Values) { if ($record.Blocked) { "secret '$($record.Name)'" } }
            foreach ($item in $sentThere.Values) { if ($item.Blocked) { Get-StrongboxSentLabel -Sent $item } }
        )
        if ($blocked) {
            throw (New-StrongboxError -Id 'StrongboxRecordBlocked' -Category ResourceBusy -Message "Nothing was restored: these records cannot be opened, perhaps because another program is using them: $($blocked -join ', '). Try again once that program has closed them.")
        }

        $inBackup = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($record in $Backup.Records) { $null = $inBackup.Add($record.Name.ToLowerInvariant()) }
        $locked = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        if (-not $Force) {
            $readable = @($there.GetEnumerator() | Where-Object { $inBackup.Contains($_.Key) -and -not $_.Value.Damaged } | ForEach-Object Value)
            foreach ($name in Get-StrongboxLockedName -Records $readable) { $null = $locked.Add($name.ToLowerInvariant()) }
        }
        $write = @(foreach ($record in $Backup.Records) {
                $key = $record.Name.ToLowerInvariant()
                if ($Force -or -not $there.ContainsKey($key) -or $there[$key].Damaged -or $locked.Contains($key)) { $record }
            })
        $stillDamaged = @(foreach ($key in $there.Keys) { if ($there[$key].Damaged -and -not $inBackup.Contains($key)) { "'$key'" } })
        $sentInBackup = @($Backup.Sent | ForEach-Object { Get-StrongboxSentPath -Project $_.Project -Target $_.Target -StoreHome $StoreHome })
        $sentStillDamaged = @(foreach ($path in $sentThere.Keys) {
                if ($sentThere[$path].Damaged -and $path -notin $sentInBackup) { Get-StrongboxSentLabel -Sent $sentThere[$path] }
            })

        # Left by an import that was killed. The lock shows that none is running.
        if ([IO.Directory]::Exists($staging)) { [IO.Directory]::Delete($staging, $true) }
        $into = $StoreHome
        if ($isNew) {
            $into = $staging
            Initialize-StrongboxStore -StoreHome $staging
        }
        foreach ($record in $write) {
            $old = $there[$record.Name.ToLowerInvariant()]
            # Said first, because after the write nothing shows that there was a newer value.
            if ($old.Changed -and $old.Changed -gt $record.Changed) {
                Write-Host "'$($record.Name)' was changed after this backup was made, and goes back to the earlier value and notes."
            }
            # Empty text clears a note, so none of the replaced record's notes stays.
            Save-StrongboxRecord -Name $record.Name -Value $record.Value -Purpose "$($record.Purpose)" -Owner "$($record.Owner)" `
                -Created $record.Created -Changed $record.Changed -ValueId $record.ValueId -StoreHome $into -Force -NoBackup
            $done++
        }
        foreach ($item in $Backup.Sent) {
            $current = $sentThere[(Get-StrongboxSentPath -Project $item.Project -Target $item.Target -StoreHome $StoreHome)]
            $knownUntil = $item.Unknown -and $item.Unknown.Since -lt $Backup.Made ? $item.Unknown.Since : $Backup.Made
            Restore-StrongboxSent -Sent $item -Current $current -KnownUntil $knownUntil -StoreHome $StoreHome -Made $Backup.Made
            if ($current.Damaged) {
                Write-Host "The record of what target '$($item.Target)' of '$($item.Project)' holds was damaged. What this backup has of it is back as 'may hold'. Secrets sent to it after $($knownUntil.ToString('u')) are not known, and unknown sends that were learned from other backups may be older, so it is listed as one that may hold any secret."
            }
        }
        if ($isNew) { Move-StrongboxStore -Source ([IO.Path]::Combine($staging, 'store')) -Destination $store }
    } catch {
        # Before the first write nothing needs adding.
        if ($null -eq $write) { throw }
        $fault = $_.Exception.GetBaseException()
        $state = if ($isNew) { 'No secret was restored, and there is still no store.' }
        else { "The restore stopped after $done of $($write.Count) secrets. Run it again to restore the rest." }
        throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Message "$state $($fault.Message)")
    } finally {
        # Best effort: a later import clears it too.
        if ($isNew) { try { [IO.Directory]::Delete($staging, $true) } catch { } }
        Exit-StrongboxLock -Lock $lock
    }

    Write-Host "Restored $done $($done -eq 1 ? 'secret' : 'secrets')."
    $kept = $Backup.Records.Count - $done
    if ($kept) { Write-Host "Kept $kept that the store already holds and that can be read. -Force replaces them too." }
    if ($stillDamaged) { Write-Host "Still damaged, because this backup does not hold them: $($stillDamaged -join ', '). Remove them, or restore a backup that does." }
    if ($sentStillDamaged) { Write-Host "Still damaged, because this backup does not hold it: $($sentStillDamaged -join ', '). $script:StrongboxSentAdvice" }
}

function Read-StrongboxNoteFile {
    # Returns the named texts of a small JSON file of the home, null for each it lacks. Returns nothing when there is no
    # such file, and throws when it is damaged or cannot be opened.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string[]] $Fields, [switch] $Once)
    $bytes = $null
    try { $bytes = Read-StrongboxFile -Path $Path -Once:$Once } catch [IO.DirectoryNotFoundException] { }
    if ($null -eq $bytes) { return }
    $texts = @{}
    try {
        $document = [Text.Json.JsonDocument]::Parse($script:StrongboxUtf8.GetString($bytes), [Text.Json.JsonDocumentOptions]::new())
        try {
            foreach ($field in $Fields) {
                $element = [Text.Json.JsonElement]::new()
                $texts[$field] = $document.RootElement.TryGetProperty($field, [ref] $element) -and $element.ValueKind -eq 'String' ? $element.GetString() : $null
            }
        } finally { $document.Dispose() }
    } catch {
        throw (New-StrongboxError -Id 'StrongboxFileDamaged' -Category InvalidData -Message "The file '$Path' is damaged.")
    }
    $texts
}

function Get-StrongboxNow { [datetime]::UtcNow.ToString('o', [cultureinfo]::InvariantCulture) }

# backup-due and backup-state.json are read and written under the lock 'due', which is held for moments only. A backup
# run holds the lock 'backup' from its start to its end.

function Read-StrongboxBackupDue {
    param([Parameter(Mandatory)][string] $StoreHome, [switch] $Once)
    $due = Read-StrongboxNoteFile -Path ([IO.Path]::Combine($StoreHome, 'backup-due')) -Fields 'since', 'id', 'starting' -Once:$Once
    if ($due -and -not $due.id) { throw (New-StrongboxError -Id 'StrongboxFileDamaged' -Category InvalidData -Message "The file 'backup-due' is damaged.") }
    $due
}

function Write-StrongboxBackupDue {
    # Starting is the process that is about to run a backup, as '<process id> <time>'.
    param([Parameter(Mandatory)][string] $StoreHome, [string] $Since, [Parameter(Mandatory)][string] $Id, [string] $Starting, [switch] $Once)
    $due = [ordered]@{ since = $Since ? $Since : (Get-StrongboxNow); id = $Id }
    if ($Starting) { $due.starting = $Starting }
    Write-StrongboxFile -Path ([IO.Path]::Combine($StoreHome, 'backup-due')) -Bytes $script:StrongboxUtf8.GetBytes(($due | ConvertTo-Json)) -Once:$Once
}

function Test-StrongboxBackupStarting {
    # True while the process named by a due file's 'starting' may still be on its way to the lock 'backup'.
    param([string] $Starting)
    if ($Starting -notmatch '\A(\d+) (\S+)\z') { return $false }
    try {
        $at = [datetime]::ParseExact($Matches[2], 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind').ToUniversalTime()
        $age = ([datetime]::UtcNow - $at).TotalSeconds
        # A process that has not come so far in a minute hangs, and a later start time means that Windows gave the id to another.
        $age -ge 0 -and $age -lt 60 -and [Diagnostics.Process]::GetProcessById([int]$Matches[1]).StartTime.ToUniversalTime() -le $at
    } catch { $false }
}

function Test-StrongboxBackupRunning {
    # Only under the lock 'due': two callers at once would take each other for a run.
    param([Parameter(Mandatory)][string] $StoreHome)
    $lock = Enter-StrongboxLock -StoreHome $StoreHome -Suffix backup -Milliseconds 0
    if (-not $lock) { return $true }
    Exit-StrongboxLock -Lock $lock
    $false
}

function Start-StrongboxBackupRun {
    # Starts a hidden process that runs one backup, and returns its id.
    param([Parameter(Mandatory)][string] $StoreHome)
    $quote = { "'$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($args[0]))'" }
    $module = [IO.Path]::Combine($ExecutionContext.SessionState.Module.ModuleBase, 'Strongbox.psd1')
    $start = [Diagnostics.ProcessStartInfo]::new([IO.Path]::Combine($PSHOME, 'pwsh.exe'))
    foreach ($argument in '-NoProfile', '-NonInteractive', '-Command',
        "`$env:STRONGBOX_HOME = $(& $quote $StoreHome); Import-Module $(& $quote $module); Invoke-StrongboxBackup") { $start.ArgumentList.Add($argument) }
    # Started by the shell, it inherits none of this process's pipes. Otherwise a program that reads this process's
    # output to its end would wait for the backup too.
    $start.UseShellExecute = $true
    $start.WindowStyle = 'Hidden'
    $start.WorkingDirectory = $StoreHome
    $process = [Diagnostics.Process]::Start($start)
    try { $process.Id } finally { $process.Dispose() }
}

function Request-StrongboxBackup {
    <#
    .SYNOPSIS
        Marks a backup as owed, and starts a hidden run unless one is at work or on its way.
    .DESCRIPTION
        For the end of a write to the store. Returns at once and never throws. Does nothing in a home without backup keys.
        A run at work needs no second one: after it has ended its work it looks for a newer mark.
    #>
    param([string] $StoreHome = (Get-StrongboxHome))
    $ErrorActionPreference = 'Stop'
    try {
        if (-not [IO.File]::Exists([IO.Path]::Combine($StoreHome, 'backup-keys.json'))) { return }
        $mark = "$PID $(Get-StrongboxNow)"
        $begin = $true
        $lock = $null
        try {
            $lock = Enter-StrongboxLock -StoreHome $StoreHome -Suffix due -Milliseconds 500
            $due = $null
            try { $due = Read-StrongboxBackupDue -StoreHome $StoreHome -Once } catch { }
            # Without the lock nothing else is certain. A run too many only waits for its turn and finds nothing to do.
            $begin = -not $lock -or -not ((Test-StrongboxBackupRunning -StoreHome $StoreHome) -or (Test-StrongboxBackupStarting -Starting $due.starting))
            Write-StrongboxBackupDue -StoreHome $StoreHome -Since $due.since -Id ([guid]::NewGuid()) -Starting ($begin ? $mark : $due.starting) -Once
        } catch {
            # Without the mark a run at work would not learn of this write.
            $begin = $true
        } finally { if ($lock) { Exit-StrongboxLock -Lock $lock } }
        if (-not $begin) { return }

        $starting = $null
        try {
            $starting = "$(Start-StrongboxBackupRun -StoreHome $StoreHome) $(Get-StrongboxNow)"
        } catch {
            Set-StrongboxBackupState -StoreHome $StoreHome -Milliseconds 500 -Change @{ lastError = "The backup could not be started: $($_.Exception.GetBaseException().Message)" }
        }
        $lock = Enter-StrongboxLock -StoreHome $StoreHome -Suffix due -Milliseconds 500
        if ($lock) {
            try {
                $due = Read-StrongboxBackupDue -StoreHome $StoreHome -Once
                # The run takes the mark away once it is at work.
                if ($due.starting -ceq $mark) { Write-StrongboxBackupDue -StoreHome $StoreHome -Since $due.since -Id $due.id -Starting $starting -Once }
            } finally { Exit-StrongboxLock -Lock $lock }
        }
    } catch { }
}

function Enter-StrongboxBackupRound {
    # Returns the id of what is owed as this round starts, or nothing. Only for the holder of the lock 'backup'.
    param([Parameter(Mandatory)][string] $StoreHome)
    $lock = Enter-StrongboxLock -StoreHome $StoreHome -Suffix due
    try {
        try {
            $due = Read-StrongboxBackupDue -StoreHome $StoreHome
        } catch {
            if ($_.FullyQualifiedErrorId -notlike 'StrongboxFileDamaged*') { throw }
            $due = @{ id = "$([guid]::NewGuid())"; starting = 'unknown' }
        }
        if ($due.starting) { Write-StrongboxBackupDue -StoreHome $StoreHome -Since $due.since -Id $due.id }
        $due.id
    } finally { Exit-StrongboxLock -Lock $lock }
}

function Complete-StrongboxBackupDue {
    # True when nothing is owed any more: only the mark this round started with is removed.
    param([Parameter(Mandatory)][string] $StoreHome, [AllowNull()][string] $Id)
    $lock = Enter-StrongboxLock -StoreHome $StoreHome -Suffix due
    try {
        $due = Read-StrongboxBackupDue -StoreHome $StoreHome
        if (-not $due) { return $true }
        if ($due.id -cne $Id) { return $false }
        Invoke-StrongboxFileAction { [IO.File]::Delete([IO.Path]::Combine($StoreHome, 'backup-due')) }
        $true
    } finally { Exit-StrongboxLock -Lock $lock }
}

$script:StrongboxStateFields = 'lastGoodFile', 'lastGoodAt', 'piFile', 'piAt', 'piPlace', 'lastDailyAt', 'lastDailyError', 'lastError'

function Read-StrongboxBackupState {
    # A damaged file counts as an empty one, so that a run starts from nothing and writes it anew.
    param([Parameter(Mandatory)][string] $StoreHome)
    $state = $null
    try {
        $state = Read-StrongboxNoteFile -Path ([IO.Path]::Combine($StoreHome, 'backup-state.json')) -Fields $script:StrongboxStateFields
    } catch { if ($_.FullyQualifiedErrorId -notlike 'StrongboxFileDamaged*') { throw } }
    $state ?? @{}
}

function Set-StrongboxBackupState {
    param([Parameter(Mandatory)][string] $StoreHome, [Parameter(Mandatory)][hashtable] $Change, [int] $Milliseconds = -1)
    $lock = Enter-StrongboxLock -StoreHome $StoreHome -Suffix due -Milliseconds $Milliseconds
    if (-not $lock) { return }
    try {
        $state = Read-StrongboxBackupState -StoreHome $StoreHome
        $new = [ordered]@{}
        foreach ($field in $script:StrongboxStateFields) { $new[$field] = $Change.ContainsKey($field) ? $Change[$field] : $state[$field] }
        Write-StrongboxFile -Path ([IO.Path]::Combine($StoreHome, 'backup-state.json')) -Bytes $script:StrongboxUtf8.GetBytes(($new | ConvertTo-Json))
    } finally { Exit-StrongboxLock -Lock $lock }
}

function Set-StrongboxBackupFault {
    # Leaves the trace of a failed run. Returns the id of the mark it had to make, when nothing was owed.
    param([Parameter(Mandatory)][string] $StoreHome, [Parameter(Mandatory)][string] $Message, [switch] $Daily)
    $change = @{ lastError = $Message }
    if ($Daily) { $change.lastDailyError = $Message }
    # Each is tried, because the first fault may be a file that cannot be written.
    try { Set-StrongboxBackupState -StoreHome $StoreHome -Change $change } catch { }
    try {
        $lock = Enter-StrongboxLock -StoreHome $StoreHome -Suffix due
        try {
            if (Read-StrongboxBackupDue -StoreHome $StoreHome) { return }
            $id = "$([guid]::NewGuid())"
            Write-StrongboxBackupDue -StoreHome $StoreHome -Id $id
            $id
        } finally { Exit-StrongboxLock -Lock $lock }
    } catch { }
}

# Why the last daily run failed, when backup-state.json does not say it. Only daily runs write and remove this file, always
# whole, so it needs no lock: Windows may have refused one.
$script:StrongboxDailyErrorFile = 'backup-daily-error.json'

function Set-StrongboxDailyError {
    # Without StoreHome the reason goes to the usual home. A home without backups set up is left alone.
    param([AllowEmptyString()][string] $StoreHome, [Parameter(Mandatory)][string] $Message)
    if (-not $StoreHome) {
        $local = $env:LOCALAPPDATA ? $env:LOCALAPPDATA : [IO.Path]::Combine($env:USERPROFILE, 'AppData\Local')
        if (-not [IO.Path]::IsPathFullyQualified($local)) { return }
        $StoreHome = [IO.Path]::Combine($local, 'Strongbox')
    }
    if (-not [IO.File]::Exists([IO.Path]::Combine($StoreHome, 'config.json'))) { return }
    $state = $null
    try { $state = Read-StrongboxBackupState -StoreHome $StoreHome } catch { }
    if ($state.lastDailyError -ceq $Message) {
        Clear-StrongboxDailyError -StoreHome $StoreHome
    } else {
        # The errors in backup-state.json have no time. Those it holds now are older than this one, and any other is newer.
        $note = [ordered]@{ at = Get-StrongboxNow; lastDailyError = $Message; olderDailyError = $state.lastDailyError; olderError = $state.lastError }
        Write-StrongboxFile -Path ([IO.Path]::Combine($StoreHome, $script:StrongboxDailyErrorFile)) -Bytes $script:StrongboxUtf8.GetBytes(($note | ConvertTo-Json))
    }
}

function Clear-StrongboxDailyError {
    param([Parameter(Mandatory)][string] $StoreHome)
    Invoke-StrongboxFileAction { [IO.File]::Delete([IO.Path]::Combine($StoreHome, $script:StrongboxDailyErrorFile)) }
}

# A backup of this name sorts by the time it was made.
$script:StrongboxBackupName = '\Astrongbox-\d{8}T\d{13}Z\.age\z'

function Get-StrongboxBackupFile {
    # Returns the names of the backups in this home, oldest first.
    param([Parameter(Mandatory)][string] $StoreHome)
    try { $paths = [IO.Directory]::GetFiles([IO.Path]::Combine($StoreHome, 'backups'), 'strongbox-*.age') } catch [IO.DirectoryNotFoundException] { return }
    $names = [string[]]@($paths | ForEach-Object { [IO.Path]::GetFileName($_) } | Where-Object { $_ -cmatch $script:StrongboxBackupName })
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $names
}

function New-StrongboxBackupName {
    # Later than Newest also after the clock was set back, because the newest file is found by its name.
    param([string] $Newest)
    $format = 'yyyyMMdd\THHmmssfffffff\Z'
    $time = [datetime]::UtcNow
    if ($Newest) {
        $last = [datetime]::MinValue
        if ([datetime]::TryParseExact($Newest.Substring(10, 23), $format, [cultureinfo]::InvariantCulture, 'AssumeUniversal, AdjustToUniversal', [ref] $last) -and $last -ge $time) { $time = $last.AddTicks(1) }
    }
    "strongbox-$($time.ToString($format, [cultureinfo]::InvariantCulture)).age"
}

function Get-StrongboxBackupPicture {
    # Everything a backup or the store holds, as two texts to compare: Records and Sent. Records have plain values.
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Records, [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Sent)
    $time = { param($Value) $Value.ToString('o', [cultureinfo]::InvariantCulture) }
    $lines = [string[]]@(foreach ($record in $Records) {
            ConvertTo-Json -Compress @($record.Name, $record.Project, $record.Purpose, $record.Owner, (& $time $record.Created), (& $time $record.Changed), $record.ValueId, $record.Value)
        })
    $sentLines = [string[]]@(foreach ($item in $Sent) { ConvertTo-StrongboxSentItem -Project $item.Project -Target $item.Target -Entries $item.Entries -Unknown $item.Unknown | ConvertTo-Json -Depth 6 -Compress })
    foreach ($list in $lines, $sentLines) { [Array]::Sort($list, [StringComparer]::Ordinal) }
    [pscustomobject]@{ Records = $lines -join "`n"; Sent = $sentLines -join "`n" }
}

function Test-StrongboxSamePicture {
    param([Parameter(Mandatory)][object] $First, [Parameter(Mandatory)][object] $Second, [switch] $RecordsOnly)
    # Ordinal, because -ceq ignores some characters.
    [string]::Equals($First.Records, $Second.Records, [StringComparison]::Ordinal) -and
    ($RecordsOnly -or [string]::Equals($First.Sent, $Second.Sent, [StringComparison]::Ordinal))
}

function Test-StrongboxBackupFile {
    <#
    .SYNOPSIS
        Opens a backup with the restore-check key and compares it with the store.
    .DESCRIPTION
        -Held is the picture of the store as this round read it. True when the file holds exactly that and the store still
        has those records. False when the store was changed meanwhile, and then the round starts again. Throws when the
        file cannot be opened or holds anything else.
        A send changes the sent records only, and asks for no backup, so the store may be ahead of the file in those.
    #>
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Key, [Parameter(Mandatory)][object] $Held, [Parameter(Mandatory)][string] $StoreHome)
    $opened = Read-StrongboxBackup -Path $Path -Key $Key
    $isSame = Test-StrongboxSamePicture (Get-StrongboxBackupPicture -Records $opened.Records -Sent $opened.Sent) $Held
    $records = @(Get-StrongboxRecord -StoreHome $StoreHome)
    $values = @($records | Read-StrongboxValue -Use check)
    for ($i = 0; $i -lt $records.Count; $i++) { $records[$i].Value = $values[$i] }
    if (-not (Test-StrongboxSamePicture (Get-StrongboxBackupPicture -Records $records -Sent @()) $Held -RecordsOnly)) { return $false }
    if (-not $isSame) {
        throw (New-StrongboxError -Id 'StrongboxBackupUnusable' -Category InvalidData -Message 'It opens, but it does not hold what the store holds.')
    }
    $true
}

function Assert-StrongboxBackupPlace {
    # Both become arguments of ssh, which would read a leading dash as an option.
    param([AllowEmptyString()][string] $HostName, [AllowEmptyString()][string] $Folder)
    if ($HostName -notmatch '\A[^-\s\x00-\x1f\x7f][^\s\x00-\x1f\x7f]*\z') {
        throw (New-StrongboxError -Id 'StrongboxHostRefused' -Category InvalidArgument -Message 'The backup host is refused: it must be a name that ssh knows, without blanks and not starting with a dash.')
    }
    if (-not $Folder.Trim() -or $Folder -match '\A[\s~-]|[\x00-\x1f\x7f\\]|\.\.|\A/+\z') {
        throw (New-StrongboxError -Id 'StrongboxHostRefused' -Category InvalidArgument -Message "The backup folder is refused: it must be a folder on the host, seen from the login's home, without '..', '~' or a backslash.")
    }
}

function Read-StrongboxBackupHost {
    # Returns HostName, Folder and Place, which is both in one text.
    param([Parameter(Mandatory)][string] $StoreHome)
    $path = [IO.Path]::Combine($StoreHome, 'config.json')
    try {
        $config = Read-StrongboxNoteFile -Path $path -Fields 'backupHost', 'backupFolder'
    } catch {
        throw (New-StrongboxError -Id 'StrongboxHostUnusable' -Category InvalidData -Message "The backup host is unknown, because '$path' is damaged or cannot be opened. 'strongbox backup host <host>' writes it anew.")
    }
    if (-not $config) {
        throw (New-StrongboxError -Id 'StrongboxHostAbsent' -Category ResourceUnavailable -Message "No backup leaves this PC, because no host is set for it. Run 'strongbox backup host <host>'.")
    }
    Assert-StrongboxBackupPlace -HostName "$($config.backupHost)" -Folder "$($config.backupFolder)"
    [pscustomobject]@{ HostName = $config.backupHost; Folder = $config.backupFolder; Place = "$($config.backupHost):$($config.backupFolder)" }
}

# What the host runs as: sh -c '<one of these>' strongbox '<folder>' '<file name>' '<SHA-256>'. None holds a single quote.
# Each check is written '[ good ] || fail', because a test that ends in an error counts as false.
$script:StrongboxHostScripts = @{}
foreach ($entry in @{
        # The copy gets its name only once all of it is there, so no part of a file is ever taken for a backup.
        put  = @'
new=;
clean() { [ -z "$new" ] || rm -f "$new"; new=; };
trap clean EXIT;
trap "exit 1" HUP INT PIPE TERM;
mkdir -p "$folder" || exit 1;
rm -f "$folder"/.strongbox-*.age.??????;
[ ! -d "$folder/$2" ] || fail "The name of the backup is a folder on the host.";
new=$(mktemp "$folder/.$2.XXXXXX") && [ -f "$new" ] || fail "The temporary file could not be made.";
cat > "$new" || fail "The copy could not be written.";
sum=$(sha256sum < "$new") && [ "${sum%% *}" = "$3" ] || fail "The copy arrived incomplete or changed, so it was not kept.";
sync "$new" || fail "The copy could not be saved to disk, so it was not kept.";
mv -f "$new" "$folder/$2" || fail "The copy could not be moved into place.";
sync "$folder" || fail "The copy is in place, but that could not be saved to disk."
'@
        list = @'
[ -e "$folder" ] || exit 0;
[ -d "$folder" ] && [ -r "$folder" ] && [ -x "$folder" ] || fail "The backup folder cannot be read.";
for file in "$folder"/strongbox-*.age; do
  [ ! -f "$file" ] || echo "${file##*/}";
done
'@
        get  = @'
sum=$(sha256sum < "$folder/$2") || fail "The backup cannot be read.";
echo "strongbox-file ${sum%% *}";
cat "$folder/$2" || fail "The backup cannot be read."
'@
    }.GetEnumerator()) {
    $script:StrongboxHostScripts[$entry.Key] = @'
umask 077;
fail() { echo "$1" >&2; exit 1; };
cd || exit 1;
case "$1" in /*) folder=$1;; *) folder=./$1;; esac;
'@, $entry.Value -join "`n" -split '\r?\n\s*' -join ' '
}

function Invoke-StrongboxHostScript {
    # Returns what the script printed, as bytes, or throws.
    param(
        [Parameter(Mandatory)][object] $Place,
        [Parameter(Mandatory)][ValidateSet('put', 'list', 'get')][string] $Script,
        [string] $Name,
        [string] $Hash,
        [byte[]] $InputBytes
    )
    $values = @($Place.Folder, $Name, $Hash | ForEach-Object { "'$($_.Replace("'", "'\''"))'" }) -join ' '
    # ServerAliveInterval ends a call whose connection died; without it the run would wait on.
    $result = Invoke-StrongboxTool -Tool ssh -InputBytes $InputBytes -Arguments '-T', '-o', 'ServerAliveInterval=15', $Place.HostName, "sh -c '$($script:StrongboxHostScripts[$Script])' strongbox $values"
    if ($result.ExitCode -ne 0) {
        throw (New-StrongboxError -Id 'StrongboxHostFailed' -Category ConnectionError -Message "The backup host '$($Place.HostName)' did not do what was asked: ssh ended with exit code $($result.ExitCode). $($result.ErrorText)".Trim())
    }
    , $result.Output
}

function Send-StrongboxBackupFile {
    # The host keeps the copy only when its SHA-256 is that of the bytes read here.
    param([Parameter(Mandatory)][object] $Place, [Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string] $StoreHome)
    $bytes = Read-StrongboxFile -Path ([IO.Path]::Combine($StoreHome, 'backups', $Name))
    if (-not $bytes) { throw (New-StrongboxError -Id 'StrongboxBackupUnusable' -Category InvalidData -Message "The backup '$Name' is empty or gone from this PC.") }
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    $null = Invoke-StrongboxHostScript -Place $Place -Script put -Name $Name -Hash $hash -InputBytes $bytes
}

function Get-StrongboxHostBackupName {
    # Returns the names of the backups on the host, oldest first.
    param([Parameter(Mandatory)][object] $Place)
    $text = [Text.Encoding]::UTF8.GetString((Invoke-StrongboxHostScript -Place $Place -Script list))
    $names = [string[]]@(@($text.Split("`n").Trim()) -cmatch $script:StrongboxBackupName)
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $names
}

function Read-StrongboxHostBackup {
    # Returns the bytes of a backup on the host. Throws when they arrive changed.
    param([Parameter(Mandatory)][object] $Place, [Parameter(Mandatory)][string] $Name)
    $output = Invoke-StrongboxHostScript -Place $Place -Script get -Name $Name
    # One character for each byte. A login's start-up files may print something before the first line that counts.
    $text = [Text.Encoding]::Latin1.GetString($output)
    if ($text -cmatch '(?:\A|\n)strongbox-file ([0-9a-f]{64})\n') {
        $hash = $Matches[1]
        $bytes = [byte[]]::new($output.Length - $text.IndexOf($Matches[0], [StringComparison]::Ordinal) - $Matches[0].Length)
        [Array]::Copy($output, $output.Length - $bytes.Length, $bytes, 0, $bytes.Length)
        if ($bytes.Length -and [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -eq $hash) { return , $bytes }
    }
    throw (New-StrongboxError -Id 'StrongboxHostFailed' -Category ConnectionError -Message "The backup '$Name' arrived from '$($Place.HostName)' incomplete or changed.")
}

function Invoke-StrongboxBackupRound {
    <#
    .SYNOPSIS
        Makes sure that the store as it is now has a good backup here and on the host. The work of Invoke-StrongboxBackup.
    .DESCRIPTION
        Returns true when that is so, and false when the store was changed meanwhile. Throws when a step fails.
        A file has the name of a backup only once it has been opened and compared.
    #>
    param([Parameter(Mandatory)][string] $StoreHome, [switch] $Daily)
    $ErrorActionPreference = 'Stop'
    $keys = Read-StrongboxBackupKeys
    $folder = [IO.Path]::Combine($StoreHome, 'backups')
    $state = Read-StrongboxBackupState -StoreHome $StoreHome
    # Writers do not wait for this. Test-StrongboxBackupFile notices one that came between.
    $payload = Get-StrongboxBackupPayload -NoLock
    $read = ConvertFrom-StrongboxBackupPayload -Bytes $payload
    $held = Get-StrongboxBackupPicture -Records $read.Records -Sent $read.Sent
    $check = @{ Key = $keys.CheckKey; Held = $held; StoreHome = $StoreHome }

    $newest = @(Get-StrongboxBackupFile -StoreHome $StoreHome)[-1]
    $good = $null
    if ($newest -and $newest -ceq $state.lastGoodFile) {
        # One that does not open, or holds another state of the store, is followed by a new one.
        try { if (Test-StrongboxBackupFile -Path ([IO.Path]::Combine($folder, $newest)) @check) { $good = $newest } } catch { }
    }
    if (-not $good) {
        $name = New-StrongboxBackupName -Newest $newest
        $unchecked = [IO.Path]::Combine($folder, "$name.unchecked")
        try {
            Write-StrongboxBackup -Path $unchecked -Recipients $keys.RecoveryRecipient, (Get-StrongboxRecipient -Key $keys.CheckKey) -MakeFolder -Payload $payload
            try {
                if (-not (Test-StrongboxBackupFile -Path $unchecked @check)) { return $false }
            } catch {
                throw (New-StrongboxError -Id 'StrongboxBackupUnusable' -Category InvalidData -Message "The new backup was not kept, because the check of it failed. $($_.Exception.Message)")
            }
            Invoke-StrongboxFileAction { [IO.File]::Move($unchecked, [IO.Path]::Combine($folder, $name)) }
        } finally { try { [IO.File]::Delete($unchecked) } catch { } }
        $good = $name
    }
    Set-StrongboxBackupState -StoreHome $StoreHome -Change @{ lastGoodFile = $good; lastGoodAt = Get-StrongboxNow }

    $place = Read-StrongboxBackupHost -StoreHome $StoreHome
    if ($state.piFile -cne $good -or $state.piPlace -cne $place.Place) {
        Send-StrongboxBackupFile -Place $place -Name $good -StoreHome $StoreHome
        Set-StrongboxBackupState -StoreHome $StoreHome -Change @{ piFile = $good; piAt = Get-StrongboxNow; piPlace = $place.Place }
    }
    if ($Daily) {
        $there = @(Get-StrongboxHostBackupName -Place $place)
        foreach ($name in Get-StrongboxBackupFile -StoreHome $StoreHome) {
            if ($name -cnotin $there) { Send-StrongboxBackupFile -Place $place -Name $name -StoreHome $StoreHome }
        }
        $last = @(Get-StrongboxHostBackupName -Place $place)[-1]
        if (-not $last) { throw (New-StrongboxError -Id 'StrongboxHostFailed' -Category ConnectionError -Message "The backups sent to '$($place.HostName)' are not listed there.") }
        $bytes = Read-StrongboxHostBackup -Place $place -Name $last
        $fetched = [IO.Path]::Combine($folder, "$last.unchecked")
        try {
            Write-StrongboxFile -Path $fetched -Bytes $bytes
            if (-not (Test-StrongboxBackupFile -Path $fetched @check)) { return $false }
        } catch {
            # Without piFile the next run sends the good file again, over this one if it has the same name.
            Set-StrongboxBackupState -StoreHome $StoreHome -Change @{ piFile = $null; piAt = $null }
            throw (New-StrongboxError -Id 'StrongboxBackupUnusable' -Category InvalidData -Message "The newest backup on '$($place.HostName)', '$last', could not be confirmed as a good copy. $($_.Exception.Message)")
        } finally { try { [IO.File]::Delete($fetched) } catch { } }
        Set-StrongboxBackupState -StoreHome $StoreHome -Change @{ lastDailyAt = Get-StrongboxNow }
    }
    $true
}
