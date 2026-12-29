# Invoke-StrongboxVaultHelper also starts this file as a script, in a fresh pwsh with a role.
param([string] $HelperRole)

$script:StrongboxLockWait = [timespan]::FromSeconds(60)
$script:StrongboxLockDepth = 0

function Invoke-StrongboxLocked {
    <#
    .SYNOPSIS
        Runs a block while this process alone holds vault.lock.
    .DESCRIPTION
        Callers get the lock in the order they came. A call inside the block of another call runs at
        once. Throws when the lock is not free in time.
    #>
    param([Parameter(Mandatory)][scriptblock] $Do)

    $lock = if ($script:StrongboxLockDepth -eq 0) { Enter-StrongboxVaultLock }
    $script:StrongboxLockDepth++
    try {
        & $Do
    } finally {
        $script:StrongboxLockDepth--
        if ($lock) { $lock.Dispose() }
    }
}

function Enter-StrongboxVaultLock {
    # Each waiting process keeps a ticket file open, and only the oldest ticket tries the lock.
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $lockPath = Get-StrongboxLocalPath -Item 'vault.lock'
    $writePath = Get-StrongboxLocalPath -Item 'vault.write.lock'
    $queue = Get-StrongboxLocalPath -Item 'vault.queue'
    [System.IO.Directory]::CreateDirectory($queue) | Out-Null
    # The timestamp counts from the start of the machine and is the same clock in every process.
    $ticketName = '{0:D19}-{1:n}' -f [System.Diagnostics.Stopwatch]::GetTimestamp(), [guid]::NewGuid()
    $ticketPath = Join-Path $queue $ticketName

    $ticket = $null
    $lock = $null
    $entered = $false
    try {
        while ($true) {
            # On Linux another process can take a ticket for an abandoned one while it is being made.
            if (-not $ticket -or -not [System.IO.File]::Exists($ticketPath)) {
                if ($ticket) { $ticket.Dispose() }
                $ticket = Open-StrongboxFileAlone -Path $ticketPath -Options DeleteOnClose
            }
            if (-not $lock -and $ticket -and (Test-StrongboxFirstInLine -Queue $queue -TicketName $ticketName)) {
                $lock = Open-StrongboxFileAlone -Path $lockPath
            }
            if ($lock) {
                # A helper whose caller died may still be writing.
                $write = Open-StrongboxFileAlone -Path $writePath
                if ($write) {
                    $write.Dispose()
                    $entered = $true
                    return $lock
                }
            }
            if ($clock.Elapsed -ge $script:StrongboxLockWait) {
                throw "The vault is in use by another Strongbox process and was not free within $($script:StrongboxLockWait.TotalSeconds) seconds. Nothing was changed."
            }
            Start-Sleep -Milliseconds 25
        }
    } finally {
        if ($ticket) { $ticket.Dispose() }
        if ($lock -and -not $entered) { $lock.Dispose() }
    }
}

function Open-StrongboxFileAlone {
    # Returns nothing when another process has the file open.
    param(
        [Parameter(Mandatory)][string] $Path,
        [System.IO.FileOptions] $Options = 'None'
    )
    try {
        [System.IO.FileStream]::new($Path, 'OpenOrCreate', 'ReadWrite', 'None', 1, $Options)
    } catch [System.IO.DirectoryNotFoundException] {
        throw
    } catch [System.IO.IOException] {
        return
    }
}

