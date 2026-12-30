#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $savedHome = $env:STRONGBOX_HOME
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1') -Force

    $script:nameOf = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)

    function Get-Hash {
        # A made-up hash: the same for the same name and key, and Get-Name turns it back.
        param([string] $Name, [string] $Key = 'one')
        $bytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$Key/$Name"))
        $hash = [System.Convert]::ToHexString($bytes).ToLowerInvariant()
        $nameOf[$hash] = $Name
        $hash
    }

    function Get-Name { param([object[]] $Hash) @(foreach ($one in $Hash) { if ($one) { $nameOf[$one] } else { '?' } }) -join ' ' }

    function New-Content {
        param([string] $Name, [string] $Origin = 'record', [string] $Time = "time of $Name", [string] $Key = 'one')
        [pscustomobject]@{ Base = Get-Hash $Name $Key; IsRemoval = $Name -ceq 'DEL'; Origin = $Origin; Time = $Time }
    }

    function New-Envelope {
        param(
            [string] $Name, [long] $Revision = 1, [long] $Entry = $Revision, [string] $Kind = 'item',
            [bool] $Opens = $true, [bool] $Counts = $true, [string] $Maker = 'device-b'
        )
        [pscustomobject]@{
            Entry = $Entry; Revision = $Revision; Kind = $Kind; Opens = $Opens; Counts = $Opens -and $Counts; Maker = $Maker
            UpdatedAt = "stored $Revision"; Content = $Opens ? (New-Content $Name 'server') : $null
        }
    }

    function New-Item23 {
        param($Own, [string[]] $Others, $Conflict, $Theirs, $Current, [object[]] $History)
        [pscustomobject]@{
            Own = $Own ? (New-Content $Own) : $null
            Others = @($Others | Where-Object { $_ } | ForEach-Object { New-Content $_ })
            Conflict = $Conflict ? [pscustomobject]@{
                Server = $Conflict[0] ? (New-Content $Conflict[0] 'server') : $null
                Kept = @(for ($at = 1; $at -lt $Conflict.Count; $at++) { New-Content $Conflict[$at] 'outside' })
            } : $null
            Theirs = $Theirs; Current = $Current; History = @($History | Where-Object { $_ })
        }
    }

    function New-Theirs {
        param([string[]] $Names, [bool] $IsFormer)
        [pscustomobject]@{ Maker = 'device-c'; IsFormer = $IsFormer; Choices = @($Names | ForEach-Object { $_ ? (New-Content $_) : $null }) }
    }

    function Get-List {
        param($Item, [hashtable] $With = @{})
        InModuleScope Strongbox -Parameters @{ Item = $Item; With = $With } { param($Item, $With) Get-StrongboxChoiceList -Item $Item @With }
    }

    function New-Held {
        param([string[]] $Contents, $Own, $LastSeen, [string] $Envelope, $Waiting, [string[]] $RecordIds = @(), [string] $Key = 'one')
        [pscustomobject]@{
            Contents = [string[]]@($Contents | Where-Object { $_ } | ForEach-Object { Get-Hash $_ $Key })
            Own = $Own ? (Get-Hash $Own $Key) : $null
            LastSeen = $Envelope ? [pscustomobject]@{
                envelopeHash = Get-Hash $Envelope 'envelope'; base = Get-Hash $LastSeen $Key; deleted = $LastSeen -ceq 'DEL'
            } : $null
            RecordIds = $RecordIds
            Waiting = $Waiting ? (Get-Hash $Waiting 'envelope') : $null
        }
    }

    function Edit-Null {
        # A copy of the object with each null inside it, at any depth, in the form that another caller hands over.
        param($Object, [string] $Form)
        if ($Form -ceq 'from JSON') { return $Object | ConvertTo-Json -Depth 9 | ConvertFrom-Json }
        $copy = [ordered]@{}
        foreach ($property in $Object.PSObject.Properties) {
            $value = $property.Value
            if ($null -eq $value) {
                # A null set on a finished object becomes a plain one, so each form goes in before the object is made.
                if ($Form -ceq 'plain') { $copy[$property.Name] = $null }
                elseif ($Form -ceq 'of a call that returns nothing') { $copy[$property.Name] = & { } }
            }
            elseif ($value -is [array]) { $copy[$property.Name] = @(foreach ($one in $value) { $one -is [pscustomobject] ? (Edit-Null $one $Form) : $one }) }
            else { $copy[$property.Name] = $value -is [pscustomobject] ? (Edit-Null $value $Form) : $value }
        }
        [pscustomobject]$copy
    }

    function New-Shown {
        # Without -Visible all choices are visible, as in the function itself.
        param($Held, [string[]] $Choices, [string[]] $Visible, [string] $Key = 'one')
        $with = @{ Held = $Held; Choices = @($Choices | Where-Object { $_ } | ForEach-Object { New-Content $_ -Key $Key }) }
        if ($PSBoundParameters.ContainsKey('Visible')) { $with.Visible = [string[]]@($Visible | Where-Object { $_ } | ForEach-Object { Get-Hash $_ $Key }) }
        InModuleScope Strongbox -Parameters @{ With = $with } { param($With) New-StrongboxShown @With }
    }

    function Test-Shown {
        param($Shown, $Held)
        InModuleScope Strongbox -Parameters @{ Shown = $Shown; Held = $Held } { param($Shown, $Held) Test-StrongboxShown -Shown $Shown -Held $Held }
    }

    function Read-Shown {
        param($Shown)
        InModuleScope Strongbox -Parameters @{ Shown = $Shown } { param($Shown) Read-StrongboxShown -Shown $Shown }
    }

    function Get-Shown {
        param($Shown, $Choice)
        InModuleScope Strongbox -Parameters @{ Shown = $Shown; Choice = $Choice } { param($Shown, $Choice) Get-StrongboxShownContent -Shown $Shown -Choice $Choice }
    }

    function Add-Sum {
        # What someone who knows the form of the text can do: change it and sum it up anew.
        param([string] $Body)
        $bytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Body))
        $Body + '.' + [System.Convert]::ToHexString($bytes).ToLowerInvariant()
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
}

