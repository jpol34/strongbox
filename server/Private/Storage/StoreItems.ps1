# Items, their history, open conflicts and the room of each device.

$script:StrongboxSyncPageBytes = 1000000
$script:StrongboxSyncEnvelopeColumns = 'item_id, revision, key_epoch, key_hash, nonce, tag, ciphertext, signature, device_id, updated_at, bytes'
$script:StrongboxSyncEnvelopeValues = '@item_id, @revision, @key_epoch, @key_hash, @nonce, @tag, @ciphertext, @signature, @device_id, @updated_at, @bytes'

function Save-StrongboxSyncRevision {
    <#
    .SYNOPSIS
        Makes an envelope the current one of its item when the stored revision is the expected one.
    .DESCRIPTION
        Returns Result (stored, no-member, conflict or no-room), UpdatedAt and, for a conflict, Stored:
        the envelope that is there, or null where there is none.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $DeviceId,
        [Parameter(Mandatory)][object] $Envelope,
        [Parameter(Mandatory)][long] $ExpectedRevision,
        [object[]] $AlsoKeep,
        [Parameter(Mandatory)][datetime] $Now,
        [Parameter(Mandatory)][long] $RoomBytes,
        [Parameter(Mandatory)][long] $RoomItems
    )
    $updatedAt = ConvertTo-StrongboxSyncTime $Now
    $row = ConvertTo-StrongboxSyncRow -Envelope $Envelope -DeviceId $DeviceId -UpdatedAt $updatedAt
    # Taking one away cannot leave the 64 bits, adding one can.
    if ($row.revision -lt 1 -or $row.revision - 1 -ne $ExpectedRevision) {
        throw "Revision $($row.revision) is not one above $ExpectedRevision."
    }
    $kept = @(foreach ($one in $AlsoKeep) { ConvertTo-StrongboxSyncRow -Envelope $one -DeviceId $DeviceId -UpdatedAt $updatedAt -KeptOf $row.item_id })

    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        if (-not (Test-StrongboxSyncMember -Connection $Connection -DeviceId $DeviceId)) { return [pscustomobject]@{ Result = 'no-member'; UpdatedAt = $null; Stored = $null } }
        $stored = Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT * FROM items WHERE item_id = @item_id' -SqlParameters @{ item_id = $row.item_id }
        $revision = $stored ? [long]$stored.revision : 0L
        if ($revision -ne $ExpectedRevision) {
            return [pscustomobject]@{ Result = 'conflict'; UpdatedAt = $null; Stored = $stored ? (ConvertFrom-StrongboxSyncRow $stored) : $null }
        }
        $bytes = [long]($kept + $row | ForEach-Object { $_.bytes } | Measure-Object -Sum).Sum
        $newItems = $stored ? 0 : 1
        if (-not (Add-StrongboxSyncRoom -Connection $Connection -DeviceId $DeviceId -Bytes $bytes -NewItems $newItems -RoomBytes $RoomBytes -RoomItems $RoomItems)) {
            return [pscustomobject]@{ Result = 'no-room'; UpdatedAt = $null; Stored = $null }
        }
        foreach ($one in $kept + $row) { Add-StrongboxSyncEntry -Connection $Connection -Row $one | Out-Null }
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $row -Query `
            "INSERT OR REPLACE INTO items ($script:StrongboxSyncEnvelopeColumns) VALUES ($script:StrongboxSyncEnvelopeValues)"
        [pscustomobject]@{ Result = 'stored'; UpdatedAt = $updatedAt; Stored = $null }
    }
}

function Add-StrongboxSyncKept {
    <#
    .SYNOPSIS
        Adds kept envelopes to the history of an item. Returns Result (stored, no-member or no-room) and Entries.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $DeviceId,
        [Parameter(Mandatory)][string] $ItemId,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Envelopes,
        [Parameter(Mandatory)][datetime] $Now,
        [Parameter(Mandatory)][long] $RoomBytes
    )
    $updatedAt = ConvertTo-StrongboxSyncTime $Now
    $rows = @(foreach ($one in $Envelopes) { ConvertTo-StrongboxSyncRow -Envelope $one -DeviceId $DeviceId -UpdatedAt $updatedAt -KeptOf $ItemId })
    $bytes = [long]($rows | ForEach-Object { $_.bytes } | Measure-Object -Sum).Sum

    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        if (-not (Test-StrongboxSyncMember -Connection $Connection -DeviceId $DeviceId)) { return [pscustomobject]@{ Result = 'no-member'; Entries = [long[]]@() } }
        if (-not (Add-StrongboxSyncRoom -Connection $Connection -DeviceId $DeviceId -Bytes $bytes -RoomBytes $RoomBytes)) {
            return [pscustomobject]@{ Result = 'no-room'; Entries = [long[]]@() }
        }
        $entries = [long[]]@(foreach ($row in $rows) { Add-StrongboxSyncEntry -Connection $Connection -Row $row })
        [pscustomobject]@{ Result = 'stored'; Entries = $entries }
    }
}

function Save-StrongboxSyncConflict {
    <#
    .SYNOPSIS
        Stores a device's open conflict of an item in place of its last one. Returns Result (stored,
        no-member or no-room).
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $DeviceId,
        [Parameter(Mandatory)][object] $Envelope,
        [Parameter(Mandatory)][datetime] $Now,
        [Parameter(Mandatory)][long] $RoomBytes
    )
    $row = ConvertTo-StrongboxSyncRow -Envelope $Envelope -DeviceId $DeviceId -UpdatedAt (ConvertTo-StrongboxSyncTime $Now) -KeptOf $Envelope.itemId

    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        if (-not (Test-StrongboxSyncMember -Connection $Connection -DeviceId $DeviceId)) { return [pscustomobject]@{ Result = 'no-member' } }
        $last = Get-StrongboxSyncConflictSize -Connection $Connection -DeviceId $DeviceId -ItemId $row.item_id
        if (-not (Add-StrongboxSyncRoom -Connection $Connection -DeviceId $DeviceId -Bytes ($row.bytes - $last) -RoomBytes $RoomBytes)) {
            return [pscustomobject]@{ Result = 'no-room' }
        }
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $row -Query `
            "INSERT OR REPLACE INTO conflicts ($script:StrongboxSyncEnvelopeColumns) VALUES ($script:StrongboxSyncEnvelopeValues)"
        [pscustomobject]@{ Result = 'stored' }
    }
}

