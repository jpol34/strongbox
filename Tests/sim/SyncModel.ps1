# Three devices, a server and an attacker in memory. Three parts, kept apart:
#
#   simulated  store, manifest and files of a device, server, people, attacker, clock, breaks, refused writes, the
#              age files of a list, and whether an envelope opens (keys, signature, form)
#   asked      every rule of docs/SYNC-API.md that the code in Strongbox/Private holds. The methods named Ask... are the
#              only ones that call it, and a rule is switched off there, by a changed input or a changed answer
#   judged     the methods under "the judge" read the world itself and call nothing that they judge
#
# Off names rules that are switched off. A test does that to see that something fails without them.
# A run with the same seed is the same everywhere, so a table is walked in the order of its sorted names wherever the order counts.
# A hook of a test sees the variables of the methods that run it, so no method here has a variable s, a, b, c or g.

class SimStop : Exception { SimStop([string] $m) : base($m) {} }          # the run breaks off
class SimDead : Exception { SimDead([string] $m) : base($m) {} }          # the process is gone
class SimAnew : Exception { SimAnew([string] $m) : base($m) {} }          # the run begins anew
class SimRefused : Exception { SimRefused([string] $m) : base($m) {} }    # vault, manifest or disk do not take a write
class SimUnfit : Exception { SimUnfit([string] $m) : base($m) {} }        # the vault holds something else than expected
class SimNoRoom : Exception { SimNoRoom([string] $m) : base($m) {} }      # 507
class SimNoAnswer : Exception { SimNoAnswer([string] $m) : base($m) {} }
class SimLoop : Exception { SimLoop([string] $m) : base($m) {} }
class SimFail : Exception { SimFail([string] $m) : base($m) {} }          # a scenario does not hold

class SimEnvelope {
    [string] $Kind; [long] $Revision; [string] $EnvelopeHash; [string] $RecordId; [string[]] $Settles = @()
    [string] $By; [string] $Key; [string] $UpdatedAt; [string] $Base; [string[]] $Choices = @(); [int] $Size = 1000
    # What is wrong with it. Signer stands where another device signed than By names, Dual holds contents by key.
    [bool] $Forged; [string] $Signer; $Dual; [bool] $Moved; [bool] $Formless; [bool] $Huge
    [SimEnvelope] With([hashtable] $Fields) {
        $copy = $this.MemberwiseClone()
        foreach ($name in $Fields.Keys) { $copy.$name = $Fields[$name] }
        return $copy
    }
}

class SimHistory {
    $Entries = [Collections.Generic.List[object]]::new()
    # Every content that stands here, but no removal.
    $Bases = [Collections.Generic.HashSet[string]]::new()
    static [string] $Gone
    [void] Add($Envelope) {
        $this.Entries.Add($Envelope)
        if ($Envelope.Kind -ceq 'conflict') { foreach ($base in $Envelope.Choices) { if ($base -cne [SimHistory]::Gone) { $null = $this.Bases.Add($base) } } }
        elseif ($Envelope.Base -cne [SimHistory]::Gone) { $null = $this.Bases.Add($Envelope.Base) }
    }
    [SimHistory] Copy() {
        $copy = [SimHistory]::new()
        $copy.Entries.AddRange($this.Entries)
        $copy.Bases.UnionWith($this.Bases)
        return $copy
    }
    static [SimHistory] Of($Entries) {
        $copy = [SimHistory]::new()
        foreach ($one in $Entries) { $copy.Add($one) }
        return $copy
    }
}

class SimList {
    $Content; [string] $Text; [string] $Signature; [string] $Hash; [long] $Version; [string] $VaultId; [bool] $IsThiefs
    [string] $Key; $Keys; $Members; $Former; [long] $RequestSize
}

class SimKeys {
    # The secret sync-keys. Told is no rule: whom this device was told to be former, for the judge.
    [string] $VaultId; [object[]] $Known = @(); [object[]] $Keys = @(); $KeySet; $KnownSet; $Told
    SimKeys([string] $VaultId, [object[]] $Known, [object[]] $Keys, $Told) {
        $this.VaultId = $VaultId; $this.Known = $Known; $this.Keys = $Keys; $this.Told = $Told
        $this.KeySet = [Collections.Generic.HashSet[string]]::new()
        foreach ($one in $Keys) { $null = $this.KeySet.Add($one.key) }
        $this.KnownSet = [hashtable]::new([StringComparer]::Ordinal)
        foreach ($one in $Known) { $this.KnownSet[$one.deviceId] = $one }
    }
}

class SimServer {
    $Items = @{}; $History = @{ a = [SimHistory]::new(); b = [SimHistory]::new() }
    # The open conflicts by "item|slot", whose maker and key stand in ConflictOf and whose size in ConflictSize.
    $Conflicts = @{}
    $List; $Stops = @(); $ConflictOf = @{}; $ConflictSize = @{}; $Made = @{}; $Bytes = @{}; $Need = @{}
    [SimServer] Copy() {
        $copy = $this.MemberwiseClone()
        foreach ($name in 'Items', 'Conflicts', 'ConflictOf', 'ConflictSize', 'Made', 'Bytes', 'Need') { $copy.$name = $this.$name.Clone() }
        $copy.History = @{}
        foreach ($name in $this.History.Keys) { $copy.History[$name] = $this.History[$name].Copy() }
        return $copy
    }
    [void] TakeListOf([SimServer] $Other) {
        $from = $Other.Copy()
        foreach ($name in 'List', 'Stops', 'ConflictOf', 'ConflictSize', 'Made', 'Bytes', 'Need') { $this.$name = $from.$name }
    }
}

class SimDevice {
    [int] $I; [string] $Id; $Me
    $Vault = @{}; $Manifest = @{}; $Records = [Collections.Generic.List[object]]::new(); $Conflicts = @{}; $Plans = @{}
    $State                          # the items of sync-state.json, null on a device that has not joined
    [SimList] $List; [string[]] $Vouched = @(); $Aside = @{}; $Bare = [Collections.Generic.HashSet[string]]::new()
    [SimKeys] $Keys
    [bool] $Revoked; [bool] $Busy; [int] $Turn; [string] $Seal; $Page = @{}; $Past = @{}; $Refusals = @{}; $Answered
    $Waits = [Collections.Generic.HashSet[string]]::new(); $Torn = [Collections.Generic.HashSet[string]]::new()
    $Highest = @{}; $LastDone = @{}
    # Answers that were given already for the same input.
    $Trust; $TrustFor; $Views = @{}; $ViewsFor = @{}; $DoneFor = @{}
    [SimDevice] Copy() {
        $copy = $this.MemberwiseClone()
        foreach ($name in 'Vault', 'Manifest', 'Conflicts', 'Plans', 'Aside', 'Refusals', 'Highest', 'LastDone') { $copy.$name = $this.$name.Clone() }
        $copy.Records = [Collections.Generic.List[object]]::new($this.Records)
        if ($null -ne $this.State) { $copy.State = $this.State.Clone() }
        foreach ($name in 'Bare', 'Waits', 'Torn') { $copy.$name = [Collections.Generic.HashSet[string]]::new($this.$name) }
        $copy.Views = @{}; $copy.ViewsFor = @{}; $copy.DoneFor = @{}
        return $copy
    }
}

function Import-SyncReal {
    # Loads the code that is judged into a module of its own, and returns its functions by name and the module.
    param([Parameter(Mandatory)] [string] $Folder)
    $module = New-Module -Name SyncReal -ArgumentList $Folder -ScriptBlock {
        param($Folder)
        foreach ($file in 'Error', 'SyncDecision', 'SyncStep', 'SyncTrust', 'SyncList', 'SyncPerson') { . (Join-Path $Folder "$file.ps1") }
        # Get-StrongboxSyncStep reaches the table through this function, which writes down each cell with its answer.
        $script:SimCells = @{}
        $script:SimTable = ${function:Resolve-StrongboxSyncAction}
        function Resolve-StrongboxSyncAction {
            param($Record, $Server, $Known)
            $answer = & $SimTable @PSBoundParameters
            $SimCells["$($answer.Reason): $($answer.Action)"]++
            $answer
        }
        Export-ModuleMember -Function *
    }
    $real = @{ Module = $module }
    foreach ($name in 'Get-StrongboxSyncStep', 'Get-StrongboxPlanState', 'Test-StrongboxUnfinishedWrite', 'Resolve-StrongboxTrust', 'Test-StrongboxEnvelopeCounts',
        'New-StrongboxListContent', 'ConvertTo-StrongboxDeviceListText', 'Test-StrongboxList', 'Compare-StrongboxList', 'New-StrongboxSignature',
        'ConvertFrom-StrongboxOwnerKey', 'Get-StrongboxChoiceList', 'New-StrongboxShown', 'Test-StrongboxShown', 'Read-StrongboxShown', 'Get-StrongboxShownContent') {
        $real[$name] = $module.ExportedCommands[$name]
        if ($null -eq $real[$name]) { throw "There is no function $name in $Folder." }
    }
    $real
}

class SyncWorld {
    static [string] $AsIs = '(kept)'                    # a value or a note that a change does not give
    static [long] $Disk = 1000000000
    static [string[]] $ItemNames = @('a', 'b')

    $Real; $Off = @{}; $Random; [int] $Serial; $Log
    [SimServer] $Server = [SimServer]::new(); [object[]] $Devices
    # Contents by base. Removed is the base of a removal.
    $Contents = @{}; $ByText = [hashtable]::new([StringComparer]::Ordinal); [string] $Removed
    $Files = [hashtable]::new([StringComparer]::Ordinal); $Epochs = [hashtable]::new([StringComparer]::Ordinal)
    $Checked = [hashtable]::new([StringComparer]::Ordinal)
    $Lists = [Collections.Generic.List[object]]::new(); [string] $VaultId; $OwnerPair; [string] $WantHash
    # Stolen devices with the keys they had, and those of them that nobody has removed yet.
    $Ghosts = @{}; $Todo = [Collections.Generic.HashSet[string]]::new()
    $Lie; $Failures = @{}; [long] $Clock; [bool] $Noisy
    [int] $Places = 2000; [int] $ItemLimit = 1000; [int] $ShownLimit = 100; [long] $Room = 100000000; [int] $Big = 1000; [int] $LeftOut
    [bool] $Quiet; [bool] $Inside; [bool] $Excused; $Hook; $Wall
    $Block = [Collections.Generic.HashSet[string]]::new(); $Stuck = [Collections.Generic.HashSet[string]]::new()
    $ServerCopies = [Collections.Generic.List[object]]::new(); $DeviceCopies
    # The judge's own notes. Lost and Broke hold the first thing that went wrong.
    $Lost; [string] $Broke; [int] $Depth; $PageSeen
    $Halves = [Collections.Generic.HashSet[string]]::new(); $Dropped = [Collections.Generic.HashSet[string]]::new()
    $Allowed = [Collections.Generic.HashSet[string]]::new(); $Mixed = [Collections.Generic.HashSet[string]]::new()
    $GoneKeys = [Collections.Generic.HashSet[string]]::new(); $Under = @{}; $Knew = @{}; $WasTold = @{}; $Heard = @{}; $Changes = @{}
    $Followers = @{}; $Counters = @{}; [int] $StepCount

    SyncWorld($Real, [int] $Seed, [string[]] $Off) {
        $this.Real = $Real
        foreach ($rule in $Off) { $this.Off[$rule] = $true }
        $this.Random = [Random]::new($Seed)
        $this.Removed = [SyncWorld]::Hash('removed')
        [SimHistory]::Gone = $this.Removed
        $this.Contents[$this.Removed] = [pscustomobject]@{
            Base = $this.Removed; ValueBase = [SyncWorld]::Hash('no value'); IsRemoval = $true; HasForm = $true; Value = $null
            Notes = [pscustomobject]@{ owner = $null; purpose = $null }; Origin = 'record'; Time = $null
        }
        $this.SetPlaces(2000)
        $this.Devices = foreach ($i in 0..2) { [SimDevice]@{ I = $i } }
        $this.DeviceCopies = @(foreach ($i in 0..2) { , [Collections.Generic.List[object]]::new() })
    }

    # ---- small things

