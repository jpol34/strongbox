function Get-StrongboxSentPath {
    param(
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][string] $Target,
        [Parameter(Mandatory)][string] $StoreHome
    )
    $parts = foreach ($text in $Project, $Target) {
        $lower = $text.ToLowerInvariant()
        $encoded = [Uri]::EscapeDataString($lower)
        # Broken surrogates all encode to the same replacement character, so two such names would share a file.
        if ([Uri]::UnescapeDataString($encoded) -cne $lower) {
            throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Message 'The project or target name is refused: it holds a character that is not valid Unicode.')
        }
        $encoded
    }
    # Encoding leaves no '=' inside either part.
    $name = $parts -join '='
    if ($name.Length -gt 200) {
        throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Name $Target -Message "The target '$Target' of '$Project' is refused: the two names take $($name.Length) characters once encoded, and 200 is the most a file name can carry.")
    }
    [IO.Path]::Combine($StoreHome, 'sent', "t_$name.json")
}

function Get-StrongboxSendLockName {
    # Built on the file name, so that two spellings that share a file share the lock.
    param(
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][string] $Target,
        [Parameter(Mandatory)][string] $StoreHome
    )
    $file = [IO.Path]::GetFileName((Get-StrongboxSentPath -Project $Project -Target $Target -StoreHome $StoreHome))
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($file))
    "$(Get-StrongboxLockName -StoreHome $StoreHome)-$([Convert]::ToHexString($hash))"
}

# The send locks this process took, by name.
$script:StrongboxSendLocks = @{}

function Enter-StrongboxSendLock {
    <#
    .SYNOPSIS
        Takes the lock on sending to one target, or throws at once when another send to it is running.
    .DESCRIPTION
        For senders. Save-StrongboxSent does not take this lock and cannot tell whether it is held. A sender takes it
        before its first record, gives it back with Exit-StrongboxLock after its last, and does both on one thread.
        The lock of a sender that died counts as free.
    #>
    param([Parameter(Mandatory)][string] $Project, [Parameter(Mandatory)][string] $Target)
    $ErrorActionPreference = 'Stop'
    $name = Get-StrongboxSendLockName -Project $Project -Target $Target -StoreHome (Get-StrongboxHome)
    # Windows lets the thread that owns a mutex take it again, so a lock still open here is looked up first.
    $held = $script:StrongboxSendLocks[$name]
    $taken = $false
    if (-not $held -or $held.SafeWaitHandle.IsClosed) {
        # The explicit rule lets elevated and ordinary processes of this user share the mutex.
        $security = [Security.AccessControl.MutexSecurity]::new()
        $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $security.AddAccessRule([Security.AccessControl.MutexAccessRule]::new($user, 'FullControl', 'Allow'))
        $createdNew = $false
        $mutex = [Threading.MutexAcl]::Create($false, $name, [ref] $createdNew, $security)
        try {
            $taken = $mutex.WaitOne(0)
        } catch [Threading.AbandonedMutexException] {
            # The owner died, and this process now holds the mutex. What it was sending is still listed as may-hold.
            $taken = $true
        } finally {
            if (-not $taken) { $mutex.Dispose() }
        }
    }
    if (-not $taken) {
        throw (New-StrongboxError -Id 'StrongboxSendRunning' -Category ResourceBusy -Name $Target -Message "Nothing was sent: target '$Target' of '$Project' is being sent to by another send. Try again once that one has ended.")
    }
    $script:StrongboxSendLocks[$name] = $mutex
    $mutex
}