function Remove-StrongboxSyncConflict {
    <#
    .SYNOPSIS
        Clears a device's own open conflict of an item, if there is one, and gives its room back.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $DeviceId,
        [Parameter(Mandatory)][string] $ItemId
    )
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        $which = @{ item_id = $ItemId; device_id = $DeviceId }
        $last = Get-StrongboxSyncConflictSize -Connection $Connection -DeviceId $DeviceId -ItemId $ItemId
        if ($last -eq 0) { return }
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $which -Query 'DELETE FROM conflicts WHERE item_id = @item_id AND device_id = @device_id'
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{ device_id = $DeviceId; bytes = $last } -Query `
            'UPDATE room SET bytes = bytes - @bytes WHERE device_id = @device_id'
    }
}

function Get-StrongboxSyncPage {
    <#
    .SYNOPSIS
        Returns one page of the items, of an item's history or of the open conflicts of all members.
    .DESCRIPTION
        Returns Entries, each in the shape that docs/SYNC-API.md gives it, and Next, which is null on
        the last page. A page ends with the entry that brings it to 1,000,000 bytes. Returns null for
        an -After that no page gave.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][ValidateSet('items', 'history', 'conflicts')][string] $Kind,
        [string] $ItemId,
        # Without a type, because [string] would turn null into an empty text.
        $After
    )
    switch ($Kind) {
        'items' {
            $form = '^(?<item_id>[0-9a-f]{64})\z'
            $from = @{ item_id = '' }
            $where = 'items WHERE item_id > @item_id ORDER BY item_id'
        }
        'history' {
            if (-not $ItemId) { throw 'A page of the history needs an item.' }
            $form = '^(?<entry>[1-9][0-9]{0,18})\z'
            $from = @{ entry = 0L; item_id = $ItemId }
            $where = 'history WHERE item_id = @item_id AND entry > @entry ORDER BY entry'
        }
        'conflicts' {
            $form = '^(?<item_id>[0-9a-f]{64})\.(?<device_id>[0-9a-f]{32})\z'
            $from = @{ item_id = ''; device_id = '' }
            $where = 'conflicts WHERE (item_id, device_id) > (@item_id, @device_id) AND device_id IN (SELECT device_id FROM members) ORDER BY item_id, device_id'
        }
    }
    if ($null -ne $After) {
        $parts = [regex]::Match($After, $form)
        if (-not $parts.Success) { return $null }
        foreach ($name in @($from.Keys)) {
            if (-not $parts.Groups[$name].Success) { continue }
            $from[$name] = $parts.Groups[$name].Value
        }
        if ($Kind -eq 'history') {
            $entry = 0L
            if (-not [long]::TryParse($from.entry, [ref]$entry)) { return $null }
            $from.entry = $entry
        }
    }

    Invoke-StrongboxSyncTransaction -DbPath $DbPath -ReadOnly -Do {
        param($Connection)
        $few = 16
        $entries = [System.Collections.Generic.List[object]]::new()
        $size = 0
        $next = $null
        $last = $null
        do {
            $rows = @(Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $from -Query "SELECT * FROM $where LIMIT $few")
            foreach ($row in $rows) {
                if ($size -ge $script:StrongboxSyncPageBytes) { $next = $last; break }
                $envelope = ConvertFrom-StrongboxSyncRow $row
                switch ($Kind) {
                    'items' {
                        $entries.Add($envelope)
                        $around = ''
                        $last = $from.item_id = $row.item_id
                    }
                    'history' {
                        $from.entry = [long]$row.entry
                        $entries.Add([pscustomobject][ordered]@{ entry = $from.entry; envelope = $envelope })
                        $around = '{"entry":' + $row.entry + ',"envelope":}'
                        $last = $row.entry
                    }
                    'conflicts' {
                        $from.item_id = $row.item_id
                        $from.device_id = $row.device_id
                        $entries.Add([pscustomobject][ordered]@{ itemId = $row.item_id; deviceId = $row.device_id; envelope = $envelope })
                        $around = '{"itemId":"' + $row.item_id + '","deviceId":"' + $row.device_id + '","envelope":}'
                        $last = $row.item_id + '.' + $row.device_id
                    }
                }
                $size += [long]$row.bytes + $around.Length + 1
            }
        } while ($null -eq $next -and $rows.Count -eq $few)
        [pscustomobject]@{ Entries = $entries.ToArray(); Next = $next }
    }
}

function Get-StrongboxSyncRoom {
    <#
    .SYNOPSIS
        Returns how much of its room a device has used: Bytes and NewItems.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $DeviceId
    )
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -ReadOnly -Do {
        param($Connection)
        Read-StrongboxSyncRoom -Connection $Connection -DeviceId $DeviceId
    }
}

function Read-StrongboxSyncRoom {
    param($Connection, [string] $DeviceId)
    $row = Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT bytes, new_items FROM room WHERE device_id = @device_id' -SqlParameters @{ device_id = $DeviceId }
    [pscustomobject]@{ Bytes = [long]$row.bytes; NewItems = [long]$row.new_items }
}

function Add-StrongboxSyncRoom {
    # Takes room for a device, or returns false and takes none when it has too little. Only a request that
    # adds to a number can meet its limit, because an operator can lower a limit below what is used.
    param($Connection, [string] $DeviceId, [long] $Bytes, [long] $NewItems = 0, [long] $RoomBytes, [long] $RoomItems = [long]::MaxValue)
    $used = Read-StrongboxSyncRoom -Connection $Connection -DeviceId $DeviceId
    if (($Bytes -gt 0 -and $used.Bytes + $Bytes -gt $RoomBytes) -or ($NewItems -gt 0 -and $used.NewItems + $NewItems -gt $RoomItems)) { return $false }
    Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{ device_id = $DeviceId; bytes = $Bytes; new_items = $NewItems } -Query @'
INSERT INTO room (device_id, bytes, new_items) VALUES (@device_id, @bytes, @new_items)
ON CONFLICT (device_id) DO UPDATE SET bytes = bytes + excluded.bytes, new_items = new_items + excluded.new_items
'@
    $true
}

function Get-StrongboxSyncConflictSize {
    param($Connection, [string] $DeviceId, [string] $ItemId)
    [long](Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{ item_id = $ItemId; device_id = $DeviceId } -Query `
        'SELECT bytes FROM conflicts WHERE item_id = @item_id AND device_id = @device_id').bytes
}

