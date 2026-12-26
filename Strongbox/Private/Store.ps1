$script:StrongboxUtf8 = [Text.UTF8Encoding]::new($false, $true)
# For values. The strict encoding quotes what it cannot convert in its exception, and PowerShell keeps even a caught one in $Error.
# This one puts in a replacement character instead, so converting there and back shows whether anything was lost.
$script:StrongboxValueUtf8 = [Text.UTF8Encoding]::new($false, $false)

function New-StrongboxError {
    # Callers match on the id and the wording: only GetSecretNotFound may say "not found", "missing" or "unreadable".
    param(
        [Parameter(Mandatory)][string] $Id,
        [Parameter(Mandatory)][string] $Message,
        [Management.Automation.ErrorCategory] $Category = 'InvalidOperation',
        [string] $Name
    )
    [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new($Message), $Id, $Category, $Name)
}

function Get-StrongboxHome {
    $ErrorActionPreference = 'Stop'
    $path = $env:STRONGBOX_HOME
    if (-not $path) {
        if (-not $env:LOCALAPPDATA) {
            throw (New-StrongboxError -Id 'StrongboxStoreUnavailable' -Message 'The Strongbox home folder is unknown: neither STRONGBOX_HOME nor LOCALAPPDATA is set.')
        }
        $path = Join-Path $env:LOCALAPPDATA 'Strongbox'
    }
    if (-not [IO.Path]::IsPathFullyQualified($path)) {
        throw (New-StrongboxError -Id 'StrongboxStoreUnavailable' -Message "The Strongbox home folder must be a full path, and '$path' is not one.")
    }
    [IO.Path]::GetFullPath($path)
}

function Split-StrongboxStoredName {
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Name)
    $at = $Name.IndexOf('::', [StringComparison]::Ordinal)
    if ($at -lt 0) { return [pscustomobject]@{ Short = $Name; Project = $null } }
    [pscustomobject]@{ Short = $Name.Substring(0, $at); Project = $Name.Substring($at + 2) }
}

function Get-StrongboxRecordPath {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $Name,
        [Parameter(Mandatory)][string] $StoreHome
    )
    $parts = Split-StrongboxStoredName -Name $Name
    if (-not $parts.Short -or $parts.Project -eq '') {
        throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Name $Name -Message "The secret name '$Name' is refused: the name, and the project after '::', must not be empty.")
    }
    $lower = $Name.ToLowerInvariant()
    $encoded = [Uri]::EscapeDataString($lower)
    # Broken surrogates all encode to the same replacement character, so two such names would share a file.
    if ([Uri]::UnescapeDataString($encoded) -cne $lower) {
        throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Message 'The secret name is refused: it holds a character that is not valid Unicode.')
    }
    if ($encoded.Length -gt 200) {
        throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Name $Name -Message "The secret name '$Name' is refused: it takes $($encoded.Length) characters once encoded, and 200 is the most a file name can carry.")
    }
    [IO.Path]::Combine($StoreHome, 'store', "s_$encoded.json")
}

