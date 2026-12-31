# The fixed scenarios of the owner model: the owner key, the list, stolen devices, a dishonest server, room, plans and what a person was shown.
# Get-SyncScenario in SyncScenarios.ps1 dot-sources the function, which adds them to its list. SyncStories.ps1 has the places of a break.

function twin($Me, $World) { $copy = $Me.PSObject.Copy(); $copy.deviceId = $World.NewId(); $copy }          # one join signed again: the same keys, another ID
function breakfile($World, $List, $Device) {
    foreach ($member in $List.Content.members) { if ($member.deviceId -ceq $Device.Id) { $World.Files.Remove($member.keys) } }
}
function putback($World, $Server, $Device, $Copy) {
    # The server and the state of a device go back, the keys of the device do not.
    $World.Server.TakeListOf($Server)
    $World.StatePutBack($Device, $Copy)
}
function kepthas($Device, [string] $Base) { @($Device.Conflicts.a.kept.content.Base) -ccontains $Base }
function newcomer($World, $By, $Device, [string] $Ask, [string] $What) {
    # The device is replaced by a new one, which must be asked about the items in Ask only.
    rejoin $World $Device $By
    clears $Device
    $null = $World.Sync($Device)
    $got = @(foreach ($one in $World.Waiting()) { if ([object]::ReferenceEquals($one[0], $Device)) { $one[1] } }) -join ' '
    need ($got -ceq $Ask) "$($What): asked about '$got'"
    sound $World
}
function stolenlater($World, $By, $Device, $Other) { gone $World $By $World.Steal($Device); $null = $World.Sync($Other) }
function listback([bool] $IsAlone) {
    # C came, was stolen and removed since the backup of the server and of A's list. A still has the keys of both lists, so the next version is an
    # epoch that it has already.
    $new = New-SyncWorld
    $one, $two, $three = $new.Devices
    $null = $new.Leave($three)
    need $new.Remove($one, @($three.Id)) 'no list'
    $new.SyncAll(); save $new $one a x; $new.SyncAll()
    $server = $new.Server.Copy()
    $copy = $one.Copy()
    need $new.Join($three, $one, $false) 'no join'
    gone $new $one $new.Steal($three)
    putback $new $server $one $copy
    if ($IsAlone) { $null = $new.Steal($two) }
    $new, $one, $two
}

