# "What a device sends" and "Conflicts" in docs/SYNC-API.md, for one item. Hashes are compared ordinally, because
# PowerShell's own operators compare by culture. A call of a function or a method takes PowerShell some 0.1 ms, so long
# lists are walked in place, and what is looked up for each entry stands in hashtables with an ordinal comparer.

function ConvertTo-StrongboxSyncContent($Content, [string] $Part) {
    # Returns a content with the four fields that count here, and throws when it is none.
    if ($Content.Base -isnot [string] -or $Content.Base.Length -eq 0) {
        throw (New-StrongboxError -Id StrongboxSyncContentUnfit -Message "$Part is a content without a base.")
    }
    if ($Content.ValueBase -isnot [string] -or $Content.ValueBase.Length -eq 0 -or
        $Content.IsRemoval -isnot [bool] -or $Content.HasForm -isnot [bool]) {
        throw (New-StrongboxError -Id StrongboxSyncContentUnfit -Message "$Part is a content without a valueBase, IsRemoval or HasForm.")
    }
    [pscustomobject]@{ Base = $Content.Base; ValueBase = $Content.ValueBase; IsRemoval = $Content.IsRemoval; HasForm = $Content.HasForm }
}

function Assert-StrongboxSyncPart($From, [string] $Part, [string[]] $Name) {
    # Throws when a field is not there, because PowerShell reads such a field as null, and null says that there is nothing.
    if ($null -eq $From) { throw (New-StrongboxError -Id StrongboxSyncInputUnfit -Message "$Part is null.") }
    foreach ($one in $Name) {
        $isThere = $From -is [Collections.IDictionary] ? $From.Contains($one) : $null -ne $From.PSObject.Properties[$one]
        if (-not $isThere) { throw (New-StrongboxError -Id StrongboxSyncInputUnfit -Message "$Part.$one is missing.") }
    }
}

function Get-StrongboxSyncStep {
    <#
    .SYNOPSIS
        Returns the next step for one item. Reads and writes nothing, and the same input gives the same step.
    .DESCRIPTION
        A content is given as Base, ValueBase, IsRemoval and HasForm. Each field named here has to be there, else the
        answer is wait and names the first that is missing. It is null only where that is said. Fields of Item:

        ItemId    names the item in an error.
        State     the item in sync-state.json, or null: revision, envelopeHash, maker, updatedAt, deleted, base, valueBase,
                  vouchedThere and seen. All but revision, deleted and seen can be null.
        Records   the open records, oldest first: recordId, action, basedOn, basedOnHash, after, IsPick, content,
                  before (null for no value), and for a pick settles (bases) and alsoKeep (contents). basedOnHash and
                  after can be null. @() for none.
        Conflict  the conflict file, or null: comparedWith, inForce, server, kept (newest first: id, madeAt, origin, content).
                  comparedWith is null for a conflict without a mark, and server where the server had nothing.
        Held      the content in the vault with its notes, or null for no value.
        HasEntry  true where the manifest has an entry of the item, with or without a value in the vault.
        Server    the current envelope, or null where the server has nothing. It has to be the highest item revision of the
                  History that was read: beside a newer history it looks like a server that was put back.
        History   the envelopes of the history in the order of their entries, @() for none, or null when it was not read.
        Tries     how many answers 409 the item got in this run.
        Answered  null, or EnvelopeHash and RecordIds of a pick made on an item that waited.
        Vouched   the hashes that this device keeps as vouched for. Where it is null, vouchedThere comes out as null
                  whenever the last seen changes, and the caller fills it.
        Steps     how many steps were carried out since a record of the item was last done. From 100 on this throws.

        An envelope has Revision, EnvelopeHash, Kind (item, kept, conflict), RecordId (null for none), Settles, Opens,
        Counts, Maker, UpdatedAt, Content and, for a conflict, Choices in place of Content. One that does not open needs
        Revision, EnvelopeHash and Opens only, and in the history its EnvelopeHash is null where none can be computed.

        The answer has Step and Reason, and besides:

        keep-in-history  Contents, to be sent as kept envelopes before anything else.
        send             RecordId, ExpectedRevision and AlsoKeep (contents).
        plan             Vault, Manifest, State and Conflict, each with IsChanged, Before and After, and Records, which
                         names every open record with RecordId, IsChanged, Before and After. After is null for a record that
                         is done, and for no value, no entry and no conflict. A new kept value has its base as id and no
                         madeAt. State and Conflict have the fields of Item, so format, itemId, internalName and foundAt of
                         their files are not among them. Manifest has HadEntry too. Where it is true, the plan that is
                         written has the entry that the caller read as the one before, also when Before is null: that is an
                         entry without a value. Where it is false, there was none, whatever Before says. Vault and Manifest
                         stay as they were where IsChanged is false.
        wait, done       nothing more.

        A content without a base throws StrongboxSyncContentUnfit. Any other input that cannot be gives wait.
    #>
    param([Parameter(Mandatory)] [object] $Item)

    try { Resolve-StrongboxSyncStep $Item }
    catch {
        if (-not $_.FullyQualifiedErrorId.StartsWith('StrongboxSyncInputUnfit', [StringComparison]::Ordinal)) { throw }
        [pscustomobject]@{ Step = 'wait'; Reason = $_.Exception.Message }
    }
}