function Test-StrongboxFirstInLine {
    param([Parameter(Mandatory)][string] $Queue, [Parameter(Mandatory)][string] $TicketName)

    foreach ($path in [System.IO.Directory]::GetFiles($Queue)) {
        $other = [System.IO.Path]::GetFileName($path)
        if ($other -notmatch '^(\d{19})-' -or [string]::CompareOrdinal($other, $TicketName) -ge 0) { continue }
        $age = [System.Diagnostics.Stopwatch]::GetElapsedTime([long]$Matches[1])
        try {
            # A ticket that opens belongs to a process that is gone. Closing it deletes it.
            [System.IO.FileStream]::new($path, 'Open', 'ReadWrite', 'None', 1, [System.IO.FileOptions]::DeleteOnClose).Dispose()
        } catch [System.IO.FileNotFoundException], [System.UnauthorizedAccessException] {
            continue
        } catch [System.IO.IOException] {
            # A process that is past its own waiting time is stopped or hangs, and holds nobody up.
            if ($age -le $script:StrongboxLockWait) { return $false }
        }
    }
    return $true
}

function Invoke-StrongboxVaultChange {
    <#
    .SYNOPSIS
        Sets and removes vault items, and throws when one of them does not hold afterwards.
    .DESCRIPTION
        One fresh process writes and a second one reads back, both under the vault lock. Returns the
        names of the changes that were left out because Expected no longer fits.
    .PARAMETER Changes
        Each has Action ('set' or 'remove'), InternalName, Value, Metadata and, when given, Expected:
        the value that must still be there, null for none. A set without Metadata leaves no notes.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Changes)

    $names = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $wanted = @(foreach ($change in $Changes) {
            $fields = @{}
            if ($change -is [System.Collections.IDictionary]) {
                foreach ($key in $change.Keys) { $fields[$key] = $change[$key] }
            } else {
                foreach ($property in $change.PSObject.Properties) { $fields[$property.Name] = $property.Value }
            }
            $name = [string]$fields.InternalName
            if (-not $name) { throw 'A vault change needs an InternalName.' }
            if (-not $names.Add($name)) { throw "'$name' stands twice in one vault change." }
            if ($fields.Action -notin 'set', 'remove') { throw "The vault change of '$name' needs the Action 'set' or 'remove'." }
            if ($fields.Action -eq 'set' -and $fields.Value -isnot [string]) { throw "The vault change of '$name' needs a text as Value." }
            if ($fields.ContainsKey('Expected') -and $null -ne $fields.Expected -and $fields.Expected -isnot [string]) {
                throw "The Expected value of '$name' is not a text."
            }

            # ToString() drops properties that PowerShell hangs on a string and would write as JSON.
            $entry = @{ action = $fields.Action.ToString().ToLowerInvariant(); name = $name }
            if ($entry.action -eq 'set') {
                $entry.value = $fields.Value.ToString()
                $entry.metadata = $fields.Metadata ? $fields.Metadata : @{}
            }
            if ($fields.ContainsKey('Expected')) {
                $entry.expected = if ($null -ne $fields.Expected) { $fields.Expected.ToString() }
            }
            ConvertFrom-StrongboxWire (ConvertTo-StrongboxWire $entry)
        })
    if ($wanted.Count) { Invoke-StrongboxLocked -Do { Save-StrongboxVaultChange -Wanted $wanted } }
}

function Save-StrongboxVaultChange {
    param([Parameter(Mandatory)][object[]] $Wanted)

    $pending = $Wanted
    $runsWithoutProgress = 0
    $again = $false
    for ($run = 1; $pending.Count; $run++) {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $list =($pending.name | ForEach-Object { "'$_'" }) -join ', '
        try {
            $written = Invoke-StrongboxVaultHelper -Role write -Request @{ again = $again; changes = $pending }
            $written.leftOut
            $applied = @($pending | Where-Object { $_.name -notin $written.leftOut })
            if (-not $applied.Count) { return }
            $held = @{}
            foreach ($item in (Invoke-StrongboxVaultHelper -Role read -Request @{ names = @($applied.name) }).items) {
                $held[$item.name] = $item
            }
        } catch {
            $problem = $_.Exception.Message
            # A write that was cut off can leave a store that does not open. Opening it mends it.
            try { Invoke-StrongboxVaultHelper -Role read -Request @{ names = @() } | Out-Null } catch { }
            throw "$list was not saved. $problem"
        }

        $missing = @()
        $told = @(foreach ($change in $applied) {
                $difference = Get-StrongboxChangeDifference -Change $change -Item $held[$change.name]
                if ($difference) { $missing += $change; "'$($change.name)': $difference" }
            }) -join '; '
        Write-Verbose "Save run $run took $($clock.ElapsedMilliseconds) ms: $($told ? $told : 'all held')"
        if ($missing.Count -eq $applied.Count -and ++$runsWithoutProgress -eq 2) {
            $list = ($missing.name | ForEach-Object { "'$_'" }) -join ', '
            throw "$list was not saved. Read back, $told. $(@($written.errors)[0])".TrimEnd()
        }
        $pending = $missing
        $again = $true
    }
}

