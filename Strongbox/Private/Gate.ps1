$script:StrongboxUses = 'code', 'child', 'clipboard', 'print', 'page', 'target', 'backup', 'check', 'mask'

function Test-StrongboxInteractive {
    # True when a person is at a terminal. Captured or piped output counts as nobody there.
    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { return $false }
    # PowerShell accepts any shortening of -NonInteractive down to -noni.
    -not ([Environment]::GetCommandLineArgs() -match '^(--?|/)noni(n(t(e(r(a(c(t(i(v(e)?)?)?)?)?)?)?)?)?)?$')
}

function Open-StrongboxReadLog {
    # Without the right to WriteData, Windows puts each write at the end of the file in one step, so processes need no lock.
    # Not sharing Delete keeps the log in place until the line is in it. A buffer of 1 means none.
    param([Parameter(Mandatory)][string] $Path)
    $rights = [Security.AccessControl.FileSystemRights]'AppendData, ReadData, ReadAttributes, Synchronize'
    [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($Path), 'OpenOrCreate', $rights, 'ReadWrite', 1, 'None', $null)
}

function Add-StrongboxLogLine {
    # Appends one line of JSON to a log, or throws.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][Collections.IDictionary] $Entry)
    $stream = Invoke-StrongboxFileAction { Open-StrongboxReadLog -Path $Path }
    try {
        $end = $stream.Length
        $lead = ''
        if ($end -gt 0) {
            # A line cut short by a crash must not swallow this one.
            $stream.Position = $end - 1
            if ($stream.ReadByte() -ne 10) { $lead = "`n" }
        }
        $bytes = $script:StrongboxUtf8.GetBytes("$lead$($Entry | ConvertTo-Json -Compress)`n")
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
}

function Add-StrongboxRead {
    # Appends one line to reads.log, or throws. A null name stands for a whole run.
    param([Parameter(Mandatory)][AllowNull()] $Name, [Parameter(Mandatory)][string] $Use)
    Add-StrongboxLogLine -Path ([IO.Path]::Combine((Get-StrongboxHome), 'reads.log')) -Entry ([ordered]@{
            time    = [datetime]::UtcNow.ToString('o', [cultureinfo]::InvariantCulture)
            name    = $Name
            use     = $Use
            process = "$([Diagnostics.Process]::GetCurrentProcess().ProcessName) ($PID)"
            folder  = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
        })
}

function Read-StrongboxValue {
    <#
    .SYNOPSIS
        The gate: the only way a stored value leaves the store.
    .DESCRIPTION
        Returns the value of a record from Get-StrongboxRecord, and logs the read in reads.log first.
        Pipe records in to read several. For uses 'backup' and 'check' one pipeline is one run, and logs one line without a name.
        Never prompts: a parameter left out is an error, which is why none is marked mandatory.
    #>
    param(
        [Parameter(ValueFromPipeline)][object] $Record,
        [string] $Use,
        [switch] $Real
    )
    begin {
        $ErrorActionPreference = 'Stop'
        $Use = $Use.ToLowerInvariant()
        if ($Use -notin $script:StrongboxUses) {
            throw (New-StrongboxError -Id 'StrongboxUseRefused' -Category InvalidArgument -Message "No value was read: there is no such use. The uses are $($script:StrongboxUses -join ', ').")
        }
        $wholeRun = $Use -in 'backup', 'check'
        $logged = $Use -eq 'mask'
    }
    process {
        $name = $Record.Name
        if ($name -isnot [string] -or -not $name) {
            throw (New-StrongboxError -Id 'StrongboxRecordRefused' -Category InvalidArgument -Message 'No value was read: the gate was given no record.')
        }
        if ($Record.Blocked) {
            throw (New-StrongboxError -Id 'StrongboxRecordBlocked' -Category ResourceBusy -Name $name -Message "The record of secret '$name' cannot be opened, perhaps because another program is using it. Try again once that program has closed it.")
        }
        if ($Record.Damaged -or -not $Record.Value) { throw (New-StrongboxDamagedError -Name $name) }

        if ($Use -in 'print', 'clipboard' -and -not $Real -and $name -ne 'tools.StrongboxSelfTest' -and -not (Test-StrongboxInteractive)) {
            throw (New-StrongboxError -Id 'StrongboxShowRefused' -Category PermissionDenied -Name $name -Message "Showing secret '$name' is refused, because nobody is at a terminal. Use 'strongbox run <command>' instead: it gives the command the secrets its project declares and masks them in the output. Git Bash's own window does not count as a terminal: there, use PowerShell or Windows Terminal.")
        }

        # A caught error stays in $Error, so nothing here may throw one that quotes the value. These two quote nothing.
        $protected = $null
        try { $protected = [Convert]::FromBase64String($Record.Value) } catch { }
        if ($null -eq $protected) { throw (New-StrongboxDamagedError -Name $name) }
        $bytes = $null
        try { $bytes = [Security.Cryptography.ProtectedData]::Unprotect($protected, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser) } catch { }
        if ($null -eq $bytes) {
            throw (New-StrongboxError -Id 'StrongboxValueLocked' -Category SecurityError -Name $name -Message "Windows cannot open the value of secret '$name': it was protected under another account, or this account's profile was reset. Restore it from a backup.")
        }
        $value = $script:StrongboxValueUtf8.GetString($bytes)
        if (-not [Linq.Enumerable]::SequenceEqual([byte[]]$script:StrongboxValueUtf8.GetBytes($value), [byte[]]$bytes)) { throw (New-StrongboxDamagedError -Name $name) }

        # Logged before the value is handed over: the masking hook hides only the reads it finds in the log.
        if (-not $logged) {
            try {
                Add-StrongboxRead -Name ($wholeRun ? $null : $name) -Use $Use
            } catch {
                $fault = $_.Exception.GetBaseException().GetType().Name
                if ($env:CLAUDECODE -eq '1' -or $Use -eq 'page') {
                    throw (New-StrongboxError -Id 'StrongboxReadNotLogged' -Category WriteError -Name $name -Message "The value of secret '$name' was not given out: the read could not be recorded in reads.log ($fault). Try again once no other program holds that file.")
                }
                $what = $wholeRun ? "this $Use run" : "the read of secret '$name'"
                [Console]::Error.WriteLine("Strongbox: $what could not be recorded in reads.log ($fault).")
            }
            $logged = $wholeRun
        }
        $value
    }
}

function ConvertTo-StrongboxBackupKeyBytes {
    # The content of backup-keys.json: a SHA-256 of the protected bytes, then those bytes. Windows opens protected bytes
    # with some of them changed or added, so the hash is what shows any change.
    param([Parameter(Mandatory)][string] $CheckKey, [Parameter(Mandatory)][string] $RecoveryRecipient)
    $json = [ordered]@{ format = 1; checkKey = $CheckKey; recoveryRecipient = $RecoveryRecipient } | ConvertTo-Json -Compress
    $protected = Protect-StrongboxBytes -Bytes $script:StrongboxUtf8.GetBytes($json)
    , [byte[]]([Security.Cryptography.SHA256]::HashData($protected) + $protected)
}

function Read-StrongboxBackupKeys {
    <#
    .SYNOPSIS
        Returns CheckKey, the private restore-check key, and RecoveryRecipient, the public recovery key.
    #>
    $ErrorActionPreference = 'Stop'
    $storeHome = Get-StrongboxHome
    $path = [IO.Path]::Combine($storeHome, 'backup-keys.json')
    try {
        $bytes = Read-StrongboxFile -Path $path
    } catch [IO.DirectoryNotFoundException] {
        throw (New-StrongboxStoreAbsentError -StoreHome $storeHome)
    } catch {
        throw (New-StrongboxError -Id 'StrongboxKeysBlocked' -Category ResourceBusy -Message "The backup keys in '$path' cannot be opened, perhaps because another program is using the file ($($_.Exception.GetBaseException().GetType().Name)). Try again once that program has closed it.")
    }
    if ($null -eq $bytes) {
        throw (New-StrongboxError -Id 'StrongboxKeysAbsent' -Category ResourceUnavailable -Message "There are no backup keys yet, so no backup can be made. Run 'strongbox backup key' in a terminal.")
    }

    $keys = $null
    $hash = [Security.Cryptography.SHA256]::HashSizeInBytes
    if ($bytes.Length -gt $hash) {
        $protected = [byte[]]$bytes[$hash..($bytes.Length - 1)]
        if ([Linq.Enumerable]::SequenceEqual([Security.Cryptography.SHA256]::HashData($protected), [byte[]]$bytes[0..($hash - 1)])) {
            try {
                $opened = [Security.Cryptography.ProtectedData]::Unprotect($protected, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
                $keys = $script:StrongboxValueUtf8.GetString($opened) | ConvertFrom-Json
            } catch { }
        }
    }
    if ($keys.format -ne 1 -or -not $keys.checkKey -or -not $keys.recoveryRecipient) {
        throw (New-StrongboxError -Id 'StrongboxKeysDamaged' -Category InvalidData -Message "The backup keys in '$path' cannot be used: the file is damaged, or it was protected under another Windows account. Until new keys are made with -Replace, no backup can be made. The recovery key you saved still opens the backups you have.")
    }
    [pscustomobject]@{ CheckKey = $keys.checkKey; RecoveryRecipient = $keys.recoveryRecipient }
}