function Resolve-StrongboxSyncStep([object] $Item) {
    function New-Index { [hashtable]::new([StringComparer]::Ordinal) }
    function Stop-Unfit([string] $Message) { throw (New-StrongboxError -Id StrongboxSyncInputUnfit -Message $Message) }
    function Test-Same($One, $Other) { [string]::Equals($One, $Other, [StringComparison]::Ordinal) }
    function New-Wait([string] $Reason) { [pscustomobject]@{ Step = 'wait'; Reason = $Reason } }

    # ---- what was given

    Assert-StrongboxSyncPart $Item Item ItemId, State, Records, Conflict, Held, HasEntry, Server, History, Tries, Answered, Vouched, Steps
    $itemId = Get-StrongboxSyncField $Item Item ItemId text
    if ($null -eq $itemId) { Stop-Unfit 'Item.ItemId is null.' }
    $steps = Get-StrongboxSyncField $Item Item Steps number
    $tries = Get-StrongboxSyncField $Item Item Tries number
    if ($steps -ge 100) {
        throw (New-StrongboxError -Id StrongboxSyncEndless -Message "Item $itemId is not done after $steps steps." -Name $itemId)
    }
    foreach ($hash in $Item.Vouched) { if ($hash -isnot [string]) { Stop-Unfit 'Item.Vouched has an entry that is no text.' } }
    if ($null -ne $Item.Answered) {
        Assert-StrongboxSyncPart $Item.Answered Answered EnvelopeHash, RecordIds
        if ($null -eq $Item.Answered.RecordIds) { Stop-Unfit 'Answered.RecordIds is null and not a list.' }
        foreach ($id in $Item.Answered.RecordIds) { if ($id -isnot [string]) { Stop-Unfit 'Answered.RecordIds has an entry that is no text.' } }
    }

    $server = $Item.Server
    $serverRevision = 0L
    $serverContent = $null
    if ($null -ne $server) {
        if ($server.Opens -isnot [bool]) { Stop-Unfit 'Server.Opens is neither true nor false.' }
        if (-not $server.Opens) { return New-Wait 'The current envelope of the item does not open.' }
        if ($server.Counts -isnot [bool]) { Stop-Unfit 'Server.Counts is neither true nor false.' }
        if (-not $server.Counts) { return New-Wait 'The current envelope of the item is from a removed device and does not count.' }
        $serverRevision = Get-StrongboxSyncField $server Server Revision number
        if ($serverRevision -eq 0 -or $null -eq (Get-StrongboxSyncField $server Server EnvelopeHash text)) {
            Stop-Unfit 'Server has no revision or no EnvelopeHash.'
        }
        Assert-StrongboxSyncPart $server Server Settles, Maker, UpdatedAt, Content
        foreach ($base in $server.Settles) { if ($base -isnot [string]) { Stop-Unfit 'Server.Settles has an entry that is no text.' } }
        $serverContent = ConvertTo-StrongboxSyncContent $server.Content Server
    }

    $state = $Item.State
    $last = [pscustomobject]@{
        revision = 0L; envelopeHash = $null; maker = $null; updatedAt = $null; vouchedThere = @(); deleted = $false
        base = $null; valueBase = $null; seen = @()
    }
    $seenHashes = New-Index
    $seenBases = New-Index
    if ($null -ne $state) {
        Assert-StrongboxSyncPart $state State revision, envelopeHash, maker, updatedAt, vouchedThere, deleted, base, valueBase, seen
        if ($null -eq $state.seen) { Stop-Unfit 'State.seen is null and not a list.' }
        $last.revision = Get-StrongboxSyncField $state State revision number
        $last.envelopeHash = Get-StrongboxSyncField $state State envelopeHash text
        $last.deleted = Get-StrongboxSyncField $state State deleted flag
        $last.maker = $state.maker
        $last.updatedAt = $state.updatedAt
        $last.vouchedThere = $state.vouchedThere
        $last.base = $state.base
        $last.valueBase = $state.valueBase
        if (($last.revision -eq 0) -ne ($null -eq $last.envelopeHash)) { Stop-Unfit 'State.revision and State.envelopeHash do not go together.' }
        if ($last.revision -gt 0) {
            $null = ConvertTo-StrongboxSyncContent @{ Base = $last.base; ValueBase = $last.valueBase; IsRemoval = $last.deleted; HasForm = $true } State
        }
        $last.seen = @(foreach ($one in $state.seen) {
                if ($one.envelopeHash -isnot [string] -or ($one.revision -isnot [long] -and $one.revision -isnot [int])) {
                    Stop-Unfit 'State.seen has an entry without a revision or an envelopeHash.'
                }
                if ($one.base -isnot [string] -or $one.valueBase -isnot [string]) {
                    throw (New-StrongboxError -Id StrongboxSyncContentUnfit -Message 'State.seen has a content without a base or valueBase.')
                }
                $seenHashes[$one.envelopeHash] = $true
                $seenBases[$one.base] = $true
                $one
            })
    }

    $held = $null
    if ($null -ne $Item.Held) {
        $held = ConvertTo-StrongboxSyncContent $Item.Held Held
        if ($held.IsRemoval) { $held = $null }
    }
    $hadEntry = Get-StrongboxSyncField $Item Item HasEntry flag

    $followers = New-Index
    $openRecords = New-Index
    if ($null -eq $Item.Records) { Stop-Unfit 'Item.Records is null and not a list.' }
    $records = @(foreach ($one in $Item.Records) {
            if ($null -eq $one) { Stop-Unfit 'Item.Records has an entry that is null.' }
            $id = Get-StrongboxSyncField $one Record recordId text
            if ($null -eq $id) { Stop-Unfit 'A record has no recordId.' }
            if ($openRecords.ContainsKey($id)) { Stop-Unfit "Two records have the ID $id." }
            Assert-StrongboxSyncPart $one Record content, before
            $record = [pscustomobject]@{
                Id = $id; Action = Get-StrongboxSyncField $one Record action text; IsPick = Get-StrongboxSyncField $one Record IsPick flag
                BasedOn = Get-StrongboxSyncField $one Record basedOn number; BasedOnHash = Get-StrongboxSyncField $one Record basedOnHash text
                After = Get-StrongboxSyncField $one Record after text; IsDone = $false
                Content = ConvertTo-StrongboxSyncContent $one.content "Record $id, content,"
                Before = $null -eq $one.before ? $null : (ConvertTo-StrongboxSyncContent $one.before "Record $id, before,")
                Also = @(foreach ($content in $one.alsoKeep) { ConvertTo-StrongboxSyncContent $content "Record $id, alsoKeep," })
                Was = $null
            }
            $record.Was = [pscustomobject]@{ basedOn = $record.BasedOn; basedOnHash = $record.BasedOnHash; after = $record.After }
            if ($record.IsPick) {
                Assert-StrongboxSyncPart $one Record settles, alsoKeep
                if ($null -eq $one.settles -or $null -eq $one.alsoKeep) { Stop-Unfit "Record $id is a pick whose settles or alsoKeep is null and not a list." }
            }
            $openRecords[$id] = $record.Content.Base
            if ($null -ne $record.After) { $followers[$record.After] = @($followers[$record.After]) + $record }
            $record
        })

    # What changes while the step is worked out.
    $now = @{ Conflict = $null; Held = $held; Entry = $null -ne $held -or $hadEntry; Writes = $false }
    if ($null -ne $Item.Conflict) {
        $given = $Item.Conflict
        Assert-StrongboxSyncPart $given Conflict comparedWith, inForce, server, kept
        if ($null -eq $given.kept) { Stop-Unfit 'Conflict.kept is null and not a list.' }
        $inForce = 'server'
        $kept = @(foreach ($one in $given.kept) {
                if ($one.id -isnot [string]) { Stop-Unfit 'Conflict.kept has an entry without an id.' }
                Assert-StrongboxSyncPart $one Conflict.kept madeAt, origin, content
                if ([string]::Equals($one.id, $given.inForce, [StringComparison]::Ordinal)) { $inForce = $one.id }
                [pscustomobject]@{ id = $one.id; madeAt = $one.madeAt; origin = $one.origin; content = ConvertTo-StrongboxSyncContent $one.content 'Conflict.kept' }
            })
        $now.Conflict = [pscustomobject]@{
            comparedWith = $null -eq $given.comparedWith ? $null : (Get-StrongboxSyncField $given Conflict comparedWith number)
            inForce      = $inForce
            server       = $null -eq $given.server ? $null : (ConvertTo-StrongboxSyncContent $given.server 'Conflict.server')
            kept         = $kept
        }
    }
    function Copy-Conflict {
        if ($null -eq $now.Conflict) { return }
        [pscustomobject]@{
            comparedWith = $now.Conflict.comparedWith; inForce = $now.Conflict.inForce; server = $now.Conflict.server; kept = $now.Conflict.kept
        }
    }
    function Get-ConflictText($Conflict) {
        if ($null -eq $Conflict) { return '' }
        "$($Conflict.comparedWith)|$($Conflict.inForce)|$($Conflict.server.Base)|" + (@(foreach ($one in $Conflict.kept) { $one.id }) -join '|')
    }
    $conflictBefore = Copy-Conflict
    # As it was, also where it names a kept value that is not there: the plan compares it with the file.
    if ($null -ne $conflictBefore) { $conflictBefore.inForce = $Item.Conflict.inForce }
    $lastBefore = [pscustomobject]@{
        revision = $last.revision; envelopeHash = $last.envelopeHash; maker = $last.maker; updatedAt = $last.updatedAt
        vouchedThere = $last.vouchedThere; deleted = $last.deleted; base = $last.base; valueBase = $last.valueBase; seen = $last.seen
    }

    # ---- the history, read once

    $itemRevisions = New-Index     # by envelopeHash, whether or not it opens
    $inHistory = New-Index         # base of what opens, whether or not it counts
    $knownBases = New-Index        # the same, with the revisions seen that stand there
    $knownValues = New-Index
    $settledUpTo = New-Index       # by base, the highest revision that settles it
    $acceptedBy = New-Index        # by recordId, the first revision that accepts it
    $kinds = New-Index
    $kinds['item'], $kinds['kept'], $kinds['conflict'] = 1, 2, 3
    $history = $Item.History
    foreach ($envelope in $history) {
        if ($envelope.Revision -isnot [long] -and $envelope.Revision -isnot [int]) { Stop-Unfit 'History has an envelope without a revision.' }
        if ($envelope.Opens -isnot [bool]) { Stop-Unfit 'History has an envelope whose Opens is neither true nor false.' }
        $revision = [long]$envelope.Revision
        $hash = $envelope.EnvelopeHash
        if ($revision -gt 0) {
            # One whose fields no envelope can have has no hash. It does not open and is passed over.
            $there = $revision
            if ($hash -is [string]) { $there = $itemRevisions[$hash] }
            elseif ($envelope.Opens) { Stop-Unfit 'History has an envelope that opens and has no EnvelopeHash.' }
            if ($null -eq $there) { $itemRevisions[$hash] = $revision }
            elseif ($there -ne $revision) { Stop-Unfit 'History has one envelope with two revisions.' }
        }
        if (-not $envelope.Opens) { continue }
        $kind = $envelope.Kind -is [string] ? $kinds[$envelope.Kind] : $null
        if ($null -eq $kind) { Stop-Unfit 'History has an envelope of an unknown kind.' }
        # A call for each envelope would take too long, so only a null is looked at more closely.
        if ($kind -eq 3) { if ($null -eq $envelope.Choices) { Stop-Unfit 'History has a conflict envelope without Choices.' } }
        elseif ($null -eq $envelope.Content) { Assert-StrongboxSyncPart $envelope History Content }
        if ($kind -eq 1 -and ($null -eq $envelope.RecordId -or $null -eq $envelope.Settles)) { Assert-StrongboxSyncPart $envelope History RecordId, Settles }
        $contents = $kind -eq 3 ? $envelope.Choices : (, $envelope.Content)
        foreach ($content in $contents) {
            if ($content.Base -isnot [string] -or $content.Base.Length -eq 0 -or $content.ValueBase -isnot [string]) {
                throw (New-StrongboxError -Id StrongboxSyncContentUnfit -Message 'History has a content without a base or valueBase.')
            }
            $inHistory[$content.Base] = $true
            $knownBases[$content.Base] = $true
            $knownValues[$content.ValueBase] = $true
        }
        if ($kind -ne 1) { continue }
        if ($envelope.Counts -isnot [bool]) { Stop-Unfit 'History has an envelope whose Counts is neither true nor false.' }
        if (-not $envelope.Counts) { continue }
        foreach ($base in $envelope.Settles) {
            if ($base -isnot [string]) { Stop-Unfit 'History has an envelope whose Settles has an entry that is no text.' }
            $highest = $settledUpTo[$base]
            if ($null -eq $highest -or $revision -gt $highest) { $settledUpTo[$base] = $revision }
        }
        if ($envelope.RecordId -is [string] -and $null -eq $acceptedBy[$envelope.RecordId]) {
            $wanted = $openRecords[$envelope.RecordId]
            if ($null -ne $wanted -and (Test-Same $wanted $envelope.Content.Base)) { $acceptedBy[$envelope.RecordId] = $envelope }
        }
    }
    if ($null -eq $history) {
        $asServer = $null -eq $serverContent -or $serverContent.IsRemoval ? $null -eq $held : (Test-Same $held.Base $serverContent.Base)
        if ($records.Count -or $null -ne $now.Conflict -or -not (Test-Same $server.EnvelopeHash $last.envelopeHash) -or -not $asServer) {
            Stop-Unfit 'History was not read, and the item needs it.'
        }
        if ($null -ne $server) { $itemRevisions[$server.EnvelopeHash] = $serverRevision }
    }
    foreach ($one in $last.seen) {
        if ($null -ne $itemRevisions[$one.envelopeHash]) {
            $knownBases[$one.base] = $true
            $knownValues[$one.valueBase] = $true
        }
    }

    # ---- the rules

    $why = [Collections.Generic.List[string]]::new()
    # How often a content, and a value, stands in the open records and in the open conflict.
    $standing = New-Index
    $standingValues = New-Index
    function Add-Standing($Contents, [int] $Times) {
        foreach ($content in $Contents) {
            if ($null -eq $content) { continue }
            $standing[$content.Base] += $Times
            $standingValues[$content.ValueBase] += $Times
        }
    }
    function Add-StandingRecord($Record, [int] $Times) { Add-Standing (@($Record.Content, $Record.Before) + $Record.Also) $Times }
    foreach ($record in $records) { Add-StandingRecord $record 1 }
    $keptAt = New-Index            # by base, the kept value
    if ($null -ne $now.Conflict) {
        Add-Standing (@($now.Conflict.server) + $now.Conflict.kept.content) 1
        foreach ($one in $now.Conflict.kept) { $keptAt[$one.content.Base] = $one }
    }
    $forHistory = [Collections.Generic.List[object]]::new()

    function Get-Known($Content) {
        # 2 for a known content, 1 for a known value with other notes, 0 for an unknown value.
        if ($null -eq $Content -or $Content.IsRemoval -or $knownBases[$Content.Base] -or $standing[$Content.Base] -gt 0) { return 2 }
        if ($knownValues[$Content.ValueBase] -or $standingValues[$Content.ValueBase] -gt 0) { return 1 }
        0
    }
    function Test-Rewound {
        $last.revision -gt 0 -and ($serverRevision -lt $last.revision -or $null -eq $itemRevisions[$last.envelopeHash])
    }
    function Get-CommonRevision {
        $highest = 0L
        foreach ($one in $last.seen) {
            if ($one.revision -gt $highest -and $null -ne $itemRevisions[$one.envelopeHash]) { $highest = [long]$one.revision }
        }
        $highest
    }
    function Get-Origin($Content) { $seenBases[$Content.Base] ? 'server' : 'outside' }
    function Add-Kept($Content, [string] $Origin, [bool] $InForce) {
        if ($null -eq $now.Conflict) {
            $now.Conflict = [pscustomobject]@{
                comparedWith = (Test-Rewound) ? (Get-CommonRevision) : $serverRevision
                inForce = 'server'; server = $serverContent; kept = @()
            }
            Add-Standing $serverContent 1
        }
        $one = $keptAt[$Content.Base]
        if ($null -eq $one) {
            # The base stands for one content, so it can name it, and the same input gives the same name.
            $one = [pscustomobject]@{ id = $Content.Base; madeAt = $null; origin = $Origin; content = $Content }
            $now.Conflict.kept = @($one) + $now.Conflict.kept
            $keptAt[$Content.Base] = $one
            Add-Standing $Content 1
        }
        if ($InForce) { $now.Conflict.inForce = $one.id }
    }
    function Add-ForHistory($Content) {
        # What follows is worked out as if it stood there already: it is sent before anything of the plan is done.
        $forHistory.Add($Content)
        $inHistory[$Content.Base] = $true
        $knownBases[$Content.Base] = $true
        $knownValues[$Content.ValueBase] = $true
    }
    function Save-Found($Content, [string] $Origin) {
        # A content that is about to go: kept in the conflict when its value is unknown, in the history when only its notes are.
        switch (Get-Known $Content) {
            0 { Add-Kept $Content $Origin $false }
            1 { Add-ForHistory $Content }
        }
    }
    function Add-Seen($Envelope, $Content) {
        if ($seenHashes[$Envelope.EnvelopeHash]) { return }
        $seenHashes[$Envelope.EnvelopeHash] = $true
        $last.seen = $last.seen + [pscustomobject]@{ revision = [long]$Envelope.Revision; envelopeHash = $Envelope.EnvelopeHash; base = $Content.Base; valueBase = $Content.ValueBase }
        $seenBases[$Content.Base] = $true
        if ($null -ne $itemRevisions[$Envelope.EnvelopeHash]) {
            $knownBases[$Content.Base] = $true
            $knownValues[$Content.ValueBase] = $true
        }
    }
    function Set-LastSeen($Envelope) {
        if (Test-Same $Envelope.EnvelopeHash $last.envelopeHash) { return }
        if ($null -ne $Envelope) { Assert-StrongboxSyncPart $Envelope 'An envelope' Maker, UpdatedAt }
        $content = $null -eq $Envelope ? $null : (ConvertTo-StrongboxSyncContent $Envelope.Content 'An envelope')
        $last.revision = $null -eq $Envelope ? 0L : [long]$Envelope.Revision
        $last.envelopeHash = $Envelope.EnvelopeHash
        $last.maker = $Envelope.Maker
        $last.updatedAt = $Envelope.UpdatedAt
        $last.deleted = $null -ne $content -and $content.IsRemoval
        $last.base = $content.Base
        $last.valueBase = $content.ValueBase
        $last.vouchedThere = $null
        if ($null -ne $Item.Vouched) {
            $last.vouchedThere = @(foreach ($hash in $Item.Vouched) { if ($null -ne $itemRevisions[$hash]) { $hash } })
        }
        if ($null -ne $Envelope) { Add-Seen $Envelope $content }
    }
    function Complete-Record($Record, $BasedOn) {
        # $BasedOn is what the record that follows is based on from now on, null when that does not change.
        $Record.IsDone = $true
        foreach ($next in $followers[$Record.Id]) {
            if ($null -eq $next) { continue }
            $next.After = $null
            if ($null -ne $BasedOn) { $next.BasedOn = $BasedOn.Revision; $next.BasedOnHash = $BasedOn.Hash }
        }
    }
    function Save-RecordValue($Record, [bool] $IsAskedAgain) {
        # The record goes, so each value in it has to be known without it.
        Add-StandingRecord $Record -1
        if (-not (Test-Same $Record.Content.Base $serverContent.Base)) { Save-Found $Record.Content record }
        if ($null -ne $Record.Before) { Save-Found $Record.Before (Get-Origin $Record.Before) }
        foreach ($content in $Record.Also) {
            if ($IsAskedAgain -and (Get-Known $content) -lt 2) { Add-Kept $content record $false }
            else { Save-Found $content record }
        }
    }
    function Update-RewoundMark {
        # A conflict without a mark gets one at the end of its first comparison, and closes nothing by picks before that.
        if ($null -ne $now.Conflict -and $null -ne $now.Conflict.comparedWith -and (Test-Rewound)) { $now.Conflict.comparedWith = Get-CommonRevision }
    }
    function Get-Action($Record) {
        # The table needs of the history only whether it holds these envelopes.
        $there = New-Index
        foreach ($hash in $last.envelopeHash, $server.EnvelopeHash, $Record.BasedOnHash) {
            if ($null -ne $hash -and $null -ne $itemRevisions[$hash]) { $there[$hash] = $itemRevisions[$hash] }
        }
        $asked = $null -eq $Record ? $null : [pscustomobject]@{
            Action = $Record.Action; BasedOn = $Record.BasedOn; BasedOnHash = $Record.BasedOnHash; IsPick = $Record.IsPick; Base = $Record.Content.Base
            # The record that this one names is not open any more, so its own base counts.
            After = $null
        }
        $answer = Resolve-StrongboxSyncAction -Record $asked -Server ([pscustomobject]@{
                Revision = $serverRevision; EnvelopeHash = $server.EnvelopeHash; Base = $serverContent.Base
                IsRemoval = $null -ne $serverContent -and $serverContent.IsRemoval
                History = @(foreach ($entry in $there.GetEnumerator()) { [pscustomobject]@{ Revision = $entry.Value; EnvelopeHash = $entry.Key } })
            }) -Known ([pscustomobject]@{
                Revision = $last.revision; EnvelopeHash = $last.envelopeHash; IsRemoval = $last.deleted; HeldBase = $now.Held.Base
            })
        if (-not (Test-Same $answer.Action none)) { $why.Add("$($answer.Reason): $($answer.Action)") }
        $answer.Action
    }
    function Set-Held($Content) {
        $now.Held = $Content.IsRemoval ? $null : $Content
        $now.Entry = $null -ne $now.Held
        $now.Writes = $true
    }
    function Test-WithoutForm {
        if ($null -ne $now.Held -and -not $now.Held.HasForm) { return $true }
        foreach ($record in $records) {
            if ($record.IsDone) { continue }
            if (-not $record.Content.HasForm -or ($null -ne $record.Before -and -not $record.Before.HasForm)) { return $true }
            foreach ($content in $record.Also) { if (-not $content.HasForm) { return $true } }
        }
        if ($null -ne $now.Conflict) { foreach ($one in $now.Conflict.kept) { if (-not $one.content.HasForm) { return $true } } }
        $false
    }
    $noForm = 'The device holds a content of the item that cannot be sent. Nothing of the item is sent until a person discards it.'

    function Complete-Step($End) {
        # What the history needs goes first, then what changes on the device, then the request or the end.
        if ($forHistory.Count) {
            # What goes into the history has left its place by now, so what was given counts too.
            if ($hadNoForm -or (Test-WithoutForm)) { return New-Wait $noForm }
            return [pscustomobject]@{ Step = 'keep-in-history'; Reason = 'Known values with other notes go into the history first.'; Contents = $forHistory.ToArray() }
        }
        $newest = $null
        foreach ($record in $records) { if (-not $record.IsDone) { $newest = $record.Content } }
        if ($null -ne $newest -and $End.Step -eq 'wait') {
            # The records stay, so what belongs on the device is the content of the newest one.
            $differs = $newest.IsRemoval ? ($null -ne $now.Held -or $now.Entry) : -not (Test-Same $newest.Base $now.Held.Base)
            if ($differs -and $newest.HasForm -and (Get-Known $now.Held) -eq 2) {
                $why.Add('the vault gets the content of the newest open record')
                Set-Held $newest
            }
        }
        $recordChanges = $false
        $parts = @(foreach ($record in $records) {
                $was = $record.Was
                $becomes = $record.IsDone ? $null : [pscustomobject]@{ basedOn = $record.BasedOn; basedOnHash = $record.BasedOnHash; after = $record.After }
                $changes = $record.IsDone -or $becomes.basedOn -ne $was.basedOn -or
                    -not (Test-Same $becomes.basedOnHash $was.basedOnHash) -or -not (Test-Same $becomes.after $was.after)
                if ($changes) { $recordChanges = $true }
                [pscustomobject]@{ RecordId = $record.Id; IsChanged = $changes; Before = $was; After = $becomes }
            })
        $conflictAfter = Copy-Conflict
        $conflictChanges = -not (Test-Same (Get-ConflictText $conflictBefore) (Get-ConflictText $conflictAfter))
        $lastChanges = $last.seen.Count -ne $lastBefore.seen.Count -or -not (Test-Same $last.envelopeHash $lastBefore.envelopeHash)
        if (-not ($recordChanges -or $conflictChanges -or $lastChanges -or $now.Writes)) { return $End }
        [pscustomobject]@{
            Step     = 'plan'
            Reason   = $why -join '; '
            Vault    = [pscustomobject]@{ IsChanged = $now.Writes; Before = $held; After = $now.Held }
            Manifest = [pscustomobject]@{ IsChanged = $now.Writes; HadEntry = $hadEntry; Before = $held; After = $now.Held }
            State    = [pscustomobject]@{ IsChanged = $lastChanges; Before = $null -eq $state ? $null : $lastBefore; After = $null -eq $state -and -not $lastChanges ? $null : $last }
            Conflict = [pscustomobject]@{ IsChanged = $conflictChanges; Before = $conflictBefore; After = $conflictAfter }
            Records  = $parts
        }
    }

    # ---- the step

    $hadNoForm = Test-WithoutForm
    if ($tries -ge 3) {
        return Complete-Step (New-Wait 'The server refused the item three times in this run. Its changes wait for the next run.')
    }

    if ($null -ne $Item.Answered -and $null -ne $server -and (Test-Same $Item.Answered.EnvelopeHash $server.EnvelopeHash)) {
        $settled = New-Index
        foreach ($base in $server.Settles) { $settled[$base] = $true }
        $shown = New-Index
        foreach ($id in $Item.Answered.RecordIds) { $shown[$id] = $true }
        foreach ($record in $records) {
            if (-not $shown[$record.Id] -or -not $settled[$record.Content.Base]) { continue }
            $why.Add("record $($record.Id) is settled by the pick")
            Save-RecordValue $record $false
            Complete-Record $record $null
        }
    }

    foreach ($record in $records) {
        $envelope = $acceptedBy[$record.Id]
        if ($record.IsDone -or $null -eq $envelope) { continue }
        $why.Add("record $($record.Id) was accepted as revision $($envelope.Revision)")
        if ($envelope.Revision -gt $last.revision) { Set-LastSeen $envelope } else { Add-Seen $envelope $envelope.Content }
        Save-RecordValue $record $false
        Complete-Record $record @{ Revision = [long]$envelope.Revision; Hash = $envelope.EnvelopeHash }
    }

    foreach ($record in $records) {
        if ($record.IsDone) { continue }
        Update-RewoundMark
        if ($null -ne $now.Conflict -and -not $record.IsPick) {
            $why.Add("record $($record.Id) joins the open conflict")
            Add-Kept $record.Content record $true
            Save-RecordValue $record $false
            Complete-Record $record $null
            if (Test-Rewound) { Set-LastSeen $server }
            continue
        }
        $action = Get-Action $record
        if (Test-Same $action send) {
            if (Test-WithoutForm) { return Complete-Step (New-Wait $noForm) }
            if ($serverRevision -eq [long]::MaxValue) {
                return Complete-Step (New-Wait 'The server holds the highest revision there is, so nothing can follow it.')
            }
            Add-StandingRecord $record -1
            $candidates = @(if ((Get-Known $record.Before) -lt 2) { $record.Before }) + $record.Also
            Add-StandingRecord $record 1
            $along = New-Index
            $along[$record.Content.Base] = $true
            $alsoKeep = @(foreach ($content in $candidates) {
                    if ($content.IsRemoval -or $inHistory[$content.Base] -or $along[$content.Base]) { continue }
                    $along[$content.Base] = $true
                    $content
                })
            return Complete-Step ([pscustomobject]@{
                    Step = 'send'; Reason = $why[$why.Count - 1]; RecordId = $record.Id; ExpectedRevision = $serverRevision; AlsoKeep = $alsoKeep
                })
        }
        $basedOn = $null
        if (Test-Same $action equal) {
            Save-RecordValue $record $false
            # A before that opened the conflict has the record join it, so a removal stays in force where the server has nothing.
            if ($null -ne $now.Conflict) { Add-Kept $record.Content record $true }
            Set-LastSeen $server
            $basedOn = @{ Revision = $last.revision; Hash = $last.envelopeHash }
        }
        else {
            # `conflict` puts the content in force, `ask-again` does not.
            Add-Kept $record.Content record (Test-Same $action conflict)
            Save-RecordValue $record (Test-Same $action ask-again)
            # The record is this device's side, so the table is not asked again as if there had been none.
            if ((Test-Same $action conflict) -and (Test-Rewound)) { Set-LastSeen $server }
        }
        Complete-Record $record $basedOn
    }

    Update-RewoundMark
    $action = Get-Action $null
    $conflict = $now.Conflict
    if ($null -ne $conflict -and $null -ne $conflict.server -and -not $conflict.server.IsRemoval -and
        -not (Test-Same $conflict.server.Base $serverContent.Base) -and -not $inHistory[$conflict.server.Base]) {
        $why.Add("the server's side of the conflict is kept, because the history lacks it")
        Add-Kept $conflict.server server $false
    }
    if (Test-Same $action conflict) {
        # A device without a value conflicts only when it last saw a removal.
        $mine = $now.Held ?? (ConvertTo-StrongboxSyncContent @{ Base = $last.base; ValueBase = $last.valueBase; IsRemoval = $true; HasForm = $true } State)
        if ($null -eq $keptAt[$mine.Base]) { Add-Kept $mine (Get-Origin $mine) $true }
    }
    if (-not (Test-Same $action none)) { Set-LastSeen $server }

    $conflict = $now.Conflict
    if ($null -ne $conflict) {
        $mark = $conflict.comparedWith
        $closed = [Collections.Generic.List[object]]::new()
        $open = @(foreach ($one in $conflict.kept) {
                $base = $one.content.Base
                $highest = $settledUpTo[$base]
                $isSettled = $null -ne $mark -and $null -ne $highest -and $highest -gt $mark -and ($one.content.IsRemoval -or $inHistory[$base])
                if (-not $isSettled -and ($null -eq $serverContent -or -not [string]::Equals($base, $serverContent.Base, [StringComparison]::Ordinal))) { $one; continue }
                $why.Add($isSettled ? 'a pick settled a kept value' : 'a kept value equals that of the server')
                if (Test-Same $one.id $conflict.inForce) { $conflict.inForce = 'server' }
                $closed.Add($one.content)
            })
        Add-Standing $closed -1
        Add-Standing $conflict.server -1
        if ($open.Count) {
            $conflict.kept = $open
            $conflict.server = $serverContent
            $conflict.comparedWith = $serverRevision
            Add-Standing $serverContent 1
        }
        else { $now.Conflict = $null }
    }

    # What the device holds in the end.
    $target = $serverContent
    if ($null -ne $now.Conflict) {
        foreach ($one in $now.Conflict.kept) { if ([string]::Equals($one.id, $now.Conflict.inForce, [StringComparison]::Ordinal)) { $target = $one.content } }
    }
    if ($null -eq $now.Held) {
        if ($null -ne $target -and (-not $target.IsRemoval -or $now.Entry)) {
            $why.Add($target.IsRemoval ? 'the entry of a removed item goes' : 'the vault gets what belongs there')
            Set-Held $target
        }
    }
    elseif (-not (Test-Same $target.Base $now.Held.Base)) {
        $known = Get-Known $now.Held
        if ($known -eq 0) {
            $why.Add('a value that was written past Strongbox is kept')
            Add-Kept $now.Held (Get-Origin $now.Held) ($null -eq $server)
            if ($null -eq $server) { $target = $null }
        }
        elseif ($known -eq 1 -and $null -ne $target) { Add-ForHistory $now.Held }
        if ($null -ne $target) {
            $why.Add('the vault gets what belongs there')
            Set-Held $target
        }
    }
    $end = (Test-WithoutForm) ? (New-Wait $noForm) : [pscustomobject]@{ Step = 'done'; Reason = '' }
    Complete-Step $end
}

