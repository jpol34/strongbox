# One small run for each cell of the table under "What a device sends" in docs/SYNC-API.md. Where the answer of a cell depends on the content there
# are two. Uses SyncScenarios.ps1.

function Get-SyncCell {
    # The table as the document has it. A pair is the answer for the same content (or a removed item) and the one for another (or a value).
    $table = [ordered]@{
        'none'                           = 'none', 'none', 'take', 'take', @('equal', 'conflict')
        'set, based on the last seen'    = 'send', 'send', @('equal', 'conflict'), 'conflict', @('equal', 'conflict')
        'set, based on an older one'     = 'conflict', @('equal', 'conflict'), @('equal', 'conflict'), 'conflict', @('equal', 'conflict')
        'remove, based on the last seen' = 'equal', @('equal', 'send'), 'conflict', 'equal', @('equal', 'conflict')
        'remove, based on an older one'  = 'equal', @('equal', 'conflict'), 'conflict', 'equal', @('equal', 'conflict')
        'pick, based on the last seen'   = 'send', 'send', 'ask-again', 'ask-again', 'ask-again'
        'pick, based on an older one'    = 'ask-again', 'ask-again', 'ask-again', 'ask-again', 'ask-again'
    }
    $columns = 'Nothing', 'As last seen', 'Newer value', 'Newer tombstone', 'Rewound'
    foreach ($row in $table.Keys) {
        for ($at = 0; $at -lt $columns.Count; $at++) {
            $answers = @($table[$row][$at])
            for ($which = 0; $which -lt $answers.Count; $which++) {
                @{ Row = $row; Column = $columns[$at]; Action = $answers[$which]; IsSame = $answers.Count -gt 1 -and $which -eq 0 }
            }
        }
    }
}

function Invoke-SyncCell([string] $Row, [string] $Column, [string] $Action, [bool] $IsSame) {
    # Brings A into the cell, lets it run and settles the end. Throws what does not hold.
    $script:mem = @{}
    $s = New-SyncWorld
    $A, $B, $C = $s.Devices
    $kind = $Row.Split(',')[0]
    $isOlder = $Row.EndsWith('older one')
    $isTombstone = $IsSame -and $kind -ceq 'remove'

    $first = $s.Server.Copy()
    if ($Column -cne 'Nothing' -or $isOlder) { save $s $A a x; $s.SyncAll() }
    if ($isTombstone -and $Column -ceq 'Rewound') { drop $s $A a; $s.SyncAll() }
    $before = $s.Server.Copy()
    if ($Column -ceq 'Rewound') { save $s $A a k; $s.SyncAll() }
    if ($isTombstone -and $Column -ceq 'As last seen' -and -not $isOlder) { drop $s $A a; $s.SyncAll() }

    if ($kind -cne 'none') {
        $was = $A.Copy()
        if ($kind -ceq 'remove') {
            if (-not (holds $s $A)) { $s.WriteVault($A, 'a', 'w', $null) }
            drop $s $A a
        }
        else {
            $value = if ($IsSame) { @{ 'As last seen' = 'm'; 'Newer value' = 'n'; 'Rewound' = 'x' }[$Column] } else { 'r' }
            $base = $s.Content($value, $null, $null)
            $server = $s.Server.Items.a ? $s.Server.Items.a.Base : $s.Removed
            $null = $s.Change($A, 'a', $base, ($kind -ceq 'pick' ? @{ IsPick = $true; Settles = @($server, $base); Also = @() } : @{}))
        }
        need ($A.Records.Count -eq 1) 'the scenario'
        if ($isOlder) {
            # The device goes on without the record, and then gets it back.
            $late = $A.Copy()
            $s.RestoreParts($A, @('records', 'vault'), $was)
            if ($Column -ceq 'Nothing') { $A.State.Remove('a') }
            elseif ($isTombstone -and $Column -ceq 'As last seen') { drop $s $B a; run $s $B, $A }
            else { save $s $B a m; run $s $A }
            $s.RestoreParts($A, @('records'), $late)
        }
    }
    switch ($Column) {
        'Nothing' { if ($isOlder) { $s.RestoreServer($first) } }
        'Newer value' { save $s $B a n }
        'Newer tombstone' { drop $s $B a; run $s $B }
        'Rewound' {
            $s.RestoreServer($before)
            if ($kind -ceq 'none' -and $IsSame) { $s.WriteVault($A, 'a', 'x', $null) }
        }
    }
    $SimCells.Clear()
    $A.DoneFor.Clear()                                          # an item at rest is asked about once more
    need $s.Sync($A) 'no run'
    $wanted = "'$Row' / '$Column': $Action"
    need $SimCells[$wanted] "not $wanted, but $($SimCells.Keys -join '; ')"
    $wrong = $s.Verdict()
    need (-not $wrong) $wrong
}
