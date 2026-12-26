#Requires -Version 7.0
<#
.SYNOPSIS
    Moves every secret from a SecretStore vault into the Strongbox store, compares the two, and can bring changes back.
.DESCRIPTION
    Without a mode it moves: it lists the vault, stops before the first write when an entry cannot be moved, writes what
    the new store lacks, reads everything back from disk and compares it with the vault. It never replaces a record.
    Prints names and counts, never a value. Ends with 0 when all is well, else with 1.
.PARAMETER CompareOnly
    Compares names and values, and writes nothing.
.PARAMETER Freeze
    Makes the vault's file read-only and notes when in freeze.json.
.PARAMETER Unfreeze
    Makes it writable again. Only after Windows has restarted: a program whose save was refused may hold a copy of the
    vault without that secret, and would write it at its next save.
.PARAMETER Reverse
    Writes every secret that is new or changed in the store back into the frozen vault, and makes it writable again.
    Under the same restart rule, and only when the file is still read-only or an earlier -Reverse was cut off. Removes
    nothing from the vault. Each run first copies its file into the Strongbox home folder, under a new name.
.PARAMETER ManifestPath
    The 1.0.0 manifest, which holds the purposes. The move and -Reverse need it.
.PARAMETER StoreFile
    The file in which SecretStore keeps all its values.
.PARAMETER WindowsStarted
    When Windows started. Windows is asked when it is not given.
#>
[CmdletBinding(DefaultParameterSetName = 'Move')]
param(
    [Parameter(ParameterSetName = 'CompareOnly')][switch] $CompareOnly,
    [Parameter(ParameterSetName = 'Freeze')][switch] $Freeze,
    [Parameter(ParameterSetName = 'Unfreeze')][switch] $Unfreeze,
    [Parameter(ParameterSetName = 'Reverse')][switch] $Reverse,
    [string] $VaultName = 'Strongbox',
    [string] $ManifestPath,
    [string] $StoreFile = "$env:LOCALAPPDATA\Microsoft\PowerShell\secretmanagement\localstore\storefile",
    [datetime] $WindowsStarted
)
$ErrorActionPreference = 'Stop'
$module = Import-Module ([IO.Path]::Combine($PSScriptRoot, '..', 'Strongbox', 'Strongbox.psd1')) -PassThru -Scope Local
$storeHome = & $module { Get-StrongboxHome }
$freezePath = [IO.Path]::Combine($storeHome, 'freeze.json')

function New-MoveError([string] $Message) {
    & $module { New-StrongboxError -Id 'StrongboxMoveStopped' -Message $args[0] } $Message
}

function Test-SameText([string] $First, [string] $Second) {
    # Ordinal, because -ceq ignores some characters.
    [string]::Equals($First, $Second, [StringComparison]::Ordinal)
}

function New-NameMap {
    # Keys are lower-case stored names. PowerShell's own tables and operators ignore some characters.
    , [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
}

function Get-NamedOwner([string] $Name) {
    if ($Name -match '\A(relay|yardi|tools|personal)\.') { $Matches[1].ToLowerInvariant() }
}

function Read-Manifest {
    # Returns Kept, the rows that stand for a secret by lower-case stored name, and Skipped, the names of the others.
    if (-not $ManifestPath) { throw (New-MoveError 'Give the 1.0.0 manifest with -ManifestPath: it holds the purposes.') }
    $path = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ManifestPath)
    if (-not [IO.File]::Exists($path)) { throw (New-MoveError "There is no manifest at '$path'.") }
    $rows = $null
    try { $rows = ConvertFrom-Json ([IO.File]::ReadAllText($path)) -NoEnumerate -DateKind String } catch { }
    if ($rows -isnot [array] -or @($rows | Where-Object { $_ -isnot [Management.Automation.PSCustomObject] })) {
        throw (New-MoveError "The manifest '$path' cannot be used: it is not a JSON list of entries.")
    }
    $kept = New-NameMap
    $skipped = foreach ($row in $rows) {
        if (-not $row.newName -or $row.status -eq 'remove') { $row.newName ? $row.newName : "$($row.oldName) (no new name)"; continue }
        # As in 1.0.0, a project entry that names no project counts as global.
        $name = $row.scope -eq 'project' -and $row.project ? "$($row.newName)::$($row.project)" : $row.newName
        $key = $name.ToLowerInvariant()
        if (-not $kept.ContainsKey($key)) { $kept[$key] = [pscustomobject]@{ Name = $name; Purpose = '' } }
        if (-not $kept[$key].Purpose) { $kept[$key].Purpose = "$($row.purpose)" }
    }
    [pscustomobject]@{ Kept = $kept; Skipped = @($skipped) }
}

