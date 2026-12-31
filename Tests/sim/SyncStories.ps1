# Every place where a run of device A can break off, a save can fall or a write can be refused, for any action. Uses SyncScenarios.ps1.
#
# An action is a state before it, in words, and what A does then. A story runs one action with one thing going wrong and settles the end.

$script:SimSaves = @{
    'nothing' = $null; 'a note' = @{ V = [SyncWorld]::AsIs; O = 'a note'; P = [SyncWorld]::AsIs }
    'a value' = @{ V = 'own'; O = [SyncWorld]::AsIs; P = [SyncWorld]::AsIs }; 'a removal' = [SyncWorld]::Del
}
$script:SimMeanwhile = 'nothing', 'past Strongbox: a value', 'past Strongbox: gone', 'past Strongbox: notes lost', 'back: vault', 'back: state', 'back: records',
    'back: conflicts', 'back: plans', 'back: the server', 'a list is made', 'the plan is damaged', 'a second break'

function junk($World, [string] $Who) { $World.Junk($Who) }

function Set-SyncState {
    # Words for the state before an action: "B N" saves and syncs, "A- S" saves only, DEL removes, "A! W" writes past Strongbox, "A/record S" breaks off.
    param($World, [string[]] $Words)
    $one, $two, $three = $World.Devices
    $snap = $null
    foreach ($word in $Words) {
        $who, $what = "$word ".Split(' ')[0, 1]
        $device = @{ A = $one; B = $two; C = $three }["$($who[0])"]
        $how = $who.Substring(1)
        if ($word -ceq 'snap') { $snap = $World.Server.Copy() }
        elseif ($word -ceq 'restore') { $World.RestoreServer($snap) }
        elseif ($word -ceq 'junk') { junk $World $World.Steal($three); $null = $World.Sync($one) }
        elseif ($what -ceq 'sync') { $null = $World.Sync($device) }
        elseif ($what -clike 'pick*') { need $World.Pick($device, 'a', "$($what[4])", ($what.Substring(5) -ceq '-' ? 'DEL' : $what.Substring(5))) 'no pick' }
        elseif ($what -ceq 'leaves') { $null = $World.Leave($device) }
        elseif ($what -ceq 'joins') { need $World.Join($device, $two, $false) 'no join' }
        elseif ($how -ceq '!') {
            if ($what -ceq 'gone') { $device.Vault.Remove('a') }
            elseif ($what -ceq 'bare') { $device.Vault.a = [pscustomobject]@{ value = $device.Vault.a.value; notes = [pscustomobject]@{ owner = $null } } }
            elseif ($what -ceq 'entry') { $device.Manifest.a = [pscustomobject]@{ purpose = 'edited' } }
            else { $device.Vault.a = [pscustomobject]@{ value = $what; notes = [pscustomobject]@{ owner = $null } } }
        }
        else {
            $spec = $what -ceq 'DEL' ? [SyncWorld]::Del : $what.EndsWith('+') ? (V $what o2 "p-$what") : (K $what)
            $null = $World.Change($device, 'a', $spec, @{ Stop = $how.StartsWith('/') ? $how.Substring(1) : '' })
            if (-not $how) { $null = $World.Sync($device) }
        }
    }
}

