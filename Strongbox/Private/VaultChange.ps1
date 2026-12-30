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
        once. Throws when the lock is not free in time. An error in the block ends the block.
    #>
    param([Parameter(Mandatory)][scriptblock] $Do)
    # A caller that silences errors would otherwise go on past a throw. It is set in each function
    # here whose throw guards something.
    $ErrorActionPreference = 'Stop'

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
    $ErrorActionPreference = 'Stop'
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
    $ErrorActionPreference = 'Stop'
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
        names of the changes that were left out because Expected no longer fits. An error says for
        each name whether it was not saved, was saved without its notes, holds something else now or
        could not be checked, and it names what was left out.
    .PARAMETER Changes
        Each has Action ('set' or 'remove'), InternalName, Value, Metadata and, when given, Expected:
        the value that must still be there, null for none. A set without Metadata leaves no notes.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Changes)
    $ErrorActionPreference = 'Stop'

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
            # Half of a surrogate pair does not come back.
            try { ConvertFrom-StrongboxWire (ConvertTo-StrongboxWire $entry) }
            catch { throw "The name, the value or a note of '$name' is not valid Unicode text. Nothing was changed." }
        })
    if (-not $wanted.Count) { return }
    Invoke-StrongboxLocked -Do {
        $warnings = [ordered]@{}
        try {
            $leftOut = @(Save-StrongboxVaultChange -Wanted $wanted -Warnings $warnings)
        } catch {
            # The error of the save must reach the caller, so no warning may stop it.
            Show-StrongboxStoreWarning -Warnings $warnings -WarningAction ($WarningPreference -in 'Stop', 'Inquire' ? 'Continue' : $WarningPreference)
            throw
        }
        $leftOut
        # A warning that stops the caller is the last it hears, so it tells the outcome too.
        $outcome = if ($WarningPreference -eq 'Stop') {
            $saved = @($wanted.name | Where-Object { $_ -notin $leftOut })
            Get-StrongboxSaveError -Outcomes ($saved ? "$(Join-StrongboxName $saved) was saved" : 'Nothing was changed') -LeftOut $leftOut
        }
        Show-StrongboxStoreWarning -Warnings $warnings -Outcome $outcome
    }
}

function Show-StrongboxStoreWarning {
    # The keys are the warnings, the values their notice files, if any.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary] $Warnings, [string] $Outcome)

    if (-not $Warnings.Count) { return }
    try {
        if ($Outcome) { Write-Warning "$Outcome $(@($Warnings.Keys) -join ' ')" }
        else { foreach ($text in $Warnings.Keys) { Write-Warning $text } }
    } finally {
        foreach ($file in $Warnings.Values | Where-Object { $_ }) {
            # A notice that cannot be deleted now is shown again by the next call.
            try { [System.IO.File]::Delete($file) } catch [System.IO.IOException], [System.UnauthorizedAccessException] { }
        }
    }
}

