#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $savedHome = $env:STRONGBOX_HOME
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    $module = Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1') -Force -PassThru

    # Calls a private function of the module.
    function Invoke-Private { param([string] $Name, [hashtable] $With) & $module { param($N, $W) & $N @W } $Name $With }

    # The inputs of the worked example in docs/SYNC-API.md.
    $baseKey = [byte[]](0..31)
    $keyOne = [byte[]](32..63)
    $keyTwo = [byte[]](96..127)
    $vaultId = 'a0a1a2a3a4a5a6a7a8a9aaabacadaeaf'
    $itemId = '699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273'
    $deviceOne = 'd1' * 16
    $deviceTwo = 'd2' * 16
    $keyList = @(
        [pscustomobject]@{ epoch = 1; key = [Convert]::ToBase64String($keyOne) }
        [pscustomobject]@{ epoch = 2; key = [Convert]::ToBase64String($keyTwo) }
    )

    $document = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..' 'docs' 'SYNC-API.md'))
    $blocks = @([regex]::Matches($document, '(?s)```json\r?\n(\{\r?\n  "itemId".*?)```') | ForEach-Object { $_.Groups[1].Value })
    $docItem, $docKept, $docConflict = $blocks | ForEach-Object { Invoke-Private ConvertFrom-StrongboxJson @{ Text = $_ } }
    $docPayloadText = [regex]::Match($document, '\{"format":2,"kind":"item"[^\r\n]*\}').Value
    $docSigners = @([regex]::Matches($document, '"deviceId": "(d[12]{1}[^"]+)", "name": "device-[a-z]+", "publicKey": "[^"]+", "signingKey": "([^"]+)"') |
            ForEach-Object { [pscustomobject]@{ deviceId = $_.Groups[1].Value; signingKey = $_.Groups[2].Value } })

    # Devices of the tests, whose private halves are here.
    $pairOne = Invoke-Private New-StrongboxSigningKey @{}
    $pairTwo = Invoke-Private New-StrongboxSigningKey @{}
    $signers = @(
        [pscustomobject]@{ deviceId = $deviceOne; signingKey = $pairOne.PublicKey }
        [pscustomobject]@{ deviceId = $deviceTwo; signingKey = $pairTwo.PublicKey }
    )

    function New-Payload {
        # A content with the form. Edit changes it.
        param([scriptblock] $Edit = {}, [string] $Kind = 'item')
        $p = [ordered]@{
            format = 2; kind = $Kind; itemId = $itemId; recordId = ($Kind -ceq 'item' ? 'e1' * 16 : $null); name = 'demo.Api_Key'; project = 'shop'
            value = 'made-up-01'; deleted = $false
            notes = [ordered]@{ purpose = $null; usedBy = @('web', 'worker'); owner = $null; rotationDays = 90; status = 'keep'; oldName = $null }
            lastRotated = '2030-01-05T09:29:00Z'; changedAt = '2030-01-05T09:29:00Z'; changedBy = $deviceOne; settles = @()
        }
        . $Edit
        $p
    }
    function New-Removal {
        param([scriptblock] $Then = {})
        New-Payload { $p.deleted = $true; $p.Remove('value'); $p.Remove('notes'); . $Then }
    }
    function New-Conflict {
        param([scriptblock] $Edit = {})
        $c = [ordered]@{
            format = 2; kind = 'conflict'; itemId = $itemId; name = 'demo.Api_Key'; project = 'shop'; foundAt = '2030-01-05T09:30:00Z'
            choices = @(
                [ordered]@{ origin = 'server'; payload = New-Payload }
                [ordered]@{ origin = 'record'; payload = New-Payload { $p.value = 'made-up-00' } -Kind kept }
            )
        }
        . $Edit
        $c
    }
    function Get-Fault { param($Payload) Invoke-Private Get-StrongboxFormFault @{ Payload = $Payload } }
    function Get-Base { param($Payload, [switch] $ValueOnly) Invoke-Private Get-StrongboxItemBase @{ Payload = $Payload; Key = $baseKey; ValueOnly = $ValueOnly } }
    function Get-Id { param([string] $Name) Invoke-Private Get-StrongboxItemId @{ InternalName = $Name; Key = $baseKey } }
    function Get-Hash { param($Envelope, [string] $Kind = 'item') Invoke-Private Get-StrongboxEnvelopeHash @{ Envelope = $Envelope; Kind = $Kind; VaultId = $vaultId } }
    function Protect-Item {
        param($Payload = (New-Payload), [long] $Revision = 1, [long] $Epoch = 1, [byte[]] $Key = $keyOne, [hashtable] $With = @{})
        $all = @{ Payload = $Payload; Key = $Key; VaultId = $vaultId; Revision = $Revision; KeyEpoch = $Epoch; DeviceId = $deviceOne; SigningKey = $pairOne.PrivateKey }
        foreach ($name in $With.Keys) { $all[$name] = $With[$name] }
        Invoke-Private Protect-StrongboxItem $all
    }
    function Unprotect-Item {
        param($Envelope, [object[]] $Keys = $keyList, [object[]] $Signer = $signers, [string[]] $Kind, [string] $Vault = $vaultId)
        $all = @{ Envelope = $Envelope; KeyList = $Keys; VaultId = $Vault; Signer = $Signer; BaseKey = $baseKey }
        if ($Kind) { $all.Kind = $Kind }
        Invoke-Private Unprotect-StrongboxItem $all
    }
    function Protect-Raw {
        # Seals and signs any text, as a member could with a program of its own.
        param([string] $Json, [string] $Kind = 'item', [long] $Revision = 1, [string] $Id = $itemId)
        $nonce = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(12)
        $plain = [System.Text.Encoding]::UTF8.GetBytes($Json)
        $cipher = [byte[]]::new($plain.Length)
        $tag = [byte[]]::new(16)
        $aes = [System.Security.Cryptography.AesGcm]::new($keyOne, 16)
        $aes.Encrypt($nonce, $plain, $cipher, $tag, [System.Text.Encoding]::UTF8.GetBytes("strongbox-sync/2|$vaultId|$Id|$Revision|1"))
        $aes.Dispose()
        $envelope = [pscustomobject]@{
            itemId = $Id; revision = $Revision; keyEpoch = 1L; keyHash = $docItem.keyHash; deviceId = $deviceOne
            nonce = [Convert]::ToBase64String($nonce); tag = [Convert]::ToBase64String($tag); ciphertext = [Convert]::ToBase64String($cipher); signature = ''
        }
        Set-Signature $envelope $Kind
        $envelope
    }
    function Set-Signature {
        param($Envelope, [string] $Kind = 'item', [string] $Vault = $vaultId)
        $bytes = [byte[]]([Convert]::FromBase64String($Envelope.nonce) + [Convert]::FromBase64String($Envelope.tag) + [Convert]::FromBase64String($Envelope.ciphertext))
        $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        $Envelope.signature = Invoke-Private New-StrongboxSignature @{ Kind = 'envelope'; PrivateKey = $pairOne.PrivateKey
            Field = @($Kind, $Vault, $Envelope.itemId, "$($Envelope.revision)", "$($Envelope.keyEpoch)", $Envelope.keyHash, $Envelope.deviceId, $hash)
        }
    }
    function Copy-Envelope {
        param($Envelope, [hashtable] $With = @{})
        $copy = [ordered]@{}
        foreach ($property in $Envelope.PSObject.Properties) { $copy[$property.Name] = $property.Value }
        foreach ($name in $With.Keys) { $copy[$name] = $With[$name] }
        [pscustomobject]$copy
    }
    function Edit-Bytes {
        param([string] $Text, [int] $At = 0)
        $bytes = [Convert]::FromBase64String($Text)
        $bytes[$At] = $bytes[$At] -bxor 1
        [Convert]::ToBase64String($bytes)
    }
    function Add-Padding {
        # Adds a field that no reader knows, until the JSON has this many bytes.
        param([string] $Json, [int] $Bytes)
        $Json.TrimEnd('}') + ',"pad":"' + 'x' * ($Bytes - $Json.Length - 9) + '"}'
    }
    function Assert-Fails {
        # The one message with the item ID and nothing else, under the given ID.
        param([scriptblock] $Do, [string] $ErrorId = 'StrongboxDoesNotOpen', [string] $Id = $itemId)
        $failure = $null
        try { & $Do | Out-Null } catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly $ErrorId
        $failure.Exception.Message | Should -BeExactly "this item was changed or does not belong here: $Id"
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
}

