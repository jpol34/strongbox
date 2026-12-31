#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    # Loaded without the module, as the server does it.
    . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'SyncTrust.ps1')
    . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'SyncList.ps1')

    $document = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..' 'docs' 'SYNC-API.md'))
    $owner = New-StrongboxSigningKey
    $vaultId = 'a0' * 16
    $signingKeys = @(foreach ($i in 1..14) { (New-StrongboxSigningKey).PublicKey })

    function Get-Id { param([int] $Number) '{0:x32}' -f $Number }
    function Get-Hash { param([int] $Number) '{0:x64}' -f $Number }
    function Get-ManyKeys {
        # Public keys that have the form and are all different. Nobody has their private halves.
        param([int] $Count)
        $start = $signingKeys[0].Substring(0, 100)
        foreach ($i in 1..$Count) { $start + $i.ToString('d21') + 'A==' }
    }
    function New-Member {
        param([int] $Number, [string] $PublicKey = "age1madeup$Number")
        [ordered]@{
            deviceId = Get-Id $Number; name = "device-$Number"; publicKey = $PublicKey
            signingKey = $signingKeys[$Number]; tokenHash = Get-Hash (1000 + $Number); keys = 'bWFkZS11cA=='
        }
    }
    function New-Former { param([int] $Number) [ordered]@{ deviceId = Get-Id $Number; name = "device-$Number"; signingKey = $signingKeys[$Number] } }
    function New-List {
        param([int[]] $Member = @(1, 2), [int[]] $Former = @(), [string[]] $Vouched = @(), [long] $Version = 5, [scriptblock] $Edit = {})
        $l = [ordered]@{
            format = 2; vaultId = $vaultId; version = $Version; ownerKey = $owner.PublicKey
            members = @(foreach ($i in $Member) { New-Member $i }); former = @(foreach ($i in $Former) { New-Former $i }); vouched = $Vouched
        }
        . $Edit
        $l
    }
    function Get-Signed {
        # Signs a list, given as an object, a text or bytes, and returns the parameters of Test-StrongboxList.
        param([object] $List, [byte[]] $PrivateKey = $owner.PrivateKey)
        $text = $List -is [string] -or $List -is [byte[]] ? $List : (ConvertTo-Json $List -Depth 8 -Compress)
        $bytes = $text -is [byte[]] ? $text : [System.Text.Encoding]::UTF8.GetBytes($text)
        $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        @{ List = [Convert]::ToBase64String($bytes); Signature = New-StrongboxSignature -Kind list -Field $hash -PrivateKey $PrivateKey }
    }
    function Test-Made {
        param([object] $List)
        $signed = Get-Signed $List
        Test-StrongboxList @signed -OwnerKey $owner.PublicKey -VaultId $vaultId
    }
    function Get-Content2 { param([object] $List) $found = Test-Made $List; $found.Fault | Should -BeNullOrEmpty; $found.Content }

    function New-Kept {
        # What a device keeps. Known are the IDs, Former those of them that are former here.
        param([int[]] $Known = @(1, 2), [int[]] $Former = @(), [string[]] $Vouched = @(), [long[]] $Epoch = @(1..5))
        [pscustomobject]@{
            format = 2; vaultId = $vaultId; baseKey = 'x'; keys = @(foreach ($i in $Epoch) { New-Key $i })
            known = @(foreach ($i in $Known) { [pscustomobject]@{ deviceId = Get-Id $i; name = "device-$i"; signingKey = $signingKeys[$i]; former = $i -in $Former } })
            vouched = $Vouched
        }
    }
    function New-Key { param([long] $Epoch, [int] $Fill = $Epoch % 256) [pscustomobject]@{ epoch = $Epoch; key = [Convert]::ToBase64String([byte[]](@($Fill % 256) * 32)) } }
    function New-Item2 {
        param([int] $Hash, [int] $Maker, [string] $Time = '2030-01-05T09:30:00Z', [int[]] $Seen = @(), [int[]] $There = @())
        [pscustomobject]@{
            itemId = Get-Hash 77; envelopeHash = Get-Hash $Hash; maker = Get-Id $Maker; updatedAt = $Time
            seen = @(foreach ($i in $Seen + $Hash) { [pscustomobject]@{ revision = 1; envelopeHash = Get-Hash $i } }); vouchedThere = @(foreach ($i in $There) { Get-Hash $i })
        }
    }
    function Get-Trust {
        param([object] $List, [object] $Kept, [int] $Device = 1, [int[]] $ListKey = @(1..5))
        Resolve-StrongboxTrust -Content (Get-Content2 $List) -Kept $Kept -DeviceId (Get-Id $Device) -ListKey @(foreach ($i in $ListKey) { New-Key $i })
    }
    function Get-Next {
        param([object] $List, [object] $Kept, [int] $Device = 1, [hashtable] $With = @{})
        New-StrongboxListContent -Content (Get-Content2 $List) -Kept $Kept -DeviceId (Get-Id $Device) @With
    }
    function Assert-Right {
        # The new list, with made-up files, has the form.
        param([object] $Content)
        foreach ($member in $Content.members) { $member.keys = 'bWFkZS11cA==' }
        (Test-Made (ConvertTo-StrongboxDeviceListText -Content $Content)).Fault | Should -BeNullOrEmpty
    }
}

Describe 'The lists of the document' {
    BeforeAll {
        $ownerKey = [regex]::Match($document, '"ownerKey": "([^"]+)"').Groups[1].Value
        $first = [regex]::Match($document, '\{ "list": "([^".]+)",\s+"signature": "([^"]+)" \}')
        $example = ConvertFrom-Json ([regex]::Match($document, '(?s)```json\r?\n(\{ "format": 2, "vaultId": "[^"]+", "version": 2,.*?)```').Groups[1].Value)
    }

    It 'the first list has the form, its hash and its signature' {
        $found = Test-StrongboxList -List $first.Groups[1].Value -Signature $first.Groups[2].Value -OwnerKey $ownerKey -VaultId ('a0a1a2a3a4a5a6a7a8a9aaabacadaeaf')
        $found.Signed | Should -BeTrue
        $found.Right | Should -BeTrue
        $found.Fault | Should -Be $null
        $found.ListHash | Should -BeExactly '94c8973ea2f3ff3297ae438408b7ff9d796262c7aa40271fbec799cc598ec707'
        $found.Content.version | Should -BeOfType [long]
        $found.Content.members.Count | Should -Be 1
        $found.Content.former -is [array] | Should -BeTrue
        $found.Content.vouched -is [array] | Should -BeTrue
        $found.Content.former.Count + $found.Content.vouched.Count | Should -Be 0
    }

    It 'the list with a former member is written as the same bytes and passes' {
        $text = ConvertTo-StrongboxDeviceListText -Content $example
        $signature = [regex]::Match($document, '"signature": "(JDgj[^"]+)"').Groups[1].Value
        $found = Test-StrongboxList -List ([Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($text))) -Signature $signature
        $found.ListHash | Should -BeExactly '16aa1bde48bce8e97284effdef6c94dc04fbae8a5e2be0672e1673bdecce5c07'
        $found.Right | Should -BeTrue
        ConvertTo-Json $found.Content -Depth 5 | Should -BeExactly (ConvertTo-Json $example -Depth 5)
    }
}