function Get-SyncAction {
    # The actions by name, each with Words, First (whether a value is on all three devices first), Act and With.
    $all = [ordered]@{}
    $sync = { param($World) $null = $World.Sync($World.Devices[0]) }
    $table = [ordered]@{
        'take a value' = 'B N'; 'take a value with other notes' = 'B N+'; 'take a removal' = 'B DEL'; 'take after two revisions' = 'B N', 'B N2'
        'take, and the notes were lost' = 'A! bare', 'B N'; 'take, and the entry was edited' = 'A! entry', 'B N'
        'take, and a value was written past Strongbox' = 'A! W', 'B N'; 'take a removal, and a value was written past Strongbox' = 'A! W', 'B DEL'
        'take, and the item vanished' = 'A! gone', 'B N'; 'send a value' = 'A- S'; 'send other notes' = 'A- S+'; 'send a removal' = 'A- DEL'
        'send two values' = 'A- S', 'A- S2'; 'send a value and a removal' = 'A- S', 'A- DEL'; 'send a value that broke off after its record' = 'A/record S+'
        'send a value that broke off after the value' = 'A/value S+'; 'send a value that broke off after the notes' = 'A/notes S+'
        'send a removal that broke off after its record' = 'A/record DEL'; 'send a removal that broke off after the value' = 'A/value DEL'
        'send two, the second broke off' = 'A- S', 'A/record S2'; 'send over a value written past Strongbox' = 'A! W', 'A- S'
        'send over lost notes' = 'A! bare', 'A- S'; 'send, and then a value is written past Strongbox' = 'A- S', 'A! W'
        'equal' = 'B S', 'A- S'; 'equal removal' = 'B DEL', 'A- DEL'; 'equal, then another record' = 'B S', 'A- S', 'A- S2'
        'conflict' = 'B N', 'A- S'; 'conflict with a removal' = 'B DEL', 'A- S'; 'conflict of a removal' = 'B N', 'A- DEL'
        'conflict of a save that broke off' = 'B N', 'A/record S+'; 'conflict of two records' = 'B N', 'A- S', 'A- S2'
        'conflict over a value written past Strongbox' = 'A! W', 'B N', 'A- S'
        'rewound' = 'snap', 'A K', 'B sync', 'restore'; 'rewound, a newer value' = 'snap', 'A K', 'B sync', 'restore', 'C N'
        'rewound, the same content' = 'snap', 'A K', 'restore', 'C sync', 'C K'; 'rewound, a removal was seen' = 'snap', 'A DEL', 'restore'
        'rewound to a removal' = 'B DEL', 'snap', 'A K', 'restore'; 'rewound, with a record' = 'snap', 'A K', 'restore', 'A- S'
        'rewound, with a record of a removal' = 'snap', 'A K', 'restore', 'A- DEL'
        'rewound, with a record that broke off' = 'snap', 'A K', 'restore', 'C N', 'A/record S+'
        "rewound, picked: the server's" = 'snap', 'A K', 'B sync', 'restore', 'C N', 'B sync', 'B pick1N'
        'rewound, picked: the kept one' = 'snap', 'A K', 'B sync', 'restore', 'C N', 'B sync', 'B pick1K'
        'rewound, picked, changed again' = 'snap', 'A K', 'B sync', 'restore', 'C N', 'B sync', 'B pick1N', 'B M'
        'rewound, picked, notes lost' = 'snap', 'A K', 'B sync', 'restore', 'C N', 'B sync', 'B pick1N', 'A! bare'
        'rewound, picked, a value written past Strongbox' = 'snap', 'A K', 'B sync', 'restore', 'C N', 'B sync', 'B pick1N', 'A! W'
        'rewound under an open conflict' = 'B N', 'snap', 'B N2', 'A S', 'restore'
        "closes: the server's was picked" = 'B N', 'A S', 'B pick0N'; 'closes: the kept one was picked' = 'B N', 'A S', 'B pick0S'
        'closes: picked and changed again' = 'B N', 'A S', 'B pick0N', 'B M'; 'closes: saved the same' = 'B N', 'A S', 'B S'
        'closes: a kept removal' = 'B N', 'A DEL', 'B pick0N'; 'closes: a removal was picked' = 'B DEL', 'A S', 'B pick0-'
        'stays open, the server moves on' = 'B N', 'A S', 'B M'; 'one of two closes' = 'B N', 'A S', 'B pick0N', 'A! W'
        'a save joins' = 'B N', 'A S', 'A- T'; 'a removal joins' = 'B N', 'A S', 'A- DEL'; 'a save joins while a pick closes' = 'B N', 'A S', 'A- T', 'B pick0N'
        'a value written past Strongbox' = 'A! W'; 'notes lost' = 'A! bare'; 'an entry edited' = 'A! entry'; 'an item vanished' = 'A! gone'
        'a removed item is there again' = 'A DEL', 'A! x'
        'joining, the same' = 'A leaves', 'A joins'; 'joining, another value' = 'A leaves', 'A! W', 'B N', 'A joins'; 'joining, a removal' = 'A leaves', 'B DEL', 'A joins'
        'joining with an open conflict' = 'B N', 'A S', 'A leaves', 'A joins'; 'joining with a record' = 'A- S', 'A leaves', 'A joins'
    }
    foreach ($name in $table.Keys) { $all[$name] = @{ Words = $table[$name]; First = $true; Act = $sync; With = @() } }
    $all['a pick is refused'] = @{ Words = 'B N', 'A S', 'refused'; First = $true; Act = $sync; With = @() }
    $table = [ordered]@{
        'nothing there, a new value' = 'A- S'; 'nothing there, written past Strongbox' = 'A! W'; 'nothing there, a new value from another' = 'B N'
        'one name made twice' = 'B N', 'A- S'; 'nothing left on the server' = 'snap', 'A K', 'restore'; 'nothing left, with a record' = 'snap', 'A K', 'restore', 'A- S'
        'nothing left, a removal was seen' = 'snap', 'A K', 'A DEL', 'restore'; 'nothing left, notes lost' = 'snap', 'A K', 'restore', 'A! bare'
    }
    foreach ($name in $table.Keys) { $all[$name] = @{ Words = $table[$name]; First = $false; Act = $sync; With = @() } }

    $pick = { param($World, $Slot, $Value) $null = $World.Pick($World.Devices[0], 'a', $Slot, { param($Values) [Math]::Max(0, [Array]::IndexOf([string[]]$Values, $Value)) }) }
    foreach ($value in 'N', 'S') {
        $which = @{ N = "the server's"; S = 'the kept one' }[$value]
        $all["a pick in its own conflict: $which"] = @{ Words = 'B N', 'A S'; First = $true; Act = $pick; With = '0', $value }
        $all["a pick in the conflict of another: $which"] = @{ Words = 'A N', 'B S', 'A! W'; First = $true; Act = $pick; With = '1', $value }
    }
    $answer = {
        param($World, $Choice)
        $one = $World.Devices[0]
        $World.Answer($one, 'a', ($null -ne $World.Server.Items.a -and $null -ne $one.State -and $World.IsTrustable($one) -and $World.Choices($one, 'a').Count -gt $Choice ? $Choice : 0))
    }
    $table = [ordered]@{
        'own value' = , 'junk'; 'with an unread value' = 'B N', 'junk'; 'with a record' = 'A- S', 'junk'; 'with a removal and a record' = 'A- DEL', 'A- S', 'junk'
        'with an open conflict' = 'B N', 'A S', 'junk'; 'own value written past Strongbox' = 'A! W', 'junk'
    }
    foreach ($name in $table.Keys) { foreach ($choice in 0, 1) { $all["a pick on an item that waits, $name, choice $choice"] = @{ Words = $table[$name]; First = $true; Act = $answer; With = , $choice } } }
    $leave = { param($World) $one, $two, $null = $World.Devices; $null = $World.Leave($one); need $World.Join($one, $two, $false) 'no join'; $null = $World.Sync($one) }
    $table = [ordered]@{
        'a value' = @(); 'a record' = 'A- S'; 'a conflict' = 'B N', 'A S'; 'a conflict and a record' = 'B N', 'A S', 'A- T'
        "a conflict, the server's removal" = 'B DEL', 'A S'; 'a value it had not taken' = 'B N'
    }
    foreach ($name in $table.Keys) { $all["leaving and joining with $name"] = @{ Words = $table[$name]; First = $true; Act = $leave; With = @() } }
    $discard = { param($World) $null = $World.Discard($World.Devices[0], 'a'); $null = $World.Sync($World.Devices[0]) }
    $table = [ordered]@{ 'in the vault' = 'A! BIG'; 'in a conflict' = 'A! BIG', 'A sync'; 'before a record' = 'A! BIG', 'A- S'; 'in a conflict, with a record' = 'A! BIG', 'A sync', 'A- S' }
    foreach ($name in $table.Keys) { $all["discarding a large content $name"] = @{ Words = $table[$name]; First = $true; Act = $discard; With = @() } }
    $all['bringing an earlier value back'] = @{ Words = 'B N', 'A sync'; First = $true; With = @(); Act = { param($World) $null = $World.BringBack($World.Devices[0], 'a', $World.Content('x', 'o', 'p')) } }
    $all['setting aside'] = @{ Words = , 'junk'; First = $false; With = @(); Act = { param($World) $null = $World.SetAside($World.Devices[0], 'a') } }
    $page = { param($World, $Save) $made = $World.Page($World.Devices[0], 'a', $SimSaves[$Save], ''); $null = $World.Sync($World.Devices[0]); $null -ne $made }
    $table = [ordered]@{
        'a value' = @(); 'a value that another replaced' = 'B N'; 'an open conflict' = 'B N', 'A S'; 'a record' = 'A- S'; 'a value written past Strongbox' = 'A! W'
        'an item that waits' = , 'junk'; 'a record that broke off' = 'A/value S+'
    }
    foreach ($name in $table.Keys) { foreach ($save in 'a note', 'a value', 'a removal') { $all["$save made on a page that shows $name"] = @{ Words = $table[$name]; First = $true; Act = $page; With = , $save } } }
    $all
}