Describe 'Get-StrongboxChoiceList' {
    Context 'an item whose current envelope counts, or where nobody asked the server' {
        It 'gives the server, the kept values with the newest first, then what else the device has' {
            $list = Get-List (New-Item23 -Own S -Others R -Conflict N, K, L -Current (New-Envelope N 4))
            Get-Name $list.Choices.Base | Should -BeExactly 'N K L S R'
            $list.Choices.From | Should -BeExactly @('server', 'older', 'older', 'own', 'older')
            $list.Choices.Origin | Should -BeExactly @('server', 'outside', 'outside', 'record', 'record')
            $list.More | Should -Be 0
            $list.Choices[0].PSObject.Properties.Name |
                Should -BeExactly @('Base', 'From', 'Origin', 'Maker', 'Time', 'IsRemoval', 'IsMarked', 'IsDefault')
        }

        It 'takes for choice 0 what the server has now, and still offers its side of the conflict' {
            $list = Get-List (New-Item23 -Own K -Conflict N, K -Current (New-Envelope M 5))
            Get-Name $list.Choices.Base | Should -BeExactly 'M K N'
            $list.Choices.From | Should -BeExactly @('server', 'own', 'older')
            $list.Choices[0].Maker | Should -BeExactly 'device-b'
            $list.Choices[0].Time | Should -BeExactly 'stored 5'
            $list.Choices[1].Time | Should -BeExactly 'time of K'
        }

        It 'calls a content by the first name that fits, wherever else it stands' {
            $list = Get-List (New-Item23 -Own K -Conflict N, K -Current (New-Envelope N 4))
            Get-Name $list.Choices.Base | Should -BeExactly 'N K'
            $list.Choices.From | Should -BeExactly @('server', 'own')
            $list = Get-List (New-Item23 -Own Y -Theirs (New-Theirs x, Y, Z) -Current (New-Envelope N 7))
            Get-Name $list.Choices.Base | Should -BeExactly 'N Y Z'
            $list.Choices.From | Should -BeExactly @('server', 'own', 'older')
        }

        It 'takes the side of the server from the conflict when the server was not asked' {
            Get-Name (Get-List (New-Item23 -Own K -Conflict N, K, L)).Choices.Base | Should -BeExactly 'N K L'
        }

        It 'begins with what the device holds where there is no conflict and nobody asked, and makes up no removal' {
            $list = Get-List (New-Item23 -Own S -Others R)
            Get-Name $list.Choices.Base | Should -BeExactly 'S R'
            $list.Choices[0].From | Should -BeExactly 'own'
            $list.Choices.IsDefault | Should -Be @($true, $false)
            $list.Choices.IsRemoval | Should -Be @($false, $false)
        }

        It 'begins with a removal, and has no default, where the server has nothing' {
            $list = Get-List (New-Item23 -Own K -Conflict DEL, K -Current (New-Envelope DEL 0 -Maker $null))
            Get-Name $list.Choices.Base | Should -BeExactly 'DEL K'
            $list.Choices.IsRemoval | Should -Be @($true, $false)
            $list.Choices.IsDefault | Should -Be @($false, $false)
        }

        It 'has no default where any choice is a removal, also one that is left out' {
            (Get-List (New-Item23 -Own DEL -Conflict N, DEL -Current (New-Envelope N 2))).Choices.IsDefault | Should -Be @($false, $false)
            $list = Get-List (New-Item23 -Own K -Conflict N, K, DEL -Current (New-Envelope N 2)) @{ Limit = 2 }
            Get-Name $list.Choices.Base | Should -BeExactly 'N K'
            $list.Choices.IsDefault | Should -Be @($false, $false)
        }

        It 'gives each content once' {
            $list = Get-List (New-Item23 -Own N -Others K, N -Conflict N, K, N -Current (New-Envelope N 2))
            Get-Name $list.Choices.Base | Should -BeExactly 'N K'
            $list.Choices.From | Should -BeExactly @('server', 'older')
        }

        It 'gives nothing for an item without any content' {
            $list = Get-List (New-Item23)
            , $list.Choices | Should -BeOfType [System.Array]
            $list.Choices.Count | Should -Be 0
            $list.More | Should -Be 0
        }

        It 'does not offer what the history holds' {
            $history = (New-Envelope old 1), (New-Envelope evil 3 -Counts $false), (New-Envelope N 4)
            Get-Name (Get-List (New-Item23 -Own K -Conflict N, K -Current (New-Envelope N 4) -History $history)).Choices.Base | Should -BeExactly 'N K'
        }
    }

    Context 'the conflict of another device' {
        It 'gives what the server has then, whatever the envelope says, its kept values, and all that this device has' {
            $list = Get-List (New-Item23 -Own S -Others R -Conflict M, K -Theirs (New-Theirs x, Y, Z) -Current (New-Envelope N 7))
            Get-Name $list.Choices.Base | Should -BeExactly 'N Y Z K S R M'
            $list.Choices.From | Should -BeExactly @('server', 'theirs', 'older', 'older', 'own', 'older', 'older')
            $list.Choices[1].Maker | Should -BeExactly 'device-c'
            $list.Choices[0].IsDefault | Should -BeTrue
            $list.Choices.IsMarked | Should -Not -Contain $true
        }

        It 'offers its newest kept value also where its choice 0 is null' {
            $list = Get-List (New-Item23 -Own S -Theirs (New-Theirs '', Y, Z) -Current (New-Envelope N 7))
            Get-Name $list.Choices.Base | Should -BeExactly 'N Y Z S'
            $list.Choices.From | Should -BeExactly @('server', 'theirs', 'older', 'own')
        }

        It 'the open conflict of a removed device: each of its choices is marked, and none is the default' {
            $list = Get-List (New-Item23 -Own N -Theirs (New-Theirs N, Y, Z -IsFormer $true) -Current (New-Envelope N 7))
            $list.Choices.IsMarked | Should -Be @($true, $true, $true)
            $list.Choices.IsDefault | Should -Be @($false, $false, $false)
        }

        It 'marks choice 0 also when it comes from the conflict of this device' {
            $list = Get-List (New-Item23 -Own K -Conflict N, K -Theirs (New-Theirs x, Y -IsFormer $true))
            Get-Name $list.Choices.Base | Should -BeExactly 'N Y K'
            $list.Choices.IsMarked | Should -Be @($true, $true, $false)
            $list.Choices.IsDefault | Should -Not -Contain $true
        }

        It 'marks no value that only this device has beside the conflict of a removed one' {
            $list = Get-List (New-Item23 -Own S -Theirs (New-Theirs N, Y -IsFormer $true) -Current (New-Envelope N 7))
            Get-Name $list.Choices.Base | Should -BeExactly 'N Y S'
            $list.Choices.IsMarked | Should -Be @($true, $true, $false)
        }
    }

    Context 'more choices than fit' {
        It 'gives at most 100 and says how many more there are' {
            $list = Get-List (New-Item23 -Own k1 -Conflict (@('N') + (1..150 | ForEach-Object { "k$_" })) -Current (New-Envelope N 2))
            $list.Choices.Count | Should -Be 100
            $list.More | Should -Be 51
            Get-Name $list.Choices[99].Base | Should -BeExactly 'k99'
        }

        It 'a pick with more choices than fit, beside an own value: that value is always among them' {
            $list = Get-List (New-Item23 -Own S -Theirs (New-Theirs x, K, L) -Current (New-Envelope N 2)) @{ Limit = 2 }
            Get-Name $list.Choices.Base | Should -BeExactly 'N S'
            $list.More | Should -Be 2
        }

        It 'counts none as left out where all fit exactly' {
            $list = Get-List (New-Item23 -Own K -Conflict N, K -Current (New-Envelope N 2)) @{ Limit = 2 }
            $list.Choices.Count | Should -Be 2
            $list.More | Should -Be 0
        }
    }

    Context 'an item whose current envelope does not open or does not count' {
        BeforeAll { $junk = New-Envelope junk 9 -Opens $false -Maker 'device-x' }

        It 'a newer value under one that does not open' {
            $list = Get-List (New-Item23 -Own old -Current $junk -History (New-Envelope old 1), (New-Envelope new 2), $junk)
            Get-Name $list.Choices.Base | Should -BeExactly 'old new'
            $list.Choices.From | Should -BeExactly @('own', 'server')
            $list.Choices[0].Time | Should -BeExactly 'time of old'
            $list.Choices[1].Maker | Should -BeExactly 'device-b'
            $list.Choices[1].Time | Should -BeExactly 'stored 2'
            $list.Choices.IsDefault | Should -Be @($true, $false)
        }

        It 'compares revisions as numbers of 64 bits' {
            $history = (New-Envelope low 9), (New-Envelope high 9007199254740993), (New-Envelope mid 9007199254740992)
            Get-Name (Get-List (New-Item23 -Own old -Current $junk -History $history)).Choices.Base | Should -BeExactly 'old high'
        }

        It 'offers both when two revisions that count have the highest number' {
            $list = Get-List (New-Item23 -Own old -Current $junk -History (New-Envelope a 3 -Entry 3), (New-Envelope b 3 -Entry 4))
            Get-Name $list.Choices.Base | Should -BeExactly 'old a b'
            $list.Choices.From | Should -BeExactly @('own', 'server', 'server')
        }

        It 'calls what the device holds the server''s where it has the highest revision that counts' {
            $list = Get-List (New-Item23 -Own new -Current $junk -History (New-Envelope old 1), (New-Envelope new 2), $junk)
            Get-Name $list.Choices.Base | Should -BeExactly 'new'
            $list.Choices.From | Should -BeExactly 'server'
        }

        It 'does not offer the conflict of another device' {
            $list = Get-List (New-Item23 -Own old -Theirs (New-Theirs x, Y, Z) -Current $junk -History (New-Envelope new 2), $junk)
            Get-Name $list.Choices.Base | Should -BeExactly 'old new'
        }

        It 'offers a current envelope of a removed device that the history lacks' {
            $list = Get-List (New-Item23 -Own mine -Current (New-Envelope evil 4 -Counts $false))
            Get-Name $list.Choices.Base | Should -BeExactly 'mine evil'
            $list.Choices.IsMarked | Should -Be @($false, $true)
        }

        It 'junk on an open conflict: its choices and what else the device has come after the highest revision' {
            $list = Get-List (New-Item23 -Own mine -Others R -Conflict x1, mine, outside -Current $junk -History (New-Envelope new 2))
            Get-Name $list.Choices.Base | Should -BeExactly 'mine new x1 outside R'
            $list.Choices.From | Should -BeExactly @('own', 'server', 'older', 'older', 'older')
        }

        It 'an open removal of an item that does not open is the first choice and no default' {
            $list = Get-List (New-Item23 -Own DEL -Current $junk -History (New-Envelope x 1))
            Get-Name $list.Choices.Base | Should -BeExactly 'DEL x'
            $list.Choices.IsDefault | Should -Be @($false, $false)
        }

        It 'a thief''s values on the last value before the theft: marked, the current one first, then the earliest' {
            $history = (New-Envelope early 1 -Counts $false), (New-Envelope last-of-C 2), (New-Envelope evil5 5 -Counts $false),
                (New-Envelope evil10 10 -Counts $false), (New-Envelope evil3 3 -Counts $false), (New-Envelope evil12 12 -Counts $false)
            $list = Get-List (New-Item23 -Own x1 -Current $history[-1] -History $history)
            Get-Name $list.Choices.Base | Should -BeExactly 'x1 last-of-C evil12 evil3 evil5 evil10'
            $list.Choices.IsMarked | Should -Be @($false, $false, $true, $true, $true, $true)
            $list.Choices.IsDefault | Should -Be @($true, $false, $false, $false, $false, $false)
        }

        It 'offers a revision of a removed device that has the number of the highest one that counts' {
            $list = Get-List (New-Item23 -Own x1 -Current $junk -History (New-Envelope good 2 -Entry 2), (New-Envelope evil 2 -Entry 3 -Counts $false))
            Get-Name $list.Choices.Base | Should -BeExactly 'x1 good evil'
        }

        It 'marks a content of the device''s own too when a removed device wrote it, and then has no default' {
            $evil = New-Envelope x1 4 -Counts $false -Maker 'device-x'
            $list = Get-List (New-Item23 -Own x1 -Current $evil -History (New-Envelope new 2), $evil)
            Get-Name $list.Choices.Base | Should -BeExactly 'x1 new'
            $list.Choices.IsMarked | Should -Be @($true, $false)
            $list.Choices.IsDefault | Should -Be @($false, $false)
            $list.Choices[0].Maker | Should -BeExactly 'device-x'
        }

        It 'puts a removal before what a removed device wrote when nothing else is there' {
            $evil = New-Envelope evil 1 -Counts $false
            $list = Get-List (New-Item23 -Current $evil -History $evil)
            $list.Choices.IsRemoval | Should -Be @($true, $false)
            $list.Choices.IsMarked | Should -Be @($false, $true)
            $list.Choices.IsDefault | Should -Be @($false, $false)
            Get-Name $list.Choices[1].Base | Should -BeExactly 'evil'
            $list.Choices[0].Base | Should -BeNullOrEmpty -Because 'without a key nobody can make the base of a removal'
        }

        It 'gives that removal once, first, when the removed device made one' {
            $history = (New-Envelope evil 1 -Counts $false), (New-Envelope DEL 2 -Counts $false)
            $list = Get-List (New-Item23 -Current $history[0] -History $history)
            Get-Name $list.Choices.Base | Should -BeExactly 'DEL evil'
            $list.Choices.IsMarked | Should -Be @($true, $true)
            $list.Choices.Maker | Should -BeExactly @('device-b', 'device-b')
            $list.Choices.Time | Should -BeExactly @('stored 2', 'stored 1')
            $list.Choices.Origin | Should -BeExactly @('server', 'server')
        }

        It 'an item set aside has no choice: kept envelopes and what does not open are none' {
            $history = $junk, (New-Envelope kept 0 -Kind 'kept' -Entry 3), (New-Envelope confl 0 -Kind 'conflict' -Entry 4 -Counts $false)
            $list = Get-List (New-Item23 -Current $junk -History $history)
            $list.Choices.Count | Should -Be 0
            $list.More | Should -Be 0
        }

        It 'leaves out the last ones when more are there than fit, and counts them' {
            $history = @(New-Envelope last-of-C 2) + @(3..12 | ForEach-Object { New-Envelope "evil$_" $_ -Counts $false })
            $list = Get-List (New-Item23 -Own x1 -Current $history[-1] -History $history) @{ Limit = 5 }
            Get-Name $list.Choices.Base | Should -BeExactly 'x1 last-of-C evil12 evil3 evil4'
            $list.More | Should -Be 7
        }
    }

    It 'tells contents apart by each character of their hash' {
        $item = New-Item23 -Own a -Others b
        $item.Others[0].Base = $item.Own.Base.ToUpperInvariant()
        (Get-List $item).Choices.Count | Should -Be 2
        $item.Others[0].Base = $item.Own.Base.Insert(3, [string][char]0x200D)
        (Get-List $item).Choices.Count | Should -Be 2
    }

    It 'gives the same choices where the nulls of the item are <Form>' -ForEach @(
        @{ Form = 'plain' }, @{ Form = 'from JSON' }, @{ Form = 'missing' }, @{ Form = 'of a call that returns nothing' }
    ) {
        $junk = New-Envelope junk 9 -Opens $false
        $evil = New-Envelope evil 4 -Counts $false
        Get-Name (Get-List (Edit-Null (New-Item23) $Form)).Choices.Base | Should -BeExactly ''
        Get-Name (Get-List (Edit-Null (New-Item23 -Own S -Others R) $Form)).Choices.Base | Should -BeExactly 'S R'
        Get-Name (Get-List (Edit-Null (New-Item23 -Conflict $null, K) $Form)).Choices.Base | Should -BeExactly 'K'
        Get-Name (Get-List (Edit-Null (New-Item23 -Current (New-Envelope N 2)) $Form)).Choices.Base | Should -BeExactly 'N'
        Get-Name (Get-List (Edit-Null (New-Item23 -Current $junk -History (New-Envelope new 2), $junk) $Form)).Choices.Base | Should -BeExactly 'new'
        Get-Name (Get-List (Edit-Null (New-Item23 -Current $evil -History $evil) $Form)).Choices.Base | Should -BeExactly '? evil'
    }

    It 'changes nothing of what it was given' {
        $item = New-Item23 -Own S -Conflict N, K -Theirs (New-Theirs N, Y -IsFormer $true) -Current (New-Envelope N 2) -History (New-Envelope N 2)
        $before = $item | ConvertTo-Json -Depth 9
        $null = Get-List $item
        $item | ConvertTo-Json -Depth 9 | Should -BeExactly $before
    }
}