function Get-StrongboxLockName {
    # Links are followed so that every spelling of one folder leads to one mutex.
    param([Parameter(Mandatory)][string] $StoreHome)
    $full = [IO.Path]::GetFullPath($StoreHome)
    $path = [IO.Path]::GetPathRoot($full)
    foreach ($part in $full.Substring($path.Length).Split('\', [StringSplitOptions]::RemoveEmptyEntries)) {
        $path = [IO.Path]::Combine($path, $part)
        $target = [IO.Directory]::Exists($path) ? [IO.Directory]::ResolveLinkTarget($path, $true) : $null
        if ($target) { $path = [IO.Path]::GetFullPath($target.FullName) }
    }
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($path.TrimEnd('\').ToUpperInvariant()))
    "Global\Strongbox-$([Convert]::ToHexString($hash))"
}

function Enter-StrongboxLock {
    # The lock on the records, or with -Suffix another lock of the same home. With -Milliseconds it returns null when
    # another thread still holds the lock after that time.
    param([Parameter(Mandatory)][string] $StoreHome, [string] $Suffix, [int] $Milliseconds = -1)
    # The explicit rule lets elevated and ordinary processes of this user share the mutex.
    $security = [Security.AccessControl.MutexSecurity]::new()
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $security.AddAccessRule([Security.AccessControl.MutexAccessRule]::new($user, 'FullControl', 'Allow'))
    $createdNew = $false
    $name = "$(Get-StrongboxLockName -StoreHome $StoreHome)$($Suffix ? "-$Suffix" : '')"
    $mutex = [Threading.MutexAcl]::Create($false, $name, [ref] $createdNew, $security)
    try {
        if ($Milliseconds -ge 0) {
            if (-not $mutex.WaitOne($Milliseconds)) {
                $mutex.Dispose()
                return $null
            }
        } else {
            # Short waits keep Ctrl+C working.
            while (-not $mutex.WaitOne(250)) { }
        }
    } catch [Threading.AbandonedMutexException] {
        # The owner died, and this process now holds the mutex. Records are replaced whole, so none is half written.
    } catch {
        $mutex.Dispose()
        throw
    }
    $mutex
}

function Exit-StrongboxLock {
    param([Parameter(Mandatory)][Threading.Mutex] $Lock)
    try { $Lock.ReleaseMutex() } finally { $Lock.Dispose() }
}

function Invoke-StrongboxFileAction {
    <#
    Runs a file operation, and retries for up to two seconds while another process blocks the file. -Once does not retry.
    The last IOException or UnauthorizedAccessException goes to the caller.
    #>
    param([Parameter(Mandatory)][scriptblock] $Action, [switch] $Once)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            return & $Action
        } catch {
            $fault = $_.Exception.GetBaseException()
            $blocked = $fault -is [UnauthorizedAccessException] -or
                ($fault -is [IO.IOException] -and $fault -isnot [IO.FileNotFoundException] -and $fault -isnot [IO.DirectoryNotFoundException])
            if ($Once -or -not $blocked -or $clock.Elapsed.TotalSeconds -ge 2) { throw $fault }
        }
        Start-Sleep -Milliseconds 20
    }
}

function Move-StrongboxFile {
    param([Parameter(Mandatory)][string] $Source, [Parameter(Mandatory)][string] $Destination)
    [IO.File]::Move($Source, $Destination, $true)
}

function Write-StrongboxFile {
    # Readers see the old file or the new one, never part of either.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes, [switch] $Once)
    $temporary = [IO.Path]::Combine([IO.Path]::GetDirectoryName($Path), "$([guid]::NewGuid().ToString('N')).tmp")
    try {
        $stream = [IO.File]::Open($temporary, 'CreateNew', 'Write', 'None')
        try {
            $stream.Write($Bytes, 0, $Bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        Invoke-StrongboxFileAction -Once:$Once { Move-StrongboxFile -Source $temporary -Destination $Path }
    } finally {
        # Best effort: readers ignore a leftover, and a failed clean-up must not hide the first error.
        try { [IO.File]::Delete($temporary) } catch { }
    }
}

function Open-StrongboxFile {
    # Sharing Delete lets a removal go ahead. Windows still refuses a replacing move until the reader closes, so writers retry.
    param([Parameter(Mandatory)][string] $Path)
    [IO.File]::Open($Path, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
}

function Read-StrongboxFile {
    # Returns the file's bytes, or null when there is no such file. An absent folder throws.
    param([Parameter(Mandatory)][string] $Path, [switch] $Once)
    try {
        $stream = Invoke-StrongboxFileAction -Once:$Once { Open-StrongboxFile -Path $Path }
    } catch [IO.FileNotFoundException] {
        return $null
    }
    try {
        $memory = [IO.MemoryStream]::new()
        $stream.CopyTo($memory)
        , $memory.ToArray()
    } finally { $stream.Dispose() }
}

function ConvertFrom-StrongboxRecordBytes {
    # Throws when the bytes are not a whole record that belongs in the file at Path.
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes, [Parameter(Mandatory)][string] $Path)
    $document = [Text.Json.JsonDocument]::Parse($script:StrongboxUtf8.GetString($Bytes), [Text.Json.JsonDocumentOptions]::new())
    try {
        $root = $document.RootElement
        if ($root.GetProperty('format').GetInt32() -ne 1) { throw 'format' }
        $text = @{}
        foreach ($field in 'name', 'project', 'purpose', 'owner', 'created', 'changed', 'valueId', 'value') {
            $text[$field] = $root.GetProperty($field).GetString()
        }
    } finally { $document.Dispose() }

    foreach ($field in 'name', 'created', 'changed', 'valueId', 'value') { if (-not $text[$field]) { throw $field } }
    $storeHome = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($Path))
    if ((Get-StrongboxRecordPath -Name $text.name -StoreHome $storeHome) -ne $Path) { throw 'name' }
    if ((Split-StrongboxStoredName -Name $text.name).Project -cne $text.project) { throw 'project' }
    $null = [Convert]::FromBase64String($text.value)
    $times = foreach ($field in 'created', 'changed') {
        [datetime]::ParseExact($text[$field], 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind').ToUniversalTime()
    }
    [pscustomobject]@{
        Name    = $text.name
        Project = $text.project
        Purpose = $text.purpose
        Owner   = $text.owner
        Created = $times[0]
        Changed = $times[1]
        ValueId = $text.valueId
        Value   = $text.value
        Damaged = $false
        Blocked = $false
    }
}

function New-StrongboxUnusableRecord {
    # The file name is all there is to go by, so the name comes back in lower case.
    param([Parameter(Mandatory)][string] $Path, [switch] $Damaged, [switch] $Blocked)
    $name = [Uri]::UnescapeDataString([IO.Path]::GetFileNameWithoutExtension($Path).Substring(2))
    [pscustomobject]@{
        Name    = $name
        Project = (Split-StrongboxStoredName -Name $name).Project
        Purpose = $null
        Owner   = $null
        Created = $null
        Changed = $null
        ValueId = $null
        Value   = $null
        Damaged = [bool]$Damaged
        Blocked = [bool]$Blocked
    }
}

function New-StrongboxStoreAbsentError {
    param([Parameter(Mandatory)][string] $StoreHome)
    New-StrongboxError -Id 'StrongboxStoreUnavailable' -Category ResourceUnavailable -Message "The Strongbox store cannot be used: the folder '$([IO.Path]::Combine($StoreHome, 'store'))' does not exist."
}

function Initialize-StrongboxStore {
    # Only for install, import and the move tool. Anywhere else, creating the folder would turn a lost store into an empty one.
    param([string] $StoreHome = (Get-StrongboxHome))
    $ErrorActionPreference = 'Stop'
    $store = [IO.Path]::Combine($StoreHome, 'store')
    try {
        $null = [IO.Directory]::CreateDirectory($store)
    } catch {
        throw (New-StrongboxError -Id 'StrongboxStoreUnavailable' -Category ResourceUnavailable -Message "The Strongbox store cannot be used: the folder '$store' cannot be created ($($_.Exception.GetBaseException().GetType().Name)).")
    }
}

function New-StrongboxDamagedError {
    param([Parameter(Mandatory)][string] $Name)
    New-StrongboxError -Id 'StrongboxRecordDamaged' -Category InvalidData -Name $Name -Message "The record of secret '$Name' is damaged. Restore it from a backup, or remove it and set it again."
}

function Get-StrongboxRecord {
    <#
    .SYNOPSIS
        Returns one record or all of them, with the value still protected.
    .DESCRIPTION
        With -Name: the record, or null when the usable store holds none; a damaged or blocked record throws.
        Without -Name: every record. Damaged marks one whose bytes do not parse, Blocked one whose file cannot be read;
        both carry only a name and project. A blocked record may be healthy, so it must not be replaced.
    #>
    param([string] $Name, [string] $StoreHome = (Get-StrongboxHome))
    $ErrorActionPreference = 'Stop'

    if ($PSBoundParameters.ContainsKey('Name')) {
        $path = Get-StrongboxRecordPath -Name $Name -StoreHome $StoreHome
        try {
            $bytes = Read-StrongboxFile -Path $path
        } catch [IO.DirectoryNotFoundException] {
            throw (New-StrongboxStoreAbsentError -StoreHome $StoreHome)
        } catch {
            throw (New-StrongboxError -Id 'StrongboxStoreUnavailable' -Category ResourceUnavailable -Name $Name -Message "The record of secret '$Name' cannot be opened ($($_.Exception.GetBaseException().GetType().Name)).")
        }
        if ($null -eq $bytes) { return $null }
        try { return ConvertFrom-StrongboxRecordBytes -Bytes $bytes -Path $path } catch { }
        throw (New-StrongboxDamagedError -Name $Name)
    }

    $store = [IO.Path]::Combine($StoreHome, 'store')
    try {
        $paths = [IO.Directory]::GetFiles($store, 's_*')
    } catch [IO.DirectoryNotFoundException] {
        throw (New-StrongboxStoreAbsentError -StoreHome $StoreHome)
    } catch {
        throw (New-StrongboxError -Id 'StrongboxStoreUnavailable' -Category ResourceUnavailable -Message "The Strongbox store cannot be used: the folder '$store' cannot be listed ($($_.Exception.GetBaseException().GetType().Name)).")
    }
    foreach ($path in $paths | Where-Object { $_.EndsWith('.json', [StringComparison]::OrdinalIgnoreCase) } | Sort-Object) {
        try {
            $bytes = Read-StrongboxFile -Path $path
            # Removed since the folder was listed.
            if ($null -eq $bytes) { continue }
        } catch [IO.DirectoryNotFoundException] {
            throw (New-StrongboxStoreAbsentError -StoreHome $StoreHome)
        } catch {
            New-StrongboxUnusableRecord -Path $path -Blocked
            continue
        }
        try {
            $record = ConvertFrom-StrongboxRecordBytes -Bytes $bytes -Path $path
        } catch {
            $record = New-StrongboxUnusableRecord -Path $path -Damaged
        }
        $record
    }
}

function Protect-StrongboxBytes {
    param([Parameter(Mandatory)][byte[]] $Bytes)
    , [Security.Cryptography.ProtectedData]::Protect($Bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
}

function Save-StrongboxRecord {
    <#
    .SYNOPSIS
        Writes one record, changing only what is passed. The only writer of records.
    .DESCRIPTION
        A project inside -Name ('NAME::owner/repo') wins over -Project. An empty -Purpose or -Owner clears that note.
        -Created, -Changed, -ValueId, -StoreHome and -NoBackup are for import and the move tool. Without -NoBackup a
        backup of the change is asked for, and nothing that goes wrong with that reaches the caller.
        Throws when there is no store folder, and never creates it.
    #>
    param(
        [Parameter(Mandatory)][string] $Name,
        [string] $Project,
        [string] $Value,
        [string] $Purpose,
        [string] $Owner,
        [switch] $IfAbsent,
        [switch] $Force,
        [datetime] $Created,
        [datetime] $Changed,
        [string] $ValueId,
        [string] $StoreHome = (Get-StrongboxHome),
        [switch] $NoBackup
    )
    $ErrorActionPreference = 'Stop'
    $given = $PSBoundParameters
    if ($Project -and $null -eq (Split-StrongboxStoredName -Name $Name).Project) { $Name = "${Name}::$Project" }
    $path = Get-StrongboxRecordPath -Name $Name -StoreHome $StoreHome

    $protected = $null
    if ($given.ContainsKey('Value')) {
        if ($Value -eq '') {
            throw (New-StrongboxError -Id 'StrongboxValueRefused' -Category InvalidArgument -Name $Name -Message "The value for secret '$Name' is refused: it is empty.")
        }
        $bytes = $script:StrongboxValueUtf8.GetBytes($Value)
        # Ordinal, because -ceq ignores some characters.
        if (-not [string]::Equals($script:StrongboxValueUtf8.GetString($bytes), $Value, [StringComparison]::Ordinal)) {
            throw (New-StrongboxError -Id 'StrongboxValueRefused' -Category InvalidArgument -Name $Name -Message "The value for secret '$Name' is refused: it is not valid Unicode text.")
        }
        $protected = [Convert]::ToBase64String((Protect-StrongboxBytes -Bytes $bytes))
    }

    $lock = $null
    $written = $false
    try {
        $lock = Enter-StrongboxLock -StoreHome $StoreHome

        $damaged = $false
        try {
            $record = Get-StrongboxRecord -Name $Name -StoreHome $StoreHome
        } catch {
            if (-not $Force -or $null -eq $protected -or $_.FullyQualifiedErrorId -notlike 'StrongboxRecordDamaged*') { throw }
            $damaged = $true
            $record = $null
        }
        if ($record -and $IfAbsent) {
            throw (New-StrongboxError -Id 'StrongboxSecretExists' -Category ResourceExists -Name $Name -Message "Secret '$Name' already exists.")
        }
        if (-not $record -and $null -eq $protected) {
            throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Name $Name -Message "Secret '$Name' was not found.")
        }

        $now = [datetime]::UtcNow
        if (-not $record) {
            $record = [pscustomobject]@{
                Name = $Name; Project = (Split-StrongboxStoredName -Name $Name).Project; Purpose = $null; Owner = $null
                Created = $now; Changed = $now; ValueId = $null; Value = $null
            }
        }
        if ($null -ne $protected) {
            $record.Value = $protected
            $record.ValueId = [guid]::NewGuid().ToString()
            $record.Changed = $now
        }
        if ($given.ContainsKey('Purpose')) { $record.Purpose = $Purpose ? $Purpose : $null }
        if ($given.ContainsKey('Owner')) { $record.Owner = $Owner ? $Owner : $null }
        if ($given.ContainsKey('Created')) { $record.Created = $Created.ToUniversalTime() }
        if ($given.ContainsKey('Changed')) { $record.Changed = $Changed.ToUniversalTime() }
        if ($ValueId) { $record.ValueId = $ValueId }

        $json = [ordered]@{
            format  = 1
            name    = $record.Name
            project = $record.Project
            purpose = $record.Purpose
            owner   = $record.Owner
            created = $record.Created.ToString('o', [cultureinfo]::InvariantCulture)
            changed = $record.Changed.ToString('o', [cultureinfo]::InvariantCulture)
            valueId = $record.ValueId
            value   = $record.Value
        } | ConvertTo-Json
        # Set aside as a copy, so that the name never lacks a file and never reads as absent.
        if ($damaged) { Write-StrongboxFile -Path "$path.damaged" -Bytes (Read-StrongboxFile -Path $path) }
        Write-StrongboxFile -Path $path -Bytes $script:StrongboxUtf8.GetBytes($json)
        $written = $true
    } catch {
        $fault = $_.Exception.GetBaseException()
        if ($fault -isnot [IO.IOException] -and $fault -isnot [UnauthorizedAccessException]) { throw }
        throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Name $Name -Message "Secret '$Name' was not saved, and any earlier record is unchanged: its file could not be written or replaced ($($fault.GetType().Name)).")
    } finally {
        if ($lock) { Exit-StrongboxLock -Lock $lock }
        # Here, so that Ctrl+C after the write does not skip it.
        if ($written -and -not $NoBackup) { Request-StrongboxBackup -StoreHome $StoreHome }
    }
}

function Remove-StrongboxRecord {
    param([Parameter(Mandatory)][string] $Name)
    $ErrorActionPreference = 'Stop'
    $storeHome = Get-StrongboxHome
    $path = Get-StrongboxRecordPath -Name $Name -StoreHome $storeHome
    $lock = $null
    $removed = $false
    try {
        $lock = Enter-StrongboxLock -StoreHome $storeHome
        # File.Delete says nothing about a file that is not there, and GetAttributes throws.
        $null = [IO.File]::GetAttributes($path)
        Invoke-StrongboxFileAction { [IO.File]::Delete($path) }
        $removed = $true
    } catch [IO.FileNotFoundException] {
        throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Name $Name -Message "Secret '$Name' was not found.")
    } catch [IO.DirectoryNotFoundException] {
        throw (New-StrongboxStoreAbsentError -StoreHome $storeHome)
    } catch {
        $fault = $_.Exception.GetBaseException()
        if ($fault -isnot [IO.IOException] -and $fault -isnot [UnauthorizedAccessException]) { throw }
        throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Name $Name -Message "Secret '$Name' was not removed: its file could not be deleted ($($fault.GetType().Name)).")
    } finally {
        if ($lock) { Exit-StrongboxLock -Lock $lock }
        if ($removed) { Request-StrongboxBackup -StoreHome $storeHome }
    }
}