function New-SyncReady($Action) {
    # The world before an action, for as many stories as there are.
    $new = New-SyncWorld
    $one, $two, $null = $new.Devices
    if ($Action.First) { $null = $new.Change($one, 'a', (V x o p)) }
    $new.SyncAll()
    Set-SyncState $new @($Action.Words | Where-Object { $_ -cne 'refused' })
    if ($Action.Words -ccontains 'refused') {
        $bases = $new.Server.Conflicts['a|0']
        $base = $new.Content('S', 'o', 'p')
        $null = $new.Change($one, 'a', $base, @{ Settles = $bases; Also = @($bases -cne $base); IsPick = $true })
        save $new $two a Z
    }
    $new
}

$script:SimGaps = [ordered]@{
    # What can happen between showing and deciding, without the device breaking off.
    'a run brings a value' = { param($World, $One, $Two) $null = $World.Change($Two, 'a', (V M o3 p3)); run $World $Two, $One }
    'a run brings a removal' = { param($World, $One, $Two) drop $World $Two a; run $World $Two, $One }
    'a run brings a value, its plan broke off' = { param($World, $One, $Two) $null = $World.Change($Two, 'a', (V M o3 p3)); Stop-SyncRunAt $World 'plan written' }
    'a run brings a value, it broke off before the last seen' = { param($World, $One, $Two) $null = $World.Change($Two, 'a', (V M o3 p3)); Stop-SyncRunAt $World 'in the plan: conflict' }
    'a run brings a value, it broke off in the vault' = { param($World, $One, $Two) $null = $World.Change($Two, 'a', (V M o3 p3)); Stop-SyncRunAt $World 'in the plan: value' }
    'a run brings a removal, its plan broke off' = { param($World, $One, $Two) drop $World $Two a; Stop-SyncRunAt $World 'plan written' }
    'another device saves' = { param($World, $One, $Two) save $World $Two a M }
    'a value is saved here' = { param($World, $One) $null = $World.Change($One, 'a', (K T)) }
    'a value is saved here and sent' = { param($World, $One) save $World $One a T }
    'it is removed here' = { param($World, $One) drop $World $One a }
    'it is picked elsewhere' = { param($World, $One, $Two) $there = $World.Server.Conflicts['a|0']; if ($there) { $null = $World.Pick($Two, 'a', '0', $there.Count - 1) }; $null = $World.Sync($One) }
    'past Strongbox: a value' = { param($World, $One) $World.WriteVault($One, 'a', 'W2', $null) }
    'past Strongbox: gone' = { param($World, $One) $World.WriteVault($One, 'a', $null, $null) }
    'past Strongbox: a large value' = { param($World, $One) $World.WriteVault($One, 'a', 'BIG9', $null) }
    'another envelope that does not open' = { param($World, $One, $Two, $Three) if ($World.Ghosts.Count) { junk $World $Three.Id } }
    'it is sent, and the first value is put back elsewhere' = { param($World, $One, $Two) run $World $One, $Two; $null = $World.Change($Two, 'a', (V x o p)); run $World $Two, $One }
    'the first value is saved here again' = { param($World, $One) $null = $World.Change($One, 'a', (V x o p)) }
    'it leaves' = { param($World, $One) $null = $World.Leave($One) }
    'it leaves and joins' = { param($World, $One, $Two) $null = $World.Leave($One); $null = $World.Join($One, $Two, $false); $null = $World.Sync($One) }
}
function Stop-SyncRunAt($World, [string] $Where) {
    # B sends what it has, and the process of A dies at this place of the run that brings it.
    $null = $World.Sync($World.Devices[1])
    $mem.DieAt = $Where
    $World.Hook = { param($d, $n, $what) if ($d.I -eq 0 -and $n -ceq 'a' -and $what -ceq $mem.DieAt) { throw [SimDead]::new('') } }
    $World.SyncUntilDead($World.Devices[0])
    $World.Hook = $null
}

