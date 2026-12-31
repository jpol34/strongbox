# The list and its members, stops, invites, joins, health reports and failed sign-ins.

$script:StrongboxSyncInviteMinutes = 10
$script:StrongboxSyncLiveInvites = 10
$script:StrongboxSyncFailures = 10
$script:StrongboxSyncFailureMinutes = 10
$script:StrongboxSyncAddresses = 1000

function Save-StrongboxSyncFirstList {
    <#
    .SYNOPSIS
        Stores the first list. Returns Result: stored, or conflict as soon as there is a list.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][byte[]] $List,
        [Parameter(Mandatory)][string] $Signature,
        [Parameter(Mandatory)][string] $ListHash,
        [Parameter(Mandatory)][long] $Version,
        [Parameter(Mandatory)][object[]] $Members
    )
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        if (Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT id FROM list') { return [pscustomobject]@{ Result = 'conflict' } }
        Set-StrongboxSyncList -Connection $Connection -List $List -Signature $Signature -ListHash $ListHash -Version $Version -Members $Members
        [pscustomobject]@{ Result = 'stored' }
    }
}

function Save-StrongboxSyncNextList {
    <#
    .SYNOPSIS
        Makes a list the one that counts when it is greater, and ends what it ends.
    .DESCRIPTION
        These are the points 4 to 6 of "PUT /v2/list" in docs/SYNC-API.md. Returns Result: stored,
        unchanged for the list that counts already, or conflict. Throws when there is no list yet.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][byte[]] $List,
        [Parameter(Mandatory)][string] $Signature,
        [Parameter(Mandatory)][string] $ListHash,
        [Parameter(Mandatory)][long] $Version,
        [Parameter(Mandatory)][object[]] $Members,
        # Without a type, because [string] would turn null into an empty text.
        $MadeFrom
    )
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        $held = Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT list_hash, version FROM list'
        if (-not $held) { throw 'There is no list yet.' }
        if ([string]::Equals($ListHash, $held.list_hash)) { return [pscustomobject]@{ Result = 'unchanged' } }
        if ($null -ne $MadeFrom -and -not [string]::Equals($MadeFrom, $held.list_hash)) { return [pscustomobject]@{ Result = 'conflict' } }
        $heldVersion = [long]$held.version
        if ($Version -lt $heldVersion -or ($Version -eq $heldVersion -and [string]::CompareOrdinal($ListHash, $held.list_hash) -lt 0)) {
            return [pscustomobject]@{ Result = 'conflict' }
        }

        Set-StrongboxSyncList -Connection $Connection -List $List -Signature $Signature -ListHash $ListHash -Version $Version -Members $Members
        $columns = $script:StrongboxSyncEnvelopeColumns
        foreach ($query in @(
                'DELETE FROM stops WHERE device_id NOT IN (SELECT device_id FROM members) OR stopped_by NOT IN (SELECT device_id FROM members)'
                'DELETE FROM health WHERE device_id NOT IN (SELECT device_id FROM members)'
                "INSERT INTO history ($columns) SELECT $columns FROM conflicts WHERE device_id NOT IN (SELECT device_id FROM members) ORDER BY item_id, device_id"
                'DELETE FROM conflicts WHERE device_id NOT IN (SELECT device_id FROM members)'
                'DELETE FROM invites WHERE device_id NOT IN (SELECT device_id FROM members)'
                'DELETE FROM joins WHERE invite_id NOT IN (SELECT invite_id FROM invites)'
            )) { Invoke-SqliteQuery -SQLiteConnection $Connection -Query $query }
        [pscustomobject]@{ Result = 'stored' }
    }
}

