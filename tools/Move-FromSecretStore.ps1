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
    Under the same restart rule. Removes nothing from the vault.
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
    foreach ($entry in $Old) { if ($entry.Problem) { Write-Host "In the old vault, '$($entry.Name)' cannot be used: $($entry.Problem)." } }
    foreach ($name in $result.Different) { Write-Host "Value differs: $name" }
    foreach ($name in $result.OnlyOld) { Write-Host "Only in the old vault: $name" }
    foreach ($name in $result.OnlyNew) { Write-Host "Only in the new store: $name" }
    foreach ($name in $result.Unusable) { Write-Host "Cannot be read in the new store: $name" }
    # 1.0.0 drops this line break when it prints a value, and the new store keeps it.
    $ending = New-NameMap
    foreach ($item in @($New.Records.Values) + $Old) { if ("$($item.Value)" -match '[\r\n]\z') { $ending[$item.Name.ToLowerInvariant()] = $item.Name } }
    foreach ($name in $ending.Values) { Write-Host "Note: the value ends in a line break: $name" }
    $result | Add-Member -PassThru IsEqual ($wrong -eq 0)
}

function Invoke-Move {
    $manifest = Read-Manifest
    & $module { Initialize-StrongboxStore }
    $old = @(Read-OldVault)
    foreach ($name in $manifest.Skipped) { Write-Host "Skipped in the manifest, as retired: $name" }

    $inVault = New-NameMap
    foreach ($entry in $old) { $inVault[$entry.Key] = $entry }
    $problems = @(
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

function Read-FreezeTime {
    # Returns nothing when freeze.json is absent or holds no time.
    $note = $null
    try { $note = & $module { Read-StrongboxNoteFile -Path $args[0] -Fields 'frozenAt' } $freezePath }
    catch { if ($_.FullyQualifiedErrorId -notlike 'StrongboxFileDamaged*') { throw } }
    $time = [datetime]::MinValue
    if ([datetime]::TryParseExact("$($note.frozenAt)", 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind', [ref] $time)) { $time.ToUniversalTime() }
}

function Get-ThawRefusal {
    # Returns why the file must stay frozen, or nothing.
    $frozen = Read-FreezeTime
    if (-not $frozen) { return "Refused: '$freezePath' does not say when the old vault was frozen." }
    $started = $script:PSBoundParameters.ContainsKey('WindowsStarted') ? $WindowsStarted : (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    if ($started.ToUniversalTime() -le $frozen) {
        "Refused: Windows has not restarted since the old vault was frozen at $($frozen.ToString('u')). Choose Restart in Windows, since Shut down may not count."
    }
}

function Set-StoreFileFrozen([bool] $Frozen) {
    $attributes = [IO.File]::GetAttributes($StoreFile)
    $readOnly = [IO.FileAttributes]::ReadOnly
    [IO.File]::SetAttributes($StoreFile, $Frozen ? ($attributes -bor $readOnly) : ($attributes -band -bnot $readOnly))
    # A program that has the vault open reads it anew when the time is new.
    if (-not $Frozen) { [IO.File]::SetLastWriteTimeUtc($StoreFile, [datetime]::UtcNow) }
}

function Invoke-Freeze {
    $isFrozen = [IO.File]::GetAttributes($StoreFile).HasFlag([IO.FileAttributes]::ReadOnly)
    if (-not $isFrozen -or -not (Read-FreezeTime)) {
        $null = [IO.Directory]::CreateDirectory($storeHome)
        & $module {
            $json = [ordered]@{ frozenAt = Get-StrongboxNow } | ConvertTo-Json
            Write-StrongboxFile -Path $args[0] -Bytes $script:StrongboxUtf8.GetBytes($json)
        } $freezePath
    }
    Set-StoreFileFrozen $true
    $refused = $false
    try { [IO.File]::Open($StoreFile, 'Open', 'Write', 'ReadWrite').Dispose() }
    catch { $refused = $_.Exception.GetBaseException() -is [UnauthorizedAccessException] }
    if (-not $refused) { throw (New-MoveError "'$StoreFile' is not frozen: Windows does not refuse to open it for writing.") }
    Write-Host "Frozen since $((Read-FreezeTime).ToString('u'))."
    $true
}

function Invoke-Unfreeze {
    $refusal = Get-ThawRefusal
    if ($refusal) { throw (New-MoveError $refusal) }
    Set-StoreFileFrozen $false
    [IO.File]::Delete($freezePath)
    Write-Host 'The old vault can be written again.'
    $true
}

function Write-OldVault($Record, $Entry) {
    # Notes that only 1.0.0 knows, such as rotation days, stay.
    $metadata = $Entry ? $Entry.Metadata.Clone() : @{}
    $metadata.Remove('Owner')
    if ($Record.Owner) { $metadata.Owner = $Record.Owner }
    $metadata.LastRotated = $Record.Changed.ToString('o', [cultureinfo]::InvariantCulture)
    try { Set-Secret -Name $Record.Name -Secret $Record.Value -Vault $VaultName -Metadata $metadata -ErrorAction Stop }
    catch { throw (New-MoveError "'$($Record.Name)' could not be written to the old vault ($($_.FullyQualifiedErrorId)). The vault is frozen again. Run this once more.") }
}

function Invoke-Reverse {
    $manifest = Read-Manifest
    $new = Read-NewStore
    if ($new.Unusable.Count) {
        foreach ($name in $new.Unusable) { Write-Host "Cannot be read in the new store: $name" }
        throw (New-MoveError 'Nothing was written to the old vault. Restore these records from a backup, or remove them.')
    }
    $old = @(Read-OldVault)
    $refusal = Get-ThawRefusal
    if ($refusal) {
        $null = Compare-Store $old $new
        throw (New-MoveError "$refusal Nothing was written to the old vault.")
    }

    $inVault = New-NameMap
    foreach ($entry in $old) { $inVault[$entry.Key] = $entry }
    $done = $false
    try {
        Set-StoreFileFrozen $false
        $written = 0
        foreach ($key in $new.Records.Keys) {
            $entry = $inVault[$key]
            if ($entry -and -not $entry.Problem -and (Test-SameText $entry.Value $new.Records[$key].Value)) { continue }
            Write-OldVault $new.Records[$key] $entry
            $written++
        }
        Write-Host "Written to the old vault: $written."
        $old = @(Read-OldVault)
        $result = Compare-Store $old $new
        if ($result.Different -or $result.OnlyNew) { throw (New-MoveError 'The old vault does not hold what the new store holds. It is frozen again.') }
        [IO.File]::Delete($freezePath)
        $done = $true
        foreach ($entry in $old) { $inVault[$entry.Key] = $entry }
    } finally { if (-not $done) { Set-StoreFileFrozen $true } }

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