function ConvertTo-UtcTime($Value) {
    # The vault may hand the time out as text or as a date. Returns nothing for anything else.
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $time = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse("$Value", [cultureinfo]::InvariantCulture, 'AssumeUniversal', [ref] $time)) { $time.UtcDateTime }
}

function Read-OldVault {
    # Returns every entry. Problem says why one cannot be moved.
    try { $listed = @(Get-SecretInfo -Vault $VaultName -ErrorAction Stop) }
    catch { throw (New-MoveError "The vault '$VaultName' cannot be listed ($($_.FullyQualifiedErrorId)).") }
    $count = New-NameMap
    foreach ($info in $listed) { $count[$info.Name.ToLowerInvariant()] += 1 }
    foreach ($info in $listed) {
        $metadata = @{}
        if ($info.Metadata) { foreach ($pair in $info.Metadata.GetEnumerator()) { $metadata[$pair.Key] = $pair.Value } }
        $entry = [pscustomobject]@{
            Name     = $info.Name
            Key      = $info.Name.ToLowerInvariant()
            Owner    = $metadata.Owner ? "$($metadata.Owner)" : (Get-NamedOwner $info.Name)
            Changed  = ConvertTo-UtcTime $metadata.LastRotated
            Metadata = $metadata
            Value    = $null
            Problem  = $null
        }
        $entry
        if ($count[$entry.Key] -gt 1) { $entry.Problem = 'another name differs from it only in case'; continue }
        try { $null = & $module { Get-StrongboxRecordPath -Name $args[0] -StoreHome $args[1] } $info.Name $storeHome }
        catch { $entry.Problem = 'the new store refuses this name'; continue }

        # The error is not repeated, in case it quotes the value.
        try { $value = Get-Secret -Name $info.Name -Vault $VaultName -AsPlainText -ErrorAction Stop }
        catch { $entry.Problem = "its value cannot be read ($($_.FullyQualifiedErrorId))"; continue }
        if ($value -isnot [string]) { $entry.Problem = 'its value is not text'; continue }
        if ($value -eq '') { $entry.Problem = 'its value is empty'; continue }
        if (-not (& $module { [string]::Equals($script:StrongboxValueUtf8.GetString($script:StrongboxValueUtf8.GetBytes($args[0])), $args[0], 'Ordinal') } $value)) {
            $entry.Problem = 'its value is not valid Unicode text'
            continue
        }
        $entry.Value = $value
    }
}

function Read-NewStore {
    # Returns Records with their plain values, by lower-case name, and Unusable, the names of those that cannot be read.
    $records = New-NameMap
    $unusable = [Collections.Generic.List[string]]::new()
    $left = [Collections.Generic.List[object]]::new()
    foreach ($record in & $module { Get-StrongboxRecord }) {
        if ($record.Damaged -or $record.Blocked) { $unusable.Add($record.Name) } else { $left.Add($record) }
    }
    $at = 0
    while ($at -lt $left.Count) {
        try {
            # One pipeline is one line in reads.log. It ends at a record that is refused, and the next starts after that one.
            $left.GetRange($at, $left.Count - $at) | & $module { $input | Read-StrongboxValue -Use check } | ForEach-Object {
                $left[$at].Value = $_
                $records[$left[$at].Name.ToLowerInvariant()] = $left[$at]
                $at++
            }
        } catch {
            if ($_.FullyQualifiedErrorId -notmatch '^StrongboxValueLocked|^StrongboxRecordDamaged') { throw }
            $unusable.Add($left[$at].Name)
            $at++
        }
    }
    [pscustomobject]@{ Records = $records; Unusable = $unusable }
}