function Set-StrongboxSyncList {
    param($Connection, [byte[]] $List, [string] $Signature, [string] $ListHash, [long] $Version, [object[]] $Members)
    # The wrapper binds texts and whole numbers only.
    Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{
        list = [Convert]::ToBase64String($List); signature = $Signature; list_hash = $ListHash; version = $Version
    } -Query 'INSERT OR REPLACE INTO list (id, list, signature, list_hash, version) VALUES (1, @list, @signature, @list_hash, @version)'
    Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'DELETE FROM members'
    foreach ($member in $Members) {
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{ device_id = $member.deviceId; token_hash = $member.tokenHash } -Query `
            'INSERT INTO members (device_id, token_hash) VALUES (@device_id, @token_hash)'
    }
}

function Test-StrongboxSyncMember {
    # A list can remove a device after its token was checked, so each write of a device asks this inside
    # its transaction. Before the first list no device is a member.
    param($Connection, [string] $DeviceId)
    [bool](Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT device_id FROM members WHERE device_id = @device_id' -SqlParameters @{ device_id = $DeviceId })
}

function Get-StrongboxSyncList {
    <#
    .SYNOPSIS
        Returns List (its bytes), Signature, ListHash, Version, Members and Stops, or null when there is no list.
    #>
    param([Parameter(Mandatory)][string] $DbPath)
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -ReadOnly -Do {
        param($Connection)
        $held = Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT * FROM list'
        if (-not $held) { return }
        $members = @(Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT device_id AS deviceId, token_hash AS tokenHash FROM members ORDER BY device_id')
        $stops = @(Invoke-SqliteQuery -SQLiteConnection $Connection -Query `
            'SELECT device_id AS deviceId, stopped_by AS stoppedBy, stopped_at AS stoppedAt FROM stops ORDER BY device_id, stopped_by')
        [pscustomobject]@{
            List      = [Convert]::FromBase64String($held.list)
            Signature = $held.signature
            ListHash  = $held.list_hash
            Version   = [long]$held.version
            Members   = $members
            Stops     = $stops
        }
    }
}

function Add-StrongboxSyncStop {
    <#
    .SYNOPSIS
        Stops a member and returns the time of the first stop by the same device.
    .DESCRIPTION
        Returns null, and stops nothing, when one of the two is no member. The one that asks can have
        been removed after its token was checked, and no later list would name that stop.
    .PARAMETER CheckSender
        Returns no-member or stopped, and stops nothing, when the one that asks is that by now. Without this,
        two devices that stop each other at the same moment would both succeed.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $DeviceId,
        [Parameter(Mandatory)][string] $StoppedBy,
        [Parameter(Mandatory)][datetime] $Now,
        [switch] $CheckSender
    )
    $stop = @{ device_id = $DeviceId; stopped_by = $StoppedBy; stopped_at = ConvertTo-StrongboxSyncTime $Now }
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        if ($CheckSender) {
            if (-not (Test-StrongboxSyncMember -Connection $Connection -DeviceId $StoppedBy)) { return 'no-member' }
            if (Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT device_id FROM stops WHERE device_id = @device_id' -SqlParameters @{ device_id = $StoppedBy }) { return 'stopped' }
        }
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $stop -Query @'
INSERT INTO stops (device_id, stopped_by, stopped_at) SELECT @device_id, @stopped_by, @stopped_at
WHERE EXISTS (SELECT 1 FROM members WHERE device_id = @device_id) AND EXISTS (SELECT 1 FROM members WHERE device_id = @stopped_by)
ON CONFLICT DO NOTHING
'@
        (Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{ device_id = $DeviceId; stopped_by = $StoppedBy } -Query `
            'SELECT stopped_at FROM stops WHERE device_id = @device_id AND stopped_by = @stopped_by').stopped_at
    }
}

function Add-StrongboxSyncInvite {
    <#
    .SYNOPSIS
        Announces an invite. Returns stored, no-member, conflict for an ID that is taken, or too-many.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $InviteId,
        [Parameter(Mandatory)][string] $DeviceId,
        [Parameter(Mandatory)][datetime] $Now
    )
    $invite = @{ invite_id = $InviteId; device_id = $DeviceId; expires_at = ConvertTo-StrongboxSyncTime $Now.AddMinutes($script:StrongboxSyncInviteMinutes) }
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        if (-not (Test-StrongboxSyncMember -Connection $Connection -DeviceId $DeviceId)) { return 'no-member' }
        Remove-StrongboxSyncOldInvite -Connection $Connection -Now $Now
        if (Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT invite_id FROM invites WHERE invite_id = @invite_id' -SqlParameters @{ invite_id = $InviteId }) {
            return 'conflict'
        }
        $live = Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT count(*) AS n FROM invites WHERE device_id = @device_id' -SqlParameters @{ device_id = $DeviceId }
        if ([long]$live.n -ge $script:StrongboxSyncLiveInvites) { return 'too-many' }
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $invite -Query `
            'INSERT INTO invites (invite_id, device_id, expires_at) VALUES (@invite_id, @device_id, @expires_at)'
        'stored'
    }
}