Describe 'Who signed a list' {
    It 'one that another key signed is not signed, whatever it says' {
        $signed = Get-Signed (New-List) -PrivateKey (New-StrongboxSigningKey).PrivateKey
        foreach ($with in @{ OwnerKey = $owner.PublicKey }, @{}) {
            $found = Test-StrongboxList @signed @with
            $found.Signed, $found.Right | Should -Be @($false, $false)
            $found.Fault | Should -BeExactly 'not-signed'
            $found.Content | Should -Be $null
            $found.ListHash | Should -Match '\A[0-9a-f]{64}\z'
        }
    }

    It 'a list of another owner passes only where no owner key is asked for' {
        $thief = New-StrongboxSigningKey
        $signed = Get-Signed (New-List -Edit { $l.ownerKey = $thief.PublicKey }) -PrivateKey $thief.PrivateKey
        (Test-StrongboxList @signed).Right | Should -BeTrue
        (Test-StrongboxList @signed -OwnerKey $owner.PublicKey).Signed | Should -BeFalse
    }

    It 'the one that is signed and names another owner key or vault is signed and not right' {
        $found = Test-Made (New-List -Edit { $l.ownerKey = $signingKeys[0] })
        $found.Signed, $found.Right, $found.Fault | Should -Be @($true, $false, 'other-owner')
        $found = Test-Made (New-List -Edit { $l.vaultId = 'a1' * 16 })
        $found.Signed, $found.Right, $found.Fault | Should -Be @($true, $false, 'other-vault')
    }

    It 'one that is not right gives its version and nothing else' {
        $found = Test-Made (New-List -Version 9 -Edit { $l.format = 3 })
        @($found.Content.PSObject.Properties.Name) | Should -Be @('version')
        $found.Content.version | Should -Be 9
    }

    It 'throws for the <Name> of the device when it is <Case>, and never passes over it' -ForEach @(
        foreach ($name in 'OwnerKey', 'VaultId') {
            @{ Name = $name; Case = 'null'; Thing = $null }, @{ Name = $name; Case = 'empty'; Thing = '' }, @{ Name = $name; Case = 'a list'; Thing = @('x') }, @{ Name = $name; Case = 'something else'; Thing = 'x' }
        }
    ) {
        $signed = Get-Signed (New-List)
        $with = @{ $Name = $Thing }
        { Test-StrongboxList @signed @with } | Should -Throw "$Name is missing*"
    }

    It 'a list or signature that is <Case> is not signed' -ForEach @(
        @{ Case = 'null'; Thing = $null }, @{ Case = 'empty'; Thing = '' }, @{ Case = 'an empty list'; Thing = @() }, @{ Case = 'a list with null'; Thing = @(, $null) }
        @{ Case = 'a number'; Thing = 5 }, @{ Case = 'true'; Thing = $true }, @{ Case = 'an object'; Thing = [pscustomobject]@{ a = 1 } }, @{ Case = 'no base64'; Thing = '%%%%' }
    ) {
        $signed = Get-Signed (New-List)
        $wrong = Test-StrongboxList -List $Thing -Signature $signed.Signature -OwnerKey $owner.PublicKey
        $wrong.Signed | Should -BeFalse
        $wrong.Fault | Should -BeIn @('not-base64', 'not-signed')
        (Test-StrongboxList -List $signed.List -Signature $Thing -OwnerKey $owner.PublicKey).Fault | Should -BeExactly 'not-signed'
        (Test-StrongboxList -List @(, $signed.List) -Signature $signed.Signature).Fault | Should -BeExactly 'not-base64'
        (Test-StrongboxList -List $signed.List.Insert(4, ' ') -Signature $signed.Signature).Fault | Should -BeExactly 'not-base64'
    }

    It 'a text that no request can hold is not read' {
        $found = Test-StrongboxList -List ('A' * 1048580) -Signature 'x'
        $found.Fault, $found.Signed, $found.ListHash | Should -Be @('too-large', $false, $null)
    }

    It 'bytes that cannot be read are not signed, although the signature fits: <Case>' -ForEach @(
        @{ Case = 'nothing'; Bytes = [byte[]]@() }
        @{ Case = 'no JSON'; Bytes = [byte[]][char[]]'{"format":2' }
        @{ Case = 'a list'; Bytes = [byte[]][char[]]'[]' }
        @{ Case = 'null'; Bytes = [byte[]][char[]]'null' }
        @{ Case = 'a text behind it'; Bytes = [byte[]][char[]]'{} {}' }
        @{ Case = 'a comment'; Bytes = [byte[]][char[]]'{/**/}' }
        @{ Case = 'a byte order mark'; Bytes = [byte[]](0xEF, 0xBB, 0xBF, 0x7B, 0x7D) }
        @{ Case = 'broken UTF-8 in a field nobody knows'; Bytes = [byte[]]([byte[]][char[]]'{"x":"' + 0xFF + [byte[]][char[]]'"}') }
        @{ Case = 'half a pair as the name of a field'; Bytes = [byte[]][char[]]'{"\ud800":1}' }
        @{ Case = '1,000 levels'; Bytes = [byte[]][char[]]('{"x":' + '[' * 1000 + ']' * 1000 + '}') }
    ) {
        $found = Test-Made $Bytes
        $found.Signed, $found.Right, $found.Fault, $found.Content | Should -Be @($false, $false, 'unreadable', $null)
    }
}

