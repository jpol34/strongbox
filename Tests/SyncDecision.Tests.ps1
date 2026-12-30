#Requires -Version 7.0
#Requires -Modules Pester

BeforeDiscovery {
    # The table is read from the protocol itself, so a changed cell there fails here.
    $lines = [IO.File]::ReadAllLines((Join-Path $PSScriptRoot '..' 'docs' 'SYNC-API.md'))
    $top = [Array]::FindIndex($lines, [Predicate[string]] { $args[0].StartsWith('| Record | ', [StringComparison]::Ordinal) })
    if ($top -lt 0) { throw 'docs/SYNC-API.md has no table that starts with "| Record |".' }
    function Split-Row([string] $Line) { , @($Line.Trim().Trim('|').Split('|').Trim()) }
    $columns = @((Split-Row $lines[$top]) | Select-Object -Skip 1)
    $cells = for ($i = $top + 2; $lines[$i].StartsWith('|'); $i++) {
        $row = Split-Row $lines[$i]
        for ($c = 0; $c -lt $columns.Count; $c++) {
            @{ Row = $row[0]; Column = $columns[$c]; Text = $row[$c + 1] }
        }
    }
    $cells = @($cells)
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'Error.ps1')
    . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'SyncDecision.ps1')

    function New-Known([long] $Revision = 0, $EnvelopeHash = $null, [bool] $IsRemoval = $false, $HeldBase = $null) {
        [pscustomobject]@{ Revision = $Revision; EnvelopeHash = $EnvelopeHash; IsRemoval = $IsRemoval; HeldBase = $HeldBase }
    }
    function New-Entry([long] $Revision, $EnvelopeHash) { [pscustomobject]@{ Revision = $Revision; EnvelopeHash = $EnvelopeHash } }
    function New-Server([long] $Revision = 0, $EnvelopeHash = $null, $Base = $null, [bool] $IsRemoval = $false, $History = @()) {
        [pscustomobject]@{ Revision = $Revision; EnvelopeHash = $EnvelopeHash; Base = $Base; IsRemoval = $IsRemoval; History = $History }
    }
    function New-Record([string] $Action, $Base, [long] $BasedOn = 0, $BasedOnHash = $null, [bool] $IsPick = $false, $After = $null) {
        [pscustomobject]@{ Action = $Action; BasedOn = $BasedOn; BasedOnHash = $BasedOnHash; After = $After; IsPick = $IsPick; Base = $Base }
    }
    function Get-Action($Record, $Server, $Known) { (Resolve-StrongboxSyncAction -Record $Record -Server $Server -Known $Known).Action }

    # What a cell of the document says for one input. A cell in words that are not known here fails.
    function Get-Expected([string] $Text, [bool] $SameContent, [bool] $ServerHasValue) {
        if ($Text -cmatch '^`([a-z-]+)`$') { return $Matches[1] }
        if ($Text -cmatch '^same content: `([a-z-]+)`; else `([a-z-]+)`$') { return $SameContent ? $Matches[1] : $Matches[2] }
        if ($Text -cmatch '^a value: `([a-z-]+)`; (?:a tombstone:|else) `([a-z-]+)`$') { return $ServerHasValue ? $Matches[1] : $Matches[2] }
        throw "A cell of docs/SYNC-API.md is not understood: $Text"
    }

    # Every input that can be: what was seen last, what the server has, whether its history has the last seen one,
    # what the vault holds, and each kind of record on each base. Contents are x, y and the removal.
    function Get-Combination {
        $nothing = @{ Revision = 0; Hash = $null; Base = $null; Removal = $false }
        $envelopes = foreach ($revision in 4, 5, 6) {
            foreach ($letter in $revision -eq 5 ? ('k', 'm') : , 'k') {
                foreach ($base in 'x', 'y', 'gone') {
                    @{ Revision = $revision; Hash = "$revision$letter$base"; Base = $base; Removal = $base -eq 'gone' }
                }
            }
        }
        $seen = @($nothing) + @($envelopes | Where-Object { $_.Hash -in '5kx', '5kgone' })
        $records = @($null) + @(foreach ($base in 'x', 'y', 'gone') {
                foreach ($pick in $false, $true) {
                    foreach ($on in @($nothing) + @($envelopes | Where-Object { $_.Hash -in '4kx', '5kx', '5kgone', '5mx' })) {
                        @{ Base = $base; Pick = $pick; On = $on }
                    }
                }
            })
        foreach ($known in $seen) {
            foreach ($server in @($nothing) + @($envelopes)) {
                foreach ($hasLast in $known.Revision ? ($true, $false) : , $false) {
                    $isLast = $known.Revision -gt 0 -and $server.Hash -eq $known.Hash
                    if ($isLast -and -not $hasLast) { continue }
                    $column = if ($known.Revision -and ($server.Revision -lt $known.Revision -or -not $hasLast)) { 'Rewound' }
                    elseif (-not $server.Revision) { 'Nothing' }
                    elseif ($isLast) { 'As last seen' }
                    elseif ($server.Removal) { 'Newer tombstone' }
                    else { 'Newer value' }
                    foreach ($held in $null, 'x', 'y') {
                        foreach ($record in $records) {
                            $history = @(
                                if ($hasLast) { New-Entry $known.Revision $known.Hash }
                                if ($server.Revision -and -not $isLast) { New-Entry $server.Revision $server.Hash }
                                New-Entry 0 'kept')
                            $hasValue = $server.Revision -gt 0 -and -not $server.Removal
                            if ($record) {
                                $based = $record.On.Hash -eq $known.Hash
                                $row = ($record.Pick ? 'pick' : $record.Base -eq 'gone' ? 'remove' : 'set') +
                                    ($based ? ', based on the last seen' : ', based on an older one')
                                $same = $record.Base -eq $server.Base
                            }
                            else {
                                $row = 'none'
                                $same = if ($held) { $held -eq $server.Base } elseif ($known.Removal) { -not $hasValue } else { $true }
                            }
                            [pscustomobject]@{
                                Row = $row; Column = $column; Same = $same; HasValue = $hasValue
                                Record = $record ? (New-Record ($record.Base -eq 'gone' ? 'remove' : 'set') $record.Base $record.On.Revision $record.On.Hash $record.Pick) : $null
                                Server = New-Server $server.Revision $server.Hash $server.Base $server.Removal $history
                                Known  = New-Known $known.Revision $known.Hash $known.Removal $held
                            }
                        }
                    }
                }
            }
        }
    }
    $script:byCell = @{}
    foreach ($group in Get-Combination | Group-Object { "$($_.Row)/$($_.Column)" }) { $byCell[$group.Name] = $group.Group }
}