function Add-StrongboxSyncEntry {
    # Returns the number of the new entry.
    param($Connection, [hashtable] $Row)
    [long](Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $Row -Query `
        "INSERT INTO history ($script:StrongboxSyncEnvelopeColumns) VALUES ($script:StrongboxSyncEnvelopeValues) RETURNING entry").entry
}

function ConvertTo-StrongboxSyncRow {
    <#
    .SYNOPSIS
        Turns an envelope into the columns of a row, with the device and the time the server gives it.
    .PARAMETER KeptOf
        The item that a kept envelope or a conflict envelope has to belong to. Its revision has to be 0.
    #>
    param([object] $Envelope, [string] $DeviceId, [string] $UpdatedAt, [string] $KeptOf)
    foreach ($name in 'revision', 'keyEpoch') {
        # A cast would round a number that JSON gave with a point, or read a text as a number.
        if ($Envelope.$name -isnot [long] -and $Envelope.$name -isnot [int]) { throw "The $name of an envelope is no 64-bit number." }
    }
    if ($PSBoundParameters.ContainsKey('KeptOf')) {
        if ($Envelope.revision -ne 0) { throw 'An envelope that is only kept has revision 0.' }
        if (-not [string]::Equals($Envelope.itemId, $KeptOf)) { throw 'An envelope belongs to another item.' }
    }
    $row = @{
        item_id    = $Envelope.itemId
        revision   = [long]$Envelope.revision
        key_epoch  = [long]$Envelope.keyEpoch
        key_hash   = $Envelope.keyHash
        nonce      = $Envelope.nonce
        tag        = $Envelope.tag
        ciphertext = $Envelope.ciphertext
        signature  = $Envelope.signature
        device_id  = $DeviceId
        updated_at = $UpdatedAt
    }
    $row.bytes = [long][System.Text.Encoding]::UTF8.GetByteCount((ConvertTo-Json -InputObject (ConvertFrom-StrongboxSyncRow $row) -Compress))
    $row
}

function ConvertFrom-StrongboxSyncRow {
    # The wrapper gives every column as text.
    param([object] $Row)
    [pscustomobject][ordered]@{
        itemId     = $Row.item_id
        revision   = [long]$Row.revision
        keyEpoch   = [long]$Row.key_epoch
        keyHash    = $Row.key_hash
        nonce      = $Row.nonce
        tag        = $Row.tag
        ciphertext = $Row.ciphertext
        signature  = $Row.signature
        deviceId   = $Row.device_id
        updatedAt  = $Row.updated_at
    }
}
