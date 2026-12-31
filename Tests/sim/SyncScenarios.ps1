# The fixed scenarios of the simulation in SyncModel.ps1. A test dot-sources that file, then this one, and calls Initialize-SyncSim.
#
# In a scenario $s is the world and $A, $B and $C are its devices 0 to 2. A hook runs inside of the methods of the world and sees their
# variables, so what a hook remembers stands in $mem, a name that no method uses.

function Initialize-SyncSim {
    param([Parameter(Mandatory)] [string] $Private)
    $script:SimReal = Import-SyncReal -Folder $Private
    # The key of the examples in docs/SYNC-API.md.
    $script:SimOwner = & $SimReal['ConvertFrom-StrongboxOwnerKey'] -Key (ConvertTo-SecureString 'AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYUCULBOGAZDINRYHI6D4QA' -AsPlainText -Force)
    $script:SimThief = & $SimReal.Module { New-StrongboxSigningKey }
    $script:SimOff = @()
    $script:SimCells = & $SimReal.Module { $SimCells }      # the cells of the table that were reached, with the answer
    $script:SimWorlds = [Collections.Generic.List[object]]::new()
}

function New-SyncWorld {
    param([int] $Seed = 1, [switch] $IsEmpty)
    $world = [SyncWorld]::new($SimReal, $Seed, $SimOff)
    $world.OwnerPair = $SimOwner
    $world.Thief = $SimThief
    $SimWorlds.Add($world)
    if ($IsEmpty) { return $world }
    $world.Quiet = $true
    foreach ($one in $world.Devices) { need $world.Join($one, ($one.I ? $world.Devices[0] : $null), $false) 'no join' }
    $world.SyncAll()
    $world
}

function Invoke-SyncSeed {
    # One random run. Returns what is wrong, or nothing. With Log also every step of it.
    param([int] $Seed, [int] $Steps, [switch] $Log)
    $script:mem = @{}
    $world = New-SyncWorld -Seed $Seed -IsEmpty
    $SimWorlds.Clear()
    if ($Log) { $world.Log = [Collections.Generic.List[string]]::new() }
    $wrong = try { $world.Run($Steps) } catch { "$($_.Exception.Message) $($_.ScriptStackTrace)" }
    if ($wrong) { @("seed $Seed, $Steps steps: $wrong") + @($world.Log | Where-Object { $_ }) }
}

function Invoke-SyncScenario($Scenario) {
    # Throws what does not hold.
    $script:mem = @{}
    $SimWorlds.Clear()
    $with = $Scenario.With
    $null = & $Scenario.Block @with
}

# ---- words of the scenarios