Describe 'The table of "What a device sends"' {
    It 'has the seven rows and five states that the inputs below reach, and no other' -ForEach @{ Cells = $cells } {
        $Cells.Count | Should -Be 35
        @($Cells | ForEach-Object { "$($_.Row)/$($_.Column)" } | Sort-Object) | Should -Be @($byCell.Keys | Sort-Object)
    }

    It '<Row> / <Column>: <Text>' -ForEach $cells {
        $inputs = $byCell["$Row/$Column"]
        $inputs | Should -Not -BeNullOrEmpty
        $reached = foreach ($one in $inputs) {
            $answer = Resolve-StrongboxSyncAction -Record $one.Record -Server $one.Server -Known $one.Known
            $expected = Get-Expected $Text $one.Same $one.HasValue
            if ($answer.Action -cne $expected -or -not $answer.Reason) {
                throw "$($answer.Action) and not ${expected}: $($one | ConvertTo-Json -Depth 5 -Compress)"
            }
            $expected
        }
        # Both forms of a cell that names two were met.
        $named = @([regex]::Matches($Text, '`([a-z-]+)`') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        @($reached | Sort-Object -Unique) | Should -Be $named
    }
}

Describe 'The states of the server' {
    BeforeAll {
        $script:last = New-Entry 5 'five'
        $script:known = New-Known 5 'five' $false 'mine'
    }

    It 'counts <Name> as rewound' -ForEach @(
        @{ Name = 'a lower revision, though the history has the last seen one'; Revision = 4; Hash = 'four'; Has = $true }
        @{ Name = 'the same revision with another envelope'; Revision = 5; Hash = 'other'; Has = $false }
        @{ Name = 'a missing item'; Revision = 0; Hash = $null; Has = $false }
        @{ Name = 'a missing item whose history is still shown'; Revision = 0; Hash = $null; Has = $true }
        @{ Name = 'a higher revision whose history lacks the last seen one'; Revision = 9; Hash = 'nine'; Has = $false }
        @{ Name = 'a higher revision whose history has another envelope under that number'; Revision = 9; Hash = 'nine'; Has = $false; Also = 'other' }
    ) {
        $history = @(if ($Has) { $last }; if ($Also) { New-Entry 5 $Also }; if ($Revision) { New-Entry $Revision $Hash })
        $server = New-Server $Revision $Hash ($Revision ? 'theirs' : $null) $false $history
        $answer = Resolve-StrongboxSyncAction -Record $null -Server $server -Known $known
        $answer.Action | Should -BeExactly 'conflict'
        $answer.Reason | Should -Match 'Rewound'
    }

    It 'takes a higher revision whose history has the last seen one' {
        Get-Action $null (New-Server 9 'nine' 'theirs' $false @($last, (New-Entry 9 'nine'))) $known | Should -BeExactly 'take'
    }

    It 'counts another envelope of the same revision as a newer value when the history has both, which only a lying server can cause' {
        Get-Action $null (New-Server 5 'other' 'theirs' $false @($last, (New-Entry 5 'other'))) $known | Should -BeExactly 'take'
    }

    It 'needs no history for an item that is as last seen' {
        Get-Action $null (New-Server 5 'five' 'mine' $false $null) $known | Should -BeExactly 'none'
    }

    It 'keeps numbers apart that a floating-point number cannot' {
        $high = [long]::MaxValue
        $server = New-Server ($high - 1) 'below' 'theirs' $false @((New-Entry $high 'five'), (New-Entry ($high - 1) 'below'))
        Get-Action $null $server (New-Known $high 'five' $false 'mine') | Should -BeExactly 'conflict'
        $server = New-Server $high 'top' 'theirs' $false @((New-Entry ($high - 1) 'five'), (New-Entry $high 'top'))
        Get-Action $null $server (New-Known ($high - 1) 'five' $false 'mine') | Should -BeExactly 'take'
    }

    It 'takes no missing item for a removal' {
        $answer = Resolve-StrongboxSyncAction -Record $null -Server (New-Server) -Known $known
        $answer.Action | Should -BeExactly 'conflict'
        Get-Action $null (New-Server) (New-Known 0 $null $false 'mine') | Should -BeExactly 'none'
    }

    It 'puts a value back that the device merely lost' {
        Get-Action $null (New-Server 4 'four' 'theirs' $false @(New-Entry 4 'four')) (New-Known 5 'five') | Should -BeExactly 'equal'
        Get-Action $null (New-Server 4 'four' 'theirs' $false @(New-Entry 4 'four')) (New-Known 5 'five' $true) | Should -BeExactly 'conflict'
    }
}

Describe 'What a record is based on' {
    It 'is the last seen envelope and not its number' {
        $server = New-Server 2 'second' 'theirs' $false @((New-Entry 1 'first'), (New-Entry 2 'second'))
        $known = New-Known 2 'second' $false 'theirs'
        Get-Action (New-Record set 'mine' 2 'lost') $server $known | Should -BeExactly 'conflict'
        Get-Action (New-Record set 'mine' 2 'second') $server $known | Should -BeExactly 'send'
        Get-Action (New-Record remove 'gone' 2 'lost') $server $known | Should -BeExactly 'conflict'
        Get-Action (New-Record set 'mine' 2 'lost' $true) $server $known | Should -BeExactly 'ask-again'
    }

    It 'compares hashes and contents letter by letter' {
        # Compared by culture, a text with a zero-width joiner equals the one without it.
        $joined = "ab$([char]0x200D)c"
        $server = New-Server 2 'abc' 'abc' $false @(New-Entry 2 'abc')
        foreach ($other in $joined, 'ABC') {
            Get-Action (New-Record set 'mine' 2 $other) $server (New-Known 2 'abc') | Should -BeExactly 'conflict'
            Get-Action (New-Record set $other) $server (New-Known) | Should -BeExactly 'conflict'
            Get-Action $null $server (New-Known 2 $other $false 'mine') | Should -BeExactly 'conflict'
            Get-Action $null (New-Server 3 'top' 'theirs' $false @((New-Entry 2 $other), (New-Entry 3 'top'))) (New-Known 2 'abc' $false 'mine') |
                Should -BeExactly 'conflict'
        }
    }
}

Describe 'Runs of two devices' {
    It 'asks about a newer revision with the content of the last seen one, unless the change is that content' {
        $server = New-Server 6 'six' 'x' $false @((New-Entry 5 'five'), (New-Entry 6 'six'))
        $known = New-Known 5 'five' $false 'x'
        Get-Action (New-Record set 'x' 5 'five') $server $known | Should -BeExactly 'equal'
        Get-Action (New-Record set 'y' 5 'five') $server $known | Should -BeExactly 'conflict'
        Get-Action (New-Record set 'x' 5 'five' $true) $server $known | Should -BeExactly 'ask-again'
    }

    It 'has no conflict when both removed one secret' {
        $server = New-Server 6 'six' 'gone' $true @((New-Entry 5 'five'), (New-Entry 6 'six'))
        Get-Action (New-Record remove 'gone' 5 'five') $server (New-Known 5 'five') | Should -BeExactly 'equal'
    }

    It 'sends a name that is added again after its removal' {
        $server = New-Server 6 'six' 'gone' $true @(New-Entry 6 'six')
        Get-Action (New-Record set 'x' 6 'six') $server (New-Known 6 'six' $true 'x') | Should -BeExactly 'send'
    }

    It 'never sends a removed secret again from a device that left and joined again' {
        $server = New-Server 6 'six' 'gone' $true @((New-Entry 5 'five'), (New-Entry 6 'six'))
        Get-Action (New-Record set 'x') $server (New-Known 0 $null $false 'x') | Should -BeExactly 'conflict'
        # Once the conflict is kept, the tombstone is the last seen.
        Get-Action (New-Record set 'x') $server (New-Known 6 'six' $true 'x') | Should -BeExactly 'conflict'
        Get-Action $null $server (New-Known 6 'six' $true 'x') | Should -BeExactly 'none'
    }
}

Describe 'An input that cannot be' {
    BeforeAll {
        function Get-Valid {
            @{
                Record = New-Record set 'mine' 5 'five'
                Server = New-Server 6 'six' 'theirs' $false @((New-Entry 5 'five'), (New-Entry 6 'six'))
                Known  = New-Known 5 'five' $false 'mine'
            }
        }
    }

    It 'throws on <Part>.<Field> = <Value>' -ForEach @(
        foreach ($field in 'Record.BasedOn', 'Server.Revision', 'Known.Revision') {
            foreach ($value in -1, $null, '5', 5.0, $true) { @{ Part = $field.Split('.')[0]; Field = $field.Split('.')[1]; Value = $value } }
        }
        foreach ($field in 'Record.IsPick', 'Server.IsRemoval', 'Known.IsRemoval') {
            foreach ($value in $null, 'False', 0) { @{ Part = $field.Split('.')[0]; Field = $field.Split('.')[1]; Value = $value } }
        }
        foreach ($field in 'Record.BasedOnHash', 'Server.EnvelopeHash', 'Known.EnvelopeHash', 'Record.Base', 'Server.Base') {
            foreach ($value in $null, '', 7) { @{ Part = $field.Split('.')[0]; Field = $field.Split('.')[1]; Value = $value } }
        }
        foreach ($value in '', 7) { @{ Part = 'Known'; Field = 'HeldBase'; Value = $value } }
        foreach ($value in $null, 'Set', 'pick', '', "se$([char]0x200D)t") { @{ Part = 'Record'; Field = 'Action'; Value = $value } }
        @{ Part = 'Server'; Field = 'History'; Value = $null }
        @{ Part = 'Server'; Field = 'History'; Value = 'five' }
    ) {
        $all = Get-Valid
        $all[$Part].$Field = $Value
        { Resolve-StrongboxSyncAction @all } | Should -Throw -ErrorId 'StrongboxSyncInputUnfit*' -ExpectedMessage "*$Field*"
    }

    It 'throws when <Part>.<Field> is not there' -ForEach @(
        foreach ($field in 'Action', 'BasedOn', 'BasedOnHash', 'After', 'IsPick', 'Base') { @{ Part = 'Record'; Field = $field } }
        foreach ($field in 'Revision', 'EnvelopeHash', 'Base', 'IsRemoval', 'History') { @{ Part = 'Server'; Field = $field } }
        foreach ($field in 'Revision', 'EnvelopeHash', 'IsRemoval', 'HeldBase') { @{ Part = 'Known'; Field = $field } }
    ) {
        $all = Get-Valid
        $all[$Part].PSObject.Properties.Remove($Field)
        { Resolve-StrongboxSyncAction @all } | Should -Throw -ErrorId 'StrongboxSyncInputUnfit*' -ExpectedMessage "*$Part.$Field*"
    }

    It 'throws on <Name>' -ForEach @(
        @{ Name = 'a hash without a revision in what was last seen'; Change = { $args[0].Known.Revision = 0 } }
        @{ Name = 'a hash without a revision on the server'; Change = { $args[0].Server.Revision = 0 } }
        @{ Name = 'a hash without a revision in a record'; Change = { $args[0].Record.BasedOn = 0 } }
        @{ Name = 'a content where the server has nothing'; Change = { $args[0].Server = New-Server 0 $null 'theirs' } }
        @{ Name = 'a removal where the server has nothing'; Change = { $args[0].Server = New-Server 0 $null $null $true } }
        @{ Name = 'a removal last seen where nothing was'; Change = { $args[0].Known = New-Known 0 $null $true } }
        @{ Name = 'one envelope with two numbers in the history'; Change = { $args[0].Server.History[0].Revision = 4 } }
        @{ Name = 'one envelope with two numbers in a record'; Change = { $args[0].Record.BasedOn = 4 } }
        @{ Name = 'one envelope that is a removal and a value'; Change = { $args[0].Server = New-Server 5 'five' 'gone' $true @(New-Entry 5 'five') } }
        @{ Name = 'a set with the content of a removal'; Change = { $args[0].Server.IsRemoval = $true; $args[0].Record.Base = 'theirs' } }
        @{ Name = 'a removal with the content of a value'; Change = { $args[0].Record.Action = 'remove'; $args[0].Record.Base = 'theirs' } }
        @{ Name = 'a held value with the content of a removal'; Change = { $args[0].Server.IsRemoval = $true; $args[0].Known.HeldBase = 'theirs' } }
        @{ Name = 'an entry of the history without a hash'; Change = { $args[0].Server.History[0].EnvelopeHash = $null } }
        @{ Name = 'another envelope of the last seen revision without a history'; Change = { $args[0].Server.Revision = 5; $args[0].Server.History = $null } }
        @{ Name = 'a record that still waits for an earlier one'; Change = { $args[0].Record.After = 'earlier' } }
    ) {
        $all = Get-Valid
        & $Change $all
        { Resolve-StrongboxSyncAction @all } | Should -Throw -ErrorId 'StrongboxSyncInputUnfit*'
    }

    It 'names the cell when the row and the state are known' {
        $all = Get-Valid
        $all.Record.Action = 'remove'
        $all.Record.Base = 'theirs'
        { Resolve-StrongboxSyncAction @all } | Should -Throw -ExpectedMessage "*'remove, based on the last seen' / 'Newer value'*"
    }

    It 'answers the input that the others were made from, also as hashtables' {
        $all = Get-Valid
        Get-Action $all.Record $all.Server $all.Known | Should -BeExactly 'conflict'
        $server = @{ Revision = 6; EnvelopeHash = 'six'; Base = 'mine'; IsRemoval = $false; History = @(@{ Revision = 5; EnvelopeHash = 'five' }, @{ Revision = 6; EnvelopeHash = 'six' }) }
        $known = @{ Revision = 5; EnvelopeHash = 'five'; IsRemoval = $false; HeldBase = $null }
        Get-Action $all.Record $server $known | Should -BeExactly 'equal'
    }

    It 'counts an item as rewound when the history that the server shows is empty: <Name>' -ForEach @(
        @{ Name = 'a greater revision'; Revision = 9; EnvelopeHash = 'nine'; Base = 'theirs'; Action = 'conflict' }
        @{ Name = 'another envelope of the last seen revision'; Revision = 5; EnvelopeHash = 'other'; Base = 'theirs'; Action = 'conflict' }
        @{ Name = 'the last seen envelope, with the same content'; Revision = 5; EnvelopeHash = 'five'; Base = 'mine'; Action = 'equal' }
        @{ Name = 'nothing'; Revision = 0; EnvelopeHash = $null; Base = $null; Action = 'conflict' }
    ) {
        $known = New-Known 5 'five' $false 'mine'
        foreach ($empty in @(), [Collections.Generic.List[object]]::new()) {
            $server = [pscustomobject]@{ Revision = [long]$Revision; EnvelopeHash = $EnvelopeHash; Base = $Base; IsRemoval = $false; History = $empty }
            $answer = Resolve-StrongboxSyncAction -Record $null -Server $server -Known $known
            $answer.Action | Should -BeExactly $Action
            $answer.Reason | Should -BeExactly "'none' / 'Rewound'"
        }
    }

    It 'knows the states as the document describes them' {
        $document = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..' 'docs' 'SYNC-API.md'))
        foreach ($sentence in "- **Rewound:** the server's revision is below the one this device last saw, or the server's history does not hold the same envelope.",
            '- **Nothing:** no envelope, and this device never saw one.',
            'and the `envelopeHash` tells whether that is still the last seen one, not the revision.') {
            $document.Contains($sentence, [StringComparison]::Ordinal) | Should -BeTrue -Because $sentence
        }
    }
}