function Test-SyncOthers($World, [bool] $IsLeaving) {
    # While something of item a is refused: does item b go on, a list, leaving and joining? Returns what does not.
    $one, $two, $null = $World.Devices
    if ($null -eq $one.State -or $one.Revoked) { return }
    $null = $World.Change($one, 'b', (V b1))
    run $World $one, $two
    if ((holds $World $two b) -cne 'b1') { return 'one item holds up another' }
    if (-not $World.MakeList($one)) { return 'one item holds up a list' }
    if (-not $IsLeaving) { return }
    if (-not $World.Leave($one)) { return 'one item holds up leaving' }
    if (-not $World.Join($one, $two, $false)) { return 'one item holds up joining' }
    $null = $World.Sync($one)
    $null = $World.Change($one, 'b', (V b2))
    run $World $one, $two
    if ((holds $World $two b) -cne 'b2') { 'one item holds up another after joining' }
}

function Get-SyncStoryEnd($World, $Wrong) {
    $World.SyncAll()
    $end = "$(values $World) | $(conflicts $World) | $(foreach ($device in $World.Devices) { (@($device.Conflicts.a.kept.content.Base | Where-Object { $_ }) | ForEach-Object { $World.Show($_) } | Sort-Object) -join ' '; '/' })"
    try { $last = $World.Verdict() } catch [SimLoop] { $last = "goes round: $($_.Exception.Message)" }
    @{ End = $end; Wrong = "$($Wrong ? $Wrong : $World.Fault() ? $World.Fault() : $last)" }
}