function ConvertFrom-StrongboxSentBytes {
    # Throws when the bytes are not a whole sent record that belongs in the file at Path.
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes, [Parameter(Mandatory)][string] $Path)
    $document = [Text.Json.JsonDocument]::Parse($script:StrongboxUtf8.GetString($Bytes), [Text.Json.JsonDocumentOptions]::new())
    try {
        $root = $document.RootElement
        if ($root.GetProperty('format').GetInt32() -ne 1) { throw 'format' }
        $project = $root.GetProperty('project').GetString()
        $target = $root.GetProperty('target').GetString()
        $parse = { param($Text) [datetime]::ParseExact($Text, 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind').ToUniversalTime() }
        $unknown = $null
        $element = [Text.Json.JsonElement]::new()
        if ($root.TryGetProperty('unknown', [ref] $element)) {
            $unknown = [pscustomobject]@{
                Since   = & $parse $element.GetProperty('since').GetString()
                Until   = & $parse $element.GetProperty('until').GetString()
                Settled = @(foreach ($item in $element.GetProperty('settled').EnumerateArray()) {
                        $settled = [pscustomobject]@{ Place = $item.GetProperty('place').GetString(); Time = & $parse $item.GetProperty('time').GetString() }
                        if ($null -eq $settled.Place) { throw 'settled' }
                        $settled
                    })
            }
        }
        $entries = @(foreach ($item in $root.GetProperty('secrets').EnumerateArray()) {
                $entry = [pscustomobject]@{
                    Name    = $item.GetProperty('name').GetString()
                    Place   = $item.GetProperty('place').GetString()
                    ValueId = $item.GetProperty('valueId').GetString()
                    State   = $item.GetProperty('state').GetString()
                    Time    = & $parse $item.GetProperty('time').GetString()
                }
                if (-not $entry.Name -or $null -eq $entry.Place -or -not $entry.ValueId -or $entry.State -cnotin 'may-hold', 'sent') { throw 'entry' }
                $entry
            })
    } finally { $document.Dispose() }
    $storeHome = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($Path))
    if ((Get-StrongboxSentPath -Project $project -Target $target -StoreHome $storeHome) -ne $Path) { throw 'target' }
    [pscustomobject]@{ Project = $project; Target = $target; Entries = $entries; Unknown = $unknown; Damaged = $false; Blocked = $false }
}

function New-StrongboxUnusableSent {
    # The file name is all there is to go by, so both names come back in lower case.
    param([Parameter(Mandatory)][string] $Path, [switch] $Damaged, [switch] $Blocked)
    $project, $target = [IO.Path]::GetFileNameWithoutExtension($Path).Substring(2).Split('=', 2) | ForEach-Object { [Uri]::UnescapeDataString($_) }
    [pscustomobject]@{ Project = $project; Target = $target; Entries = @(); Unknown = $null; Damaged = [bool]$Damaged; Blocked = [bool]$Blocked; Path = $Path }
}

function Get-StrongboxSentRecord {
    <#
    .SYNOPSIS
        Returns every sent record as stored: Project, Target, Entries (Name, Place, ValueId, State, Time), Unknown, Damaged and Blocked.
    .DESCRIPTION
        Damaged marks a file that does not parse, Blocked one that cannot be opened. Both have no entries, and have Path,
        the file itself: one that a person named can lack a Target, or seem to belong to the target of another file.
        Unknown is null, or stands for sends that a damaged file took with it: any secret sent between Since and Until, to
        any place but the ones in Settled (Place, Time), which a finished send replaced whole at that time. Sends that
        the damaged file had learned from another backup may be older than Since.
    #>
    param([string] $StoreHome = (Get-StrongboxHome))
    $ErrorActionPreference = 'Stop'
    # A file is checked against the path its names lead to, so the home must be in the form Windows gives back.
    $StoreHome = [IO.Path]::GetFullPath($StoreHome)
    $folder = [IO.Path]::Combine($StoreHome, 'sent')
    try {
        $paths = [IO.Directory]::GetFiles($folder, 't_*')
    } catch [IO.DirectoryNotFoundException] {
        return
    } catch {
        throw (New-StrongboxError -Id 'StrongboxStoreUnavailable' -Category ResourceUnavailable -Message "The record of what was sent cannot be used: the folder '$folder' cannot be listed ($($_.Exception.GetBaseException().GetType().Name)).")
    }
    foreach ($path in $paths | Where-Object { $_.EndsWith('.json', [StringComparison]::OrdinalIgnoreCase) } | Sort-Object) {
        try {
            $bytes = Read-StrongboxFile -Path $path
            # Removed since the folder was listed.
            if ($null -eq $bytes) { continue }
        } catch {
            New-StrongboxUnusableSent -Path $path -Blocked
            continue
        }
        try {
            $sent = ConvertFrom-StrongboxSentBytes -Bytes $bytes -Path $path
        } catch {
            $sent = New-StrongboxUnusableSent -Path $path -Damaged
        }
        $sent
    }
}