function Get-StrongboxChangeDifference {
    # Says what the store does not hold as wanted, without any content. Returns nothing when all fits.
    param([Parameter(Mandatory)][hashtable] $Change, [hashtable] $Item)

    if ($Change.action -eq 'remove') {
        if ($Item) { 'it is still there' }
        return
    }
    if (-not $Item) { return 'it is missing' }
    $notes = @(@($Change.metadata.Keys) + @($Item.metadata.Keys) | Sort-Object -Unique | Where-Object {
            -not $Change.metadata.ContainsKey($_) -or -not $Item.metadata.ContainsKey($_) -or
            (ConvertTo-StrongboxStoredNote $Change.metadata[$_]) -cne (ConvertTo-StrongboxStoredNote $Item.metadata[$_])
        })
    $differs = @(
        if (-not (Test-StrongboxSameValue $Item.value $Change.value)) { 'the value differs' }
        if ($notes) { "the notes $($notes -join ', ') differ" }
    )
    if ($differs) { $differs -join ' and ' }
}

function ConvertTo-StrongboxStoredNote($Value) {
    # SecretStore reads its notes with ConvertFrom-Json, which turns a text that looks like a date into
    # a date. That is the same moment, but its text loses the zeros at the end of the seconds.
    ConvertTo-StrongboxWire (ConvertFrom-Json (ConvertTo-StrongboxWire @{ note = $Value })).note
}

function Test-StrongboxSameValue($One, $Other) {
    if ($null -eq $One -or $null -eq $Other) { return $null -eq $One -and $null -eq $Other }
    return $One -is [string] -and $Other -is [string] -and [string]::Equals($One, $Other, [System.StringComparison]::Ordinal)
}

function ConvertTo-StrongboxWire($Object) {
    ConvertTo-Json -InputObject $Object -Compress -Depth 8 -EscapeHandling EscapeNonAscii
}

function ConvertFrom-StrongboxWire([string] $Text) {
    # ConvertFrom-Json turns a text that looks like a date into a date.
    $document = [System.Text.Json.JsonDocument]::Parse($Text)
    try { ConvertFrom-StrongboxWireElement $document.RootElement } finally { $document.Dispose() }
}

function ConvertFrom-StrongboxWireElement([System.Text.Json.JsonElement] $Element) {
    switch ("$($Element.ValueKind)") {
        'Object' {
            $map = @{}
            foreach ($property in $Element.EnumerateObject()) { $map[$property.Name] = ConvertFrom-StrongboxWireElement $property.Value }
            return $map
        }
        'Array' {
            $list = [System.Collections.Generic.List[object]]::new()
            foreach ($entry in $Element.EnumerateArray()) { $list.Add((ConvertFrom-StrongboxWireElement $entry)) }
            return , $list.ToArray()
        }
        'String' { return $Element.GetString() }
        'Number' {
            $whole = 0L
            if (-not $Element.TryGetInt64([ref]$whole)) { return $Element.GetDouble() }
            if ($whole -ge [int]::MinValue -and $whole -le [int]::MaxValue) { return [int]$whole }
            return $whole
        }
        'True' { return $true }
        'False' { return $false }
    }
}