function Get-StrongboxNoteText($Notes, [string[]] $Name) {
    # Returns the named notes in the normal form of docs/SYNC-API.md, so that equal notes give equal texts.
    $text = [Text.StringBuilder]::new()
    foreach ($note in $Name) {
        foreach ($value in $Notes.$note) {
            $one = $value -is [string] ? $value : [Convert]::ToString($value, [cultureinfo]::InvariantCulture)
            $number = 0L
            if ($note -eq 'rotationDays' -and [long]::TryParse($one, [Globalization.NumberStyles]::None, [cultureinfo]::InvariantCulture, [ref] $number)) {
                $one = $number.ToString([cultureinfo]::InvariantCulture)
            }
            if ([string]::IsNullOrEmpty($one) -or ($note -eq 'status' -and [string]::Equals($one, 'keep'))) { continue }
            $null = $text.Append($note).Append(':').Append($one.Length).Append(':').Append($one).Append("`n")
        }
    }
    $text.ToString()
}

function Test-StrongboxUnfinishedWrite {
    <#
    .SYNOPSIS
        Tells whether the device holds what a stop between the steps of this record's write leaves.
    .DESCRIPTION
        Held, and content and before of Record, have Value (null for no value) and Notes, joined from the vault and the
        manifest. A write that is finished gives false. rotationDays stands in both places and is read from the manifest
        first, so beside the entry from before it can be the old one, the new one or none.
    #>
    param([Parameter(Mandatory)] [AllowNull()] [object] $Held, [Parameter(Mandatory)] [object] $Record)

    $content = $Record.content
    $before = $Record.before
    function Test-Same($One, $Other) { [string]::Equals($One, $Other, [StringComparison]::Ordinal) }
    function Get-Entry($From) { Get-StrongboxNoteText $From.Notes purpose, usedBy, status, oldName }
    function Get-Owner($From) { Get-StrongboxNoteText $From.Notes owner }
    function Get-Days($From) { Get-StrongboxNoteText $From.Notes rotationDays }
    function Get-All($From) { "$(Get-Owner $From)$(Get-Days $From)$(Get-Entry $From)" }

    $all = Get-All $Held
    if ((Test-Same $Held.Value $content.Value) -and (Test-Same $all ($null -eq $content.Value ? '' : (Get-All $content)))) { return $false }
    if ($null -ne $before.Value -and (Test-Same $Held.Value $before.Value) -and (Test-Same $all (Get-All $before))) { return $true }

    $entry = Get-Entry $Held
    $hadNone = $null -eq $before.Value
    $entryFits = (Test-Same $entry (Get-Entry $before)) -or ($hadNone -and ($entry.Length -eq 0 -or
            ($null -ne $content.Value -and (Test-Same $entry (Get-Entry $content)))))
    if (-not $entryFits) { return $false }

    $days = Get-Days $Held
    $daysFit = $days.Length -eq 0 -or (Test-Same $days (Get-Days $before))
    $daysAreNew = $null -ne $content.Value -and (Test-Same $days (Get-Days $content))
    if ($null -eq $Held.Value) {
        # Nothing was written yet where nothing was, or the value is gone and its entry is not.
        return ($hadNone -and ($daysFit -or $daysAreNew)) -or ($null -eq $content.Value -and $daysFit)
    }
    if (-not (Test-Same $Held.Value $content.Value)) { return $false }
    $owner = Get-Owner $Held
    ($owner.Length -eq 0 -and ($daysFit -or ($hadNone -and $daysAreNew))) -or
        ((Test-Same $owner (Get-Owner $content)) -and ($daysFit -or $daysAreNew))
}