function Save-StrongboxVaultChange {
    # Fills Warnings with what the helpers warn of.
    param([Parameter(Mandatory)][object[]] $Wanted, [Parameter(Mandatory)][System.Collections.IDictionary] $Warnings)
    $ErrorActionPreference = 'Stop'

    $pending = $Wanted
    $before = $null
    $leftOut = @()
    $outcomes = @()
    $runsWithoutProgress = 0
    for ($run = 1; $pending.Count; $run++) {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $written = Invoke-StrongboxVaultHelper -Role write -Request @{ again = $run -gt 1; changes = $pending } -Warnings $Warnings
        if (-not $written.before) {
            # The helper tells what the store holds before it writes, so this run wrote nothing.
            if (-not $outcomes) { $outcomes = @("$(Join-StrongboxName $pending.name) was not saved") }
            # A helper that died may have left a repair half done. Opening the store finishes it.
            if ($written.died) { Invoke-StrongboxVaultHelper -Role read -Request @{ names = @() } -Warnings $Warnings | Out-Null }
            throw Get-StrongboxSaveError -Outcomes $outcomes -Problems $written.problem -LeftOut $leftOut
        }
        if (-not $before) {
            $before = @{}
            foreach ($item in $written.before.items) { $before[$item.name] = $item }
            $leftOut = @($pending | Where-Object { -not (Test-StrongboxChangeFits -Change $_ -Item $before[$_.name]) } | ForEach-Object { $_.name })
            $pending = @($pending | Where-Object { $_.name -notin $leftOut })
            if (-not $pending.Count) { break }
        }

        $request = @{ names = @($pending.name); emptied = $written.reply ? $written.reply.emptied : 0 }
        $read = Invoke-StrongboxVaultHelper -Role read -Request $request -Warnings $Warnings
        if (-not $read.reply) { $read = Invoke-StrongboxVaultHelper -Role read -Request $request -Warnings $Warnings }
        if (-not $read.reply) {
            throw Get-StrongboxSaveError -Outcomes "$(Join-StrongboxName $pending.name) may have been saved: it could not be checked" -Problems $written.problem, $read.problem -LeftOut $leftOut
        }
        $held = @{}
        foreach ($item in $read.reply.items) { $held[$item.name] = $item }

        $missing = @()
        $outcomes = @(foreach ($change in $pending) {
                $outcome = Get-StrongboxChangeOutcome -Change $change -Item $held[$change.name] -Before $before[$change.name]
                if ($outcome) { $missing += $change; $outcome }
            })
        Write-Verbose "Save run $run took $($clock.ElapsedMilliseconds) ms: $($outcomes ? $outcomes -join '; ' : 'all held')"
        if (-not $missing.Count) { break }
        if (-not $written.reply -or ($missing.Count -eq $pending.Count -and ++$runsWithoutProgress -eq 2)) {
            $problem = $written.reply ? @($written.reply.errors)[0] : $written.problem
            throw Get-StrongboxSaveError -Outcomes $outcomes -Problems $problem -LeftOut $leftOut
        }
        $pending = $missing
    }
    $leftOut
}

function Join-StrongboxName([string[]] $Name) { ($Name | ForEach-Object { "'$_'" }) -join ', ' }

function Get-StrongboxSaveError {
    param([Parameter(Mandatory)][string[]] $Outcomes, [string[]] $Problems, [string[]] $LeftOut)

    $parts = @("$($Outcomes -join '; ').") + @($Problems | Where-Object { $_ } | Select-Object -Unique)
    if ($LeftOut) { $parts += "Left out, because the store no longer held what was expected: $(Join-StrongboxName $LeftOut)." }
    $parts -join ' '
}

function Get-StrongboxChangeOutcome {
    # Says without any content what the store holds instead of the change. Nothing when the change holds.
    param([Parameter(Mandatory)][hashtable] $Change, [hashtable] $Item, [hashtable] $Before)

    $difference = Get-StrongboxChangeDifference -Change $Change -Item $Item
    if (-not $difference) { return }
    $asBefore = if ($Item -and $Before) {
        (Test-StrongboxSameValue $Item.value $Before.value) -and -not (Get-StrongboxNoteDifference $Item.metadata $Before.metadata)
    } else {
        -not $Item -and -not $Before
    }
    if ($asBefore) { return "'$($Change.name)' was not saved: $difference" }
    if ($Change.action -eq 'set' -and $Item -and (Test-StrongboxSameValue $Item.value $Change.value)) {
        return "'$($Change.name)' was saved, but $difference"
    }
    "'$($Change.name)' holds something else now: $difference"
}

function Test-StrongboxChangeFits {
    # Whether the item still is what the change expects.
    param([Parameter(Mandatory)][hashtable] $Change, [hashtable] $Item)

    if (-not $Change.ContainsKey('expected')) { return $true }
    if ($null -eq $Change.expected) { return -not $Item }
    return $Item -and (Test-StrongboxSameValue $Item.value $Change.expected)
}