function need($Is, [string] $What) { if (-not $Is) { throw [SimFail]::new($What) } }
function world { $new = New-SyncWorld; @($new) + $new.Devices }
function V($Value, $OwnerNote, $Purpose) { @{ V = $Value; O = $OwnerNote; P = $Purpose } }
function K($Value) { V $Value ([SyncWorld]::AsIs) ([SyncWorld]::AsIs) }
function note([string] $Purpose = 'a note') { V ([SyncWorld]::AsIs) ([SyncWorld]::AsIs) $Purpose }
function owned([string] $OwnerNote = 'a note') { V ([SyncWorld]::AsIs) $OwnerNote ([SyncWorld]::AsIs) }
function save($World, $Device, [string] $Name, [string] $Value, [switch] $NoSync) {
    $null = $World.Change($Device, $Name, (K $Value))
    if (-not $NoSync) { $null = $World.Sync($Device) }
}
function drop($World, $Device, [string] $Name) { $null = $World.Change($Device, $Name, [SyncWorld]::Del) }
function run($World, $Devices) { foreach ($one in $Devices) { $null = $World.Sync($one) } }
function holds($World, $Device, [string] $Name = 'a') { $world.Value($World.Held($Device, $Name)) }
function values($World, [string] $Name = 'a') { @(foreach ($one in $World.Devices) { (holds $World $one $Name) ?? '-' }) -join ' ' }
function whole($World, [string] $Name = 'a') { @(foreach ($one in $World.Devices) { $World.Show($World.Held($one, $Name)) }) -join ' ' }
function server($World, [string] $Name = 'a') {
    $item = $World.Server.Items[$Name]
    if ($null -eq $item) { '-' } elseif ($item.Base -ceq $World.Removed) { 'DEL' } else { $World.Value($item.Base) }
}
function conflicts($World) { @(foreach ($one in $World.Devices) { foreach ($name in $one.Conflicts.Keys | Sort-Object) { "$($one.I)$name" } }) -join ' ' }
function waiting($World) { @(foreach ($one in $World.Waiting()) { "$($one[0].I)$($one[1])" }) -join ' ' }
function calm($World) { -not (conflicts $World) -and -not (waiting $World) }
function names($World, $Bases) { @(foreach ($base in $Bases) { $base -ceq $World.Removed ? 'DEL' : $World.Value($base) }) -join ' ' }
function kept($World, $Device) { names $World @($Device.Conflicts.a.kept.content.Base | Where-Object { $_ }) }
function envelope($World, [string] $Slot) { names $World @($World.Server.Conflicts["a|$Slot"]) }
function past($World, [string] $Name = 'a') { names $World @($World.Server.History[$Name].Bases) }
function has([string] $Words, [string] $Word) { $Words.Split(' ') -ccontains $Word }
function answer($World, $Device, $Choice) { $World.Answer($Device, 'a', $Choice) }
function gone($World, $By, $Who) { need ($null -ne $World.RemoveGhost($By, $Who, '')) 'not removed' }
function rejoin($World, $Device, $By) {
    $null = $World.Leave($Device)
    $Device.Revoked = $false
    need $World.Join($Device, $By, $false) 'no join'
}
function clears($Device) { $Device.Vault.Clear(); $Device.Manifest.Clear() }
function sound($World) { need (-not $World.Fault()) $World.Fault() }
function Stop-Run { throw [SimStop]::new('the run breaks off here') }

function cutoff {
    # All agree on x, C is stolen and removed, A and B know it. Returns the world, A, B and the ID of the thief.
    $new = New-SyncWorld
    $one, $two, $three = $new.Devices
    save $new $one a x
    $new.SyncAll()
    $id = $new.Steal($three)
    gone $new $one $id
    run $new $one, $two
    $new, $one, $two, $id
}
function forkworld {
    # The server is restored to a list with C, and B, which slept, makes two lists from it.
    $new = New-SyncWorld
    $one, $two, $three = $new.Devices
    save $new $one a x
    $new.SyncAll()
    $old = $new.Server.Copy()
    $id = $new.Steal($three)
    gone $new $one $id
    save $new $one a y
    $new.Server.TakeListOf($old)
    need ($new.MakeList($two) -and $new.MakeList($two)) 'no list'
    $new, $one, $two, $id
}
function goon($World, $One, $Two, [int] $Runs = 3) {
    # The two devices still work together, and no thief reads what they write.
    $null = $World.Change($One, 'a', (V new-a))
    $null = $World.Change($Two, 'b', (V new-b))
    for ($i = 0; $i -lt $Runs; $i++) { run $World $One, $Two }
    sound $World
    foreach ($device in $One, $Two) { need ((holds $World $device a) -ceq 'new-a' -and (holds $World $device b) -ceq 'new-b') 'nothing goes on' }
    foreach ($id in $World.Ghosts.Keys) {
        need (-not $World.Server.List.Members.Contains($id)) 'a stolen device is a member'
        foreach ($name in 'a', 'b') { need (-not $World.GhostKeys($id).Contains($World.Server.Items[$name].Key)) 'sealed with a key of a removed device' }
    }
}
function stillx($World, $One, $Two, [string] $What) {
    run $World $Two, $One, $Two, $One
    sound $World
    need ((holds $World $One) -ceq 'x' -and (holds $World $Two) -ceq 'x') $What
}
function inthemiddle($World, $Device, [switch] $AfterItems, [scriptblock] $Block) {
    # The block runs once, after the run of the device has read the list, or the items too.
    $mem.Middle = $Block; $mem.MiddleFor = $Device; $mem.MiddleDone = $false; $mem.MiddleLate = [bool]$AfterItems
    $World.Middle = { param($d, $often) if ([object]::ReferenceEquals($d, $mem.MiddleFor) -and -not $mem.MiddleDone -and -not ($mem.MiddleLate -and $often)) { $mem.MiddleDone = $true; $null = & $mem.Middle } }
}
function offered($World, $Device, [string] $Want, [string] $Choice) {
    # All of Want is offered, in this order. After the pick each honest device holds the choice, and nobody is asked again.
    $got = names $World $World.Choices($Device, 'a')
    need ($got -ceq $Want) "offered $got, not $Want"
    need (answer $World $Device $Choice) 'no choice'
    sound $World
    foreach ($i in 0, 1) { run $World $World.Live() }
    need (calm $World) 'asked again about what was shown'
    foreach ($one in $World.Live()) { need ((holds $World $one) -ceq $Choice) 'the pick did not arrive' }
}