function ConvertTo-StrongboxSentItem {
    # The shape of a sent record in its file and in a backup.
    param(
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][string] $Target,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Entries,
        [Parameter(Mandatory)][AllowNull()][object] $Unknown
    )
    $time = { param($Value) $Value.ToString('o', [cultureinfo]::InvariantCulture) }
    $item = [ordered]@{
        format  = 1
        project = $Project
        target  = $Target
        secrets = @(foreach ($entry in $Entries | Sort-Object Name, Place, Time) {
                [ordered]@{
                    name    = $entry.Name
                    place   = $entry.Place
                    valueId = $entry.ValueId
                    state   = $entry.State
                    time    = & $time $entry.Time
                }
            })
    }
    if ($Unknown) {
        $item.unknown = [ordered]@{
            since   = & $time $Unknown.Since
            until   = & $time $Unknown.Until
            settled = @(foreach ($settled in $Unknown.Settled | Sort-Object Place) { [ordered]@{ place = $settled.Place; time = & $time $settled.Time } })
        }
    }
    $item
}

function Write-StrongboxSentFile {
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][string] $Target,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Entries,
        [Parameter(Mandatory)][AllowNull()][object] $Unknown
    )
    $json = ConvertTo-StrongboxSentItem -Project $Project -Target $Target -Entries $Entries -Unknown $Unknown | ConvertTo-Json -Depth 6
    Write-StrongboxFile -Path $Path -Bytes $script:StrongboxUtf8.GetBytes($json)
}

function Merge-StrongboxSentEntry {
    <#
    .SYNOPSIS
        Returns this home's entries, and as may-hold those that only the backup has.
    .DESCRIPTION
        An entry of the backup is left out only when this home says that the same secret was sent to the same place later.
        One that both have takes the later time, because that comparison relies on it. When the backup's is the later
        and says may-hold, so does the result.
        A sent entry of this home becomes may-hold when a send that only the backup knows of may have replaced it. That is
        so when the backup says may-hold for the same send, and when it has unknown sends, the last of them at
        -UnknownUntil, no earlier than this entry. It is also so when the backup does not list this entry as sent and was
        -Made no earlier than it, or has a later entry at that place. A send that emptied a place leaves no entry there, so
        only -Made can show it. A clock set back can make -Made too early, and then only the later entry shows the send.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Mine,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Theirs,
        [Parameter(Mandatory)][datetime] $Made,
        [AllowNull()][object] $UnknownUntil
    )
    $entries = [Collections.Generic.List[object]]::new()
    $byKey = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $sentAt = [Collections.Generic.Dictionary[string, datetime]]::new([StringComparer]::Ordinal)
    # Of the backup: the last time at each place, and the entries it lists as sent.
    $lastAt = [Collections.Generic.Dictionary[string, datetime]]::new([StringComparer]::Ordinal)
    $confirmed = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $Mine) {
        $entry = $entry.PSObject.Copy()
        $entries.Add($entry)
        $spot = "$($entry.Name.ToLowerInvariant())`n$($entry.Place)"
        $byKey["$spot`n$($entry.ValueId)"] = $entry
        if ($entry.State -eq 'sent' -and (-not $sentAt.ContainsKey($spot) -or $entry.Time -gt $sentAt[$spot])) { $sentAt[$spot] = $entry.Time }
    }
    foreach ($entry in $Theirs) {
        $spot = "$($entry.Name.ToLowerInvariant())`n$($entry.Place)"
        $key = "$spot`n$($entry.ValueId)"
        if (-not $lastAt.ContainsKey($entry.Place) -or $entry.Time -gt $lastAt[$entry.Place]) { $lastAt[$entry.Place] = $entry.Time }
        if ($entry.State -eq 'sent') { $null = $confirmed.Add($key) }
        $same = $byKey[$key]
        if ($same) {
            if ($entry.Time -ge $same.Time) {
                $same.Time = $entry.Time
                if ($entry.State -eq 'may-hold') { $same.State = 'may-hold' }
            }
            continue
        }
        if ($sentAt.ContainsKey($spot) -and $sentAt[$spot] -gt $entry.Time) { continue }
        $entry = $entry.PSObject.Copy()
        $entry.State = 'may-hold'
        $entries.Add($entry)
    }
    foreach ($key in $byKey.Keys) {
        $entry = $byKey[$key]
        $hasLater = $lastAt.ContainsKey($entry.Place) -and $lastAt[$entry.Place] -gt $entry.Time
        $isReplaced = -not $confirmed.Contains($key) -and ($Made -ge $entry.Time -or $hasLater)
        if ($isReplaced -or ($UnknownUntil -and $UnknownUntil -ge $entry.Time)) { $entry.State = 'may-hold' }
    }
    $entries
}