function Get-StrongboxNoteDifference([hashtable] $One, [hashtable] $Other) {
    # Returns the names of the notes that differ.
    @($One.Keys) + @($Other.Keys) | Sort-Object -Unique | Where-Object {
        -not $One.ContainsKey($_) -or -not $Other.ContainsKey($_) -or
        (ConvertTo-StrongboxStoredNote $One[$_]) -cne (ConvertTo-StrongboxStoredNote $Other[$_])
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
    $notes = @(Get-StrongboxNoteDifference $Change.metadata $Item.metadata)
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
    # Sends one request to a fresh process. The caller holds the vault lock. Returns reply, or problem
    # and died; and for a write before: what the store held, once the helper was about to write.
    param(
        [Parameter(Mandatory)][ValidateSet('write', 'read')][string] $Role,
        [Parameter(Mandatory)][hashtable] $Request,
        # Gets the warnings of the helper, each with its notice file.
        [Parameter(Mandatory)][System.Collections.IDictionary] $Warnings
    )
    $start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')))
    foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $PSCommandPath, $Role) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.Environment['NO_COLOR'] = '1'
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    $start.StandardInputEncoding = $start.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)

    try { $process = [System.Diagnostics.Process]::Start($start) }
    catch { return @{ died = $true; problem = "The helper process did not start. $($_.Exception.GetBaseException().Message)" } }
    $errors = $process.StandardError.ReadToEndAsync()
    $ready = $false
    $result = @{}
    try {
        while ($line = Read-StrongboxHelperLine -Process $process) {
            if ($line.start -eq 'READY') {
                $ready = $true
                $process.StandardInput.WriteLine((ConvertTo-StrongboxWire $Request))
                $process.StandardInput.Flush()
            } elseif ($line.start -eq 'STATE') {
                $result.before = $line.object
            } else {
                $result.reply = $line.object
                break
            }
        }
    } catch [System.IO.IOException] {
        # The helper is gone. The missing answer says so below.
    } finally {
        try { $process.StandardInput.Dispose() } catch [System.IO.IOException] { }
        $process.StandardOutput.Dispose()
        $process.WaitForExit()
    }

    if (-not $result.reply) {
        # Before READY the helper has seen no value, so its error text can be shown.
        $why = if (-not $ready) { " $($errors.Result.Trim())" }
        $result.died = $true
        $result.problem = "The helper process ended with exit code $($process.ExitCode) and without an answer.$why"
        return $result
    }
    foreach ($warning in $result.reply.warnings) { $Warnings[$warning] = $null }
    foreach ($notice in $result.reply.notices) { $Warnings[$notice.text] = $notice.file }
    if ($result.reply.error) {
        $result.problem = $result.reply.error
        $result.reply = $null
    }
    return $result
}

function Read-StrongboxHelperLine {
    # Skips what PowerShell itself prints. Returns nothing when the process ends first, also in the
    # middle of a line.
    param([Parameter(Mandatory)][System.Diagnostics.Process] $Process)
    while ($true) {
        $read = $Process.StandardOutput.ReadLineAsync()
        while (-not $read.Wait(200)) { }
        if ($null -eq $read.Result) { return }
        if ($read.Result -cnotmatch '^(READY|STATE|REPLY) (.*)$') { continue }
        $start, $text = $Matches[1], $Matches[2]
        try { return @{ start = $start; object = ConvertFrom-StrongboxWire $text } } catch { return }
    }
}

function Write-StrongboxHelperLine {
    param([Parameter(Mandatory)][ValidateSet('READY', 'STATE', 'REPLY')][string] $Start, [Parameter(Mandatory)][hashtable] $Object)

    $text = ConvertTo-StrongboxWire $Object
    # The caller must be able to read it. A write starts only after this.
    ConvertFrom-StrongboxWire $text | Out-Null
    [Console]::Out.WriteLine("$Start $text")
    [Console]::Out.Flush()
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
        Write-StrongboxHelperLine -Start READY -Object @{}
        $line = [Console]::In.ReadLine()
        if (-not $line) { return }
        $reply = try {
            try { $request = ConvertFrom-StrongboxWire $line }
            catch { throw 'The request did not reach the helper process whole.' }
            Open-StrongboxStore -Emptied ([int]$request.emptied)
            if ($Role -eq 'write') { Write-StrongboxStoreChange -Request $request }
            else { @{ items = @(foreach ($name in $request.names) { Get-StrongboxStoreItem -Name $name }) } }
        } catch {
            @{ error = $_.Exception.GetBaseException().Message }
        }
        $reply.warnings = $script:StrongboxStoreWarnings.ToArray()
        $reply.notices = @(Read-StrongboxNotice)
        Write-StrongboxHelperLine -Start REPLY -Object $reply
    } finally {
        $writeLock.Dispose()
    }
}