Describe 'The worked example' {
    It 'splits the name and gives its item ID' {
        $split = Invoke-Private Split-StrongboxInternalName @{ InternalName = 'demo.Api_Key::shop' }
        $split.Name | Should -BeExactly 'demo.Api_Key'
        $split.Project | Should -BeExactly 'shop'
        Get-Id 'demo.Api_Key::shop' | Should -BeExactly $itemId
    }

    It 'gives the normal form' {
        $bytes = Invoke-Private Get-StrongboxNormalForm @{ Payload = New-Payload }
        [System.Text.Encoding]::UTF8.GetString([byte[]]$bytes) | Should -BeExactly "name:12:demo.api_key`nproject:4:shop`nvalue:10:made-up-01`nusedBy:3:web`nusedBy:6:worker`nrotationDays:2:90`n"
    }

    It 'gives base, valueBase and the base of the removal' {
        Get-Base (New-Payload) | Should -BeExactly '0b729abe9218f2631928419d395d3cbaa7e8c4d823278154f10e8f75ef9201cc'
        Get-Base (New-Payload) -ValueOnly | Should -BeExactly 'dc51db5399d739b3616890ecbd3e9456f30386da3737bdb23f13c0a18b292d15'
        Get-Base (New-Removal) | Should -BeExactly '80cdc7b1770c201ffed23242abf38357851cf256a3cb60b59a6842a24e36668f'
    }

    It 'gives the payload' {
        $docPayloadText | Should -Not -BeNullOrEmpty
        Invoke-Private ConvertTo-StrongboxPayloadText @{ Payload = New-Payload } | Should -BeExactly $docPayloadText
    }

    It 'gives both key hashes' {
        Invoke-Private Get-StrongboxKeyHash @{ Key = $keyOne; VaultId = $vaultId; KeyEpoch = 1 } | Should -BeExactly $docItem.keyHash
        Invoke-Private Get-StrongboxKeyHash @{ Key = $keyTwo; VaultId = $vaultId; KeyEpoch = 2 } | Should -BeExactly $docConflict.keyHash
    }

    It 'opens the <Kind> envelope, and seals its payload to the same bytes' -ForEach @(
        @{ Kind = 'item'; Hash = 'c1e31d13be1fe5516925c3957449106e29817b507f9ae3088b6794013eced780' }
        @{ Kind = 'kept'; Hash = 'c4d0a2a768f73f5dbc6a1c011b14f4d28a6ca15acb523d4f609bd60802b9861b' }
        @{ Kind = 'conflict'; Hash = '7a2f5d8a664eab9ae8694526c7ea5a971fa232f2fa156461e2d88ee9590dd595' }
    ) {
        $envelope = @{ item = $docItem; kept = $docKept; conflict = $docConflict }[$Kind]
        Get-Hash $envelope $Kind | Should -BeExactly $Hash
        $opened = Unprotect-Item $envelope -Kind $Kind -Signer $docSigners
        $opened.Kind | Should -BeExactly $Kind
        $opened.EnvelopeHash | Should -BeExactly $Hash
        $value = $Kind -ceq 'conflict' ? $opened.Payload.choices[1].payload.value : $opened.Payload.value
        $value | Should -BeExactly ($Kind -ceq 'item' ? 'made-up-01' : 'made-up-00')

        $script:docNonce = [Convert]::FromBase64String($envelope.nonce)
        Mock -ModuleName Strongbox New-StrongboxNonce { , $docNonce } -ParameterFilter { $true }
        $key = $envelope.keyEpoch -eq 1 ? $keyOne : $keyTwo
        $sealed = Protect-Item $opened.Payload -Revision $envelope.revision -Epoch $envelope.keyEpoch -Key $key -With @{ DeviceId = $envelope.deviceId }
        foreach ($field in 'itemId', 'revision', 'keyEpoch', 'keyHash', 'nonce', 'tag', 'ciphertext', 'deviceId') {
            $sealed.$field | Should -BeExactly $envelope.$field
        }
        Get-Hash $sealed $Kind | Should -BeExactly $Hash
    }
}

Describe 'Splitting an internal name' {
    It 'gives <Name> and <Project> for <Text>' -ForEach @(
        @{ Text = 'a'; Name = 'a'; Project = $null }
        @{ Text = 'a::b'; Name = 'a'; Project = 'b' }
        @{ Text = 'a::b::c'; Name = 'a::b'; Project = 'c' }
        @{ Text = 'a:::b'; Name = 'a:'; Project = 'b' }
        @{ Text = '::a'; Name = '::a'; Project = $null }
        @{ Text = 'a::'; Name = 'a::'; Project = $null }
        @{ Text = 'a::b::'; Name = 'a::b::'; Project = $null }
        @{ Text = "a:$([char]0x200D):b"; Name = "a:$([char]0x200D):b"; Project = $null }
        @{ Text = "a::b:$([char]0x200D):c"; Name = 'a'; Project = "b:$([char]0x200D):c" }
    ) {
        $split = Invoke-Private Split-StrongboxInternalName @{ InternalName = $Text }
        [string]::Equals($split.Name, $Name, 'Ordinal') | Should -BeTrue
        [string]::Equals($split.Project, $Project, 'Ordinal') | Should -BeTrue
    }

    It 'gives the same ID and base under a culture whose small I has no dot' {
        $payload = New-Payload { $p.name = 'DEMO.API_KEYI'; $p.project = 'SHOPI' }
        $saved = [cultureinfo]::CurrentCulture
        try {
            $given = foreach ($culture in 'en-US', 'tr-TR') {
                [cultureinfo]::CurrentCulture = $culture
                "$(Get-Id 'DEMO.API_KEYI::SHOPI') $(Get-Base $payload)"
            }
        } finally {
            [cultureinfo]::CurrentCulture = $saved
        }
        $given[1] | Should -BeExactly $given[0]
    }

    It 'gives one ID for two spellings, and another for an invisible character' {
        Get-Id 'DEMO.api_KEY::Shop' | Should -BeExactly $itemId
        Get-Id "demo.api_key$([char]0x200D)::shop" | Should -Not -BeExactly $itemId
    }
}

