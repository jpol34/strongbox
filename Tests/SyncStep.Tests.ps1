#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    foreach ($file in 'Error', 'SyncDecision', 'SyncStep') { . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' "$file.ps1") }

    # Contents are made of a letter for the value and one for the notes. 'gone' is the removal.
    function New-Content([string] $Value, [string] $Notes = '', [bool] $HasForm = $true) {
        if ($Value -eq 'gone') { return [pscustomobject]@{ Base = 'base-gone'; ValueBase = 'value-gone'; IsRemoval = $true; HasForm = $true } }
        [pscustomobject]@{ Base = "base-$Value-$Notes"; ValueBase = "value-$Value"; IsRemoval = $false; HasForm = $HasForm }
    }
    function New-Envelope([long] $Revision, $Content, [string] $RecordId, [string[]] $Settles = @(), [bool] $Counts = $true, [string] $Hash = "hash-$Revision") {
        [pscustomobject]@{
            Kind = 'item'; Revision = $Revision; EnvelopeHash = $Hash; RecordId = $RecordId ? $RecordId : $null; Settles = $Settles
            Opens = $true; Counts = $Counts; Maker = "maker-$Revision"; UpdatedAt = "time-$Revision"; Content = $Content; Choices = $null
        }
    }
    function New-KeptEnvelope($Content) {
        [pscustomobject]@{
            Kind = 'kept'; Revision = 0L; EnvelopeHash = "hash-kept-$($Content.Base)"; RecordId = $null; Settles = @()
            Opens = $true; Counts = $true; Maker = 'maker'; UpdatedAt = 'time'; Content = $Content; Choices = $null
        }
    }
    function New-ConflictEnvelope([object[]] $Choices) {
        [pscustomobject]@{
            Kind = 'conflict'; Revision = 0L; EnvelopeHash = 'hash-conflict'; RecordId = $null; Settles = @()
            Opens = $true; Counts = $false; Maker = 'maker'; UpdatedAt = 'time'; Content = $null; Choices = $Choices
        }
    }
    function New-State($Last, [object[]] $Seen = @($Last)) {
        [pscustomobject]@{
            revision = $Last.Revision; envelopeHash = $Last.EnvelopeHash; maker = $Last.Maker; updatedAt = $Last.UpdatedAt; vouchedThere = @()
            deleted = $Last.Content.IsRemoval; base = $Last.Content.Base; valueBase = $Last.Content.ValueBase
            seen = @(foreach ($one in $Seen) {
                    [pscustomobject]@{ revision = $one.Revision; envelopeHash = $one.EnvelopeHash; base = $one.Content.Base; valueBase = $one.Content.ValueBase }
                })
        }
    }
    function New-Record([string] $Id, $Content, $Before, $On, [string] $After, [switch] $Pick, [string[]] $Settles = @(), [object[]] $AlsoKeep = @()) {
        [pscustomobject]@{
            recordId = $Id; action = $Content.IsRemoval ? 'remove' : 'set'; basedOn = $On ? $On.Revision : 0L; basedOnHash = $On ? $On.EnvelopeHash : $null
            after = $After ? $After : $null; IsPick = [bool]$Pick; content = $Content; before = $Before; settles = $Settles; alsoKeep = $AlsoKeep
        }
    }
    function New-Kept([string] $Id, $Content, [string] $Origin = 'record') { [pscustomobject]@{ id = $Id; madeAt = 'time'; origin = $Origin; content = $Content } }
    function New-Conflict($Server, [object[]] $Kept, $InForce = 'server', $ComparedWith = 0L) {
        [pscustomobject]@{ comparedWith = $ComparedWith; inForce = $InForce; server = $Server; kept = $Kept }
    }
    function New-Item([object[]] $History = @(), $Server, $State, $Held, [object[]] $Records = @(), $Conflict, [int] $Tries = 0) {
        [pscustomobject]@{
            ItemId = 'item-1'; State = $State; Records = $Records; Conflict = $Conflict; Held = $Held; HasEntry = $null -ne $Held
            Server = $Server; History = $History; Tries = $Tries; Answered = $null; Vouched = @(); Steps = 0
        }
    }

    # The vault and the manifest hold the notes of a content under its base. An entry without a value has a purpose of its own.
    function New-VaultPart($Content) { if ($null -ne $Content) { @{ value = $Content.ValueBase; notes = @{ owner = $Content.Base } } } }
    function New-EntryPart($Content, [bool] $IsThere) { if ($IsThere) { @{ purpose = $null -eq $Content ? 'left behind' : $Content.Base } } }
    # State and conflict as their files hold them, with the fields that the step does not name.
    function New-FilePart($Part, [string[]] $Name) {
        if ($null -eq $Part) { return }
        $file = $Part.PSObject.Copy()
        foreach ($one in $Name) { $file | Add-Member -NotePropertyName $one -NotePropertyValue "the $one" }
        $file
    }
    # A plan has to fit the device before it is carried out, and after a stop at each of its writes, the last one included.
    function Assert-Carried($Item, $Step) {
        $entry = $Step.Manifest.HadEntry ? (New-EntryPart $Step.Manifest.Before $true) : $null
        $plan = [pscustomobject]@{
            vaultId = 'vault-1'
            parts   = [pscustomobject]@{
                vault    = @{ before = New-VaultPart $Step.Vault.Before; after = New-VaultPart $Step.Vault.After }
                manifest = @{ before = $entry; after = $Step.Manifest.IsChanged ? (New-EntryPart $Step.Manifest.After ($null -ne $Step.Manifest.After)) : $entry }
                conflict = @{ before = $Step.Conflict.Before; after = $Step.Conflict.After }
                state    = @{ before = $Step.State.Before; after = $Step.State.After }
                records  = @(foreach ($one in $Step.Records) { @{ recordId = $one.RecordId; before = $one.Before; after = $one.After } })
            }
        }
        $stateNames = 'itemId', 'internalName'
        $conflictNames = 'format', 'itemId', 'internalName', 'foundAt'
        $is = [pscustomobject]@{
            vaultId = 'vault-1'; vault = New-VaultPart $Item.Held; manifest = New-EntryPart $Item.Held $Item.HasEntry
            conflict = New-FilePart $Item.Conflict $conflictNames; state = New-FilePart $Item.State $stateNames; records = @($Item.Records)
        }
        $becomes = $plan.parts
        $writes = [ordered]@{
            'nothing'      = { }
            'the value'    = { if ($Step.Vault.IsChanged) { $is.vault = $null -eq $becomes.vault.after ? $null : @{ value = $becomes.vault.after.value; notes = $null } } }
            'the notes'    = { $is.vault = $becomes.vault.after }
            'the entry'    = { $is.manifest = $becomes.manifest.after }
            'the conflict' = { $is.conflict = New-FilePart $becomes.conflict.after $conflictNames }
        }
        foreach ($one in $Step.Records) {
            $writes["record $($one.RecordId)"] = {
                $is.records = @(foreach ($record in $is.records) {
                        if ($record.recordId -cne $one.RecordId) { $record }
                        elseif ($null -ne $one.After) { @{ recordId = $one.RecordId; basedOn = $one.After.basedOn; basedOnHash = $one.After.basedOnHash; after = $one.After.after } }
                    })
            }.GetNewClosure()
        }
        $writes['the last seen'] = { $is.state = New-FilePart $becomes.state.after $stateNames }
        foreach ($write in $writes.GetEnumerator()) {
            . $write.Value
            if ((Get-StrongboxPlanState -Plan $plan -Held $is) -cne 'carry') { throw "The plan does not fit after a stop behind $($write.Key)." }
        }
    }

    # Does what a step says to a copy of the item, as a run would.
    function Invoke-Step($Item, $Step) {
        if ($Step.Step -ceq 'plan') { Assert-Carried $Item $Step }
        $next = $Item.PSObject.Copy()
        switch -CaseSensitive ($Step.Step) {
            'keep-in-history' { $next.History = @($Item.History) + @($Step.Contents | ForEach-Object { New-KeptEnvelope $_ }) }
            'send' {
                $record = $Item.Records | Where-Object recordId -CEQ $Step.RecordId
                $new = New-Envelope ($Step.ExpectedRevision + 1) $record.content $record.recordId $record.settles
                $next.History = @($Item.History) + @($Step.AlsoKeep | ForEach-Object { New-KeptEnvelope $_ }) + $new
                $next.Server = $new
            }
            'plan' {
                $next.State = $Step.State.After
                $next.Conflict = $Step.Conflict.After
                $next.Held = $Step.Vault.After
                if ($Step.Manifest.IsChanged) { $next.HasEntry = $null -ne $Step.Manifest.After }
                $next.Records = @(foreach ($part in $Step.Records) {
                        if ($null -eq $part.After) { continue }
                        $record = ($Item.Records | Where-Object recordId -CEQ $part.RecordId).PSObject.Copy()
                        $record.basedOn = $part.After.basedOn
                        $record.basedOnHash = $part.After.basedOnHash
                        $record.after = $part.After.after
                        $record
                    })
            }
        }
        $next
    }
    # Every step up to the end, each asked for twice, and none that comes again.
    function Get-Story($Item) {
        $steps = [Collections.Generic.List[object]]::new()
        $texts = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        while ($true) {
            $step = Get-StrongboxSyncStep -Item $Item
            $text = ConvertTo-Json $step -Depth 9 -Compress
            if ($text -cne (ConvertTo-Json (Get-StrongboxSyncStep -Item $Item) -Depth 9 -Compress)) { throw 'The same input gave another step.' }
            if (-not $texts.Add($text)) { throw "A step came again: $text" }
            $steps.Add($step)
            if ($step.Step -cin 'done', 'wait') { break }
            $Item = Invoke-Step $Item $step
        }
        [pscustomobject]@{ Steps = $steps; Names = @($steps.Step) -join ' '; Item = $Item; Last = $steps[$steps.Count - 1] }
    }
    function Get-KeptBase($Item) { $Item.Conflict.kept.content.Base }

    $script:x = New-Content x
    $script:y = New-Content y
    $script:z = New-Content z
    $script:w = New-Content w
    $script:gone = New-Content gone
    $script:big = New-Content big -HasForm $false
    $script:e1 = New-Envelope 1 $x
    $script:e2 = New-Envelope 2 $y
}