function Test-StrongboxSamePart($One, $Other, [string[]] $Without) {
    # Compares two parts field by field. A missing field, null and an empty list are the same, whole numbers go by their number.
    # The fields in Without are left out at the top, and only there.
    $isTop = $true
    $pairs = [Collections.Generic.Stack[object[]]]::new()
    $pairs.Push(@($One, $Other))
    while ($pairs.Count) {
        $a, $b = $pairs.Pop()
        if ($a -is [string] -or $b -is [string]) {
            if (-not ($a -is [string] -and $b -is [string] -and [string]::Equals($a, $b, [StringComparison]::Ordinal))) { return $false }
            continue
        }
        if ($null -eq $a -and $null -eq $b) { continue }
        $lists = foreach ($side in 0, 1) {
            $value = $side ? $b : $a
            $null -eq $value -or ($value -is [Collections.IEnumerable] -and $value -isnot [Collections.IDictionary])
        }
        if ($lists[0] -and $lists[1]) {
            $left = @($a)
            $right = @($b)
            if ($null -eq $a) { $left = @() }
            if ($null -eq $b) { $right = @() }
            if ($left.Count -ne $right.Count) { return $false }
            for ($i = 0; $i -lt $left.Count; $i++) { $pairs.Push(@($left[$i], $right[$i])) }
            continue
        }
        if ($null -eq $a -or $null -eq $b -or $lists[0] -or $lists[1]) { return $false }
        if ($a -is [ValueType] -or $b -is [ValueType]) {
            if ($a -is [bool] -or $b -is [bool]) {
                if (-not ($a -is [bool] -and $b -is [bool] -and $a -eq $b)) { return $false }
            }
            elseif (-not ($a -is [ValueType] -and $b -is [ValueType] -and
                    [string]::Equals([Convert]::ToString($a, [cultureinfo]::InvariantCulture), [Convert]::ToString($b, [cultureinfo]::InvariantCulture)))) { return $false }
            continue
        }
        $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($side in $a, $b) {
            foreach ($name in $side -is [Collections.IDictionary] ? $side.Keys : $side.PSObject.Properties.Name) { $null = $names.Add($name) }
        }
        if ($isTop) { foreach ($name in $Without) { $null = $names.Remove($name) } }
        $isTop = $false
        foreach ($name in $names) { $pairs.Push(@($a.$name, $b.$name)) }
    }
    $true
}