function Invoke-StrongboxVaultHelper {
    # Sends one request to a fresh process and returns its answer. The caller holds the vault lock.
    param(
        [Parameter(Mandatory)][ValidateSet('write', 'read')][string] $Role,
        [Parameter(Mandatory)][hashtable] $Request
    )
    $start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')))
    foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $PSCommandPath, $Role) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.Environment['NO_COLOR'] = '1'
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    $start.StandardInputEncoding = $start.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)

    $process = [System.Diagnostics.Process]::Start($start)
    $errors = $process.StandardError.ReadToEndAsync()
    $ready = $null
    $answer = $null
    try {
        $ready = Read-StrongboxHelperLine -Process $process -Start 'READY'
        if ($null -ne $ready) {
            $process.StandardInput.WriteLine((ConvertTo-StrongboxWire $Request))
            $process.StandardInput.Flush()
            $answer = Read-StrongboxHelperLine -Process $process -Start 'REPLY '
        }
    } catch [System.IO.IOException] {
        # The helper is gone. The missing answer says so below.
        $answer = $null
    } finally {
        try { $process.StandardInput.Dispose() } catch [System.IO.IOException] { }
        $process.StandardOutput.Dispose()
        $process.WaitForExit()
    }

    if ($null -eq $answer) {
        # Before READY the helper has seen no value, so its error text can be shown.
        $why = if ($null -eq $ready) { " $($errors.Result.Trim())" }
        throw "The helper process ended with exit code $($process.ExitCode) and without an answer.$why"
    }
    $reply = ConvertFrom-StrongboxWire $answer
    if ($reply.warning) { Write-Warning $reply.warning }
    if ($reply.error) { throw $reply.error }
    return $reply
}

function Read-StrongboxHelperLine {
    # Skips what PowerShell itself prints. Returns nothing when the process ends first.
    param([Parameter(Mandatory)][System.Diagnostics.Process] $Process, [Parameter(Mandatory)][string] $Start)
    while ($true) {
        $read = $Process.StandardOutput.ReadLineAsync()
        while (-not $read.Wait(200)) { }
        if ($null -eq $read.Result) { return }
        if ($read.Result.StartsWith($Start, [System.StringComparison]::Ordinal)) { return $read.Result.Substring($Start.Length) }
    }
}

function Invoke-StrongboxHelperRole {
    # The helper's side. It answers READY only once it holds the write lock, so a helper whose caller
    # died either holds that lock or gets no request.
    param([Parameter(Mandatory)][ValidateSet('write', 'read')][string] $Role)
    $ErrorActionPreference = 'Stop'

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not ($writeLock = Open-StrongboxFileAlone -Path (Get-StrongboxLocalPath -Item 'vault.write.lock'))) {
        if ($clock.Elapsed -ge $script:StrongboxLockWait) { throw 'Another process is still writing the vault.' }
        Start-Sleep -Milliseconds 25
    }
    try {
        [Console]::Out.WriteLine('READY')
        [Console]::Out.Flush()
        $line = [Console]::In.ReadLine()
        if (-not $line) { return }
        $reply = try {
            try { $request = ConvertFrom-StrongboxWire $line }
            catch { throw 'The request did not reach the helper process whole.' }
            Open-StrongboxStore
            if ($Role -eq 'write') { Write-StrongboxStoreChange -Request $request }
            else { @{ items = @(foreach ($name in $request.names) { Get-StrongboxStoreItem -Name $name }) } }
        } catch {
            @{ error = $_.Exception.GetBaseException().Message }
        }
        if ($script:StrongboxStoreWarning) { $reply.warning = $script:StrongboxStoreWarning }
        [Console]::Out.WriteLine('REPLY ' + (ConvertTo-StrongboxWire $reply))
        [Console]::Out.Flush()
    } finally {
        $writeLock.Dispose()
    }
}