Describe 'Test-StrongboxShown' {
    It 'is true while nothing changed' {
        $held = New-Held -Contents N, K, L -Own K -LastSeen N -Envelope e1
        Test-Shown (New-Shown $held N, K, L) $held | Should -BeTrue
    }

    It 'fits, and still tells a change, where the nulls of what the device has are <Form>' -ForEach @(
        @{ Form = 'plain' }, @{ Form = 'from JSON' }, @{ Form = 'missing' }, @{ Form = 'of a call that returns nothing' }
    ) {
        foreach ($with in @{}, @{ Contents = 'N'; Own = 'N' }, @{ Contents = 'N', 'K' }, @{ Contents = 'N'; LastSeen = 'N'; Envelope = 'e1' }, @{ Waiting = 'junk1' }) {
            $held = Edit-Null (New-Held @with) $Form
            $shown = New-Shown $held $with.Contents
            Test-Shown $shown $held | Should -BeExactly $true
            Test-Shown $shown (Edit-Null (New-Held -Contents S -Own S -Waiting $with.Waiting) $Form) | Should -BeExactly $false
            Test-Shown $shown (Edit-Null (New-Held @with) 'plain') | Should -BeExactly $true
        }
        $held = Edit-Null (New-Held -Contents N -Own N) $Form
        Test-Shown (New-Shown $held N) (New-Held -Contents N -Own N -Waiting junk1) | Should -BeExactly $false
        Test-Shown (New-Shown (New-Held -Contents N -Own N -Waiting junk1) N) $held | Should -BeExactly $false
    }

    It 'is <Fits>: <Case>' -ForEach @(
        @{ Case = 'a pick, and before it a run brings a value'; Fits = $false
            Then = @{ Contents = 'K', 'L', 'M'; Own = 'K'; LastSeen = 'M'; Envelope = 'e2' } }
        @{ Case = 'a pick, and before it a run brings a removal'; Fits = $false
            Then = @{ Contents = 'K', 'L', 'DEL'; Own = 'K'; LastSeen = 'DEL'; Envelope = 'e2' } }
        @{ Case = 'a run brings a value, its plan broke off'; Fits = $false
            Then = @{ Contents = 'N', 'K', 'L', 'M'; Own = 'K'; LastSeen = 'N'; Envelope = 'e1' } }
        @{ Case = 'a value saved after the choices were shown'; Fits = $false
            Then = @{ Contents = 'N', 'K', 'L', 'S'; Own = 'S'; LastSeen = 'N'; Envelope = 'e1' } }
        @{ Case = 'a pick, and before it a value that was only counted becomes the last seen'; Fits = $false
            Then = @{ Contents = 'K', 'L'; Own = 'K'; LastSeen = 'L'; Envelope = 'e2' } }
        @{ Case = 'a value that was only counted is what the device holds now'; Fits = $false
            Then = @{ Contents = 'N', 'K', 'L'; Own = 'L'; LastSeen = 'N'; Envelope = 'e1' } }
        @{ Case = 'a visible content merely became the last seen'; Fits = $true
            Then = @{ Contents = 'K', 'L'; Own = 'K'; LastSeen = 'K'; Envelope = 'e2' } }
        @{ Case = 'the same content in another envelope'; Fits = $true
            Then = @{ Contents = 'N', 'K', 'L'; Own = 'K'; LastSeen = 'N'; Envelope = 'e2' } }
        @{ Case = 'a content is gone'; Fits = $true
            Then = @{ Contents = 'N', 'K'; Own = 'K'; LastSeen = 'N'; Envelope = 'e1' } }
        @{ Case = 'a counted content stays as it was'; Fits = $true
            Then = @{ Contents = 'L', 'K', 'N'; Own = 'K'; LastSeen = 'N'; Envelope = 'e1' } }
        @{ Case = 'nothing was seen on the server any more'; Fits = $true
            Then = @{ Contents = 'K', 'L'; Own = 'K' } }
    ) {
        $shown = New-Shown (New-Held -Contents N, K, L -Own K -LastSeen N -Envelope e1) N, K
        Test-Shown $shown (New-Held @Then) | Should -Be $Fits
    }

    It 'finds a new content that stands only as what the device holds or as the last seen' {
        $shown = New-Shown (New-Held -Contents N -Own N -LastSeen N -Envelope e1) N
        Test-Shown $shown (New-Held -Contents N -Own S -LastSeen N -Envelope e1) | Should -BeFalse
        Test-Shown $shown (New-Held -Contents N -Own N -LastSeen S -Envelope e1) | Should -BeFalse
    }

    It 'is false for another last seen envelope without a known content' {
        $held = New-Held -Contents N -Own N -LastSeen N -Envelope e1
        $shown = New-Shown $held N
        $held.LastSeen.envelopeHash = Get-Hash e2 envelope
        $held.LastSeen.base = $null
        Test-Shown $shown $held | Should -BeFalse
    }

    Context 'a page that shows what the device holds and tells of the rest' {
        It 'a change over a last seen value that is not visible goes through while that envelope stays' {
            $held = New-Held -Contents W, N -Own W -LastSeen N -Envelope e1
            Test-Shown (New-Shown $held W, N -Visible W) $held | Should -BeTrue
        }

        It 'a value typed on a page, and before it a run brings one' {
            $shown = New-Shown (New-Held -Contents x -Own x -LastSeen x -Envelope e1) x
            Test-Shown $shown (New-Held -Contents y -Own y -LastSeen y -Envelope e2) | Should -BeFalse
        }

        It 'a removal on a page, and before it a value that was only counted becomes the last seen' {
            $shown = New-Shown (New-Held -Contents S, x, L -Own S -LastSeen x -Envelope e1) S, x, L -Visible S
            Test-Shown $shown (New-Held -Contents L -Own L -LastSeen L -Envelope e3) | Should -BeFalse
            Test-Shown $shown (New-Held -Contents S, L -Own S -LastSeen L -Envelope e3) | Should -BeFalse
        }

        It 'a change, and before it a value that was only counted is saved here' {
            $shown = New-Shown (New-Held -Contents W2, S, x -Own W2 -LastSeen x -Envelope e1) W2, S, x -Visible W2
            Test-Shown $shown (New-Held -Contents W2, S, x -Own S -LastSeen x -Envelope e1) | Should -BeFalse
        }

        It 'is false when what the device held was itself not visible' {
            $held = New-Held -Contents x -Own x -LastSeen x -Envelope e1
            Test-Shown (New-Shown $held x -Visible @()) $held | Should -BeFalse
        }
    }

    It 'fits when only updatedAt changed' {
        $first = New-Envelope N 4
        $held = New-Held -Contents N, K -Own K -LastSeen N -Envelope e1
        $choices = (Get-List (New-Item23 -Own K -Conflict N, K -Current $first)).Choices
        $shown = InModuleScope Strongbox -Parameters @{ Held = $held; Choices = $choices } { param($Held, $Choices) New-StrongboxShown -Held $Held -Choices $Choices }
        $first.UpdatedAt = 'stored later'
        $held.LastSeen | Add-Member updatedAt 'stored later'
        Test-Shown $shown $held | Should -BeTrue
        $again = (Get-List (New-Item23 -Own K -Conflict N, K -Current $first)).Choices
        InModuleScope Strongbox -Parameters @{ Held = $held; Choices = $again } { param($Held, $Choices) New-StrongboxShown -Held $Held -Choices $Choices } |
            Should -BeExactly $shown
    }

    It 'fits nothing under another key' {
        $shown = New-Shown (New-Held -Contents N -Own N) N
        Test-Shown $shown (New-Held -Contents N -Own N -Key two) | Should -BeFalse
        Test-Shown $shown (New-Held -Contents N -Own N) | Should -BeTrue
    }

    It 'is false for the text of another item' {
        $shown = New-Shown (New-Held -Contents other -Own other -LastSeen other -Envelope e7) other
        Test-Shown $shown (New-Held -Contents N -Own N -LastSeen N -Envelope e1) | Should -BeFalse
    }

    Context 'an item that waits' {
        It 'an item set aside, and before it another envelope takes the place' {
            $shown = New-Shown (New-Held -Waiting junk1) @()
            Test-Shown $shown (New-Held -Waiting junk1) | Should -BeTrue
            Test-Shown $shown (New-Held -Waiting junk2) | Should -BeFalse
            Test-Shown $shown (New-Held) | Should -BeFalse
            Test-Shown (New-Shown (New-Held) @()) (New-Held -Waiting junk1) | Should -BeFalse
        }

        It 'is false for an item set aside that has something to choose now' {
            $shown = New-Shown (New-Held -Waiting junk1) @()
            Test-Shown $shown (New-Held -Contents S -Own S -Waiting junk1) | Should -BeFalse
        }

        It 'a pick on an item that waits, and before it a value that was only counted becomes the last seen' {
            $shown = New-Shown (New-Held -Contents K, L, N, x -Own K -LastSeen x -Envelope e1 -Waiting junk1) K, N
            Test-Shown $shown (New-Held -Contents K, L -Own K -LastSeen L -Envelope e5 -Waiting junk1) | Should -BeFalse
            Test-Shown $shown (New-Held -Contents K, L, N -Own K -LastSeen N -Envelope e4 -Waiting junk1) | Should -BeTrue
        }
    }

    It 'does not look at the open records' {
        $shown = New-Shown (New-Held -Contents N -Own N -RecordIds ('ab' * 16)) N
        Test-Shown $shown (New-Held -Contents N -Own N -RecordIds ('cd' * 16)) | Should -BeTrue
    }
}