Describe 'base' {
    It 'is the same for null, empty and missing notes and a status of keep' {
        $none = Get-Base (New-Payload { $p.Remove('notes') })
        Get-Base (New-Payload { $p.notes = $null }) | Should -BeExactly $none
        Get-Base (New-Payload { $p.notes = @{} }) | Should -BeExactly $none
        Get-Base (New-Payload { $p.notes = @{ purpose = ''; usedBy = @(); owner = $null; rotationDays = ''; status = 'keep'; oldName = '' } }) | Should -BeExactly $none
        Get-Base (New-Payload { $p.notes = @{ usedBy = @('', $null) } }) | Should -BeExactly $none
        Get-Base (New-Payload { $p.notes = @{ status = 'Keep' } }) | Should -Not -BeExactly $none
        Get-Base (New-Payload { $p.notes = @{ status = "keep$([char]0x200D)" } }) | Should -Not -BeExactly $none
        Get-Base (New-Payload { $p.notes = @{ rotationDays = 0 } }) | Should -Not -BeExactly $none
    }

    It 'takes the number 90 and the texts 90 and 090 as one' {
        $base = Get-Base (New-Payload)
        Get-Base (New-Payload { $p.notes.rotationDays = '90' }) | Should -BeExactly $base
        Get-Base (New-Payload { $p.notes.rotationDays = '090' }) | Should -BeExactly $base
        Get-Base (New-Payload { $p.notes.rotationDays = 90L }) | Should -BeExactly $base
        Get-Base (New-Payload { $p.notes.rotationDays = 91 }) | Should -Not -BeExactly $base
        Get-Base (New-Payload { $p.notes.rotationDays = '0' }) | Should -BeExactly (Get-Base (New-Payload { $p.notes.rotationDays = 0 }))
    }

    It 'takes a single text as a list of one, and keeps the order of a list' {
        Get-Base (New-Payload { $p.notes.usedBy = 'web' }) | Should -BeExactly (Get-Base (New-Payload { $p.notes.usedBy = @('web') }))
        Get-Base (New-Payload { $p.notes.usedBy = @('worker', 'web') }) | Should -Not -BeExactly (Get-Base (New-Payload))
    }

    It 'is one for two spellings of name and project, while the payload keeps the spelling' {
        $other = New-Payload { $p.name = 'DEMO.api_key'; $p.project = 'SHOP' }
        Get-Base $other | Should -BeExactly (Get-Base (New-Payload))
        $opened = Unprotect-Item (Protect-Item $other)
        $opened.Payload.name | Should -BeExactly 'DEMO.api_key'
        $opened.Payload.project | Should -BeExactly 'SHOP'
    }

    It 'differs for an invisible character, a line end and the Unicode form' {
        $base = foreach ($value in 'made-up', "made$([char]0x200D)-up", "made-up`n", "made-up`r`n", "$([char]0xE9)", "e$([char]0x301)", '') {
            Get-Base (New-Payload { $p.value = $value }) -ValueOnly
        }
        ($base | Select-Object -Unique).Count | Should -Be 7
    }

    It 'throws for a content without a value, without naming it' {
        { Get-Base (New-Payload { $p.value = $null }) } | Should -Throw 'This content has neither a value nor a removal.'
    }
}