function Invoke-SyncStory {
    # At place At the run breaks off (break), a save falls (save) or a writer past Strongbox comes (past). With gap, Then happens after a showing. With
    # once, each or all a write of item a is refused: once, each of its kind from then on, or all from then on. Returns nothing when there is no
    # such place, else its name, what is wrong, and the end.
    param($Ready, $Action, [int] $At, [string] $How, [string] $Save = 'nothing', [string] $Then = 'nothing', [int] $Second = 0)
    $new = $Ready.Copy($At + 1)
    $one, $two, $three = $new.Devices
    $mem.Hit = ''; $mem.Count = 0; $mem.At = $At; $mem.How = $How; $mem.Save = $Save; $mem.Then = $Then; $mem.World = $new
    $given = $Action.With

    if ($How -cin 'once', 'each', 'all') {
        $new.Wall = {
            param($d, $n, $what)
            if ($d.I -or $n -cne 'a') { return $false }
            if ($mem.Hit) { return $mem.How -ceq 'all' -or ($mem.How -ceq 'each' -and $what -ceq $mem.Hit) }
            $mem.Count++
            if ($mem.Count -le $mem.At) { return $false }
            $mem.Hit = $what
            $true
        }
        try { $null = & $Action.Act $new @given } catch [SimStop] { $null = $_ } catch [SimDead] { $null = $_ } catch [SimRefused] { $null = $_ }
        if (-not $mem.Hit) { return }
        $where = $mem.Hit
        if ($Then.StartsWith('past')) { $new.WriteVault($one, 'a', 'W2', $null) } elseif ($Then -ceq 'back: the server') { $new.RestoreServer($Ready.Server) }
        if ($SimSaves[$Save]) { $null = $new.Change($one, 'a', $SimSaves[$Save]) }
        $wrong = if ($How -cne 'once') { Test-SyncOthers $new ($Then -ceq 'a list is made') }
        $new.Wall = $null
        $end = Get-SyncStoryEnd $new $wrong
        return [pscustomobject]@{ Where = $where; Wrong = $end.Wrong; End = $end.End }
    }

    $new.Hook = $At -lt 0 ? $null : {
        param($d, $n, $what, $locked)
        if ($d.I -or $n -cne 'a' -or ($mem.How -ceq 'gap' -and $what -cne 'shown')) { return }
        $mem.Count++
        if ($mem.Count -le $mem.At) { return }
        $mem.World.Hook = $null
        $mem.Hit = $what
        switch ($mem.How) {
            'break' { throw [SimDead]::new('') }
            'past' {
                $was = $mem.World.OnDevices()
                $mem.World.WriteVault($d, 'a', 'W2', $null)
                foreach ($lost in $mem.World.GoneSince($was)) { $null = $mem.World.Allowed.Add($lost) }
            }
            'gap' { $all = $mem.World.Devices; $null = & $SimGaps[$mem.Then] $mem.World @all }
            'save' { if ($locked) { $mem.Hit = 'locked' } else { $null = $mem.World.Change($d, 'a', $SimSaves[$mem.Save]) } }
        }
    }
    try { $null = & $Action.Act $new @given } catch [SimStop] { $null = $_ } catch [SimDead] { $one.Busy = $false }
    $new.Hook = $null
    if ($At -ge 0 -and -not $mem.Hit) { return }
    $where = $mem.Hit
    if ($where -ceq 'locked') { return [pscustomobject]@{ Where = $where; Wrong = ''; End = '' } }
    $wrong = $null
    if ($How -cin 'gap', 'past') { if ($How -ceq 'gap') { $Then = 'nothing' }; if ($SimSaves[$Save]) { $null = $new.Change($one, 'a', $SimSaves[$Save]) } }
    $isAgain = $false
    switch ($Then) {
        'nothing' { $isAgain = $true }
        'the plan is damaged' { foreach ($plan in $one.Plans.Values) { $plan.IsDamaged = $true }; $wrong = Test-SyncOthers $new $false }
        'past Strongbox: a value' { $new.WriteVault($one, 'a', 'W2', $null) }
        'past Strongbox: gone' { $new.WriteVault($one, 'a', $null, $null) }
        'past Strongbox: notes lost' { if ($one.Vault.a) { $new.WriteVault($one, 'a', $one.Vault.a.value, $null) } }
        'back: the server' { $new.RestoreServer($Ready.Server) }
        'a list is made' { $null = $new.MakeList($one) }
        'a second break' {
            $isAgain = $true
            $mem.Late = $Second
            $new.Hook = { param($d, $n) if ($d.I -eq 0 -and $n -ceq 'a') { if ($mem.Late -eq 0) { $mem.World.Hook = $null; throw [SimDead]::new('') }; $mem.Late-- } }
            $new.SyncUntilDead($one)
            $isThere = $null -eq $new.Hook
            $new.Hook = $null
            if (-not $isThere -and $mem.Late -gt 0) { return }
        }
        default {
            $new.RestoreParts($one, @($Then.Substring(6)), $Ready.Devices[0])
            if ($Then -cne 'back: plans') { $null = $new.Mixed.Add('0|a') }
        }
    }
    if ($How -ceq 'break') {
        if ($SimSaves[$Save]) { $null = $new.Change($one, 'a', $SimSaves[$Save]) }
        elseif ($isAgain -and (& $Action.Act $new @given) -contains $false) { $null = & $Action.Act $new @given }    # the person does it again, and once more when it is shown anew
    }
    $end = Get-SyncStoryEnd $new $wrong
    [pscustomobject]@{ Where = $where; Wrong = $end.Wrong; End = $end.End }
}