function Compare-Store([object[]] $Old, $New) {
    # Prints the counts and each difference. Returns the names on each side of it.
    $result = [pscustomobject]@{ Different = @(); OnlyOld = @(); OnlyNew = @(); Unusable = @($New.Unusable) }
    $matching = 0
    $inOld = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $unusableKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($name in $New.Unusable) { $null = $unusableKeys.Add($name.ToLowerInvariant()) }
    foreach ($entry in $Old) {
        $null = $inOld.Add($entry.Key)
        if ($unusableKeys.Contains($entry.Key)) { continue }
        if (-not $New.Records.ContainsKey($entry.Key)) { $result.OnlyOld += $entry.Name }
        elseif (-not $entry.Problem -and (Test-SameText $entry.Value $New.Records[$entry.Key].Value)) { $matching++ }
        else { $result.Different += $entry.Name }
    }
    $result.OnlyNew = @(foreach ($key in $New.Records.Keys) { if (-not $inOld.Contains($key)) { $New.Records[$key].Name } })

    $wrong = $result.Different.Count + $result.OnlyOld.Count + $result.OnlyNew.Count + $result.Unusable.Count
    Write-Host "Old vault: $($Old.Count) secrets. New store: $($New.Records.Count + $New.Unusable.Count) secrets. Matches: $matching. Mismatches: $wrong."
    if ($Old.Count -eq 0) { Write-Host "The vault '$VaultName' lists no secret." }
    foreach ($entry in $Old) { if ($entry.Problem) { Write-Host "In the old vault, '$($entry.Name)' cannot be used: $($entry.Problem)." } }
    foreach ($name in $result.Different) { Write-Host "Value differs: $name" }
    foreach ($name in $result.OnlyOld) { Write-Host "Only in the old vault: $name" }
    foreach ($name in $result.OnlyNew) { Write-Host "Only in the new store: $name" }
    foreach ($name in $result.Unusable) { Write-Host "Cannot be read in the new store: $name" }
    # 1.0.0 drops this line break when it prints a value, and the new store keeps it.
    $ending = New-NameMap
    foreach ($item in @($New.Records.Values) + $Old) { if ("$($item.Value)" -match '[\r\n]\z') { $ending[$item.Name.ToLowerInvariant()] = $item.Name } }
    foreach ($name in $ending.Values) { Write-Host "Note: the value ends in a line break: $name" }
    $result | Add-Member -PassThru IsEqual ($wrong -eq 0 -and $Old.Count -gt 0)
}

function Invoke-Move {
    $manifest = Read-Manifest
    & $module { Initialize-StrongboxStore }
    $old = @(Read-OldVault)
    foreach ($name in $manifest.Skipped) { Write-Host "Skipped in the manifest, as retired: $name" }

    $inVault = New-NameMap
    foreach ($entry in $old) { $inVault[$entry.Key] = $entry }
    $problems = @(
        # SecretStore makes an empty vault, without an error, when its file is gone.
        if ($old.Count -eq 0) { "The vault '$VaultName' lists no secret." }
        foreach ($entry in $old) { if ($entry.Problem) { "'$($entry.Name)': $($entry.Problem)." } }
        foreach ($key in $manifest.Kept.Keys) { if (-not $inVault.ContainsKey($key)) { "'$($manifest.Kept[$key].Name)': the manifest keeps it, and the vault has no value for it." } }
    )
    if ($problems) {
        foreach ($line in $problems) { Write-Host $line }
        throw (New-MoveError "Nothing was moved, because of the $($problems.Count) listed above.")
    }

    $there = New-NameMap
    foreach ($record in & $module { Get-StrongboxRecord }) { $there[$record.Name.ToLowerInvariant()] = $true }
    $moved = 0
    try {
        foreach ($entry in $old) {
            if ($there.ContainsKey($entry.Key)) { continue }
            $record = @{ Name = $entry.Name; Value = $entry.Value; Purpose = "$($manifest.Kept[$entry.Key].Purpose)"; Owner = "$($entry.Owner)" }
            if ($entry.Changed) { $record.Created = $record.Changed = $entry.Changed }
            & $module { param($Record) Save-StrongboxRecord @Record -IfAbsent -NoBackup } $record
            $moved++
        }
    } finally {
        # Also when nothing was written: an earlier run may have been killed before it asked.
        & $module { Request-StrongboxBackup }
    }
    Write-Host "Moved: $moved. Already there: $($old.Count - $moved)."
    (Compare-Store $old (Read-NewStore)).IsEqual
}