function Write-StrongboxStoreChange {
    param([Parameter(Mandatory)][hashtable] $Request)
    $ErrorActionPreference = 'Stop'

    $countBefore = Get-StrongboxStoreCount
    $removed = 0
    $items = @{}
    foreach ($change in $Request.changes) { $items[$change.name] = Get-StrongboxStoreItem -Name $change.name }
    Write-StrongboxHelperLine -Start STATE -Object @{ items = @($items.Values | Where-Object { $_ }) }

    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($change in $Request.changes) {
        $item = $items[$change.name]
        # In a later run the earlier one may have saved the value without its notes.
        $done = $Request.again -and $change.action -eq 'set' -and $item -and (Test-StrongboxSameValue $item.value $change.value)
        if (-not $done -and -not (Test-StrongboxChangeFits -Change $change -Item $item)) { continue }
        try {
            if ($change.action -eq 'remove') {
                if ($item) {
                    Remove-Secret -Name $change.name -Vault $script:StrongboxVaultName -ErrorAction Stop
                    $removed++
                }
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
    # How many items were removed when these were all there were.
    @{ errors = $errors.ToArray(); emptied = $removed -eq $countBefore ? $removed : 0 }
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

# The key file goes back first. A stop after it leaves a store file that still counts as damaged, or a
# good one that has its key.
$script:StrongboxStoreFiles = 'storeaux', 'storefile'
$script:StrongboxStoreCopyName = 'last-good-copy'
$script:StrongboxStoreWait = [timespan]::FromSeconds(5)
$script:StrongboxStoreWarnings = [System.Collections.Generic.List[string]]::new()

function Open-StrongboxStore {
    # SecretStore reads its files at the first call and again after each call that failed. Files that
    # opened are copied, so a write that is cut off later loses no earlier item. Emptied is the number
    # of items the caller removed on purpose to leave none.
    param([int] $Emptied)
    $ErrorActionPreference = 'Stop'

    $copy = $null
    # Another program can hold the files or be writing them. Only damage that stays is mended.
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $damagedBefore = $false
    while ($true) {
        $missing = $false
        try {
            $copy = Read-StrongboxStoreCopy
            $files = try { Read-StrongboxStoreFiles } catch { $null }
            # SecretStore would make a new and empty store in place of a missing store file.
            $missing = $copy -and $files -and $null -eq $files.storefile
            if ($missing) { throw 'The file of the secret store is missing.' }
            $count = Get-StrongboxStoreCount
            break
        } catch {
            $problem = $_
            $damaged = $missing -or (Test-StrongboxStoreDamage -Exception $problem.Exception)
            if ($clock.Elapsed -ge $script:StrongboxStoreWait -and $damaged -eq $damagedBefore) {
                if (-not $damaged -or -not $copy) { throw $problem }
                if (-not (Test-StrongboxRepairAllowed -Copy $copy)) {
                    throw (New-StrongboxLockedError 'Its files are damaged or gone, and the password this device keeps is not proven to fit the last good copy.')
                }
                if (-not (Restore-StrongboxStoreCopy -Copy $copy)) { throw $problem }
                # The copy that was put back is still the last good one.
                return
            }
            $damagedBefore = $damaged
        }
        Start-Sleep -Milliseconds 500
    }
    try {
        if ($copy -and $copy.count -and -not $count -and $copy.count -ne $Emptied) { Move-StrongboxStoreCopy -Copy $copy }
        Save-StrongboxStoreCopy -Opened $files -Count $count -Copy $copy
    } catch {
        $script:StrongboxStoreWarnings.Add("Strongbox could not renew its last good copy of the secret store. $($_.Exception.GetBaseException().Message)")
    }
}

function Get-StrongboxStoreCount {
    Assert-StrongboxVault
    @(Get-SecretInfo -Name '*' -Vault $script:StrongboxVaultName -ErrorAction Stop).Count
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
        # SecretStore says this of a cut-off or missing file and also of one that another program holds.
        if ($cause.Message -match 'Unable to read from local (store|key) file') {
            try { Read-StrongboxStoreFiles | Out-Null; return $true } catch { return $false }
        }
    }
    return $false
}

function Read-StrongboxStoreFiles {
    # Returns the bytes of both files, null for a missing one. Throws when another program holds one.
    $folder = Get-StrongboxStoreFolder
    $files = @{}
    foreach ($file in $script:StrongboxStoreFiles) {
        try { $files[$file] = [System.IO.File]::ReadAllBytes((Join-Path $folder $file)) }
        catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] { $files[$file] = $null }
    }
    $files
}

function Test-StrongboxSameStoreFiles([hashtable] $One, [hashtable] $Other) {
    foreach ($file in $script:StrongboxStoreFiles) {
        if ($null -eq $One[$file] -or $null -eq $Other[$file]) { return $false }
        if ([Convert]::ToBase64String($One[$file]) -cne [Convert]::ToBase64String($Other[$file])) { return $false }
    }
    return $true
}

function Read-StrongboxStoreCopy {
    # Returns the last good copy, or nothing when there is none that can be used.
    $path = Join-Path (Get-StrongboxStoreFolder) $script:StrongboxStoreCopyName
    if (-not [System.IO.File]::Exists($path)) { return }
    $text = [System.IO.File]::ReadAllText($path)
    try {
        $kept = ConvertFrom-StrongboxWire $text
        if ($kept.format -ne 1) { return }
        @{
            count     = [int]$kept.count
            storefile = [Convert]::FromBase64String($kept.storefile)
            storeaux  = [Convert]::FromBase64String($kept.storeaux)
        }
    } catch {
        return
    }
}

function Save-StrongboxStoreCopy {
    # Both files and the number of items go into one file, so a copy never mixes two states.
    param([AllowNull()][hashtable] $Opened, [Parameter(Mandatory)][int] $Count, [AllowNull()][hashtable] $Copy)

    if (-not $Opened) { return }
    $files = Read-StrongboxStoreFiles
    if ($null -eq $files.storefile -or $null -eq $files.storeaux) { return }
    # Files that another program changed since then are not known to open. A store that was not there
    # yet was made by the opening.
    if ($null -ne $Opened.storefile -and -not (Test-StrongboxSameStoreFiles $Opened $files)) { return }
    if ($Copy -and $Copy.count -eq $Count -and (Test-StrongboxSameStoreFiles $Copy $files)) { return }
    $text = ConvertTo-StrongboxWire ([ordered]@{
            format    = 1
            count     = $Count
            storefile = [Convert]::ToBase64String($files.storefile)
            storeaux  = [Convert]::ToBase64String($files.storeaux)
        })
    Write-StrongboxStoreFile -Name $script:StrongboxStoreCopyName -Bytes ([System.Text.Encoding]::UTF8.GetBytes($text))
}

function Move-StrongboxStoreCopy {
    # For a store without items while the copy has some: keeps the copy as the two files it was made of.
    param([Parameter(Mandatory)][hashtable] $Copy)

    $folder = Get-StrongboxStoreFolder
    $stamp = [datetime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
    foreach ($file in $script:StrongboxStoreFiles) { Write-StrongboxStoreFile -Name "kept-$stamp-$file" -Bytes $Copy[$file] }
    Save-StrongboxNotice -Stamp $stamp -Text ("The secret store has no items, while Strongbox's last good copy of it had $($Copy.count). " +
        "That copy is kept as '$(Join-Path $folder "kept-$stamp-storefile")' and '$(Join-Path $folder "kept-$stamp-storeaux")'.") | Out-Null
    [System.IO.File]::Delete((Join-Path $folder $script:StrongboxStoreCopyName))
}

function Restore-StrongboxStoreCopy {
    # Puts the last good files back and returns whether the store opens with them. Where it does not,
    # the files found are put back. After a repair they are kept as before-repair-*.
    param([Parameter(Mandatory)][hashtable] $Copy)

    $folder = Get-StrongboxStoreFolder
    $stamp = [datetime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
    $found = Read-StrongboxStoreFiles
    $kept = @(foreach ($file in $script:StrongboxStoreFiles) {
            if ($null -eq $found[$file]) { continue }
            Write-StrongboxStoreFile -Name "before-repair-$stamp-$file" -Bytes $found[$file]
            Join-Path $folder "before-repair-$stamp-$file"
        })
    $text = 'The secret store was damaged or its file was missing, so Strongbox put its last good copy back. ' +
        'Items saved since that copy may be missing.'
    if ($kept) { $text += " The files found are kept as $(Join-StrongboxName $kept)." }
    $notice = Save-StrongboxNotice -Stamp $stamp -Text $text
    try {
        foreach ($file in $script:StrongboxStoreFiles) { Write-StrongboxStoreFile -Name $file -Bytes $Copy[$file] }
        Get-StrongboxStoreCount | Out-Null
        return $true
    } catch {
        [System.IO.File]::Delete($notice)
        foreach ($file in $script:StrongboxStoreFiles) {
            if ($null -ne $found[$file]) { Write-StrongboxStoreFile -Name $file -Bytes $found[$file] }
            else { [System.IO.File]::Delete((Join-Path $folder $file)) }
        }
        foreach ($path in $kept) { [System.IO.File]::Delete($path) }
        return $false
    }
}

function Save-StrongboxNotice {
    # A warning that waits on the disk until a caller has shown it, so it outlives this process.
    param([Parameter(Mandatory)][string] $Stamp, [Parameter(Mandatory)][string] $Text)

    Write-StrongboxStoreFile -Name "notice-$Stamp" -Bytes ([System.Text.Encoding]::UTF8.GetBytes($Text))
    Join-Path (Get-StrongboxStoreFolder) "notice-$Stamp"
}

function Read-StrongboxNotice {
    $folder = Get-StrongboxStoreFolder
    if (-not [System.IO.Directory]::Exists($folder)) { return }
    foreach ($path in [System.IO.Directory]::GetFiles($folder, 'notice-*') | Sort-Object) {
        # One that cannot be read now waits for the next call.
        try { @{ file = $path; text = [System.IO.File]::ReadAllText($path) } } catch { continue }
    }
}

function Write-StrongboxStoreFile {
    # The new file is whole and on the disk before it takes the name of the old one.
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)
    $ErrorActionPreference = 'Stop'

    $folder = Get-StrongboxStoreFolder
    $path = Join-Path $folder $Name
    $new = Join-Path $folder "new-$Name"
    $options = [System.IO.FileStreamOptions]::new()
    $options.Mode = 'CreateNew'
    $options.Access = 'Write'
    $options.Share = 'None'
    # The key file is among them.
    if (-not $IsWindows) { $options.UnixCreateMode = 'UserRead, UserWrite' }
    for ($try = 1; ; $try++) {
        try {
            [System.IO.File]::Delete($new)
            $stream = [System.IO.FileStream]::new($new, $options)
            try {
                $stream.Write($Bytes, 0, $Bytes.Length)
                $stream.Flush($true)
            } finally {
                $stream.Dispose()
            }
            [System.IO.File]::Move($new, $path, $true)
            # Other processes that have the store open read it again when its write time changes.
            [System.IO.File]::SetLastWriteTimeUtc($path, [datetime]::UtcNow)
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