function Get-SyncScenario {
    # Every fixed scenario: File 1 is the first model and 2 the owner model, Name is the one it has there.
    $list = [Collections.Generic.List[object]]::new()
    $file = 1
    function scenario([string] $Name, [object[]] $With, [scriptblock] $Block) { $list.Add([pscustomobject]@{ File = $file; Name = $Name; With = $With; Block = $Block }) }

    scenario 'round 1: a stale writer puts an old value back' @() {
        $s, $A, $B, $C = world
        save $s $B a old; $s.SyncAll(); save $s $B a new; $s.SyncAll()
        $rev = $s.Server.Items.a.Revision
        $s.WriteVault($A, 'a', 'old', $null); $s.SyncAll()
        need ((values $s) -ceq 'new new new' -and $s.Server.Items.a.Revision -eq $rev) 'old value back'
    }
    scenario 'round 1: a stale writer drops an item made again' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); drop $s $A a; $s.SyncAll()
        save $s $A a y; $s.SyncAll(); $s.WriteVault($B, 'a', $null, $null); $s.SyncAll()
        need ((values $s) -ceq 'y y y') 'item not put back'
    }
    scenario 'round 2: a removed item put back where only the removal arrived' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); drop $s $A a; $s.SyncAll()
        $s.WriteVault($B, 'a', 'x', $null); $s.SyncAll()
        need ((values $s) -ceq '- - -' -and -not (conflicts $s)) 'removed item stays back'
    }
    scenario 'round 2: one name made on two devices' @() {
        $s, $A, $B, $C = world
        save $s $A a x -NoSync; save $s $B a y -NoSync; run $s $A, $B
        need ((conflicts $s) -ceq '1a' -and (server $s) -ceq 'x') 'no conflict for one name made twice'
        need $s.Pick($C, 'a', '1', 'y') 'no pick'
        $s.SyncAll()
        need ((values $s) -ceq 'y y y' -and -not (conflicts $s)) 'pick did not arrive'
    }
    scenario 'round 2: a new name against a tombstone' @() {
        $s, $A, $B, $C = world
        save $s $A a x; drop $s $A a; run $s $A
        save $s $B a y -NoSync; run $s $B, $C
        need ((conflicts $s) -ceq '1a' -and (server $s) -ceq 'DEL' -and $null -eq (holds $s $C)) 'tombstone overwritten'
    }
    scenario 'round 2: a rejoined device does not resend a removed secret' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); $null = $s.Leave($B); drop $s $A a; run $s $A
        need $s.Join($B, $A, $false) 'no join'
        run $s $B, $C
        need ((server $s) -ceq 'DEL' -and (conflicts $s) -ceq '1a' -and $null -eq (holds $s $C)) 'removed secret sent again'
    }
    scenario 'round 2: a restored server that passed the number' @() {
        $s, $A, $B, $C = world
        foreach ($i in 1..5) { save $s $A a "x$i" }
        run $s $B
        $snap = $s.Server.Copy()
        save $s $A a x6; save $s $A a x7; $s.RestoreServer($snap)
        foreach ($i in 0..2) { save $s $B a "b$i" }
        run $s $A
        need ((conflicts $s) -ceq '0a' -and (holds $s $A) -ceq 'x7') "A's value is not an open conflict"
        need $s.Pick($A, 'a', '0', 'x7') 'no pick'
        $s.SyncAll()
        need ((values $s) -ceq 'x7 x7 x7' -and -not (conflicts $s)) 'one pick did not settle it'
    }
    scenario 'round 2: a wrong pick brought back' @() {
        $s, $A, $B, $C = world
        save $s $A a right -NoSync; save $s $B a wrong -NoSync; run $s $B, $A
        need $s.Pick($A, 'a', '0', 'wrong') 'no pick'
        $s.SyncAll()
        need ((values $s) -ceq 'wrong wrong wrong') 'pick'
        need $s.BringBack($A, 'a', $s.Content('right', $null, $null)) 'the losing value is not in the history'
        $s.SyncAll()
        need ((values $s) -ceq 'right right right' -and -not (conflicts $s)) 'it did not stay'
    }
    scenario 'worked run: slept for a week' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); save $s $C a c -NoSync; save $s $B a y; run $s $C
        need ((conflicts $s) -ceq '2a') "no conflict for the sleeper's record"
        need $s.Pick($B, 'a', '2', 'y') 'no pick'
        save $s $B a z; run $s $C
        need (-not $C.Conflicts.Count -and (holds $s $C) -ceq 'z') 'a picked conflict stays open after a later change'
    }
    scenario 'worked run: an old value put back, item unchanged' @() {
        $s, $A, $B, $C = world
        save $s $A a x1; save $s $A a x2; $s.SyncAll(); $s.WriteVault($A, 'a', 'x1', $null); $s.SyncAll()
        need ((values $s) -ceq 'x2 x2 x2' -and -not (conflicts $s)) 'old value stays'
    }
    scenario 'worked run: leaves and joins again' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); rejoin $s $B $A; run $s $B
        need (-not (conflicts $s) -and (holds $s $B) -ceq 'x') 'same content is not equal after joining'
    }
    scenario 'worked run: a stop between record, vault and clearing' @() {
        foreach ($stop in 'record', 'value', 'notes') {
            $s, $A, $B, $C = world
            save $s $A a x; $s.SyncAll(); $null = $s.Change($A, 'a', (V y o1 p), @{ Stop = $stop }); $s.SyncAll()
            need ((whole $s) -ceq '(y,o1,p) (y,o1,p) (y,o1,p)' -and -not (conflicts $s)) "stop after $stop"
            sound $s
        }
    }
    scenario 'worked run: a pick while the item changes' @() {
        $s, $A, $B, $C = world
        save $s $A a x -NoSync; save $s $B a y -NoSync; run $s $A, $B
        $choices = $s.Server.Conflicts['a|1']
        save $s $C a z -NoSync; run $s $C
        save $s $A a w
        $null = $s.Change($B, 'a', $choices[1], @{ Settles = $choices; Also = @($choices[0]); IsPick = $true })
        run $s $B
        need ((server $s) -ceq 'w' -and $B.Conflicts.Count) 'a stale pick was sent'
        need (has (kept $s $B) y) "the refused pick's value is not kept"
    }
    foreach ($isDone in $false, $true) {
        scenario "round 3 B1: a writer between two saves, $($isDone ? 'first one done' : 'no sync')" @($isDone) {
            param($IsDone)
            $s, $A, $B, $C = world
            save $s $A a V1 -NoSync:(-not $IsDone)
            $s.WriteVault($A, 'a', 'W', $null)
            $record = $s.Change($A, 'a', (K V2))
            need ($record.before.Value -ceq 'W') 'W is not the before of the second record'
            $s.SyncAll()
            need ((has (past $s) W) -or (has "$(kept $s $A) $(kept $s $B) $(kept $s $C)" W)) 'W is gone'
        }
    }
    foreach ($who in 0, 1) {
        foreach ($choice in 'x5', 'x7') {
            scenario "round 3 B2: one pick by $('AB'[$who]), $($choice -ceq 'x5' ? "server's" : "A's") value" @($who, $choice) {
                param($Who, $Choice)
                $s, $A, $B, $C = world
                foreach ($i in 1..5) { save $s $A a "x$i" }
                $s.SyncAll()
                $snap = $s.Server.Copy()
                save $s $A a x6; save $s $A a x7; $s.RestoreServer($snap); run $s $A
                need ((conflicts $s) -ceq '0a') 'no conflict after the restore'
                need $s.Pick($s.Devices[$Who], 'a', '0', $Choice) 'the conflict is not listed'
                $s.SyncAll()
                need ((values $s) -ceq "$Choice $Choice $Choice" -and -not (conflicts $s)) 'one pick did not settle it'
            }
        }
    }
    scenario 'round 3 B3: a rewound item without a record settles' @() {
        $s, $A, $B, $C = world
        save $s $A a x1; $s.SyncAll()
        $snap = $s.Server.Copy()
        save $s $A a x2; $s.SyncAll(); $s.RestoreServer($snap); run $s $B
        need $s.Pick($B, 'a', '1', 'x2') 'no pick'
        run $s $B
        need (-not $B.Conflicts.Count -and (server $s) -ceq 'x2') 'a pick on a rewound item does not settle it'
    }
    scenario 'round 3 B4: a manifest entry made before the save' @() {
        $s, $A, $B, $C = world
        $s.EntryThenSave($A, 'a'); $s.SyncAll()
        $all = @((whole $s).Split(' ') | Select-Object -Unique)
        need (-not (conflicts $s) -and $all.Count -eq 1 -and $C.Manifest.a.purpose) 'purpose lost'
    }
    scenario 'round 3 B4: a save that gives no note' @() {
        $s, $A, $B, $C = world
        $null = $s.Change($A, 'a', (V x o1 p1)); run $s $A; $null = $s.Change($A, 'a', (K y)); $s.SyncAll()
        need ((whole $s) -ceq '(y,o1,p1) (y,o1,p1) (y,o1,p1)') 'a note that was not given is gone'
    }
    scenario 'round 3 B4: a notes-only change' @() {
        $s, $A, $B, $C = world
        $null = $s.Change($A, 'a', (V x o1 p1)); $s.SyncAll(); $null = $s.Change($B, 'a', (V ([SyncWorld]::AsIs) o2 p2)); $s.SyncAll()
        need ((whole $s) -ceq '(x,o2,p2) (x,o2,p2) (x,o2,p2)') 'notes did not arrive'
    }
    foreach ($edit in 'a save that dropped metadata', 'the manifest edited past the lock') {
        scenario "round 3 B4: $edit" @($edit) {
            param($Edit)
            $s, $A, $B, $C = world
            $null = $s.Change($A, 'a', (V x o1 p1)); $s.SyncAll()
            if ($Edit.StartsWith('a save')) { $s.WriteVault($A, 'a', 'x', $null) } else { $A.Manifest.a = [pscustomobject]@{ purpose = 'edited' } }
            $found = $s.Held($A, 'a')
            $s.SyncAll()
            need ((whole $s) -ceq '(x,o1,p1) (x,o1,p1) (x,o1,p1)') 'notes not put back'
            need (-not (conflicts $s) -and -not $s.Broke) 'a conflict over notes'
            need $s.Server.History.a.Bases.Contains($found) 'the found notes are not in the history'
        }
    }
    scenario "round 3 B5: a revoked device's choices brought back" @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); save $s $B a kept-on-b -NoSync; save $s $A a y; run $s $B
        need ((conflicts $s) -ceq '1a') 'no conflict'
        need $s.Remove($A, @($B.Id)) 'not removed'
        $B.Revoked = $true
        save $s $A a z; run $s $C
        need ((holds $s $C) -ceq 'z' -and -not $C.Conflicts.Count) 'an item with a conflict envelope does not sync'
        need $s.BringBack($A, 'a', $s.Content('kept-on-b', $null, $null)) "the revoked device's value cannot be read"
        run $s $C
        need ((holds $s $C) -ceq 'kept-on-b') 'it did not arrive'
    }
    scenario 'model seed 19446: a second restore drops a kept envelope' @() {
        $s, $A, $B, $C = world
        save $s $A a v
        $snap = $s.Server.Copy()
        $null = $s.Change($A, 'a', (V v o1 ([SyncWorld]::AsIs))); run $s $A
        $s.RestoreServer($snap); save $s $A a w
        $found = $s.Content('v', 'o1', $null)
        need $s.InHistory($found) 'the found notes are not in the history'
        $s.RestoreServer($snap); $s.WriteVault($A, 'a', 'v', 'o1'); run $s $A
        need (-not $s.Lost -and ($s.InHistory($found) -or $s.OnDevices().Contains($found))) '`seen` vouched for a content that stands nowhere'
    }
    scenario 'round 3 S1: an accepted record and an older conflict file' @() {
        $s, $A, $B, $C = world
        save $s $A a x -NoSync; save $s $B a y -NoSync; run $s $B, $A
        $choices = $s.Server.Conflicts['a|0']
        $older = $A.Conflicts.Clone()
        $s.WriteVault($A, 'a', 'W', $null); run $s $A                      # W joins the conflict after the list was read
        $s.WriteVault($A, 'a', 'W', $null)                                 # an old writer puts W back before the pick
        $record = $s.Change($A, 'a', $choices[1], @{ Settles = $choices; Also = @($choices[0]); IsPick = $true })
        $s.Send($A, 'a', [pscustomobject]@{ RecordId = $record.recordId; ExpectedRevision = $s.Server.Items.a.Revision; AlsoKeep = @($record.alsoKeep | Where-Object { -not $_.IsRemoval }) })
        $A.Conflicts = $older                                              # the conflicts are put back before the record is cleared
        run $s $A
        $w = $s.Content('W', $null, $null)
        need (-not $s.Lost -and ($s.InHistory($w) -or $s.OnDevices().Contains($w))) 'the accepted record took W with it'
    }
    scenario 'round 3 S4: the removal in force after leaving' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $s.SyncAll(); save $s $B a b -NoSync; drop $s $A a; run $s $A, $B
        $B.Conflicts.a = $B.Conflicts.a.PSObject.Copy()
        $B.Conflicts.a.inForce = 'server'                                  # the server's removal is in force on B
        run $s $B
        need ($null -eq (holds $s $B)) 'the removal is not in force'
        $null = $s.Leave($B)
        $s.Server.Items = @{}; $s.Server.History = @{ a = [SimHistory]::new(); b = [SimHistory]::new() }; $s.Server.Conflicts = @{}; $s.Server.ConflictOf = @{}; $s.Server.ConflictSize = @{}
        rejoin $s $A $C
        save $s $A a other
        need $s.Join($B, $A, $false) 'no join'
        run $s $B
        need ($null -eq (holds $s $B)) 'the value in force changed with the server'
    }
    scenario 'round 3 B2: an open conflict picked before its device wakes' @() {
        $s, $A, $B, $C = world
        save $s $A a x1; $s.SyncAll(); save $s $B a y -NoSync; save $s $A a x2; run $s $B, $C
        need ((conflicts $s) -ceq '1a') 'no conflict'
        $snap = $s.Server.Copy()
        save $s $A a x3; run $s $B                                         # B's comparison is now above the copy
        $s.RestoreServer($snap)
        rejoin $s $C $A
        run $s $C
        need $s.Pick($C, 'a', '1', 0) 'the conflict is not listed'
        run $s $B
        $left = kept $s $B
        need (-not (has $left y) -and (has $left x3)) 'the one pick did not settle the value it chose against'
    }
    scenario 'round 3 S5: a stopped first run' @() {
        $s, $A, $B, $C = world
        save $s $A a x; $null = $s.Leave($B); $s.WriteVault($B, 'a', 'x', $null)
        need $s.Join($B, $A, $false) 'no join'
        $s.Hook = { param($d, $n, $what, $locked) if ($what -ceq 'records of joining made') { Stop-Run } }
        run $s $B
        $s.Hook = $null
        need $B.Records.Count 'the scenario'
        $B.Records.Clear(); save $s $A a x2; run $s $B
        need (-not $B.Bare.Count -and -not (conflicts $s) -and (holds $s $B) -ceq 'x2') 'a needless conflict'
    }
    scenario 'round 3 S6: an accepted record put back' @() {
        $s, $A, $B, $C = world
        $record = $s.Change($A, 'a', (K x)); run $s $A; save $s $A a y
        $A.Records.Add($record); run $s $A
        need (-not $s.Broke -and $A.State.a.revision -eq $s.Server.Items.a.Revision) 'the last seen revision went back'
    }

    $file = 2
    . Add-OwnerScenario
    $list
}