function Merge-StrongboxSentUnknown {
    # A place stays settled only when none of the unknown sends of either side can still be there.
    param([Parameter(Mandatory)][AllowNull()][object] $Mine, [Parameter(Mandatory)][AllowNull()][object] $Theirs)
    if (-not $Mine -or -not $Theirs) { return $Mine ?? $Theirs }
    $times = foreach ($side in $Mine, $Theirs) {
        $places = [Collections.Generic.Dictionary[string, datetime]]::new([StringComparer]::Ordinal)
        foreach ($settled in $side.Settled) { $places[$settled.Place] = $settled.Time }
        $places
    }
    $sides = @(@{ Own = $times[0]; Other = $times[1]; Until = $Mine.Until }, @{ Own = $times[1]; Other = $times[0]; Until = $Theirs.Until })
    $all = [Collections.Generic.HashSet[string]]::new([string[]](@($times[0].Keys) + @($times[1].Keys)), [StringComparer]::Ordinal)
    [pscustomobject]@{
        Since   = $Mine.Since -lt $Theirs.Since ? $Mine.Since : $Theirs.Since
        Until   = $Mine.Until -gt $Theirs.Until ? $Mine.Until : $Theirs.Until
        Settled = @(foreach ($place in $all) {
                $open = $sides | Where-Object { -not $_.Own.ContainsKey($place) -and $_.Other[$place] -le $_.Until }
                if (-not $open) {
                    $known = foreach ($side in $times) { if ($side.ContainsKey($place)) { $side[$place] } }
                    [pscustomobject]@{ Place = $place; Time = @($known | Sort-Object)[-1] }
                }
            })
    }
}

function Restore-StrongboxSent {
    <#
    .SYNOPSIS
        Brings one sent record of a backup into a home. Only for import, which holds the store's lock.
    .DESCRIPTION
        -Current is what Get-StrongboxSentRecord returned for the target under that lock, or null. Without one, the
        backup's record is written as it is. A healthy one is merged with it, and written only when that changes it.
        A damaged one is set aside as .damaged. It may have known of sends that the backup does not, so the backup's
        entries then say may-hold, and the record says that sends after -KnownUntil, where the backup's knowledge ends,
        are unknown. -Made is when the backup was made.
    #>
    param(
        [Parameter(Mandatory)][object] $Sent,
        [Parameter(Mandatory)][AllowNull()][object] $Current,
        [Parameter(Mandatory)][datetime] $KnownUntil,
        [Parameter(Mandatory)][string] $StoreHome,
        [Parameter(Mandatory)][datetime] $Made
    )
    $ErrorActionPreference = 'Stop'
    $path = Get-StrongboxSentPath -Project $Sent.Project -Target $Sent.Target -StoreHome $StoreHome
    $new = @{ Project = $Sent.Project; Target = $Sent.Target; Entries = $Sent.Entries; Unknown = $Sent.Unknown }
    if ($Current.Damaged) {
        Write-StrongboxFile -Path "$path.damaged" -Bytes (Read-StrongboxFile -Path $path)
        foreach ($entry in $new.Entries) { $entry.State = 'may-hold' }
        $new.Unknown = [pscustomobject]@{ Since = $KnownUntil; Until = [datetime]::UtcNow; Settled = @() }
    } elseif ($Current) {
        $old = @{ Project = $Current.Project; Target = $Current.Target; Entries = $Current.Entries; Unknown = $Current.Unknown }
        $new = @{
            Project = $Current.Project
            Target  = $Current.Target
            Entries = @(Merge-StrongboxSentEntry -Mine $Current.Entries -Theirs $Sent.Entries -Made $Made -UnknownUntil $Sent.Unknown.Until)
            Unknown = Merge-StrongboxSentUnknown -Mine $Current.Unknown -Theirs $Sent.Unknown
        }
        $before, $after = foreach ($item in $old, $new) { ConvertTo-StrongboxSentItem @item | ConvertTo-Json -Depth 6 }
        if ([string]::Equals($before, $after, [StringComparison]::Ordinal)) { return }
    }
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    Write-StrongboxSentFile -Path $path @new
}