Describe 'Plain runs' {
    It 'is done where nothing is anywhere, and where both sides agree, also when the history was not read' {
        (Get-Story (New-Item)).Names | Should -Be 'done'
        (Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $x)).Names | Should -Be 'done'
        $item = New-Item -Server $e1 -State (New-State $e1) -Held $x
        $item.History = $null
        (Get-Story $item).Names | Should -Be 'done'
    }

    It 'takes a newer value, its maker and its time in one plan' {
        $story = Get-Story (New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $x)
        $story.Names | Should -Be 'plan done'
        $plan = $story.Steps[0]
        $plan.Vault.Before.Base, $plan.Vault.After.Base | Should -Be $x.Base, $y.Base
        $plan.Manifest.IsChanged | Should -BeTrue
        $plan.State.Before.revision, $plan.State.After.revision | Should -Be 1, 2
        $plan.State.After.maker, $plan.State.After.updatedAt | Should -Be 'maker-2', 'time-2'
        $plan.State.After.revision | Should -BeOfType [long]
        @($plan.State.After.seen.envelopeHash) | Should -Be 'hash-1', 'hash-2'
        $plan.Conflict.IsChanged | Should -BeFalse
    }

    It 'takes a removal, and the entry goes with the value' {
        $end = New-Envelope 2 $gone
        $story = Get-Story (New-Item -History @($e1, $end) -Server $end -State (New-State $e1) -Held $x)
        $story.Names | Should -Be 'plan done'
        $story.Steps[0].Vault.After | Should -BeNullOrEmpty
        $story.Item.State.deleted | Should -BeTrue
        $story.Item.HasEntry | Should -BeFalse
    }

    It 'sends a set, and ends its record in a plan of its own' {
        $story = Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $y -Records (New-Record r1 $y $x $e1))
        $story.Names | Should -Be 'send plan done'
        $story.Steps[0].RecordId, $story.Steps[0].ExpectedRevision, $story.Steps[0].AlsoKeep.Count | Should -Be 'r1', 1, 0
        $story.Item.Records.Count | Should -Be 0
        $story.Item.State.revision | Should -Be 2
    }

    It 'names the hashes that are vouched for and stand in the history, or leaves them to the caller' {
        $item = New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $x
        $item.Vouched = 'elsewhere', 'hash-1'
        (Get-Story $item).Steps[0].State.After.vouchedThere | Should -Be 'hash-1'
        $item.Vouched = $null
        (Get-Story $item).Steps[0].State.After.vouchedThere | Should -Be $null
    }

    It 'says whether the manifest had an entry, with and without a value' {
        foreach ($held in $x, $null) {
            foreach ($hasEntry in $true, $false) {
                $item = New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $held
                $item.HasEntry = $hasEntry
                $story = Get-Story $item
                $story.Names | Should -Be 'plan done'
                $story.Steps[0].Manifest.HadEntry | Should -Be $hasEntry
            }
        }
    }

    It 'compares ordinally in <Culture>' -ForEach @{ Culture = 'tr-TR' }, @{ Culture = 'en-US' } {
        $was = [cultureinfo]::CurrentCulture
        try {
            [cultureinfo]::CurrentCulture = $Culture
            $joined = [char]0x200D
            $other = [pscustomobject]@{ Base = "base-x$joined-"; ValueBase = "value-x$joined"; IsRemoval = $false; HasForm = $true }
            $story = Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $other)
            Get-KeptBase $story.Item | Should -Be $other.Base
            $story.Item.Conflict.kept[0].content.Base.Length | Should -Be $other.Base.Length
        }
        finally { [cultureinfo]::CurrentCulture = $was }
    }
}