Describe 'The form of a payload' {
    BeforeDiscovery {
        $refused = @(
            @{ Case = 'another format'; Edit = { $p.format = 1 } }
            @{ Case = 'a format as text'; Edit = { $p.format = '2' } }
            @{ Case = 'another kind'; Edit = { $p.kind = 'Item' } }
            @{ Case = 'an item ID in capitals'; Edit = { $p.itemId = $p.itemId.ToUpperInvariant() } }
            @{ Case = 'an item without recordId'; Edit = { $p.recordId = $null } }
            @{ Case = 'a recordId that is none'; Edit = { $p.recordId = 'abc' } }
            @{ Case = 'no name'; Edit = { $p.name = $null; $p.project = $null } }
            @{ Case = 'an empty name'; Edit = { $p.name = ''; $p.project = $null } }
            @{ Case = 'a project that is a number'; Edit = { $p.project = 5 } }
            @{ Case = 'an empty project'; Edit = { $p.project = '' } }
            @{ Case = 'a project left in the name'; Edit = { $p.name = 'a::b'; $p.project = $null } }
            @{ Case = 'a project with two colons in it'; Edit = { $p.name = 'a'; $p.project = 'b::c' } }
            @{ Case = 'a project that begins with a colon'; Edit = { $p.name = 'a'; $p.project = ':b' } }
            @{ Case = 'neither value nor removal'; Edit = { $p.value = $null } }
            @{ Case = 'a value that is a number'; Edit = { $p.value = 5 } }
            @{ Case = 'a missing deleted'; Edit = { $p.Remove('deleted') } }
            @{ Case = 'a deleted that is text'; Edit = { $p.deleted = 'false' } }
            @{ Case = 'a removal with a value'; Edit = { $p.deleted = $true; $p.Remove('notes') } }
            @{ Case = 'a removal with notes'; Edit = { $p.deleted = $true; $p.Remove('value') } }
            @{ Case = 'no notes'; Edit = { $p.Remove('notes') } }
            @{ Case = 'notes that are a list'; Edit = { $p.notes = @('a', 'b') } }
            @{ Case = 'a note that is a number'; Edit = { $p.notes.purpose = 5 } }
            @{ Case = 'rotationDays below 0'; Edit = { $p.notes.rotationDays = -1 } }
            @{ Case = 'rotationDays above the highest'; Edit = { $p.notes.rotationDays = 2147483648 } }
            @{ Case = 'rotationDays with a fraction'; Edit = { $p.notes.rotationDays = 1.5 } }
            @{ Case = 'rotationDays as text'; Edit = { $p.notes.rotationDays = '90' } }
            @{ Case = 'an empty entry in usedBy'; Edit = { $p.notes.usedBy = @('web', '') } }
            @{ Case = 'a null entry in usedBy'; Edit = { $p.notes.usedBy = @('web', $null) } }
            @{ Case = 'a usedBy that is one text'; Edit = { $p.notes.usedBy = 'web' } }
            @{ Case = 'half a pair in the value'; Edit = { $p.value = "a$([char]0xD83D)" } }
            @{ Case = 'the second half in the value'; Edit = { $p.value = "$([char]0xDE00)a" } }
            @{ Case = 'half a pair in a note'; Edit = { $p.notes.oldName = "$([char]0xD83D)a" } }
            @{ Case = 'half a pair in usedBy'; Edit = { $p.notes.usedBy = @("$([char]0xD83D)") } }
            @{ Case = 'the halves of a pair in two entries of usedBy'; Edit = { $p.notes.usedBy = @("a$([char]0xD83D)", "$([char]0xDE00)b") } }
            @{ Case = 'half a pair in a time'; Edit = { $p.lastRotated = "$([char]0xD83D)" } }
            @{ Case = 'a time of 41 characters'; Edit = { $p.lastRotated = 'x' * 41 } }
            @{ Case = 'a changedAt of 41 characters'; Edit = { $p.changedAt = 'x' * 41 } }
            @{ Case = 'a changedBy that is no device ID'; Edit = { $p.changedBy = 'device-one' } }
            @{ Case = 'missing settles'; Edit = { $p.Remove('settles') } }
            @{ Case = 'settles with something else than a base'; Edit = { $p.settles = @('abc') } }
            @{ Case = 'settles with a base in capitals behind a good one'; Edit = { $p.settles = @(('ab' * 32), ('AB' * 32)) } }
            @{ Case = 'settles with the right number of characters in two wrong entries'; Edit = { $p.settles = @(('ab' * 31), ('ab' * 33)) } }
            @{ Case = 'a name with psht:'; Edit = { $p.name = 'psht:a' } }
            @{ Case = 'a name like a date'; Edit = { $p.name = '2030-01-05T' } }
            @{ Case = 'a name like no real date'; Edit = { $p.name = '9999-99-99Tx' } }
            @{ Case = 'a name with /Date('; Edit = { $p.name = '/Date(1)/' } }
            @{ Case = 'an owner like a date'; Edit = { $p.notes.owner = '2030-01-05T09:29:00Z' } }
            @{ Case = 'an owner with /Date('; Edit = { $p.notes.owner = '/Date(' } }
        )
        $taken = @(
            @{ Case = 'no project'; Edit = { $p.name = 'a'; $p.project = $null } }
            @{ Case = 'colons in the name before the project'; Edit = { $p.name = 'a::b'; $p.project = 'c' } }
            @{ Case = 'an invisible character between two colons'; Edit = { $p.name = "a:$([char]0x200D):b"; $p.project = $null } }
            @{ Case = 'an empty value'; Edit = { $p.value = '' } }
            @{ Case = 'a removal'; Edit = { $p.deleted = $true; $p.Remove('value'); $p.Remove('notes') } }
            @{ Case = 'notes without any field'; Edit = { $p.notes = [ordered]@{} } }
            @{ Case = 'rotationDays 0'; Edit = { $p.notes.rotationDays = 0 } }
            @{ Case = 'the highest rotationDays'; Edit = { $p.notes.rotationDays = 2147483647 } }
            @{ Case = 'an empty usedBy'; Edit = { $p.notes.usedBy = @() } }
            @{ Case = 'a usedBy of one'; Edit = { $p.notes.usedBy = @('web') } }
            @{ Case = 'a whole pair'; Edit = { $p.value = [char]::ConvertFromUtf32(0x1F600) } }
            @{ Case = 'a time of 40 characters'; Edit = { $p.lastRotated = 'x' * 40; $p.changedAt = 'x' * 40 } }
            @{ Case = 'no times'; Edit = { $p.lastRotated = $null; $p.changedAt = $null } }
            @{ Case = 'settles with a base'; Edit = { $p.settles = @('ab' * 32) } }
            @{ Case = 'a name with PSHT:'; Edit = { $p.name = 'PSHT:a' } }
            @{ Case = 'a name with psht: further on'; Edit = { $p.name = 'a.psht:' } }
            @{ Case = 'a name like a date with a small t'; Edit = { $p.name = '2030-01-05t' } }
            @{ Case = 'a name with /date('; Edit = { $p.name = '/date(1)/' } }
            @{ Case = 'an owner like a date with a small t'; Edit = { $p.notes.owner = '2030-01-05t' } }
            @{ Case = 'an owner with /date('; Edit = { $p.notes.owner = '/date(' } }
            @{ Case = 'an owner that is only a date'; Edit = { $p.notes.owner = '2030-01-05' } }
            @{ Case = 'a purpose and a value like a date'; Edit = { $p.notes.purpose = '2030-01-05T'; $p.value = '2030-01-05T09:29:00Z' } }
        )
    }

    It 'refuses <Case>, and an envelope with it does not open' -ForEach $refused {
        $payload = New-Payload $Edit
        Get-Fault $payload | Should -Not -BeNullOrEmpty
        { Protect-Item $payload } | Should -Throw -ErrorId 'StrongboxNoForm'
        # A name of its own needs its own ID, so that only the form is wrong.
        $id = $itemId
        if ($payload.name -and $payload.project -isnot [int]) {
            $id = Get-Id ($null -eq $payload.project ? $payload.name : "$($payload.name)::$($payload.project)")
        }
        if ($payload.itemId -ceq $itemId) { $payload.itemId = $id }
        $json = ConvertTo-Json $payload -Depth 5 -Compress -EscapeHandling EscapeNonAscii
        Assert-Fails { Unprotect-Item (Protect-Raw $json -Id $id) -Kind item, kept } -Id $id
    }

    It 'takes <Case>, and gives it back as it was' -ForEach $taken {
        $payload = New-Payload $Edit
        $payload.itemId = Get-Id ($null -eq $payload.project ? $payload.name : "$($payload.name)::$($payload.project)")
        Get-Fault $payload | Should -BeNullOrEmpty
        $opened = Unprotect-Item (Protect-Item $payload)
        Get-Base $opened.Payload | Should -BeExactly (Get-Base $payload)
        Invoke-Private ConvertTo-StrongboxPayloadText @{ Payload = $opened.Payload } |
            Should -BeExactly (Invoke-Private ConvertTo-StrongboxPayloadText @{ Payload = $payload })
    }

    It 'refuses something that is no payload' {
        foreach ($thing in $null, 'text', 5, @(1, 2)) { Get-Fault $thing | Should -Not -BeNullOrEmpty }
    }

    It 'asks a kept content for no recordId and no settles' {
        Get-Fault (New-Payload -Kind kept) | Should -BeNullOrEmpty
        Get-Fault (New-Payload { $p.recordId = 'e1' * 16 } -Kind kept) | Should -Not -BeNullOrEmpty
        Get-Fault (New-Payload { $p.settles = @('ab' * 32) } -Kind kept) | Should -Not -BeNullOrEmpty
    }

    It 'refuses a conflict with <Case>' -ForEach @(
        @{ Case = 'a choice without the form'; Edit = { $c.choices[1].payload.notes.rotationDays = -1 } }
        @{ Case = 'a first choice of kind kept'; Edit = { $c.choices[0].payload = New-Payload -Kind kept } }
        @{ Case = 'a later choice of kind item'; Edit = { $c.choices[1].payload = New-Payload } }
        @{ Case = 'a first choice of another origin'; Edit = { $c.choices[0].origin = 'record' } }
        @{ Case = 'an origin that is none'; Edit = { $c.choices[1].origin = 'elsewhere' } }
        @{ Case = 'a value without recordId as the first choice'; Edit = { $c.choices[0].payload.recordId = $null } }
        @{ Case = 'a conflict as a choice'; Edit = { $c.choices[1].payload = New-Conflict } }
        @{ Case = 'no choices'; Edit = { $c.choices = @() } }
        @{ Case = '101 choices'; Edit = { $c.choices = @($c.choices[0]) + @($c.choices[1]) * 100 } }
        @{ Case = 'a name with psht:'; Edit = { $c.name = 'psht:a' } }
        @{ Case = 'no foundAt'; Edit = { $c.foundAt = $null } }
        @{ Case = 'a foundAt that is a number'; Edit = { $c.foundAt = 5 } }
    ) {
        $payload = New-Conflict $Edit
        Get-Fault $payload | Should -Not -BeNullOrEmpty
        { Protect-Item $payload -Revision 0 } | Should -Throw -ErrorId 'StrongboxNoForm'
        Assert-Fails { Unprotect-Item (Protect-Raw (ConvertTo-Json $payload -Depth 9 -Compress) -Kind conflict -Revision 0) -Kind conflict }
    }

    It 'takes a conflict with <Case>' -ForEach @(
        @{ Case = 'two choices'; Edit = {} }
        @{ Case = '100 choices'; Edit = { $c.choices = @($c.choices[0]) + @($c.choices[1]) * 99 } }
        @{ Case = 'a removal without recordId as the first choice'; Edit = { $c.choices[0].payload = New-Removal { $p.recordId = $null } } }
        @{ Case = 'only the first choice'; Edit = { $c.choices = @($c.choices[0]) } }
        @{ Case = 'a later choice from the server'; Edit = { $c.choices[1].origin = 'server' } }
    ) {
        $payload = New-Conflict $Edit
        Get-Fault $payload | Should -BeNullOrEmpty
        (Unprotect-Item (Protect-Item $payload -Revision 0) -Kind conflict).Payload.choices.Count | Should -Be $payload.choices.Count
    }

    It 'repeats no value, name or note in its reason' {
        $secret = 'psht:Made-Up-Secret'
        foreach ($edit in @(
                { $p.name = $secret }, { $p.project = "a::$secret" }, { $p.value = "$secret$([char]0xD83D)" }, { $p.notes.rotationDays = $secret }
                { $p.changedBy = $secret }, { $p.settles = @($secret) }, { $p.lastRotated = $secret * 9 }, { $p.kind = $secret }, { $p.format = $secret }
                { $p.value = $secret * 9000 }, { $p.notes.owner = "/Date($secret" }, { $p.deleted = $secret }, { $p.itemId = $secret })) {
            $payload = New-Payload $edit
            $fault = Get-Fault $payload
            $fault | Should -Not -BeNullOrEmpty
            $fault | Should -Not -Match 'Made-Up-Secret'
            $Error.Clear()
            try { Protect-Item $payload } catch { "$_" | Should -Not -Match 'Made-Up-Secret' }
            "$Error" | Should -Not -Match 'Made-Up-Secret'
        }
    }
}