Describe 'Read-StrongboxShown and Get-StrongboxShownContent' {
    It 'give back each part that went in' {
        $held = New-Held -Contents K, L, N, R -Own K -LastSeen N -Envelope e1 -Waiting junk1 -RecordIds ('cd' * 16), ('ab' * 16)
        $read = Read-Shown (New-Shown $held N, K, Y, L -Visible R, N, K, Y)
        $read.PSObject.Properties.Name | Should -BeExactly @('Numbered', 'Visible', 'Counted', 'LastSeen', 'Waiting', 'RecordIds')
        Get-Name $read.Numbered | Should -BeExactly 'N K Y L'
        Get-Name $read.Visible | Should -BeExactly 'N K Y R'
        Get-Name $read.Counted | Should -BeExactly 'L'
        $read.LastSeen | Should -BeExactly $held.LastSeen.envelopeHash
        $read.Waiting | Should -BeExactly $held.Waiting
        $read.RecordIds | Should -BeExactly $held.RecordIds
    }

    It 'counts what the device has and no choice showed' {
        $read = Read-Shown (New-Shown (New-Held -Contents N, K, L -Own K -LastSeen M -Envelope e1) N, K)
        Get-Name $read.Visible | Should -BeExactly 'N K'
        Get-Name $read.Counted | Should -BeExactly 'L M'
    }

    It 'give empty lists and nulls for an item without anything' {
        $read = Read-Shown (New-Shown (New-Held) @())
        foreach ($part in 'Numbered', 'Visible', 'Counted', 'RecordIds') {
            , $read.$part | Should -BeOfType [System.Array]
            $read.$part.Count | Should -Be 0
        }
        # [string] makes '' of a plain null, and null of what a call without output returns.
        foreach ($part in 'LastSeen', 'Waiting') { [string]::Equals([string]$read.$part, '') | Should -BeTrue -Because "$part is a plain null" }
        $none = Get-Shown (New-Shown (New-Held) @()) 0
        [string]::Equals([string]$none, '') | Should -BeTrue
    }

    It 'after a visible content became the last seen, each number still gives the content that it stood beside' {
        $held = New-Held -Contents N, K, L -Own K -LastSeen N -Envelope e1
        $shown = New-Shown $held N, K, L
        Test-Shown $shown (New-Held -Contents N, K, L -Own K -LastSeen L -Envelope e2) | Should -BeTrue
        Get-Name (Get-List (New-Item23 -Own K -Conflict N, K, L -Current (New-Envelope L 5))).Choices.Base | Should -BeExactly 'L K N'
        Get-Name (0..2 | ForEach-Object { Get-Shown $shown $_ }) | Should -BeExactly 'N K L'
    }

    It 'gives no content for the number <Choice>' -ForEach @(
        @{ Choice = -1 }, @{ Choice = 2 }, @{ Choice = [long]::MaxValue }, @{ Choice = $null }, @{ Choice = 0.5 }
        @{ Choice = '' }, @{ Choice = 'x' }, @{ Choice = $true }, @{ Choice = '9' * 40 }
    ) {
        Get-Shown (New-Shown (New-Held -Contents N, K, L -Own N) N, K) $Choice | Should -BeNullOrEmpty
    }

    It 'takes a number of 64 bits as JSON gives it' {
        Get-Name (Get-Shown (New-Shown (New-Held -Contents N, K -Own N) N, K) ([long]1)) | Should -BeExactly 'K'
    }
}