function Get-StrongboxPlanState {
    <#
    .SYNOPSIS
        Tells whether a plan can be carried out: 'carry' when each part is as it was, as it becomes, or a vault entry
        written in part, and else 'drop'.
    .DESCRIPTION
        Plan has vaultId, null on a device that has not joined, and parts. In parts, vault, manifest, conflict and state each have before and after, and records
        is a list of recordId, before and after, with every record that was open. Held has vaultId and the same parts as the
        device holds them now, records as its open records. vault is null or has value and notes (owner, rotationDays),
        manifest is null or an entry, and a record has recordId, basedOn, basedOnHash and after. Contents are given opened,
        or by their base. format, itemId, internalName and foundAt of the files of conflict and state are not compared.
        Each of these fields has to be there. One that is missing throws StrongboxSyncInputUnfit and is named, because a
        part that was not read would pass as one that is empty.
    #>
    param([Parameter(Mandatory)] [object] $Plan, [Parameter(Mandatory)] [object] $Held)

    function Assert-List($List, [string] $Part, [string[]] $Name) {
        if ($null -eq $List) { throw (New-StrongboxError -Id StrongboxSyncInputUnfit -Message "$Part is null and not a list.") }
        foreach ($one in $List) { Assert-StrongboxSyncPart $one $Part $Name }
    }
    function Assert-Vault($Entry, [string] $Part) { if ($null -ne $Entry) { Assert-StrongboxSyncPart $Entry $Part value, notes } }
    Assert-StrongboxSyncPart $Held Held vaultId, vault, manifest, conflict, state, records
    Assert-Vault $Held.vault Held.vault
    Assert-List $Held.records Held.records recordId, basedOn, basedOnHash, after
    Assert-StrongboxSyncPart $Plan Plan vaultId, parts
    $parts = $Plan.parts
    Assert-StrongboxSyncPart $parts Plan.parts vault, manifest, conflict, state, records
    foreach ($part in 'vault', 'manifest', 'conflict', 'state') { Assert-StrongboxSyncPart $parts.$part "Plan.parts.$part" before, after }
    foreach ($side in 'before', 'after') { Assert-Vault $parts.vault.$side "Plan.parts.vault.$side" }
    Assert-List $parts.records Plan.parts.records recordId, before, after
    $null = Get-StrongboxSyncField $Plan Plan vaultId text
    $null = Get-StrongboxSyncField $Held Held vaultId text

    if (-not [string]::Equals($Plan.vaultId, $Held.vaultId, [StringComparison]::Ordinal)) { return 'drop' }

    function Get-VaultText($Entry) {
        if ($null -eq $Entry -or $null -eq $Entry.value) { return 'none' }
        "$($Entry.value.Length):$($Entry.value)$(Get-StrongboxNoteText $Entry.notes owner, rotationDays)"
    }
    function Get-ManifestText($Entry) { Get-StrongboxNoteText $Entry purpose, usedBy, rotationDays, status, oldName }
    function Test-Same($One, $Other) { [string]::Equals($One, $Other, [StringComparison]::Ordinal) }
    $vaultNow, $vaultBefore, $vaultAfter = foreach ($one in $Held.vault, $parts.vault.before, $parts.vault.after) { Get-VaultText $one }
    $entryNow, $entryBefore, $entryAfter = foreach ($one in $Held.manifest, $parts.manifest.before, $parts.manifest.after) { Get-ManifestText $one }
    # The value goes first, then its notes, then the manifest entry.
    $isWritten = -not (Test-Same $vaultBefore $vaultAfter) -or -not (Test-Same $entryBefore $entryAfter)
    $valueOnly = $null -eq $parts.vault.after.value ? $vaultAfter : (Get-VaultText @{ value = $parts.vault.after.value })
    $fits = ((Test-Same $vaultNow $vaultBefore) -and (Test-Same $entryNow $entryBefore)) -or
        ((Test-Same $vaultNow $vaultAfter) -and (Test-Same $entryNow $entryAfter)) -or
        ($isWritten -and (Test-Same $entryNow $entryBefore) -and ((Test-Same $vaultNow $vaultAfter) -or (Test-Same $vaultNow $valueOnly)))
    if (-not $fits) { return 'drop' }

    # What a file holds beside what the step names.
    $without = 'format', 'itemId', 'internalName', 'foundAt'
    foreach ($part in 'conflict', 'state') {
        if (-not (Test-StrongboxSamePart $Held.$part $parts.$part.before $without) -and
            -not (Test-StrongboxSamePart $Held.$part $parts.$part.after $without)) { return 'drop' }
    }

    $open = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($record in $Held.records) { $open[$record.recordId] = $record }
    foreach ($record in $parts.records) {
        $is = $null
        if ($open.Remove($record.recordId, [ref] $is)) {
            # Only the fields that a plan changes are compared.
            $is = @{ basedOn = $is.basedOn; basedOnHash = $is.basedOnHash; after = $is.after }
            if (($null -eq $record.before -or -not (Test-StrongboxSamePart $is $record.before)) -and
                ($null -eq $record.after -or -not (Test-StrongboxSamePart $is $record.after))) { return 'drop' }
        }
        elseif ($null -ne $record.after) { return 'drop' }
    }
    # A record that the plan does not know was put there past it.
    $open.Count ? 'drop' : 'carry'
}