Describe 'The size of a content' {
    BeforeAll {
        # The lines 'name:1:n' and 'value:<5 digits>:<text>' with their line feeds, and 80 for the times.
        function New-Sized { param([string] $Value, [scriptblock] $Then = {}) New-Payload { $p.name = 'n'; $p.project = $null; $p.notes = @{}; $p.value = $Value; . $Then } }
        function Get-Size { param($Payload) Invoke-Private Get-StrongboxContentSize @{ Payload = $Payload } }
    }

    It 'is 64,000 at most' {
        Get-Size (New-Sized ('x' * 63898)) | Should -Be 64000
        Get-Fault (New-Sized ('x' * 63898)) | Should -BeNullOrEmpty
        Get-Fault (New-Sized ('x' * 63899)) | Should -Not -BeNullOrEmpty
    }

    It 'counts <Case>' -ForEach @(
        @{ Case = 'a quote as 2'; Text = '"'; Size = 2 }
        @{ Case = 'a backslash as 2'; Text = '\'; Size = 2 }
        @{ Case = 'a line feed as 6'; Text = "`n"; Size = 6 }
        @{ Case = 'U+0000 as 6'; Text = "`0"; Size = 6 }
        @{ Case = 'U+001F as 6'; Text = "$([char]0x1F)"; Size = 6 }
        @{ Case = 'U+007F as 1'; Text = "$([char]0x7F)"; Size = 1 }
        @{ Case = 'an accented letter as 2'; Text = "$([char]0xE9)"; Size = 2 }
        @{ Case = 'a character of two units as 4'; Text = [char]::ConvertFromUtf32(0x1F600); Size = 4 }
    ) {
        (Get-Size (New-Sized ("xxxxx$Text"))) - (Get-Size (New-Sized 'xxxxx')) | Should -Be $Size
    }

    It 'counts the two times as 80 whatever they hold, and the name as spelled' {
        $size = Get-Size (New-Sized 'x')
        Get-Size (New-Sized 'x' { $p.lastRotated = $null; $p.changedAt = '"' * 40 }) | Should -Be $size
        # U+212A has three bytes and its lower case is k, with one.
        (Get-Size (New-Sized 'x' { $p.name = "$([char]0x212A)" })) - $size | Should -Be 2
    }

    It 'keeps the largest content with 101 entries in settles within 72,000 bytes' {
        $worst = @{ lastRotated = "$([char]1)" * 40; changedAt = "$([char]1)" * 40; settles = @('ab' * 32) * 101 }
        foreach ($value in ('x' * 63898), ("`n" * 10649), ('"' * 31949)) {
            $payload = New-Sized $value { foreach ($name in $worst.Keys) { $p[$name] = $worst[$name] } }
            Get-Fault $payload | Should -BeNullOrEmpty
            $payload.itemId = Get-Id 'n'
            $envelope = Protect-Item $payload
            [Convert]::FromBase64String($envelope.ciphertext).Length | Should -BeLessOrEqual 72000
            (Unprotect-Item $envelope).Payload.value | Should -BeExactly $value
        }
    }

    It 'makes no envelope that the server refuses as too large' {
        { Protect-Item (New-Sized ('x' * 63898) { $p.settles = @('ab' * 32) * 200 }) } | Should -Throw -ErrorId 'StrongboxTooLarge'
        $large = New-Conflict { $c.choices[1].payload.value = 'x' * 60000; $c.choices = @($c.choices[0]) + @($c.choices[1]) * 13 }
        { Protect-Item $large -Revision 0 } | Should -Throw -ErrorId 'StrongboxTooLarge'
        $fits = New-Conflict { $c.choices[1].payload.value = 'x' * 60000; $c.choices = @($c.choices[0]) + @($c.choices[1]) * 12 }
        (Unprotect-Item (Protect-Item $fits -Revision 0) -Kind conflict).Payload.choices.Count | Should -Be 13
    }
}

Describe 'An envelope' {
    BeforeAll { $envelope = Protect-Item }

    It 'has every field a client sends and deviceId, and no updatedAt' {
        $envelope.PSObject.Properties.Name -join ' ' | Should -BeExactly 'itemId revision keyEpoch keyHash nonce tag ciphertext signature deviceId'
        [Convert]::FromBase64String($envelope.nonce).Length | Should -Be 12
        [Convert]::FromBase64String($envelope.tag).Length | Should -Be 16
    }

    It 'opens as what it was made for' {
        $opened = Unprotect-Item $envelope
        $opened.Kind | Should -BeExactly 'item'
        $opened.EnvelopeHash | Should -BeExactly (Get-Hash $envelope)
        Invoke-Private ConvertTo-StrongboxPayloadText @{ Payload = $opened.Payload } | Should -BeExactly $docPayloadText
    }

    It 'opens after it went through JSON' {
        $text = ConvertTo-Json $envelope
        (Unprotect-Item (Invoke-Private ConvertFrom-StrongboxJson @{ Text = $text })).Payload.value | Should -BeExactly 'made-up-01'
    }

    It 'does not open in another vault' {
        $other = 'b0' * 16
        Assert-Fails { Unprotect-Item $envelope -Vault $other } -ErrorId 'StrongboxUnknownKey'
        # Neither when hash and signature are made for that vault.
        $changed = Copy-Envelope $envelope @{ keyHash = Invoke-Private Get-StrongboxKeyHash @{ Key = $keyOne; VaultId = $other; KeyEpoch = 1 } }
        Set-Signature $changed -Vault $other
        Assert-Fails { Unprotect-Item $changed -Vault $other }
    }

    It 'does not open with another <Field>' -ForEach @(
        @{ Field = 'revision'; Edit = { 2L } }
        @{ Field = 'keyEpoch'; Edit = { 2L }; ErrorId = 'StrongboxUnknownKey' }
        @{ Field = 'keyHash'; Edit = { 'ab' * 32 }; ErrorId = 'StrongboxUnknownKey' }
        @{ Field = 'nonce'; Edit = { Edit-Bytes $envelope.nonce } }
        @{ Field = 'tag'; Edit = { Edit-Bytes $envelope.tag } }
        @{ Field = 'ciphertext'; Edit = { Edit-Bytes $envelope.ciphertext 50 } }
        @{ Field = 'signature'; Edit = { Edit-Bytes $envelope.signature 50 } }
        @{ Field = 'deviceId'; Edit = { 'd2' * 16 } }
        @{ Field = 'deviceId, one that nobody has'; Name = 'deviceId'; Edit = { 'd9' * 16 }; ErrorId = 'StrongboxUnknownDevice' }
    ) {
        $changed = Copy-Envelope $envelope @{ ($Name ? $Name : $Field) = & $Edit }
        Assert-Fails { Unprotect-Item $changed } -ErrorId ($ErrorId ? $ErrorId : 'StrongboxDoesNotOpen')
    }

    It 'does not open as another item' {
        $changed = Copy-Envelope $envelope @{ itemId = 'ab' * 32 }
        Assert-Fails { Unprotect-Item $changed } -Id ('ab' * 32)
    }

    It 'does not open as another <Field> either when it is signed again' -ForEach @(
        @{ Field = 'revision'; Value = 2L }, @{ Field = 'itemId'; Value = 'ab' * 32 }
    ) {
        $changed = Copy-Envelope $envelope @{ $Field = $Value }
        Set-Signature $changed
        Assert-Fails { Unprotect-Item $changed } -Id $changed.itemId
    }

    It 'does not open under another epoch either when key, hash and signature fit' {
        $changed = Copy-Envelope $envelope @{ keyEpoch = 3L; keyHash = Invoke-Private Get-StrongboxKeyHash @{ Key = $keyOne; VaultId = $vaultId; KeyEpoch = 3 } }
        Set-Signature $changed
        Assert-Fails { Unprotect-Item $changed -Keys @{ epoch = 3; key = $keyList[0].key } }
    }

    It 'is refused with a <Field> of another length, also when signed so' -ForEach @(
        @{ Field = 'nonce'; Length = 13 }, @{ Field = 'nonce'; Length = 11 }, @{ Field = 'tag'; Length = 12 }, @{ Field = 'signature'; Length = 63 }
    ) {
        $bytes = [Convert]::FromBase64String($envelope.$Field)
        [Array]::Resize([ref]$bytes, $Length)
        $changed = Copy-Envelope $envelope @{ $Field = [Convert]::ToBase64String($bytes) }
        if ($Field -cne 'signature') { Set-Signature $changed }
        Assert-Fails { Unprotect-Item $changed }
    }

    It 'is refused when <Case>' -ForEach @(
        @{ Case = 'the revision is text'; With = @{ revision = '1' } }
        @{ Case = 'the revision is rounded'; With = @{ revision = 1.0 } }
        @{ Case = 'the revision is below 0'; With = @{ revision = -1L } }
        @{ Case = 'the epoch is 0'; With = @{ keyEpoch = 0L } }
        @{ Case = 'the nonce is missing'; With = @{ nonce = $null } }
        @{ Case = 'the ciphertext is no base64'; With = @{ ciphertext = '?' } }
    ) {
        Assert-Fails { Unprotect-Item (Copy-Envelope $envelope $With) }
    }

    It 'gives no other error for a <Field> of any other type' -ForEach @(
        'itemId', 'revision', 'keyEpoch', 'keyHash', 'nonce', 'tag', 'ciphertext', 'signature', 'deviceId' | ForEach-Object { @{ Field = $_ } }
    ) {
        $plain = 'this item was changed or does not belong here'
        foreach ($json in 'null', 'true', '1.5', '99999999999999999999', '""', '"x"', '[]', '[null]', '[[]]', '["x"]', '["x","y"]', '{}', '{"a":1}', 'itself') {
            $value = $json -ceq 'itself' ? @(, $envelope.$Field) : (Invoke-Private ConvertFrom-StrongboxJson @{ Text = "{`"it`":$json}" }).it
            $changed = Copy-Envelope $envelope @{ $Field = $value }
            $calls = @({ Unprotect-Item $changed })
            # The hash does not cover the signature, and there is one for a ciphertext without a byte.
            if ($Field -cne 'signature' -and "$Field$json" -cne 'ciphertext""') { $calls += { Get-Hash $changed } }
            foreach ($call in $calls) {
                $failure = $null
                try { & $call | Out-Null } catch { $failure = $_ }
                "$json $($failure.FullyQualifiedErrorId)" | Should -BeExactly "$json StrongboxDoesNotOpen"
                $failure.Exception.Message | Should -BeExactly ($Field -ceq 'itemId' ? $plain : "${plain}: $itemId")
            }
        }
    }

    It 'gives no other error for <Case> in place of an envelope' -ForEach @(
        @{ Case = 'null'; Thing = $null }, @{ Case = 'an empty text'; Thing = '' }, @{ Case = 'a text'; Thing = 'x' }, @{ Case = 'a number'; Thing = 5 }
        @{ Case = 'an empty list'; Thing = @() }, @{ Case = 'a list'; Thing = @(1, $null) }, @{ Case = 'an empty object'; Thing = [pscustomobject]@{} }
    ) {
        foreach ($call in { Unprotect-Item $Thing }, { Get-Hash $Thing }) {
            $failure = $null
            try { & $call | Out-Null } catch { $failure = $_ }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'StrongboxDoesNotOpen'
            $failure.Exception.Message | Should -BeExactly 'this item was changed or does not belong here'
        }
    }

    It 'is not sealed with <Case>' -ForEach @(
        @{ Case = 'a key of 16 bytes'; With = @{ Key = [byte[]](1..16) }; Message = 'A vault key has 32 bytes.' }
        @{ Case = 'a vault ID that is none'; With = @{ VaultId = 'vault' }; Message = 'The vault ID has not the form of one.' }
        @{ Case = 'a device ID that is none'; With = @{ DeviceId = 'device-one' }; Message = 'The device ID has not the form of one.' }
        @{ Case = 'the epoch 0'; With = @{ KeyEpoch = 0L }; Message = 'A key epoch is a number from 1 up.' }
    ) {
        { Protect-Item -With $With } | Should -Throw $Message
    }

    It 'repeats no item ID that has not the form of one' {
        $failure = $null
        try { Unprotect-Item (Copy-Envelope $envelope @{ itemId = 'made-up-name' }) } catch { $failure = $_ }
        $failure.Exception.Message | Should -BeExactly 'this item was changed or does not belong here'
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StrongboxDoesNotOpen'
    }

    It 'opens with the highest numbers there are, unrounded' {
        $highest = [long]::MaxValue
        $one = Protect-Item -Revision $highest -Epoch $highest
        $one.revision | Should -Be $highest
        $read = Invoke-Private ConvertFrom-StrongboxJson @{ Text = ConvertTo-Json $one }
        (Unprotect-Item $read -Keys @{ epoch = $highest; key = $keyList[0].key }).Kind | Should -BeExactly 'item'
        Assert-Fails { Unprotect-Item (Copy-Envelope $one @{ revision = $highest - 1 }) -Keys @{ epoch = $highest; key = $keyList[0].key } }
    }

    It 'shows neither name, project nor value, and is another one each time' {
        $text = ConvertTo-Json $envelope
        $bytes = [System.Text.Encoding]::Latin1.GetString([Convert]::FromBase64String($envelope.ciphertext))
        foreach ($word in 'demo', 'Api_Key', 'shop', 'made-up') {
            $text | Should -Not -Match $word
            $bytes | Should -Not -Match $word
        }
        $other = Protect-Item
        $other.nonce | Should -Not -BeExactly $envelope.nonce
        $other.ciphertext | Should -Not -BeExactly $envelope.ciphertext
        Get-Hash $other | Should -Not -BeExactly (Get-Hash $envelope)
    }

    It 'opens only with the key that its keyHash names, of two with one epoch' {
        $both = @(
            @{ epoch = 2; key = [Convert]::ToBase64String($keyOne) }
            @{ epoch = 2; key = [Convert]::ToBase64String($keyTwo) }
        )
        $a = Protect-Item -Epoch 2 -Key $keyOne
        $b = Protect-Item -Epoch 2 -Key $keyTwo
        foreach ($one in $a, $b) {
            (Unprotect-Item $one -Keys $both).Payload.value | Should -BeExactly 'made-up-01'
            (Unprotect-Item $one -Keys $both[1], $both[0]).Payload.value | Should -BeExactly 'made-up-01'
        }
        Assert-Fails { Unprotect-Item $a -Keys $both[1] } -ErrorId 'StrongboxUnknownKey'
        Assert-Fails { Unprotect-Item $b -Keys $both[0] } -ErrorId 'StrongboxUnknownKey'
        $relabelled = Copy-Envelope $a @{ keyHash = $b.keyHash }
        Set-Signature $relabelled
        Assert-Fails { Unprotect-Item $relabelled -Keys $both }
    }

    It 'gives an error ID of its own without any key or any maker' {
        Assert-Fails { Unprotect-Item $envelope -Keys @() } -ErrorId 'StrongboxUnknownKey'
        Assert-Fails { Unprotect-Item $envelope -Signer @() } -ErrorId 'StrongboxUnknownDevice'
    }
}

Describe 'What stands inside an envelope' {
    It 'must name the item it is for' {
        $json = $docPayloadText.Replace($itemId, 'ab' * 32)
        Assert-Fails { Unprotect-Item (Protect-Raw $json) }
        (Unprotect-Item (Protect-Raw $docPayloadText)).Payload.value | Should -BeExactly 'made-up-01'
    }

    It 'must have the name that gives the item ID' {
        Assert-Fails { Unprotect-Item (Protect-Raw $docPayloadText.Replace('demo.Api_Key', 'demo.Other')) }
        (Unprotect-Item (Protect-Raw $docPayloadText.Replace('demo.Api_Key', 'DEMO.Api_Key'))).Payload.name | Should -BeExactly 'DEMO.Api_Key'
    }

    It 'must have the name and the ID in each choice of a conflict' {
        $good = ConvertTo-Json (New-Conflict) -Depth 9 -Compress
        (Unprotect-Item (Protect-Raw $good -Kind conflict -Revision 0) -Kind conflict).Kind | Should -BeExactly 'conflict'
        foreach ($edit in @(
                { $c.name = 'demo.Other' }, { $c.itemId = 'ab' * 32 }
                { $c.choices[0].payload.name = 'demo.Other' }, { $c.choices[0].payload.itemId = 'ab' * 32 }
                { $c.choices[1].payload.name = 'demo.Other' }, { $c.choices[1].payload.itemId = 'ab' * 32 })) {
            $json = ConvertTo-Json (New-Conflict $edit) -Depth 9 -Compress
            Assert-Fails { Unprotect-Item (Protect-Raw $json -Kind conflict -Revision 0) -Kind conflict }
        }
    }

    It 'must be of the kind that was asked for' {
        $kept = Protect-Item (New-Payload -Kind kept) -Revision 0
        $conflict = Protect-Item (New-Conflict) -Revision 0
        (Unprotect-Item $kept -Kind kept).Kind | Should -BeExactly 'kept'
        (Unprotect-Item $conflict -Kind conflict).Kind | Should -BeExactly 'conflict'
        (Unprotect-Item $kept -Kind kept, conflict).Kind | Should -BeExactly 'kept'
        (Unprotect-Item $conflict -Kind kept, conflict).Kind | Should -BeExactly 'conflict'
        Assert-Fails { Unprotect-Item $kept -Kind conflict }
        Assert-Fails { Unprotect-Item $conflict -Kind kept }
        Assert-Fails { Unprotect-Item $kept }
        Assert-Fails { Unprotect-Item $conflict }
        Assert-Fails { Unprotect-Item (Protect-Item) -Kind kept, conflict }
    }

    It 'must be of the kind that was signed' {
        Assert-Fails { Unprotect-Item (Protect-Raw $docPayloadText -Kind kept) -Kind item, kept }
    }

    It 'has a revision from 1 up as an item and 0 as anything else' {
        { Protect-Item -Revision 0 } | Should -Throw 'An envelope of kind item has a revision from 1 up, and any other has 0.'
        { Protect-Item (New-Payload -Kind kept) -Revision 1 } | Should -Throw 'An envelope of kind item has a revision from 1 up, and any other has 0.'
        Assert-Fails { Unprotect-Item (Protect-Raw $docPayloadText -Revision 0) }
        $kept = ConvertTo-Json (New-Payload -Kind kept) -Depth 5 -Compress
        Assert-Fails { Unprotect-Item (Protect-Raw $kept -Kind kept -Revision 1) -Kind kept }
    }

    It 'may have fields that a reader does not know, which change nothing' {
        $json = $docPayloadText.Replace('"deleted":false', '"deleted":false,"Value":"other","new":{"a":[1,"\ud800"]},"":1')
        $opened = Unprotect-Item (Protect-Raw $json)
        $opened.Payload.value | Should -BeExactly 'made-up-01'
        $opened.Payload.PSObject.Properties.Name | Should -Not -Contain 'new'
    }

    It 'does not open when it is no JSON object' {
        foreach ($json in 'made-up-01', '[]', '"text"', 'null', '', '{}', "$([char]0xFEFF)$docPayloadText") { Assert-Fails { Unprotect-Item (Protect-Raw $json) } }
    }

    It 'does not open with a list or an object where <Field> has none' -ForEach @(
        'format', 'kind', 'itemId', 'recordId', 'name', 'project', 'value', 'deleted', 'notes', 'lastRotated', 'changedAt', 'changedBy', 'settles',
        'purpose', 'usedBy', 'owner', 'rotationDays', 'status', 'oldName' | ForEach-Object { @{ Field = $_ } }
    ) {
        foreach ($thing in @(5), @(, @()), @(@{}), @($null), @{ a = 1 }, @()) {
            # These two may be such a thing.
            if (($Field -ceq 'notes' -and $thing -is [hashtable]) -or ($Field -in 'usedBy', 'settles' -and $thing -is [array] -and -not $thing.Count)) { continue }
            $payload = New-Payload { if ($p.Contains($Field)) { $p[$Field] = $thing } else { $p.notes[$Field] = $thing } }
            Assert-Fails { Unprotect-Item (Protect-Raw (ConvertTo-Json $payload -Depth 5 -Compress)) -Kind item, kept }
        }
    }

    It 'comes back unchanged with lists of quotes, line ends and other scripts' {
        $user = '"', '\', "`n", "a`r`n", "$([char]0xE9)", [char]::ConvertFromUtf32(0x10000), "$([char]0xFFFF)", '","'
        $opened = Unprotect-Item (Protect-Item (New-Payload { $p.notes.usedBy = $user; $p.settles = @(('ab' * 32), ('cd' * 32)) }))
        [string]::Join('|', $opened.Payload.notes.usedBy) | Should -BeExactly ([string]::Join('|', $user))
        $opened.Payload.notes.usedBy.Count | Should -Be $user.Count
        $opened.Payload.settles -join ' ' | Should -BeExactly "$('ab' * 32) $('cd' * 32)"
    }

    It 'comes back unchanged with every control character, quotes and other scripts' {
        $value = -join (0..0x7F | ForEach-Object { [char]$_ }) + "$([char]0x2028)$([char]0xE9)$([char]0x200D)$([char]0xFEFF)" + [char]::ConvertFromUtf32(0x1F600)
        $payload = New-Payload { $p.value = $value }
        $text = Invoke-Private ConvertTo-StrongboxPayloadText @{ Payload = $payload }
        # Only the quote, the backslash and U+0000 to U+001F are escaped.
        $text.Contains([string][char]0x2028, 'Ordinal') | Should -BeTrue
        $text.Contains([string][char]0x7F, 'Ordinal') | Should -BeTrue
        [regex]::Matches($text, '\\u').Count | Should -Be 32
        [string]::Equals((Unprotect-Item (Protect-Item $payload)).Payload.value, $value, 'Ordinal') | Should -BeTrue
    }
}

Describe 'The size of an envelope' {
    BeforeAll {
        $keptText = ConvertTo-Json (New-Payload -Kind kept) -Depth 5 -Compress
        $conflictText = ConvertTo-Json (New-Conflict) -Depth 9 -Compress
        $head = $conflictText.Substring(0, $conflictText.IndexOf('"choices":')) + '"choices":'
        # A call of PowerShell for each entry shows in the memory it takes, which is the same on a slow or a
        # busy machine. The seconds are for the slowest machine, and for slow code that takes no memory.
        function Assert-Quick {
            param([scriptblock] $Do, [int] $Megabytes)
            $before = [GC]::GetAllocatedBytesForCurrentThread()
            $seconds = (Measure-Command $Do).TotalSeconds
            $taken = ([GC]::GetAllocatedBytesForCurrentThread() - $before) / 1MB
            $taken | Should -BeLessThan $Megabytes -Because 'nothing may make a call for each entry'
            $seconds | Should -BeLessThan 30
        }
    }

    It 'is <Limit> bytes of ciphertext at most for <Kind>' -ForEach @(
        @{ Kind = 'item'; Limit = 72000; Revision = 1 }, @{ Kind = 'kept'; Limit = 72000; Revision = 0 }, @{ Kind = 'conflict'; Limit = 750000; Revision = 0 }
    ) {
        $text = @{ item = $docPayloadText; kept = $keptText; conflict = $conflictText }[$Kind]
        $fits = Protect-Raw (Add-Padding $text $Limit) -Kind $Kind -Revision $Revision
        [Convert]::FromBase64String($fits.ciphertext).Length | Should -Be $Limit
        $asked = $Revision ? 'item' : ('kept', 'conflict')
        (Unprotect-Item $fits -Kind $asked).Kind | Should -BeExactly $Kind
        $above = Protect-Raw (Add-Padding $text ($Limit + 1)) -Kind $Kind -Revision $Revision
        Assert-Fails { Unprotect-Item $above -Kind $asked }
        Assert-Fails { Unprotect-Item $above -Kind $Kind }
    }

    It 'is looked at before the key' {
        $above = Protect-Raw (Add-Padding $docPayloadText 72001)
        Assert-Fails { Unprotect-Item $above -Keys @() }
        Assert-Fails { Get-Hash $above }
    }

    It 'gives a hash for any size that a conflict can have, whatever kind is asked for' {
        $large = Protect-Raw (Add-Padding $conflictText 72001) -Kind conflict -Revision 0
        Get-Hash $large kept | Should -Match '\A[0-9a-f]{64}\z'
    }

    It 'holds nobody up with <Case>' -ForEach @(
        @{ Case = 'choices of 370,000 zeros'; Tail = { '[' + '0,' * 369999 + '0]}' } }
        @{ Case = 'a name of 370,000 zeros'; Tail = { '[],"name":[' + '0,' * 369999 + '0]}' } }
        @{ Case = 'choices of 37,000 empty objects'; Tail = { '[' + '{"payload":{}},' * 36999 + '{"payload":{}}]}' } }
        @{ Case = 'a usedBy of 180,000 empty texts'; Tail = { '[{"origin":"server","payload":' + $docPayloadText.Replace('["web","worker"]', '[' + '"",' * 179999 + '""]') + '}]}' } }
        @{ Case = '100 conflicts of 100 choices'; Tail = {
                $inner = '[' + (, '{"payload":{"kind":"conflict"}}' * 100 -join ',') + ']'
                '[' + (, ('{"payload":{"kind":"conflict","choices":' + $inner + '}}') * 100 -join ',') + ']}'
            }
        }
    ) {
        $envelope = Protect-Raw ($head + (& $Tail)) -Kind conflict -Revision 0
        Assert-Quick { Assert-Fails { Unprotect-Item $envelope -Kind conflict } } -Megabytes 100
    }

    It 'holds nobody up with the most entries that open, <Case>' -ForEach @(
        @{ Case = 'a letter each'; User = 'a' }, @{ Case = 'an accented letter each'; User = "$([char]0xE9)" }, @{ Case = 'a quote each'; User = '"' }
    ) {
        $payload = New-Conflict {
            $c.choices[1].payload.notes.usedBy = @($User) * 4900
            $c.choices = @($c.choices[0]) + @($c.choices[1]) * 24
        }
        $script:sealed = $null
        $script:opened = $null
        Assert-Quick { $script:sealed = Protect-Item $payload -Revision 0 } -Megabytes 500
        Assert-Quick { $script:opened = Unprotect-Item $sealed -Kind conflict } -Megabytes 500
        $opened.Payload.choices[24].payload.notes.usedBy.Count | Should -Be 4900
        Assert-Quick { foreach ($choice in $opened.Payload.choices) { Get-Base $choice.payload } } -Megabytes 500
    }
}

Describe 'envelopeHash' {
    It 'is the same whether or not the envelope opens here' {
        Assert-Fails { Unprotect-Item $docItem -Keys @() -Signer $docSigners } -ErrorId 'StrongboxUnknownKey'
        Get-Hash $docItem | Should -BeExactly 'c1e31d13be1fe5516925c3957449106e29817b507f9ae3088b6794013eced780'
    }

    It 'changes with the <Field>' -ForEach @(
        @{ Field = 'itemId'; Edit = { 'ab' * 32 } }
        @{ Field = 'revision'; Edit = { 2L } }
        @{ Field = 'keyEpoch'; Edit = { 2L } }
        @{ Field = 'keyHash'; Edit = { 'ab' * 32 } }
        @{ Field = 'deviceId'; Edit = { 'd2' * 16 } }
        @{ Field = 'nonce'; Edit = { Edit-Bytes $docItem.nonce } }
        @{ Field = 'tag'; Edit = { Edit-Bytes $docItem.tag } }
        @{ Field = 'ciphertext'; Edit = { Edit-Bytes $docItem.ciphertext } }
    ) {
        # With another ciphertext this is a copied revision: the same item, revision, epoch and tag.
        Get-Hash (Copy-Envelope $docItem @{ $Field = & $Edit }) | Should -Not -BeExactly (Get-Hash $docItem)
    }

    It 'changes with the kind and the vault, and not with updatedAt' {
        Get-Hash $docItem kept | Should -Not -BeExactly (Get-Hash $docItem)
        Invoke-Private Get-StrongboxEnvelopeHash @{ Envelope = $docItem; Kind = 'item'; VaultId = 'b0' * 16 } | Should -Not -BeExactly (Get-Hash $docItem)
        Get-Hash (Copy-Envelope $docItem @{ updatedAt = '2031-01-01T00:00:00Z' }) | Should -BeExactly (Get-Hash $docItem)
    }

    It 'is not given for bytes that were moved from the tag to the nonce' {
        $nonce = [Convert]::FromBase64String($docItem.nonce)
        $tag = [Convert]::FromBase64String($docItem.tag)
        $moved = Copy-Envelope $docItem @{ nonce = [Convert]::ToBase64String([byte[]]($nonce + $tag[0])); tag = [Convert]::ToBase64String([byte[]]$tag[1..15]) }
        Assert-Fails { Get-Hash $moved }
    }
}