function Save-StrongboxSyncJoin {
    <#
    .SYNOPSIS
        Uses an invite for a new device. Returns waiting, also for the same join sent again, or null
        when the invite is unknown, expired or used by another join.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][object] $Join,
        [Parameter(Mandatory)][datetime] $Now
    )
    $row = @{
        invite_id = $Join.inviteId; name = $Join.name; public_key = $Join.publicKey; signing_key = $Join.signingKey
        token_hash = $Join.tokenHash; hmac = $Join.hmac
    }
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        Remove-StrongboxSyncOldInvite -Connection $Connection -Now $Now
        $invite = Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{ invite_id = $row.invite_id } -Query `
            'SELECT invite_id FROM invites WHERE invite_id = @invite_id AND device_id IN (SELECT device_id FROM members)'
        if (-not $invite) { return }
        $used = Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT * FROM joins WHERE invite_id = @invite_id' -SqlParameters @{ invite_id = $row.invite_id }
        if ($used) {
            foreach ($name in $row.Keys) { if (-not [string]::Equals($row[$name], $used.$name)) { return } }
            return 'waiting'
        }
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters ($row + @{ asked_at = ConvertTo-StrongboxSyncTime $Now }) -Query @'
INSERT INTO joins (invite_id, name, public_key, signing_key, token_hash, hmac, asked_at)
VALUES (@invite_id, @name, @public_key, @signing_key, @token_hash, @hmac, @asked_at)
'@
        'waiting'
    }
}

function Remove-StrongboxSyncOldInvite {
    param($Connection, [datetime] $Now)
    Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{ now = ConvertTo-StrongboxSyncTime $Now } -Query 'DELETE FROM invites WHERE expires_at <= @now'
    Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'DELETE FROM joins WHERE invite_id NOT IN (SELECT invite_id FROM invites)'
}

function Get-StrongboxSyncJoinState {
    <#
    .SYNOPSIS
        Returns open, waiting or done for a live invite, or null when it is unknown or expired.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $InviteId,
        [Parameter(Mandatory)][datetime] $Now
    )
    $which = @{ invite_id = $InviteId; now = ConvertTo-StrongboxSyncTime $Now }
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -ReadOnly -Do {
        param($Connection)
        (Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $which -Query @'
SELECT CASE WHEN j.invite_id IS NULL THEN 'open'
            WHEN j.token_hash IN (SELECT token_hash FROM members) THEN 'done' ELSE 'waiting' END AS state
FROM invites i LEFT JOIN joins j ON j.invite_id = i.invite_id
WHERE i.invite_id = @invite_id AND i.expires_at > @now AND i.device_id IN (SELECT device_id FROM members)
'@).state
    }
}

function Get-StrongboxSyncJoins {
    <#
    .SYNOPSIS
        Returns the joins of a device's live invites, but for those that are done, the earliest first.
    .DESCRIPTION
        Without a join it returns nothing, so a caller that needs a list writes @(...) around the call.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $DeviceId,
        [Parameter(Mandatory)][datetime] $Now
    )
    $which = @{ device_id = $DeviceId; now = ConvertTo-StrongboxSyncTime $Now }
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -ReadOnly -Do {
        param($Connection)
        $rows = Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $which -Query @'
SELECT j.* FROM joins j JOIN invites i ON i.invite_id = j.invite_id
WHERE i.device_id = @device_id AND i.expires_at > @now AND i.device_id IN (SELECT device_id FROM members)
    AND j.token_hash NOT IN (SELECT token_hash FROM members)
ORDER BY j.asked_at, j.invite_id
'@
        foreach ($row in $rows) {
            [pscustomobject][ordered]@{
                inviteId = $row.invite_id; name = $row.name; publicKey = $row.public_key; signingKey = $row.signing_key
                tokenHash = $row.token_hash; hmac = $row.hmac; askedAt = $row.asked_at
            }
        }
    }
}

function Save-StrongboxSyncReport {
    <#
    .SYNOPSIS
        Stores a device's health report in place of its last one. Returns stored or no-member.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $DeviceId,
        [Parameter(Mandatory)][object] $Report
    )
    $row = @{ device_id = $DeviceId; report = ConvertTo-Json -InputObject $Report -Depth 100 -Compress }
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        if (-not (Test-StrongboxSyncMember -Connection $Connection -DeviceId $DeviceId)) { return 'no-member' }
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters $row -Query 'INSERT OR REPLACE INTO health (device_id, report) VALUES (@device_id, @report)'
        'stored'
    }
}

function Get-StrongboxSyncReports {
    <#
    .SYNOPSIS
        Returns the last report of each member that has sent one.
    .DESCRIPTION
        Without a report it returns nothing, so a caller that needs a list writes @(...) around the call.
    #>
    param([Parameter(Mandatory)][string] $DbPath)
    # Without DateKind (PowerShell 7.5) a time comes back as a date and not as text.
    $asWritten = (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind') ? @{ DateKind = 'String' } : @{}
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -ReadOnly -Do {
        param($Connection)
        $rows = Invoke-SqliteQuery -SQLiteConnection $Connection -Query `
            'SELECT report FROM health WHERE device_id IN (SELECT device_id FROM members) ORDER BY device_id'
        foreach ($row in $rows) { ConvertFrom-Json -InputObject $row.report -Depth 1024 @asWritten }
    }
}