function Read-FreezeNote {
    # FrozenAt is null when freeze.json is absent or holds no time. ReverseBegun says that a -Reverse has made the file
    # writable, or was about to, and did not end.
    $note = $null
    try { $note = & $module { Read-StrongboxNoteFile -Path $args[0] -Fields 'frozenAt', 'reverseBegun' } $freezePath }
    catch { if ($_.FullyQualifiedErrorId -notlike 'StrongboxFileDamaged*') { throw } }
    $time = [datetime]::MinValue
    $hasTime = [datetime]::TryParseExact("$($note.frozenAt)", 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind', [ref] $time)
    [pscustomobject]@{ FrozenAt = $hasTime ? $time.ToUniversalTime() : $null; ReverseBegun = [bool] $note.reverseBegun }
}

function Write-FreezeNote([datetime] $FrozenAt, [switch] $ReverseBegun) {
    $note = [ordered]@{ frozenAt = $FrozenAt.ToString('o', [cultureinfo]::InvariantCulture) }
    if ($ReverseBegun) { $note.reverseBegun = [datetime]::UtcNow.ToString('o', [cultureinfo]::InvariantCulture) }
    & $module { Write-StrongboxFile -Path $args[0] -Bytes $script:StrongboxUtf8.GetBytes($args[1]) } $freezePath ($note | ConvertTo-Json)
}

function Get-CopyPath($Note) {
    # Where the first run after a freeze puts its copy.
    if ($Note.FrozenAt) { [IO.Path]::Combine($storeHome, "storefile-$($Note.FrozenAt.ToString('yyyyMMdd-HHmmssfffffff', [cultureinfo]::InvariantCulture))") }
}

function Get-VaultCopy($Note) {
    # Returns the copies since the freeze, oldest first: Path, Number and what each one is. A repeat's name ends in its number.
    $first = Get-CopyPath $Note
    if (-not $first) { return }
    if ([IO.File]::Exists($first)) { [pscustomobject]@{ Path = $first; Number = 1; Is = "The old vault's file as it was before the first write since it was last frozen" } }
    if (-not [IO.Directory]::Exists($storeHome)) { return }
    @(foreach ($path in [IO.Directory]::EnumerateFiles($storeHome, "$([IO.Path]::GetFileName($first))-*")) {
        if ($path.Substring($first.Length) -match '\A-([0-9]{1,9})\z') {
            [pscustomobject]@{ Path = $path; Number = [int] $Matches[1]; Is = "The old vault's file as it was before a repeat of -Reverse" }
        }
    }) | Sort-Object Number
}

function New-VaultCopy([string] $Path) {
    # It gets its name only after it was read back, and never replaces a file.
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $bytes = & $module { Read-StrongboxFile -Path $args[0] } $StoreFile
        if ($null -eq $bytes) { throw (New-MoveError "There is no file '$StoreFile'. Nothing was written to the old vault.") }
        & $module { Write-StrongboxFile -Path $args[0] -Bytes $args[1] } $temporary $bytes
        $copied = & $module { Read-StrongboxFile -Path $args[0] } $temporary
        $now = & $module { Read-StrongboxFile -Path $args[0] } $StoreFile
        if (-not [Linq.Enumerable]::SequenceEqual([byte[]] $copied, [byte[]] $now)) {
            throw (New-MoveError "The copy of the old vault's file does not match it, so nothing was written to the old vault. Close what uses the vault, and run this once more.")
        }
        & $module { param($From, $To) Invoke-StrongboxFileAction { [IO.File]::Move($From, $To) } } $temporary $Path
    } finally {
        # A failed clean-up must not hide the first error.
        try { [IO.File]::Delete($temporary) } catch { }
    }
}