function Add-OwnerScenario {
    scenario 'a list that a thief signed, shown to a device' @() {
        $s, $A, $B, $g = cutoff
        $list = $s.Server.List
        $s.TellLie($s.FalseList($list, $list.Version + 1, $s.Devices[2].Me), @(0, 1), @{})
        $null = $s.Sync($A); $s.Lie = $null
        goon $s $A $B
    }
    scenario 'a list that a thief signed, sent to the server' @() {
        $s, $A, $B, $g = cutoff
        $list = $s.Server.List
        $null = $s.PutList($s.FalseList($list, $list.Version + 1, $s.Devices[2].Me), '', $null, 'away')
        need (-not $s.Token($g)) 'a stolen device let itself in'
    }
    scenario 'an old list shown again' @() {
        $s, $A, $B, $g = cutoff
        $s.TellLie($s.Lists[-2], @(0, 1), @{ Drops = $true })
        $null = $s.Change($B, 'a', (V z)); run $s $B, $A; $s.Lie = $null
        sound $s
        need (-not $s.GhostKeys($g).Contains($s.Server.Items.a.Key)) 'sealed with a key of the removed device'
    }
    scenario 'an old list brought by a removed device' @() {
        $s, $A, $B, $g = cutoff
        $null = $s.PutList($s.Lists[-2], '', $null, 'away')
        need (-not $s.Token($g)) 'a removed device let itself in with an old list'
    }
    scenario 'a restored server and a removed device' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $old = $s.Server.Copy()
        $g = $s.Steal($C); gone $s $A $g; run $s $B
        $s.Server.TakeListOf($old)
        need $s.Token($g) 'the scenario'
        run $s $B
        need (-not $s.Token($g)) 'the restored server lets the removed device in'
        goon $s $A $B
    }
    scenario 'a restored server and a device added since' @() {
        $s, $A, $B, $C = world
        $old = $s.Server.Copy()
        rejoin $s $C $A
        $s.Server.TakeListOf($old)
        $id = $C.Id
        need ($s.Sync($C) -and $C.Id -ceq $id -and -not $C.Revoked) 'a device that was added since has to join again'
    }
    scenario 'two lists of one version' @() {
        $s, $A, $B, $C = world
        $old = $s.Server.Copy()
        need $s.MakeList($A) 'no list'
        $s.Server.TakeListOf($old)
        need $s.MakeList($B) 'no list'
        $s.SyncAll(); $s.SyncAll()
        need (@($s.Devices.List.Hash | Select-Object -Unique).Count -eq 1) 'two lists at the end'
    }
    scenario 'a higher list that has forgotten a removal: values' @() {
        $s, $A, $B, $g = forkworld
        run $s $A
        $null = $s.Store('a', $s.Forged('a', $g, @{}), $true)
        run $s $A
        sound $s
        need ((holds $s $A) -ceq 'y') 'took a value of a device that this one removed'
    }
    scenario 'a higher list that has forgotten a removal: made whole' @() {
        $s, $A, $B, $g = forkworld
        run $s $A
        need (-not $s.Token($g)) 'the removed device can use its token'
        need $s.Lacks($A) 'nobody is told'
        need $s.MakeList($A) 'no list'
        run $s $B, $A, $B
        need $B.Keys.KnownSet[$g].former 'the others do not hear of the removal'
        need ($s.Server.List.Hash -ceq $A.List.Hash -and $A.List.Hash -ceq $B.List.Hash) 'two lists'
        goon $s $A $B
        foreach ($envelope in $s.Server.History.a.Entries) { need $s.CanOpen($B, $envelope) 'a value sealed with a key of the other list does not open' }
        need (-not $s.Lacks($A) -and -not $s.Lacks($B)) 'asked for ever'
    }
    scenario "a server and a device's state restored, its keys not" @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $old = $s.Server.Copy(); $copy = $A.Copy()
        $g = $s.Steal($C); gone $s $B $g; run $s $A
        putback $s $old $A $copy
        $null = $s.MakeList($A); run $s $B, $A
        sound $s
        need (-not $s.GhostKeys($g).Contains($B.List.Key)) 'the removed device got the newer key'
        need $s.MakeList($A) 'no list'
        goon $s $A $B
    }
    scenario "a server and a device's state restored to before a device came that is removed since" @() {
        $s, $A, $B, $C = world
        $null = $s.Leave($C); need $s.Remove($A, @($C.Id)) 'no list'; $s.SyncAll(); save $s $A a x
        $old = $s.Server.Copy(); $copy = $A.Copy()
        need $s.Join($C, $A, $false) 'no join'
        $g = $s.Steal($C); gone $s $A $g
        putback $s $old $A $copy
        save $s $A a y
        sound $s
        need $s.Lacks($A) 'nobody is told'
        need $s.MakeList($A) 'no list'
        goon $s $A $B
    }
    scenario 'two devices make a list at once' @() {
        $s, $A, $B, $C = world
        $g = $s.Steal($C)
        $s.Hook = {
            param($d, $n, $what)
            if ($what -cne 'before a list is signed' -or $d.I -ne 1) { return }
            $s.Hook = $null
            $s.WantHash = '0'; gone $s $A $g; $s.WantHash = 'f'
        }
        $made = $s.MakeList($B)
        need ($made -and -not $s.Server.List.Members.Contains($g)) 'a removal was undone on an honest server'
    }
    scenario 'a key of a list that the server lost' @() {
        $s, $A, $B, $C = world
        $old = $s.Server.Copy()
        need $s.MakeList($A) 'no list'
        save $s $A a x
        $s.Server.TakeListOf($old)
        need ($s.MakeList($B) -and $s.MakeList($B)) 'no list'
        run $s $A, $B
        need (-not $s.CanOpen($B, $s.Server.Items.a)) 'the scenario'
        need $s.Lacks($A) 'nobody is told'
        $null = $s.MakeList($A); run $s $B
        need ((holds $s $B) -ceq 'x') 'it does not open'
    }
    scenario 'a value that an earlier list vouched for' @() {
        # B makes the next list without having read the item that A vouched for.
        $s, $A, $B, $C = world
        save $s $C a x; run $s $A
        gone $s $A $s.Steal($C)
        rejoin $s $C $B
        run $s $C
        $seen = @($s.StateOf($C, 'a').seen)
        need (-not (waiting $s) -and $seen.Count -and $s.Value($seen[-1].base) -ceq 'x') 'a new device is asked about a value that was vouched for'
    }
    scenario 'a new device after a removal' @() {
        $s, $A, $B, $C = world
        save $s $C a x; $s.SyncAll()
        gone $s $A $s.Steal($C)
        rejoin $s $C $B
        run $s $C, $C
        need ((calm $s) -and (holds $s $C) -ceq 'x') 'a new device is asked about a value that was vouched for'
    }
    scenario 'a value that only one device had read' @() {
        # B took a value of C that A, which removes C, never had.
        $s, $A, $B, $C = world
        save $s $C a x; run $s $B
        gone $s $A $s.Steal($C)
        run $s $B, $A
        need ((waiting $s) -ceq '0a') 'who is asked'
        need (answer $s $A 1) 'no choice'
        run $s $B, $A
        need ((calm $s) -and (holds $s $A) -ceq 'x' -and (holds $s $B) -ceq 'x') 'the pick did not arrive'
    }
    foreach ($one in @(1, 'taken', 'x'), @(0, 'removed', $null)) {
        scenario "a value only the former member had, $($one[1])" @($one[0], $one[2]) {
            param($Choice, $Want)
            $s, $A, $B, $C = world
            save $s $C a x
            gone $s $A $s.Steal($C)
            run $s $A, $B
            need ($s.Waiting().Count -eq 2) 'not shown'
            need (answer $s $B $Choice) 'no choice'
            run $s $A, $B
            need ((calm $s) -and (holds $s $A) -ceq $Want -and (holds $s $B) -ceq $Want) 'the pick did not arrive'
        }
    }
    foreach ($one in @('set', 'z'), @('removal', $null)) {
        scenario "an open $($one[0]) on a value of the removed device" @($one[1], $null) {
            param($Want)
            $s, $A, $B, $C = world
            save $s $C a x; $s.SyncAll()
            $null = $s.Change($B, 'a', ($Want ? (V $Want) : [SyncWorld]::Del))
            gone $s $A $s.Steal($C)
            run $s $A, $B, $A
            need ((calm $s) -and -not $B.Records.Count -and (holds $s $A) -ceq $Want -and (holds $s $B) -ceq $Want) 'a needless conflict'
        }
    }
    scenario 'a value written after the removal' @() {
        $s, $A, $B, $g = cutoff
        $null = $s.Store('a', $s.Forged('a', $g, @{}), $false)
        stillx $s $A $B 'a value of a removed device was taken'
        need ($s.Waiting().Count -eq 2) 'nobody is asked'
        need (answer $s $A 0) 'no choice'
        run $s $B
        need (calm $s) 'asked again'
    }
    scenario 'a stolen device stops all others' @() {
        $s, $A, $B, $C = world
        $g = $s.Steal($C)
        $s.Server.Stops = "$($A.Id)|$g", "$($B.Id)|$g"
        need (-not $s.Sync($A) -and -not $s.Sync($B)) 'the scenario'
        gone $s $A $g
        need ($s.Sync($A) -and $s.Sync($B)) 'a stop by a removed device goes on'
        goon $s $A $B
    }
    scenario 'a stolen device brings a newer list to a restored server' @() {
        # The server is restored, the person stops C, and C brings the newer list it still has.
        $s, $A, $B, $C = world
        $old = $s.Server.Copy()
        need $s.MakeList($A) 'no list'
        $s.SyncAll()
        $mine = $C.List
        $g = $s.Steal($C)
        $s.Server.TakeListOf($old)
        $s.AddStop($s.Server, $g, $B.Id)
        $null = $s.PutList($mine, '', $null, 'away')
        need (-not $s.Token($g)) 'a stolen device lifted its own stop'
    }
    foreach ($stop in 'before', 'after') {
        scenario "a removal broken off $stop it is sent" @($stop) {
            param($Stop)
            $s, $A, $B, $C = world
            save $s $C a x; $s.SyncAll()
            $g = $s.Steal($C)
            $null = $s.RemoveGhost($A, $g, $Stop)
            run $s $A, $B
            if ($Stop -ceq 'before') { need $s.Token($g) 'nothing had happened'; gone $s $B $g }
            run $s $A, $B
            need (calm $s) 'asked'
            goon $s $A $B
        }
    }
    scenario 'a removal answered with 200 and not stored' @() {
        $s, $A, $B, $C = world
        $g = $s.Steal($C)
        $s.TellLie($s.Server.List, @(0), @{ Drops = $true })
        $null = $s.RemoveGhost($A, $g, ''); $s.Lie = $null
        need $s.Token($g) 'the scenario'
        run $s $A
        need (-not $s.Token($g)) 'the removal is not brought again'
        goon $s $A $B
    }
    scenario 'a device away for twelve lists' @() {
        $s, $A, $B, $C = world
        save $s $A a x; run $s $B
        foreach ($i in 0..11) { need $s.MakeList($A) 'no list'; $null = $s.Change($A, ('a', 'b')[$i % 2], (V "v$i")); run $s $A }
        $null = $s.Change($C, 'b', (V mine)); run $s $C
        foreach ($name in 'a', 'b') { foreach ($envelope in $s.Server.History[$name].Entries) { need $s.CanOpen($C, $envelope) 'a value from the time away does not open' } }
        need ($C.Conflicts.ContainsKey('b') -and (holds $s $C) -ceq 'v10') 'not up to date'
    }
    scenario 'a device that is behind' @() {
        $s, $A, $B, $C = world
        $s.TellLie($s.Server.List, @(1), @{})
        need $s.MakeList($A) 'no list'
        save $s $B a x; $s.Lie = $null
        need ($s.Server.Items.a.Key -cne $A.List.Key) 'the scenario'
        run $s $A
        need ((holds $s $A) -ceq 'x') 'a value sealed with the old key does not open'
        goon $s $A $B
    }
    scenario 'a server swaps the keys in a join' @() {
        $s, $A, $B, $C = world
        $null = $s.Leave($C)
        need (-not $s.JoinSwapped($C, $A)) 'the keys of another device got in'
    }
    scenario 'a server shows a new device the list of another owner' @() {
        $s, $A, $B, $C = world
        $null = $s.Leave($C)
        need (-not $s.JoinOther($C, $A)) 'the new device takes the list of another owner'
    }
    scenario 'the tenth device' @() {
        $s, $A, $B, $C = world
        foreach ($i in 1..9) { $null = $s.Leave($C); need $s.Join($C, $A, $false) 'no place although an old ID could go'; run $s $C }
        need ($s.Server.List.Members.Count -le 10) 'too many'
    }
    foreach ($maker in 'a member', 'the removed device') {
        scenario "a copied revision of $maker" @($maker) {
            param($Maker)
            $s, $A, $B, $C = world
            save $s ($Maker -ceq 'a member' ? $A : $C) a x; $s.SyncAll()
            $g = $s.Steal($C); gone $s $A $g; run $s $B
            $null = $s.Copied('a', $s.Server.Items.a, $g)
            stillx $s $A $B 'a copied revision was taken'
            need ($s.Waiting().Count -eq 2) 'nobody was asked'
        }
    }
    scenario 'one envelope under two keys' @() {
        $s, $A, $B, $C = world
        $first, $last = @($C.Keys.KeySet | Sort-Object)[0, -1]
        $g = $s.Steal($C)
        $two = @{ $first = $s.Content('one', $null, $null); $last = $s.Content('two', $null, $null) }
        $null = $s.Store('a', $s.Forged('a', $g, @{ Key = $first; Base = $two[$first]; Dual = $two }), $false)
        run $s $A, $B
        need ((holds $s $A) -ceq 'one' -and (holds $s $B) -ceq 'one') 'one envelope, two contents'
    }
    scenario 'an envelope signed by another' @() {
        $s, $A, $B, $g = cutoff
        $null = $s.Store('a', $s.Forged('a', $g, @{ By = $A.Id; Signer = $g }), $false)
        stillx $s $A $B 'a false maker was believed'
    }
    scenario 'an envelope of another item' @() {
        $s, $A, $B, $g = cutoff
        save $s $A b z; run $s $B
        $null = $s.Store('a', $s.Server.Items.b.With(@{ Moved = $true; Revision = $s.Server.Items.a.Revision + 1; EnvelopeHash = $s.NewHash() }), $false)
        stillx $s $A $B 'a value of another item was taken'
    }
    scenario 'an old revision shown again' @() {
        $s, $A, $B, $g = cutoff
        $old = $s.Server.Items.a
        save $s $A a new; run $s $B
        $s.Server.Items.a = $old; run $s $A, $B
        need ((holds $s $A) -ceq 'new' -and (holds $s $B) -ceq 'new') 'an old revision was taken'
    }
    scenario 'an item that is not shown' @() {
        $s, $A, $B, $g = cutoff
        $s.Server.Items.Remove('a')
        stillx $s $A $B 'a missing item was taken for a removal'
    }
    scenario 'a record ID used by another' @() {
        foreach ($spec in (V mine), [SyncWorld]::Del) {
            $s, $A, $B, $C = world
            save $s $A a x; $s.SyncAll()
            $record = $s.Change($B, 'a', $spec)
            $null = $s.Store('a', $s.Forged('a', $s.Steal($C), @{ RecordId = $record.recordId }), $false)
            run $s $B, $B
            need (-not $s.Lost -and $B.Conflicts.ContainsKey('a')) 'a change that was not sent is gone'
        }
    }
    scenario 'a revision number used again' @() {
        $s, $A, $B, $C = world
        save $s $A a x; drop $s $A a; run $s $A
        $null = $s.Store('a', $s.Forged('a', $s.Steal($C), @{ Revision = $s.Server.Items.a.Revision }), $true)
        need ((server $s) -ceq 'DEL') 'a revision number was used twice'
    }
    scenario 'a false revision, one below the highest there is' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $item = $s.Server.Items.a; $was = $s.Server.History.a.Copy()
        $g = $s.Steal($C)
        $null = $s.Store('a', $s.Forged('a', $g, @{ Revision = [long]::MaxValue - 1 }), $false)
        run $s $A
        $s.Server.Items.a = $item; $s.Server.History.a = $was
        gone $s $A $g
        run $s $A, $B
        foreach ($i in 0..3) { foreach ($device in $A, $B) { if ($device.Conflicts.a) { $null = $s.Pick($device, 'a', "$($device.I)", $null) } } }
        goon $s $A $B
    }
    scenario 'a history that is hidden for a while' @() {
        # The history is hidden while A runs, and A joins no list that vouches for C's value.
        $s, $A, $B, $C = world
        save $s $C a x; run $s $A
        gone $s $B $s.Steal($C)
        $item = $s.Server.Items.a; $was = $s.Server.History.a
        $s.Server.Items.Remove('a'); $s.Server.History.a = [SimHistory]::new()
        run $s $A
        $s.Server.Items.a = $item; $s.Server.History.a = $was
        run $s $A
        need (-not (has (waiting $s) 0a)) 'a person is asked about a value this device took long ago'
    }
    scenario 'an older revision that the history lost' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); save $s $A a y; $s.SyncAll()
        $s.Server.History.a = [SimHistory]::Of(@($s.Server.History.a.Entries | Where-Object { $s.Value($_.Base) -cne 'x' }))
        $s.WriteVault($A, 'a', 'x', $null); run $s $A
        need (-not $s.Lost) 'the last copy is gone'
    }
    scenario 'a pick whose loser the history lacks' @() {
        $s, $A, $B, $C = world
        save $s $A a x; save $s $B a y -NoSync; run $s $B; save $s $B a y2
        $y = $s.Content('y', $null, $null)
        $null = $s.Store('a', $s.Forged('a', $s.Steal($C), @{ Base = $s.Content('z', $null, $null); Settles = @($y) }), $false)
        run $s $B
        need (kepthas $B $y) 'the last copy is gone'
    }
    scenario 'an open removal of an item that does not open' @() {
        $s, $A, $B, $C = world
        save $s $B a x; drop $s $B a
        junk $s $s.Steal($C); run $s $B
        need (answer $s $B 0) 'no choice'
        run $s $A, $B
        need ((calm $s) -and -not (holds $s $A) -and -not (holds $s $B)) 'the removal did not arrive'
    }
    scenario 'an item set aside' @() {
        $s, $A, $B, $C = world
        $g = $s.Steal($C)
        junk $s $g; run $s $A
        need (-not (answer $s $A $null)) 'a choice for nothing'
        $null = $s.SetAside($A, 'a')
        need (-not (has (waiting $s) 0a)) 'still listed'
        junk $s $g
        need (has (waiting $s) 0a) 'a changed envelope stays aside'
        $null = $s.SetAside($A, 'a'); save $s $A a mine; run $s $A
        need (has (waiting $s) 0a) 'a saved value waits and nobody is asked'
    }
    scenario 'the open conflict of a removed device' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); save $s $A a y; save $s $C a z -NoSync; run $s $C
        need $s.Server.Conflicts['a|2'] 'no conflict'
        gone $s $A $s.Steal($C)
        need (-not $s.Server.Conflicts['a|2'] -and (has (past $s) z)) 'his conflict is not in the history'
        need $s.BringBack($A, 'a', $s.Content('z', $null, $null)) 'it cannot be brought back'
    }

    # ---- bounds: what grows, who fills it, and what an honest device can still do. The numbers are smaller than the ones in the names.

    scenario 'a member makes 12,000 items and stops all others' @() {
        $s, $A, $B, $C = world
        $s.ItemLimit = 100; $s.SetPlaces(50)
        save $s $A a x; $s.SyncAll()
        $g = $s.Steal($C)
        $null = $s.Flood($g, 1200); run $s $A, $B
        $took = $A.State.Count - 1
        $s.Server.Stops = "$($A.Id)|$g", "$($B.Id)|$g"
        gone $s $A $g; run $s $B
        foreach ($i in 1..10) { need $s.MakeList($A) 'no room for the lists after it' }
        goon $s $A $B
        need ($took -lt 200) "a stolen device made the others take $took items"
    }
    scenario 'three stolen devices make 4,000 items each' @() {
        $s, $A, $B, $C = world
        $s.ItemLimit = 200; $s.SetPlaces(50)
        save $s $A a x; $s.SyncAll()
        foreach ($i in 1..3) {
            $g = $s.Steal($C)
            $null = $s.Flood($g, 200); run $s $A
            gone $s $A $g; run $s $B
            if ($i -lt 3) { rejoin $s $C $A }
        }
        goon $s $A $B
    }
    scenario 'ten members and no room for another list that adds' @() {
        # The list has ten members and so many keys and former members that a few devices can be added yet. Then all but one are removed.
        $s, $A, $B, $C = world
        $content = $s.Server.List.Content
        $members = @($content.members) + @(foreach ($i in 1..7) { $s.NewIdentity("idle $i") | Add-Member -NotePropertyName keys -NotePropertyValue $null -PassThru })
        $former = @(foreach ($i in 1..40) { $s.NewIdentity("former $i") | Select-Object deviceId, name, signingKey })
        $build = {
            param([int] $Count)
            $keys = @(foreach ($epoch in 1..$Count) { [pscustomobject]@{ epoch = [long]$epoch; key = $s.NewKey($epoch) } })
            $s.NewList([pscustomobject]@{ format = 2; vaultId = $s.VaultId; version = [long]$Count; ownerKey = $content.ownerKey; members = $members; former = $former; vouched = [string[]]@() }, $keys, $keys[-1].key, @(), $false)
        }
        $fits = {
            param($List)
            $s.Server.List = $List; $A.List = $null; $A.Keys = $null; $s.Take($A, $List)
            -not $s.AskNewList($A, $s.NewIdentity('one more'), @($members[-1].deviceId)).Fault
        }
        $low = 10; $high = 4000
        while ($high - $low -gt 3) { $middle = [int](($low + $high) / 2); if (& $fits (& $build $middle)) { $low = $middle } else { $high = $middle } }
        $list = & $build $low
        $null = & $fits $list
        foreach ($device in $B, $C) { $device.List = $null; $device.Keys = $null; $s.Take($device, $list) }
        $s.Broke = ''                                                      # giving the devices such a list took their keys away
        $last = $members[-1].deviceId
        for ($n = 0; $n -lt 30; $n++) {
            $new = $s.NewIdentity('one more')
            if (-not $s.MakeList($A, $new, @($last), '')) { break }
            $last = $new.deviceId
        }
        need ($n -lt 30) 'devices can be added without end'
        $g = $s.Steal($C)
        run $s $B
        $s.ItemLimit = 100
        $null = $s.Flood($g, 100); run $s $A
        gone $s $A $g
        foreach ($id in @($s.Server.List.Members | Where-Object { $_ -cne $A.Id })) { need $s.Remove($A, @($id)) 'no room for a removal' }
    }
    scenario 'a member fills the disk' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $g = $s.Steal($C)
        while ($s.Store('f', $s.Forged('f', $g, @{ Key = $C.List.Key; Size = 9000000 }), $true)) { $null = 0 }
        gone $s $A $g
        goon $s $A $B
    }
    scenario 'a device that used up its room' @() {
        $s, $A, $B, $C = world
        save $s $A b old; $s.SyncAll()
        $s.Server.Made[$A.Id] = 1000
        save $s $A a x; save $s $A b new
        need (-not $s.Lost -and ($A.Records.n -join ' ') -ceq 'a') 'a change that found no room is gone'
        $s.SyncAll()
        need ((values $s b) -ceq 'new new new') 'the other items wait too'
        rejoin $s $A $B
        run $s $A; $s.SyncAll()
        need ((calm $s) -and (values $s) -ceq 'x x x') 'a new ID does not help'
    }
    foreach ($isRemoved in $false, $true) {
        scenario "failed sign-ins at the same address, $($isRemoved ? 'after' : 'before') a removal" @($isRemoved) {
            param($IsRemoved)
            $s, $A, $B, $C = world
            save $s $A a x; $s.SyncAll()
            $g = $s.Steal($C)
            if ($IsRemoved) { gone $s $B $g }
            $s.Noisy = $true
            need ($s.Sync($A) -and $s.Sync($B)) 'a valid token is refused'
            if (-not $IsRemoved) { gone $s $A $g }
            goon $s $A $B
        }
    }
    scenario 'failed sign-ins at the same address, and a restored server' @() {
        $s, $A, $B, $C = world
        $old = $s.Server.Copy()
        rejoin $s $C $A
        $s.Server.TakeListOf($old); $s.Noisy = $true
        need ($s.Sync($C) -and -not $C.Revoked) 'a device that the server forgot cannot bring its list'
    }
    scenario 'failed sign-ins from 1,500 addresses' @() {
        $s, $A, $B, $C = world
        foreach ($i in 1..1500) { $null = $s.Code($false, "far$i") }
        need ($s.Fails.Count -le 1000) 'the table of addresses has no end'
        need $s.Sync($A) 'a valid token is refused'
    }
    scenario 'no place: a hash keeps its place' @() {
        $s, $A, $B, $C = world
        $s.SetPlaces(1)
        save $s $C a x; run $s $A, $B; stolenlater $s $A $C $B; rejoin $s $C $A; run $s $C
        save $s $C b y; run $s $A, $B
        gone $s $A $s.Steal($C)
        need ($s.LeftOut -eq 1) 'nobody is told'
        need (($A.List.Content.vouched -join ' ') -ceq $s.Server.Items.a.EnvelopeHash) 'the older hash lost its place'
        run $s $B
        newcomer $s $B $C b 'the older hash lost its place'
    }
    scenario 'no place: what was left out before comes last' @() {
        $s, $A, $B, $C = world
        $s.SetPlaces(1)
        save $s $C a x; save $s $C b y; run $s $A, $B; stolenlater $s $A $C $B; rejoin $s $C $A
        clears $C
        run $s $C; save $s $C a x2; run $s $A, $B; stolenlater $s $A $C $B
        newcomer $s $B $C b 'what was left out before took the place'
    }
    scenario 'no place: the earliest of a removed device stay' @() {
        $s, $A, $B, $C = world
        $s.SetPlaces(1)
        save $s $C a x
        $key = $C.List.Key
        $g = $s.Steal($C)
        $s.Clock += 60
        $null = $s.Store('b', $s.Forged('b', $g, @{ Key = $key }), $true)
        run $s $A, $B; gone $s $A $g; run $s $B
        newcomer $s $B $C b 'what was written before the theft lost its place'
    }
    scenario 'no place: a revision that is not current gives its place up' @() {
        $s, $A, $B, $C = world
        $s.SetPlaces(1)
        save $s $C a x; run $s $A, $B
        gone $s $A $s.Steal($C)
        save $s $A a x2; run $s $B; rejoin $s $C $A; run $s $C
        save $s $C b y; run $s $A, $B; stolenlater $s $A $C $B
        newcomer $s $B $C '' 'an old revision has the place'
    }
    foreach ($how in 'left out', 'dropped') {
        foreach ($what in 'value', 'removal', 'record', 'conflict') {
            scenario "away for months, hash $how, $what" @($what, $how) {
                # C sleeps for a long time. B writes, B is removed, and the hash of what it wrote is left out or dropped later. C is told in each
                # case, both values can be chosen, and nothing is lost.
                param($What, $How)
                $isOut = $How -ceq 'left out'
                $s, $A, $B, $C = world
                save $s $A a x1; $s.SyncAll()
                if ($isOut) { $s.SetPlaces(0) }
                if ($What -ceq 'record') { $null = $s.Change($C, 'a', (V z)) }
                if ($What -ceq 'conflict') {
                    save $s $A a x2; save $s $C a y -NoSync; run $s $C
                    need $C.Conflicts.a 'the scenario'
                    run $s $B
                    need $s.Pick($B, 'a', '2', 0) 'the scenario'
                }
                elseif ($What -ceq 'removal') { drop $s $B a; run $s $B }
                else { save $s $B a x2 }
                $last = $s.Server.Items.a
                run $s $A
                gone $s $A $s.Steal($B)
                need (($s.LeftOut -gt 0) -eq $isOut) 'nobody is told'
                if (-not $isOut) { save $s $A a x3; $last = $s.Server.Items.a }
                foreach ($i in 1..6) { need $s.MakeList($A) 'no list'; save $s $A b "v$i" }
                need ($isOut -or -not $A.List.Content.vouched.Count) 'not dropped'
                $mine = $What -ceq 'record' ? 'z' : $What -ceq 'conflict' ? 'y' : 'x1'
                run $s $C, $C
                sound $s
                $newest = names $s @($last.Base)
                if ($isOut) {
                    need (has (waiting $s) 2a) 'nobody is told'
                    $offer = names $s $s.Choices($C, 'a')
                    need ((has $offer ($What -ceq 'conflict' ? (names $s @($s.OwnSide($C, 'a'))) : $mine)) -and (has $offer $newest)) 'a side is missing'
                    if ($What -ceq 'conflict') { need (has (kept $s $C) y) 'an open value was closed' }
                    need (answer $s $C ($s.Choices($C, 'a').Count - 1)) 'no choice'
                }
                elseif ($What -cin 'record', 'conflict') { need (has (kept $s $C) $mine) 'nobody is told' }
                foreach ($i in 1..3) { if ($C.Conflicts.a) { $null = $s.Pick($C, 'a', '2', 0) }; run $s $A, $C }
                need (calm $s) 'it does not end'
                sound $s
                $want = $newest -ceq 'DEL' ? $null : $newest
                need ((holds $s $A) -ceq $want -and (holds $s $C) -ceq $want) 'the pick did not arrive'
                foreach ($value in 'x1', 'x2', $mine) { need (($value -ceq 'x2' -and $What -ceq 'removal') -or (has (past $s) $value)) 'a value is not in the history' }
            }
        }
    }
    scenario 'a newer value under one that does not open' @() {
        $s, $A, $B, $C = world
        save $s $A a old; $s.SyncAll(); save $s $B a new-from-B
        junk $s $s.Steal($C); run $s $A
        need ((names $s $s.Choices($A, 'a')) -ceq 'old new-from-B') 'a newer value that can be read is not offered'
        need (answer $s $A 1) 'no choice'
        run $s $B, $A
        need ((calm $s) -and (holds $s $A) -ceq 'new-from-B' -and (holds $s $B) -ceq 'new-from-B') 'the pick did not arrive'
    }

    # ---- a pick over a value that the device can read, and storage that goes back in parts

    scenario 'junk on a restored item with a newer value' @() {
        $s, $A, $B, $C = world
        save $s $A a x1; $s.SyncAll()
        $snap = $s.Server.Copy()
        foreach ($i in 2..7) { save $s $A a "x$i" }
        $s.RestoreServer($snap); run $s $B; save $s $B a new-from-B
        junk $s $s.Steal($C); run $s $A
        offered $s $A 'x7 new-from-B' x7
    }
    foreach ($choice in 'mine', 'new-from-B') {
        scenario "junk on an open conflict, $($choice -ceq 'mine' ? 'own' : 'the other') value picked" @($choice) {
            param($Choice)
            $s, $A, $B, $C = world
            save $s $A a x1; $s.SyncAll(); save $s $B a new-from-B; save $s $A a mine
            $s.WriteVault($A, 'a', 'outside', $null); run $s $A
            need $A.Conflicts.a 'the scenario'
            junk $s $s.Steal($C); run $s $A
            offered $s $A 'mine new-from-B outside' $Choice
        }
    }
    scenario 'junk on an open conflict whose other side the server lost' @() {
        $s, $A, $B, $C = world
        save $s $A a x1; $s.SyncAll()
        $snap = $s.Server.Copy()
        save $s $B a new-from-B; save $s $A a mine; $s.RestoreServer($snap)
        junk $s $s.Steal($C); run $s $A
        need ((names $s $s.Choices($A, 'a')) -ceq 'mine x1 new-from-B') 'a side of the open conflict is not offered'
    }
    foreach ($then in 'junk', "a thief's value") {
        scenario "$then on the last value of a retired device" @($then) {
            # B is retired and C stolen. A has not read what B wrote last, and the thief wrote after it.
            param($Then)
            $s, $A, $B, $C = world
            save $s $A a x1; $s.SyncAll(); save $s $B a new-from-B
            $g = $s.Steal($C)
            if ($Then -ceq 'junk') { junk $s $g } else { $null = $s.Store('a', $s.Forged('a', $g, @{ Key = $B.List.Key }), $true) }
            $evil = server $s
            need $s.Remove($A, @($g, $B.Id)) 'no list'
            $B.Revoked = $true
            run $s $A
            offered $s $A ($Then -ceq 'junk' ? 'x1 new-from-B' : "x1 $evil new-from-B") new-from-B
        }
    }
    scenario "a thief's values on the last value before the theft" @() {
        # One device wrote both: C's own last value, and the thief's on top of it, more often than there are places.
        $s, $A, $B, $C = world
        save $s $A a x1; $s.SyncAll(); save $s $C a last-of-C
        $s.ShownLimit = 5
        $g = $s.Steal($C)
        foreach ($i in 1..9) { $null = $s.Store('a', $s.Forged('a', $g, @{ Key = $C.List.Key }), $true) }
        gone $s $A $g; run $s $A
        $bases = $s.Choices($A, 'a')
        $got = names $s $bases
        need ($got.StartsWith('x1 ') -and (has $got last-of-C) -and $bases.Count -eq 5) 'the last value of an honest device is not offered'
        need ($s.LeftOver($A, 'a', '', $bases).Count -eq 6 -and $s.AskChoices($A, 'a', '', 5).More -eq 6) 'nobody hears how many are left out'
    }
    scenario 'a pick from a conflict envelope that is behind' @() {
        # B's conflict envelope names a value that A has replaced since.
        $s, $A, $B, $C = world
        save $s $A a x1; $s.SyncAll(); save $s $B a y -NoSync; save $s $A a x2; run $s $B
        need $B.Conflicts.a 'the scenario'
        save $s $A a x3
        need $s.Pick($C, 'a', '1', 'y') 'no choice'
        sound $s
        need ((server $s) -ceq 'y') 'the pick was not sent'
        $s.SyncAll()
        need (calm $s) 'it does not end'
    }
    scenario 'a pick beside a record that waits' @() {
        $s, $A, $B, $C = world
        save $s $A a x1; $s.SyncAll(); save $s $B a y -NoSync; save $s $A a x2; run $s $B
        $s.Server.Bytes[$A.Id] = $s.Server.Need[$A.Id] = $s.Room
        save $s $A a z
        need $A.Records.Count 'the scenario'
        $null = $s.Pick($A, 'a', '1', 'y')
        $s.Server.Bytes[$A.Id] = $s.Server.Need[$A.Id] = 0L
        $s.SyncAll()
        sound $s
        need ((calm $s) -and (values $s) -ceq 'y y y') 'the pick did not arrive'
    }
    scenario "a device's keys restored, its list not" @() {
        # The next list is made on the device whose keys went back, and the only other device that had the key is gone.
        $s, $A, $B, $C = world
        save $s $A a x1; $s.SyncAll()
        $copy = $A.Copy()
        need $s.MakeList($A) 'no list'
        $s.SyncAll(); $s.RestoreParts($A, @('keys'), $copy); save $s $B a from-B
        $null = $s.Steal($C)
        gone $s $A $s.Steal($B)
        sound $s
        run $s $A
        need (-not (has (waiting $s) 0a) -or (has (names $s $s.Choices($A, 'a')) from-B)) 'a value that nobody can open any more'
    }
    scenario "a server and a device's keys restored, its list not" @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $old = $s.Server.Copy(); $copy = $A.Copy()
        $g = $s.Steal($C); gone $s $A $g
        $s.RestoreParts($A, @('keys'), $copy); $s.Server.TakeListOf($old)
        need ($s.MakeList($B) -and $s.MakeList($B)) 'no list'
        run $s $A
        sound $s
        need (-not $s.Token($g)) 'a removal is forgotten on the device whose list names it'
        need $s.MakeList($A) 'no list'
        goon $s $A $B
    }
    foreach ($isFollower in $false, $true) {
        scenario ($isFollower ? 'two records restored after the server lost the second' : 'records restored after a revision number was used again') @($isFollower) {
            # A's records are sent, the server is restored and goes on with a value of B, and a person settles it. Then A gets its records back.
            param($IsFollower)
            $s, $A, $B, $C = world
            $snap = $s.Server.Copy()
            if (-not $IsFollower) { save $s $A a x1; save $s $A a x2 }
            save $s $A a x3 -NoSync
            if ($IsFollower) { save $s $A a x4 -NoSync }
            $records = $A.Copy().Records
            save $s $B a from-B -NoSync; run $s $A
            if ($IsFollower) { $snap.Items.a = $s.Server.History.a.Entries[0]; $snap.History.a = [SimHistory]::Of(@($s.Server.History.a.Entries[0])) }
            $s.RestoreServer($snap); run $s $B, $A
            foreach ($i in 1..4) { foreach ($device in $B, $A) { run $s $device; if ($device.Conflicts.a) { $null = $s.Pick($device, 'a', "$($device.I)", 'from-B') } } }
            need ((holds $s $A) -ceq 'from-B' -and (holds $s $B) -ceq 'from-B' -and (calm $s)) 'the scenario'
            $A.Records = $records; run $s $A
            sound $s
            need ((server $s) -ceq 'from-B' -and $A.Conflicts.a) 'an old record went over a newer value'
        }
    }
    scenario 'no place: a revision read in a history gives its place up' @() {
        # C has joined after the item was written anew, so it never took what vouched names, and it makes the next list.
        $s, $A, $B, $C = world
        $s.SetPlaces(1)
        save $s $C a x; $s.SyncAll(); stolenlater $s $A $C $B; save $s $A a x2; rejoin $s $C $B
        clears $C
        save $s $B b y; $s.SyncAll()
        need $s.Remove($C, @($B.Id)) 'no list'
        need (($C.List.Content.vouched -join ' ') -ceq $s.Server.Items.b.EnvelopeHash) 'a hash that is not current has the place'
    }
    scenario 'one join and two IDs' @() {
        # A server hides the list that has a new device, and the person makes another one for the same join. The device had the first already.
        $s, $A, $B, $C = world
        save $s $A a x; $null = $s.Leave($C)
        $me = $s.NewIdentity('device 2')
        $s.WantHash = '0'; $first = $s.MakeList($A, $me, @(), 'hidden'); $s.WantHash = 'f'
        need $s.MakeList($A, (twin $me $s), @(), '') 'no list'
        $s.WantHash = ''
        $s.BeginJoin($C, $me); $s.Take($C, $first)
        need $s.Sync($C) 'the new device is shut out'
        save $s $C a y; run $s $B
        need ((holds $s $B) -ceq 'y') 'nobody can open what the new device writes'
    }
    scenario 'an adding list whose answer was lost' @() {
        # The answer to an adding list is lost, and another member makes the next list before it is sent again.
        $s, $A, $B, $C = world
        $null = $s.Leave($C)
        $s.LostAnswer = { $s.LostAnswer = $null; need $s.MakeList($B) 'no list'; $true }
        need $s.Join($C, $A, $false) 'the device is in, and the person is told that it is not'
        goon $s $A $B
    }
    scenario 'a newest list that is not right' @() {
        # The list without the thief has a file that B cannot open.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $list = $s.RemoveGhost($A, $s.Steal($C), '')
        breakfile $s $list $B
        $null = $s.Change($B, 'a', (V z)); run $s $B
        need ((server $s) -ceq 'x') 'sealed with a key of the removed device'
        need $s.MakeList($A) 'no list'
        run $s $B, $A
        goon $s $A $B
    }
    scenario 'a server without a list' @() {
        $s, $A, $B, $C = world
        $old = $s.Server.Copy()
        $s.Server.List = $null
        need (-not $s.Sync($A)) 'the scenario'
        need (-not $A.Revoked) 'told to leave by an empty server'
        $s.Server.TakeListOf($old)
        need $s.Sync($A) 'it does not go on'
    }
    scenario 'more choices than fit' @() {
        $s, $A, $B, $C = world
        $s.ShownLimit = 2
        save $s $A a x; save $s $C a y -NoSync; run $s $C
        $s.WriteVault($C, 'a', 'w', $null); run $s $C
        need ($C.Conflicts.a.kept.Count -eq 2) 'a value that found no place in the envelope was closed'
        need ($s.Server.Conflicts['a|2'].Count -eq 2 -and $s.Pick($B, 'a', '2', 0)) 'no choice'
        run $s $C
        need (-not $s.Lost -and (kept $s $C) -ceq 'y') 'a value that nobody saw was closed'
        $null = $s.Pick($B, 'a', '2', 0); run $s $C
        need (calm $s) 'it does not end'
    }

    # ---- the newest key, writes that a break parts, room, and each way out that the document names

    foreach ($isAlone in $false, $true) {
        scenario ($isAlone ? 'the same with one honest device left' : 'a list put back, and the next version is an epoch that the device has') @($isAlone) {
            param($IsAlone)
            $s, $A, $B = listback $IsAlone
            need (-not $s.Sync($A)) 'the scenario'
            need (@($A.Keys.Keys.epoch) -contains ($A.List.Version + 1)) 'the scenario'
            need $s.Remove($A, @($s.Ghosts.Keys | Where-Object { $A.List.Members.Contains($_) })) 'no list'
            need $s.Sync($A) 'the way out makes a list that is right for nobody'
            if ($IsAlone) { save $s $A a new; need ((server $s) -ceq 'new') 'nothing goes on' }
            else { run $s $B; need ($B.List.Hash -ceq $A.List.Hash) 'the list is not right for the others'; goon $s $A $B }
            sound $s
        }
    }
    scenario 'a break between the two writes of a list, and a restored server' @() {
        # A alone knows the list that removes C. It breaks off between its two writes, and the server goes back to before that list.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $old = $s.Server.Copy()
        $null = $s.Steal($B)
        $g = $s.Steal($C)
        $s.Hook = { param($d, $n, $what) if ($what -ceq 'between the two writes of a list') { $s.Hook = $null; Stop-Run } }
        $list = $s.Remove($A, @($s.Ghosts.Keys))
        need ($null -eq $list -and -not $s.Server.List.Members.Contains($g)) 'the scenario'
        $s.Server.TakeListOf($old)
        need $s.Sync($A) 'the next run does not make it whole'
        foreach ($id in $s.Ghosts.Keys) { need (-not $s.Server.List.Members.Contains($id)) 'the removal is undone' }
        save $s $A a new
        sound $s
    }
    scenario "a thief's large values and the room of the picking device" @() {
        # A thief writes 95 large values. The pick that ends it costs A one revision.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $s.Big = 86000
        $key = $C.List.Key
        $g = $s.Steal($C)
        foreach ($i in 1..95) { need $s.Store('a', $s.Forged('a', $g, @{ Key = $key }), $true) 'the scenario' }
        gone $s $A $g
        $before = [long]$s.Server.Bytes[$A.Id]
        need ($s.Choices($A, 'a').Count -eq 96) 'the scenario'
        need (answer $s $A 0) 'no choice'
        $cost = $s.Server.Bytes[$A.Id] - $before
        need ($cost -lt 5000) "a thief's values took $cost bytes of the room of the picking device"
        run $s $B, $A
        need ((calm $s) -and (holds $s $A) -ceq 'x' -and (holds $s $B) -ceq 'x') 'the pick did not arrive'
    }
    scenario 'a pick of what only a conflict envelope holds' @() {
        # The kept values of B's open conflict stand in no history, so A's pick stores them.
        $s, $A, $B, $C = world
        save $s $A a x; save $s $B a y -NoSync; run $s $B
        need $B.Conflicts.a 'the scenario'
        need $s.Pick($A, 'a', '1', 0) 'no choice'
        run $s $B
        need ((calm $s) -and (has (past $s) y)) 'the other value is not in the history'
    }
    scenario "the server's side of a conflict, and a restore" @() {
        # A has an open conflict with a value of B, B is retired, and the server goes back to before that value.
        $s, $A, $B, $C = world
        save $s $A a x1; $s.SyncAll()
        $snap = $s.Server.Copy()
        save $s $B a from-B; save $s $A a mine
        need $A.Conflicts.a 'the scenario'
        need $s.Remove($A, @($B.Id)) 'no list'
        $null = $s.Leave($B)
        clears $B
        $s.RestoreServer($snap); run $s $A, $A
        need (((envelope $s 0).Split(' ') | Sort-Object | Join-String -Separator ' ') -ceq 'from-B mine x1') 'a side of the conflict is gone'
        sound $s
    }
    foreach ($isAlone in $false, $true) {
        scenario ($isAlone ? 'the same with one honest device left, own ID' : 'a device whose own ID is former on it') @($isAlone) {
            # One join was signed twice, C took both lists, and a lying server let B make the next ones from the first of the two.
            param($IsAlone)
            $s, $A, $B, $C = world
            save $s $A a x; $null = $s.Leave($C)
            $me = $s.NewIdentity('device 2')
            $s.WantHash = '0'; $first = $s.MakeList($A, $me, @(), 'hidden'); $s.WantHash = 'f'
            $again = twin $me $s
            need $s.MakeList($A, $again, @(), '') 'no list'
            $s.WantHash = ''
            $s.BeginJoin($C, $me); $s.Take($C, $first)
            need ($s.Sync($C) -and $C.Id -ceq $again.deviceId) 'the scenario'
            save $s $C b mine -NoSync
            $s.TellLie($first, @(1), @{})
            $list = $s.MakeList($B) ? $s.MakeList($B) : $null
            $s.Lie = $null
            need ($list -and $s.PutList($list, '', $null, 'home')) 'the scenario'
            if ($IsAlone) { $null = $s.Steal($A); $null = $s.Steal($B) }
            need (-not $s.Sync($C)) 'a device whose own ID is former goes on'
            need (-not $s.HasStop($s.Server, $me.deviceId)) 'it asked for a stop of itself'
            need ($null -eq $s.MakeList($C)) 'it signs itself out'
            need $C.Revoked 'nobody is told to have it leave'
            $null = $s.Leave($C)
            if (-not $IsAlone) { run $s $A; $null = $s.MakeList($A) }
            need $s.Join($C, ($IsAlone ? $null : $A), $false) 'no join'
            run $s $C
            sound $s
            need ((server $s b) -ceq 'mine') 'it does not go on'
        }
    }
    scenario 'keys of another vault put back' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $copy = $A.Copy()
        $null = $s.Leave($A)
        need $s.Join($A, $null, $true) 'no vault'
        $s.RestoreParts($A, @('keys'), $copy); run $s $A
        need (-not $A.Keys.KeySet.Overlaps($copy.Keys.KeySet) -and @($A.Keys.Known.former) -notcontains $true) 'keys and IDs of another vault are used'
        need ((server $s) -ceq 'x') 'it does not go on'
    }
    foreach ($isAlone in $false, $true) {
        scenario ($isAlone ? 'way out: a new vault with one device left' : 'way out: a new vault, and the others join') @($isAlone) {
            param($IsAlone)
            $s, $A, $B, $C = world
            save $s $A a x; $s.SyncAll(); save $s $B a y -NoSync; save $s $A a x2; run $s $B
            need $B.Conflicts.a 'the scenario'
            $null = $s.Change($C, 'b', (V open))
            $first = $A
            if ($IsAlone) { $null = $s.Steal($C); $null = $s.Steal($A); $first = $B }
            $null = $s.Leave($first)
            need $s.Join($first, $null, $true) 'no vault'
            run $s $first
            if (-not $IsAlone) {
                foreach ($device in $B, $C) {
                    need (-not $s.Sync($device) -and $device.Revoked) 'nobody is told'
                    $null = $s.Leave($device)
                    need $s.Join($device, $A, $false) 'no join'
                    run $s $device
                }
            }
            foreach ($i in 1..4) { foreach ($device in $s.Live()) { if ($device.Conflicts.a) { $null = $s.Pick($device, 'a', "$($device.I)", 1) }; run $s $device } }
            need (calm $s) 'it does not end'
            sound $s
            foreach ($value in @('x2', 'y') + @($IsAlone ? @() : 'open')) { need ((has (past $s) $value) -or (has (past $s b) $value)) 'a value did not come along' }
        }
    }
    scenario 'way out: a list that is not right, and who made it is gone' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        breakfile $s $s.RemoveGhost($A, $s.Steal($C), '') $B
        $null = $s.Steal($A)
        need (-not $s.Sync($B) -and $null -eq $s.MakeList($B)) 'the scenario'
        $null = $s.Leave($B)
        need $s.Join($B) 'no vault'
        run $s $B
        need ((server $s) -ceq 'x') 'the value did not come along'
    }
    scenario 'way out: room used up, one device left' @() {
        # The only device left cannot remove itself. Another one joins first.
        $s, $A, $B, $C = world
        gone $s $A $s.Steal($B)
        gone $s $A $s.Steal($C)
        $s.Server.Bytes[$A.Id] = $s.Server.Need[$A.Id] = $s.Room
        save $s $A a x
        need $A.Records.Count 'the scenario'
        need (-not $s.NewIdFor($A)) 'the scenario'
        clears $B
        need $s.Join($B, $A, $false) 'no other device can join'
        need $s.NewIdFor($A) 'no list'
        $null = $s.Leave($A)
        need $s.Join($A, $B, $false) 'no join'
        run $s $A, $B
        need ((holds $s $A) -ceq 'x' -and (holds $s $B) -ceq 'x' -and -not $A.Records.Count) 'a new ID does not help'
    }
    foreach ($isAlone in $false, $true) {
        scenario "way out: only a lost list names the device$($isAlone ? ', one left' : '')" @($isAlone) {
            # C joined since the backup, and B, which had not heard of it, made greater lists. A, which let C in, is gone.
            param($IsAlone)
            $s, $A, $B, $C = world
            $null = $s.Leave($C)
            need $s.Remove($A, @($C.Id)) 'no list'
            run $s $B
            $old = $s.Server.Copy()
            need $s.Join($C, $A, $false) 'no join'
            save $s $C a x
            $s.Server.TakeListOf($old)
            need ($s.MakeList($B) -and $s.MakeList($B)) 'no list'
            $null = $s.Steal($A)
            if ($IsAlone) { $null = $s.Steal($B) }
            need (-not $s.Sync($C) -and $C.Revoked) 'nobody is told'
            $null = $s.Leave($C)
            need $s.Join($C, ($IsAlone ? $null : $B), $false) 'no join'
            run $s $C, $C
            need ($IsAlone -or (answer $s $C 0) -or -not (has (waiting $s) 2a)) 'nobody can decide'
            run $s $C
            sound $s
            need ((server $s) -ceq 'x' -and (holds $s $C) -ceq 'x') 'it does not go on'
        }
    }
    scenario 'way out: two devices say that a list has to be made' @() {
        # Two removals, each on a list that the server lost. A knows of one and B of the other.
        $s, $A, $B, $C = world
        save $s $A a x
        $fourth = $s.NewIdentity('a fourth')
        need $s.MakeList($A, $fourth, @(), '') 'no list'
        $s.SyncAll()
        $old = $s.Server.Copy()
        $g = $s.Steal($C)
        $s.Ghosts[$fourth.deviceId] = [Collections.Generic.HashSet[string]]::new($A.Keys.KeySet)
        gone $s $A $g
        $s.Server.TakeListOf($old)
        gone $s $B $fourth.deviceId
        foreach ($i in 1..3) { foreach ($device in $A, $B) { run $s $device; if ($s.IsRemovalOpen($device) -or $s.Lacks($device)) { need $s.MakeList($device) 'no list' } } }
        need (-not $s.Server.List.Members.Contains($g) -and -not $s.Server.List.Members.Contains($fourth.deviceId)) 'a removal is not whole'
        need (-not $s.Lacks($A) -and -not $s.Lacks($B)) 'asked for ever'
        goon $s $A $B
    }
    scenario 'way out: a device stopped by mistake' @() {
        $s, $A, $B, $C = world
        $s.AddStop($s.Server, $B.Id, $A.Id)
        save $s $B a mine
        need $B.Records.Count 'the scenario'
        need $s.Remove($A, @($B.Id)) 'no list'
        run $s $B
        need $B.Revoked 'nobody is told'
        $null = $s.Leave($B)
        need $s.Join($B, $A, $false) 'no join'
        run $s $B, $A
        need ((holds $s $A) -ceq 'mine') 'its open change is gone'
    }
    scenario 'way out: a join that was not finished' @() {
        # The list has the new device, which never heard of it. A new invite starts over, and the next list removes the entry.
        $s, $A, $B, $C = world
        $null = $s.Leave($C)
        $old = $C.Id
        $dead = $s.NewIdentity('never heard of it')
        need $s.MakeList($A, $dead, @(), '') 'no list'
        need $s.Remove($A, @($dead.deviceId, $old)) 'no list'
        need $s.Join($C, $A, $false) 'no join'
        save $s $C a x; $s.SyncAll()
        need ((values $s) -ceq 'x x x' -and -not $s.Server.List.Members.Contains($dead.deviceId) -and -not $s.Server.List.Members.Contains($old)) 'it does not go on'
    }
    scenario 'way out: a removal that nobody knows any more' @() {
        # The server and A go back to before the removal. The owner misses C there and removes it again.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $old = $s.Server.Copy(); $copy = $A.Copy()
        $null = $s.Steal($B)
        $g = $s.Steal($C); gone $s $A $g
        $s.Server.TakeListOf($old); $s.RestoreParts($A, @('state', 'keys'), $copy)
        need $s.Sync($A) 'the scenario'
        need $s.Remove($A, @($s.Ghosts.Keys)) 'it cannot be done again'
        save $s $A a new
        sound $s
        need (-not $s.GhostKeys($g).Contains($s.Server.Items.a.Key)) 'sealed with a key of the removed device'
    }
    scenario 'way out: an item without a place is written anew' @() {
        # No place for a hash. Any member writes the item, and a new device is not asked.
        $s, $A, $B, $C = world
        $s.SetPlaces(0)
        save $s $C a x; $s.SyncAll(); stolenlater $s $A $C $B; save $s $B a x2; run $s $A
        newcomer $s $B $C '' 'the item was written anew'
    }
    scenario 'way out: what a thief stored, and a backup from before' @() {
        # The items of a thief are removed on one device, then the server gets a backup from before.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $snap = $s.Server.Copy()
        $key = $C.List.Key
        $g = $s.Steal($C)
        $null = $s.Store('b', $s.Forged('b', $g, @{ Key = $key }), $true)
        run $s $A, $B; gone $s $A $g
        drop $s $A b; run $s $A, $B
        $s.RestoreServer($snap); run $s $A, $B
        need ((calm $s) -and $null -eq $s.Server.Items.b -and -not $s.Token($g)) 'it does not go away'
        goon $s $A $B
    }
    scenario 'way out: the highest number there is, and a backup from before' @() {
        # A server wrote the highest revision there is into its own database. A backup from before is the way out.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $snap = $s.Server.Copy()
        $key = $C.List.Key
        $g = $s.Steal($C)
        $null = $s.Store('a', $s.Forged('a', $g, @{ Key = $key; Revision = [long]::MaxValue }), $false)
        run $s $A; save $s $A a new
        sound $s
        need $A.Records.Count 'the scenario'
        $s.RestoreServer($snap)
        gone $s $A $g
        foreach ($i in 1..3) { foreach ($device in $A, $B) { run $s $device; if ($device.Conflicts.a) { $null = $s.Pick($device, 'a', "$($device.I)", 1) } } }
        sound $s
        need ($s.Server.Items.a.Revision -gt 1 -and $s.Server.Items.a.Revision -lt 10) 'the number stands against the backup'
        goon $s $A $B
    }
    scenario 'way out: a server that keeps a list back' @() {
        # The server is the thief's: it keeps the list back from B, which goes on with the old key. The way out is a new vault elsewhere.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $s.TellLie($s.Server.List, @(1), @{ Drops = $true })
        $g = $s.Steal($C); gone $s $A $g; run $s $B
        $read = $s.GhostKeys($g)
        need $read.Contains($B.Seal) 'the scenario'
        $null = $s.Leave($A)
        need $s.Join($A, $null, $true) 'no vault'
        run $s $A, $B
        need $B.Revoked 'nobody is told'
        $null = $s.Leave($B)
        need $s.Join($B, $A, $false) 'no join'
        run $s $B; save $s $B a new; run $s $A
        need ((holds $s $A) -ceq 'new' -and -not $read.Contains($s.Server.Items.a.Key)) 'it does not go on'
    }
    scenario 'a join signed twice, the first list shown late' @() {
        # A server shows the hidden first list of a join to the device that adds the same join again.
        $s, $A, $B, $C = world
        $null = $s.Leave($C)
        need $s.Remove($A, @($C.Id)) 'no list'
        $me = $s.NewIdentity('device 2')
        $first = $s.MakeList($A, $me, @(), 'hidden')
        $s.Server.List = $first
        $list = $s.MakeList($A, (twin $me $s), @(), '')
        sound $s
        need ([object]::ReferenceEquals($list, $first)) 'a device whose keys stand in the list is added again'
    }
    scenario 'another list is shown in the middle of a run' @() {
        # A knows that C was removed. B's greater list, made from an older one, still has C. The server shows A its own list first and B's later.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $old = $s.Server.List
        $g = $s.Steal($C)
        $s.TellLie($old, @(1), @{})
        gone $s $A $g
        need ($s.MakeList($B, $s.NewIdentity('one more'), @(), '') -and $s.MakeList($B)) 'no list'
        save $s $B a from-B
        $mem.List = $s.Lie.List
        need ($mem.List.Version -gt $A.List.Version) 'the scenario'
        $null = $s.Change($A, 'b', (V secret)); $s.Lie = $null
        inthemiddle $s $A { $s.TellLie($mem.List, @(0), @{}) }
        run $s $A
        need $mem.MiddleDone 'the scenario'
        sound $s
        need ($null -eq $s.Server.Items.b -or -not $s.GhostKeys($g).Contains($s.Server.Items.b.Key)) 'the removed device reads a new value'
    }
    scenario 'a list and a value are made while a run goes on' @() {
        # The owner makes a list on B and saves there while a run of A goes on. The run begins anew, and nobody is asked.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        inthemiddle $s $A { $null = $s.MakeList($B); save $s $B a y }
        run $s $A
        need (-not (has (waiting $s) 0a) -and (holds $s $A) -ceq 'y') 'the item waits although the list is there'
    }
    scenario 'a key that nobody has, and a run that begins anew' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $null = $s.Store('a', $s.Forged('a', $s.Steal($C), @{ Key = $s.NewKey(1) }), $true)
        $null = $s.Change($A, 'b', (V y)); run $s $A, $B
        sound $s
        need ((holds $s $B b) -ceq 'y' -and (waiting $s)) 'the other items stand still'
    }
    scenario 'a server that refuses each PUT' @() {
        # A server answers each PUT with 409 and shows what the device has seen already.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $s.TellLie($s.Server.List, @(0), @{ Refuses = $true })
        $null = $s.Change($A, 'a', (V y)); run $s $A
        need ($A.Records.Count -eq 1) 'the record is gone'
        need $A.Waits.Contains('a') 'nobody is told that it waits'
        $s.Lie = $null; run $s $A, $B
        need ((holds $s $B) -ceq 'y') 'it does not go on'
    }
    scenario 'a record accepted after the history was read' @() {
        # A's request was stored late, and B wrote on top of it, both after A had read the history. A finds its record there.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $record = $s.Change($A, 'a', (V y))
        inthemiddle $s $A -AfterItems {
            $envelope = [SimEnvelope]@{ Kind = 'item'; Revision = 2; EnvelopeHash = $s.NewHash(); Base = $record.content.Base; RecordId = $record.recordId; By = $A.Id; Key = $A.List.Key; UpdatedAt = $s.Time() }
            $s.Server.Items.a = $envelope; $s.Server.History.a.Add($envelope)
            run $s $B; save $s $B a z
        }
        run $s $A
        need ((server $s) -ceq 'z') 'the scenario'
        need (-not $A.Conflicts.Count -and (holds $s $A) -ceq 'z') 'a person is asked about a change that was accepted'
    }
    foreach ($how in 'note', 'value', 'removal') {
        scenario "a break between the vault and the last seen, then a $how" @($how) {
            # A takes NEW, and the run breaks off after its first write. Before the next run the person changes something on A. With a plan the
            # vault holds NEW before the change.
            param($How)
            $s, $A, $B, $C = world
            save $s $A a old; $s.SyncAll(); save $s $B a NEW
            $mem.Was = $s.StateOf($A, 'a').envelopeHash
            $s.Hook = { param($d) if ($d.I -eq 0 -and ($d.Plans.Count -or (holds $s $A) -ceq 'NEW' -or $s.StateOf($A, 'a').envelopeHash -cne $mem.Was)) { $mem.First = $true; Stop-Run } }
            run $s $A; $s.Hook = $null
            need $mem.First 'the scenario'
            $null = $s.Change($A, 'a', ($How -ceq 'removal' ? [SyncWorld]::Del : $How -ceq 'note' ? (owned) : (V own)))
            run $s $A, $B
            sound $s
            need ((conflicts $s) -or (server $s) -ceq 'NEW' -or ($How -cne 'note' -and -not $s.Off.one_step)) 'NEW is replaced on every device, and nobody is asked'
        }
    }
    foreach ($how in 'save', 'break') {
        scenario "a pick on a rewound item, and a $how before the vault holds it" @($how) {
            # The server goes back once, C goes on from there, the owner picks N on B. On A the value K was in force, and a note is changed before
            # the vault holds N.
            param($How)
            $s, $A, $B, $C = world
            save $s $A a x; $s.SyncAll()
            $snap = $s.Server.Copy()
            save $s $A a K; run $s $B; $s.RestoreServer($snap); save $s $C a N; run $s $B
            need $s.Pick($B, 'a', '1', 'N') 'the scenario'
            $mem.Was = $s.StateOf($A, 'a').envelopeHash
            $s.Hook = {
                param($d, $n, $what, $locked)
                if ($d.I -or $mem.First -or -not (($s.StateOf($A, 'a').envelopeHash -cne $mem.Was -and -not $A.Conflicts.Count) -or $A.Plans.Count -or $what -ceq 'before the lock')) { return }
                if ($How -ceq 'break') { $mem.First = $true; Stop-Run }
                if (-not $locked) { $mem.First = $true; $null = $s.Change($A, 'a', (owned)) }
            }
            run $s $A; $s.Hook = $null
            need $mem.First 'the scenario'
            if ($How -ceq 'break') { $null = $s.Change($A, 'a', (owned)) }
            $s.SyncAll()
            sound $s
            need ((conflicts $s) -or (values $s) -ceq 'N N N') 'the pick is undone, and nobody is asked'
        }
    }
    foreach ($how in 'save', 'break') {
        scenario "a save that broke off is sent, and a $how before the vault holds it" @($how) {
            # A save of S breaks off after its record. The run sends S, and a note is changed before the vault holds S.
            param($How)
            $s, $A, $B, $C = world
            save $s $A a old; $s.SyncAll()
            $null = $s.Change($A, 'a', (V S), @{ Stop = 'record' })
            $s.Hook = {
                param($d, $n, $what, $locked)
                if ($d.I -or $mem.First -or -not ($A.Plans.Count -or -not $A.Records.Count)) { return }
                if ($How -ceq 'break') { $mem.First = $true; Stop-Run }
                if (-not $locked) { $mem.First = $true; $null = $s.Change($A, 'a', (owned)) }
            }
            run $s $A; $s.Hook = $null
            need ($mem.First -or $How -ceq 'save') 'the scenario'
            if ($How -ceq 'break' -or -not $mem.First) { $null = $s.Change($A, 'a', (owned)) }
            $s.SyncAll()
            sound $s
            need ((values $s) -ceq 'S S S') 'the saved value is undone, and nobody is asked'
        }
    }
    scenario 'a large content discarded before a save joined the conflict' @() {
        # The conflict of a large content with a value that this device never held. The save after it waits to join.
        $s, $A, $B, $C = world
        $null = $s.Leave($A)
        $s.WriteVault($A, 'a', 'BIG', $null); save $s $B a from-B
        need $s.Join($A, $B, $false) 'no join'
        run $s $A
        need ($A.Conflicts.a -and (holds $s $A) -ceq 'BIG' -and $s.Value($s.StateOf($A, 'a').base) -ceq 'from-B') 'the scenario'
        $null = $s.Change($A, 'a', (V small)); $null = $s.Discard($A, 'a'); $s.SyncAll()
        sound $s
        need ((((envelope $s 0) -split ' ' | Sort-Object) -join ' ') -ceq 'from-B small') 'nobody is asked'
    }
    scenario 'a plan finished by a save' @() {
        # The run breaks off while the vault holds NEW without its notes. The save finishes that first, so its note comes to the others.
        $s, $A, $B, $C = world
        save $s $A a old; $s.SyncAll(); $null = $s.Change($B, 'a', (V NEW o p)); run $s $B
        $s.Hook = { param($d, $n, $what) if ($d.I -eq 0 -and $what -ceq 'in the plan: value') { Stop-Run } }
        run $s $A; $s.Hook = $null
        need $A.Plans.Count 'the scenario'
        $null = $s.Change($A, 'a', (note mine)); $s.SyncAll()
        sound $s
        need ((whole $s) -ceq '(NEW,o,mine) (NEW,o,mine) (NEW,o,mine)' -and (calm $s)) 'a note is gone, or a person is asked about half of a write'
    }
    $places = [ordered]@{
        'a plan broken off, and a value written past Strongbox' = 'take a value', 'plan written', 'nothing', 'past Strongbox: a value'
        'a plan that keeps a value, broken off, and the item vanishes' = 'take, and a value was written past Strongbox', 'plan written', 'nothing', 'past Strongbox: gone'
        'a plan broken off in the middle, a value written past Strongbox, then a note' = 'take a value', 'in the plan: last seen', 'a note', 'past Strongbox: a value'
        'a plan that waits for the history, broken off, then a note' = 'take, and the notes were lost', 'in the plan: last seen', 'a note', 'nothing'
        'a pick on an item that waits, broken off anywhere, then a note' = 'a pick on an item that waits, with an unread value, choice 1', '', 'a note', 'nothing'
        'a plan that does not open' = 'take a value', 'in the plan: value', 'nothing', 'the plan is damaged'
    }
    foreach ($name in $places.Keys) { scenario $name $places[$name] { param($Name, $Where, $Save, $Then) atplaces $Name $Where $Save $Then } }

    scenario 'a vault put back alone' @() {
        $s, $A, $B, $C = world
        save $s $A a old; $s.SyncAll()
        $copy = $A.Copy()
        save $s $B a NEW; run $s $A
        $A.Vault = $copy.Vault.Clone(); $A.Manifest = $copy.Manifest.Clone(); run $s $A
        need ((holds $s $A) -ceq 'NEW' -and (calm $s)) 'a known, older content stays on the device'
        drop $s $A a; run $s $A
        $A.Vault = $copy.Vault.Clone(); $A.Manifest = $copy.Manifest.Clone(); run $s $A
        need (-not (holds $s $A) -and (calm $s)) 'a removed item stays'
    }
    scenario 'a content that is too large' @() {
        # One is refused when it is saved. One that was written past Strongbox waits, with the changes after it, until a person discards it.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); $null = $s.Change($A, 'a', (V BIG))
        need (-not $A.Records.Count) 'saved'
        $s.WriteVault($A, 'a', 'BIG', $null); $null = $s.Change($A, 'a', (V small)); save $s $A b y; run $s $B
        sound $s
        need ((holds $s $B) -ceq 'x' -and (holds $s $B b) -ceq 'y' -and $A.Records.Count) 'the scenario'
        $null = $s.Discard($A, 'a'); run $s $A, $B
        need ((holds $s $B) -ceq 'small' -and -not $A.Records.Count -and (calm $s)) 'it does not go on'
    }
    scenario 'a content that is too large in a conflict' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); $s.WriteVault($A, 'a', 'BIG', $null); run $s $A
        need ($A.Conflicts.a -and (holds $s $A) -ceq 'x') 'the scenario'
        $null = $s.Change($A, 'a', (V small)); save $s $B a from-B; run $s $A
        need (-not $s.Pick($A, 'a', '0', 1)) 'a pick cannot hold the large one'
        $null = $s.Discard($A, 'a')
        sound $s
        need (has (envelope $s 0) small) 'the small one is gone'
        need $s.Pick($A, 'a', '0', 'small') 'no pick'
        $s.SyncAll()
        need ((values $s) -ceq 'small small small' -and (calm $s)) 'it does not go on'
    }
    scenario 'a payload without the form' @() {
        # No JSON, neither value nor deleted, above the size, or a name and a project that are split in another way.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $key = $C.List.Key
        $null = $s.Store('a', $s.Forged('a', $s.Steal($C), @{ Key = $key; Formless = $true }), $true); run $s $A
        sound $s
        need ((holds $s $A) -ceq 'x' -and (waiting $s)) 'it was taken'
        need (answer $s $A 0) 'no pick'
        run $s $B
        need ((holds $s $B) -ceq 'x') 'it does not go on'
    }
    scenario 'a value saved after the choices were shown' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        junk $s $s.Steal($C); run $s $A
        need (-not $s.Answer($A, 'a', 0, { $null = $s.Change($A, 'a', (V mine)) })) 'a pick goes over a value saved since'
        sound $s
        need (has (names $s $s.Choices($A, 'a')) mine) 'it is not offered'
    }
    $own = 'a pick in its own conflict: the kept one'
    $other = "a pick in the conflict of another: the server's"
    $decided = [ordered]@{
        'a pick, and before it a run brings a value' = $own, 'a run brings a value'
        'a pick, and before it a run brings a value, its plan broke off' = $own, 'a run brings a value, its plan broke off'
        'a pick, and before it a run brings a removal' = $own, 'a run brings a removal'
        'a pick in the conflict of another, and before it a run brings a value' = $other, 'a run brings a value'
        'a pick in the conflict of another, and before it the value that this device keeps is picked' = $other, 'it is picked elsewhere'
        'a pick on an item that waits, and before it the removal of an earlier record is made again' = 'a pick on an item that waits, with a removal and a record, choice 0', 'it is removed here'
        'a value typed on a page, and before it a run brings one' = 'a value made on a page that shows a value', 'a run brings a value'
        'a removal on a page, and before it a run brings a value' = 'a removal made on a page that shows a value', 'a run brings a value, its plan broke off'
        'an earlier value brought back, and before it a run brings one' = 'bringing an earlier value back', 'a run brings a value'
        'a large content discarded, and before it another is written' = 'discarding a large content in the vault', 'past Strongbox: a large value'
        'an envelope set aside, and before it another takes its place' = 'setting aside', 'another envelope that does not open'
    }
    foreach ($name in $decided.Keys) { scenario $name $decided[$name] { param($Name, $Gap) atplaces $Name '' 'nothing' $Gap gap } }
    $refused = [ordered]@{
        'the vault refuses the notes of a value for good' = 'take a value with other notes', 'notes', 'nothing', 'each'
        'the same, and the device leaves and joins' = 'take a value with other notes', 'notes', 'a list is made', 'each'
        'the conflict file cannot be written' = 'conflict', 'conflict', 'nothing', 'each'
        'nothing of an item can be written, and the device leaves and joins' = 'a save joins', 'conflict', 'a list is made', 'all'
    }
    foreach ($name in $refused.Keys) { scenario $name $refused[$name] { param($Name, $What, $Then, $How) atplaces $Name $What 'nothing' $Then $How } }

    scenario 'no record of joining can be made for one item' @() {
        $s, $A, $B, $C = world
        $null = $s.Leave($A)
        $s.WriteVault($A, 'a', 'x', $null); $s.WriteVault($A, 'b', 'y', $null)
        $s.Wall = { param($d, $n, $what) $d.I -eq 0 -and $n -ceq 'a' -and $what -ceq 'record' }
        need $s.Join($A, $B, $false) 'no join'
        run $s $A, $B
        need ((holds $s $B b) -ceq 'y' -and $null -eq $s.Server.Items.a) 'one item holds up joining'
        save $s $B a N; run $s $A
        need ((holds $s $A) -ceq 'x') 'the item does not wait'
        $s.Wall = $null; run $s $A
        sound $s
        need (((envelope $s 0).Split(' ') | Sort-Object | Join-String -Separator ' ') -ceq 'N x') 'nobody is asked'
    }
    scenario 'a request for one item gets no answer' @() {
        $s, $A, $B, $C = world
        $null = $s.Change($A, 'a', (V x)); $null = $s.Change($A, 'b', (V y))
        $s.Wall = { param($d, $n, $what) $n -ceq 'a' -and $what -ceq 'request' }
        run $s $A, $B
        need ((holds $s $B b) -ceq 'y') 'one item holds up another'
        $s.Wall = $null; $s.SyncAll()
        need ((values $s) -ceq 'x x x') 'it does not go on'
    }
    scenario 'a save whose notes are refused, corrected' @() {
        # The vault refuses the notes of a save each time. A person saves the item anew.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll()
        $s.Wall = { param($d, $n, $what) $d.I -eq 0 -and $n -ceq 'a' -and $what -ceq 'notes' -and @($A.Records.content.Value) -cnotcontains 'S2' }
        $null = $s.Change($A, 'a', (V S bad))
        need $A.Records.Count 'the scenario'
        need $s.Change($A, 'a', (V S2 good)) 'it cannot be corrected'
        $s.Wall = $null; $s.SyncAll()
        sound $s
        need ((values $s) -ceq 'S2 S2 S2' -and (calm $s)) 'it does not go on'
    }
    scenario 'a value written past Strongbox while a plan is carried out' @() {
        foreach ($where in 'plan written', 'in the plan: value', 'in the plan: notes', 'in the plan: entry', 'in the plan: last seen') {
            $s, $A, $B, $C = world
            $null = $s.Change($A, 'a', (V x o p)); $s.SyncAll(); $null = $s.Change($B, 'a', (V N o2 p2)); run $s $B
            $mem.Where = $where
            $s.Hook = { param($d, $n, $what) if ($d.I -eq 0 -and $what -ceq $mem.Where) { $s.Hook = $null; $s.WriteVault($A, 'a', 'W', $null) } }
            run $s $A
            need ($null -eq $s.Hook) 'the scenario'
            run $s $A
            need (has (envelope $s 0) W) 'a value written past Strongbox is gone'
        }
    }
    scenario 'a discard that closes the conflict' @() {
        $s, $A, $B, $C = world
        $null = $s.Leave($A)
        $s.WriteVault($A, 'a', 'BIG', $null); save $s $B a from-B
        need $s.Join($A, $B, $false) 'no join'
        run $s $A; $null = $s.Discard($A, 'a')
        need ((holds $s $A) -ceq 'from-B' -and -not $A.Conflicts.Count) 'the vault is empty where the server has a value'
        $null = $s.Change($A, 'a', (V small)); $s.SyncAll()
        sound $s
    }
    scenario 'a pick beside an open record on an item that waits' @() {
        # The server has N, A holds the record S, and the item waits. The person picks one of the two and is not asked again.
        foreach ($want in 'N', 'S') {
            $s, $A, $B, $C = world
            save $s $A a x; $s.SyncAll(); save $s $B a N; $null = $s.Change($A, 'a', (V S))
            junk $s $s.Steal($C); run $s $A
            need (answer $s $A $want) 'no pick'
            need ((holds $s $A) -ceq $want -and -not $A.Conflicts.Count -and -not $A.Records.Count) 'the same question comes again'
            run $s $B
            need ((holds $s $B) -ceq $want -and (calm $s)) 'it did not arrive'
        }
    }
    foreach ($how in 'a change', 'a removal', 'an earlier value') {
        scenario "$how over a last seen value that is not visible" @($how) {
            # The page shows a value that was written past Strongbox. The server has N, which the page does not show.
            param($How)
            $s, $A, $B, $C = world
            save $s $A a N; $s.SyncAll(); $s.WriteVault($A, 'a', 'W', $null)
            $made = if ($How -ceq 'an earlier value') { $s.Change($A, 'a', (V X), @{ Shown = $s.Sight($A, 'a'); Rule = 'shown_back' }) } else { $s.Page($A, 'a', ($How -ceq 'a removal' ? [SyncWorld]::Del : (V X)), '') }
            need $made 'refused'
            $s.SyncAll()
            sound $s
        }
    }
    foreach ($how in 'a change', 'a removal', 'an earlier value') {
        scenario "$how, and before it a value that was only counted becomes the last seen" @($how) {
            # The page shows the unsent S and counts the older L. Then S is sent, and B puts L back on purpose.
            param($How)
            $s, $A, $B, $C = world
            save $s $A a x; save $s $A a L; $s.SyncAll(); $null = $s.Change($A, 'a', (V S))
            $sight = $s.Sight($A, 'a')
            $s.Hook = { param($d, $n, $what) if ($what -ceq 'shown' -and $d.I -eq 0) { $s.Hook = $null; run $s $A, $B; save $s $B a L; run $s $A } }
            $made = if ($How -ceq 'an earlier value') { $s.Gap($A, 'a'); $s.Change($A, 'a', (V x), @{ Shown = $sight; Rule = 'shown_back' }) } else { $s.Page($A, 'a', ($How -ceq 'a removal' ? [SyncWorld]::Del : (V X)), '') }
            need ($null -eq $s.Hook) 'the scenario'
            $s.SyncAll()
            sound $s
            need (-not $made -and (values $s) -ceq 'L L L') 'it goes over a value that was only counted'
            need $s.Page($A, 'a', (V X), '') 'refused although it is visible now'
            $s.SyncAll()
            sound $s
            need ((values $s) -ceq 'X X X' -and (calm $s)) 'it does not go on'
        }
    }
    scenario 'a pick, and before it a value that was only counted becomes the last seen' @() {
        # A pick counts the oldest kept value L. Before it is made, B puts L back on purpose.
        $s, $A, $B, $C = world
        $s.ShownLimit = 2
        save $s $A a x; $s.SyncAll(); save $s $B a N; save $s $A a L; $null = $s.Change($A, 'a', (V K)); run $s $A
        need ($A.Conflicts.a.kept.Count -eq 2) 'the scenario'
        $s.Hook = { param($d, $n, $what) if ($what -ceq 'shown' -and $d.I -eq 0) { $s.Hook = $null; save $s $B a L; run $s $A } }
        $made = $s.Pick($A, 'a', '0', 1)
        need ($null -eq $s.Hook) 'the scenario'
        sound $s
        need (-not $made -and (server $s) -ceq 'L') 'a pick goes over a value that was only counted'
    }
    scenario 'a pick with more choices than fit, beside an own value' @() {
        # Two choices are shown. A picks in the conflict of B while its own S waits, and S is sent just before the pick.
        $s, $A, $B, $C = world
        $s.ShownLimit = 2
        save $s $A a x; $s.SyncAll(); save $s $C a N; save $s $B a K; run $s $A
        $s.Wall = { param($d, $n, $what) $d.I -eq 0 -and $n -ceq 'a' -and $what -ceq 'request' }
        $null = $s.Change($A, 'a', (V S))
        $s.Hook = { param($d, $n, $what) if ($what -ceq 'shown' -and $d.I -eq 0) { $s.Hook = $null; $s.Wall = $null } }
        $null = $s.Pick($A, 'a', '1', { param($Values) $mem.Saw = $Values -join ' '; 0 })
        need ($null -eq $s.Hook) 'the scenario'
        $s.SyncAll()
        sound $s
        need ($mem.Saw -ceq 'N S') 'its own value is only counted'
    }
    scenario 'a pick on an item that waits, and before it a value that was only counted becomes the last seen' @() {
        # A has K in force, the older kept value L, and N on the server below an envelope that does not open. L is only counted. B picks L, A
        # takes it, and the server goes back to that envelope.
        $s, $A, $B, $C = world
        $s.ShownLimit = 2
        save $s $A a x; $s.SyncAll(); save $s $B a N; save $s $A a L; $null = $s.Change($A, 'a', (V K)); run $s $A
        junk $s $s.Steal($C)
        $snap = $s.Server.Copy()
        $made = $s.Answer($A, 'a', 0, {
                param($Seen)
                $mem.Left = names $s $Seen.Left
                need (answer $s $B 0) 'the scenario'
                save $s $B a L; run $s $A
                need ((server $s) -ceq 'L' -and $s.StateOf($A, 'a').base -ceq $s.Server.Items.a.Base) 'the scenario'
                $s.RestoreServer($snap)
            })
        need (has $mem.Left L) 'the scenario'
        need (-not $made) 'a pick goes over a value that was only counted'
    }
    scenario 'a change, and before it a value that was only counted is saved here' @() {
        # The page shows W2, saved over W, which was written past Strongbox, and counts S, which waits to be sent. Then a program saves S again.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); $null = $s.Change($A, 'a', (V S)); $s.WriteVault($A, 'a', 'W', $null); $null = $s.Change($A, 'a', (V W2))
        $s.Hook = { param($d, $n, $what) if ($what -ceq 'shown' -and $d.I -eq 0) { $s.Hook = $null; $null = $s.Change($A, 'a', (V S)) } }
        $made = $s.Page($A, 'a', (V X), '')
        need ($null -eq $s.Hook) 'the scenario'
        $s.SyncAll()
        sound $s
        need (-not $made -and (values $s) -ceq 'S S S') 'it goes over a value that was only counted'
    }
    scenario 'a conflict that does not open, discarded' @() {
        # The file of a conflict does not open. Its envelope on the server holds N, K2 and K1. K1 stands nowhere else.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); save $s $B a N; save $s $A a K1; $null = $s.Change($A, 'a', (V K2)); run $s $A
        need ((envelope $s 0) -ceq 'N K2 K1') 'the scenario'
        $s.Tear($A, 'a'); save $s $A b y; run $s $B
        need ((holds $s $B b) -ceq 'y') 'one item holds up another'
        need ((envelope $s 0) -ceq 'N K2 K1') 'the envelope is gone while the conflict does not open'
        need (-not $s.Pick($A, 'a', '0', 1)) 'a pick beside it'
        need $s.DiscardTorn($A, 'a') 'not discarded'
        run $s $A
        need ((envelope $s 0) -ceq 'N K2 K1') 'a choice is gone'
        need ((holds $s $A) -ceq 'N') 'what is in force'
        need $s.Pick($A, 'a', '0', 'K1') 'no pick'
        $s.SyncAll()
        sound $s
        need ((values $s) -ceq 'K1 K1 K1' -and (calm $s)) 'it does not go on'
    }
    scenario 'a kept value of a plan that is dropped' @() {
        # The kept value W of a plan whose last write is refused. The server's content stays in force, and the first comparison sets the mark.
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); save $s $B a N; $s.WriteVault($A, 'a', 'W', $null)
        $s.Wall = { param($d, $n, $what) $d.I -eq 0 -and $n -ceq 'a' -and $what -ceq 'conflict' -and -not $A.Waits.Count }
        run $s $A
        $conflict = $A.Conflicts.a
        need ($conflict -and $conflict.inForce -ceq 'server' -and $null -eq $conflict.comparedWith -and (kept $s $A) -ceq 'W' -and $A.Waits.Contains('a')) 'the scenario'
        $s.Wall = $null; run $s $A
        need ((holds $s $A) -ceq 'N' -and $A.Conflicts.a.comparedWith -eq $s.Server.Items.a.Revision -and (envelope $s 0) -ceq 'N W') 'it does not go on'
    }
    scenario 'a list that cannot be written' @() {
        # C is removed. A cannot write the new list, so it sends nothing with the key that C holds.
        $s, $A, $B, $C = world
        $g = $s.Steal($C); gone $s $B $g
        $s.Wall = { param($d, $n, $what) $d.I -eq 0 -and $what -ceq 'list' }
        $null = $s.Change($A, 'a', (V S)); run $s $A
        need ($null -eq $s.Server.Items.a -and $A.Records.Count) 'it goes on with the old list'
        $s.Wall = $null; run $s $A, $B
        need ((holds $s $B) -ceq 'S' -and -not $s.GhostKeys($g).Contains($s.Server.Items.a.Key)) 'it does not go on'
    }
}