function Write-StrongboxStoreChange {
    param([Parameter(Mandatory)][hashtable] $Request)

    $leftOut = [System.Collections.Generic.List[string]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($change in $Request.changes) {
        try {
            $item = Get-StrongboxStoreItem -Name $change.name
            $itemValue = if ($item) { $item.value }
            if ($change.ContainsKey('expected')) {
                $fits = if ($null -eq $change.expected) { -not $item } else { Test-StrongboxSameValue $itemValue $change.expected }
                # On the second try the first one may have done its part.
                $done = $Request.again -and $(if ($change.action -eq 'remove') { -not $item } else { Test-StrongboxSameValue $itemValue $change.value })
                if (-not $fits -and -not $done) { $leftOut.Add($change.name); continue }
            }
            if ($change.action -eq 'remove') {
                if ($item) { Remove-Secret -Name $change.name -Vault $script:StrongboxVaultName -ErrorAction Stop }
            } else {
                Set-Secret -Name $change.name -Secret $change.value -Vault $script:StrongboxVaultName -ErrorAction Stop
                if ($change.metadata.Count) {
                    Set-SecretInfo -Name $change.name -Vault $script:StrongboxVaultName -Metadata $change.metadata -ErrorAction Stop
                }
            }
        } catch {
            $errors.Add($_.Exception.GetBaseException().Message)
        }
    }
    @{ leftOut = $leftOut.ToArray(); errors = $errors.ToArray() }
}

function Get-StrongboxStoreItem {
    param([Parameter(Mandatory)][string] $Name)

    $info = Get-SecretInfo -Name ([WildcardPattern]::Escape($Name)) -Vault $script:StrongboxVaultName -ErrorAction Stop |
        Where-Object Name -EQ $Name | Select-Object -First 1
    if (-not $info) { return }
    $value = Get-Secret -Name $Name -Vault $script:StrongboxVaultName -AsPlainText -ErrorAction Stop
    $metadata = @{}
    if ($info.Metadata) { foreach ($key in $info.Metadata.Keys) { $metadata[$key] = $info.Metadata[$key] } }
    # A credential or a byte array is no text and equals none.
    @{ name = $Name; value = $value -is [string] ? $value.ToString() : $null; metadata = $metadata }
}

function Get-StrongboxStoreFolder {
    # SecretStore keeps its files in this fixed place.
    if ($IsWindows) {
        Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft' 'PowerShell' 'secretmanagement' 'localstore'
    } else {
        Join-Path $env:HOME '.secretmanagement' 'localstore'
    }
}

$script:StrongboxStoreFiles = 'storefile', 'storeaux'
$script:StrongboxStoreWait = [timespan]::FromSeconds(5)
$script:StrongboxStoreWarning = $null

function Open-StrongboxStore {
    # SecretStore reads its files at the first call and again after each call that failed. Files that
    # opened are copied, so a write that is cut off later loses no earlier item.
    $open = {
        Assert-StrongboxVault
        Get-SecretInfo -Name '*' -Vault $script:StrongboxVaultName -ErrorAction Stop | Out-Null
    }
    # Another program can hold the files or be writing them. Only damage that stays is mended.
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $damagedBefore = $false
    while ($true) {
        try { & $open; break } catch {
            $problem = $_
            $damaged = Test-StrongboxStoreDamage -Exception $problem.Exception
            if ($clock.Elapsed -ge $script:StrongboxStoreWait -and $damaged -eq $damagedBefore) {
                if (-not $damaged -or -not (Restore-StrongboxStoreCopy -Open $open)) { throw $problem }
                break
            }
            $damagedBefore = $damaged
        }
        Start-Sleep -Milliseconds 500
    }
    Save-StrongboxStoreCopy
}

function Test-StrongboxStoreDamage {
    # Whether SecretStore read its files and found them damaged. Any other error, such as a refused
    # password or a vault that is not registered, says nothing about the files.
    param([Parameter(Mandatory)][System.Exception] $Exception)

    for ($cause = $Exception; $cause; $cause = $cause.InnerException) {
        if ($cause.Message -match 'integrity check failed|Unable to read store json') { return $true }
        # What the bytes of a cut-off key file lead to.
        if ($cause -is [System.Security.Cryptography.CryptographicException] -or
            $cause -is [System.ArgumentException] -or $cause -is [System.OverflowException]) { return $true }
        # SecretStore says this of a cut-off file and also of one that another program holds.
        if ($cause.Message -match 'Unable to read from local (store|key) file') { return Test-StrongboxStoreFileFree }
    }
    return $false
}

function Test-StrongboxStoreFileFree {
    $folder = Get-StrongboxStoreFolder
    foreach ($file in $script:StrongboxStoreFiles) {
        try { [System.IO.File]::OpenRead((Join-Path $folder $file)).Dispose() }
        catch [System.IO.FileNotFoundException] { continue }
        catch { return $false }
    }
    return $true
}

function Save-StrongboxStoreCopy {
    $folder = Get-StrongboxStoreFolder
    foreach ($file in $script:StrongboxStoreFiles) {
        Copy-StrongboxStoreFile -From (Join-Path $folder $file) -To (Join-Path $folder "last-good-$file")
    }
}

function Restore-StrongboxStoreCopy {
    # Puts the last good files back and returns whether the store opens with them. Where it does not,
    # the files found are put back. After a repair they are kept as before-repair-*.
    param([Parameter(Mandatory)][scriptblock] $Open)

    $folder = Get-StrongboxStoreFolder
    $stamp = [datetime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
    $files = foreach ($file in $script:StrongboxStoreFiles) {
        @{ now = Join-Path $folder $file; good = Join-Path $folder "last-good-$file"; found = Join-Path $folder "before-repair-$stamp-$file" }
    }
    if ($files | Where-Object { -not [System.IO.File]::Exists($_.good) }) { return $false }

    foreach ($file in $files) {
        $file.wasThere = [System.IO.File]::Exists($file.now)
        if ($file.wasThere) { Copy-StrongboxStoreFile -From $file.now -To $file.found }
    }
    try {
        foreach ($file in $files) { Copy-StrongboxStoreFile -From $file.good -To $file.now }
        & $Open
        $kept = ($files | Where-Object { $_.wasThere } | ForEach-Object { "'$($_.found)'" }) -join ' and '
        $script:StrongboxStoreWarning = 'The secret store was damaged and did not open, so Strongbox put its last good copy back. ' +
            "Items saved since that copy may be missing. The damaged files are kept as $kept."
        return $true
    } catch {
        foreach ($file in $files) {
            if ($file.wasThere) {
                Copy-StrongboxStoreFile -From $file.found -To $file.now
                [System.IO.File]::Delete($file.found)
            }
            else { [System.IO.File]::Delete($file.now) }
        }
        return $false
    }
}

function Copy-StrongboxStoreFile {
    # The new file is whole and on the disk before it takes the name of the old one.
    param([Parameter(Mandatory)][string] $From, [Parameter(Mandatory)][string] $To)

    $new = Join-Path ([System.IO.Path]::GetDirectoryName($To)) "new-$([System.IO.Path]::GetFileName($To))"
    for ($try = 1; ; $try++) {
        try {
            [System.IO.File]::Copy($From, $new, $true)
            $stream = [System.IO.FileStream]::new($new, 'Open', 'ReadWrite', 'None')
            try { $stream.Flush($true) } finally { $stream.Dispose() }
            [System.IO.File]::Move($new, $To, $true)
            # Other processes that have the store open read it again when its write time changes.
            [System.IO.File]::SetLastWriteTimeUtc($To, [datetime]::UtcNow)
            return
        } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            # A reader has the file open for a moment.
            if ($try -eq 8) { throw }
            Start-Sleep -Milliseconds 250
        }
    }
}

if ($HelperRole) {
    Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox.psd1')
    & (Get-Module Strongbox) { param($Role) Invoke-StrongboxHelperRole -Role $Role } $HelperRole
}