Describe 'The form of a list' {
    It '<Fault>: <Case>' -ForEach @(
        @{ Fault = 'format'; Case = 'another number'; Edit = { $l.format = 3 } }
        @{ Fault = 'vault-id'; Case = 'capitals'; Edit = { $l.vaultId = 'A0' * 16 } }
        @{ Fault = 'version'; Case = '0'; Edit = { $l.version = 0 } }
        @{ Fault = 'version'; Case = 'a number above 64 bits'; Edit = { $l.version = [bigint]::Parse('9223372036854775808') } }
        @{ Fault = 'version'; Case = 'a fraction'; Edit = { $l.version = 5.5 } }
        @{ Fault = 'owner-key'; Case = 'another form'; Edit = { $l.ownerKey = 'AAAA' } }
        @{ Fault = 'members'; Case = 'none'; Edit = { $l.members = @() } }
        @{ Fault = 'members'; Case = 'one that is no object'; Edit = { $l.members += 5 } }
        @{ Fault = 'too-many-devices'; Case = 'eleven'; Edit = { $l.members = @(foreach ($i in 1..11) { New-Member $i }) } }
        @{ Fault = 'device-id'; Case = 'too short'; Edit = { $l.members[1].deviceId = 'ab' } }
        @{ Fault = 'device-id'; Case = 'two IDs in one'; Edit = { $l.former = @(New-Former 3); $l.former[0].deviceId = "$(Get-Id 3)`n$(Get-Id 4)" } }
        @{ Fault = 'device-id'; Case = 'an invisible character'; Edit = { $l.members[1].deviceId += [char]0x200D } }
        @{ Fault = 'device-id'; Case = 'a line feed at its end'; Edit = { $l.members[1].deviceId += "`n" } }
        @{ Fault = 'name'; Case = 'empty'; Edit = { $l.members[1].name = '' } }
        @{ Fault = 'name'; Case = '101 bytes'; Edit = { $l.members[1].name = [string][char]0xE9 * 50 + 'x' } }
        @{ Fault = 'name'; Case = 'a line feed'; Edit = { $l.members[1].name = "a`nb" } }
        @{ Fault = 'name'; Case = 'a control character above ASCII'; Edit = { $l.members[1].name = "a$([char]0x85)" } }
        @{ Fault = 'name'; Case = 'a former one with a control character'; Edit = { $l.former = @(New-Former 3); $l.former[0].name = "a$([char]0x7F)" } }
        @{ Fault = 'public-key'; Case = 'a |'; Edit = { $l.members[1].publicKey = 'age1made|up' } }
        @{ Fault = 'public-key'; Case = 'capitals'; Edit = { $l.members[1].publicKey = 'age1MADEUP' } }
        @{ Fault = 'public-key'; Case = 'nothing behind age1'; Edit = { $l.members[1].publicKey = 'age1' } }
        @{ Fault = 'public-key'; Case = '2,001 characters'; Edit = { $l.members[1].publicKey = 'age1' + 'a' * 1997 } }
        @{ Fault = 'signing-key'; Case = 'a |'; Edit = { $l.members[1].signingKey = '|' + $signingKeys[2].Substring(1) } }
        @{ Fault = 'signing-key'; Case = 'one byte more'; Edit = { $l.members[1].signingKey = [Convert]::ToBase64String([byte[]]([Convert]::FromBase64String($signingKeys[2]) + 0)) } }
        @{ Fault = 'signing-key'; Case = 'a compressed point'; Edit = { $l.members[1].signingKey = $signingKeys[2].Remove(35, 1).Insert(35, 'C') } }
        @{ Fault = 'signing-key'; Case = 'bits that no key has'; Edit = { $l.members[1].signingKey = $signingKeys[2].Remove(121, 1).Insert(121, 'B') } }
        @{ Fault = 'signing-key'; Case = 'that of a former one'; Edit = { $l.former = @(New-Former 3); $l.former[0].signingKey = 'x' } }
        @{ Fault = 'token-hash'; Case = 'no hash'; Edit = { $l.members[1].tokenHash = 'c5' } }
        @{ Fault = 'keys'; Case = 'empty'; Edit = { $l.members[1].keys = '' } }
        @{ Fault = 'keys'; Case = 'no base64'; Edit = { $l.members[1].keys = 'abc' } }
        @{ Fault = 'former'; Case = 'one that is no object'; Edit = { $l.former = @('x') } }
        @{ Fault = 'device-twice'; Case = 'in members and former'; Edit = { $l.former = @(New-Former 2) } }
        @{ Fault = 'device-twice'; Case = 'in members'; Edit = { $l.members[1].deviceId = Get-Id 1 } }
        @{ Fault = 'device-twice'; Case = 'in former'; Edit = { $l.former = @((New-Former 3), (New-Former 3)) } }
        @{ Fault = 'token-hash-twice'; Case = 'in members'; Edit = { $l.members[1].tokenHash = $l.members[0].tokenHash } }
        @{ Fault = 'public-key-twice'; Case = 'in members'; Edit = { $l.members[1].publicKey = $l.members[0].publicKey } }
        @{ Fault = 'signing-key-twice'; Case = 'in members'; Edit = { $l.members[1].signingKey = $l.members[0].signingKey } }
        @{ Fault = 'vouched'; Case = 'no hash'; Edit = { $l.vouched = @('ab') } }
        @{ Fault = 'vouched'; Case = 'null in it'; Edit = { $l.vouched = @((Get-Hash 1), $null) } }
        @{ Fault = 'too-many-vouched'; Case = '2,001'; Edit = { $l.vouched = @(foreach ($i in 1..2001) { Get-Hash $i }) } }
        @{ Fault = 'vouched-twice'; Case = 'repeated'; Edit = { $l.vouched = @((Get-Hash 1), (Get-Hash 2), (Get-Hash 1)) } }
    ) {
        $found = Test-Made (New-List -Edit $Edit)
        $found.Fault | Should -BeExactly $Fault
        $found.Signed | Should -BeTrue
        $found.Right | Should -BeFalse
    }

    It 'has the word of the field for any other type, a missing one, one twice and one in capitals: <Field>' -ForEach @(
        @{ Field = 'format'; Word = 'format' }, @{ Field = 'vaultId'; Word = 'vault-id' }, @{ Field = 'version'; Word = 'version' }, @{ Field = 'ownerKey'; Word = 'owner-key' }
        @{ Field = 'members'; Word = 'members' }, @{ Field = 'former'; Word = 'former' }, @{ Field = 'vouched'; Word = 'vouched' }
        @{ Field = 'members/deviceId'; Word = 'device-id' }, @{ Field = 'members/name'; Word = 'name' }, @{ Field = 'members/publicKey'; Word = 'public-key' }
        @{ Field = 'members/signingKey'; Word = 'signing-key' }, @{ Field = 'members/tokenHash'; Word = 'token-hash' }, @{ Field = 'members/keys'; Word = 'keys' }
        @{ Field = 'former/deviceId'; Word = 'device-id' }, @{ Field = 'former/name'; Word = 'name' }, @{ Field = 'former/signingKey'; Word = 'signing-key' }
    ) {
        $list = New-List -Former 3 -Vouched (Get-Hash 1)
        $parent, $name = $Field -split '/'
        $at = $name ? $list[$parent][-1] : $list
        if (-not $name) { $name = $parent }
        # The field is written as "@", which stands nowhere else, and then replaced as text.
        $old = ConvertTo-Json $at[$name] -Depth 8 -Compress -AsArray:($at[$name] -is [array])
        if ($at[$name] -is [array]) { $old = ConvertTo-Json @($at[$name]) -Depth 8 -Compress }
        $at[$name] = '@'
        $text = ConvertTo-Json $list -Depth 8 -Compress
        $field = '"' + $name + '":"@"'
        $text.IndexOf($field) | Should -BeGreaterThan 0
        (Test-Made $text.Replace($field, """$name"":$old")).Fault | Should -BeNullOrEmpty

        foreach ($json in 'null', 'true', '-1', '1.5', '1e400', ('9' * 400), '""', '"x"', '"\ud800"', '"\u0000"', '{}', '{"a":1}', '[null]', '[[]]', '[""]', '["\ud800"]', '[{}]', ('"' + 'a' * 300000 + '"')) {
            $found = Test-Made $text.Replace($field, """$name"":$json")
            if ($name -ceq 'name' -and $json -ceq '"x"') { $found.Fault | Should -BeNullOrEmpty; continue }
            if ($name -ceq 'keys' -and $json.Length -gt 1000) { continue }
            $wanted = $Word
            # What is in these lists has words of its own.
            if ($name -cin 'members', 'former' -and $json -ceq '[{}]') { $wanted = 'device-id' }
            $found.Fault | Should -BeExactly $wanted -Because $json
            $found.Right | Should -BeFalse
        }
        foreach ($other in "$($name.ToUpperInvariant())", "$name$([char]0x200D)") {
            (Test-Made $text.Replace($field, """$other"":$old")).Fault | Should -BeExactly $Word -Because 'a field in another spelling is another field'
            (Test-Made $text.Replace($field, """$name"":$old,""$other"":7")).Fault | Should -BeNullOrEmpty
        }
        (Test-Made $text.Replace($field, """$name"":$old,""$name"":$old")).Fault | Should -BeExactly 'field-twice'
        $escaped = '\u{0:x4}' -f [int]$name[0] + $name.Substring(1)
        (Test-Made $text.Replace($field, """$name"":$old,""$escaped"":null")).Fault | Should -BeExactly 'field-twice'
    }

    It 'names its version also when another field stands twice, so that it can be compared' {
        $text = ConvertTo-Json (New-List) -Depth 8 -Compress
        foreach ($twice in '"vouched":[]', "`"vaultId`":`"$vaultId`"") {
            $found = Test-Made ($text -replace '\A\{', "{$twice,")
            $found.Fault | Should -BeExactly 'field-twice'
            $found.Content.version | Should -Be 5
            $found.Content.PSObject.Properties.Name | Should -Be 'version'
        }
        (Test-Made ($text -replace '\A\{', '{"version":5,')).Content.version | Should -Be $null
    }

    It 'takes blanks, another order and fields that nobody knows' {
        $list = New-List -Former 3
        $list.Insert(0, 'later', @{ version = 1 })
        $list.members[0].Insert(0, 'later', @(1))
        $found = Test-Made (ConvertTo-Json $list -Depth 8)
        $found.Right | Should -BeTrue
        $found.Content.version | Should -Be 5
        $found.Content.PSObject.Properties.Name -ccontains 'later' | Should -BeFalse
    }

    It 'takes the highest version there is, unrounded' {
        (Test-Made (New-List -Version ([long]::MaxValue))).Content.version | Should -Be ([long]::MaxValue)
    }

    It 'takes a name of 100 bytes with quotes and backslashes, and refuses other escapes in it' {
        $name = '"\' * 48 + [char]0x20AC + 'x'
        $list = New-List -Former 3 -Edit { $l.members[0].name = $name; $l.former[0].name = 'plain' }
        (Test-Made $list).Content.members[0].name | Should -BeExactly $name
        $text = ConvertTo-Json $list -Depth 8 -Compress
        (Test-Made $text.Replace('"plain"', '"\u0070lain"')).Fault | Should -BeExactly 'name'
        (Test-Made $text.Replace('"plain"', '"plain\/"')).Fault | Should -BeExactly 'name'
    }

    It 'takes a former device with the signing key of a member, which one join signed twice gives' {
        (Test-Made (New-List -Former 3 -Edit { $l.former[0].signingKey = $l.members[0].signingKey })).Right | Should -BeTrue
    }

    It 'never repeats what a list holds in its fault, and never throws' {
        foreach ($json in '{"format":2,"ownerKey":"secret-text"}', '{"members":[{"name":"secret-text"}]}', '"secret-text"') {
            $signed = Get-Signed $json
            $found = Test-StrongboxList @signed
            $found.Signed | Should -BeFalse
            $found.Fault | Should -Not -Match 'secret'
        }
    }

    It 'reads the largest list there is, and refuses the worst one, each within 20 s' {
        $keys = @(Get-ManyKeys 3400)
        $many = @(for ($i = 0; $i -lt 3400; $i++) { [ordered]@{ deviceId = Get-Id (100 + $i); name = 'x'; signingKey = $keys[$i] } })
        $list = New-List -Member (1..10) -Vouched @(foreach ($i in 1..2000) { Get-Hash $i }) -Edit { $l.former = $many[0..3095] }
        $signed = Get-Signed $list
        $signed.List.Length | Should -BeGreaterThan 1000000
        $signed.List.Length | Should -BeLessOrEqual 1048576
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        (Test-StrongboxList @signed -OwnerKey $owner.PublicKey).Right | Should -BeTrue
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 20
        $worst = Get-Signed ('{' + ('"":0,' * 155000) + '"x":0}')
        $watch.Restart()
        (Test-StrongboxList @worst -OwnerKey $owner.PublicKey).Fault | Should -BeExactly 'format'
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 20
    }
}

Describe 'Which list counts' {
    It 'answers <Want> for version <A> with hash <HashA> beside version <B> with hash <HashB>' -ForEach @(
        @{ A = 3; HashA = 1; B = 2; HashB = 9; Want = 1 }
        @{ A = 2; HashA = 9; B = 3; HashB = 1; Want = -1 }
        @{ A = 3; HashA = 9; B = 3; HashB = 1; Want = 1 }
        @{ A = 3; HashA = 1; B = 3; HashB = 9; Want = -1 }
        @{ A = 3; HashA = 1; B = 3; HashB = 1; Want = 0 }
        @{ A = 9223372036854775807; HashA = 1; B = 9223372036854775806; HashB = 9; Want = 1 }
        @{ A = 10; HashA = 1; B = 9; HashB = 1; Want = 1 }
    ) {
        Compare-StrongboxList -Version $A -ListHash (Get-Hash $HashA) -OtherVersion $B -OtherListHash (Get-Hash $HashB) | Should -Be $Want
    }

    It 'compares hashes as text, digits before letters, under any culture' {
        $was = [cultureinfo]::CurrentCulture
        try {
            foreach ($culture in 'en-US', 'sv-SE', 'tr-TR') {
                [cultureinfo]::CurrentCulture = $culture
                Compare-StrongboxList -Version 1 -ListHash ('9' * 64) -OtherVersion 1 -OtherListHash ('a' * 64) | Should -Be -1
            }
        } finally { [cultureinfo]::CurrentCulture = $was }
    }

    It 'throws for <Name> <Thing>' -ForEach @(
        @{ Name = 'Version'; Thing = $null }, @{ Name = 'Version'; Thing = 0 }, @{ Name = 'Version'; Thing = 2.0 }, @{ Name = 'Version'; Thing = '2' }
        @{ Name = 'OtherVersion'; Thing = $null }, @{ Name = 'ListHash'; Thing = $null }, @{ Name = 'ListHash'; Thing = 'AB' * 32 }, @{ Name = 'OtherListHash'; Thing = '' }
    ) {
        $with = @{ Version = 1; ListHash = Get-Hash 1; OtherVersion = 1; OtherListHash = Get-Hash 1 }
        $with[$Name] = $Thing
        { Compare-StrongboxList @with } | Should -Throw "$Name is missing*"
    }
}

Describe 'Whom a device trusts' {
    It 'finds nothing wrong between a list and a device that took it' {
        $trust = Get-Trust (New-List -Member 1, 2 -Former 3) (New-Kept -Known 1, 2, 3 -Former 3 -Vouched (Get-Hash 7))
        $trust.Members.deviceId | Should -Be @((Get-Id 1), (Get-Id 2))
        $trust.Signers.Count | Should -Be 3
        $trust.Signers[2].signingKey | Should -BeExactly $signingKeys[3]
        $trust.Vouched | Should -Be @(Get-Hash 7)
        foreach ($field in 'Lacks', 'RemovalOpen') { $trust.$field -is [array] | Should -BeTrue; $trust.$field.Count | Should -Be 0 }
        $trust.OwnIdFormer | Should -BeFalse
    }

    It 'a former device that is a member again is no member here, and its removal is open' {
        $trust = Get-Trust (New-List -Member 1, 2, 3) (New-Kept -Known 1, 2, 3 -Former 3)
        $trust.Members.deviceId | Should -Be @((Get-Id 1), (Get-Id 2))
        $trust.RemovalOpen | Should -Be @(Get-Id 3)
        $trust.Lacks.Count | Should -Be 0
    }

    It 'a former device that the list does not name leaves the removal open, but for an earlier ID of its own' {
        $trust = Get-Trust (New-List -Member 1, 2) (New-Kept -Known 1, 2, 3 -Former 3)
        $trust.RemovalOpen | Should -Be @(Get-Id 3)
        $trust.Lacks.DeviceId | Should -Be @(Get-Id 3)
        $kept = New-Kept -Known 1, 2, 3 -Former 3
        $kept.known[2].signingKey = $signingKeys[1]
        $trust = Get-Trust (New-List -Member 1, 2) $kept
        $trust.RemovalOpen.Count | Should -Be 0
        $trust.Lacks.DeviceId | Should -Be @(Get-Id 3)
        # With the key of another member it is no ID of this device.
        $kept.known[2].signingKey = $signingKeys[2]
        (Get-Trust (New-List -Member 1, 2) $kept).RemovalOpen | Should -Be @(Get-Id 3)
    }

    It 'a device that is not former here and that the list has not is lacking and no open removal' {
        $trust = Get-Trust (New-List -Member 1, 2) (New-Kept -Known 1, 2, 3)
        $trust.RemovalOpen.Count | Should -Be 0
        $trust.Lacks.Count | Should -Be 1
        $trust.Lacks[0].What, $trust.Lacks[0].DeviceId, $trust.Lacks[0].Name | Should -Be @('device', (Get-Id 3), 'device-3')
    }

    It 'tells a vault key that the list has not, also one of an epoch that it has' {
        $kept = New-Kept
        $kept.keys += New-Key 3 -Fill 99
        $trust = Get-Trust (New-List) $kept -ListKey 1, 2, 3, 4
        $trust.Lacks.What | Should -Be @('key', 'key')
        $trust.Lacks.KeyEpoch | Should -Be @(5, 3)
    }

    It 'a device whose own ID is former here is told so, and asks for no stop of itself' {
        $trust = Get-Trust (New-List -Member 1, 2) (New-Kept -Known 1, 2 -Former 1)
        $trust.OwnIdFormer | Should -BeTrue
        $trust.RemovalOpen.Count | Should -Be 0
        $trust.Members.deviceId | Should -Be @(Get-Id 2)
    }

    It 'names what is missing: <Want>' -ForEach @(
        @{ Want = 'Kept.known is missing'; Edit = { $kept.PSObject.Properties.Remove('known') } }
        @{ Want = 'Kept.vouched is missing'; Edit = { $kept.PSObject.Properties.Remove('vouched') } }
        @{ Want = 'Kept.keys is missing'; Edit = { $kept.PSObject.Properties.Remove('keys') } }
        @{ Want = 'Kept.keys is missing'; Edit = { $kept.keys = @() } }
        @{ Want = 'Kept.keys.key is missing'; Edit = { $kept.keys[0].key = $null } }
        @{ Want = 'Kept.keys.epoch is missing'; Edit = { $kept.keys[0].epoch = '1' } }
        @{ Want = 'Kept.vaultId is missing'; Edit = { $kept.vaultId = $null } }
        @{ Want = 'Kept.vaultId is that of another vault'; Edit = { $kept.vaultId = 'a1' * 16 } }
        @{ Want = 'Kept.known.former is missing'; Edit = { $kept.known[1].PSObject.Properties.Remove('former') } }
        @{ Want = 'Kept.known.signingKey is missing'; Edit = { $kept.known[1].signingKey = $null } }
        @{ Want = 'Kept.known.deviceId is missing'; Edit = { $kept.known += $null } }
        @{ Want = 'Kept.known.deviceId stands twice'; Edit = { $kept.known += $kept.known[0] } }
        @{ Want = 'Kept.known lacks a device'; Edit = { $kept.known = @($kept.known[0]) } }
        @{ Want = 'Kept.known lacks a device'; Edit = { $kept.known[2].former = $false } }
        @{ Want = 'Kept.known lacks a device'; Edit = { $kept.known = @($kept.known[0]); $with.Content = Get-Content2 (New-List) } }
        @{ Want = 'Kept.vouched has more entries'; Edit = { $kept.vouched = @(foreach ($i in 1..2001) { Get-Hash $i }) } }
        @{ Want = 'Kept.keys lacks a vault key'; Edit = { $kept.keys = @($kept.keys[0]) } }
        @{ Want = 'Kept.vouched holds something else'; Edit = { $kept.vouched = @($null) } }
        @{ Want = 'Kept.vouched holds something else'; Edit = { $kept.vouched = @('ab') } }
        @{ Want = 'ListKey is missing'; Edit = { $with.Remove('ListKey') } }
        @{ Want = 'ListKey is missing'; Edit = { $with.ListKey = $null } }
        @{ Want = 'Content.members is missing'; Edit = { $with.Content = [pscustomobject]@{ version = 5 } } }
        @{ Want = 'DeviceId is no member'; Edit = { $with.DeviceId = Get-Id 3 } }
        @{ Want = 'DeviceId is missing'; Edit = { $with.DeviceId = 'x' } }
    ) {
        $kept = New-Kept -Known 1, 2, 3 -Former 3
        $with = @{ Content = Get-Content2 (New-List -Former 3); Kept = $kept; DeviceId = Get-Id 1; ListKey = @(foreach ($i in 1..5) { New-Key $i }) }
        . $Edit
        { Resolve-StrongboxTrust @with } | Should -Throw "$Want*"
    }
}

Describe 'What an envelope is worth' {
    BeforeAll {
        # Device 3 was removed, and device 4 was removed and is a member of the list again.
        $trust = Get-Trust (New-List -Member 1, 2, 4 -Former 3) (New-Kept -Known 1, 2, 3, 4 -Former 3, 4 -Vouched (Get-Hash 7))
    }

    It '<Case>: <Want>' -ForEach @(
        @{ Case = 'of a member'; Hash = 1; Maker = 2; Want = $true }
        @{ Case = 'of a former member, not seen and not vouched for'; Hash = 1; Maker = 3; Want = $false }
        @{ Case = 'of a former member, taken here before'; Hash = 8; Maker = 3; Want = $true }
        @{ Case = 'of a former member, vouched for'; Hash = 7; Maker = 3; Want = $true }
        @{ Case = 'of a former member that is a member again'; Hash = 1; Maker = 4; Want = $false }
        @{ Case = 'of a device that nobody knows, vouched for'; Hash = 7; Maker = 9; Want = $false }
    ) {
        Test-StrongboxEnvelopeCounts -EnvelopeHash (Get-Hash $Hash) -DeviceId (Get-Id $Maker) -Trust $trust -Taken (Get-Hash 8), (Get-Hash 9) | Should -Be $Want
    }

    It 'does not count for taken when nothing was taken: <Case>' -ForEach @(@{ Case = 'left out'; With = @{} }, @{ Case = 'null'; With = @{ Taken = $null } }, @{ Case = 'empty'; With = @{ Taken = @() } }, @{ Case = 'null in it'; With = @{ Taken = @(, $null) } }) {
        Test-StrongboxEnvelopeCounts -EnvelopeHash (Get-Hash 8) -DeviceId (Get-Id 3) -Trust $trust @With | Should -BeFalse
    }

    It 'compares character by character' {
        $spelled = (Get-Hash 8) + [char]0x200D
        Test-StrongboxEnvelopeCounts -EnvelopeHash (Get-Hash 8) -DeviceId (Get-Id 3) -Trust $trust -Taken $spelled | Should -BeFalse
        Test-StrongboxEnvelopeCounts -EnvelopeHash (Get-Hash 8) -DeviceId ((Get-Id 2) + [char]0x200D) -Trust $trust | Should -BeFalse
    }

    It 'is false for a hash or a maker that is <Case>' -ForEach @(@{ Case = 'null'; Thing = $null }, @{ Case = 'empty'; Thing = '' }, @{ Case = 'a list'; Thing = @() }, @{ Case = 'a number'; Thing = 5 }) {
        Test-StrongboxEnvelopeCounts -EnvelopeHash $Thing -DeviceId (Get-Id 2) -Trust $trust | Should -BeFalse
        Test-StrongboxEnvelopeCounts -EnvelopeHash (Get-Hash 1) -DeviceId $Thing -Trust $trust | Should -BeFalse
    }

    It 'throws when Trust has no <Field>' -ForEach @(@{ Field = 'Members' }, @{ Field = 'Signers' }, @{ Field = 'Vouched' }) {
        $other = $trust | Select-Object Members, Signers, Vouched
        $other.$Field = $null
        { Test-StrongboxEnvelopeCounts -EnvelopeHash (Get-Hash 1) -DeviceId (Get-Id 2) -Trust $other } | Should -Throw "Trust.$Field is missing*"
    }
}

Describe 'Making a list' {
    It 'without a change it has the next version, the same members and no files' {
        $next = Get-Next (New-List -Former 3) (New-Kept -Known 1, 2, 3 -Former 3)
        $next.AlreadyHeld, $next.Fault | Should -Be @($false, $null)
        $next.Content.version | Should -Be 6
        $next.Content.version | Should -BeOfType [long]
        $next.Content.members.deviceId | Should -Be @((Get-Id 1), (Get-Id 2))
        $next.Content.members[0].keys | Should -Be $null
        $next.Content.former.deviceId | Should -Be @(Get-Id 3)
        $next.LeftOut -is [array] | Should -BeTrue
        $next.LeftOut.Count | Should -Be 0
        { ConvertTo-StrongboxDeviceListText -Content $next.Content } | Should -Throw 'Content.members.keys is missing*'
        Assert-Right $next.Content
    }

    It 'adds one device and removes another at once' {
        $next = Get-Next (New-List) (New-Kept) -With @{ Add = New-Member 4; Remove = Get-Id 2; Item = @() }
        $next.Content.members.deviceId | Should -Be @((Get-Id 1), (Get-Id 4))
        $next.Content.former.deviceId | Should -Be @(Get-Id 2)
        $next.Content.former[0].signingKey | Should -BeExactly $signingKeys[2]
        Assert-Right $next.Content
    }

    It 'has every former device and vault key that this device keeps, and no former one as a member' {
        $kept = New-Kept -Known 1, 2, 3, 4, 5 -Former 3, 4 -Epoch 1, 2, 3, 4, 5, 8
        $next = Get-Next (New-List -Member 1, 2, 3) $kept -With @{ Item = @() }
        $next.Content.members.deviceId | Should -Be @((Get-Id 1), (Get-Id 2))
        # Device 5 is on no list any more, and was not known to be former.
        $next.Content.former.deviceId | Should -Be @((Get-Id 3), (Get-Id 4), (Get-Id 5))
        $next.Keys.epoch | Should -Be @(1, 2, 3, 4, 5, 8)
        Assert-Right $next.Content
    }

    It 'gives <Fault> and no list: <Case>' -ForEach @(
        @{ Fault = 'own-id-former'; Case = 'its own ID is former here'; Kept = @{ Known = 1, 2; Former = 1 }; With = {} }
        @{ Fault = 'own-id-removed'; Case = 'it is to remove itself'; Kept = @{}; With = { $w.Remove = Get-Id 1 } }
        @{ Fault = 'unknown-device'; Case = 'an ID that nobody saw is to be removed'; Kept = @{}; With = { $w.Remove = Get-Id 9 } }
        @{ Fault = 'add-is-removed'; Case = 'the same device is to be added and removed'; Kept = @{}; With = { $w.Add = New-Member 2; $w.Remove = Get-Id 2 } }
        @{ Fault = 'add-is-removed'; Case = 'a member that is former here is to be added'; Kept = @{ Known = 1, 2; Former = 2 }; With = { $w.Add = New-Member 2 } }
        @{ Fault = 'device-twice'; Case = 'the new device has an ID that is known'; Kept = @{ Known = 1, 2, 3; Former = 3 }; With = { $w.Add = New-Member 4; $w.Add.deviceId = Get-Id 3 } }
        @{ Fault = 'signing-key-twice'; Case = 'the new device has one key of a member'; Kept = @{}; With = { $w.Add = New-Member 4; $w.Add.signingKey = $signingKeys[2] } }
        @{ Fault = 'public-key-twice'; Case = 'the new device has the public key of a member'; Kept = @{}; With = { $w.Add = New-Member 4; $w.Add.publicKey = 'age1madeup2' } }
        @{ Fault = 'public-key'; Case = 'the new device has no public key'; Kept = @{}; With = { $w.Add = New-Member 4; $w.Add.publicKey = $null } }
        @{ Fault = 'name'; Case = 'the new device has half a pair in its name'; Kept = @{}; With = { $w.Add = New-Member 4; $w.Add.name = "a$([char]0xD800)" } }
        @{ Fault = 'device-id'; Case = 'the new device is no object'; Kept = @{}; With = { $w.Add = 5 } }
    ) {
        $w = @{ Item = @() }
        . $With
        $next = Get-Next (New-List) (New-Kept @Kept) -With $w
        $next.Fault | Should -BeExactly $Fault
        $next.Content | Should -Be $null
        $next.AlreadyHeld | Should -BeFalse
    }

    It 'takes ten members and no eleventh, unless another one goes' {
        $kept = New-Kept -Known (1..10)
        $list = New-List -Member (1..10)
        (Get-Next $list $kept -With @{ Add = New-Member 11 }).Fault | Should -BeExactly 'too-many-devices'
        $next = Get-Next $list $kept -With @{ Add = New-Member 11; Remove = Get-Id 5; Item = @() }
        $next.Content.members.Count | Should -Be 10
        Assert-Right $next.Content
    }

    It 'makes none after the highest version there is' {
        (Get-Next (New-List -Version ([long]::MaxValue)) (New-Kept)).Fault | Should -BeExactly 'no-version-left'
        (Get-Next (New-List -Version ([long]::MaxValue - 1)) (New-Kept -Epoch 1, ([long]::MaxValue - 1))).Content.version | Should -Be ([long]::MaxValue)
    }

    It 'a change that the list holds is held: <Case>' -ForEach @(
        @{ Case = 'the added device is a member, under another ID'; Want = $true; With = { $w.Add = New-Member 2; $w.Add.deviceId = Get-Id 8 } }
        @{ Case = 'the removed one is former'; Want = $true; With = { $w.Remove = Get-Id 3 } }
        @{ Case = 'both'; Want = $true; With = { $w.Add = New-Member 2; $w.Remove = Get-Id 3 } }
        @{ Case = 'one of two is still a member'; Want = $false; With = { $w.Remove = (Get-Id 3), (Get-Id 2) } }
        @{ Case = 'the added one is there and the other not yet gone'; Want = $false; With = { $w.Add = New-Member 2; $w.Remove = Get-Id 5 } }
        @{ Case = 'the removed one is not named at all'; Want = $false; With = { $w.Remove = Get-Id 4 } }
        @{ Case = 'no change was asked for'; Want = $false; With = {} }
        @{ Case = 'an empty list of removals'; Want = $false; With = { $w.Remove = @() } }
    ) {
        $w = @{ Item = @() }
        . $With
        $next = Get-Next (New-List -Member 1, 2, 5 -Former 3) (New-Kept -Known 1, 2, 3, 4, 5 -Former 3, 4) -With $w
        $next.AlreadyHeld | Should -Be $Want
        $next.Fault | Should -Be $null
        ($null -eq $next.Content) | Should -Be $Want
        # A device that is there is not added again.
        if (-not $Want) { $next.Content.members.deviceId -ccontains (Get-Id 8) | Should -BeFalse; Assert-Right $next.Content }
    }

    It 'names what is missing: <Want>' -ForEach @(
        @{ Want = 'Item is missing'; Edit = { $w.Remove('Item') } }
        @{ Want = 'Item is null'; Edit = { $w.Item = $null } }
        @{ Want = 'Add is null'; Edit = { $w.Add = $null } }
        @{ Want = 'Remove is null'; Edit = { $w.Remove = $null } }
        @{ Want = 'Remove holds something else'; Edit = { $w.Remove = 'device-2' } }
        @{ Want = 'Item.envelopeHash is missing'; Edit = { $w.Item[0].PSObject.Properties.Remove('envelopeHash') } }
        @{ Want = 'Item.maker is missing'; Edit = { $w.Item[0].PSObject.Properties.Remove('maker') } }
        @{ Want = 'Item.maker is no device ID'; Edit = { $w.Item[0].maker = $null } }
        @{ Want = 'Item.updatedAt is missing'; Edit = { $w.Item[0].PSObject.Properties.Remove('updatedAt') } }
        @{ Want = 'Item.updatedAt is no text'; Edit = { $w.Item[0].updatedAt = [datetime]'2030-01-05' } }
        @{ Want = 'Item.seen is missing'; Edit = { $w.Item[0].PSObject.Properties.Remove('seen') } }
        @{ Want = 'Item.seen is no list'; Edit = { $w.Item[0].seen = $null } }
        @{ Want = 'Item.vouchedThere is no list'; Edit = { $w.Item[0].vouchedThere = $null } }
        @{ Want = 'Item.seen or Item.vouchedThere holds'; Edit = { $w.Item[0].seen[0].envelopeHash = $null } }
        @{ Want = 'Item.envelopeHash is missing'; Edit = { $w.Item = @(@{ maker = 'x' }) } }
    ) {
        $w = @{ Remove = Get-Id 2; Item = @(New-Item2 7 2) }
        . $Edit
        { Get-Next (New-List) (New-Kept) -With $w } | Should -Throw "$Want*"
    }
}

Describe 'What a new list needs of its caller' {
    It 'asks for the items when a member goes only because it is former here' {
        $list = New-List -Member 1, 2, 3
        $kept = New-Kept -Known 1, 2, 3 -Former 3
        { Get-Next $list $kept } | Should -Throw 'Item is missing*'
        { Get-Next $list $kept -With @{ Add = New-Member 4 } } | Should -Throw 'Item is missing*'
        $next = Get-Next $list $kept -With @{ Item = @(New-Item2 7 3) }
        $next.Content.members.deviceId | Should -Be (Get-Id 1), (Get-Id 2)
        $next.Content.vouched | Should -Be @(Get-Hash 7)
    }

    It 'makes no list without the vault key of the one before it' {
        { Get-Next (New-List) (New-Kept -Epoch 1, 2, 3, 4) } | Should -Throw 'Kept.keys lacks the vault key of the list*'
        (Get-Next (New-List) (New-Kept -Epoch 5)).Fault | Should -BeNullOrEmpty
    }
}

Describe 'What a new list vouches for' {
    It 'names a hash once that the device keeps twice' {
        $next = Get-Next (New-List) (New-Kept -Vouched (Get-Hash 7), (Get-Hash 7))
        $next.Fault | Should -BeNullOrEmpty
        $next.Content.vouched | Should -Be @(Get-Hash 7)
    }

    It 'keeps what has a place, then takes what the removed ones wrote, the earliest first, then what earlier lists left out' {
        $items = @(
            New-Item2 21 3 -Time '2029-01-01T00:00:00Z'
            New-Item2 11 2 -Time '2030-01-07T00:00:00Z'
            New-Item2 12 2 -Time '2030-01-06T00:00:00Z'
            New-Item2 13 2 -Time 'soon'
            New-Item2 14 1 -Time '2020-01-01T00:00:00Z'
            New-Item2 50 3 -Time '2020-01-01T00:00:00Z'
            [pscustomobject]@{ envelopeHash = $null; maker = $null; updatedAt = $null; seen = @(); vouchedThere = @() }
        )
        $next = Get-Next (New-List -Member 1, 2 -Former 3) (New-Kept -Known 1, 2, 3 -Former 3 -Vouched (Get-Hash 51), (Get-Hash 50)) -With @{ Remove = Get-Id 2; Item = $items }
        $next.Content.vouched | Should -Be @(foreach ($i in 51, 50, 12, 11, 13, 21) { Get-Hash $i })
        Assert-Right $next.Content
    }

    It 'drops a hash whose item moved on: <Case>' -ForEach @(
        @{ Case = 'taken before, and another is the last seen'; Item = @{ Hash = 8; Maker = 1; Seen = 7 }; Want = @() }
        @{ Case = 'read in the history, and another is the last seen'; Item = @{ Hash = 8; Maker = 1; There = 7 }; Want = @() }
        @{ Case = 'the last seen one itself'; Item = @{ Hash = 7; Maker = 3; There = 7 }; Want = @(7) }
        @{ Case = 'one that this device knows nothing of'; Item = @{ Hash = 8; Maker = 1 }; Want = @(7) }
    ) {
        $next = Get-Next (New-List -Former 3) (New-Kept -Known 1, 2, 3 -Former 3 -Vouched (Get-Hash 7)) -With @{ Item = @(New-Item2 @Item) }
        $next.Content.vouched -is [array] | Should -BeTrue
        @($next.Content.vouched) | Should -Be @(foreach ($i in $Want) { Get-Hash $i })
    }

    It 'keeps a hash when the server has nothing of the item, because nothing shows that it moved on' {
        $item = New-Item2 7 3
        $item.envelopeHash = $null
        (Get-Next (New-List -Former 3) (New-Kept -Known 1, 2, 3 -Former 3 -Vouched (Get-Hash 7)) -With @{ Item = @($item) }).Content.vouched | Should -Be @(Get-Hash 7)
    }

    It 'fills 2,000 places and says how many of which device found none' {
        $kept = New-Kept -Known 1, 2, 3 -Former 3 -Vouched @(foreach ($i in 1..1997) { Get-Hash $i })
        $items = @(
            New-Item2 5001 3 -Time '2029-01-01T00:00:00Z'
            New-Item2 5002 3 -Time '2029-01-01T00:00:01Z'
            foreach ($i in 9..0) { New-Item2 (4000 + $i) 2 -Time "2030-01-05T00:00:0${i}Z" }
            # An item that was written anew gives its place up.
            New-Item2 6000 1 -Seen 1
        )
        $next = Get-Next (New-List -Member 1, 2 -Former 3) $kept -With @{ Remove = Get-Id 2; Item = $items }
        $next.Content.vouched.Count | Should -Be 2000
        $next.Content.vouched[0] | Should -Be (Get-Hash 2)
        $next.Content.vouched[1996..1999] | Should -Be @(foreach ($i in 4000..4003) { Get-Hash $i })
        $next.LeftOut.DeviceId | Should -Be @((Get-Id 2), (Get-Id 3))
        $next.LeftOut.Name | Should -Be @('device-2', 'device-3')
        $next.LeftOut.Count | Should -Be 2
        @($next.LeftOut | ForEach-Object { $_.Count }) | Should -Be @(6, 2)
        Assert-Right $next.Content
    }

    It 'gives the same order for the same time, whatever the order of the items' {
        $items = @(foreach ($i in 3, 1, 2) { New-Item2 $i 2 })
        (Get-Next (New-List) (New-Kept) -With @{ Remove = Get-Id 2; Item = $items }).Content.vouched | Should -Be @((Get-Hash 1), (Get-Hash 2), (Get-Hash 3))
    }
}

Describe 'The room of a list' {
    BeforeAll {
        $long = 'a' * 1949
        $keys = @(Get-ManyKeys 1000)
        # Ten members with keys of the length that age 1.4.0 gives, and as many lists behind them as Lists says.
        function New-Large {
            param([int] $Lists)
            $list = New-List -Member (1..10) -Version $Lists -Edit {
                foreach ($m in $l.members) { $m.publicKey = 'age1' + '{0:d6}' -f [int]$m.name.Substring(7) + $long }
                $l.former = @(for ($i = 0; $i -lt $Lists; $i++) { [ordered]@{ deviceId = Get-Id (100 + $i); name = 'x' * 100; signingKey = $keys[$i] } })
            }
            $kept = New-Kept -Known (1..10) -Epoch (1..$Lists)
            $kept.known += foreach ($f in $list.former) { [pscustomobject]@{ deviceId = $f.deviceId; name = $f.name; signingKey = $f.signingKey; former = $true } }
            @{ List = $list; Kept = $kept }
        }
    }

    It 'stands with all places taken, so a list that adds has no room and each that removes has' {
        $low = 1; $high = 1000
        # The last number of lists that still leaves room for one more.
        while ($high - $low -gt 1) {
            $mid = [int][Math]::Floor(($low + $high) / 2)
            $try = New-Large $mid
            $next = Get-Next $try.List $try.Kept
            if ($next.Fault) { $next.Fault | Should -BeExactly 'too-large'; $next.Content | Should -Be $null; $next.Size | Should -BeGreaterThan 1048576; $high = $mid }
            else { $next.Size | Should -BeLessOrEqual 1048576; $low = $mid }
        }
        $low | Should -BeGreaterThan 400
        # At $high the list that counts was itself the last that fitted.
        $full = New-Large $high
        $add = New-Member 11 ('age1' + '000011' + $long)
        (Get-Next $full.List $full.Kept -With @{ Add = $add; Remove = Get-Id 2; Item = @() }).Fault | Should -BeExactly 'too-large'
        foreach ($i in 2, 10) {
            $gone = Get-Next $full.List $full.Kept -With @{ Remove = Get-Id $i; Item = @() }
            $gone.Fault | Should -Be $null
            $gone.Content.members.Count | Should -Be 9
        }
    }

    It 'is the size of the request with real files, and does not depend on how many places are taken' {
        $try = New-Large 40
        $next = Get-Next $try.List $try.Kept
        $try.Kept.vouched = [string[]]@(foreach ($i in 1..2000) { Get-Hash $i })
        $full = Get-Next $try.List $try.Kept
        $full.Size | Should -Be $next.Size
        # A file of age 1.4.0 for these 41 keys, by the numbers of the document.
        $inside = '{"format":2,"vaultId":"' + 'a' * 32 + '","baseKey":"' + 'a' * 44 + '","newest":"' + 'a' * 64 + '","keys":[' +
        ((@($full.Keys) + (New-Key 41) | ForEach-Object { ConvertTo-Json $_ -Compress }) -join ',') + ']}'
        foreach ($member in $full.Content.members) { $member.keys = [Convert]::ToBase64String([byte[]]::new(1659 + $inside.Length)) }
        $signed = Get-Signed (ConvertTo-StrongboxDeviceListText -Content $full.Content)
        $signed.madeFrom = 'a' * 64
        $real = [System.Text.Encoding]::UTF8.GetByteCount((ConvertTo-Json $signed -Compress))
        $full.Size | Should -BeGreaterOrEqual $real
        $full.Size - $real | Should -BeLessThan 250
    }
}