function Write-CutOffLine($Note) {
    # Said before the mark is dropped, because no later run can know it.
    if (-not $Note.ReverseBegun) { return }
    $line = 'An earlier -Reverse was cut off, so the old vault may lack a secret or the notes of one.'
    $copies = @(Get-VaultCopy $Note)
    foreach ($copy in $copies) { $line += " $($copy.Is): $($copy.Path)." }
    if ($copies) { $line += ' Putting a copy back would undo everything saved since it was made.' }
    Write-Host "$line -CompareOnly names each secret that is missing or differs. The new store has the value that -Reverse would have written."
}

function Get-ThawRefusal($Note) {
    # Returns why the file must stay as it is, or nothing.
    if (-not $Note.FrozenAt) { return "Refused: '$freezePath' does not say when the old vault was frozen." }
    $started = $script:PSBoundParameters.ContainsKey('WindowsStarted') ? $WindowsStarted : (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    if ($started.ToUniversalTime() -le $Note.FrozenAt) {
        "Refused: Windows has not restarted since the old vault was frozen at $($Note.FrozenAt.ToString('u')). Choose Restart in Windows, since Shut down may not count."
    }
}

function Test-StoreFileFrozen { [IO.File]::GetAttributes($StoreFile).HasFlag([IO.FileAttributes]::ReadOnly) }

function Set-StoreFileFrozen([bool] $Frozen) {
    $attributes = [IO.File]::GetAttributes($StoreFile)
    $readOnly = [IO.FileAttributes]::ReadOnly
    [IO.File]::SetAttributes($StoreFile, $Frozen ? ($attributes -bor $readOnly) : ($attributes -band -bnot $readOnly))
    # A program that has the vault open reads it anew when the time is new.
    if (-not $Frozen) { [IO.File]::SetLastWriteTimeUtc($StoreFile, [datetime]::UtcNow) }
}

function Invoke-Freeze {
    $isFrozen = Test-StoreFileFrozen
    $note = Read-FreezeNote
    if (-not $isFrozen -or -not $note.FrozenAt) {
        Write-CutOffLine $note
        $null = [IO.Directory]::CreateDirectory($storeHome)
        Write-FreezeNote ([datetime]::UtcNow)
    }
    # Said first, because a repeat after a kill finds the file frozen and cannot know it.
    if (-not $isFrozen) {
        Write-Host "The old vault could be written until now. -Reverse would write the new store's value over each one that differs. Run -CompareOnly, which names them, and save any newer value in the new store before -Reverse."
    }
    Set-StoreFileFrozen $true
    $refused = $false
    try { [IO.File]::Open($StoreFile, 'Open', 'Write', 'ReadWrite').Dispose() }
    catch { $refused = $_.Exception.GetBaseException() -is [UnauthorizedAccessException] }
    if (-not $refused) { throw (New-MoveError "'$StoreFile' is not frozen: Windows does not refuse to open it for writing.") }
    Write-Host "Frozen since $((Read-FreezeNote).FrozenAt.ToString('u'))."
    $true
}

function Invoke-Unfreeze {
    $note = Read-FreezeNote
    $refusal = Get-ThawRefusal $note
    if ($refusal) { throw (New-MoveError $refusal) }
    $wasFrozen = Test-StoreFileFrozen
    # With the mark, -Reverse would write to a file that is writable from here on, over newer values.
    if ($note.ReverseBegun) {
        Write-CutOffLine $note
        Write-FreezeNote $note.FrozenAt
    }
    $done = $false
    try {
        Set-StoreFileFrozen $false
        [IO.File]::Delete($freezePath)
        $done = $true
    } finally {
        # A file that was writable already may hold newer values. Frozen, it would look untouched to -Reverse.
        if (-not $done -and $wasFrozen) { Set-StoreFileFrozen $true }
    }
    Write-Host 'The old vault can be written again.'
    $true
}

function New-OldWrite($Record, $Entry) {
    # Returns what to write for a record. Problems names the notes that SecretStore would refuse.
    $metadata = @{ LastRotated = $Record.Changed.ToString('o', [cultureinfo]::InvariantCulture) }
    if ($Record.Owner) { $metadata.Owner = $Record.Owner }
    $problems = @(
        # Notes that only 1.0.0 knows, such as rotation days, stay.
        foreach ($key in $Entry ? @($Entry.Metadata.Keys) : @()) {
            if ($key -in 'Owner', 'LastRotated') { continue }
            $value = $Entry.Metadata[$key]
            # SecretStore takes a whole number only as int, and hands it out as long.
            if ($value -is [long] -and $value -ge [int]::MinValue -and $value -le [int]::MaxValue) { $value = [int] $value }
            if ($value -is [string] -or $value -is [int] -or $value -is [datetime]) { $metadata[$key] = $value }
            else { "'$($Record.Name)': the old vault would refuse its note '$key', which is not text, a date or a whole number that fits an int." }
        }
    )
    [pscustomobject]@{ Name = $Record.Name; Value = $Record.Value; Metadata = $metadata; Problems = $problems }
}

function Write-OldVault($Write) {
    try { Set-Secret -Name $Write.Name -Secret $Write.Value -Vault $VaultName -Metadata $Write.Metadata -ErrorAction Stop }
    catch { throw (New-MoveError "'$($Write.Name)' could not be written to the old vault ($($_.FullyQualifiedErrorId)). The vault is frozen again. Run this once more.") }
}

function Invoke-Reverse {
    $manifest = Read-Manifest
    $new = Read-NewStore
    if ($new.Unusable.Count) {
        foreach ($name in $new.Unusable) { Write-Host "Cannot be read in the new store: $name" }
        throw (New-MoveError 'Nothing was written to the old vault. Restore these records from a backup, or remove them.')
    }
    $note = Read-FreezeNote
    $copies = @(Get-VaultCopy $note)
    # Said before the vault is read, because a run that was cut off may have left a file that cannot be read.
    foreach ($copy in $copies) { Write-Host "$($copy.Is): $($copy.Path)" }
    $old = @(Read-OldVault)
    $refusal = Get-ThawRefusal $note
    if (-not $refusal -and -not $note.ReverseBegun -and -not (Test-StoreFileFrozen)) {
        $refusal = "Refused: '$StoreFile' is not read-only, so the old vault may hold values that are newer than the freeze."
    }
    if ($refusal) {
        $null = Compare-Store $old $new
        throw (New-MoveError "$refusal Nothing was written to the old vault.")
    }

    $inVault = New-NameMap
    foreach ($entry in $old) { $inVault[$entry.Key] = $entry }
    $writes = @(
        foreach ($key in $new.Records.Keys) {
            $entry = $inVault[$key]
            if ($entry -and -not $entry.Problem -and (Test-SameText $entry.Value $new.Records[$key].Value)) { continue }
            New-OldWrite $new.Records[$key] $entry
        }
    )
    $problems = @(foreach ($write in $writes) { $write.Problems })
    if ($problems) {
        foreach ($line in $problems) { Write-Host $line }
        throw (New-MoveError "Nothing was written to the old vault, because of the $($problems.Count) listed above.")
    }

    # Every run makes one: SecretStore overwrites its file in place, so a write that is cut off can leave it unreadable, and
    # after such a run the file may hold newer values.
    $isRepeat = $copies -or $note.ReverseBegun
    $ownCopy = Get-CopyPath $note
    if ($isRepeat) { $ownCopy += "-$($copies ? $copies[-1].Number + 1 : 2)" }
    # After a run that was cut off the file is writable: a save between the copy and the first write would be in no copy.
    if ($note.ReverseBegun) { Set-StoreFileFrozen $true }
    New-VaultCopy $ownCopy
    Write-Host "The old vault's file as it is before this run writes to it: $ownCopy"
    if ($isRepeat) {
        foreach ($write in $writes) {
            if ($inVault.ContainsKey($write.Name.ToLowerInvariant())) { Write-Host "Differs in the old vault, and is about to be replaced there with the new store's value: $($write.Name)" }
        }
    }
    if ($note.ReverseBegun) {
        # SecretStore replaces an entry in two writes. A kill between them loses the entry with its notes.
        $absent = @(foreach ($write in $writes) { if (-not $inVault.ContainsKey($write.Name.ToLowerInvariant())) { $write.Name } })
        foreach ($name in $absent) { Write-Host "Absent from the old vault after a run that was cut off, so written without any old notes: $name" }
        if ($absent -and $copies) {
            Write-Host "Any of these that the old vault held before has its old notes only in a copy from an earlier run: $($copies.Path -join ', '). Do not put a copy back over the vault's file: that would undo this run and anything saved since."
        }
    }
    Write-Host 'Save nothing in the old vault until this says that it can be written again. If this is cut off, run -Reverse again before anything else: it copies the file, names each value that differs, and writes over it. To keep something saved in between, run -Unfreeze instead.'
    $done = $false
    try {
        Write-FreezeNote $note.FrozenAt -ReverseBegun
        Set-StoreFileFrozen $false
        foreach ($write in $writes) { Write-OldVault $write }
        Write-Host "Written to the old vault: $($writes.Count)."
        $old = @(Read-OldVault)
        $result = Compare-Store $old $new
        if ($result.Different -or $result.OnlyNew) { throw (New-MoveError 'The old vault does not hold what the new store holds. It is frozen again.') }
        [IO.File]::Delete($freezePath)
        $done = $true
        foreach ($entry in $old) { $inVault[$entry.Key] = $entry }
    } finally {
        if (-not $done) {
            Set-StoreFileFrozen $true
            # Without the mark, a file that is made writable from here on is refused. A failure here must not hide the first one.
            try { Write-FreezeNote $note.FrozenAt } catch { }
        }
    }

    foreach ($record in $new.Records.Values) {
        $key = $record.Name.ToLowerInvariant()
        $row = $manifest.Kept[$key]
        if (-not $row) { Write-Host "Not in the manifest: $($record.Name)" }
        elseif (-not (Test-SameText $row.Purpose $record.Purpose)) { Write-Host "Purpose differs from the manifest: $($record.Name)" }
        if (-not (Test-SameText $inVault[$key].Owner $record.Owner)) { Write-Host "Owner differs from the old vault: $($record.Name)" }
    }
    Write-Host 'The old vault can be written again.'
    $true
}

try {
    $good = switch ($PSCmdlet.ParameterSetName) {
        'Move' { Invoke-Move }
        'CompareOnly' { (Compare-Store @(Read-OldVault) (Read-NewStore)).IsEqual }
        'Freeze' { Invoke-Freeze }
        'Unfreeze' { Invoke-Unfreeze }
        'Reverse' { Invoke-Reverse }
    }
} catch {
    $good = $false
    $fault = $_.Exception.GetBaseException()
    # What PowerShell says about a wrong argument can quote it, and it may be a value.
    $isSafe = $fault -is [InvalidOperationException] -or $fault -is [IO.IOException] -or $fault -is [UnauthorizedAccessException]
    Write-Host "Stopped: $($isSafe ? $fault.Message : "$($fault.GetType().Name) in line $($_.InvocationInfo.ScriptLineNumber).")"
}
exit ($good -is [bool] -and $good ? 0 : 1)