Describe 'Items that wait' {
    It 'waits for a current envelope that <Name>, and says so' -ForEach @(
        @{ Name = 'does not open'; Opens = $false; Counts = $false; Text = '*does not open*' }
        @{ Name = 'does not count'; Opens = $true; Counts = $false; Text = '*does not count*' }
    ) {
        $bad = New-Envelope 2 ($Opens ? $y : $null)
        $bad.Opens = $Opens
        $bad.Counts = $Counts
        $step = Get-StrongboxSyncStep -Item (New-Item -History @($e1, $bad) -Server $bad -State (New-State $e1) -Held $x -Records (New-Record r1 $z $x $e1))
        $step.Step | Should -Be 'wait'
        $step.Reason | Should -BeLike $Text
    }

    It 'waits after three refusals and not after two' {
        $item = New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $y -Records (New-Record r1 $y $x $e1) -Tries 2
        (Get-StrongboxSyncStep -Item $item).Step | Should -Be 'send'
        $item.Tries = 3
        $step = Get-StrongboxSyncStep -Item $item
        $step.Step | Should -Be 'wait'
        $step.Reason | Should -BeLike '*three times*'
    }

    It 'sends nothing after the highest revision there is, but goes on below it' {
        $top = New-Envelope ([long]::MaxValue) $x
        $item = New-Item -History @($top) -Server $top -State (New-State $top) -Held $y -Records (New-Record r1 $y $x $top)
        $step = Get-StrongboxSyncStep -Item $item
        $step.Step | Should -Be 'wait'
        $step.Reason | Should -BeLike '*highest revision*'
        $below = New-Envelope ([long]::MaxValue - 1) $x
        $step = Get-StrongboxSyncStep -Item (New-Item -History @($below) -Server $below -State (New-State $below) -Held $y -Records (New-Record r1 $y $x $below))
        $step.ExpectedRevision | Should -BeOfType [long]
        $step.ExpectedRevision | Should -Be ([long]::MaxValue - 1)
        (Get-Story (New-Item -History @($e1, $top) -Server $top -State (New-State $e1) -Held $x)).Names | Should -Be 'plan done'
    }

    It 'waits with the text of the error for what the table refuses, and for a history that was not read' {
        $item = New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $y -Records (New-Record r1 $y $x $e1)
        $item.Records[0].basedOnHash = $null
        $step = Get-StrongboxSyncStep -Item $item
        $step.Step | Should -Be 'wait'
        $step.Reason | Should -BeLike 'Record.BasedOn and Record.BasedOnHash*'
        $item = New-Item -Server $e1 -State (New-State $e1) -Held $y
        $item.History = $null
        (Get-StrongboxSyncStep -Item $item).Reason | Should -BeLike 'History was not read*'
    }

    It 'waits and names <Part>.<Name> when it is left out' -ForEach @(
        foreach ($name in 'ItemId', 'State', 'Records', 'Conflict', 'Held', 'HasEntry', 'Server', 'History', 'Tries', 'Answered', 'Vouched', 'Steps') {
            @{ Part = 'Item'; Name = $name; From = { $item } }
        }
        foreach ($name in 'revision', 'envelopeHash', 'maker', 'updatedAt', 'vouchedThere', 'deleted', 'base', 'valueBase', 'seen') {
            @{ Part = 'State'; Name = $name; From = { $item.State } }
        }
        foreach ($name in 'recordId', 'action', 'basedOn', 'basedOnHash', 'after', 'IsPick', 'content', 'before', 'settles', 'alsoKeep') {
            @{ Part = 'Record'; Name = $name; From = { $item.Records[0] } }
        }
        foreach ($name in 'comparedWith', 'inForce', 'server', 'kept') { @{ Part = 'Conflict'; Name = $name; From = { $item.Conflict } } }
        foreach ($name in 'id', 'madeAt', 'origin', 'content') { @{ Part = 'Conflict.kept'; Name = $name; From = { $item.Conflict.kept[0] } } }
        foreach ($name in 'EnvelopeHash', 'RecordIds') { @{ Part = 'Answered'; Name = $name; From = { $item.Answered } } }
        foreach ($name in 'Revision', 'EnvelopeHash', 'Opens', 'Counts', 'Settles', 'Maker', 'UpdatedAt', 'Content') { @{ Part = 'Server'; Name = $name; From = { $item.Server } } }
        foreach ($name in 'Revision', 'EnvelopeHash', 'Kind', 'RecordId', 'Settles', 'Opens', 'Counts', 'Content') { @{ Part = 'History'; Name = $name; From = { $item.History[1] } } }
        @{ Part = 'History'; Name = 'Choices'; From = { $item.History[2] } }
    ) {
        $current = New-Envelope 2 $y
        $item = New-Item -History @($e1, (New-Envelope 2 $y), (New-ConflictEnvelope $x)) -Server $current -State (New-State $e1) -Held $z `
            -Conflict (New-Conflict $x @(New-Kept k $w) k 1L) -Records (New-Record r1 $z $x $e1 -Pick -Settles $z.Base, $x.Base -AlsoKeep $x)
        $item.Answered = [pscustomobject]@{ EnvelopeHash = 'hash-9'; RecordIds = @('r1') }
        (Get-StrongboxSyncStep -Item $item).Step | Should -Be 'plan'
        (. $From).PSObject.Properties.Remove($Name)
        $step = Get-StrongboxSyncStep -Item $item
        $step.Step | Should -Be 'wait'
        $step.Reason | Should -BeLike "*$Part*$Name*"
    }

    It 'waits when an accepted envelope lacks its <Name>' -ForEach @{ Name = 'Maker' }, @{ Name = 'UpdatedAt' } {
        $mine = New-Envelope 2 $y r1
        $mine.PSObject.Properties.Remove($Name)
        $current = New-Envelope 3 $z
        $step = Get-StrongboxSyncStep -Item (New-Item -History @($e1, $mine, $current) -Server $current -State (New-State $e1) -Held $y -Records (New-Record r1 $y $x $e1))
        $step.Step | Should -Be 'wait'
        $step.Reason | Should -BeLike "*$Name*"
    }

    It 'waits when <Name> is not what it has to be' -ForEach @(
        @{ Name = 'Steps'; Break = { $item.Steps = '100' } }
        @{ Name = 'Tries'; Break = { $item.Tries = $null } }
        @{ Name = 'HasEntry'; Break = { $item.HasEntry = $null } }
        @{ Name = 'ItemId'; Break = { $item.ItemId = $null } }
        @{ Name = 'Records'; Break = { $item.Records = $null } }
        @{ Name = 'State.seen'; Break = { $item.State.seen = $null } }
        @{ Name = 'Conflict.kept'; Break = { $item.Conflict = New-Conflict $x @(); $item.Conflict.kept = $null } }
        @{ Name = 'RecordIds'; Break = { $item.Answered = @{ EnvelopeHash = 'hash-2'; RecordIds = $null } } }
        @{ Name = 'alsoKeep'; Break = { $item.Records = @(New-Record r1 $z $x $e1 -Pick); $item.Records[0].alsoKeep = $null } }
        @{ Name = 'settles'; Break = { $item.Records = @(New-Record r1 $z $x $e1 -Pick); $item.Records[0].settles = $null } }
    ) {
        $item = New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $x
        . $Break
        $step = Get-StrongboxSyncStep -Item $item
        $step.Step | Should -Be 'wait'
        $step.Reason | Should -BeLike "*$Name*"
    }

    It 'waits for a null among <Name>' -ForEach @(
        @{ Name = 'Records'; Break = { $item.Records = @($null) } }
        @{ Name = 'Vouched'; Break = { $item.Vouched = @($null) } }
        @{ Name = 'Answered.RecordIds'; Break = { $item.Answered = @{ EnvelopeHash = 'hash-2'; RecordIds = @($null) } } }
        @{ Name = 'Settles'; Break = { $item.History[1].Settles = @($null) } }
        @{ Name = 'Settles'; Break = { $item.Server.Settles = @($null); $item.Answered = @{ EnvelopeHash = 'hash-2'; RecordIds = @('r1') } } }
        @{ Name = 'State.seen'; Break = { $item.State.seen = @($null) } }
        @{ Name = 'Conflict.kept'; Break = { $item.Conflict = New-Conflict $x @($null) } }
        @{ Name = 'History'; Break = { $item.History = @($null) } }
    ) {
        $item = New-Item -History @($e1, (New-Envelope 2 $y)) -Server (New-Envelope 2 $y) -State (New-State $e1) -Held $x
        . $Break
        $step = Get-StrongboxSyncStep -Item $item
        $step.Step | Should -Be 'wait'
        $step.Reason | Should -BeLike "*$Name*"
    }

    It 'throws for a content without a base in <Name>' -ForEach @(
        @{ Name = 'the vault'; Break = { $args[0].Held = [pscustomobject]@{ Base = $null; ValueBase = 'v'; IsRemoval = $false; HasForm = $true } } }
        @{ Name = 'a record'; Break = { $args[0].Records = @(New-Record r1 ([pscustomobject]@{ Base = ''; ValueBase = 'v'; IsRemoval = $false; HasForm = $true }) $null $null) } }
        @{ Name = 'the history'; Break = { $args[0].History = @(New-Envelope 1 $null) } }
        @{ Name = 'the conflict'; Break = { $args[0].Conflict = New-Conflict $null @(New-Kept k ([pscustomobject]@{ ValueBase = 'v' })) } }
    ) {
        $item = New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $x
        & $Break $item
        { Get-StrongboxSyncStep -Item $item } | Should -Throw -ErrorId 'StrongboxSyncContentUnfit*'
    }

    It 'throws and names the item after 100 steps' {
        $item = New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $x
        $item.Steps = 99
        (Get-StrongboxSyncStep -Item $item).Step | Should -Be 'done'
        $item.Steps = 100
        { Get-StrongboxSyncStep -Item $item } | Should -Throw -ErrorId 'StrongboxSyncEndless*' -ExpectedMessage '*item-1*'
    }
}

Describe 'Accepted records' {
    It 'counts a change as accepted by its ID and content together' {
        $mine = New-Envelope 2 $y r1
        $story = Get-Story (New-Item -History @($e1, $mine) -Server $mine -State (New-State $e1) -Held $y -Records (New-Record r1 $y $x $e1))
        $story.Names | Should -Be 'plan done'
        $story.Item.State.revision | Should -Be 2
    }

    It 'accepts nothing by the ID with another content, by the content alone, or by an envelope that does not count' {
        foreach ($other in (New-Envelope 2 $z r1), (New-Envelope 2 $z r9), (New-Envelope 2 $y r1 -Counts $false)) {
            $current = New-Envelope 3 $w
            $story = Get-Story (New-Item -History @($e1, $other, $current) -Server $current -State (New-State $e1) -Held $y -Records (New-Record r1 $y $x $e1))
            Get-KeptBase $story.Item | Should -Be $y.Base
            $story.Item.Conflict.inForce | Should -Be $story.Item.Conflict.kept[0].id
        }
    }

    It 'never sends an accepted change again, whatever is current, and never lowers the last seen' {
        $mine = New-Envelope 2 $y r1
        $current = New-Envelope 3 $z
        $story = Get-Story (New-Item -History @($e1, $mine, $current) -Server $current -State (New-State $current) -Held $z -Records (New-Record r1 $y $x $e1))
        $story.Names | Should -Be 'plan done'
        $story.Item.State.revision | Should -Be 3
        @($story.Item.State.seen.revision) | Should -Be 3, 2
    }

    It 'does not lower the last seen where the server went back below it, so that the newer value of the device stays in force' {
        $lost = New-Envelope 5 $w
        $current = New-Envelope 3 $z
        $history = $e1, (New-Envelope 2 $y r1), (New-KeptEnvelope $w), $current
        $story = Get-Story (New-Item -History $history -Server $current -State (New-State $lost @($e1, $lost)) -Held $w -Records (New-Record r1 $y $x $e1))
        Get-KeptBase $story.Item | Should -Be $w.Base
        $story.Item.Conflict.inForce | Should -Be $w.Base
        $story.Item.Held.Base | Should -Be $w.Base
    }

    It 'lets an accepted record go only when its before and its alsoKeep are safe' {
        $mine = New-Envelope 2 $y r1
        $record = New-Record r1 $y $w $e1 -Pick -Settles $y.Base, $z.Base -AlsoKeep $z
        $story = Get-Story (New-Item -History @($e1, $mine) -Server $mine -State (New-State $e1) -Held $y -Records $record)
        $story.Names | Should -Be 'plan done'
        Get-KeptBase $story.Item | Should -Be $z.Base, $w.Base
        $story.Item.Conflict.inForce | Should -Be 'server'
    }

    It 'bases a record after an accepted one on the revision that accepted it' {
        $mine = New-Envelope 2 $y r1
        $records = (New-Record r1 $y $x $e1), (New-Record r2 $z $y $e1 -After r1)
        $story = Get-Story (New-Item -History @($e1, $mine) -Server $mine -State (New-State $e1) -Held $z -Records $records)
        $story.Names | Should -Be 'plan send plan done'
        $next = $story.Steps[0].Records[1]
        $next.After.basedOn, $next.After.basedOnHash, $next.After.after | Should -Be 2, 'hash-2', $null
        $story.Item.Server.Content.Base | Should -Be $z.Base

        $current = New-Envelope 3 $w
        $story = Get-Story (New-Item -History @($e1, $mine, $current) -Server $current -State (New-State $e1) -Held $z -Records $records)
        $story.Names | Should -Be 'plan done'
        Get-KeptBase $story.Item | Should -Be $z.Base
    }

    It 'bases a record after an equal one on what the server has' {
        $records = (New-Record r1 $y $x $e1), (New-Record r2 $z $y $e1 -After r1)
        $story = Get-Story (New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $z -Records $records)
        $story.Names | Should -Be 'plan send plan done'
        $story.Steps[0].Records[1].After.basedOnHash | Should -Be 'hash-2'
        $story.Steps[1].ExpectedRevision | Should -Be 2
    }

    It 'bases a set after a removal on nothing where the server has nothing' {
        $records = (New-Record r1 $gone $x), (New-Record r2 $z $null -After r1)
        $story = Get-Story (New-Item -History @((New-KeptEnvelope $x)) -Held $z -Records $records)
        $story.Names | Should -Be 'plan send plan done'
        $story.Steps[1].ExpectedRevision | Should -Be 0
    }

    It 'takes a record whose predecessor is no longer there by its own base' {
        $story = Get-Story (New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e2) -Held $z -Records (New-Record r2 $z $y $e1 -After r1))
        Get-KeptBase $story.Item | Should -Be $z.Base
    }
}

Describe 'Known contents' {
    It 'writes over a content that <Name> without a word' -ForEach @(
        @{ Name = 'stands among the revisions seen that the history holds'; Make = { New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e2 @($e1, $e2)) -Held $x } }
        @{ Name = 'stands in the history as a kept envelope'; Make = { New-Item -History @($e2, (New-KeptEnvelope $x)) -Server $e2 -State (New-State $e2) -Held $x } }
        @{ Name = 'stands in the history as a choice of a conflict envelope'; Make = { New-Item -History @($e2, (New-ConflictEnvelope $z, $x)) -Server $e2 -State (New-State $e2) -Held $x } }
        @{ Name = 'stands in an envelope that opens and does not count'; Make = { New-Item -History @((New-Envelope 1 $x -Counts $false), $e2) -Server $e2 -State (New-State $e2) -Held $x } }
        @{ Name = 'stands in the open conflict'; Make = { New-Item -History @($e2) -Server $e2 -State (New-State $e2) -Held $x -Conflict (New-Conflict $y @(New-Kept k $x) 'server' 2L) } }
    ) {
        $story = Get-Story (& $Make)
        $story.Names | Should -Be 'plan done'
        $story.Steps[0].Conflict.IsChanged | Should -BeFalse
        $story.Item.Held.Base | Should -Be $y.Base
    }

    It 'knows a value with other notes that <Name>, and opens no conflict over it' -ForEach @(
        @{ Name = 'stands in the open conflict'; Kept = 'z'; Make = { New-Item -History @($e2) -Server $e2 -State (New-State $e2) -Held (New-Content z other) -Conflict (New-Conflict $y @(New-Kept k $z) 'server' 2L) } }
        @{ Name = 'stands in an open record'; Kept = 'z', 'y'; Make = {
                $records = (New-Record r1 $y (New-Content z other) $e1), (New-Record r2 $z $y $e1 -After r1)
                New-Item -History @($e1, (New-Envelope 2 $w)) -Server (New-Envelope 2 $w) -State (New-State $e1) -Held $z -Records $records
            }
        }
        @{ Name = 'stands in seen, whose envelope is there and does not open'; Kept = @(); Make = {
                $shut = New-Envelope 1 $null
                $shut.Opens = $false
                New-Item -History @($shut, $e2) -Server $e2 -State (New-State $e2 @($e1, $e2)) -Held (New-Content x other)
            }
        }
    ) {
        $story = Get-Story (& $Make)
        $story.Names | Should -Be 'keep-in-history plan done'
        $story.Steps[0].Contents.Base | Should -BeLike 'base-*-other'
        @(Get-KeptBase $story.Item) -join ' ' | Should -Be (@($Kept | ForEach-Object { "base-$_-" }) -join ' ')
    }

    It 'does not know a content of an envelope that does not open' {
        $shut = New-Envelope 1 $x
        $shut.Opens = $false
        Get-KeptBase (Get-Story (New-Item -History @($shut, $e2) -Server $e2 -State (New-State $e2) -Held $x)).Item | Should -Be $x.Base
    }

    It 'keeps a content that stands in seen alone while the history lacks that envelope, and knows it when it is there again' {
        $state = New-State $e2 @($e1, $e2)
        $story = Get-Story (New-Item -History @($e2) -Server $e2 -State $state -Held $x)
        Get-KeptBase $story.Item | Should -Be $x.Base
        $story.Item.Conflict.kept[0].origin | Should -Be 'server'
        $story.Item.Held.Base | Should -Be $y.Base
        @($story.Item.State.seen.envelopeHash) | Should -Be 'hash-1', 'hash-2'
        (Get-Story (New-Item -History @($e1, $e2) -Server $e2 -State $state -Held $x)).Item.Conflict | Should -BeNullOrEmpty
    }

    It 'keeps what a device took in seen while the server hides the item' {
        $story = Get-Story (New-Item -State (New-State $e1) -Held $x)
        $story.Item.State.revision | Should -Be 0
        $story.Item.State.envelopeHash | Should -BeNullOrEmpty
        $story.Item.State.seen[0].envelopeHash | Should -Be 'hash-1'
        Get-KeptBase $story.Item | Should -Be $x.Base
    }
}

Describe 'What goes along' {
    It 'sends an unknown before in alsoKeep, and a known one not' {
        $item = New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $y -Records (New-Record r1 $y $w $e1)
        $step = Get-StrongboxSyncStep -Item $item
        $step.AlsoKeep.Base | Should -Be $w.Base
        $item.Records[0].before = New-Content x other
        (Get-StrongboxSyncStep -Item $item).AlsoKeep.Base | Should -Be (New-Content x other).Base
        $item.Records[0].before = $x
        (Get-StrongboxSyncStep -Item $item).AlsoKeep.Count | Should -Be 0
    }

    It 'sends of the values that were not picked only those that the history lacks, each once, and no removal' {
        $record = New-Record r1 $y $x $e1 -Pick -Settles $y.Base -AlsoKeep $x, $z, $z, $gone, $y
        $step = Get-StrongboxSyncStep -Item (New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $y -Records $record -Conflict (New-Conflict $x @((New-Kept k $z), (New-Kept l $y)) 'server' 1L))
        $step.Step | Should -Be 'send'
        @($step.AlsoKeep.Base) | Should -Be $z.Base
    }

    It 'keeps the before of a dropped record: an unknown value in the conflict, unknown notes in the history' {
        $story = Get-Story (New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $y -Records (New-Record r1 $y $w $e1))
        $story.Names | Should -Be 'plan done'
        Get-KeptBase $story.Item | Should -Be $w.Base

        $story = Get-Story (New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $y -Records (New-Record r1 $y (New-Content x other) $e1))
        $story.Names | Should -Be 'keep-in-history plan done'
        $story.Item.Conflict | Should -BeNullOrEmpty
    }

    It 'keeps a removal in force where the server has nothing and its before opens a conflict' {
        $story = Get-Story (New-Item -Held $w -Records (New-Record r1 $gone $w))
        $story.Names | Should -Be 'plan done'
        Get-KeptBase $story.Item | Should -Be $gone.Base, $w.Base
        $story.Item.Conflict.inForce | Should -Be $story.Item.Conflict.kept[0].id
        $story.Item.Held | Should -BeNullOrEmpty
    }

    It 'never sends a value written past Strongbox as a revision: it becomes an open conflict' {
        $story = Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $w)
        $story.Names | Should -Be 'plan done'
        Get-KeptBase $story.Item | Should -Be $w.Base
        $story.Item.Conflict.kept[0].origin | Should -Be 'outside'
        $story.Item.Conflict.inForce | Should -Be 'server'
        $story.Item.Held.Base | Should -Be $x.Base
    }

    It 'puts a known value with unknown notes into the history by itself, before it is written over, and opens no conflict' {
        $edited = New-Content x edited
        $story = Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $edited)
        $story.Names | Should -Be 'keep-in-history plan done'
        $story.Steps[0].Contents.Base | Should -Be $edited.Base
        $story.Item.Held.Base | Should -Be $x.Base
        $story.Item.Conflict | Should -BeNullOrEmpty
    }

    It 'puts a value that was not picked and is known but for its notes into the history, or asks again about it' {
        $other = New-Content x other
        $record = New-Record r1 $y $x $e1 -Pick -Settles $y.Base, $other.Base -AlsoKeep $other
        $mine = New-Envelope 2 $y r1
        $story = Get-Story (New-Item -History @($e1, $mine) -Server $mine -State (New-State $e1) -Held $y -Records $record)
        $story.Names | Should -Be 'keep-in-history plan done'
        $story.Item.Conflict | Should -BeNullOrEmpty
        $newer = New-Envelope 2 $z
        $story = Get-Story (New-Item -History @($e1, $newer) -Server $newer -State (New-State $e1) -Held $y -Records $record)
        Get-KeptBase $story.Item | Should -Be $other.Base, $y.Base
    }

    It 'names all that the history needs at once' {
        $records = New-Record r1 $y (New-Content x one) $e1
        $step = Get-StrongboxSyncStep -Item (New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held (New-Content x two) -Records $records)
        $step.Step | Should -Be 'keep-in-history'
        @($step.Contents.Base) | Should -Be 'base-x-one', 'base-x-two'
    }
}

Describe 'What a device holds in the end' {
    It 'puts back a value that the device merely lost, and removes a removed one that came back' {
        (Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $e1))).Item.Held.Base | Should -Be $x.Base
        $end = New-Envelope 2 $gone
        (Get-Story (New-Item -History @($e1, $end) -Server $end -State (New-State $end @($e1, $end)) -Held $x)).Item.Held | Should -BeNullOrEmpty
    }

    It 'takes away the entry that a removed item left' {
        $end = New-Envelope 2 $gone
        $item = New-Item -History @($e1, $end) -Server $end -State (New-State $end @($e1, $end))
        $item.HasEntry = $true
        $story = Get-Story $item
        $story.Names | Should -Be 'plan done'
        $story.Steps[0].Manifest.IsChanged | Should -BeTrue
        $story.Item.HasEntry | Should -BeFalse
    }

    It 'makes it the kept value in force before that of the server' {
        $conflict = New-Conflict $y @((New-Kept new $w), (New-Kept old $z)) old 2L
        (Get-Story (New-Item -History @($e2) -Server $e2 -State (New-State $e2) -Held $y -Conflict $conflict)).Item.Held.Base | Should -Be $z.Base
    }

    It 'takes that of the server when the conflict names a kept value in force that it does not have' {
        $conflict = New-Conflict $y @(New-Kept k $z) lost 2L
        $story = Get-Story (New-Item -History @($e2) -Server $e2 -State (New-State $e2) -Held $z -Conflict $conflict)
        $story.Item.Held.Base | Should -Be $y.Base
        Get-KeptBase $story.Item | Should -Be $z.Base
    }

    It 'holds nothing where a kept removal is in force' {
        $conflict = New-Conflict $y @(New-Kept k $gone) k 2L
        (Get-Story (New-Item -History @($e2) -Server $e2 -State (New-State $e2) -Held $y -Conflict $conflict)).Item.Held | Should -BeNullOrEmpty
    }

    It 'makes it the content of the newest open record while the records wait' {
        $records = (New-Record r1 $y $x $e1), (New-Record r2 $z $y $e1 -After r1)
        $item = New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $y -Records $records -Tries 3
        $story = Get-Story $item
        $story.Names | Should -Be 'plan wait'
        $story.Item.Held.Base | Should -Be $z.Base
        $story.Item.Records.Count | Should -Be 2
        $item.Held = $w
        (Get-Story $item).Names | Should -Be 'wait'
    }

    It 'keeps what it holds where the server has nothing and no kept value is in force' {
        (Get-Story (New-Item -Held $x -Conflict (New-Conflict $null @((New-Kept k $x), (New-Kept l $z)) 'server' 0L))).Item.Held.Base | Should -Be $x.Base
    }

    It 'needs no kept envelope for other notes that it keeps holding where the server has nothing' {
        $story = Get-Story (New-Item -History @(New-KeptEnvelope $x) -Held (New-Content x other))
        $story.Names | Should -Be 'done'
    }
}

Describe 'In force' {
    It 'is the content that a conflict kept' {
        $story = Get-Story (New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $z -Records (New-Record r1 $z $x $e1))
        $story.Names | Should -Be 'plan done'
        $story.Item.Conflict.inForce | Should -Be $story.Item.Conflict.kept[0].id
        $story.Item.Conflict.server.Base | Should -Be $y.Base
        $story.Item.State.revision | Should -Be 2
        $story.Item.Held.Base | Should -Be $z.Base
    }

    It 'is a set or a removal that joined the conflict, which is not sent' {
        foreach ($content in $w, $gone) {
            $item = New-Item -History @($e2) -Server $e2 -State (New-State $e2) -Held ($content.IsRemoval ? $null : $content) -Records (New-Record r1 $content $z $e2) -Conflict (New-Conflict $y @(New-Kept k $z) k 2L)
            $story = Get-Story $item
            $story.Names | Should -Be 'plan done'
            Get-KeptBase $story.Item | Should -Be $content.Base, $z.Base
            $story.Item.Conflict.inForce | Should -Be $story.Item.Conflict.kept[0].id
        }
    }

    It 'is a value written past Strongbox where the server has nothing, also beside an older kept value' {
        $story = Get-Story (New-Item -Held $w)
        $story.Item.Conflict.inForce | Should -Be $story.Item.Conflict.kept[0].id
        $story.Item.Held.Base | Should -Be $w.Base
        $story = Get-Story (New-Item -Held $w -Conflict (New-Conflict $null @(New-Kept k $z) k 0L))
        Get-KeptBase $story.Item | Should -Be $w.Base, $z.Base
        $story.Item.Held.Base | Should -Be $w.Base
        $story.Names | Should -Be 'plan done'
        $story.Steps[0].Vault.IsChanged | Should -BeFalse
    }

    It 'is the record on a rewound item, and nothing that the device does not hold because of it (<Name>)' -ForEach @(
        @{ Name = 'a lower revision, and the history has the last seen'; Now = 1; Last = 5; IsThere = $true; Open = $false }
        @{ Name = 'a higher revision, and the history lacks the last seen'; Now = 3; Last = 2; IsThere = $false; Open = $false }
        @{ Name = 'a record that joins an open conflict'; Now = 1; Last = 5; IsThere = $false; Open = $true }
        @{ Name = 'a server that has nothing'; Now = 0; Last = 5; IsThere = $false; Open = $false }
    ) {
        $last = New-Envelope $Last $gone
        $server = $Now ? (New-Envelope $Now $x) : $null
        $history = @($server; if ($IsThere) { $last }).Where{ $_ }
        foreach ($held in $null, $w) {
            # The write of the record was refused, or another value was written past Strongbox after it.
            $item = New-Item -History $history -Server $server -State (New-State $last) -Held $held -Records (New-Record r1 $y $null $last)
            if ($Open) { $item.Conflict = New-Conflict $x @(New-Kept k $z) 'server' 5L }
            $story = Get-Story $item
            $expected = @(if ($held) { $w.Base }; $y.Base; if ($Open) { $z.Base })
            if (-not $Now -and $held) {
                # Past Strongbox where the server has nothing: the newest is in force.
                $story.Item.Conflict.inForce | Should -Be $w.Base
            }
            else {
                $story.Item.Conflict.inForce | Should -Be $y.Base
                $story.Item.Held.Base | Should -Be $y.Base
            }
            Get-KeptBase $story.Item | Should -Be $expected
            [long]$story.Item.State.revision | Should -Be $Now
        }
    }

    It 'is what the device holds, and not the pick, when a rewound item asks again' {
        $lost = New-Envelope 5 $z
        $pick = New-Record r1 $y $z $lost -Pick
        $story = Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $lost @($e1, $lost)) -Held $w -Records $pick)
        $story.Item.Conflict.inForce | Should -Be $w.Base
        $story.Item.Held.Base | Should -Be $w.Base
        Get-KeptBase $story.Item | Should -Contain $y.Base
        $story.Item.State.revision | Should -Be 1
    }

    It 'stays what it was when a rewound item finds what the device holds among the kept values' {
        $lost = New-Envelope 5 $w
        $conflict = New-Conflict $x @((New-Kept new $z), (New-Kept old $w)) new 5L
        $story = Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $lost @($e1, $lost)) -Held $w -Conflict $conflict)
        $story.Item.Conflict.inForce | Should -Be 'new'
        $story.Item.Held.Base | Should -Be $z.Base
    }

    It 'is the content of the server again when the kept value in force closes, though an older one stays open' {
        $pick = New-Envelope 3 $y r9 $w.Base
        $history = $e2, (New-KeptEnvelope $w), $pick
        $story = Get-Story (New-Item -History $history -Server $pick -State (New-State $e2) -Held $w -Conflict (New-Conflict $y @((New-Kept new $w), (New-Kept old $z)) new 2L))
        Get-KeptBase $story.Item | Should -Be $z.Base
        $story.Item.Conflict.inForce | Should -Be 'server'
        $story.Item.Held.Base | Should -Be $y.Base
    }

    It 'is not a pick that has to be asked again' {
        $record = New-Record r1 $z $x $e1 -Pick -Settles $z.Base, $x.Base -AlsoKeep $x, $w
        $story = Get-Story (New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $z -Records $record)
        $story.Names | Should -Be 'plan done'
        Get-KeptBase $story.Item | Should -Be $w.Base, $z.Base
        $story.Item.Conflict.inForce | Should -Be 'server'
        $story.Item.Held.Base | Should -Be $y.Base
    }
}

Describe 'Kept values that close, and those that stay' {
    BeforeAll {
        function New-Settled($Kept, $History, $Mark = 2L, $Settles = $Kept.Base) {
            $pick = New-Envelope 3 $y r9 $Settles
            New-Item -History (@($e2) + @($History) + $pick) -Server $pick -State (New-State $pick) -Held $y -Conflict (New-Conflict $y @(New-Kept k $Kept) 'server' $Mark)
        }
    }

    It 'closes one that equals the content of the server' {
        $story = Get-Story (New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e2) -Held $y -Conflict (New-Conflict $x @(New-Kept k $y) k 1L))
        $story.Item.Conflict | Should -BeNullOrEmpty
    }

    It 'closes one that a pick settled and that the history holds as <Name>' -ForEach @(
        @{ Name = 'an item'; There = { New-Envelope 1 $z } }
        @{ Name = 'an item that does not count'; There = { New-Envelope 1 $z -Counts $false } }
        @{ Name = 'a kept envelope'; There = { New-KeptEnvelope $z } }
        @{ Name = 'a choice of a conflict envelope'; There = { New-ConflictEnvelope $x, $z } }
    ) {
        (Get-Story (New-Settled $z (& $There))).Item.Conflict | Should -BeNullOrEmpty
    }

    It 'leaves one open that the history lacks, and closes a removal without a place there' {
        Get-KeptBase (Get-Story (New-Settled $z @())).Item | Should -Be $z.Base
        (Get-Story (New-Settled $gone @())).Item.Conflict | Should -BeNullOrEmpty
    }

    It 'counts settles only above the mark, only of an item, and only of a revision that counts' {
        $there = New-KeptEnvelope $z
        Get-KeptBase (Get-Story (New-Settled $z $there 3L)).Item | Should -Be $z.Base
        $there.Settles = @($z.Base)
        Get-KeptBase (Get-Story (New-Settled $z $there 2L 'another')).Item | Should -Be $z.Base
        $item = New-Settled $z $there
        $item.History[-1].Counts = $false
        $item.Server = New-Envelope 3 $y r9
        Get-KeptBase (Get-Story $item).Item | Should -Be $z.Base
    }

    It 'closes nothing by picks without a mark, and sets the mark at that comparison' {
        $item = New-Settled $z (New-KeptEnvelope $z) $null
        $story = Get-Story $item
        $story.Names | Should -Be 'plan done'
        Get-KeptBase $story.Item | Should -Be $z.Base
        $story.Item.Conflict.comparedWith | Should -Be 3
        $story.Item.Conflict.kept[0].madeAt | Should -Be 'time'
    }

    It 'closes nothing by picks without a mark on a rewound item either' {
        $lost = New-Envelope 5 $w
        $pick = New-Envelope 2 $y r9 $z.Base
        $item = New-Item -History @($e1, (New-KeptEnvelope $z), $pick) -Server $pick -State (New-State $lost @($e1, $lost)) -Held $y -Conflict (New-Conflict $w @(New-Kept k $z) 'server' $null)
        $story = Get-Story $item
        Get-KeptBase $story.Item | Should -Contain $z.Base
        $story.Item.Conflict.comparedWith | Should -Be 2
        # The record that joins asks for the mark too.
        $item.Records = @(New-Record r1 $y $w $lost)
        Get-KeptBase (Get-Story $item).Item | Should -Contain $z.Base
    }

    It 'counts the highest of several revisions that settle one content' {
        $top = New-Envelope 5 $y r8 $z.Base
        $item = New-Item -History @($e2, (New-KeptEnvelope $z), (New-Envelope 3 $x r9 $z.Base), $top) -Server $top -State (New-State $top) -Held $y -Conflict (New-Conflict $y @(New-Kept k $z) 'server' 4L)
        (Get-Story $item).Item.Conflict | Should -BeNullOrEmpty
    }

    It 'starts the mark at the revision of the server, and at 0 where it has nothing' {
        (Get-Story (New-Item -History @($e2) -Server $e2 -State (New-State $e2) -Held $w)).Item.Conflict.comparedWith | Should -Be 2
        (Get-Story (New-Item -Held $w)).Item.Conflict.comparedWith | Should -Be 0
    }

    It 'starts the mark of a rewound item at the highest revision that both know, also for a conflict that was open' {
        # Seen were 1 and 5. The server went back to 1 and went on with a pick as 2, which settles z.
        $lost = New-Envelope 5 $w
        $pick = New-Envelope 2 $y r9 $z.Base
        $history = $e1, (New-KeptEnvelope $z), $pick
        $state = New-State $lost @($e1, $lost)
        $open = New-Item -History $history -Server $pick -State $state -Held $w -Conflict (New-Conflict $w @(New-Kept k $z) 'server' 5L)
        Get-KeptBase (Get-Story $open).Item | Should -Be $w.Base
        # A pick that the device had seen before the server went back closes nothing now.
        $seen = New-Envelope 1 $y r9 $z.Base
        $old = New-Item -History @($seen, (New-KeptEnvelope $z)) -Server $seen -State (New-State $lost @($seen, $lost)) -Held $w -Conflict (New-Conflict $w @(New-Kept k $z) 'server' 5L)
        Get-KeptBase (Get-Story $old).Item | Should -Contain $z.Base
        # Nothing of what was seen is there: 0.
        $open.History = $history[1, 2]
        $open.State = New-State $lost
        Get-KeptBase (Get-Story $open).Item | Should -Be $w.Base
        # The conflict that opens now.
        $pick.Settles = @($w.Base)
        $story = Get-Story (New-Item -History @($e1, (New-KeptEnvelope $w), $pick) -Server $pick -State $state -Held $w)
        $story.Item.Conflict | Should -BeNullOrEmpty
        $story.Item.Held.Base | Should -Be $y.Base
        $story.Item.State.revision | Should -Be 2
    }

    It 'keeps the side of the server that the history lacks before it is replaced' {
        $e3 = New-Envelope 3 $w
        $conflict = New-Conflict $y @(New-Kept k $z) k 2L
        $story = Get-Story (New-Item -History @($e3) -Server $e3 -State (New-State $e3) -Held $z -Conflict $conflict)
        Get-KeptBase $story.Item | Should -Be $y.Base, $z.Base
        $story.Item.Conflict.kept[0].origin | Should -Be 'server'
        $story.Item.Conflict.inForce | Should -Be 'k'
        $story.Item.Conflict.server.Base | Should -Be $w.Base
        Get-KeptBase (Get-Story (New-Item -History @($e2, $e3) -Server $e3 -State (New-State $e3) -Held $z -Conflict $conflict)).Item | Should -Be $z.Base
        # A removal there holds no value, so nothing of it is kept.
        $conflict = New-Conflict $gone @(New-Kept k $z) k 2L
        Get-KeptBase (Get-Story (New-Item -History @($e3) -Server $e3 -State (New-State $e3) -Held $z -Conflict $conflict)).Item | Should -Be $z.Base
    }

    It 'keeps the last content the device had on a rewound item, and a removal it had seen' {
        $lost = New-Envelope 5 $w
        $story = Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $lost @($e1, $lost)) -Held $w)
        Get-KeptBase $story.Item | Should -Be $w.Base
        $story.Item.Held.Base | Should -Be $w.Base
        $story.Item.State.revision | Should -Be 1
        $end = New-Envelope 5 $gone
        $story = Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $end @($e1, $end)))
        Get-KeptBase $story.Item | Should -Be $gone.Base
        $story.Item.Held | Should -BeNullOrEmpty
    }
}

Describe 'An envelope without a hash' {
    It 'is passed over when it does not open, and else the item waits' {
        $odd = New-Envelope 2 $y -Hash ''
        $odd.EnvelopeHash = $null
        $odd.Opens = $false
        $e3 = New-Envelope 3 $z
        $item = New-Item -History @($e1, $odd, $e3) -Server $e3 -State (New-State $e1) -Held $x
        (Get-Story $item).Item.Held.Base | Should -Be $z.Base
        $odd.Opens = $true
        (Get-StrongboxSyncStep -Item $item).Step | Should -Be 'wait'
    }
}

Describe 'A pick on an item that waited' {
    It 'ends a record that was open when the choices were shown, and leaves one that came later' {
        $answer = New-Envelope 3 $y '' $y.Base, $z.Base
        $records = (New-Record r1 $z $x $e1), (New-Record r2 $w $z $e1 -After r1)
        $item = New-Item -History @($e1, (New-KeptEnvelope $z), $answer) -Server $answer -State (New-State $e1) -Held $w -Records $records
        $item.Answered = [pscustomobject]@{ EnvelopeHash = 'hash-3'; RecordIds = @('r1') }
        $story = Get-Story $item
        $story.Names | Should -Be 'plan done'
        Get-KeptBase $story.Item | Should -Be $w.Base

        $item.Records = @($records[0])
        $item.Held = $z
        $story = Get-Story $item
        $story.Item.Conflict | Should -BeNullOrEmpty
        $story.Item.Held.Base | Should -Be $y.Base
    }

    It 'does not end a record that was <Name>' -ForEach @(
        @{ Name = 'not settled'; Settles = 'other'; Hash = 'hash-3'; Ids = 'r1' }
        @{ Name = 'not open then'; Settles = 'base-z-'; Hash = 'hash-3'; Ids = 'r9' }
        @{ Name = 'settled by an envelope that is not current any more'; Settles = 'base-z-'; Hash = 'hash-2'; Ids = 'r1' }
    ) {
        $answer = New-Envelope 3 $y '' $Settles
        $item = New-Item -History @($e1, $answer) -Server $answer -State (New-State $e1) -Held $z -Records (New-Record r1 $z $x $e1)
        $item.Answered = [pscustomobject]@{ EnvelopeHash = $Hash; RecordIds = @($Ids) }
        Get-KeptBase (Get-Story $item).Item | Should -Be $z.Base
    }

    It 'ends an open pick too, and keeps those of its values that the history lacks' {
        $answer = New-Envelope 3 $y '' $y.Base, $z.Base
        $record = New-Record r1 $z $x $e1 -Pick -Settles $z.Base, $w.Base -AlsoKeep $w
        $item = New-Item -History @($e1, (New-KeptEnvelope $z), $answer) -Server $answer -State (New-State $e1) -Held $z -Records $record
        $item.Answered = [pscustomobject]@{ EnvelopeHash = 'hash-3'; RecordIds = @('r1') }
        $story = Get-Story $item
        $story.Names | Should -Be 'plan done'
        Get-KeptBase $story.Item | Should -Be $w.Base
        $story.Item.Held.Base | Should -Be $y.Base
    }

    It 'keeps a settled content that stands nowhere else' {
        $answer = New-Envelope 3 $y '' $z.Base
        $item = New-Item -History @($e1, $answer) -Server $answer -State (New-State $e1) -Held $y -Records (New-Record r1 $z $x $e1)
        $item.Answered = [pscustomobject]@{ EnvelopeHash = 'hash-3'; RecordIds = @('r1') }
        Get-KeptBase (Get-Story $item).Item | Should -Be $z.Base
    }
}

Describe 'A content without the form' {
    It 'stops every request while it stands in <Name>' -ForEach @(
        @{ Name = 'the vault'; Held = 'big'; Before = 'x'; Content = 'y' }
        @{ Name = 'the before of a record'; Held = 'y'; Before = 'big'; Content = 'y' }
        @{ Name = 'the content of a record'; Held = 'big'; Before = 'x'; Content = 'big' }
    ) {
        $of = @{ big = $big; x = $x; y = $y }
        $item = New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $of[$Held] -Records (New-Record r1 $of[$Content] $of[$Before] $e1)
        $story = Get-Story $item
        $story.Names | Should -Be 'wait'
        $story.Last.Reason | Should -BeLike '*cannot be sent*'
    }

    It 'sends no kept envelope either, and does nothing of what follows it' {
        $item = New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held (New-Content x edited) -Conflict (New-Conflict $x @(New-Kept k $big) 'server' 1L)
        (Get-Story $item).Names | Should -Be 'wait'
    }

    It 'is not among the kept envelopes, and nothing follows, when it is <Name>' -ForEach @(
        @{ Name = 'in the vault, a known value with other notes'; Make = { New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $edited } }
        @{ Name = 'the before of a record that is equal'; Make = { New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $y -Records (New-Record r1 $y $edited $e1) } }
        @{ Name = 'the before of a record that joins'; Make = { New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e2) -Held $z -Conflict (New-Conflict $y @(New-Kept k $w) 'server' 2L) -Records (New-Record r1 $z $edited $e2) } }
        @{ Name = 'the before of a record that conflicts'; Make = { New-Item -History @($e1, $e2) -Server $e2 -State (New-State $e1) -Held $z -Records (New-Record r1 $z $edited $e1) } }
        @{ Name = 'the before of an accepted record'; Make = { New-Item -History @($e1, (New-Envelope 2 $y r1)) -Server (New-Envelope 2 $y r1) -State (New-State $e1) -Held $y -Records (New-Record r1 $y $edited $e1) } }
        @{ Name = 'the content of a settled record'; Make = {
                $answer = New-Envelope 2 $y '' $edited.Base
                $item = New-Item -History @($e1, $answer) -Server $answer -State (New-State $e1) -Held $y -Records (New-Record r1 $edited $x $e1)
                $item.Answered = [pscustomobject]@{ EnvelopeHash = 'hash-2'; RecordIds = @('r1') }
                $item
            }
        }
        @{ Name = 'a value that an accepted pick did not choose'; Make = {
                $record = New-Record r1 $y $x $e1 -Pick -Settles $y.Base, $edited.Base -AlsoKeep $edited
                New-Item -History @($e1, (New-Envelope 2 $y r1)) -Server (New-Envelope 2 $y r1) -State (New-State $e1) -Held $y -Records $record
            }
        }
        @{ Name = 'the side of the server in a conflict'; Make = {
                New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held (New-Content x other) -Conflict (New-Conflict $big @(New-Kept k $z) 'server' 1L)
            }
        }
    ) {
        $edited = New-Content x edited $false
        $story = Get-Story (& $Make)
        $story.Names | Should -Be 'wait'
        $story.Last.Reason | Should -BeLike '*cannot be sent*'
    }

    It 'stops a pick that has it among the values that were not picked' {
        $record = New-Record r1 $y $x $e1 -Pick -Settles $y.Base, $big.Base -AlsoKeep $big
        (Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $y -Records $record)).Names | Should -Be 'wait'
    }

    It 'goes into the conflict when it is written over, and sets and removals still join there' {
        $story = Get-Story (New-Item -History @($e1) -Server $e1 -State (New-State $e1) -Held $big)
        $story.Names | Should -Be 'plan wait'
        Get-KeptBase $story.Item | Should -Be $big.Base
        $story.Item.Conflict.kept[0].content.HasForm | Should -BeFalse
        $item = $story.Item
        $item.Records = @(New-Record r1 $z $x $e1)
        $item.Held = $z
        $story = Get-Story $item
        $story.Names | Should -Be 'plan wait'
        Get-KeptBase $story.Item | Should -Be $z.Base, $big.Base
    }
}

Describe 'Long lists' {
    It 'works out an item with 5,000 envelopes and 1,000 kept values in a few seconds' {
        $history = [Collections.Generic.List[object]]::new()
        foreach ($i in 1..5000) { $history.Add((New-Envelope $i (New-Content "v$i"))) }
        $kept = foreach ($i in 1..1000) { New-Kept "k$i" (New-Content "kept$i") }
        $top = $history[4999]
        $item = New-Item -History $history.ToArray() -Server $top -State (New-State $history[4998]) -Held $x -Conflict (New-Conflict $history[4998].Content $kept 'server' 4999L)
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $step = Get-StrongboxSyncStep -Item $item
        $watch.Stop()
        Write-Host "      $($watch.ElapsedMilliseconds) ms"
        $step.Step | Should -Be 'plan'
        $step.Conflict.After.kept.Count | Should -Be 1001
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 20
        Assert-Carried $item $step
    }
}

Describe 'Test-StrongboxUnfinishedWrite' {
    BeforeAll {
        function New-Half($Value, $Owner, $Purpose, $Days) { [pscustomobject]@{ Value = $Value; Notes = @{ owner = $Owner; purpose = $Purpose; rotationDays = $Days } } }
        $script:none = New-Half $null $null $null $null
        $script:old = New-Half 'one' 'ann' 'mail' 30
        $script:new = New-Half 'two' 'bob' 'post' 90
        function Test-Half($Held, $Content, $Before) { Test-StrongboxUnfinishedWrite -Held $Held -Record ([pscustomobject]@{ content = $Content; before = $Before }) }
    }

    It 'knows a stop after the record, after the value, after the notes of the vault' {
        Test-Half $old $new $old | Should -BeTrue
        Test-Half (New-Half 'two' $null 'mail' 30) $new $old | Should -BeTrue
        Test-Half (New-Half 'two' $null 'mail' $null) $new $old | Should -BeTrue
        Test-Half (New-Half 'two' 'bob' 'mail' 30) $new $old | Should -BeTrue
        Test-Half (New-Half 'two' 'bob' 'mail' '90') $new $old | Should -BeTrue
    }

    It 'knows the same where no value was there before' {
        Test-Half $none $new $none | Should -BeTrue
        Test-Half $null $new $null | Should -BeTrue
        Test-Half (New-Half 'two' $null $null $null) $new $null | Should -BeTrue
        Test-Half (New-Half 'two' 'bob' $null 90) $new $null | Should -BeTrue
        # The entry can have been made before the save.
        Test-Half (New-Half $null $null 'post' 90) $new $null | Should -BeTrue
        Test-Half (New-Half 'two' $null 'post' 90) $new $null | Should -BeTrue
    }

    It 'knows a removal that left the entry' {
        Test-Half (New-Half $null $null 'mail' 30) $none $old | Should -BeTrue
        Test-Half $old $none $old | Should -BeTrue
    }

    It 'says no when the write is finished' {
        Test-Half $new $new $old | Should -BeFalse
        Test-Half $new $new $new | Should -BeFalse
        Test-Half $none $none $old | Should -BeFalse
        Test-Half (New-Half 'two' 'bob' 'post' '90') $new $old | Should -BeFalse
    }

    It 'says no for <Name>' -ForEach @(
        @{ Name = 'another value'; Value = 'three'; Owner = 'ann'; Purpose = 'mail'; Days = 30 }
        @{ Name = 'a value that differs in case'; Value = 'Two'; Owner = 'bob'; Purpose = 'mail'; Days = 30 }
        @{ Name = 'a value that differs in a character without width'; Value = "two$([char]0x200D)"; Owner = 'bob'; Purpose = 'mail'; Days = 30 }
        @{ Name = 'the value before with other notes'; Value = 'one'; Owner = 'eve'; Purpose = 'mail'; Days = 30 }
        @{ Name = 'the value before without its notes'; Value = 'one'; Owner = $null; Purpose = 'mail'; Days = 30 }
        @{ Name = 'the new value with the old owner'; Value = 'two'; Owner = 'ann'; Purpose = 'mail'; Days = 30 }
        @{ Name = 'the new value with another entry'; Value = 'two'; Owner = 'bob'; Purpose = 'else'; Days = 30 }
        @{ Name = 'the new value with other days'; Value = 'two'; Owner = 'bob'; Purpose = 'mail'; Days = 7 }
        @{ Name = 'no value where one belongs'; Value = $null; Owner = $null; Purpose = 'mail'; Days = 30 }
    ) {
        Test-Half (New-Half $Value $Owner $Purpose $Days) $new $old | Should -BeFalse
    }

    It 'says no for a value or another entry after a removal' {
        Test-Half (New-Half 'three' $null $null $null) $none $old | Should -BeFalse
        Test-Half (New-Half $null $null 'else' 30) $none $old | Should -BeFalse
    }

    It 'takes notes in their normal form' {
        $before = [pscustomobject]@{ Value = 'one'; Notes = @{ usedBy = @('a', '', 'b'); status = 'keep'; rotationDays = 90L } }
        $held = [pscustomobject]@{ Value = 'one'; Notes = [pscustomobject]@{ usedBy = 'a', 'b'; purpose = ''; rotationDays = '90' } }
        Test-Half $held $new $before | Should -BeTrue
        $held.Notes.usedBy = 'b', 'a'
        Test-Half $held $new $before | Should -BeFalse
    }
}

Describe 'Get-StrongboxPlanState' {
    BeforeEach {
        $script:vaultOld = @{ value = 'one'; notes = @{ owner = 'ann' } }
        $script:vaultNew = @{ value = 'two'; notes = @{ owner = 'bob' } }
        $script:plan = [pscustomobject]@{
            vaultId = 'vault-1'
            parts   = [pscustomobject]@{
                vault    = @{ before = $vaultOld; after = $vaultNew }
                manifest = @{ before = @{ purpose = 'mail' }; after = @{ purpose = 'post' } }
                conflict = @{ before = $null; after = @{ inForce = 'k'; kept = @(@{ id = 'k'; content = @{ base = 'b' } }) } }
                state    = @{ before = @{ revision = 1; seen = @() }; after = @{ revision = 2L; deleted = $false; seen = @(@{ revision = 2 }) } }
                records  = @(
                    @{ recordId = 'r1'; before = @{ basedOn = 1; basedOnHash = 'h1'; after = $null }; after = $null }
                    @{ recordId = 'r2'; before = @{ basedOn = 1; basedOnHash = 'h1'; after = 'r1' }; after = @{ basedOn = 2; basedOnHash = 'h2'; after = $null } }
                )
            }
        }
        $script:is = [pscustomobject]@{
            vaultId = 'vault-1'; vault = $vaultOld; manifest = @{ purpose = 'mail' }; conflict = $null; state = @{ revision = 1L; seen = @() }
            records = @(@{ recordId = 'r1'; basedOn = 1L; basedOnHash = 'h1'; after = $null }, @{ recordId = 'r2'; basedOn = 1L; basedOnHash = 'h1'; after = 'r1' })
        }
    }

    It 'carries a plan whose parts are as they were, as they become, or some of each' {
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
        $is.vault = $vaultNew
        $is.manifest = @{ purpose = 'post' }
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
        $is.records = @(@{ recordId = 'r2'; basedOn = 2L; basedOnHash = 'h2'; after = $null })
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
        $is.conflict = $plan.parts.conflict.after
        $is.state = ConvertFrom-Json (ConvertTo-Json $plan.parts.state.after -Depth 5)
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
    }

    It 'carries a vault entry written in part' {
        $is.vault = @{ value = 'two'; notes = $null }
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
        $is.vault = $vaultNew
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
        $plan.parts.vault.after = $null
        $plan.parts.manifest.after = $null
        $is.vault = $null
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
        $is.manifest = $null
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
    }

    It 'drops a plan when <Name>' -ForEach @(
        @{ Name = 'the vault holds another value'; Break = { $is.vault = @{ value = 'three'; notes = $null } } }
        @{ Name = 'the vault holds the value with other notes'; Break = { $is.vault = @{ value = 'one'; notes = @{ owner = 'eve' } } } }
        @{ Name = 'the vault holds the new value with other notes'; Break = { $is.vault = @{ value = 'two'; notes = @{ owner = 'eve' } } } }
        @{ Name = 'the vault holds the value before without its notes'; Break = { $is.vault = @{ value = 'one'; notes = $null } } }
        @{ Name = 'the vault holds nothing'; Break = { $is.vault = $null } }
        @{ Name = 'the vault holds a value that differs in case'; Break = { $is.vault = @{ value = 'TWO'; notes = $null } } }
        @{ Name = 'the manifest was edited'; Break = { $is.manifest = @{ purpose = 'else' } } }
        @{ Name = 'the entry is new and the value old'; Break = { $is.manifest = @{ purpose = 'post' } } }
        @{ Name = 'the conflict is another'; Break = { $is.conflict = @{ inForce = 'k'; kept = @(@{ id = 'k'; content = @{ base = 'B' } }) } } }
        @{ Name = 'the last seen is another'; Break = { $is.state = @{ revision = 3 } } }
        @{ Name = 'the last seen is gone'; Break = { $is.state = $null } }
        @{ Name = 'a record is based on something else'; Break = { $is.records[1].basedOnHash = 'h3' } }
        @{ Name = 'a record that stays is gone'; Break = { $is.records = @($is.records[0]) } }
        @{ Name = 'there is a record it does not know'; Break = { $is.records += @{ recordId = 'r3'; basedOn = 0L; basedOnHash = $null; after = $null } } }
        @{ Name = 'it is of another vault'; Break = { $is.vaultId = 'vault-2' } }
        @{ Name = 'it does not write the vault, and notes there are gone'; Break = {
                $plan.parts.vault.after = $vaultOld
                $plan.parts.manifest.after = $plan.parts.manifest.before
                $is.vault = @{ value = 'one'; notes = $null }
            }
        }
    ) {
        . $Break
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'drop'
    }

    It 'takes the state and the conflict as their files hold them' {
        $plan.parts.conflict.before = @{ inForce = 'k'; kept = @(@{ id = 'k'; content = @{ base = 'a' } }) }
        $is.state = @{ itemId = 'item-1'; internalName = 'made.up'; revision = 1; seen = @() }
        $is.conflict = @{ format = 1; itemId = 'item-1'; internalName = 'made.up'; foundAt = 'time'; inForce = 'k'; kept = @(@{ id = 'k'; content = @{ base = 'a' } }) }
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
        # Only at the top, and no other field.
        $is.conflict.kept[0].itemId = 'item-1'
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'drop'
        $is.conflict.kept[0].Remove('itemId')
        $is.conflict.comparedWith = 2
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'drop'
    }

    It 'throws and names <Name> when it is left out' -ForEach @(
        foreach ($name in 'vaultId', 'vault', 'manifest', 'conflict', 'state', 'records') { @{ Name = "Held.$name"; Field = $name; From = { $is } } }
        foreach ($name in 'vaultId', 'parts') { @{ Name = "Plan.$name"; Field = $name; From = { $plan } } }
        foreach ($name in 'vault', 'manifest', 'conflict', 'state', 'records') { @{ Name = "Plan.parts.$name"; Field = $name; From = { $plan.parts } } }
        foreach ($name in 'before', 'after') {
            @{ Name = "Plan.parts.vault.$name"; Field = $name; From = { $plan.parts.vault } }
            @{ Name = "Plan.parts.manifest.$name"; Field = $name; From = { $plan.parts.manifest } }
            @{ Name = "Plan.parts.conflict.$name"; Field = $name; From = { $plan.parts.conflict } }
            @{ Name = "Plan.parts.state.$name"; Field = $name; From = { $plan.parts.state } }
            @{ Name = "Plan.parts.records.$name"; Field = $name; From = { $plan.parts.records[0] } }
        }
        foreach ($name in 'recordId', 'basedOn', 'basedOnHash', 'after') { @{ Name = "Held.records.$name"; Field = $name; From = { $is.records[1] } } }
        foreach ($name in 'value', 'notes') {
            @{ Name = "Held.vault.$name"; Field = $name; From = { $is.vault } }
            @{ Name = "Plan.parts.vault.after.$name"; Field = $name; From = { $plan.parts.vault.after } }
        }
    ) {
        $from = . $From
        if ($from -is [hashtable]) { $from.Remove($Field) } else { $from.PSObject.Properties.Remove($Field) }
        { Get-StrongboxPlanState -Plan $plan -Held $is } | Should -Throw -ErrorId 'StrongboxSyncInputUnfit*' -ExpectedMessage "*$Name*"
    }

    It 'takes no vault ID on both sides for the same one, as on a device that has not joined' {
        $plan.vaultId = $is.vaultId = $null
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'carry'
        $plan.vaultId = 'vault-1'
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'drop'
        $plan.vaultId, $is.vaultId = $null, 'vault-1'
        Get-StrongboxPlanState -Plan $plan -Held $is | Should -Be 'drop'
    }

    It 'throws for records or a list of records that are null' {
        foreach ($none in $null, @($null)) {
            $is.records = $none
            { Get-StrongboxPlanState -Plan $plan -Held $is } | Should -Throw -ErrorId 'StrongboxSyncInputUnfit*' -ExpectedMessage '*Held.records*'
        }
        $is.records = @()
        $plan.parts.records = $null
        { Get-StrongboxPlanState -Plan $plan -Held $is } | Should -Throw -ErrorId 'StrongboxSyncInputUnfit*' -ExpectedMessage '*Plan.parts.records*'
    }
}