function Save-StrongboxSent {
    <#
    .SYNOPSIS
        Records which secrets a target may hold (before sending) or holds (after sending).
    .DESCRIPTION
        -Records takes records from the store; only their Name and ValueId are kept.
        -Place is where the target points, and empty for a target of kind run. Places are compared exactly, and entries
        at other places are never touched.
        An entry is one secret, one place and one valueId. may-hold adds or renews its entry and leaves the others.
        sent settles its entry and drops the secret's other values at that place. With -Replace, for a target replaced
        whole, it drops every other entry at that place too, and may-hold turns those entries to may-hold until then.
        Sends that the record calls unknown stay unknown, except at a place where a -Replace send has ended.
        The sender must hold the lock from Enter-StrongboxSendLock from before its first call until after its last.
        This function does not take it: without it, sent can drop what another sender delivers.
        Throws when the earlier entries cannot be read, so a sender must stop when the first call fails.
    #>
    param(
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][string] $Target,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][object] $Place,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Records,
        [Parameter(Mandatory)][ValidateSet('may-hold', 'sent')][string] $State,
        [switch] $Replace
    )
    $ErrorActionPreference = 'Stop'
    $storeHome = Get-StrongboxHome
    $path = Get-StrongboxSentPath -Project $Project -Target $Target -StoreHome $storeHome
    $State = $State.ToLowerInvariant()
    # A [string] parameter would turn null into an empty place.
    if ($Place -isnot [string]) {
        throw (New-StrongboxError -Id 'StrongboxSentRefused' -Category InvalidArgument -Name $Target -Message "Nothing can be recorded for target '$Target' of '$Project': the place it points to must be text, and empty only for a target that has none.")
    }

    $given = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($record in $Records) {
        if (-not $record.Name -or -not $record.ValueId) {
            throw (New-StrongboxError -Id 'StrongboxSentRefused' -Category InvalidArgument -Name $record.Name -Message "Secret '$($record.Name)' cannot be recorded for target '$Target' of '$Project': its record has no name or no valueId.")
        }
        $key = $record.Name.ToLowerInvariant()
        if ($given.ContainsKey($key) -and $given[$key].ValueId -cne $record.ValueId) {
            throw (New-StrongboxError -Id 'StrongboxSentRefused' -Category InvalidArgument -Name $record.Name -Message "Secret '$($record.Name)' is listed twice for target '$Target' of '$Project', with two different values.")
        }
        $given[$key] = $record
    }

    $lock = $null
    try {
        $lock = Enter-StrongboxLock -StoreHome $storeHome
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        $bytes = Read-StrongboxFile -Path $path
        $old = @()
        $unknown = $null
        if ($null -ne $bytes) {
            $file = try { ConvertFrom-StrongboxSentBytes -Bytes $bytes -Path $path } catch { $null }
            if (-not $file) {
                throw (New-StrongboxError -Id 'StrongboxRecordDamaged' -Category InvalidData -Name $Target -Message "The record of what target '$Target' of '$Project' holds is damaged, so nothing was added to it. Restore '$path' from a backup, or delete it once you know which secrets the target holds.")
            }
            $old = $file.Entries
            $unknown = $file.Unknown
        }

        $kept = foreach ($entry in $old) {
            # Equals compares ordinally; -ceq would ignore invisible characters.
            if ($entry.Place.Equals($Place)) {
                $new = $given[$entry.Name.ToLowerInvariant()]
                if ($new -and $new.ValueId -ceq $entry.ValueId) { continue }
                if ($State -eq 'sent' -and ($new -or $Replace)) { continue }
                # The file being replaced may already be gone, and this secret with it.
                if ($Replace -and -not $new) { $entry.State = 'may-hold' }
            }
            $entry
        }
        $now = [datetime]::UtcNow
        $added = foreach ($record in $given.Values) {
            [pscustomobject]@{ Name = $record.Name; Place = $Place; ValueId = $record.ValueId; State = $State; Time = $now }
        }
        if ($unknown -and $Replace -and $State -eq 'sent') {
            $unknown.Settled = @($unknown.Settled | Where-Object { -not $_.Place.Equals($Place) }) + [pscustomobject]@{ Place = $Place; Time = $now }
        }

        Write-StrongboxSentFile -Path $path -Project $Project -Target $Target -Entries (@($kept) + @($added)) -Unknown $unknown
    } catch {
        $fault = $_.Exception.GetBaseException()
        if ($fault -isnot [IO.IOException] -and $fault -isnot [UnauthorizedAccessException]) { throw }
        throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Name $Target -Message "What target '$Target' of '$Project' holds was not saved, and any earlier record of it is unchanged: its file could not be opened, written or replaced ($($fault.GetType().Name)).")
    } finally {
        if ($lock) { Exit-StrongboxLock -Lock $lock }
    }
}
