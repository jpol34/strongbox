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
    param([Parameter(Mandatory)][object] $Sent, [Parameter(Mandatory)][string] $StoreHome)
    $label = "what target '$($Sent.Target)' of '$($Sent.Project)' holds"
    if ($Sent.Damaged) { "$label (damaged, in '$(Get-StrongboxSentPath -Project $Sent.Project -Target $Sent.Target -StoreHome $StoreHome)')" }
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
    #>
    $ErrorActionPreference = 'Stop'
    $storeHome = Get-StrongboxHome
    # Writers wait while the files are read, so that a backup holds one state of the store.
    $lock = Enter-StrongboxLock -StoreHome $storeHome
    try {
        $records = @(Get-StrongboxRecord -StoreHome $storeHome)
        $sent = @(Get-StrongboxSentRecord -StoreHome $storeHome)
    } finally { Exit-StrongboxLock -Lock $lock }

    $unusable = @(
        foreach ($record in $records) {
            if ($record.Damaged) { "secret '$($record.Name)' (damaged)" }
            if ($record.Blocked) { "secret '$($record.Name)' (cannot be opened)" }
        }
        foreach ($item in $sent) { if ($item.Damaged -or $item.Blocked) { Get-StrongboxSentLabel -Sent $item -StoreHome $storeHome } }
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
        made    = & $time ([datetime]::UtcNow)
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

function Write-StrongboxBackup {
    # Writes a backup that each of the recipients' private keys opens. The whole file appears at Path, or none.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string[]] $Recipients, [switch] $MakeFolder)
    $ErrorActionPreference = 'Stop'
    foreach ($recipient in $Recipients) {
        if ($recipient -cnotmatch '\Aage1[0-9a-z]+\z') {
            throw (New-StrongboxError -Id 'StrongboxKeyRefused' -Category InvalidArgument -Message 'No backup was written: one of the keys to encrypt to is not an age public key. One starts with age1.')
        }
    }
    $exists = New-StrongboxError -Id 'StrongboxBackupRefused' -Category ResourceExists -Message "No backup was written: '$Path' exists already, and a backup never replaces a file."
    if ([IO.Path]::Exists($Path)) { throw $exists }
    $arguments = @('-e') + @($Recipients | ForEach-Object { '-r', $_ })
    $result = Invoke-StrongboxTool -Tool age -Arguments $arguments -InputBytes (Get-StrongboxBackupPayload)
    if ($result.ExitCode -ne 0 -or -not $result.Output.Length) {
        throw (New-StrongboxError -Id 'StrongboxBackupFailed' -Message "No backup was written: age ended with exit code $($result.ExitCode) and $($result.Output.Length) bytes. $($result.ErrorText)".Trim())
    }
    $whole = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        if ($MakeFolder) { $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path)) }
        Write-StrongboxFile -Path $whole -Bytes $result.Output
        # Fails when a file has appeared at Path since the check above.
        try { Invoke-StrongboxFileAction { [IO.File]::Move($whole, $Path) } } finally { try { [IO.File]::Delete($whole) } catch { } }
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
            $sentThere[(Get-StrongboxSentPath -Project $item.Project -Target $item.Target -StoreHome $StoreHome)] = $item
        }

        $blocked = @(
            foreach ($record in $there.Values) { if ($record.Blocked) { "secret '$($record.Name)'" } }
            foreach ($item in $sentThere.Values) { if ($item.Blocked) { Get-StrongboxSentLabel -Sent $item -StoreHome $StoreHome } }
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
                if ($sentThere[$path].Damaged -and $path -notin $sentInBackup) { Get-StrongboxSentLabel -Sent $sentThere[$path] -StoreHome $StoreHome }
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
                -Created $record.Created -Changed $record.Changed -ValueId $record.ValueId -StoreHome $into -Force
            $done++
        }
        foreach ($item in $Backup.Sent) {
            $current = $sentThere[(Get-StrongboxSentPath -Project $item.Project -Target $item.Target -StoreHome $StoreHome)]
            Restore-StrongboxSent -Sent $item -Current $current -Made $Backup.Made -StoreHome $StoreHome
            if ($current.Damaged) {
                Write-Host "The record of what target '$($item.Target)' of '$($item.Project)' holds was damaged. What this backup has of it is back as 'may hold'. Secrets sent to it after $($Backup.Made.ToString('u')) are not known, so it is listed as one that may hold any secret."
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