Describe 'A text of Shown that came back changed' {
    BeforeAll {
        $held = New-Held -Contents N, K, L -Own K -LastSeen N -Envelope e1 -RecordIds ('ab' * 16)
        $good = New-Shown $held N, K
        $body = $good.Substring(0, $good.LastIndexOf('.', [System.StringComparison]::Ordinal))

        function Assert-FitsNothing {
            param($Text)
            Read-Shown $Text | Should -BeNullOrEmpty
            Get-Shown $Text 0 | Should -BeNullOrEmpty
            Test-Shown $Text $held | Should -BeExactly $false
            Test-Shown $Text (New-Held) | Should -BeExactly $false
        }
    }

    It 'is one line that a page, an address and a command can carry, without a name or a time' {
        $good | Should -MatchExactly '\A[a-z0-9.-]+\z'
        $good | Should -Not -Match 'time'
    }

    It 'fits nothing: <Case>' -ForEach @(
        @{ Case = 'null'; Change = { $null } }
        @{ Case = 'empty'; Change = { '' } }
        @{ Case = 'a word'; Change = { 'shown' } }
        @{ Case = 'JSON'; Change = { '{"Numbered":[]}' } }
        @{ Case = 'a number'; Change = { 7 } }
        @{ Case = 'a list'; Change = { , @($good, $good) } }
        @{ Case = 'an object'; Change = { [pscustomobject]@{ Numbered = @() } } }
        @{ Case = 'cut at the end'; Change = { $good.Substring(0, $good.Length - 1) } }
        @{ Case = 'cut in the middle'; Change = { $good.Substring(0, 90) } }
        @{ Case = 'more after it'; Change = { $good + 'a' } }
        @{ Case = 'a line end after it'; Change = { $good + "`n" } }
        @{ Case = 'a blank before it'; Change = { " $good" } }
        @{ Case = 'twice'; Change = { $good + $good } }
        @{ Case = 'upper case'; Change = { $good.ToUpperInvariant() } }
        @{ Case = 'an invisible character'; Change = { $good.Insert(20, [string][char]0x200D) } }
        @{ Case = 'half of a surrogate pair'; Change = { $good.Insert(20, [string][char]0xD83D) } }
        @{ Case = 'the last record gone'; Change = { $good.Replace(('ab' * 16), '') } }
        @{ Case = 'another form, summed up anew'; Change = { Add-Sum ($body -creplace '\A[^.]+', 'shown9') } }
        @{ Case = 'a part missing, summed up anew'; Change = { Add-Sum ($body.Substring(0, $body.LastIndexOf('.', [System.StringComparison]::Ordinal))) } }
        @{ Case = 'digits of another script, summed up anew'; Change = { Add-Sum ($body.Replace('0', [string][char]0x0660)) } }
        @{ Case = 'a content twice, summed up anew'; Change = { Add-Sum ($body.Replace((Get-Hash K), (Get-Hash N))) } }
    ) {
        Assert-FitsNothing (& $Change)
    }

    It 'fits nothing with any one character changed' {
        foreach ($at in 0..($good.Length - 1)) {
            $other = if ($good[$at] -ceq [char]'a') { 'b' } else { 'a' }
            if (Read-Shown ($good.Remove($at, 1).Insert($at, $other))) { throw "Read with character $at changed." }
        }
    }

    It 'answers soon for a very long text' {
        $long = Add-Sum ($body + ('-' + 'ab' * 16) * 20000)
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        Read-Shown ('a' * 800000) | Should -BeNullOrEmpty
        Read-Shown ($long + 'x') | Should -BeNullOrEmpty
        (Read-Shown $long).RecordIds.Count | Should -Be 20001
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 20
    }

    It 'can name no content that the item does not have as one that was shown' {
        $forged = Add-Sum ($body.Replace((Get-Hash L), (Get-Hash made-up)))
        Read-Shown $forged | Should -Not -BeNullOrEmpty
        Test-Shown $forged $held | Should -BeFalse
    }
}

Describe 'New-StrongboxShown' {
    It 'refuses <Case>, because the text would fit nothing' -ForEach @(
        @{ Case = 'a choice without a base'; Break = { $choices[0].Base = $null } }
        @{ Case = 'a content that is no hash'; Break = { $held.Contents = @('a made-up value') } }
        @{ Case = 'a record that has no ID'; Break = { $held.RecordIds = @('x.y') } }
        @{ Case = 'a waiting envelope that is no hash'; Break = { $held.Waiting = 'a.b' } }
    ) {
        $held = New-Held -Contents N -Own N
        $choices = @(New-Content N)
        . $Break
        $failure = $null
        try {
            InModuleScope Strongbox -Parameters @{ Held = $held; Choices = $choices } { param($Held, $Choices) New-StrongboxShown -Held $Held -Choices $Choices }
        }
        catch { $failure = $_ }
        $failure.FullyQualifiedErrorId | Should -BeLike 'StrongboxNotAHash*'
        "$failure" | Should -Not -Match 'made-up'
    }
}