function Add-StrongboxSyncFailure {
    <#
    .SYNOPSIS
        Counts a failed sign-in of an address. Returns true, and counts nothing, when the address had
        ten before this one that began less than ten minutes ago, else false.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][string] $Address,
        [Parameter(Mandatory)][datetime] $Now
    )
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        $row = Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'SELECT id, first_at, count FROM failures WHERE address = @address' -SqlParameters @{ address = $Address }
        $old = ConvertTo-StrongboxSyncTime $Now.AddMinutes(-$script:StrongboxSyncFailureMinutes)
        if ($row -and [string]::CompareOrdinal($row.first_at, $old) -gt 0) {
            if ([long]$row.count -ge $script:StrongboxSyncFailures) { return $true }
            Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'UPDATE failures SET count = count + 1 WHERE id = @id' -SqlParameters @{ id = [long]$row.id }
            return $false
        }
        Invoke-SqliteQuery -SQLiteConnection $Connection -Query 'DELETE FROM failures WHERE address = @address' -SqlParameters @{ address = $Address }
        # Of two addresses that began in one second, the one that was stored first is the older.
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{ keep = $script:StrongboxSyncAddresses - 1 } -Query @'
DELETE FROM failures WHERE id IN (
    SELECT id FROM failures ORDER BY first_at, id LIMIT max(0, (SELECT count(*) FROM failures) - @keep)
)
'@
        Invoke-SqliteQuery -SQLiteConnection $Connection -SqlParameters @{ address = $Address; first_at = ConvertTo-StrongboxSyncTime $Now } -Query `
            'INSERT INTO failures (address, first_at, count) VALUES (@address, @first_at, 1)'
        $false
    }
}