function atplaces([string] $Name, [string] $Where, [string] $Save, [string] $Then, [string] $How = 'break') {
    # All places of this name, or all there are. Each has to end well.
    $action = (Get-SyncAction)[$Name]
    $ready = New-SyncReady $action
    $hits = 0
    for ($at = 0; $true; $at++) {
        if ($Where -and $How -ceq 'break') {
            $look = Get-SyncPlace $ready $action $at
            if (-not $look) { break }
            if ($look -cne $Where) { continue }
        }
        $story = Invoke-SyncStory $ready $action $at $How $Save $Then
        if (-not $story) { break }
        if ($Where -and $story.Where -cne $Where) { continue }
        $hits++
        need (-not $story.Wrong) "$($story.Where): $($story.Wrong)"
        if ($How -ceq 'gap') { break }
    }
    need $hits 'the scenario'
}
function Get-SyncPlace($Ready, $Action, [int] $At) {
    # The name of the place alone.
    $new = $Ready.Copy($At + 1)
    $mem.Hit = ''; $mem.Count = 0; $mem.At = $At
    $new.Hook = { param($d, $n, $what) if ($d.I -eq 0 -and $n -ceq 'a') { $mem.Count++; if ($mem.Count -gt $mem.At) { $mem.Hit = $what; throw [SimDead]::new('') } } }
    $given = $Action.With
    try { $null = & $Action.Act $new @given } catch [SimStop] { $null = $_ } catch [SimDead] { $null = $_ }
    $mem.Hit
}