    static [string] Hash([string] $Text) {
        return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
    }
    [int] NextNumber() { $this.Serial++; return $this.Serial }
    [string] NewHash() { return [SyncWorld]::Hash("envelope $($this.NextNumber())") }
    [string] NewId() { return [SyncWorld]::Hash("id $($this.NextNumber())").Substring(0, 32) }
    [string] NewKey([long] $Epoch) {
        $key = [Convert]::ToBase64String([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("key $($this.NextNumber())")))
        $this.Epochs[$key] = $Epoch
        return $key
    }
    [string] Time() { return [datetime]::new(2030, 1, 1, 0, 0, 0, [DateTimeKind]::Utc).AddSeconds($this.Clock).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) }
    [double] Chance() { return $this.Random.NextDouble() }
    [object] OneOf($Things) { $all = @($Things); return $all[$this.Random.Next($all.Count)] }
    [void] Say([string] $Text) { if ($null -ne $this.Log) { $this.Log.Add($Text) } }
    [void] Tally([string] $What) { $this.Counters[$What]++ }
    [void] Bad([string] $What) { if (-not $this.Broke) { $this.Broke = $What; $this.Say("BROKE $What") } }
    [void] SetPlaces([int] $Count) { $this.Places = $Count; & $this.Real.Module { $script:StrongboxListPlaces = $args[0] } $Count }

    # ---- contents: a value, the owner note in the vault, the purpose note in the manifest

    [string] Content($Value, $OwnerNote, $Purpose) {
        $text = "$Value`n$OwnerNote`n$Purpose"
        $base = $this.ByText[$text]
        if ($null -eq $base) {
            $base = [SyncWorld]::Hash("content $text")
            $this.ByText[$text] = $base
            $this.Contents[$base] = [pscustomobject]@{
                Base = $base; ValueBase = [SyncWorld]::Hash("value $Value"); IsRemoval = $false
                HasForm = $this.Off.large_waits -or -not $Value.StartsWith('BIG', [StringComparison]::Ordinal); Value = $Value
                Notes = [pscustomobject]@{ owner = $OwnerNote ? $OwnerNote : $null; purpose = $Purpose ? $Purpose : $null }; Origin = 'record'; Time = $null
            }
        }
        return $base
    }
    [bool] IsLarge([string] $Base) { return $Base -and $Base -cne $this.Removed -and $this.Contents[$Base].Value.StartsWith('BIG', [StringComparison]::Ordinal) }
    [object] Value([string] $Base) { if (-not $Base) { return $null }; return $this.Contents[$Base].Value }
    [string] Show([string] $Base) {
        if (-not $Base) { return '-' }
        if ($Base -ceq $this.Removed) { return 'REMOVED' }
        $one = $this.Contents[$Base]
        return "($($one.Value),$($one.Notes.owner),$($one.Notes.purpose))"
    }

    # ---- the store of a device

    [string] Held($Device, [string] $Name) {
        $entry = $Device.Vault[$Name]
        if ($null -eq $entry) { return '' }
        return $this.Content($entry.value, $entry.notes.owner, $Device.Manifest[$Name].purpose)
    }
    [string] Read($Device, [string] $Name) {
        # What the device takes its content for.
        if ($this.Off.manifest -and $null -ne $Device.Vault[$Name]) { return $this.Content($Device.Vault[$Name].value, $Device.Vault[$Name].notes.owner, $null) }
        return $this.Held($Device, $Name)
    }
    [object] VaultEntry([string] $Base) {
        if (-not $Base -or $Base -ceq $this.Removed) { return $null }
        $one = $this.Contents[$Base]
        return [pscustomobject]@{ value = $one.Value; notes = [pscustomobject]@{ owner = $one.Notes.owner } }
    }
    [object] ManifestEntry([string] $Base) {
        if (-not $Base -or $Base -ceq $this.Removed) { return $null }
        return [pscustomobject]@{ purpose = $this.Contents[$Base].Notes.purpose }
    }
    [void] SetPart($Table, [string] $Name, $Entry) { if ($null -eq $Entry) { $Table.Remove($Name) } else { $Table[$Name] = $Entry } }

    # Before each write of the device. Wall and Block say what is refused.
    [void] AskWrite($Device, [string] $Name, [string] $What) {
        $isRefused = $false
        if ($null -ne $this.Wall) { $isRefused = [bool](& $this.Wall $Device $Name $What) }
        if (-not $isRefused -and $this.Block.Count) { $isRefused = $this.Block.Contains("$($Device.I)|$Name|$What") }
        if (-not $isRefused -and -not $this.Quiet) { $isRefused = $this.Chance() -lt .002 }
        if ($isRefused) { $this.Tally("refused: $What"); $this.Say("D$($Device.I) is refused: $What of $Name"); throw [SimRefused]::new($What) }
    }

    [void] Put($Device, [string] $Name, $Vault, $Entry, [string] $StopAfter, $Expected, [bool] $HasPlaces) {
        # The value, its note in the vault, the manifest entry. Each can be refused, and a stop can fall behind each.
        try {
            $held = $Expected
            foreach ($what in 'value', 'notes', 'entry') {
                if ($what -ceq 'notes' -and $null -eq $Vault) { continue }
                if ($null -ne $Expected -and -not $this.Off.expects -and $held -cne $this.StoreText($Device, $Name)) { throw [SimUnfit]::new($Name) }
                $this.AskWrite($Device, $Name, $what)
                switch ($what) {
                    'value' { $this.SetPart($Device.Vault, $Name, ($null -eq $Vault ? $null : [pscustomobject]@{ value = $Vault.value; notes = [pscustomobject]@{ owner = $null } })) }
                    'notes' { $Device.Vault[$Name] = $Vault }
                    'entry' { if (-not $this.Off.manifest) { $this.SetPart($Device.Manifest, $Name, $Entry) } }
                }
                $held = $this.StoreText($Device, $Name)
                if ($what -cne 'entry' -and $null -ne $Vault) { $null = $this.Halves.Add($this.Held($Device, $Name)) }
                if ($null -ne $Expected) { if ($HasPlaces) { $this.Place($Device, $Name, "in the plan: $what", $true) } }
                elseif ($StopAfter -and ($StopAfter -ceq $what -or ($null -eq $Vault -and $what -ceq 'value'))) { throw [SimStop]::new("after the $what") }
            }
        }
        finally { $this.Note($Device, $Name) }
    }
    [string] StoreText($Device, [string] $Name) {
        $entry = $Device.Vault[$Name]
        $there = $Device.Manifest.ContainsKey($Name)
        return ($null -eq $entry ? '-' : "$($entry.value)`n$($entry.notes.owner)") + "`n$there`n$($Device.Manifest[$Name].purpose)"
    }

    [object[]] RecordsOf($Device, [string] $Name) { return @(foreach ($one in $Device.Records) { if ($one.n -ceq $Name) { $one } }) }
    [object] StateOf($Device, [string] $Name) { if ($null -eq $Device.State) { return $null }; return $Device.State[$Name] }
    [bool] Joined($Device) { return $null -ne $Device.State }
    [object[]] Live() { return @(foreach ($one in $this.Devices) { if ($null -ne $one.State -and -not $one.Revoked) { $one } }) }

    # ---- places where something else can happen

    [void] Place($Device, [string] $Name, [string] $What, [bool] $IsLocked) {
        if ($null -ne $this.Hook) { $null = & $this.Hook $Device $Name $What $IsLocked }
        if ($this.Quiet) { return }
        $x = $this.Chance()
        if ($x -lt .006) { $this.WriteOutside($Device, $Name, $true) }
        if (($x -lt .006 -and $IsLocked) -or ($x -gt .01 -and $x -lt .03)) { $this.Say("stop: $What"); throw [SimStop]::new($What) }
        if ($x -gt .03 -and $x -lt .04 -and -not $IsLocked) { $this.Say("saved: $What"); $this.ChangeSomething($Device, $Name, '') }
    }

    # ================ asked of the real code

    [object] AskList([SimList] $List, [string] $OwnerKey, [string] $VaultId) {
        $for = "$($List.Hash)$($List.Signature)$OwnerKey$VaultId"
        if ($null -eq $this.Checked[$for]) {
            $this.Checked[$for] = & $this.Real['Test-StrongboxList'] -List $List.Text -Signature $List.Signature -OwnerKey $OwnerKey -VaultId $VaultId
        }
        return $this.Checked[$for]
    }
    [int] AskCompare([SimList] $One, [SimList] $Other) {
        if ($this.Off.tie) { return [Math]::Sign($One.Version - $Other.Version) }
        return & $this.Real['Compare-StrongboxList'] -Version $One.Version -ListHash $One.Hash -OtherVersion $Other.Version -OtherListHash $Other.Hash
    }
    [object] KeptOf($Device) {
        return [pscustomobject]@{ vaultId = $Device.Keys.VaultId; known = $Device.Keys.Known; keys = $Device.Keys.Keys; vouched = $Device.Vouched }
    }
    [object] FileOf($Device, [SimList] $List) {
        # What this device's age file in a list holds, or null.
        foreach ($entry in $List.Content.members) { if ($entry.signingKey -ceq $Device.Me.signingKey) { return $this.Files[$entry.keys] } }
        return $null
    }
    [object] AskTrust($Device) {
        $for = @($Device.List, $Device.Keys, $Device.Vouched, $Device.Id)
        if ($null -ne $Device.Trust) {
            $was = $Device.TrustFor
            if ([object]::ReferenceEquals($was[0], $for[0]) -and [object]::ReferenceEquals($was[1], $for[1]) -and [object]::ReferenceEquals($was[2], $for[2]) -and $was[3] -ceq $for[3]) { return $Device.Trust }
        }
        $trust = $null
        try { $trust = & $this.Real['Resolve-StrongboxTrust'] -Content $Device.List.Content -Kept $this.KeptOf($Device) -DeviceId $Device.Id -ListKey $this.FileOf($Device, $Device.List).keys }
        catch [ArgumentException] { throw [SimFail]::new("what the device keeps does not fit its list: $($_.Exception.Message)") }
        if ($this.Off.vouched_counts) { $trust.Vouched = [string[]]@() }
        if ($this.Off.own_former) { $trust.OwnIdFormer = $false }
        if ($this.Off.says) { $trust.Lacks = @() }
        $Device.Trust = $trust
        $Device.TrustFor = $for
        return $trust
    }
    [bool] AskCounts($Device, [string] $Name, [SimEnvelope] $Envelope) {
        if ($this.Off.distrust) { return $true }
        $taken = [string[]]@()
        $state = $this.StateOf($Device, $Name)
        if ($null -ne $state -and -not $this.Off.seen_counts) { $taken = [string[]]@(foreach ($one in $state.seen) { $one.envelopeHash }) }
        return & $this.Real['Test-StrongboxEnvelopeCounts'] -EnvelopeHash $Envelope.EnvelopeHash -DeviceId $Envelope.By -Trust $this.AskTrust($Device) -Taken $taken
    }
    [object] ByBase($Conflict) {
        if ($null -eq $Conflict) { return $null }
        return [pscustomobject]@{
            comparedWith = $Conflict.comparedWith; inForce = $Conflict.inForce; server = $Conflict.server.Base
            kept = @(foreach ($one in $Conflict.kept) { "$($one.id)|$($one.madeAt)|$($one.origin)|$($one.content.Base)" })
        }
    }
    [object] AskPlanState($Device, $Plan) {
        if ($this.Off.plan_fits) { return 'carry' }
        $name = $Plan.Name
        $records = $this.RecordsOf($Device, $name)
        $vault = $Device.List ? $Device.List.VaultId : $null
        $for = @($vault, $Device.Vault[$name], $Device.Manifest[$name], $Device.Conflicts[$name], $this.StateOf($Device, $name)) + $records
        if ($this.IsSame($Plan.CheckedFor, $for)) { return $Plan.Checked }
        $parts = $Plan.parts
        $Plan.CheckedFor = $for
        $Plan.Checked = & $this.Real['Get-StrongboxPlanState'] -Held ([pscustomobject]@{
                vaultId = $vault; vault = $for[1]; manifest = $for[2]; conflict = $this.ByBase($for[3]); state = $for[4]; records = $records
            }) -Plan ([pscustomobject]@{
                vaultId = $Plan.vaultId
                parts = [pscustomobject]@{
                    vault = $parts.vault; manifest = $parts.manifest; state = $parts.state; records = $parts.records
                    conflict = [pscustomobject]@{ before = $this.ByBase($parts.conflict.before); after = $this.ByBase($parts.conflict.after) }
                }
            })
        return $Plan.Checked
    }
    [bool] IsSame($One, $Other) {
        # Whether two lists hold the same objects, or the same texts.
        if ($null -eq $One -or $One.Count -ne $Other.Count) { return $false }
        for ($at = 0; $at -lt $One.Count; $at++) {
            if (-not [object]::ReferenceEquals($One[$at], $Other[$at]) -and -not ($One[$at] -is [string] -and $One[$at] -ceq $Other[$at])) { return $false }
        }
        return $true
    }
    [bool] AskUnfinished($Device, [string] $Name, $Record) {
        $entry = $Device.Vault[$Name]
        return & $this.Real['Test-StrongboxUnfinishedWrite'] -Record $Record -Held ([pscustomobject]@{
                Value = $entry.value; Notes = [pscustomobject]@{ owner = $entry.notes.owner; purpose = $Device.Manifest[$Name].purpose }
            })
    }
    [object] AskNewList($Device, $Add, [string[]] $Remove) {
        $kept = $this.KeptOf($Device)
        $items = @(foreach ($name in $Device.State.Keys | Sort-Object) { $Device.State[$name] })
        if ($this.Off.vouched_carried) { $kept.vouched = [string[]]@() }
        if ($this.Off.no_former_member) {
            $kept.known = @(foreach ($one in $kept.known) {
                    if ($one.former -and $Device.List.Members.Contains($one.deviceId)) { [pscustomobject]@{ deviceId = $one.deviceId; name = $one.name; signingKey = $one.signingKey; former = $false } } else { $one }
                })
        }
        if ($this.Off.superseded -or $this.Off.read_moved) {
            $items = @(foreach ($one in $items) {
                    $copy = $one.PSObject.Copy()
                    $copy.vouchedThere = @()
                    if ($this.Off.superseded) { $copy.seen = @() }
                    $copy
                })
        }
        $isOrder = $this.Off.places -or $this.Off.kept_first -or $this.Off.left_out_last -or $this.Off.earliest_stay
        $given = @{ Content = $Device.List.Content; Kept = $kept; DeviceId = $Device.Id; Item = $items }
        if ($null -ne $Add) { $given.Add = $Add }
        if ($Remove.Count) { $given.Remove = $Remove }
        $placesWere = $this.Places
        $made = $null
        $bodyWas = & $this.Real.Module { $script:StrongboxListBody }
        if ($isOrder) { $this.SetPlaces(1000000) }
        if ($isOrder -or $this.Off.full_places) { & $this.Real.Module { $script:StrongboxListBody = 1000000000 } }
        try { $made = & $this.Real['New-StrongboxListContent'] @given }
        catch [ArgumentException] { throw [SimFail]::new("no list can be made of what the device keeps: $($_.Exception.Message)") }
        finally {
            if ($isOrder) { $this.SetPlaces($placesWere) }
            & $this.Real.Module { $script:StrongboxListBody = $args[0] } $bodyWas
        }
        if ($isOrder) { $made.Size -= [long](67 * (1000000 - $placesWere) * 4 / 3) }
        if ($null -eq $made.Content) { return $made }
        if ($this.Off.former_carried) { $made.Content.former = @(foreach ($one in $made.Content.former) { if ($Device.List.Members.Contains($one.deviceId)) { $one } }) }
        if ($this.Off.keys_carried) { $made.Keys = @(foreach ($one in $made.Keys) { if ($Device.List.Keys.Contains($one.key)) { $one } }) }
        if ($this.Off.vouch) { $made.Content.vouched = [string[]]@(foreach ($hash in $made.Content.vouched) { if ($kept.vouched -ccontains $hash) { $hash } }) }
        if ($isOrder) {
            $old = @(foreach ($hash in $made.Content.vouched) { if ($kept.vouched -ccontains $hash) { $hash } })
            $fresh = @(foreach ($hash in $made.Content.vouched) { if ($kept.vouched -cnotcontains $hash) { $hash } })
            if ($this.Off.earliest_stay) { [Array]::Reverse($fresh) }
            if ($this.Off.left_out_last) {
                $times = @{}
                foreach ($one in $items) { if ($one.envelopeHash) { $times[$one.envelopeHash] = $one.updatedAt } }
                $fresh = @($fresh | Sort-Object { $times[$_] })
            }
            $every = $this.Off.kept_first ? @($fresh) + @($old) : @($old) + @($fresh)
            if (-not $this.Off.places) { $every = @($every | Select-Object -First $placesWere) }
            $made.Content.vouched = [string[]]$every
        }
        return $made
    }

    [object] ViewTable($Device, [string] $Name) {
        # What was read already. It stands as long as the list, the keys and the state of the item do.
        $for = @($this.AskTrust($Device), $Device.Keys, $this.StateOf($Device, $Name))
        $was = $Device.ViewsFor[$Name]
        if ($null -eq $was -or -not [object]::ReferenceEquals($was[0], $for[0]) -or -not [object]::ReferenceEquals($was[1], $for[1]) -or -not [object]::ReferenceEquals($was[2], $for[2])) {
            $Device.ViewsFor[$Name] = $for
            $Device.Views[$Name] = [Collections.Generic.Dictionary[object, object]]::new()
        }
        return $Device.Views[$Name]
    }
    [object] View($Device, [string] $Name, [SimEnvelope] $Envelope) {
        # An envelope as the device reads it.
        $known = $this.ViewTable($Device, $Name)
        if ($known.ContainsKey($Envelope)) { return $known[$Envelope] }
        $key = $Envelope.Key
        $content = $Envelope.Base
        $isIt = $Device.Keys.KeySet.Contains($key)
        if ($this.Off.key_hash -and $null -ne $Envelope.Dual) {
            # Without the hash of the key a device tries its keys of the epoch, in an order of its own.
            $tried = @(foreach ($one in $Envelope.Dual.Keys) { if ($Device.Keys.KeySet.Contains($one)) { $one } }) | Sort-Object -Descending:($Device.I % 2 -eq 1)
            if (@($tried).Count) { $isIt = $true; $content = $Envelope.Dual[@($tried)[0]] }
        }
        $opens = $isIt -and $null -ne $Device.Keys.KnownSet[$Envelope.By] -and (-not $Envelope.Formless -or $this.Off.payload_form) -and
            (-not $Envelope.Signer -or $this.Off.signed) -and (-not $Envelope.Moved -or $this.Off.binding)
        if ($this.Off.choices -and $Envelope.Kind -ceq 'conflict') { $opens = $false }
        $view = [pscustomobject]@{
            Kind = $Envelope.Kind; Revision = $Envelope.Revision; EnvelopeHash = $Envelope.EnvelopeHash; RecordId = $null; Settles = @(); Opens = $opens; Counts = $false
            Maker = $Envelope.By; UpdatedAt = $Envelope.UpdatedAt; Content = $null; Choices = $null; Entry = $Envelope.Revision
        }
        if ($opens) {
            # A kept or a conflict envelope settles and accepts nothing, whatever this says.
            $view.Counts = $Envelope.Kind -cne 'item' -or $this.AskCounts($Device, $Name, $Envelope)
            if ($Envelope.Kind -ceq 'conflict') { $view.Choices = @(foreach ($base in $Envelope.Choices) { $this.Contents[$base] }) }
            else { $view.Content = $this.Contents[$content] }
            if ($Envelope.RecordId) { $view.RecordId = $Envelope.RecordId }
            $view.Settles = $Envelope.Settles
        }
        $known[$Envelope] = $view
        return $view
    }
    [object[]] ViewsOf($Device, [string] $Name, $Entries) {
        $all = [object[]]::new($Entries.Count)
        $known = $this.ViewTable($Device, $Name)
        for ($at = 0; $at -lt $all.Length; $at++) { $all[$at] = $known.ContainsKey($Entries[$at]) ? $known[$Entries[$at]] : $this.View($Device, $Name, $Entries[$at]) }
        return $all
    }
    [bool] Usable($Device, [string] $Name, [SimEnvelope] $Envelope) {
        $view = $this.View($Device, $Name, $Envelope)
        return $view.Opens -and $view.Counts
    }

    [object] Item($Device, [string] $Name, [int] $Steps) {
        # What a run hands over for one item, by "What a device sends". The history is read only where the document says so.
        $state = $this.StateOf($Device, $Name)
        $current = $Device.Page[$Name]
        $held = $this.Read($Device, $Name)
        $records = $this.RecordsOf($Device, $Name)
        $conflict = $Device.Conflicts[$Name]
        $view = $null
        if ($null -ne $current) { $view = $this.View($Device, $Name, $current) }
        $asServer = $null -eq $view -or -not $view.Opens -or $view.Content.IsRemoval ? -not $held : $held -ceq $view.Content.Base
        $isRead = $records.Count -or $null -ne $conflict -or -not $asServer -or "$($current.EnvelopeHash)" -cne "$($state.envelopeHash)"
        $answered = $Device.Answered
        if ($null -ne $answered -and ($answered.Name -cne $Name -or $this.Off.settled_record)) { $answered = $null }
        $tries = [int]$Device.Refusals[$Name]
        return [pscustomobject]@{
            ItemId = $Name; State = $state; Records = $records; Conflict = $conflict; Held = $held ? $this.Contents[$held] : $null
            HasEntry = $Device.Manifest.ContainsKey($Name); Server = $view; History = $isRead ? $this.ViewsOf($Device, $Name, $Device.Past[$Name]) : $null
            Tries = $this.Off.three_tries ? 0 : $tries; Answered = $answered; Vouched = $Device.Vouched; Steps = $Steps
        }
    }

    [object] AskStep($Device, $Item) {
        $this.StepCount++
        try {
            if (-not $this.Off.Count) { return & $this.Real['Get-StrongboxSyncStep'] -Item $Item }
            return $this.AskStepOff($Device, $Item)
        }
        catch { if ($_.FullyQualifiedErrorId -like 'StrongboxSyncEndless*') { throw [SimLoop]::new($_.Exception.Message) } else { throw } }
        return $null
    }

    static [object] Fake([string] $Kind, [long] $Revision, [string] $EnvelopeHash, [bool] $Opens, $Content) {
        return [pscustomobject]@{
            Kind = $Kind; Revision = $Revision; EnvelopeHash = $EnvelopeHash; RecordId = $null; Settles = @(); Opens = $Opens; Counts = $false
            Maker = 'nobody'; UpdatedAt = $null; Content = $Content; Choices = $null; Entry = 0
        }
    }

    [object] AskStepOff($Device, $Item) {
        # The rules inside of Get-StrongboxSyncStep, each switched off by what goes in or what comes out.
        $rules = $this.Off
        $state = $Item.State
        $current = $Item.Server
        $name = $Item.ItemId
        $step = $this.Real['Get-StrongboxSyncStep']
        if ($null -eq $Item.History -or ($null -ne $current -and -not ($current.Opens -and $current.Counts))) { return & $step -Item $Item }
        $history = @($Item.History)
        $hashes = [Collections.Generic.HashSet[string]]::new()
        foreach ($one in $history) { if ($one.Kind -ceq 'item' -and $one.EnvelopeHash) { $null = $hashes.Add($one.EnvelopeHash) } }
        $isRewound = $null -ne $state -and $state.revision -gt 0 -and (-not $hashes.Contains($state.envelopeHash) -or $current.Revision -lt $state.revision)

        if ($rules.absence -and $null -eq $current -and $state.revision -gt 0 -and $null -ne $Item.Held -and -not $Item.Records.Count) {
            $Device.Vault.Remove($name); $Device.Manifest.Remove($name)
            return [pscustomobject]@{ Step = 'done'; Reason = 'removed what is not shown' }
        }
        $accepted = @{}
        foreach ($one in $history) { if ($one.Kind -ceq 'item' -and $one.Counts -and $one.RecordId -and -not $accepted[$one.RecordId]) { $accepted[$one.RecordId] = $one } }
        if ($rules.same_content -or $rules.before -or $rules.rule5 -or $rules.based_on_hash -or $rules.follower) {
            $Item.Records = @(foreach ($record in $Item.Records) {
                    $record = $record.PSObject.Copy()
                    $by = $accepted[$record.recordId]
                    if ($rules.same_content -and $by) { $record.content = $by.Content; $record.action = $by.Content.IsRemoval ? 'remove' : 'set' }
                    if ($rules.before -or ($rules.rule5 -and $by)) { $record.before = $null }
                    if ($rules.rule5 -and $by) { $record.alsoKeep = @() }
                    if ($null -ne $state -and (($rules.based_on_hash -and $record.basedOn -eq $state.revision) -or ($rules.follower -and $this.Followers[$record.recordId]))) {
                        $record.basedOn = $state.revision; $record.basedOnHash = $state.envelopeHash
                    }
                    $record
                })
        }
        if ($rules.below -and $isRewound -and $null -ne $current -and $hashes.Contains($state.envelopeHash)) {
            $wanted = $state.envelopeHash
            $lower = { param($one, $field) $copy = $one.PSObject.Copy(); $copy.$field = $current.Revision; $copy }
            $history = @(foreach ($one in $history) { $one.EnvelopeHash -ceq $wanted ? (& $lower $one Revision) : $one })
            $state = & $lower $state revision
            $state.seen = @(foreach ($one in $state.seen) { $one.envelopeHash -ceq $wanted ? (& $lower $one revision) : $one })
        }
        if ($rules.history -and $isRewound -and $current.Revision -gt $state.revision) { $history = @([SyncWorld]::Fake('item', $state.revision, $state.envelopeHash, $false, $null)) + $history }
        if (($rules.still_held -or $rules.cut) -and $null -ne $state) {
            $history += @(foreach ($one in $state.seen) { if (-not $hashes.Contains($one.envelopeHash)) { [SyncWorld]::Fake('kept', 0, $one.envelopeHash, $true, $this.Contents[$one.base]) } })
        }
        if ($rules.seen_kept -and $isRewound) {
            $state = $state.PSObject.Copy()
            $state.seen = @(foreach ($one in $state.seen) { if ($hashes.Contains($one.envelopeHash)) { $one } })
        }
        if ($rules.cw_common -and $isRewound) {
            $highest = [long]$Device.Highest[$name]
            $history = @(foreach ($one in $history) { if ($one.Revision -le $highest -and $one.Settles.Count) { $copy = $one.PSObject.Copy(); $copy.Settles = @(); $copy } else { $one } })
        }
        if ($null -ne $Item.Conflict) {
            if ($rules.server_copy) {
                $copy = $Item.Conflict.PSObject.Copy()
                $copy.server = $current.Content
                $Item.Conflict = $copy
            }
            if ($rules.settled_in_history) {
                $settled = @($history.Settles)
                $history += @(foreach ($one in $Item.Conflict.kept) { if ($settled -ccontains $one.content.Base) { [SyncWorld]::Fake('kept', 0, $null, $true, $one.content) } })
            }
        }
        $Item.State = $state
        $Item.History = $history
        $answer = & $step -Item $Item

        while ($answer.Step -ceq 'keep-in-history' -and ($rules.notes_history -or $rules.notes_no_conflict -or ($rules.asked_before -and $null -eq $Device.Late))) {
            $found = @($answer.Contents)
            if ($rules.notes_no_conflict) {
                $bases = @($found.Base)
                $other = { param($content) if ($null -ne $content -and $bases -ccontains $content.Base) { $copy = $content.PSObject.Copy(); $copy.ValueBase = "other $($content.Base)"; $copy } else { $content } }
                $Item.Held = & $other $Item.Held
                $Item.Records = @(foreach ($record in $Item.Records) { $copy = $record.PSObject.Copy(); $copy.before = & $other $record.before; $copy })
            }
            else { $Item.History = @($Item.History) + @(foreach ($one in $found) { [SyncWorld]::Fake('kept', 0, $null, $true, $one) }) }
            $answer = & $step -Item $Item
            if ($rules.asked_before) { $answer | Add-Member -NotePropertyName Late -NotePropertyValue $found; break }
        }
        if ($answer.Step -ceq 'plan') {
            if ($rules.put_back -and $answer.Vault.IsChanged -and $current.EnvelopeHash -ceq $state.envelopeHash) {
                $answer.Vault.IsChanged = $answer.Manifest.IsChanged = $false
                if (-not ($answer.State.IsChanged -or $answer.Conflict.IsChanged -or @($answer.Records.IsChanged) -contains $true)) { return [pscustomobject]@{ Step = 'done'; Reason = '' } }
            }
            if ($rules.state_after_conflict -and $isRewound -and ($answer.Conflict.IsChanged ? $answer.Conflict.After : $answer.Conflict.Before)) {
                $answer.State.After = $answer.State.Before; $answer.State.IsChanged = $false
                if (-not ($answer.Vault.IsChanged -or $answer.Conflict.IsChanged -or @($answer.Records.IsChanged) -contains $true)) { return [pscustomobject]@{ Step = 'done'; Reason = '' } }
            }
            if ($rules.never_lower) {
                foreach ($part in $answer.Records) {
                    $by = $accepted[$part.RecordId]
                    if ($null -ne $part.After -or -not $by -or $by.Revision -ge $answer.State.After.revision) { continue }
                    $after = $answer.State.After.PSObject.Copy()
                    $after.revision = $by.Revision; $after.envelopeHash = $by.EnvelopeHash; $after.base = $by.Content.Base; $after.valueBase = $by.Content.ValueBase; $after.deleted = $by.Content.IsRemoval
                    $answer.State.After = $after; $answer.State.IsChanged = $true
                }
            }
        }
        return $answer
    }

    # ================ simulated: what is written of one item

    static [string] $Del = 'DEL'
    $Fails = @{}; $FailOrder = [Collections.Generic.List[string]]::new(); $Middle; [string] $LastFault; $Origins = @{}

    [void] SetState($Device, [string] $Name, $After, $Plan) {
        $this.SeesState($Device, $Name, $After, $Plan)
        if ($null -eq $After) { $Device.State.Remove($Name) } else { $Device.State[$Name] = $After }
        if ($null -ne $After -and $After.revision -gt [long]$Device.Highest[$Name]) { $Device.Highest[$Name] = $After.revision }
        $this.Note($Device, $Name)
    }

    [object] Own4($Content) { if ($null -eq $Content) { return $null }; return $this.Contents[$Content.Base] }

    [object] ConflictFor($After, $Was) {
        # What a step says of the conflict, as the file holds it: a new kept value gets its time.
        if ($null -eq $After) { return $null }
        return [pscustomobject]@{
            comparedWith = $After.comparedWith; inForce = $After.inForce; server = $this.Own4($After.server)
            kept = @(foreach ($one in $After.kept) { [pscustomobject]@{ id = $one.id; madeAt = $one.madeAt ? $one.madeAt : $this.Time(); origin = $one.origin; content = $this.Own4($one.content) } })
        }
    }

    [object] MakePlan($Device, [string] $Name, $Answer, $Whole) {
        # The plan that is written, from the answer of Get-StrongboxSyncStep or from a discard.
        $isVault = $Answer.Vault.IsChanged
        $vaultWas = $Device.Vault[$Name]
        $entryWas = $Device.Manifest[$Name]
        $target = $isVault -and $null -ne $Answer.Vault.After ? $Answer.Vault.After.Base : ''
        $conflictWas = $Device.Conflicts[$Name]
        $state = $this.StateOf($Device, $Name)
        return [pscustomobject]@{
            vaultId = $Device.List.VaultId; Name = $Name; Whole = $Whole; IsDamaged = $false; Past = $Device.Past[$Name]; Page = $Device.Page[$Name]; Number = $this.NextNumber()
            CheckedFor = $null; Checked = $null
            Then = [Collections.Generic.HashSet[string]]::new($this.Server.History[$Name].Bases)
            parts = [pscustomobject]@{
                vault = [pscustomobject]@{ before = $vaultWas; after = $isVault ? $this.VaultEntry($target) : $vaultWas }
                manifest = [pscustomobject]@{ before = $entryWas; after = $isVault ? $this.ManifestEntry($target) : $entryWas }
                conflict = [pscustomobject]@{ before = $conflictWas; after = $Answer.Conflict.IsChanged ? $this.ConflictFor($Answer.Conflict.After, $conflictWas) : $conflictWas }
                state = [pscustomobject]@{ before = $state; after = $Answer.State.IsChanged ? $Answer.State.After : $state }
                records = @(foreach ($one in $Answer.Records) { [pscustomobject]@{ recordId = $one.RecordId; before = $one.Before; after = $one.After; IsChanged = $one.IsChanged } })
            }
        }
    }

    [void] Commit($Device, [string] $Name, $Answer, $Whole) {
        # Under the vault lock: is the item still as it was read, then the plan, then what it says.
        $plan = $this.MakePlan($Device, $Name, $Answer, $Whole)
        $this.SeesPlan($Device, $Name, $plan)
        if ($this.Off.one_step) { $this.OneByOne($Device, $plan); return }
        $this.Place($Device, $Name, 'before the lock', $false)
        if ($this.AskPlanState($Device, $plan) -cne 'carry') { $this.Tally('looked at anew'); return }
        try { $this.AskWrite($Device, $Name, 'plan') }
        catch [SimRefused] {
            if ($this.Off.refused) { throw }
            $null = $Device.Waits.Add($Name)
            return
        }
        $Device.Plans[$Name] = $plan
        $this.Tally('plans')
        $this.Place($Device, $Name, 'plan written', $true)
        $this.Carry($Device, $plan, $true)
    }

    [void] OneByOne($Device, $Plan) {
        # Without a plan: the writes one after the other, and the lock is free between them. A value that is taken goes into the vault first. Where
        # a record leaves or the item was rewound, the vault comes last.
        $name = $Plan.Name
        $parts = $Plan.parts
        $was = $parts.state.before
        $isLast = $null -ne ($parts.records | Where-Object { $_.IsChanged -and $null -eq $_.after }) -or
            ($null -ne $was -and $was.revision -gt 0 -and ([long]$Plan.Page.Revision -lt $was.revision -or @($Plan.Past.EnvelopeHash) -cnotcontains $was.envelopeHash))
        foreach ($what in $isLast ? ('records', 'state', 'conflict', 'vault') : ('vault', 'state', 'conflict', 'records')) {
            $this.Place($Device, $name, "one by one, before: $what", $false)
            switch ($what) {
                'records' { foreach ($part in $parts.records) { if ($part.IsChanged) { $null = $this.SetRecord($Device, $Plan, $part) } } }
                'state' { if (-not [object]::ReferenceEquals($parts.state.before, $parts.state.after)) { $this.SetState($Device, $name, $parts.state.after, $Plan) } }
                'conflict' { $this.SetConflict($Device, $name, $parts.conflict.after) }
                'vault' {
                    if (-not [object]::ReferenceEquals($parts.vault.before, $parts.vault.after) -or -not [object]::ReferenceEquals($parts.manifest.before, $parts.manifest.after)) {
                        $this.Put($Device, $name, $parts.vault.after, $parts.manifest.after, '', $null, $false)
                    }
                }
            }
        }
        $this.Place($Device, $name, 'one by one, after all', $false)
    }

    [void] SetConflict($Device, [string] $Name, $After) { if ($null -eq $After) { $Device.Conflicts.Remove($Name) } else { $Device.Conflicts[$Name] = $After } }

    [bool] SetRecord($Device, $Plan, $Part) {
        for ($at = 0; $at -lt $Device.Records.Count; $at++) {
            $record = $Device.Records[$at]
            if ($record.recordId -cne $Part.recordId) { continue }
            if ($null -eq $Part.after) { $Device.Records.RemoveAt($at); return $true }
            $copy = $null -ne $Plan.Whole -and $Plan.Whole[$Part.recordId] ? $Plan.Whole[$Part.recordId] : $record.PSObject.Copy()
            $copy.basedOn = $Part.after.basedOn
            $copy.basedOnHash = $Part.after.basedOnHash
            $copy.after = $Part.after.after
            $Device.Records[$at] = $copy
            return $true
        }
        return $false
    }

    [void] Carry($Device, $Plan, [bool] $HasPlaces) {
        # Carries a plan out and removes it. Doing it twice gives the same.
        $name = $Plan.Name
        $parts = $Plan.parts
        if ($this.AskPlanState($Device, $Plan) -cne 'carry') { $this.Drop($Device, $Plan); return }
        try {
            foreach ($what in $this.Off.seen_last ? ('state', 'vault', 'records', 'conflict') : ('vault', 'records', 'conflict', 'state')) {
                switch ($what) {
                    'vault' {
                        $isSame = [object]::ReferenceEquals($parts.vault.before, $parts.vault.after) -and [object]::ReferenceEquals($parts.manifest.before, $parts.manifest.after)
                        if (-not $isSame) { $this.Put($Device, $name, $parts.vault.after, $parts.manifest.after, '', $this.StoreText($Device, $name), $HasPlaces) }
                    }
                    'records' {
                        foreach ($part in $parts.records) {
                            if (-not $part.IsChanged) { continue }
                            $this.AskWrite($Device, $name, 'record')
                            if ($this.SetRecord($Device, $Plan, $part) -and $HasPlaces) { $this.Place($Device, $name, 'in the plan: record', $true) }
                        }
                    }
                    'conflict' {
                        if (-not [object]::ReferenceEquals($parts.conflict.before, $parts.conflict.after)) {
                            $this.AskWrite($Device, $name, 'conflict')
                            $this.SetConflict($Device, $name, $parts.conflict.after)
                            if ($HasPlaces) { $this.Place($Device, $name, 'in the plan: conflict', $true) }
                        }
                    }
                    'state' {
                        if (-not [object]::ReferenceEquals($parts.state.before, $parts.state.after) -and $null -ne $Device.State) {
                            $this.AskWrite($Device, $name, 'last seen')
                            $this.SetState($Device, $name, $parts.state.after, $Plan)
                            if ($HasPlaces) { $this.Place($Device, $name, 'in the plan: last seen', $true) }
                        }
                    }
                }
            }
        }
        catch [SimUnfit] { $this.Drop($Device, $Plan); return }
        catch [SimRefused] {
            if ($this.Off.refused) { throw }
            $null = $Device.Waits.Add($name)
            $this.Drop($Device, $Plan)
            return
        }
        $Device.Plans.Remove($name)
        $this.Note($Device, $name)
        if ($null -ne $this.Log) { $this.Say("D$($Device.I) carried out $($name): holds $($this.Show($this.Held($Device, $name))), last seen $($this.StateOf($Device, $name).revision), kept $($this.ShowKept($Device, $name)), $($this.RecordsOf($Device, $name).Count) records") }
    }

    [void] Drop($Device, $Plan) {
        # Only the values that the plan keeps join the conflict, as older ones. Where they cannot, it stays.
        $name = $Plan.Name
        $this.Tally('a plan is dropped')
        $this.Say("D$($Device.I) drops a plan of $name")
        $this.Note($Device, $name)
        $conflict = $Device.Conflicts[$name]
        $have = @($conflict.kept.id)
        $more = @(if (-not $this.Off.plan_keeps) { foreach ($one in $Plan.parts.conflict.after.kept) { if ($have -cnotcontains $one.id) { $one } } })
        if ($more.Count) {
            try { $this.AskWrite($Device, $name, 'conflict') }
            catch [SimRefused] {
                $this.Tally('a plan stays')
                $null = $Device.Waits.Add($name)
                if ($this.Off.plan_stays) { throw }
                return
            }
            $Device.Conflicts[$name] = [pscustomobject]@{
                comparedWith = $conflict.comparedWith; inForce = $conflict ? $conflict.inForce : 'server'; server = $conflict.server; kept = @($conflict.kept | Where-Object { $_ }) + $more
            }
        }
        $Device.Plans.Remove($name)
    }

    [void] Finish($Device, [string] $Who) {
        # Whoever changes something of the device next finishes each plan that is there, or drops it.
        if ($this.Off.plan_first -and $Who -cne 'run') { return }
        foreach ($name in @($Device.Plans.Keys | Sort-Object)) {
            $plan = $Device.Plans[$name]
            if ($plan.IsDamaged) {
                if ($this.Off.damaged) { throw [SimRefused]::new('plan') }
                continue
            }
            $this.Tally('a plan finished later')
            # What only the history held is gone when the server went back since, and the plan's own half of a write is no value.
            foreach ($base in $plan.Then) { if (-not $this.Server.History[$name].Bases.Contains($base)) { $null = $this.Allowed.Add($base) } }
            $half = $Device.Vault[$name]
            if ($null -ne $half -and $half.value -ceq $plan.parts.vault.after.value -and $Device.Manifest[$name].purpose -ceq $plan.parts.manifest.before.purpose) {
                $base = $this.Held($Device, $name)
                $null = $this.Halves.Add($base)
                if ($half.value -cne $plan.parts.vault.before.value) { $null = $this.Allowed.Add($base) }
            }
            $before = $this.Begin()
            try { $this.Carry($Device, $plan, $Who -ceq 'run') } finally { $this.End($before, 'finish a plan', $false) }
        }
    }

    # ---- a change by a person or a program

    [object] MakeRecord([string] $Name, [string] $Base, $State, [string] $After, [string] $Before, $Settles, $Also, [bool] $IsPick) {
        $id = $this.NewId()
        $this.Changes[$id] = $Base
        return [pscustomobject]@{
            n = $Name; recordId = $id; action = $Base -ceq $this.Removed ? 'remove' : 'set'
            basedOn = $null -eq $State ? 0L : $State.revision; basedOnHash = $State.envelopeHash; after = $After ? $After : $null; IsPick = $IsPick
            content = $this.Contents[$Base]; before = $Before ? $this.Contents[$Before] : $null
            settles = [string[]]@($Settles); alsoKeep = @(foreach ($base in $Also) { $this.Contents[$base] })
        }
    }

    [object] Change($Device, [string] $Name, $Spec) { return $this.Change($Device, $Name, $Spec, @{}) }

    [object] Change($Device, [string] $Name, $Spec, [hashtable] $With) {
        # Spec is Del, the base of a content, or V, O and P for value, owner and purpose, each of them Keep where the change does not give it.
        # With can hold Settles, Also, IsPick, Stop (after the record, the value or the notes) and Shown with the Rule that compares it.
        $shown = $With.Shown
        $rule = $With.Rule ? $With.Rule : 'shown_change'
        if ($null -eq $shown) { $shown = $this.PageSeen }
        $this.PageSeen = $null
        try { $this.Finish($Device, 'save') } catch [SimRefused] { return $null }
        if ($null -ne $shown -and -not $this.Off[$rule] -and -not $this.AskFits($Device, $Name, $shown.Text, @(), $null)) { $this.Tally('asked again'); return $null }
        $this.Note($Device, $Name)
        $have = $this.Under["$($Device.I)|$Name"].Have
        $now = $this.Held($Device, $Name)
        $isSpec = $Spec -is [hashtable]
        if (-not $this.Off.large_refused -and $isSpec -and ("$($Spec.V)".StartsWith('BIG', [StringComparison]::Ordinal) -or ($Spec.V -ceq [SyncWorld]::AsIs -and $this.IsLarge($now)))) { return $null }

        $mine = $this.RecordsOf($Device, $Name)
        $newest = $mine.Count ? $mine[-1] : $null
        if ($null -ne $newest) {
            $held = $this.Read($Device, $Name)
            $wanted = $newest.content.IsRemoval ? '' : $newest.content.Base
            if ($held -cne $wanted -and ($this.Off.finish_only_over -or $this.AskUnfinished($Device, $Name, $newest))) {
                if ($held -and -not $this.Off.finish_only_over) { $null = $this.Halves.Add($held) }
                $before = $this.Begin()
                try { $this.Put($Device, $Name, $this.VaultEntry($newest.content.Base), $this.ManifestEntry($newest.content.Base), '', $null, $false) }
                catch [SimRefused] {
                    $this.Tally('the write of a record is refused again')
                    if ($this.Off.finish_refused) { return $null }
                }
                finally { $this.End($before, 'finish a stopped write', $null -eq $Device.State) }
            }
        }
        $held = $this.Read($Device, $Name)
        if ($this.Off.store_read) {
            if ($null -ne $newest) { $held = $newest.content.IsRemoval ? '' : $newest.content.Base }
            elseif ($Device.LastDone.ContainsKey($Name)) { $held = $Device.LastDone[$Name] -ceq $this.Removed ? '' : $Device.LastDone[$Name] }
        }
        $base = ''
        if ($isSpec) {
            $is = $held ? $this.Contents[$held] : $null
            $value = $Spec.V
            if ($value -ceq [SyncWorld]::AsIs) {
                if ($null -eq $is) { return $null }
                $value = $is.Value
            }
            $owner = $Spec.O
            if ($owner -ceq [SyncWorld]::AsIs) { $owner = $this.Off.keep_notes ? $null : $is.Notes.owner }
            $purpose = $Spec.P
            if ($purpose -ceq [SyncWorld]::AsIs) { $purpose = $this.Off.keep_notes ? $null : $null -ne $is ? $is.Notes.purpose : $this.Off.manifest ? $null : $Device.Manifest[$Name].purpose }
            $base = $this.Content($value, $owner, $purpose)
        }
        else {
            $base = $Spec -ceq [SyncWorld]::Del ? $this.Removed : $Spec
            if ($base -ceq $this.Removed -and -not $held -and -not $With.IsPick) { return $null }
        }
        $state = $this.StateOf($Device, $Name)
        $record = $this.MakeRecord($Name, $base, $state, $newest.recordId, $held, $With.Settles, $With.Also, [bool]$With.IsPick)
        if ($null -ne $newest) { $this.Followers[$record.recordId] = $true }
        if ($null -ne $this.Log) { $this.Say("D$($Device.I) changes $Name to $($this.Show($base)), based on $($record.basedOn), before $($this.Show($held)), pick $([bool]$With.IsPick), stop $($With.Stop)") }

        $isMade = $false
        $before = $this.Begin()
        try {
            $this.AskWrite($Device, $Name, 'record')
            $Device.Records.Add($record)
            $isMade = $true
            if ($With.Stop -cne 'record') {
                $this.Put($Device, $Name, $this.VaultEntry($base), $this.ManifestEntry($base), $With.Stop, $null, $false)
                if ($null -eq $Device.State -and -not $mine.Count) { $null = $Device.Records.Remove($record); $Device.LastDone[$Name] = $base }
            }
        }
        catch [SimStop] { $this.Say('the save breaks off') }
        catch [SimRefused] { $this.Say('not saved yet') }
        finally { $this.End($before, 'change', $null -eq $Device.State) }
        if (-not $isMade) { return $null }
        $this.KnowsAtChange($Device, $Name, $record, $mine, $shown, $have, $state)
        return $record
    }

    [string[]] There($Device, [string] $Name) {
        # Every content that the device has of the item: in the vault, in the open records, in the conflict, and the last seen.
        $conflict = $Device.Conflicts[$Name]
        $all = @($this.Held($Device, $Name); $this.StateOf($Device, $Name).base; foreach ($one in $this.RecordsOf($Device, $Name)) { $one.content.Base }; $conflict.server.Base; $conflict.kept.content.Base)
        return [string[]]@(foreach ($base in $all) { if ($base) { $base } }) | Select-Object -Unique
    }

    [string] OwnSide($Device, [string] $Name) {
        if (-not $this.Off.open_record) { $mine = $this.RecordsOf($Device, $Name); if ($mine.Count) { return $mine[-1].content.Base } }
        $held = $this.Read($Device, $Name)
        if ($held) { return $held }
        if ($this.StateOf($Device, $Name).deleted) { return $this.Removed }
        return ''
    }

    [object] HeldNow($Device, [string] $Name, $More, $Waiting) {
        $state = $this.StateOf($Device, $Name)
        $own = $this.OwnSide($Device, $Name)
        return [pscustomobject]@{
            Contents = [string[]]@(@($this.There($Device, $Name)) + @($More) | Where-Object { $_ }); Own = $own ? $own : $null
            LastSeen = $state.envelopeHash ? [pscustomobject]@{ envelopeHash = $state.envelopeHash; base = $state.base; deleted = $state.deleted } : $null
            RecordIds = [string[]]@(foreach ($one in $this.RecordsOf($Device, $Name)) { if (-not $one.IsPick) { $one.recordId } }); Waiting = $Waiting
        }
    }

    [object] AskShown($Device, [string] $Name, $Choices, $Visible, $More, $Waiting) {
        # What was shown, as the text that the decision carries, and what the judge needs of it.
        $given = @{ Held = $this.HeldNow($Device, $Name, $More, $Waiting); Choices = @(foreach ($base in $Choices) { [pscustomobject]@{ Base = $base } }); Visible = [string[]]@($Visible) }
        return @{ Text = & $this.Real['New-StrongboxShown'] @given; Seen = [Collections.Generic.HashSet[string]]::new([string[]]@($Visible)); Hash = $this.StateOf($Device, $Name).envelopeHash }
    }

    [bool] AskFits($Device, [string] $Name, [string] $Text, $More, $Waiting) {
        $held = $this.HeldNow($Device, $Name, $More, $Waiting)
        if ($this.Off.counted) {
            # Without the rule all that was counted is taken for seen.
            $was = & $this.Real['Read-StrongboxShown'] -Shown $Text
            $Text = & $this.Real['New-StrongboxShown'] -Choices @() -Visible ([string[]]@($was.Visible) + [string[]]@($was.Counted)) -Held ([pscustomobject]@{
                    Contents = [string[]]@(); Own = $null; LastSeen = [pscustomobject]@{ envelopeHash = $was.LastSeen; base = $null; deleted = $false }; RecordIds = $was.RecordIds; Waiting = $was.Waiting
                })
        }
        return & $this.Real['Test-StrongboxShown'] -Shown $Text -Held $held
    }

    [object] Sight($Device, [string] $Name) {
        # A page shows what the device holds. All else that it has is only counted.
        $held = $this.Held($Device, $Name)
        $eyes = @($held ? $held : $this.Removed)
        $mine = $this.RecordsOf($Device, $Name)
        if ($mine.Count) { $eyes += $mine[-1].content.Base }
        return $this.AskShown($Device, $Name, @(), @($eyes | Select-Object -Unique), @(), $null)
    }

    [void] Gap($Device, [string] $Name) {
        # Time passes between showing and deciding.
        if ($null -ne $this.Hook) { $null = & $this.Hook $Device $Name 'shown' $false }
        if ($this.Quiet -or $this.Chance() -ge .3) { return }
        $this.Tally('something happens before a decision')
        $x = $this.Chance()
        if ($x -lt .3) { $this.Meanwhile($Device); $null = $this.Sync($Device) }
        elseif ($x -lt .5) { $this.Meanwhile($Device) }
        elseif ($x -lt .7) { $null = $this.Sync($Device) }
        elseif ($x -lt .85) { $this.ChangeSomething($Device, $Name, '') }
        elseif ($x -lt .95) { $this.WriteOutside($Device, $Name, $true) }
        elseif (-not $Device.Busy) { $null = $this.LeaveGuarded($Device) }
    }

    [object] Page($Device, [string] $Name, $Spec, [string] $Rule) {
        # A change or a removal that a person makes from something shown, such as the web page.
        $shown = $this.Sight($Device, $Name)
        $this.Gap($Device, $Name)
        return $this.Change($Device, $Name, $Spec, @{ Shown = $shown; Rule = $Rule })
    }

    [hashtable] AnySpec() {
        $value = $this.Chance() -lt .2 ? $this.OneOf(('s1', 's2')) : "v$($this.NextNumber())"
        $owner = $this.Chance() -lt .5 ? [SyncWorld]::AsIs : $this.OneOf(($null, 'o1', 'o2'))
        $purpose = $this.Chance() -lt .5 ? [SyncWorld]::AsIs : $this.OneOf(($null, "p$($this.NextNumber())"))
        return @{ V = $value; O = $owner; P = $purpose }
    }

    [void] ChangeSomething($Device, [string] $Name, [string] $Stop) {
        if ($this.Chance() -lt .3) { $eyesNow = $this.Sight($Device, $Name); $this.Gap($Device, $Name); $this.PageSeen = $eyesNow }
        $x = $this.Chance()
        $keep = [SyncWorld]::AsIs
        $spec = if ($x -lt .7) { $this.AnySpec() } elseif ($x -lt .85) { @{ V = $keep; O = $this.OneOf(($keep, $null, 'o1')); P = "p$($this.NextNumber())" } } else { [SyncWorld]::Del }
        $null = $this.Change($Device, $Name, $spec, @{ Stop = $Stop })
        $this.PageSeen = $null
    }

    [void] WriteOutside($Device, [string] $Name, [bool] $IsExcused) {
        # A writer past Strongbox: an old module, or another program. What is gone by it is no fault of the step around it.
        $was = $IsExcused ? $this.OnDevices() : $null
        $entry = $Device.Vault[$Name]
        $y = $this.Chance()
        if ($this.Chance() -lt .05) { $this.WriteVault($Device, $Name, "BIG$($this.NextNumber())", $null) }
        elseif ($y -lt .4 -or $null -eq $entry) { $this.WriteVault($Device, $Name, "w$($this.NextNumber())", $null) }
        elseif ($y -lt .6) { $this.WriteVault($Device, $Name, $entry.value, $null) }
        elseif ($y -lt .8) { $Device.Manifest[$Name] = [pscustomobject]@{ purpose = "p$($this.NextNumber())" }; $this.Note($Device, $Name) }
        else { $this.WriteVault($Device, $Name, $null, $null) }
        $this.Say("D$($Device.I) past Strongbox: $Name is $($this.Show($this.Held($Device, $Name)))")
        if ($IsExcused) { foreach ($base in $this.GoneSince($was)) { $null = $this.Allowed.Add($base) } }
    }
    [void] WriteVault($Device, [string] $Name, $Value, $OwnerNote) {
        if ($null -eq $Value) { $Device.Vault.Remove($Name) } else { $Device.Vault[$Name] = [pscustomobject]@{ value = $Value; notes = [pscustomobject]@{ owner = $OwnerNote } } }
        $this.Note($Device, $Name)
    }

    # ---- a content without the form, and what does not open

    [string[]] Large($Device, [string] $Name) {
        $all = @($this.Held($Device, $Name); foreach ($one in $this.RecordsOf($Device, $Name)) { $one.content.Base; $one.before.Base; $one.alsoKeep.Base }; $Device.Conflicts[$Name].kept.content.Base)
        return [string[]]@(foreach ($base in $all) { if ($this.IsLarge($base)) { $base } })
    }

    [bool] Discard($Device, [string] $Name) {
        # A person drops what is too large, after the device has shown it. All else stays.
        if ($null -eq $Device.State -or $Device.Busy -or $this.Off.discard) { return $false }
        try {
            $this.Finish($Device, 'save')
            $shown = $this.Large($Device, $Name)
            if (-not $shown.Count -or $Device.Plans.ContainsKey($Name)) { return $false }
            $this.Gap($Device, $Name)
            $this.Finish($Device, 'save')
            if ($null -eq $Device.State -or $Device.Plans.ContainsKey($Name)) { return $false }
            $out = $this.Off.shown_discard ? $this.Large($Device, $Name) : $shown
            $this.Dropped.UnionWith([string[]]$shown)
            $this.Say("D$($Device.I) discards from $Name")
            $before = $this.Begin()
            try { $this.Discards($Device, $Name, $out) } finally { $this.End($before, 'discard', $false) }
        }
        catch [SimRefused] { return $false }
        return $true
    }

    [void] Discards($Device, [string] $Name, [string[]] $Out) {
        $records = [Collections.Generic.List[object]]::new()
        foreach ($one in $this.RecordsOf($Device, $Name)) {
            $copy = $one.PSObject.Copy()
            $copy.alsoKeep = @(foreach ($content in $one.alsoKeep) { if ($Out -cnotcontains $content.Base) { $content } })
            if ($Out -ccontains $one.before.Base) { $copy.before = $null }
            $records.Add($copy)
        }
        $had = $Device.Conflicts[$Name]
        $work = @{ Kept = @($had.kept | Where-Object { $_ -and $Out -cnotcontains $_.content.Base }); InForce = $had ? $had.inForce : 'server'; IsNew = $null -eq $had }
        $known = [Collections.Generic.HashSet[string]]::new()
        foreach ($envelope in $this.Server.History[$Name].Entries) {
            if (-not $this.CanOpen($Device, $envelope)) { continue }
            if ($envelope.Kind -ceq 'conflict') { $known.UnionWith($envelope.Choices) } else { $null = $known.Add($envelope.Base) }
        }
        $gone = [Collections.Generic.HashSet[string]]::new()
        # A record that goes: what follows it takes over what it was based on, and its other values are known or kept.
        $drop = {
            param($Record, $IsContentKept)
            $null = $gone.Add($Record.recordId)
            $others = @(foreach ($one in $records) { if (-not $gone.Contains($one.recordId)) { $one.content.Base; $one.before.Base; $one.alsoKeep.Base } })
            $keep = @(if ($IsContentKept) { $Record.content }; foreach ($content in @($Record.before) + @($Record.alsoKeep)) { if ($null -ne $content -and -not $known.Contains($content.Base) -and $others -cnotcontains $content.Base) { $content } })
            foreach ($content in $keep) {
                if ($work.Kept.id -cnotcontains $content.Base) { $work.Kept = @([pscustomobject]@{ id = $content.Base; madeAt = $this.Time(); origin = 'record'; content = $content }) + $work.Kept }
            }
            if ($IsContentKept) { $work.InForce = $Record.content.Base }
            foreach ($one in $records) { if ($one.after -ceq $Record.recordId) { $one.after = $Record.after; $one.basedOn = $Record.basedOn; $one.basedOnHash = $Record.basedOnHash } }
        }
        foreach ($record in @($records)) { if ($Out -ccontains $record.content.Base) { & $drop $record $false } }
        if ($null -ne $had -and -not $this.Off.joins_first) {
            foreach ($record in @($records)) {
                if ($gone.Contains($record.recordId)) { continue }
                if ($record.IsPick) { break }
                & $drop $record $true
            }
        }
        if ($work.InForce -cne 'server' -and $work.Kept.id -cnotcontains $work.InForce) { $work.InForce = 'server' }
        $left = @(foreach ($record in $records) { if (-not $gone.Contains($record.recordId)) { $record } })
        $held = $this.Held($Device, $Name)
        $target = $null
        if ($held -and $Out -ccontains $held) {
            $target = if ($left.Count) { $left[-1].content }
            elseif ($this.Off.discard_server) { $null }
            elseif ($work.InForce -cne 'server') { ($work.Kept | Where-Object { $_.id -ceq $work.InForce }).content }
            else { $had.server }
            if ($target.IsRemoval) { $target = $null }
        }
        $whole = @{}
        foreach ($record in $left) { $whole[$record.recordId] = $record }
        $this.Commit($Device, $Name, [pscustomobject]@{
                Vault = [pscustomobject]@{ IsChanged = [bool]($held -and $Out -ccontains $held); After = $target }
                State = [pscustomobject]@{ IsChanged = $false }
                Conflict = [pscustomobject]@{
                    IsChanged = $true
                    After = $work.Kept.Count ? [pscustomobject]@{ comparedWith = $had.comparedWith; inForce = $work.InForce; server = $had.server; kept = $work.Kept } : $null
                }
                Records = @(foreach ($one in $this.RecordsOf($Device, $Name)) {
                        $new = $whole[$one.recordId]
                        [pscustomobject]@{
                            RecordId = $one.recordId; IsChanged = $true; Before = [pscustomobject]@{ basedOn = $one.basedOn; basedOnHash = $one.basedOnHash; after = $one.after }
                            After = $new ? [pscustomobject]@{ basedOn = $new.basedOn; basedOnHash = $new.basedOnHash; after = $new.after } : $null
                        }
                    })
            }, $whole)
    }

    [void] Tear($Device, [string] $Name) { $Device.Conflicts.Remove($Name); $null = $Device.Torn.Add($Name) }    # the file of an open conflict is damaged
    [bool] DiscardTorn($Device, [string] $Name) {
        # A run first reads the envelope on the server, and the choices there become older kept values.
        try { $null = $this.Runs($Device, 'torn', @($Name)) } catch [SimStop] { return $false } catch [SimRefused] { return $false }
        return $true
    }

    # ================ simulated: the server

    [object] Box($Device) { if ($null -ne $this.Lie -and $this.Lie.Who -contains $Device.I) { return $this.Lie }; return $this.Server }

    [void] TellLie([SimList] $List, [int[]] $Who, [hashtable] $More) {
        # A server that shows some devices another list, or keeps what they send apart from the rest.
        $made = [pscustomobject]@{ List = $List; Stops = @(); Who = $Who; Drops = $false; Gone = @(); Anyway = $false; Refuses = $false }
        foreach ($name in $More.Keys) { $made.$name = $More[$name] }
        $this.Lie = $made
    }

    [int] Code([bool] $IsRight, [string] $From) {
        # What the count of failed sign-ins of an address makes of a request: 200, 401 or 429. Somebody at the address of the devices can go on failing.
        $this.Clock++
        if ($this.Noisy) { for ($i = 0; $i -lt 10; $i++) { $null = $this.Failing($false, 'home') } }
        return $this.Failing($IsRight, $From)
    }
    [int] Failing([bool] $IsRight, [string] $From) {
        if ($this.Fails.ContainsKey($From) -and $this.Clock -ge $this.Fails[$From][0] + 600) { $this.Fails.Remove($From); $null = $this.FailOrder.Remove($From) }
        if ($this.Fails.ContainsKey($From) -and $this.Fails[$From][1] -ge 10 -and -not ($IsRight -and -not $this.Off.valid_first)) { return 429 }
        if ($IsRight) { return 200 }
        if (-not $this.Fails.ContainsKey($From)) {
            if ($this.Fails.Count -ge 1000) { $this.Fails.Remove($this.FailOrder[0]); $this.FailOrder.RemoveAt(0) }
            $this.Fails[$From] = @($this.Clock, 0)
            $this.FailOrder.Add($From)
        }
        $this.Fails[$From][1]++
        return 401
    }

    [bool] IsFull() { $sum = 0L; foreach ($n in $this.Server.Bytes.Values) { $sum += $n }; return $sum -ge [SyncWorld]::Disk }
    [int] SizeOf([string] $Base) { $value = $this.Value($Base); return $value -and ($value.StartsWith('evil') -or $value.StartsWith('dual')) ? $this.Big : 1000 }
    [bool] HasRoom([string] $Who, [bool] $IsNew, [long] $Size) {
        return -not $this.IsFull() -and (-not $IsNew -or $this.Off.new_items -or [int]$this.Server.Made[$Who] -lt $this.ItemLimit) -and ($this.Off.room -or [long]$this.Server.Bytes[$Who] + $Size -le $this.Room)
    }
    [void] Took([string] $Who, [bool] $IsNew, [long] $Size, [long] $Need) {
        # Need is no rule: the bytes without copies of what the history held already.
        if ($IsNew) { $this.Server.Made[$Who]++ }
        $this.Server.Bytes[$Who] = [long]$this.Server.Bytes[$Who] + $Size
        $this.Server.Need[$Who] = [long]$this.Server.Need[$Who] + $Need
    }
    [string] Wearer($Device) {
        # The ID that the server gives to the token of a device.
        $id = $null -ne $this.Server.List ? $this.Entry($Device, $this.Server.List) : ''
        return $id ? $id : $Device.Id
    }
    [void] Afford($Device, [bool] $IsNew, [long] $Size, [long] $Need) {
        $who = $this.Wearer($Device)
        if ($this.HasRoom($who, $IsNew, $Size)) { return }
        if (-not $this.Off.room -and [long]$this.Server.Bytes[$who] + $Size -gt $this.Room -and [long]$this.Server.Need[$who] + $Need -le $this.Room) { $this.Bad('a device has no room, and what it alone had to store would fit') }
        throw [SimNoRoom]::new('507')
    }

    [bool] PutList([SimList] $List, [string] $MadeFrom, $Box, [string] $From) {
        # PUT /v2/list. Needs no token.
        if ($null -eq $Box) { $Box = $this.Server }
        $now = $Box.List
        if ($Box.Drops) { return $true }                    # answered with 200 and stored nowhere
        if ($List.RequestSize -gt 1048576 -or $this.IsFull() -or $null -eq $now) { return $false }
        $answer = $this.AskList($List, $this.OwnerPair.PublicKey, $now.VaultId)
        if ($this.Code($answer.Signed -or [bool]$this.Off.owner_server, $From) -ne 200) { return $false }
        if ($answer.Signed -and -not $answer.Right) { $this.Tally("400 for a list: $($answer.Fault)"); return $false }
        if ($List.Hash -ceq $now.Hash) { return $true }
        if ($MadeFrom -and -not $this.Off.made_from -and $MadeFrom -cne $now.Hash) { return $false }
        if (-not $this.Off.server_order -and $this.AskCompare($List, $now) -le 0) { return $false }
        $Box.List = $List
        $Box.Stops = @(if (-not $this.Off.stop_stays) {
                foreach ($stop in $Box.Stops) {
                    $who, $by = $stop.Split('|')
                    if ($List.Members.Contains($who) -and ($this.Off.stop_ends -or $List.Members.Contains($by))) { $stop }
                }
            })
        if ([object]::ReferenceEquals($Box, $this.Server)) { $this.ConflictsToHistory($List.Members, '') }
        return $true
    }

    [void] ConflictsToHistory($Members, [string] $Gone) {
        # The open conflicts of a device that is no member any more go into the history.
        foreach ($at in @($this.Server.ConflictOf.Keys | Sort-Object)) {
            $of = $this.Server.ConflictOf[$at]
            if ($Gone ? $of.By -cne $Gone : $Members.Contains($of.By)) { continue }
            $name, $slot = $at.Split('|')
            $choices = $this.Server.Conflicts[$at]
            $this.Server.ConflictOf.Remove($at); $this.Server.ConflictSize.Remove($at); $this.Server.Conflicts.Remove($at)
            if ($null -ne $choices) {
                $this.Server.History[$name].Add([SimEnvelope]@{ Kind = 'conflict'; EnvelopeHash = $this.NewHash(); Choices = $choices; By = $of.By; Key = $of.Key; UpdatedAt = $this.Time(); Forged = $slot.StartsWith('thief') })
            }
        }
    }

    [bool] HasStop($Box, [string] $Who) { foreach ($stop in $Box.Stops) { if ($stop.StartsWith("$Who|", [StringComparison]::Ordinal)) { return $true } }; return $false }
    [bool] Token([string] $Id) { return $this.Server.List.Members.Contains($Id) -and -not $this.HasStop($this.Server, $Id) }

    [bool] Store([string] $Name, [SimEnvelope] $Envelope, [bool] $IsHonestServer) {
        # An envelope that no device of the person sent. An honest server takes only the next revision, and only what has room.
        $now = $this.Server.Items[$Name]
        if ($IsHonestServer) {
            if (-not $this.Off.compare -and $Envelope.Revision -ne [long]$now.Revision + 1) { return $false }
            if (-not $this.HasRoom($Envelope.By, $null -eq $now, $Envelope.Size)) { return $false }
            $this.Took($Envelope.By, $null -eq $now, $Envelope.Size, $Envelope.Size)
        }
        if ($null -eq $this.Server.History[$Name]) { $this.Server.History[$Name] = [SimHistory]::new() }
        $this.Server.Items[$Name] = $Envelope
        $this.Server.History[$Name].Add($Envelope)
        return $true
    }

    # ================ simulated: lists and members

    [object] NewIdentity([string] $Name) {
        $seed = $this.NewId()
        $bytes = [Convert]::FromHexString([SyncWorld]::Hash("one $seed") + [SyncWorld]::Hash("two $seed"))
        return [pscustomobject]@{
            deviceId = $this.NewId(); name = $Name; publicKey = "age1$seed"; tokenHash = [SyncWorld]::Hash("token $seed")
            signingKey = 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE' + [Convert]::ToBase64String($bytes).Substring(0, 85) + 'A=='
        }
    }

    [string] Entry($Device, [SimList] $List) {
        # The ID under which a list has the keys and the token of this device. One join that was signed twice gives two IDs with the same keys.
        if ($List.Members.Contains($Device.Id)) { return $Device.Id }
        foreach ($one in $List.Content.members) { if ($one.signingKey -ceq $Device.Me.signingKey) { return $one.deviceId } }
        return ''
    }

    [bool] IsRight($Device, [SimList] $List) {
        # Whether a list with the owner's signature is right for this device: its form, its entry, and what its file holds.
        if (-not $this.AskList($List, $this.OwnerPair.PublicKey, $List.VaultId).Right -or -not $this.Entry($Device, $List)) { return $false }
        $file = $this.FileOf($Device, $List)
        if ($null -eq $file) { return $false }
        $brought = @(foreach ($one in $file.keys) { if ($one.epoch -eq $List.Version) { $one.key } })
        return $this.Off.newest ? $brought.Count -eq 1 : $brought -ccontains $file.newest
    }

    [SimList] NewList($Content, $Keys, [string] $Newest, $Broken, [bool] $IsThiefs) {
        # Signs a list. Each member gets a stand-in for its age file, a name under which Files has what the real one would hold.
        $made = [SimList]@{ Content = $Content; Version = $Content.version; VaultId = $Content.vaultId; IsThiefs = $IsThiefs; Key = $Newest }
        $made.Members = [Collections.Generic.HashSet[string]]::new([string[]]@($Content.members.deviceId))
        $made.Former = [Collections.Generic.HashSet[string]]::new([string[]]@($Content.former.deviceId | Where-Object { $_ }))
        $made.Keys = [Collections.Generic.HashSet[string]]::new([string[]]@($Keys.key))
        $bytes = [byte[]]@()
        do {
            foreach ($member in $Content.members) {
                $member.keys = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("file $($this.NextNumber())"))
                if ($Broken -cnotcontains $member.deviceId) { $this.Files[$member.keys] = [pscustomobject]@{ keys = $Keys; newest = $Newest } }
            }
            $bytes = [Text.Encoding]::UTF8.GetBytes((& $this.Real['ConvertTo-StrongboxDeviceListText'] -Content $Content))
            $made.Hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        } while ($this.WantHash -and -not $made.Hash.StartsWith($this.WantHash))
        $made.Text = [Convert]::ToBase64String($bytes)
        $key = $IsThiefs ? $this.Thief.PrivateKey : $this.OwnerPair.PrivateKey
        $made.Signature = & $this.Real['New-StrongboxSignature'] -Kind list -Field $made.Hash -PrivateKey $key
        return $made
    }
    $Thief; $LostAnswer

    [SimList] FalseList([SimList] $Like, [long] $Version, $Member) {
        # Right in every way but for the signature. Member is one more entry, or null.
        $key = $this.NewKey($Version)
        $members = @(foreach ($one in $Like.Content.members) { $one.PSObject.Copy() }; if ($null -ne $Member) { $Member | Select-Object deviceId, name, publicKey, signingKey, tokenHash, keys })
        $content = [pscustomobject]@{ format = 2; vaultId = $Like.VaultId; version = $Version; ownerKey = $Like.Content.ownerKey; members = $members; former = @(); vouched = [string[]]@() }
        return $this.NewList($content, @([pscustomobject]@{ epoch = $Version; key = $key }), $key, @(), $true)
    }

    [void] Take($Device, [SimList] $List) {
        if ($List.IsThiefs) { $this.Bad('took a list that the owner did not sign') }
        if ($null -ne $this.Wall -and (& $this.Wall $Device '_' 'list')) {
            $this.Tally('refused: list')
            if (-not $this.Off.list_unwritten) { throw [SimStop]::new('the list is not written') }
            return
        }
        $own = $Device.List
        if ($null -ne $own -and -not $this.Off.tie -and ($List.Version -lt $own.Version -or ($List.Version -eq $own.Version -and [string]::CompareOrdinal($List.Hash, $own.Hash) -lt 0))) { $this.Bad('took an older list') }
        $have = $this.Reach()
        $mine = $null -ne $Device.Keys -and ($Device.Keys.VaultId -ceq $List.VaultId -or $this.Off.keys_of_vault) ? $Device.Keys : $null
        $told = [Collections.Generic.HashSet[string]]::new($List.Former)
        $told.UnionWith($this.Told($Device))
        $known = [Collections.Generic.List[object]]::new()
        $names = [Collections.Generic.HashSet[string]]::new()
        foreach ($one in $mine.Known) {
            $isFormer = $List.Former.Contains($one.deviceId) -or (-not $this.Off.former_stays -and ($one.former -or -not $List.Members.Contains($one.deviceId)))
            if (-not $List.Members.Contains($one.deviceId)) { $null = $told.Add($one.deviceId) }
            $known.Add($isFormer -eq $one.former ? $one : [pscustomobject]@{ deviceId = $one.deviceId; name = $one.name; signingKey = $one.signingKey; former = $isFormer })
            $null = $names.Add($one.deviceId)
        }
        foreach ($one in @($List.Content.members) + @($List.Content.former)) {
            if ($null -ne $one -and $names.Add($one.deviceId)) { $known.Add([pscustomobject]@{ deviceId = $one.deviceId; name = $one.name; signingKey = $one.signingKey; former = $List.Former.Contains($one.deviceId) }) }
        }
        $keys = @(foreach ($one in $mine.Keys) { $one }; foreach ($one in $this.FileOf($Device, $List).keys) { if ($null -eq $mine -or -not $mine.KeySet.Contains($one.key) -or $this.Off.new_key) { $one } })
        $three = [SimKeys]::new($List.VaultId, $known.ToArray(), $keys, $told)
        $vouched = [Collections.Generic.List[string]]::new()
        $has = [Collections.Generic.HashSet[string]]::new()
        foreach ($hash in @($List.Content.vouched) + @($Device.Vouched)) { if ($hash -and $has.Add($hash)) { $vouched.Add($hash) } }
        if ($vouched.Count -gt $this.Places) { $vouched.RemoveRange($this.Places, $vouched.Count - $this.Places) }
        $id = $this.Off.own_id ? '' : $this.Entry($Device, $List)
        $this.Say("D$($Device.I) takes $($this.ShowList($List))")
        foreach ($what in $this.Off.list_first ? ('keys', 'list') : ('list', 'keys')) {
            if ($what -ceq 'keys') { $Device.Keys = $three }
            else { $Device.Vouched = $vouched.ToArray(); $Device.List = $List; if ($id) { $Device.Id = $id } }
            if ($what -ceq ($this.Off.list_first ? 'keys' : 'list')) {
                if ($null -ne $this.Hook) { $null = & $this.Hook $Device '_' 'between the two writes of a list' $false }
                if (-not $this.Quiet -and $this.Chance() -lt .03) { $this.Say('stop between the keys and the list'); throw [SimStop]::new('between the two writes of a list') }
            }
        }
        $now = $this.Reach()
        foreach ($key in $have) { if (-not $now.Contains($key)) { $this.Bad('a vault key is lost') } }
    }
    [string] ShowList([SimList] $List) { return "v$($List.Version)/$($List.Hash.Substring(0, 6)) of $(($List.Members | ForEach-Object { $_.Substring(0, 4) }) -join ' '), former $(($List.Former | ForEach-Object { $_.Substring(0, 4) }) -join ' ')" }

    [void] Whole($Device) {
        # What the device keeps can be older than its list, which holds all of it in the device's own file.
        $list = $Device.List
        $keys = $Device.Keys
        if ($this.Off.taken_again) { return }
        $isBehind = $null -eq $keys -or ($keys.VaultId -cne $list.VaultId -and -not $this.Off.keys_of_vault)
        if (-not $isBehind) {
            foreach ($one in $this.FileOf($Device, $list).keys) { if (-not $keys.KeySet.Contains($one.key)) { $isBehind = $true } }
            foreach ($id in $list.Members) { if ($null -eq $keys.KnownSet[$id]) { $isBehind = $true } }
            foreach ($id in $list.Former) { if (-not $keys.KnownSet[$id].former) { $isBehind = $true } }
        }
        if ($isBehind) { $this.Tally('list taken again'); $this.Take($Device, $list) }
    }

    [bool] GetList($Device) {
        # The start of each run. False when the server does not count this device as a member.
        $this.Finish($Device, 'run')
        $this.Whole($Device)
        $box = $this.Box($Device)
        $list = $box.List
        $own = $Device.List
        $isMember = ($null -ne $list -and $list.VaultId -ceq $own.VaultId -and $this.Entry($Device, $list) -and $box.Gone -cnotcontains $Device.Id) -or [bool]$box.Anyway
        if ($this.Code($isMember, 'home') -eq 429 -and ($isMember -or $this.Off.count_as_401)) { return $false }
        if ($null -eq $list) { $Device.Revoked = [bool]$this.Off.no_list; return $false }
        if ($isMember -and $this.Off.stopped_reads -and $this.HasStop($box, $Device.Id)) { return $false }
        if (-not $isMember) {
            if (-not $this.Off.bring -and $this.PutList($own, '', $box, 'home') -and $this.Entry($Device, $box.List)) { return $true }
            # The person is told, and it leaves.
            if ([object]::ReferenceEquals($box, $this.Server)) { if (-not $this.Entry($Device, $list)) { $Device.Revoked = $true } }
            elseif (-not $this.Quiet -and $this.Chance() -lt .1) { $Device.Revoked = $true; $this.Tally('left because a server lied') }
            return $false
        }
        $answer = $this.AskList($list, $own.Content.ownerKey, $own.VaultId)
        if (-not $answer.Signed -and -not $this.Off.owner_device) { $this.Tally('a false list'); return $true }
        if ($list.Hash -ceq $own.Hash) { return $true }
        $order = $this.AskCompare($list, $own)
        if ($order -gt 0 -and $answer.Signed -and -not $this.IsRight($Device, $list)) { $this.Tally('a list that is not right'); return [bool]$this.Off.not_right_ends }
        if ($order -gt 0 -or $this.Off.never_back) { $this.Take($Device, $list) }
        elseif (-not $this.Off.bring -and $order -lt 0) { $this.Tally('list brought'); $null = $this.PutList($own, '', $box, 'home') }
        return $true
    }

    [bool] Lacks($Device) { return $this.AskTrust($Device).Lacks.Count -gt 0 }
    [bool] IsRemovalOpen($Device) { return $this.AskTrust($Device).RemovalOpen.Count -gt 0 }

    [void] Trust($Device) {
        # Points 3 to 5 of the start of a run.
        $Device.Seal = ''
        if (-not $this.GetList($Device)) { throw [SimStop]::new('no list') }
        $trust = $this.AskTrust($Device)
        if ($trust.OwnIdFormer) { $this.Tally('its own ID is former on it'); $Device.Revoked = $true; throw [SimStop]::new('own ID') }
        $box = $this.Box($Device)
        $isStopped = $this.HasStop($box, $Device.Id)
        $there = @(foreach ($id in $trust.RemovalOpen) { if ($Device.List.Members.Contains($id)) { $id } })
        if ($there.Count) {
            $this.Tally('a former member is back')
            if (-not $this.Off.stop_former -and -not $isStopped) { foreach ($id in $there) { $this.AddStop($box, $id, $Device.Id) } }
            if (-not $this.Off.no_seal) { throw [SimStop]::new('a former member is back') }
        }
        if ($trust.RemovalOpen.Count -gt $there.Count -and -not $this.Off.former_named) { $this.Tally('a former member is not named'); throw [SimStop]::new('a former member is not named') }
        if ($isStopped) { $this.Tally('stopped'); throw [SimStop]::new('stopped') }
        $Device.Seal = $Device.List.Key
        if (-not $Device.Keys.KeySet.Contains($Device.Seal)) { $this.Bad('seals with a key that it does not hold') }
        $this.Seals($Device)
    }
    [void] AddStop($Box, [string] $Who, [string] $By) { if ($Box.Stops -cnotcontains "$Who|$By") { $Box.Stops = @($Box.Stops) + "$Who|$By" } }

    [SimList] MakeList($Device, $Add, [string[]] $Remove, [string] $Stop) {
        # A person types the owner key on the device. Returns the list once it is stored. Stop is before, after or hidden.
        if ($Device.Busy) { return $null }
        try { return $this.Signs($Device, $Add, $Remove, $Stop) } catch [SimStop] { return $null } catch [SimRefused] { return $null }
    }
    [SimList] MakeList($Device) { return $this.MakeList($Device, $null, @(), '') }
    [SimList] Remove($Device, [string[]] $Who) { return $this.MakeList($Device, $null, $Who, '') }

    [SimList] Signs($Device, $Add, [string[]] $Remove, [string] $Stop) {
        for ($turn = 0; $turn -lt 3; $turn++) {
            if (-not $this.GetList($Device)) { return $null }
            $base = $Device.List
            if ($null -ne $this.Hook) { $null = & $this.Hook $Device '_' 'before a list is signed' $false }
            $made = $this.AskNewList($Device, $Add, $Remove)
            $this.LastFault = $made.Fault
            if ($made.Fault) {
                $this.Say("D$($Device.I) makes no list: $($made.Fault)")
                if ($made.Fault -ceq 'own-id-former') { $Device.Revoked = $true }
                return $null
            }
            if ($made.AlreadyHeld) { if ($this.Off.held_change) { return $null }; return $base }
            if ($turn -and $null -eq $Add -and -not $Remove.Count) { return $base }
            $content = $made.Content
            $keys = @($made.Keys)
            $newest = $base.Key
            if (-not $this.Off.new_key) { $newest = $this.NewKey($content.version) }
            $keys += [pscustomobject]@{ epoch = $content.version; key = $newest }
            $broken = @()
            if (-not $this.Quiet -and $this.Chance() -lt .02) { $broken = @($content.members.deviceId | Where-Object { $_ -cne $Device.Id -and $_ -cne $Add.deviceId } | Select-Object -First 1) }
            $list = $this.NewList($content, $keys, $newest, $broken, $false)
            # The size that travels: New-StrongboxListContent counts all places of vouched as taken.
            $list.RequestSize = $made.Size - [long]((67 * $this.Places - 67 * $content.vouched.Count) * 4 / 3)
            if (-not $this.Entry($Device, $list)) { $this.Bad('a device signed itself out') }
            if ($Stop -ceq 'before') { return $null }
            $this.Lists.Add($list)
            $this.LeftOut = 0
            foreach ($one in $made.LeftOut) { $this.LeftOut += $one.Count }
            $this.Say("D$($Device.I) makes $($this.ShowList($list))")
            $this.Tally('lists made')
            if ($Stop -ceq 'hidden') { return $list }         # the server keeps it for itself, and the device hears nothing
            $isTaken = $this.PutList($list, $base.Hash, $this.Box($Device), 'home')
            if ($null -ne $this.LostAnswer -and (& $this.LostAnswer)) { $isTaken = $false }
            if ($isTaken) {
                if ($Stop -cne 'after' -and $this.IsRight($Device, $list)) { $this.Take($Device, $list) }
                return $list
            }
            $this.Tally('list refused')
        }
        return $null
    }

    [string] FullPlace($Device) {
        # With ten members a join takes the place of an ID that nobody uses.
        if ($Device.List.Members.Count -lt 10) { return '' }
        foreach ($id in $Device.List.Members) { if ($this.Devices.Id -cnotcontains $id -and -not $this.Ghosts.ContainsKey($id)) { return $id } }
        return ''
    }

    [bool] Join($Device) { return $this.Join($Device, $null, $false) }
    [bool] Join($Device, $By, [bool] $IsFresh) {
        # By is the inviting device, or null for any. IsFresh begins a new vault, which also happens when nobody is left.
        try { $this.Finish($Device, 'save') } catch [SimRefused] { return $false }
        $others = @(foreach ($one in $this.Devices) { if (-not [object]::ReferenceEquals($one, $Device) -and $null -ne $one.State -and -not $one.Revoked) { $one } })
        $Device.State = $null
        $this.ConflictsToHistory($null, $Device.Id)
        $new = $this.NewIdentity("device $($Device.I)")
        $list = $null
        $first = $null
        if ($IsFresh -or (-not $others.Count -and $null -eq $By)) { $list = $this.NewVault($new) }
        else {
            foreach ($one in $null -ne $By ? @($By) : @($others | Sort-Object { $this.Chance() })) {
                $gone = [string[]]@($this.FullPlace($one) | Where-Object { $_ })
                if ($null -eq $By -and -not $this.Quiet -and $this.Chance() -lt .06) {
                    # The join is signed twice, and the server hides the first list.
                    $first = $this.MakeList($one, $new, $gone, 'hidden')
                    if ($null -ne $first) { $new = $new.PSObject.Copy(); $new.deviceId = $this.NewId(); $this.Tally('one join, two IDs') }
                }
                $list = $this.MakeList($one, $new, $gone, '')
                if ($null -ne $list) { break }
            }
        }
        $now = $null -ne $list ? $this.Server.List : $null
        $this.BeginJoin($Device, $new)
        if ($null -eq $now -or -not $this.Entry($Device, $now) -or -not $this.IsRight($Device, $now)) { $Device.State = $null; $this.Say("D$($Device.I) does not get in"); return $false }
        if ($null -ne $first -and $this.Chance() -lt .5) { $now = $first }      # the new device is shown the hidden one before the other
        try { $this.Take($Device, $now) } catch [SimStop] { if ($null -eq $Device.List) { $Device.State = $null; return $false } }
        return $true
    }
    [void] BeginJoin($Device, $Me) {
        $Device.State = @{}; $Device.Me = $Me; $Device.Id = $Me.deviceId; $Device.Seal = ''; $Device.Revoked = $false
        $Device.List = $null; $Device.Keys = $null; $Device.Vouched = [string[]]@(); $Device.Aside = @{}
        $Device.Bare = [Collections.Generic.HashSet[string]]::new([SyncWorld]::ItemNames)
        $this.Say("D$($Device.I) joins as $($Me.deviceId.Substring(0, 4))")
    }

    [SimList] NewVault($Me) {
        # No member is left: a new vault on an empty server. What the devices hold comes along when they join.
        $this.Tally('new vaults')
        $this.VaultId = $this.NewId()
        $this.Server = [SimServer]::new()
        $this.ServerCopies.Clear(); $this.Lists.Clear(); $this.Ghosts = @{}; $this.Todo.Clear(); $this.Lie = $null
        $key = $this.NewKey(1)
        $content = [pscustomobject]@{ format = 2; vaultId = $this.VaultId; version = 1L; ownerKey = $this.OwnerPair.PublicKey; members = @($Me.PSObject.Copy()); former = @(); vouched = [string[]]@() }
        $content.members[0] | Add-Member -NotePropertyName keys -NotePropertyValue $null
        $list = $this.NewList($content, @([pscustomobject]@{ epoch = 1L; key = $key }), $key, @(), $false)
        $this.Lists.Add($list)
        $this.Server.List = $list
        $this.Say('a new vault')
        return $list
    }

    [string] Steal($Device) {
        # The machine is in other hands. Its slot is free for a new device, its ID stays a member until it is removed.
        if ($null -eq $Device.State -or $Device.Revoked -or $this.Live().Count -lt 2) { return '' }
        # A device that stopped between its first list and the keys has the list only, and GhostKeys counts what that gives.
        $this.Ghosts[$Device.Id] = [Collections.Generic.HashSet[string]]::new([string[]]@($Device.Keys.KeySet | Where-Object { $_ }))
        $null = $this.Todo.Add($Device.Id)
        $Device.Revoked = $true
        $this.Tally('stolen')
        $this.Say("D$($Device.I) is stolen, ID $($Device.Id.Substring(0, 4))")
        return $Device.Id
    }
    [Collections.Generic.HashSet[string]] GhostKeys([string] $Id) {
        # All it could ever get: the keys of every list that has it as a member.
        $all = [Collections.Generic.HashSet[string]]::new($this.Ghosts[$Id])
        foreach ($list in $this.Lists) { if ($list.Members.Contains($Id)) { $all.UnionWith($list.Keys) } }
        return $all
    }
    [SimList] RemoveGhost($Device, [string] $Id, [string] $Stop) {
        if (-not $Stop -and -not $this.Quiet -and $this.Chance() -lt .25) { $Stop = $this.OneOf(('before', 'after')) }
        $list = $this.MakeList($Device, $null, @($Id), $Stop)
        if ($null -ne $list -and -not $this.Server.List.Members.Contains($Id)) { $null = $this.Todo.Remove($Id) }
        return $list
    }

    [bool] LeaveGuarded($Device) {
        $before = $this.Begin()
        try { return $this.Leave($Device) } finally { $this.End($before, 'leave', $false) }
        return $false
    }
    [bool] Leave($Device) {
        # The records and conflicts of each item first, then the list and the state. What cannot be written for one item stays as it was.
        try { $this.Finish($Device, 'save') } catch [SimRefused] { return $false }
        foreach ($name in [SyncWorld]::ItemNames) {
            try {
                if ($this.RecordsOf($Device, $name).Count) {
                    $this.AskWrite($Device, $name, 'record')
                    for ($at = 0; $at -lt $Device.Records.Count; $at++) {
                        if ($Device.Records[$at].n -cne $name) { continue }
                        $copy = $Device.Records[$at].PSObject.Copy()
                        $copy.basedOn = 0L; $copy.basedOnHash = $null
                        $Device.Records[$at] = $copy
                    }
                }
                $conflict = $Device.Conflicts[$name]
                if ($null -ne $conflict) {
                    $this.AskWrite($Device, $name, 'conflict')
                    $kept = @($conflict.kept)
                    $inForce = $conflict.inForce
                    $copy = $conflict.server
                    if ($null -ne $copy -and (-not $copy.IsRemoval -or $inForce -ceq 'server')) {
                        if ($kept.id -cnotcontains $copy.Base) { $kept = @([pscustomobject]@{ id = $copy.Base; madeAt = $this.Time(); origin = 'server'; content = $copy }) + $kept }
                        if ($inForce -ceq 'server' -and -not $this.Off.leave_inforce) { $inForce = $copy.Base }
                    }
                    $Device.Conflicts[$name] = [pscustomobject]@{ comparedWith = $null; inForce = $inForce; server = $null; kept = $kept }
                }
            }
            catch [SimRefused] { if ($this.Off.leave_item) { return $false } }
            $this.Place($Device, $name, 'left', $true)
        }
        $Device.State = $null
        $Device.Revoked = $false
        foreach ($name in [SyncWorld]::ItemNames) { $this.Note($Device, $name) }
        $this.Say("D$($Device.I) leaves")
        return $true
    }
    [bool] JoinSwapped($Device, $By) {
        # The server puts the keys of another device into the join. The inviting device checks the HMAC that the new one made.
        $sent = $this.NewIdentity("device $($Device.I)")
        $code = [SyncWorld]::Hash("invite|$($sent.publicKey)|$($sent.signingKey)|$($sent.tokenHash)")
        $brought = $this.NewIdentity($sent.name)
        if (-not $this.Off.join_hmac -and $code -cne [SyncWorld]::Hash("invite|$($brought.publicKey)|$($brought.signingKey)|$($brought.tokenHash)")) { return $false }
        return $null -ne $this.MakeList($By, $brought, @(), '')
    }
    [bool] JoinOther($Device, $By) {
        # The server shows the new device a list that another owner signed. The invite code holds the hash of the right owner's key.
        $code = [SyncWorld]::Hash($this.OwnerPair.PublicKey).Substring(0, 32)
        $me = $this.NewIdentity("device $($Device.I)")
        $list = $this.FalseList($By.List, 1, $me)
        $list.Content.ownerKey = $this.Thief.PublicKey
        return $this.Off.fingerprint -or [SyncWorld]::Hash($list.Content.ownerKey).StartsWith($code)
    }

    # ================ simulated: a run

    [object] Runs($Device, [string] $What, [object[]] $With) {
        # A run: its start, which settles the list, and then what it is for. A device does one thing at a time.
        if ($Device.Busy) { throw [SimStop]::new('busy') }
        $Device.Busy = $true
        $Device.Turn = 0
        try {
            while ($true) {
                $this.Trust($Device)
                $this.Between($Device, .08)
                $Device.Page = $this.Server.Items.Clone()
                $Device.Past = @{}
                foreach ($name in $this.Server.History.Keys) { $Device.Past[$name] = [Collections.Generic.List[object]]::new($this.Server.History[$name].Entries) }
                $Device.Refusals.Clear()
                try {
                    switch ($What) {
                        'items' { $this.AllItems($Device, $With); return $true }
                        'look' { return $this.LookAtWaiting($Device, $With[0]) }
                        'answer' { return $this.SendAnswer($Device, $With[0], $With[1], $With[2]) }
                        'torn' { $this.ReadTorn($Device, $With[0]); return $true }
                    }
                    return $null
                }
                catch [SimAnew] {
                    $this.Tally('a run began anew')
                    $Device.Turn++
                    if ($Device.Turn -gt 20) { throw [SimLoop]::new('a run begins anew for ever') }
                }
            }
        }
        finally { $Device.Busy = $false }
        return $null
    }

    [bool] Sync($Device) { return $this.Sync($Device, [SyncWorld]::ItemNames) }
    [bool] Sync($Device, [string[]] $Which) {
        if ($null -eq $Device.State -or $Device.Revoked) { return $false }
        try { $null = $this.Runs($Device, 'items', $Which) } catch [SimStop] { return $false } catch [SimRefused] { return $false }
        return $true
    }
    [void] SyncUntilDead($Device) { try { $null = $this.Sync($Device) } catch [SimDead] { $Device.Busy = $false } }
    [void] SyncAll() { foreach ($i in 0, 1) { foreach ($one in $this.Devices) { $null = $this.Sync($one) } } }

    [void] AllItems($Device, [string[]] $Which) {
        foreach ($at in @($this.Stuck)) { if ($at.StartsWith("$($Device.I)|")) { $null = $this.Stuck.Remove($at) } }
        $Device.Waits.Clear()
        if ($Device.Bare.Count) { $this.RecordsOfJoining($Device) }
        foreach ($name in $Which) {
            $steps = 0
            while ($true) {
                $records = $this.RecordsOf($Device, $name).Count
                if (-not $this.OneStep($Device, $name, $steps)) { break }
                $steps++
                if ($this.RecordsOf($Device, $name).Count -lt $records) { $steps = 0 }
                if ($this.Quiet) { continue }
                if ($this.Chance() -lt .04) { $this.Say('stop'); throw [SimStop]::new('between two steps') }
                if ($this.Chance() -lt .02) { $this.ChangeSomething($Device, $name, '') }
            }
            $this.StoreConflict($Device, $name)
        }
        if ($this.Off.joining) { $Device.Bare.Clear() }
        # The items of a flood take room, and nothing else is asked of them.
        foreach ($name in $Device.Page.Keys) {
            if ([SyncWorld]::ItemNames -ccontains $name) { continue }
            $envelope = $Device.Page[$name]
            if ($envelope.EnvelopeHash -ceq $this.StateOf($Device, $name).envelopeHash -or -not $this.Usable($Device, $name, $envelope)) { continue }
            $content = $this.Contents[$envelope.Base]
            $Device.State[$name] = [pscustomobject]@{
                revision = $envelope.Revision; envelopeHash = $envelope.EnvelopeHash; maker = $envelope.By; updatedAt = $envelope.UpdatedAt; vouchedThere = @(); deleted = $content.IsRemoval
                base = $content.Base; valueBase = $content.ValueBase; seen = @([pscustomobject]@{ revision = $envelope.Revision; envelopeHash = $envelope.EnvelopeHash; base = $content.Base; valueBase = $content.ValueBase })
            }
        }
    }

    [void] RecordsOfJoining($Device) {
        # Each item of the vault gets its record of joining before anything else happens to it. One that cannot be written waits.
        foreach ($name in @($Device.Bare | Sort-Object)) {
            $held = $this.Held($Device, $name)
            if ($held -and -not $this.RecordsOf($Device, $name).Count) {
                try { $this.AskWrite($Device, $name, 'record') }
                catch [SimRefused] {
                    if ($this.Off.join_item) { throw }
                    continue
                }
                $Device.Records.Add($this.MakeRecord($name, $this.Read($Device, $name), $null, '', '', @(), @(), $false))
                $this.Place($Device, $name, 'record of joining', $false)
            }
            if (-not $this.Off.joining) { $null = $Device.Bare.Remove($name) }
        }
        if ($null -ne $this.Hook) { $null = & $this.Hook $Device '_' 'records of joining made' $false }
    }

    [void] Strange($Device, [string] $Name) {
        # An envelope of the item names a key or a device that the list of this run does not know.
        $current = $Device.Page[$Name]
        $read = @(if ($null -ne $current) { $current })
        $held = $this.Held($Device, $Name)
        $belongs = $null -eq $current -or $current.Base -ceq $this.Removed ? '' : $current.Base
        if ("$($current.EnvelopeHash)" -cne "$($this.StateOf($Device, $Name).envelopeHash)" -or $Device.Conflicts.ContainsKey($Name) -or $this.RecordsOf($Device, $Name).Count -or $held -cne $belongs) { $read += $Device.Past[$Name] }
        $isKnown = $true
        foreach ($one in $read) { if (-not $Device.Keys.KeySet.Contains($one.Key) -or $null -eq $Device.Keys.KnownSet[$one.By]) { $isKnown = $false; break } }
        if ($isKnown -or ($Device.Turn -and -not $this.Off.anew_once) -or $this.Off.anew) { return }
        if (-not $this.Off.one_list) { throw [SimAnew]::new($Name) }
        $Device.Turn++                                      # reads the list again within the run and goes on with a greater one
        if (-not $this.GetList($Device)) { throw [SimStop]::new('no list') }
        $Device.Seal = $Device.List.Key
    }

    [void] Between($Device, [double] $Often) {
        # Between two requests of a run another device acts, or the server changes what it shows.
        if ($null -ne $this.Middle) { $null = & $this.Middle $Device $Often }
        if ($this.Quiet -or $this.Inside -or $this.Chance() -ge ($Often ? $Often : .04)) { return }
        $this.Inside = $true
        $this.Say("--- within a run of D$($Device.I)")
        try { for ($i = $this.OneOf((1, 1, 2, 3)); $i -gt 0; $i--) { $this.Meanwhile($Device) } }
        finally { $this.Inside = $false; $this.Say("--- back in the run of D$($Device.I)") }
    }

    [bool] OneStep($Device, [string] $Name, [int] $Steps) {
        # Asks for the next step and does it. False when nothing is left to do.
        $this.Between($Device, 0)
        $this.Strange($Device, $Name)
        $at = "$($Device.I)|$Name"
        if ($Device.Waits.Contains($Name) -or $Device.Plans.ContainsKey($Name) -or ($Device.Bare.Contains($Name) -and -not $this.Off.joining) -or $Device.Torn.Contains($Name) -or $this.Stuck.Contains($at)) { return $false }
        $this.Place($Device, $Name, 'look', $false)

        # The same input gives the same answer, so an item at rest is not asked about again.
        $trust = $this.AskTrust($Device)
        $for = @($trust, $Device.Keys, $this.StateOf($Device, $Name), $Device.Conflicts[$Name], $Device.Vault[$Name], $Device.Manifest[$Name], $Device.Page[$Name], $Device.Answered, "$($Device.Refusals[$Name])") + $this.RecordsOf($Device, $Name) + $Device.Past[$Name]
        if ($this.IsSame($Device.DoneFor[$Name], $for)) { $this.Rests($Device, $Name); return $false }
        $item = $this.Item($Device, $Name, $Steps)
        $answer = $this.AskStep($Device, $item)
        if ($null -ne $this.Log -and $answer.Step -cne 'done') { $this.Say("D$($Device.I) $($Name): $($answer.Step): $($answer.Reason)") }

        if ($answer.Step -ceq 'wait' -or $answer.Step -ceq 'done') {
            $Device.DoneFor[$Name] = $for
            if ([int]$Device.Refusals[$Name] -ge 3) { $null = $Device.Waits.Add($Name) }
            $this.Rests($Device, $Name)
            return $false
        }
        $before = $this.Begin()
        try {
            switch ($answer.Step) {
                'plan' {
                    $this.Commit($Device, $Name, $answer, $null)
                    if ($null -ne $answer.Late -and -not $Device.Plans.ContainsKey($Name)) { foreach ($content in $answer.Late) { $this.KeepInHistory($Device, $Name, $content.Base) } }
                }
                'keep-in-history' {
                    $this.Place($Device, $Name, 'before the request: keep in history', $false)
                    foreach ($content in $answer.Contents) { $this.KeepInHistory($Device, $Name, $content.Base) }
                }
                'send' {
                    $this.Place($Device, $Name, 'before the request: send', $false)
                    $this.Send($Device, $Name, $answer)
                }
                default { throw [SimFail]::new("Get-StrongboxSyncStep gave the step $_.") }
            }
        }
        catch [SimNoAnswer] { $null = $Device.Waits.Add($Name) }
        catch [SimNoRoom] {
            $this.Tally('no room')
            $null = $this.Stuck.Add($at)
            if ($this.Off.full_waits) { foreach ($record in $this.RecordsOf($Device, $Name)) { $null = $Device.Records.Remove($record); break } }
        }
        finally { $this.End($before, $answer.Step, $false) }
        return $true
    }
    [void] Rests($Device, [string] $Name) { if (-not $this.RecordsOf($Device, $Name).Count) { $null = $this.Mixed.Remove("$($Device.I)|$Name") } }

    # ---- requests for one item

    [void] AskRequest($Device, [string] $Name) {
        $isRefused = $this.Block.Contains("$($Device.I)|$Name|request")
        if (-not $isRefused -and $null -ne $this.Wall) { $isRefused = [bool](& $this.Wall $Device $Name 'request') }
        if (-not $isRefused) { return }
        $this.Tally('no answer for one item')
        if ($this.Off.next_item) { throw [SimStop]::new('no answer') }
        throw [SimNoAnswer]::new($Name)
    }

    [object] AsStored($Device, [SimEnvelope] $Envelope) {
        # The server writes the ID of the token. When that is another than the device signed, this is another envelope than the one that was sent.
        $this.Seals($Device)
        $by = $this.Wearer($Device)
        $Envelope.By = $by
        $Envelope.Key = $Device.Seal
        $Envelope.UpdatedAt = $this.Time()
        if ($by -cne $Device.Id) { $Envelope.Signer = $Device.Id }
        return $Envelope
    }

    [string[]] HeldThere($Device, [string] $Name) {
        # The contents that the history, as the device read it, holds in an envelope that opens, whether or not it counts.
        $all = [Collections.Generic.HashSet[string]]::new()
        $null = $all.Add($this.Removed)
        foreach ($view in $this.ViewsOf($Device, $Name, $Device.Past[$Name])) { if ($view.Opens) { foreach ($content in $view.Kind -ceq 'conflict' ? $view.Choices : @($view.Content)) { $null = $all.Add($content.Base) } } }
        return [string[]]@($all)
    }

    [void] KeepInHistory($Device, [string] $Name, [string] $Base) {
        $this.AskRequest($Device, $Name)
        if ($this.IsLarge($Base)) { $this.Bad('413: a content that is too large is sent') }
        $size = $this.SizeOf($Base)
        $need = $this.HeldThere($Device, $Name) -ccontains $Base ? 0 : $size
        $this.Afford($Device, $false, $size, $need)
        $this.AddKept($Device, $Name, $Base, $need)
        $this.Say("D$($Device.I) has the history of $Name keep $($this.Show($Base))")
    }
    [void] AddKept($Device, [string] $Name, [string] $Base, [long] $Need) {
        $kept = $this.AsStored($Device, [SimEnvelope]@{ Kind = 'kept'; EnvelopeHash = $this.NewHash(); Base = $Base })
        $this.Took($kept.By, $false, $this.SizeOf($Base), $Need)
        $this.Server.History[$Name].Add($kept)
        $Device.Past[$Name].Add($kept)
    }

    [bool] IsRefused($Device, [string] $Name, [long] $Expected) {
        # Whether the server answers 409. The device reads the item again.
        $now = $this.Server.Items[$Name]
        $box = $this.Box($Device)
        if (-not $box.Refuses -and [long]$now.Revision -eq $Expected) { return $false }
        $this.Tally('409 for an item')
        $Device.Refusals[$Name] = [int]$Device.Refusals[$Name] + 1
        if ($null -ne $now) { $Device.Page[$Name] = $now } else { $Device.Page.Remove($Name) }
        if (-not $this.Off.history_again) { $Device.Past[$Name] = [Collections.Generic.List[object]]::new($this.Server.History[$Name].Entries) }
        return $true
    }

    [void] Send($Device, [string] $Name, $Answer) {
        $record = $null
        foreach ($one in $Device.Records) { if ($one.recordId -ceq $Answer.RecordId) { $record = $one } }
        if ($null -eq $record) { return }
        $this.AskRequest($Device, $Name)
        if ($this.IsRefused($Device, $Name, $Answer.ExpectedRevision)) { return }
        $base = $record.content.Base
        $along = @(foreach ($content in $Answer.AlsoKeep) { $content.Base })
        if ($this.Off.only_lacking) { $along = @(foreach ($content in $record.alsoKeep) { if (-not $content.IsRemoval) { $content.Base } }) }
        foreach ($one in @($base) + $along) { if ($this.IsLarge($one)) { $this.Bad('413: a content that is too large is sent') } }
        $isNew = $null -eq $this.Server.Items[$Name]
        $this.AffordAll($Device, $Name, $isNew, $base, $along)
        if ($along.Count -and -not $this.Quiet -and $this.Chance() -lt .1) {
            # What does not fit into one request goes first, by itself.
            foreach ($one in $along) { $this.KeepInHistory($Device, $Name, $one) }
            throw [SimStop]::new('the kept envelopes went first')
        }
        $this.SeesSend($Device, $Name, $record, $Device.Page[$Name])
        $revision = $Answer.ExpectedRevision + 1
        if ($this.Off.next_revision) { $revision = [Math]::Max($Answer.ExpectedRevision, [long]$Device.Highest[$Name]) + 1 }
        $this.StoreRevision($Device, $Name, [SimEnvelope]@{
                Kind = 'item'; Revision = $revision; EnvelopeHash = $this.NewHash(); RecordId = $record.recordId; Settles = $record.settles; Base = $base
            }, $along, $isNew)
        if ($null -ne $this.Log) { $this.Say("D$($Device.I) sends $Name as revision $($revision): $($this.Show($base)), along $(($along | ForEach-Object { $this.Show($_) }) -join ' ')") }
        if (-not $this.Quiet -and $this.Chance() -lt .1) { $this.Say('the answer is lost'); throw [SimStop]::new('the answer is lost') }
    }
    [void] AffordAll($Device, [string] $Name, [bool] $IsNew, [string] $Base, [string[]] $Along) {
        $there = $this.HeldThere($Device, $Name)
        $size = [long]$this.SizeOf($Base)
        $need = $size
        foreach ($one in $Along) { $size += $this.SizeOf($one); if ($there -cnotcontains $one) { $need += $this.SizeOf($one) } }
        $this.Afford($Device, $IsNew, $size, $need)
    }
    [SimEnvelope] StoreRevision($Device, [string] $Name, [SimEnvelope] $Envelope, [string[]] $Along, [bool] $IsNew) {
        # Returns the envelope as the device sent it, which is the one it takes.
        $there = $this.HeldThere($Device, $Name)
        foreach ($one in $Along) { $this.AddKept($Device, $Name, $one, ($there -ccontains $one ? 0 : $this.SizeOf($one))) }
        $stored = $this.AsStored($Device, $Envelope)
        $sent = $stored
        if ($stored.Signer) { $sent = $stored.With(@{ By = $Device.Id; Signer = '' }); $stored.EnvelopeHash = $this.NewHash() }
        $this.Took($stored.By, $IsNew, $this.SizeOf($stored.Base), $this.SizeOf($stored.Base))
        $this.Server.Items[$Name] = $stored
        $this.Server.History[$Name].Add($stored)
        $Device.Page[$Name] = $sent
        $Device.Past[$Name].Add($sent)
        return $sent
    }

    [void] StoreConflict($Device, [string] $Name) {
        # PUT and DELETE of the device's open conflict. It takes room as long as it stands. One that does not open stays on the server.
        if ($Device.Torn.Contains($Name) -and -not $this.Off.torn) { return }
        $at = "$Name|$($Device.I)"
        $was = $this.Server.Conflicts[$at]
        $conflict = $Device.Conflicts[$Name]
        if ($null -eq $was -and $null -eq $conflict) { return }
        $who = $this.Wearer($Device)
        $this.ClearConflict($at)
        if ($null -eq $conflict) { return }
        $choices = @($null -ne $conflict.server ? $conflict.server.Base : $this.Removed) + @(foreach ($one in $conflict.kept) { if (-not $this.IsLarge($one.content.Base)) { $one.content.Base } })
        if ($choices.Count -gt $this.ShownLimit) {
            $choices = $choices[0..($this.ShownLimit - 1)]
            $this.Tally('choices left out')
            if ($this.Off.left_choice) {
                $Device.Conflicts[$Name] = [pscustomobject]@{ comparedWith = $conflict.comparedWith; inForce = $conflict.inForce; server = $conflict.server; kept = @($conflict.kept | Select-Object -First ($this.ShownLimit - 1)) }
            }
        }
        $size = 0L
        foreach ($base in $choices) { $size += $this.SizeOf($base) }
        try { $this.AskRequest($Device, $Name); $this.Afford($Device, $false, $size, $size) }
        catch [SimNoAnswer] { return }
        catch [SimNoRoom] { $this.Tally('no room for a conflict'); $null = $this.Stuck.Add("$($Device.I)|$Name"); return }
        $this.Seals($Device)
        $this.Took($who, $false, $size, $size)
        $this.Server.Conflicts[$at] = [string[]]$choices
        $this.Server.ConflictOf[$at] = @{ By = $who; Key = $Device.Seal }
        $this.Server.ConflictSize[$at] = @{ By = $who; Size = $size }
    }
    [void] ClearConflict([string] $At) {
        $size = $this.Server.ConflictSize[$At]
        if ($null -ne $size) {
            $this.Server.Bytes[$size.By] = [long]$this.Server.Bytes[$size.By] - $size.Size
            $this.Server.Need[$size.By] = [long]$this.Server.Need[$size.By] - $size.Size
        }
        $this.Server.Conflicts.Remove($At); $this.Server.ConflictOf.Remove($At); $this.Server.ConflictSize.Remove($At)
    }
    [void] ReadTorn($Device, [string] $Name) {
        $choices = $this.Server.Conflicts["$Name|$($Device.I)"]
        $null = $Device.Torn.Remove($Name)
        if ($null -ne $choices -and -not $this.Off.torn) {
            $Device.Conflicts[$Name] = [pscustomobject]@{
                comparedWith = $null; inForce = 'server'; server = $this.Contents[$choices[0]]
                kept = @(foreach ($base in $choices | Select-Object -Skip 1) { [pscustomobject]@{ id = $base; madeAt = $this.Time(); origin = 'server'; content = $this.Contents[$base] } })
            }
        }
        $this.AllItems($Device, @($Name))
    }

    # ================ simulated: what a person does

    [object] AskChoices($Device, [string] $Name, [string] $Slot, [int] $Limit) {
        # The choices as bases. Slot names the conflict envelope on the server that the person looks at, or is empty.
        $own = $this.OwnSide($Device, $Name)
        $conflict = $Device.Conflicts[$Name]
        $current = $null -ne $this.Server.Items[$Name] ? $this.View($Device, $Name, $this.Server.Items[$Name]) : $null
        $isTheirs = $Slot -and $Slot -cne "$($Device.I)"
        $of = $this.Server.ConflictOf["$Name|$Slot"]
        $item = [pscustomobject]@{
            Own = $own ? $this.Contents[$own] : $null; Others = @(foreach ($base in $this.There($Device, $Name)) { $this.Contents[$base] })
            Conflict = $null -ne $conflict ? [pscustomobject]@{ Server = $conflict.server; Kept = @($conflict.kept.content) } : $null
            Theirs = $isTheirs ? [pscustomobject]@{ Maker = $of.By; IsFormer = [bool]$Device.Keys.KnownSet[$of.By].former; Choices = @(foreach ($base in $this.Server.Conflicts["$Name|$Slot"]) { $this.Contents[$base] }) } : $null
            Current = $current; History = $null -eq $current -or ($current.Opens -and $current.Counts) ? @() : $this.ViewsOf($Device, $Name, $this.Server.History[$Name].Entries)
        }
        if ($this.Off.own_all) { $item.Others = @(); if ($isTheirs) { $item.Own = $null; $item.Conflict = $null } }
        if ($this.Off.own_visible -or $this.Off.newer_read -or $this.Off.any_revision -or $this.Off.each_former -or $this.Off.cut_choice) { return $this.AskChoicesOff($Device, $Name, $item, $Limit) }
        $answer = & $this.Real['Get-StrongboxChoiceList'] -Item $item -Limit $Limit
        return [pscustomobject]@{ Bases = [string[]]@(foreach ($one in $answer.Choices) { $one.Base ? $one.Base : $this.Removed }); More = $answer.More }
    }
    [object] AskChoicesOff($Device, [string] $Name, $Item, [int] $Limit) {
        # The rules inside of Get-StrongboxChoiceList, switched off by what goes in or by the limit.
        $state = $this.StateOf($Device, $Name)
        $counting = @(foreach ($one in $Item.History) { if ($one.Opens -and $one.Counts -and $one.Kind -ceq 'item') { $one } })
        $highest = 0L
        foreach ($one in $counting) { if ($one.Revision -gt $highest) { $highest = $one.Revision } }
        if ($this.Off.newer_read) { $Item.History = @(foreach ($one in $Item.History) { if ($counting -notcontains $one) { $one } }) }
        if ($this.Off.any_revision) { $Item.History = @(foreach ($one in $Item.History) { if ($counting -notcontains $one -or $highest -gt [long]$state.revision) { $one } }) }
        if ($this.Off.each_former) { $Item.History = @(foreach ($one in $Item.History) { if ($one.Counts) { $one } }) }
        if ($this.Off.cut_choice -and $null -ne $Item.Current) {
            $Item.History = @(foreach ($one in $Item.History) { if ($one.Counts) { $one } })
            $closed = $Item.Current.PSObject.Copy()
            $closed.Opens = $closed.Counts -and $closed.Opens
            $Item.Current = $closed
        }
        $answer = & $this.Real['Get-StrongboxChoiceList'] -Item $Item -Limit ($this.Off.own_visible ? 100000 : $Limit)
        $all = [string[]]@(foreach ($one in $answer.Choices) { $one.Base ? $one.Base : $this.Removed } )
        $some = [string[]]@($all | Select-Object -First $Limit)
        return [pscustomobject]@{ Bases = $some; More = $answer.More + $all.Count - $some.Count }
    }
    [string[]] Choices($Device, [string] $Name) { return $this.AskChoices($Device, $Name, '', $this.ShownLimit).Bases }
    [string[]] LeftOver($Device, [string] $Name, [string] $Slot, [string[]] $Shown) {
        # What is only counted: everything on offer without a limit but what is shown.
        return [string[]]@(foreach ($base in $this.AskChoices($Device, $Name, $Slot, 100000).Bases) { if ($Shown -cnotcontains $base) { $base } })
    }
    [int] Chosen($Choice, [string[]] $Bases) {
        # A choice is a number, a value (or DEL), a block that gets the values, or null for any.
        if ($null -eq $Choice) { return $this.Random.Next($Bases.Count) }
        if ($Choice -is [int]) { return $Choice }
        $values = @(foreach ($base in $Bases) { $base -ceq $this.Removed ? [SyncWorld]::Del : $this.Value($base) })
        if ($Choice -is [scriptblock]) { return & $Choice $values }
        return [Array]::IndexOf([string[]]$values, [string]$Choice)
    }

    [bool] Pick($Device, [string] $Name, [string] $Slot, $Choice) {
        # A pick in the conflict of the device Slot, on this device.
        $of = $this.Server.ConflictOf["$Name|$Slot"]
        if ($null -eq $Device.State -or $Device.Revoked) { return $false }
        if ($null -ne $of -and ($null -eq $Device.Keys -or -not $Device.Keys.KeySet.Contains($of.Key) -or $null -eq $Device.Keys.KnownSet[$of.By])) { return $false }
        if (-not $this.Sync($Device, @($Name))) { return $false }
        $isOwn = $Slot -ceq "$($Device.I)"
        if (-not ($isOwn ? $Device.Conflicts.ContainsKey($Name) : $null -ne $this.Server.Conflicts["$Name|$Slot"])) { return $false }
        if ($Device.Torn.Contains($Name) -or $this.Large($Device, $Name).Count) { return $false }
        $current = $this.Server.Items[$Name]
        if ($null -ne $current -and -not $this.Usable($Device, $Name, $current)) { return $false }
        $list = $this.AskChoices($Device, $Name, $Slot, $this.ShownLimit)
        $bases = $list.Bases
        $shownNow = $this.AskShown($Device, $Name, $bases, $bases, $this.LeftOver($Device, $Name, $Slot, $bases), $null)
        $this.Gap($Device, $Name)
        $number = $this.Chosen($Choice, $bases)
        if ($number -lt 0 -or $number -ge $bases.Count) { return $false }
        $base = & $this.Real['Get-StrongboxShownContent'] -Shown $shownNow.Text -Choice $number
        $made = $this.Change($Device, $Name, $base, @{ Settles = $bases; Also = @($bases -cne $base); IsPick = $true; Shown = $shownNow; Rule = 'shown' })
        if ($null -eq $made) { return $false }
        $null = $this.Sync($Device, @($Name))
        return $true
    }

    [bool] BringBack($Device, [string] $Name, [string] $Want) {
        if ($null -eq $Device.State -or $Device.Revoked) { return $false }
        if (-not $this.Sync($Device, @($Name))) { return $false }
        $current = $this.Server.Items[$Name]
        if ($null -ne $current -and -not $this.Usable($Device, $Name, $current)) { return $false }
        $old = [Collections.Generic.List[string]]::new()
        foreach ($view in $this.ViewsOf($Device, $Name, $this.Server.History[$Name].Entries)) {
            if ($view.Opens) { foreach ($content in $view.Kind -ceq 'conflict' ? $view.Choices : @($view.Content)) { if (-not $content.IsRemoval) { $old.Add($content.Base) } } }
        }
        if (-not $Want) { if (-not $old.Count) { return $false }; $Want = $this.OneOf($old) }
        if (-not $old.Contains($Want) -or $Device.Conflicts.ContainsKey($Name)) { return $false }
        $shownNow = $this.Sight($Device, $Name)
        $this.Gap($Device, $Name)
        if ($null -eq $Device.State -or $null -eq $this.Change($Device, $Name, $Want, @{ Shown = $shownNow; Rule = 'shown_back' })) { return $false }
        $null = $this.Sync($Device, @($Name))
        return $true
    }

    # ---- an item whose current envelope does not open or does not count

    [bool] Waits($Device, [string] $Name) {
        # A person is asked about this item on this device.
        $current = $this.Server.Items[$Name]
        return $null -ne $current -and $null -ne $Device.State -and -not $Device.Revoked -and -not $this.Usable($Device, $Name, $current) -and -not $this.IsAside($Device, $Name)
    }
    [object[]] Waiting() { return @(foreach ($one in $this.Live()) { foreach ($name in [SyncWorld]::ItemNames) { if ($this.IsTrustable($one) -and $this.Waits($one, $name)) { , @($one, $name) } } }) }
    [bool] IsTrustable($Device) { return $null -ne $Device.List -and $null -ne $Device.Keys -and $Device.Keys.VaultId -ceq $Device.List.VaultId -and -not $this.IsBehind($Device) }
    [bool] IsBehind($Device) {
        foreach ($id in $Device.List.Members) { if ($null -eq $Device.Keys.KnownSet[$id]) { return $true } }
        foreach ($id in $Device.List.Former) { if (-not $Device.Keys.KnownSet[$id].former) { return $true } }
        foreach ($one in $this.FileOf($Device, $Device.List).keys) { if (-not $Device.Keys.KeySet.Contains($one.key)) { return $true } }
        return $false
    }
    [bool] IsAside($Device, [string] $Name) {
        if (-not $Device.Aside.ContainsKey($Name)) { return $false }
        if (-not $this.Off.aside_side -and $this.Choices($Device, $Name).Count) { return $false }
        return $this.Off.aside_hash -or $Device.Aside[$Name] -ceq $this.Server.Items[$Name].EnvelopeHash
    }
    [bool] WaitsForNothing($Device, [string] $Name) {
        return $this.Sync($Device, @($Name)) -and $null -ne $this.Server.Items[$Name] -and -not $this.Usable($Device, $Name, $this.Server.Items[$Name]) -and -not $this.Choices($Device, $Name).Count
    }
    [bool] SetAside($Device, [string] $Name) {
        # Begins with a run, as a pick does.
        if (-not $this.WaitsForNothing($Device, $Name)) { return $false }
        $shownHash = $this.Server.Items[$Name].EnvelopeHash
        $this.Gap($Device, $Name)
        if (-not $this.WaitsForNothing($Device, $Name)) { return $false }
        $hash = $this.Server.Items[$Name].EnvelopeHash
        if ($hash -cne $shownHash) {
            if (-not $this.Off.shown_aside) { return $false }
            $this.Bad('an envelope is set aside that nobody was shown')
        }
        if ($this.Pending($Device, $Name).Count) { $this.Bad('set aside, and a value that nobody was told of') }
        $this.Tally('set aside')
        $Device.Aside[$Name] = $hash
        return $true
    }

    [object] LookAtWaiting($Device, [string] $Name) {
        # What a person sees of such an item, or null when it does not wait.
        $this.Strange($Device, $Name)
        $current = $this.Server.Items[$Name]
        if ($null -eq $current -or $this.Usable($Device, $Name, $current)) { return $null }
        $bases = $this.Choices($Device, $Name)
        $left = $this.LeftOver($Device, $Name, '', $bases)
        $this.LeftOut = $left.Count
        $text = $bases.Count ? $this.AskShown($Device, $Name, $bases, $bases, $left, $current.EnvelopeHash) : $null
        return @{ Envelope = $current; Bases = $bases; Left = $left; Shown = $text }
    }
    [bool] Answer($Device, [string] $Name, $Choice) { return $this.Answer($Device, $Name, $Choice, $null) }
    [bool] Answer($Device, [string] $Name, $Choice, $Between) {
        # One run shows the choices and another one sends the pick. Between is a block for what happens between the two.
        try {
            $look = $this.Runs($Device, 'look', @($Name))
            if ($null -eq $look) { return $false }
            if ($null -ne $Between) { $null = & $Between $look } else { $this.Gap($Device, $Name) }
            if ($null -eq $Device.State) { return $false }
            return [bool]$this.Runs($Device, 'answer', @($Name, $Choice, $look))
        }
        catch [SimStop] { return $false } catch [SimRefused] { return $false }
        return $false
    }
    [bool] SendAnswer($Device, [string] $Name, $Choice, $Look) {
        $current = $this.Server.Items[$Name]
        if ($null -eq $current) { return $false }
        $this.Strange($Device, $Name)
        if ($this.Usable($Device, $Name, $current) -or $null -eq $Look.Shown -or $this.Large($Device, $Name).Count -or $current.Revision -ne $Look.Envelope.Revision) { return $false }
        if ($Device.Plans.ContainsKey($Name) -or $Device.Bare.Contains($Name) -or $Device.Torn.Contains($Name)) { return $false }
        $now = $this.AskChoices($Device, $Name, '', 100000).Bases
        if (-not $now.Count) { return $false }
        if (-not $this.Off.shown -and -not $this.AskFits($Device, $Name, $Look.Shown.Text, $now, $current.EnvelopeHash)) { $this.Tally('asked again'); return $false }
        $bases = $Look.Bases
        $this.SeesAnswer($Device, $Name, $Look)
        $number = $this.Chosen($Choice, $bases)
        if ($number -lt 0 -or $number -ge $bases.Count) { return $false }
        $base = & $this.Real['Get-StrongboxShownContent'] -Shown $Look.Shown.Text -Choice $number
        if ($current.Revision -eq [long]::MaxValue) { return $false }
        $revision = $current.Revision + 1
        if ($this.Off.next_revision) { $revision = [Math]::Max($current.Revision, [long]$Device.Highest[$Name]) + 1 }
        $there = $this.Off.only_lacking ? @($this.Removed) : $this.HeldThere($Device, $Name)
        $along = @(if (-not $this.Off.answer_settles) { foreach ($one in $bases) { if ($one -cne $base -and $there -cnotcontains $one) { $one } } })
        $this.Place($Device, $Name, 'before the pick is stored', $false)
        try { $this.AskRequest($Device, $Name); $this.AffordAll($Device, $Name, $false, $base, $along) }
        catch [SimNoAnswer] { return $false }
        catch [SimNoRoom] { $this.Tally('no room'); $null = $this.Stuck.Add("$($Device.I)|$Name"); return $false }
        if ($this.Box($Device).Refuses -or -not [object]::ReferenceEquals($this.Server.Items[$Name], $current)) { return $false }      # 409: the person is asked again
        $sent = $this.StoreRevision($Device, $Name, [SimEnvelope]@{ Kind = 'item'; Revision = $revision; EnvelopeHash = $this.NewHash(); Settles = $this.Off.answer_settles ? @() : $bases; Base = $base }, $along, $false)
        $this.Changes["pick $($sent.EnvelopeHash)"] = $base
        $this.Changes["pick $($this.Server.Items[$Name].EnvelopeHash)"] = $base
        if ($null -ne $this.Log) { $this.Say("D$($Device.I) answers $Name with $($this.Show($base))") }
        $this.Tally('asked about an item that waits')
        $this.Place($Device, $Name, 'after the pick', $false)
        if (-not $this.Quiet -and $this.Chance() -lt .1) { return $true }       # the answer is lost
        # The IDs that the text of what was shown carries: records that were open then.
        $Device.Answered = [pscustomobject]@{ Name = $Name; EnvelopeHash = $sent.EnvelopeHash; RecordIds = (& $this.Real['Read-StrongboxShown'] -Shown $Look.Shown.Text).RecordIds }
        $this.AllItems($Device, @($Name))                                       # it is taken like any other
        return $true
    }

    # ================ the judge: reads the world itself and calls nothing that it judges

    [string] ShowKept($Device, [string] $Name) { return ($Device.Conflicts[$Name].kept | Where-Object { $_ } | ForEach-Object { $this.Show($_.content.Base) }) -join ' ' }

    [Collections.Generic.List[string]] OnDevices() {
        # Every content that stands on some device. A plan holds values too, and what it writes over is known elsewhere.
        $all = [Collections.Generic.List[string]]::new()
        foreach ($one in $this.Devices) {
            foreach ($name in $one.Vault.Keys) { $all.Add($this.Held($one, $name)) }
            foreach ($record in $one.Records) {
                $all.Add($record.content.Base)
                if ($null -ne $record.before) { $all.Add($record.before.Base) }
                foreach ($content in $record.alsoKeep) { $all.Add($content.Base) }
            }
            foreach ($conflict in $one.Conflicts.Values) {
                if ($null -ne $conflict.server) { $all.Add($conflict.server.Base) }
                foreach ($kept in $conflict.kept) { $all.Add($kept.content.Base) }
            }
            foreach ($plan in $one.Plans.Values) {
                $parts = $plan.parts
                if ($null -ne $parts.vault.after -and -not [object]::ReferenceEquals($parts.vault.before, $parts.vault.after)) { $all.Add($this.Content($parts.vault.after.value, $parts.vault.after.notes.owner, $parts.manifest.after.purpose)) }
                if ($null -ne $parts.conflict.after) {
                    if ($null -ne $parts.conflict.after.server) { $all.Add($parts.conflict.after.server.Base) }
                    foreach ($kept in $parts.conflict.after.kept) { $all.Add($kept.content.Base) }
                }
            }
        }
        return $all
    }
    [bool] InHistory([string] $Base) { foreach ($name in [SyncWorld]::ItemNames) { if ($this.Server.History[$name].Bases.Contains($Base)) { return $true } }; return $false }
    [string[]] GoneSince($Before) {
        $now = [Collections.Generic.HashSet[string]]::new($this.OnDevices())
        $gone = [Collections.Generic.HashSet[string]]::new()
        foreach ($base in $Before) { if (-not $now.Contains($base) -and $base -cne $this.Removed -and -not $this.InHistory($base)) { $null = $gone.Add($base) } }
        return [string[]]@($gone)
    }

    [object] Begin() { $this.Depth++; return $this.OnDevices() }
    [void] End($Before, [string] $What, [bool] $IsExempt) {
        # No step makes the last copy of a value or a note vanish.
        $this.Depth--
        $gone = @(foreach ($base in $this.GoneSince($Before)) { if (-not $this.Dropped.Contains($base) -and -not $this.Allowed.Contains($base)) { $base } })
        if (-not $this.Depth) { $this.Allowed.Clear() }
        if (-not $gone.Count -or $IsExempt -or $null -ne $this.Lost) { return }
        $values = [Collections.Generic.HashSet[string]]::new()
        $purposes = [Collections.Generic.HashSet[string]]::new()
        foreach ($base in @($this.OnDevices()) + @(foreach ($name in [SyncWorld]::ItemNames) { $this.Server.History[$name].Bases })) {
            if ($base -ceq $this.Removed) { continue }
            $null = $values.Add($this.Contents[$base].Value)
            $null = $purposes.Add("$($this.Contents[$base].Notes.purpose)")
        }
        # What a stopped write left half made is gone when its value and its note stand elsewhere.
        $gone = @(foreach ($base in $gone) {
                $one = $this.Contents[$base]
                if (-not ($this.Halves.Contains($base) -and $values.Contains($one.Value) -and (-not $one.Notes.purpose -or $purposes.Contains($one.Notes.purpose)))) { $base }
            })
        if (-not $gone.Count) { return }
        $kind = 'notes'
        foreach ($base in $gone) { if (-not $values.Contains($this.Contents[$base].Value)) { $kind = 'value' } }
        $this.Lost = "lost $kind by '$What': $(($gone | ForEach-Object { $this.Show($_) }) -join ' ')"
        $this.Say("LOST $($this.Lost)")
    }

    [bool] CanOpen($Device, [SimEnvelope] $Envelope) {
        return $Device.Keys.KeySet.Contains($Envelope.Key) -and $null -ne $Device.Keys.KnownSet[$Envelope.By] -and -not $Envelope.Formless -and -not $Envelope.Signer -and -not $Envelope.Moved
    }
    static [bool] IsHonest([SimEnvelope] $Envelope) {
        return $null -ne $Envelope -and $Envelope.Kind -ceq 'item' -and -not ($Envelope.Forged -or $Envelope.Signer -or $null -ne $Envelope.Dual -or $Envelope.Moved -or $Envelope.Formless)
    }
    [Collections.Generic.HashSet[string]] Told($Device) {
        # Whom this device was told to be former, by all that is stored on it now: the list on it says so too when the rest is older.
        $all = [Collections.Generic.HashSet[string]]::new()
        if ($null -eq $Device.List) { return $all }
        $all.UnionWith($Device.List.Former)
        if ($null -ne $Device.Keys -and $Device.Keys.VaultId -ceq $Device.List.VaultId) { $all.UnionWith($Device.Keys.Told) }
        return $all
    }
    [Collections.Generic.HashSet[string]] Reach() {
        # The vault keys that some device has which is in the hands of the person.
        $all = [Collections.Generic.HashSet[string]]::new()
        foreach ($one in $this.Devices) {
            if ($null -eq $one.State -or $null -eq $one.List -or $this.Ghosts.ContainsKey($one.Id)) { continue }
            if ($null -ne $one.Keys -and $one.Keys.VaultId -ceq $one.List.VaultId) { $all.UnionWith($one.Keys.KeySet) }
            $all.UnionWith($one.List.Keys)
        }
        return $all
    }
    [void] Seals($Device) {
        if (-not $this.Ghosts.Count) { return }
        $told = $this.Told($Device)
        foreach ($id in $this.Ghosts.Keys) { if ($told.Contains($id) -and $this.GhostKeys($id).Contains($Device.Seal)) { $this.Bad('seals with a key of a removed device') } }
    }

    [bool] MayTake($Device, $State, [SimEnvelope] $Envelope, $Told) {
        # Worked out from the lists that the device took: its maker is no former member, or the device took it before, or it is vouched for.
        if (-not $Told.Contains($Envelope.By) -or $Device.Vouched -ccontains $Envelope.EnvelopeHash) { return $true }
        foreach ($one in $State.seen) { if ($one.envelopeHash -ceq $Envelope.EnvelopeHash) { return $true } }
        return $false
    }
    [void] SeesState($Device, [string] $Name, $After, $Plan) {
        $state = $this.StateOf($Device, $Name)
        if ($null -eq $After -or $null -eq $Plan.Past) { return }
        $was = [Collections.Generic.HashSet[string]]::new()
        foreach ($one in $state.seen) { $null = $was.Add($one.envelopeHash) }
        $new = [Collections.Generic.HashSet[string]]::new()
        foreach ($one in $After.seen) { if (-not $was.Contains($one.envelopeHash)) { $null = $new.Add($one.envelopeHash) } }
        if ($After.envelopeHash) { $null = $new.Add($After.envelopeHash) }
        $told = $null
        $isThere = $false
        foreach ($envelope in $Plan.Past) {
            if ($null -ne $state -and $envelope.EnvelopeHash -ceq $state.envelopeHash) { $isThere = $true }
            if (-not $new.Contains($envelope.EnvelopeHash)) { continue }
            if ($null -eq $told) { $told = $this.Told($Device) }
            if (-not $this.MayTake($Device, $state, $envelope, $told)) { $this.Bad('took a revision of a removed device') }
            if ($envelope.Formless) { $this.Bad('took a payload without the form') }
            if ($envelope.Moved -or $envelope.Signer) { $this.Bad('took an envelope that is not what it says') }
        }
        if ($null -ne $state -and $After.revision -lt $state.revision -and $isThere -and [long]$Plan.Page.Revision -ge $state.revision) { $this.Bad('an accepted record lowered the last seen revision') }
    }
    [void] SeesPlan($Device, [string] $Name, $Plan) {
        # No conflict opens over notes alone: what was found on the device, with a value that the history has, belongs into the history.
        $parts = $Plan.parts
        if ($null -ne $parts.conflict.before -or $null -eq $parts.conflict.after -or $null -eq $Plan.Past) { return }
        $state = $parts.state.before
        $isThere = $null -eq $state -or -not $state.envelopeHash
        $values = [Collections.Generic.HashSet[string]]::new()
        foreach ($envelope in $Plan.Past) {
            if ($null -ne $state -and $envelope.EnvelopeHash -ceq $state.envelopeHash) { $isThere = $true }
            if ($envelope.Kind -ceq 'conflict' -or -not $this.CanOpen($Device, $envelope) -or $envelope.Base -ceq $this.Removed) { continue }
            $null = $values.Add($this.Contents[$envelope.Base].Value)
        }
        if (-not $isThere -or [long]$Plan.Page.Revision -lt [long]$state.revision) { return }
        $made = @(foreach ($record in $this.RecordsOf($Device, $Name)) { $record.content.Base; foreach ($content in $record.alsoKeep) { $content.Base } })
        foreach ($one in $parts.conflict.after.kept) {
            if (-not $one.content.IsRemoval -and $made -cnotcontains $one.content.Base -and $values.Contains($one.content.Value)) { $this.Bad('a conflict over notes only') }
        }
    }

    [void] Note($Device, [string] $Name) {
        # The contents that the vault held while the present last seen was the last seen, whoever typed them.
        $at = "$($Device.I)|$Name"
        $state = $this.StateOf($Device, $Name)
        $held = $this.Held($Device, $Name)
        if (-not $held) { $held = $this.Removed }
        $was = $this.Under[$at]
        if ($null -ne $was -and $was.Hash -ceq $state.envelopeHash -and $was.Have.Contains($held)) { return }
        $have = [Collections.Generic.HashSet[string]]::new()
        if ($null -ne $was) {
            if ($was.Hash -ceq $state.envelopeHash) { $have.UnionWith($was.Have) }
            elseif ($state.base -and $was.Have.Contains($state.base)) { $null = $have.Add($state.base) }
        }
        $null = $have.Add($held)
        $this.Under[$at] = @{ Hash = $state.envelopeHash; Have = $have }
    }
    [void] KnowsAtChange($Device, [string] $Name, $Record, $Mine, $Shown, $Have, $State) {
        # Knew is what the person had before them: what was seen, not what was only counted, and what the open records before a pick knew. Without
        # anything shown it is the open records, what the vault held, and the last seen content if the vault held that too. WasTold is the envelope
        # of which the person was told that the server has another value.
        $at = "$($Device.I)|$Name"
        $hash = "$($State.envelopeHash)"
        $heardOf = if ($null -eq $Shown) { $this.Heard[$at] } elseif ($this.Off.last_said) { $null } else { $Shown.Hash }
        if (-not $hash -or $heardOf -cne $hash) { $heardOf = $null }
        $told = @($heardOf | Where-Object { $_ })
        $knewOf = if ($Record.IsPick) {
            foreach ($one in $Mine) { $told += @($this.WasTold[$one.recordId]) }
            @($Record.settles) + @(foreach ($one in $Mine) { $this.Knew[$one.recordId] })
        }
        elseif ($null -ne $Shown) { @($Shown.Seen) }
        else { @(foreach ($one in $Mine) { $one.content.Base }) + @($null -ne $Record.before ? $Record.before.Base : $this.Removed) + @(if ($State.base -and $Have.Contains($State.base)) { $State.base }) }
        $this.Knew[$Record.recordId] = [string[]]@($knewOf)
        $this.WasTold[$Record.recordId] = [string[]]@($told)
        if ($null -eq $Shown) { return }
        $this.Heard[$at] = $heardOf
        # Decided on while this was the last seen.
        $was = $this.Under[$at]
        $all = [Collections.Generic.HashSet[string]]::new($was.Have)
        $all.UnionWith([string[]]@($knewOf))
        $this.Under[$at] = @{ Hash = $was.Hash; Have = $all }
    }
    [void] SeesSend($Device, [string] $Name, $Record, [SimEnvelope] $Over) {
        # A change goes only over what the person had before them, or was told of.
        if ($this.Mixed.Contains("$($Device.I)|$Name") -or -not [SyncWorld]::IsHonest($Over) -or $Over.Base -ceq $Record.content.Base) { return }
        if ($this.Knew[$Record.recordId] -ccontains $Over.Base -or $this.WasTold[$Record.recordId] -ccontains $Over.EnvelopeHash) { return }
        $this.Bad("a $($Record.IsPick ? 'pick' : 'change') goes over a value that nobody was told of")
    }
    [string[]] Pending($Device, [string] $Name) {
        # The contents that a pick on this device puts out of sight: its own side, its open conflict, and the newest honest revision that
        # it could read and that no revision which counts was written on top of.
        $mine = $this.RecordsOf($Device, $Name)
        $held = $this.Held($Device, $Name)
        $state = $this.StateOf($Device, $Name)
        $out = @(if ($mine.Count) { $mine[-1].content.Base } elseif ($held) { $held } elseif ($state.deleted) { $this.Removed })
        $conflict = $Device.Conflicts[$Name]
        if ($null -ne $conflict) { $out += @($conflict.server.Base) + @($conflict.kept.content.Base) }
        $told = $this.Told($Device)
        $high = 0L
        $newest = @()
        $counted = 0L
        foreach ($one in $this.Server.History[$Name].Entries) {
            if ($one.Kind -cne 'item') { continue }
            if ($this.CanOpen($Device, $one) -and $this.MayTake($Device, $state, $one, $told) -and $one.Revision -gt $counted) { $counted = $one.Revision }
            $isReadable = ($Device.Keys.KeySet.Contains($one.Key) -or $Device.List.Keys.Contains($one.Key)) -and ($null -ne $Device.Keys.KnownSet[$one.By] -or $Device.List.Members.Contains($one.By) -or $Device.List.Former.Contains($one.By))
            if (-not [SyncWorld]::IsHonest($one) -or -not $isReadable -or $one.Revision -lt $high) { continue }
            if ($one.Revision -gt $high) { $high = $one.Revision; $newest = @() }
            $newest += $one.Base
        }
        if ($counted -le $high) { $out += $newest }
        return [string[]]@($out | Where-Object { $_ } | Select-Object -Unique)
    }
    [void] SeesAnswer($Device, [string] $Name, $Look) {
        foreach ($base in $this.Pending($Device, $Name)) {
            if ($Look.Bases -cnotcontains $base -and $Look.Left -cnotcontains $base) { $this.Bad('a pick on an item that waits, and a value that nobody was told of') }
        }
    }
    [string] Fault() { return $this.Lost ? $this.Lost : $this.Broke }

    # ================ simulated: the attacker

    [SimEnvelope] Forged([string] $Name, [string] $Who, [hashtable] $More) {
        $now = $this.Server.Items[$Name]
        $made = [SimEnvelope]@{
            Kind = 'item'; Revision = [long]$now.Revision + 1; EnvelopeHash = $this.NewHash(); Base = $this.Content("evil$($this.NextNumber())", $null, $null)
            By = $Who; UpdatedAt = $this.Time(); Forged = $true; Size = $this.Big
        }
        $made.Key = $More.Key ? $More.Key : $this.OneOf($this.GhostKeys($Who))
        foreach ($field in $More.Keys) { $made.$field = $More[$field] }
        return $made
    }
    [int] Flood([string] $Who, [int] $Many) {
        # A stolen device that is still a member makes new items. Returns how many the server took.
        $done = 0
        for ($i = 0; $i -lt $Many; $i++) { $name = "f$($this.NextNumber())"; if ($this.Store($name, $this.Forged($name, $Who, @{ Key = $this.Server.List.Key }), $true)) { $done++ } }
        return $done
    }
    [SimEnvelope] Copied([string] $Name, [SimEnvelope] $Envelope, [string] $Who) {
        # Same item, revision, epoch and tag, other content. The hash of the signed text differs.
        $made = $this.Forged($Name, $Who, @{ Revision = $Envelope.Revision })
        if ($this.Off.hash) { $made.EnvelopeHash = $Envelope.EnvelopeHash }
        $this.Server.History[$Name] = [SimHistory]::Of(@(foreach ($one in $this.Server.History[$Name].Entries) { [object]::ReferenceEquals($one, $Envelope) ? $made : $one }))
        $null = $this.Dropped.Add($Envelope.Base)
        if ([object]::ReferenceEquals($this.Server.Items[$Name], $Envelope)) { $this.Server.Items[$Name] = $made }
        return $made
    }
    [void] Junk([string] $Who) { $null = $this.Store('a', $this.Forged('a', $Who, @{ Key = $this.NewKey(1) }), $false) }

    [void] Attack([string] $Kind) {
        $name = $this.OneOf([SyncWorld]::ItemNames)
        $now = $this.Server.Items[$name]
        if (-not $Kind) { $Kind = $this.OneOf(('lie', 'lie', 'lie', 'steal', 'bring', 'fork', 'noise') + @('ghost') * 8) }
        switch ($Kind) {
            'noise' { $this.Noisy = -not $this.Noisy; $this.Tally('attack: noise'); return }
            'steal' { $null = $this.Steal($this.OneOf($this.Devices)); return }
            'bring' { if ($this.Lists.Count) { $this.Tally('attack: bring'); $null = $this.PutList($this.OneOf($this.Lists), '', $null, 'away') }; return }
            'fork' {
                # A restored list, and a device that slept signs the next one from it.
                $old = @($this.Lists | Select-Object -Last 5 | Select-Object -SkipLast 1)
                $list = $old.Count ? $this.OneOf($old) : $this.Server.List
                $this.Server.List = $list
                $slept = @(foreach ($one in $this.Live()) { if ($one.List.Version -lt $list.Version -or ($one.List.Version -eq $list.Version -and [string]::CompareOrdinal($one.List.Hash, $list.Hash) -le 0)) { $one } })
                $this.Tally('attack: fork')
                $this.Say("ATTACK fork to $($this.ShowList($list))")
                for ($i = $this.OneOf((1, 2)); $i -gt 0; $i--) { if ($slept.Count) { $null = $this.MakeList($this.OneOf($slept)) } }
                return
            }
            'lie' {
                $this.Tally('attack: lie')
                if ($null -ne $this.Lie) { $this.Lie = $null; $this.Say('ATTACK lie ends'); return }
                if (-not $this.Lists.Count) { return }
                $list = $this.OneOf(@($this.Lists | Select-Object -Last 4))
                if ($this.Ghosts.Count -and $this.Chance() -lt .15) { $list = $this.FalseList($list, $list.Version + 5, $null) }
                $more = @{ Drops = $this.Chance() -lt .2; Gone = @(if ($this.Chance() -lt .15) { $list.Members }); Anyway = $this.Chance() -lt .1; Refuses = $this.Chance() -lt .15 }
                if ($this.Chance() -lt .15) { $more.Stops = @(foreach ($id in $list.Members) { "$id|nobody" }) }
                $this.TellLie($list, @(foreach ($i in 0..2) { if ($this.Chance() -lt .6) { $i } }), $more)
                $this.Say("ATTACK lie to $($this.Lie.Who): $($this.ShowList($list)), drops $($more.Drops), gone $($more.Gone.Count), anyway $($more.Anyway), refuses $($more.Refuses), stops $($more.Stops.Count)")
                return
            }
        }
        if (-not $this.Ghosts.Count) { return }
        $who = $this.OneOf(@($this.Ghosts.Keys | Sort-Object))
        $isInside = $this.Token($who)
        if (-not $isInside -and $null -eq $this.Lie -and $this.Chance() -lt .5) { return }
        $kinds = @('later', 'later', 'made-up key', 'no form', 'stop', 'false list', 'dual') + $($isInside ? ('flood', 'flood', 'conflict', 'many') : ('copy', 'old', 'moved', 'hidden', 'false maker'))
        $this.Ghost($this.OneOf($kinds), $name, $who, $isInside)
    }

    [void] Ghost([string] $Kind, [string] $Name, [string] $Who, [bool] $IsInside) {
        # What a stolen device does with its token, or after the removal with a server that helps it.
        $now = $this.Server.Items[$Name]
        $this.Tally("attack $($IsInside ? 'by a member' : 'after the removal'): $Kind")
        $this.Say("ATTACK $Kind by $($Who.Substring(0, 4)) on $Name, member $IsInside")
        $keys = @($this.GhostKeys($Who) | Sort-Object)
        $items = @(foreach ($one in $this.Server.History[$Name].Entries) { if ($one.Kind -ceq 'item') { $one } })
        switch ($Kind) {
            'later' {
                $open = @(foreach ($one in $this.Devices) { $this.RecordsOf($one, $Name) })
                $more = @{ Settles = [string[]]@($open.content.Base; foreach ($one in $this.Devices) { $one.Conflicts[$Name].kept.content.Base }) | Where-Object { $_ } }
                if (-not $more.Settles) { $more.Settles = @() }
                $id = $this.OneOf(@($open.recordId | Where-Object { $_ }) + '')
                if ($id) { $more.RecordId = $id }
                if ($this.Chance() -lt .3) { $more.Base = $this.Removed }
                if (-not $IsInside -and $this.Chance() -lt .1) { $more.Revision = $this.OneOf((([long]::MaxValue - 1), 1000000000000)); $more.Huge = $true }
                $made = $this.Forged($Name, $Who, $more)
                $null = $this.Store($Name, $made, $IsInside)
                if (-not $made.Huge) { return }
                # Shown for a while. Then a backup from before is put back, and what was stored on top of it is gone.
                foreach ($one in $this.Live()) { $null = $this.Sync($one) }
                if ($null -ne $now) { $this.Server.Items[$Name] = $now } else { $this.Server.Items.Remove($Name) }
                $this.Server.History[$Name] = [SimHistory]::Of(@(foreach ($one in $this.Server.History[$Name].Entries) {
                            if ($one.Kind -ceq 'item' -and $one.Revision -ge $made.Revision) { $null = $this.Dropped.Add($one.Base) } else { $one }
                        }))
            }
            'made-up key' { $key = $this.NewKey(1); $null = $this.Store($Name, $this.Forged($Name, $Who, @{ Key = $key }), $true); $null = $this.Ghosts[$Who].Add($key) }
            'no form' { $null = $this.Store($Name, $this.Forged($Name, $Who, @{ Formless = $true }), $IsInside) }
            'stop' { if ($IsInside) { foreach ($id in $this.Server.List.Members) { if ($id -cne $Who) { $this.AddStop($this.Server, $id, $Who) } } } }
            'false list' { $null = $this.PutList($this.FalseList($this.Server.List, $this.Server.List.Version + 1, $null), '', $null, 'away') }
            'flood' { if ($this.Flood($Who, 3) -lt 3) { $this.Tally('new items refused') } }
            'many' { for ($i = $this.OneOf((2, 5)); $i -gt 0; $i--) { $null = $this.Store($Name, $this.Forged($Name, $Who, @{}), $true) } }
            'conflict' {
                # Its own open conflict, with choices of its own making.
                $at = "$Name|thief$($Who.Substring(0, 6))"
                $choices = @($null -ne $now ? $now.Base : $this.Removed) + @(for ($i = $this.ShownLimit -lt 100 ? $this.ShownLimit - 1 : 4; $i -gt 0; $i--) { $this.Content("evil$($this.NextNumber())", $null, $null) })
                $size = 0L
                foreach ($base in $choices) { $size += $this.SizeOf($base) }
                if ($null -ne $this.Server.Conflicts[$at] -or -not $this.HasRoom($Who, $false, $size)) { return }
                $this.Server.Conflicts[$at] = [string[]]$choices
                $this.Server.ConflictOf[$at] = @{ By = $Who; Key = $this.OneOf($keys) }
                $this.Server.ConflictSize[$at] = @{ By = $Who; Size = $size }
                $this.Took($Who, $false, $size, $size)
            }
            'dual' {
                $both = @{}
                foreach ($key in $keys | Sort-Object { $this.Chance() } | Select-Object -First 2) { $both[$key] = $this.Content("dual$($this.NextNumber())", $null, $null) }
                $key = @($both.Keys | Sort-Object)[0]
                $null = $this.Store($Name, $this.Forged($Name, $Who, @{ Key = $key; Base = $both[$key]; Dual = $both }), $false)
            }
            'copy' { if ($items.Count) { $null = $this.Copied($Name, $this.OneOf($items), $Who) } }
            'old' { if ($items.Count) { $this.Server.Items[$Name] = $this.OneOf($items) } }
            'moved' {
                $other = $this.Server.Items[$Name -ceq 'a' ? 'b' : 'a']
                if ($null -ne $other) { $null = $this.Store($Name, $other.With(@{ Moved = $true; Revision = [Math]::Max(1, [long]$now.Revision + $this.OneOf((0, 1))); EnvelopeHash = $this.NewHash() }), $false) }
            }
            'hidden' { $this.Server.Items.Remove($Name) }
            'false maker' { if ($this.Live().Count) { $null = $this.Store($Name, $this.Forged($Name, $Who, @{ By = $this.OneOf($this.Live()).Id; Signer = $Who }), $true) } }
        }
    }

    # ================ simulated: backups

    [void] RestoreServer([SimServer] $Copy) { $this.Server = $Copy.Copy(); $this.Say('the server is restored') }
    [void] RestoreParts($Device, [string[]] $Parts, $From) {
        # Each part of a device's storage goes back alone. From is one copy of the device, or a list with one for each part.
        $at = 0
        foreach ($part in $Parts) {
            $copy = ($From -is [SimDevice] ? $From : $From[$at++]).Copy()
            $this.Tally("restored: $part")
            $this.Say("D$($Device.I) gets back: $part")
            switch ($part) {
                'state' { if ($null -ne $copy.State -and $null -ne $Device.State) { $this.StatePutBack($Device, $copy) } }
                'keys' { if ($null -ne $Device.State) { $Device.Keys = $copy.Keys } }
                'vault' { $Device.Vault = $copy.Vault; $Device.Manifest = $copy.Manifest }
                'records' { $Device.Records = $copy.Records }
                'conflicts' { $Device.Conflicts = $copy.Conflicts }
                'plans' { $Device.Plans = $copy.Plans }
            }
            if ($part -cnotin 'plans', 'keys') { foreach ($name in [SyncWorld]::ItemNames) { $null = $this.Mixed.Add("$($Device.I)|$name") } }
        }
    }
    [void] StatePutBack($Device, [SimDevice] $Copy) {
        # sync-state.json holds the list and what it vouches for. The keys, with the IDs and who is former, are kept apart from it.
        $Device.State = $Copy.State
        $isStolen = $this.Ghosts.ContainsKey($Copy.Id)
        if ($Copy.Id -cne $Device.Id) { $Device.Revoked = $true; return }           # the token fits no ID: it leaves and joins again
        $Device.List = $Copy.List; $Device.Vouched = $Copy.Vouched; $Device.Aside = $Copy.Aside; $Device.Bare = $Copy.Bare
        if ($this.Off.kept_together -and $null -ne $Device.Keys) { $Device.Keys = [SimKeys]::new($Copy.Keys.VaultId, $Copy.Keys.Known, $Device.Keys.Keys, $Copy.Keys.Told) }
        if ($isStolen) { $Device.Revoked = $true }
    }

    # ================ a random run

    [void] Meanwhile($Device) {
        $x = $this.Chance()
        $others = @(foreach ($one in $this.Live()) { if (-not [object]::ReferenceEquals($one, $Device)) { $one } })
        $other = $others.Count ? $this.OneOf($others) : $null
        if ($x -lt .5 -or $null -eq $other) { $this.Attack($this.OneOf(('lie', 'lie', 'bring', 'fork', 'ghost', 'ghost'))) }
        elseif ($x -lt .6) { $null = $this.Sync($other) }
        elseif ($x -lt .65) { $null = $this.MakeList($other) }
        elseif ($x -lt .7) {
            # A restored list, from which one that slept goes on.
            $this.Attack('fork')
            if ($null -ne $other.List -and $other.List.Hash -ceq $this.Server.List.Hash) { $this.ChangeSomething($other, $this.OneOf([SyncWorld]::ItemNames), ''); $null = $this.Sync($other) }
        }
        elseif ($x -lt .8 -and $this.Todo.Count) { $null = $this.RemoveGhost($other, $this.OneOf(@($this.Todo | Sort-Object)), '') }
        elseif ($x -lt .95) { $this.ChangeSomething($other, $this.OneOf([SyncWorld]::ItemNames), ''); $null = $this.Sync($other) }
        else { $this.PickAny($other) }
    }
    [void] PickAny($Device) {
        if (-not $this.Server.Conflicts.Count) { return }
        $name, $slot = $this.OneOf(@($this.Server.Conflicts.Keys | Sort-Object)).Split('|')
        $null = $this.Pick($Device, $name, $slot, $null)
    }

    [void] Act() {
        $have = $this.Reach()
        try { $this.OneAct() } catch [SimStop] { $this.Say('stopped') } catch [SimRefused] { $this.Say('refused') }
        $now = $this.Reach()
        foreach ($key in $have) { if (-not $now.Contains($key)) { $null = $this.GoneKeys.Add($key) } }
    }
    [void] OneAct() {
        $x = $this.Chance()
        $live = $this.Live()
        $names = [SyncWorld]::ItemNames
        if ($x -lt .04) {
            $waiting = $this.Waiting()
            if ($waiting.Count) {
                $who, $name = $waiting[$this.Random.Next($waiting.Count)]
                if (-not $this.Answer($who, $name, $null) -and $this.Chance() -lt .5 -and $this.IsTrustable($who) -and $this.Waits($who, $name) -and -not $this.Choices($who, $name).Count) { $null = $this.SetAside($who, $name) }
                return
            }
        }
        if ($x -lt .10) { $this.Attack(''); return }
        if ($x -lt .125) {
            $id = $this.Steal($this.OneOf($this.Devices))
            if ($id -and $this.Chance() -lt .6) { $null = $this.RemoveGhost($this.OneOf($this.Live()), $id, '') }
            return
        }
        if ($x -lt .16 -and $live.Count) {
            $who = $this.OneOf($live)
            if ($x -lt .14 -and $this.Todo.Count) { $null = $this.RemoveGhost($who, $this.OneOf(@($this.Todo | Sort-Object)), ''); return }
            if ($x -lt .15 -and $this.Todo.Count) { $this.AddStop($this.Server, $this.OneOf(@($this.Todo | Sort-Object)), $who.Id); return }
            if ($x -ge .15) {
                # An ID that nobody uses, or a new list for its own sake.
                $idle = [string[]]@(foreach ($id in $who.List.Members) { if ($this.Devices.Id -cnotcontains $id -and -not $this.Ghosts.ContainsKey($id)) { $id } }) | Select-Object -First 1
                $null = $this.MakeList($who, $null, [string[]]@($idle | Where-Object { $_ }), '')
                return
            }
        }
        if ($x -lt .19) { $this.SomeRestore(); return }
        if ($x -lt .192) {
            $at = "$($this.Random.Next(3))|$($this.OneOf($names))|$($this.OneOf(('plan', 'value', 'notes', 'entry', 'record', 'conflict', 'last seen', 'request')))"
            if (-not $this.Block.Remove($at)) { $null = $this.Block.Add($at) }
            $this.Say("refused from now on, or no more: $at")
            return
        }
        if ($x -lt .195 -and $live.Count) { $who = $this.OneOf($live); foreach ($name in $names) { $null = $this.Discard($who, $name) }; return }
        if ($x -lt .20 -and $this.Stuck.Count) { $null = $this.NewIdFor($this.Devices[[int]$this.OneOf(@($this.Stuck | Sort-Object)).Split('|')[0]]); return }
        if ($x -lt .205) {
            # With its token someone clears a device's conflict on the server.
            foreach ($at in @($this.Server.Conflicts.Keys | Sort-Object)) { if (-not $at.Contains('thief')) { $this.ClearConflict($at); return } }
            return
        }
        $who = $this.OneOf($this.Devices)
        $name = $this.OneOf($names)
        $x = $this.Chance()
        $stop = $this.Chance() -lt .1 ? $this.OneOf(('record', 'value', 'notes')) : ''
        if ($x -lt .22) { $this.ChangeSomething($who, $name, $stop) }
        elseif ($x -lt .24) { $null = $this.Change($who, $name, $this.AnySpec()); $this.WriteOutside($who, $name, $false); $null = $this.Change($who, $name, $this.AnySpec()) }
        elseif ($x -lt .26) { $this.EntryThenSave($who, $name) }
        elseif ($x -lt .58) { $null = $this.Sync($who) }
        elseif ($x -lt .66) { $this.PickAny($who) }
        elseif ($x -lt .68) { $null = $this.BringBack($who, $name, '') }
        elseif ($x -lt .74) {
            if ($null -eq $who.State) { $null = $this.Join($who) }
            elseif ($who.Revoked -or $this.Chance() -lt .4) { $null = $this.LeaveGuarded($who) }
        }
        elseif ($x -lt .80) { $this.DeviceCopies[$who.I].Add($who.Copy()) }
        elseif ($x -lt .84) { $this.ServerCopies.Add($this.Server.Copy()) }
        elseif ($x -lt .92) { $this.WriteOutside($who, $name, $false) }
        elseif ($x -lt .97) {
            if (-not $this.DeviceCopies[$who.I].Count) { return }
            $copy = $this.OneOf($this.DeviceCopies[$who.I])
            $part = $this.OneOf(('vault', 'vault', 'all', 'state', 'records', 'conflicts'))
            $this.RestoreParts($who, ($part -ceq 'all' ? ('vault', 'state', 'records', 'conflicts') : @($part)), $copy)
        }
        elseif ($this.ServerCopies.Count) { $this.RestoreServer($this.OneOf($this.ServerCopies)) }
    }
    [void] EntryThenSave($Device, [string] $Name) {
        # A program writes the manifest entry, then saves without naming a note.
        $purpose = "p$($this.NextNumber())"
        $Device.Manifest[$Name] = [pscustomobject]@{ purpose = $purpose }
        $made = $this.Change($Device, $Name, @{ V = "v$($this.NextNumber())"; O = [SyncWorld]::AsIs; P = [SyncWorld]::AsIs })
        if ($null -ne $made -and $made.content.Notes.purpose -cne $purpose) { $this.Bad('a manifest entry made before the save is not in the record') }
    }
    [void] SomeRestore() {
        $who = $this.OneOf($this.Devices)
        $copies = $this.DeviceCopies[$who.I]
        if (-not $copies.Count) { $copies.Add($who.Copy()); return }
        $every = 'state', 'keys', 'records', 'conflicts', 'plans', 'vault'
        $parts = $this.Chance() -lt .5 ? @($this.OneOf($every[0..4])) : @(foreach ($part in $every) { if ($this.Chance() -lt .5) { $part } })
        if ($parts.Count) { $this.RestoreParts($who, $parts, @(foreach ($part in $parts) { $this.OneOf($copies) })) }
        if ($this.ServerCopies.Count -and $this.Chance() -lt .4) { $this.RestoreServer($this.OneOf($this.ServerCopies)) }
    }

    [string] Run([int] $Count) {
        # Three devices, a number of random acts, and the end. Returns what is wrong, or nothing.
        $this.SetPlaces($this.OneOf((1, 2, 3, 2000)))
        $this.ItemLimit = $this.OneOf((4, 8, 1000))
        $this.ShownLimit = $this.OneOf((2, 3, 100))
        $this.Big = $this.OneOf((1000, 8000))
        if ($this.Big -gt 1000 -and $this.Chance() -lt .7) { $this.ShownLimit = 2; $this.Room = 34000 }
        try {
            foreach ($one in $this.Devices) { $null = $this.Join($one) }
            for ($i = 1; $i -le $Count; $i++) {
                $this.Clock += 60
                $this.Say("==== step $i")
                $this.Act()
                if ($this.Fault()) { return $this.Fault() }
            }
            return $this.Verdict()
        }
        catch [SimLoop] { return "goes round: $($_.Exception.Message)" }
        finally { $this.SetPlaces(2000) }
        return ''
    }

    # ================ the end: the server is honest again, and the person does what the devices ask for

    [bool] NewIdFor($Device) {
        # A device that used up its room is removed on another one, and joins anew.
        foreach ($at in @($this.Stuck)) { if ($at.StartsWith("$($Device.I)|")) { $null = $this.Stuck.Remove($at) } }
        $live = $this.Live()
        $others = @(foreach ($one in $live) { if (-not [object]::ReferenceEquals($one, $Device)) { $one } })
        if ($live.Count -eq $others.Count -or -not $others.Count -or $null -eq $this.Remove($this.OneOf($others), @($Device.Id))) { return $false }
        $Device.Revoked = $true
        $this.Tally('a new ID for more room')
        return $true
    }

    [string] Settle() {
        $this.Quiet = $true; $this.Lie = $null; $this.Wall = $null; $this.Hook = $null; $this.Middle = $null; $this.Block.Clear()
        $this.Say('==== the end')
        $calm = 0
        $had = $this.Live().Count -gt 0
        for ($turn = 0; $turn -lt 150; $turn++) {
            $isBusy = $false
            foreach ($one in $this.Devices) {
                if ($one.Revoked) {
                    $have = $this.Reach()
                    $null = $this.LeaveGuarded($one)
                    $one.Revoked = $false
                    $now = $this.Reach()
                    foreach ($key in $have) { if (-not $now.Contains($key)) { $null = $this.GoneKeys.Add($key) } }
                }
                if ($null -eq $one.State) {
                    $isBusy = $true
                    if (-not $this.Join($one) -and $turn -gt 20) { return 'a device cannot join' }
                }
            }
            foreach ($one in $this.Devices) { $null = $this.Sync($one) }
            foreach ($one in $this.Devices) {
                foreach ($name in @($one.Plans.Keys | Sort-Object)) {
                    if (-not $one.Plans[$name].IsDamaged) { continue }
                    # A person discards a plan that does not open, after the device has said that values can be lost with it.
                    $isBusy = $true
                    $one.Plans.Remove($name)
                    $null = $this.Mixed.Add("$($one.I)|$name")
                }
            }
            $live = $this.Live()
            if ($had -and -not $live.Count -and -not $this.Excused) { return 'every honest device is shut out' }
            foreach ($one in $live) { foreach ($name in [SyncWorld]::ItemNames) { if ($this.Discard($one, $name)) { $isBusy = $true } } }
            foreach ($i in @($this.Stuck | ForEach-Object { [int]$_.Split('|')[0] } | Sort-Object -Unique)) { if ($this.NewIdFor($this.Devices[$i])) { $isBusy = $true } }
            $live = $this.Live()
            foreach ($one in $live) { if ($this.IsRemovalOpen($one) -or $this.Lacks($one)) { $isBusy = $true; $this.Tally('asked for the owner key'); $null = $this.MakeList($one) } }
            foreach ($one in $live) {
                # The newest list is not right for this one.
                $list = $this.Server.List
                if ($this.AskCompare($list, $one.List) -le 0 -or -not $this.Entry($one, $list) -or $this.IsRight($one, $list)) { continue }
                $isBusy = $true
                $makers = @(foreach ($other in $live) { if ($other.List.Hash -ceq $list.Hash) { $other } })
                if ($makers.Count) { $null = $this.MakeList($makers[0]) }
                elseif ($null -eq $this.FileOf($one, $list)) { $one.Revoked = $true; $this.Excused = $true }       # a file that does not open, and who made it is gone
                else { return 'a list that is right for no device shuts all out' }
            }
            foreach ($id in @($this.Ghosts.Keys | Sort-Object)) { if ($live.Count -and $this.Server.List.Members.Contains($id)) { $isBusy = $true; $null = $this.RemoveGhost($this.OneOf($live), $id, '') } }
            foreach ($stop in @($this.Server.Stops)) {
                # Stopped by mistake: removed and invited again.
                $who, $by = $stop.Split('|')
                foreach ($one in $live) {
                    if ($one.Id -cne $who -or $live.Count -lt 2 -or $this.Ghosts.ContainsKey($by)) { continue }
                    $isBusy = $true
                    $null = $this.Remove(@(foreach ($other in $live) { if ($other -ne $one) { $other } })[0], @($who))
                    $one.Revoked = $true
                }
            }
            if ($isBusy) { continue }
            $waiting = $this.Waiting()
            $open = @(foreach ($one in $this.Devices) { foreach ($name in $one.Conflicts.Keys | Sort-Object) { "$name|$($one.I)" } })
            if (-not $waiting.Count -and -not $open.Count) {
                $calm++
                if ($calm -lt 2) { continue }
                foreach ($name in [SyncWorld]::ItemNames) {
                    # What every device set aside is no difference.
                    $current = $this.Server.Items[$name]
                    if ($null -ne $current -and -not (@(foreach ($one in $this.Devices) { $this.IsAside($one, $name) }) -contains $false)) { $this.Tally('aside at the end'); $this.Server.Items.Remove($name) }
                }
                return $this.Ends()
            }
            $calm = 0
            if ($waiting.Count -and (-not $open.Count -or $this.Chance() -lt .5)) {
                $one, $name = $waiting[$this.Random.Next($waiting.Count)]
                if (-not $this.Answer($one, $name, $null) -and $this.Waits($one, $name) -and -not $this.View($one, $name, $this.Server.Items[$name]).Opens) { $null = $this.SetAside($one, $name) }
            }
            else { $name, $slot = $this.OneOf($open).Split('|'); $null = $this.Pick($this.OneOf($this.Devices), $name, $slot, $null) }
        }
        return 'never settles'
    }

    [string] Ends() {
        # What has to hold once the server is honest and nobody has anything left to do.
        $list = $this.Server.List
        foreach ($one in $this.Devices) { if ($one.List.Hash -cne $list.Hash) { return 'two lists at the end' } }
        foreach ($id in $this.Ghosts.Keys) {
            if ($list.Members.Contains($id)) { return 'a stolen device is still a member' }
            if ($this.GhostKeys($id).Contains($list.Key)) { return 'a stolen device has the newest key' }
        }
        foreach ($one in $this.Devices) { if (-not $list.Members.Contains($one.Id) -or $this.HasStop($this.Server, $one.Id)) { return 'a device is shut out' } }
        foreach ($name in [SyncWorld]::ItemNames) {
            foreach ($envelope in $this.Server.History[$name].Entries) {
                if ($envelope.Forged -or $envelope.Signer -or $null -ne $envelope.Dual -or $envelope.Moved) { continue }
                $have = @(foreach ($one in $this.Devices) { if ($one.Keys.KeySet.Contains($envelope.Key)) { $one } }).Count
                if ($have -gt 0 -and $have -lt 3) { return 'a key that was not passed on' }
                if (-not $have -and -not $this.GoneKeys.Contains($envelope.Key)) { return 'nobody has the key of a value' }
                if ($envelope.Kind -cne 'item') { continue }
                # Every revision comes from a change record or from a person's pick on an item that waited.
                $made = $envelope.RecordId ? $this.Changes[$envelope.RecordId] : $this.Changes["pick $($envelope.EnvelopeHash)"]
                if ($made -cne $envelope.Base) { return 'a revision that nobody made' }
            }
        }
        return ''
    }

    [string] Verdict() {
        $end = $this.Settle()
        if ($this.Fault()) { return $this.Fault() }
        if ($end) { return $end }
        foreach ($one in $this.Devices) {
            foreach ($name in [SyncWorld]::ItemNames) {
                $current = $this.Server.Items[$name]
                $wanted = $null -eq $current -or $current.Base -ceq $this.Removed ? '' : $current.Base
                if ($this.Held($one, $name) -cne $wanted) { return 'devices and server differ' }
            }
            if ($one.Records.Count) { return 'record left' }
        }
        return ''
    }

    [SyncWorld] Copy([int] $Seed) {
        # A world of its own from here on. What is never changed in place is shared.
        $copy = $this.MemberwiseClone()
        $copy.Random = [Random]::new($Seed)
        $copy.Server = $this.Server.Copy()
        $copy.Devices = @(foreach ($one in $this.Devices) { $one.Copy() })
        foreach ($name in 'Contents', 'ByText', 'Files', 'Epochs', 'Checked', 'Ghosts', 'Fails', 'Under', 'Knew', 'WasTold', 'Heard', 'Changes', 'Followers') { $copy.$name = $this.$name.Clone() }
        foreach ($id in @($copy.Ghosts.Keys)) { $copy.Ghosts[$id] = [Collections.Generic.HashSet[string]]::new($copy.Ghosts[$id]) }
        foreach ($name in 'Todo', 'Block', 'Stuck', 'Halves', 'Dropped', 'Allowed', 'Mixed', 'GoneKeys') { $copy.$name = [Collections.Generic.HashSet[string]]::new([string[]]@($this.$name)) }
        $copy.Lists = [Collections.Generic.List[object]]::new($this.Lists)
        $copy.FailOrder = [Collections.Generic.List[string]]::new($this.FailOrder)
        $copy.Counters = @{}
        return $copy
    }
}
