#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    # Loaded alone and not as part of the module, as the server does it.
    . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'SyncTrust.ps1')

    # The made-up owner key, the ownerKey and the listHash of docs/SYNC-API.md.
    $paperKey = 'AEBA GBAF AYDQ QCIK BMGA 2DQP CAIR EEYU CULB OGAZ DINR YHI6 D4QA'
    $ownerPublic = 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEUVw9brnjlrkE0/7Kf1T9zQzB6Ze/N13KUVrQpsO0A19FNr46UPMY+/mlR1kCoiFQK+8NV+CMU7LMClbxfZ+TVA=='
    $listHash = '16aa1bde48bce8e97284effdef6c94dc04fbae8a5e2be0672e1673bdecce5c07'

    function ConvertTo-Secure { param([string] $Text) [System.Net.NetworkCredential]::new('', $Text).SecurePassword }
    function ConvertFrom-Secure { param([securestring] $Text) [System.Net.NetworkCredential]::new('', $Text).Password }
    function Read-Key { param([string] $Text) ConvertFrom-StrongboxOwnerKey -Key (ConvertTo-Secure $Text) }
    function Test-List {
        param([string] $PublicKey = $ownerPublic, [string] $Signature, [string[]] $Field = $listHash)
        Test-StrongboxSignature -Kind list -Field $Field -PublicKey $PublicKey -Signature $Signature
    }
    function Edit-Bytes {
        # Returns the base64 text with one byte changed.
        param([string] $Text, [int] $At)
        $bytes = [Convert]::FromBase64String($Text)
        $bytes[$At] = $bytes[$At] -bxor 1
        [Convert]::ToBase64String($bytes)
    }
}

Describe 'The file' {
    It 'works in a session that has nothing else of the module' {
        $session = [powershell]::Create([System.Management.Automation.RunspaceMode]::NewRunspace)
        try {
            $result = $session.AddScript({
                    param($File)
                    $ErrorActionPreference = 'Stop'
                    . $File
                    $pair = New-StrongboxSigningKey
                    $signature = New-StrongboxSignature -Kind list -Field 'aa' -PrivateKey $pair.PrivateKey
                    Test-StrongboxSignature -Kind list -Field 'aa' -PublicKey $pair.PublicKey -Signature $signature
                    $owner = New-StrongboxOwnerKey
                    (ConvertFrom-StrongboxOwnerKey -Key $owner.Key).PublicKey -ceq $owner.PublicKey
                }).AddArgument((Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'SyncTrust.ps1')).Invoke()
            $result | Should -Be @($true, $true)
        } finally {
            $session.Dispose()
        }
    }
}

Describe 'The owner key' {
    It 'gives the public half of the document when typed <Case>' -ForEach @(
        @{ Case = 'with blanks'; Edit = { $args[0] } }
        @{ Case = 'without blanks'; Edit = { $args[0].Replace(' ', '') } }
        @{ Case = 'with hyphens'; Edit = { $args[0].Replace(' ', '-') } }
        @{ Case = 'in lower case, with blanks around it'; Edit = { "`t $($args[0].ToLowerInvariant()) " } }
    ) {
        (Read-Key (& $Edit $paperKey)).PublicKey | Should -BeExactly $ownerPublic
    }

    It 'gives a private half that signs for the public half' {
        $signature = New-StrongboxSignature -Kind list -Field $listHash -PrivateKey (Read-Key $paperKey).PrivateKey
        Test-List -Signature $signature | Should -BeTrue
    }

    It 'passes a signature made with it <Where>' -ForEach @(
        @{ Where = 'in the document'; Signature = 'JDgjpSSJo1QWQCf7awsu/R3Uq/iaKpJrl4FJAg3G0RthNQQSfpJj1Rzp8jjR0mCIPALrNKWuO/UqtnmRPnAHvA==' }
        @{ Where = 'on Windows'; Signature = 'hwmvHqp7zPHAPD5nMtaZiDKS8lS5RHxn/hvEQoEAo7r6LAuiZb0jluo2EIJnx7QNQFH1Kl3n9UQ6+zrooqTeTA==' }
        @{ Where = 'on Linux'; Signature = 'RALrMBVve5XqvY+zwCYnlwZcn8/7qs3dIscri5XandJdwzcNzuC+EIh3xsLn6q2vjIhZ8YSFUOakDXT0Dh+QdA==' }
    ) {
        Test-List -Signature $Signature | Should -BeTrue
    }

    It 'gives another public half with one character changed' {
        $other = Read-Key $paperKey.Replace('BMGA', 'BMGB')
        $other.PublicKey | Should -Not -BeNullOrEmpty
        $other.PublicKey | Should -Not -BeExactly $ownerPublic
    }

    It 'gives null for <Case>' -ForEach @(
        @{ Case = '51 characters'; Text = 'AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYUCULBOGAZDINRYHI6D4Q' }
        @{ Case = '53 characters'; Text = 'AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYUCULBOGAZDINRYHI6D4QAA' }
        @{ Case = 'nothing'; Text = '' }
        @{ Case = 'a digit outside base32'; Text = 'AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYUCULBOGAZDINRYHI6D4Q1' }
        @{ Case = 'a letter that only becomes one of base32 in upper case'; Text = "AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYUCULBOGAZDINRYHI6D4Q$([char]0x17F)" }
        @{ Case = 'an invisible character'; Text = "AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYUCULBOGAZDINRYHI6D4QA$([char]0x200D)" }
        @{ Case = 'a last character with bits that no key has'; Text = 'AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYUCULBOGAZDINRYHI6D4QB' }
    ) {
        Read-Key $Text | Should -BeNullOrEmpty
    }

    It 'takes the number <Hex> : <Taken>' -ForEach @(
        @{ Hex = '00' * 32; Taken = $false }
        @{ Hex = '00' * 31 + '01'; Taken = $true }
        @{ Hex = 'FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632550'; Taken = $true }
        @{ Hex = 'FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551'; Taken = $false }
        @{ Hex = 'FF' * 32; Taken = $false }
    ) {
        $key = ConvertTo-StrongboxOwnerKeyText -Number ([Convert]::FromHexString($Hex))
        $null -ne (ConvertFrom-StrongboxOwnerKey -Key $key) | Should -Be $Taken
    }

    It 'has 52 characters and goes through text and back, 200 times' {
        foreach ($try in 1..100) {
            $owner = New-StrongboxOwnerKey
            $owner.Key.Length | Should -Be 52
            (ConvertFrom-StrongboxOwnerKey -Key $owner.Key).PublicKey | Should -BeExactly $owner.PublicKey
        }
        foreach ($try in 1..100) {
            $number = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
            $number[0] = 0
            $key = Read-Key (ConvertFrom-Secure (ConvertTo-StrongboxOwnerKeyText -Number $number))
            $pair = [System.Security.Cryptography.ECDsa]::Create()
            try {
                $pair.ImportPkcs8PrivateKey($key.PrivateKey, [ref]0)
                [Convert]::ToHexString($pair.ExportParameters($true).D) | Should -BeExactly ([Convert]::ToHexString($number))
            } finally {
                $pair.Dispose()
            }
        }
    }
}

Describe 'Bytes in base64' {
    It 'are read up to MaxLength and with exactly Length: <Bytes> bytes' -ForEach @(@{ Bytes = 3 }, @{ Bytes = 4 }, @{ Bytes = 5 }, @{ Bytes = 6 }, @{ Bytes = 7 }) {
        $text = [Convert]::ToBase64String([byte[]]::new($Bytes))
        $null -ne (ConvertFrom-StrongboxBase64 -Text $text -MaxLength 5) | Should -Be ($Bytes -le 5)
        $null -ne (ConvertFrom-StrongboxBase64 -Text $text -Length 5) | Should -Be ($Bytes -eq 5)
    }
}

Describe 'A signature' {
    BeforeAll {
        $pair = New-StrongboxSigningKey
        $fields = 'item', 'a0', 'b1', '1', '2', 'c2', 'd3', 'e4'
        $signature = New-StrongboxSignature -Kind envelope -Field $fields -PrivateKey $pair.PrivateKey
        function Test-Envelope {
            param([string[]] $Field = $fields, [string] $PublicKey = $pair.PublicKey)
            Test-StrongboxSignature -Kind envelope -Field $Field -PublicKey $PublicKey -Signature $signature
        }
    }

    It 'has 64 bytes, and its key the 91 bytes of the one form' {
        [Convert]::FromBase64String($signature).Length | Should -Be 64
        [Convert]::FromBase64String($pair.PublicKey).Length | Should -Be 91
        Test-Envelope | Should -BeTrue
    }

    It 'is made over the text of the document' {
        $check = [System.Security.Cryptography.ECDsa]::Create()
        try {
            $check.ImportSubjectPublicKeyInfo([Convert]::FromBase64String($pair.PublicKey), [ref]0)
            $check.VerifyData([System.Text.Encoding]::UTF8.GetBytes('strongbox-sync/2|envelope|item|a0|b1|1|2|c2|d3|e4'),
                [Convert]::FromBase64String($signature), [System.Security.Cryptography.HashAlgorithmName]::SHA256) | Should -BeTrue
        } finally {
            $check.Dispose()
        }
    }

    It 'does not pass with field <At> changed' -ForEach @(0..7 | ForEach-Object { @{ At = $_ } }) {
        $other = @($fields)
        $other[$At] += '0'
        Test-Envelope -Field $other | Should -BeFalse
    }

    It 'does not pass with an invisible character in a field' {
        $other = @($fields)
        $other[1] += [char]0x200D
        Test-Envelope -Field $other | Should -BeFalse
    }

    It 'does not pass for another key' {
        Test-Envelope -PublicKey (New-StrongboxSigningKey).PublicKey | Should -BeFalse
    }

    It 'does not pass from an envelope to a list' {
        $one = New-StrongboxSignature -Kind list -Field 'aa' -PrivateKey $pair.PrivateKey
        Test-StrongboxSignature -Kind list -Field 'aa' -PublicKey $pair.PublicKey -Signature $one | Should -BeTrue
        Test-StrongboxSignature -Kind envelope -Field 'aa' -PublicKey $pair.PublicKey -Signature $one | Should -BeFalse
    }

    It 'is not made over a field with a |, and does not pass over one' {
        $other = @($fields)
        $other[1] = 'a|0'
        { New-StrongboxSignature -Kind envelope -Field $other -PrivateKey $pair.PrivateKey } | Should -Throw 'A field of a signed text holds a |.'
        Test-Envelope -Field $other | Should -BeFalse
        # The same text cut in another way has another number of fields.
        Test-Envelope -Field @('item|a0', 'b1', '1', '2', 'c2', 'd3', 'e4') | Should -BeFalse
    }

    It 'answers false for the signature <Case>' -ForEach @(
        @{ Case = 'null'; Edit = { $null } }
        @{ Case = 'empty'; Edit = { '' } }
        @{ Case = 'no base64'; Edit = { '???' } }
        @{ Case = 'one byte short'; Edit = { [Convert]::ToBase64String([Convert]::FromBase64String($args[0])[0..62]) } }
        @{ Case = 'with a blank in it'; Edit = { $args[0].Insert(8, ' ') } }
        @{ Case = 'without padding'; Edit = { $args[0].TrimEnd('=') } }
        @{ Case = 'with one byte changed'; Edit = { Edit-Bytes $args[0] 40 } }
    ) {
        Test-StrongboxSignature -Kind envelope -Field $fields -PublicKey $pair.PublicKey -Signature (& $Edit $signature) | Should -BeFalse
    }

    It 'answers false for a signature, a key or a field that is <Case>' -ForEach @(
        @{ Case = 'null'; Thing = $null }, @{ Case = 'an empty list'; Thing = @() }, @{ Case = 'a list with null'; Thing = @(, $null) }
        @{ Case = 'a list in a list'; Thing = @(, @()) }, @{ Case = 'a list of texts'; Thing = @('x', 'y') }, @{ Case = 'a number'; Thing = 5 }
        @{ Case = 'false'; Thing = $false }, @{ Case = 'an object'; Thing = [pscustomobject]@{ a = 1 } }
    ) {
        $with = @{ Kind = 'envelope'; Field = $fields; PublicKey = $pair.PublicKey; Signature = $signature }
        foreach ($name in 'Signature', 'PublicKey', 'Field') {
            $other = $with.Clone()
            $other[$name] = $Thing
            Test-StrongboxSignature @other | Should -BeFalse
        }
        $other = $with.Clone()
        $other.Field = $fields[0..6] + , $Thing
        Test-StrongboxSignature @other | Should -BeFalse
        # A list that holds the right text is not that text.
        foreach ($name in 'Signature', 'PublicKey') {
            $other = $with.Clone()
            $other[$name] = @(, $with[$name])
            Test-StrongboxSignature @other | Should -BeFalse
        }
    }

    It 'answers false for the number <Number> in place of its text' -ForEach @(@{ At = 3; Number = 1L }, @{ At = 4; Number = 2L }) {
        $other = @($fields)
        "$Number" | Should -BeExactly $other[$At]
        $other[$At] = $Number
        Test-StrongboxSignature -Kind envelope -Field $other -PublicKey $pair.PublicKey -Signature $signature | Should -BeFalse
    }

    It 'answers false for the key <Case>' -ForEach @(
        @{ Case = 'null'; Edit = { $null } }
        @{ Case = 'that is no base64'; Edit = { 'key' } }
        @{ Case = 'with a byte behind it'; Edit = { [Convert]::ToBase64String([byte[]]([Convert]::FromBase64String($args[0]) + 0)) } }
        @{ Case = 'of another curve'; Edit = { Edit-Bytes $args[0] 22 } }
        @{ Case = 'with a point off the curve'; Edit = { Edit-Bytes $args[0] 90 } }
        @{ Case = 'with a compressed point'; Edit = {
                $bytes = [Convert]::FromBase64String($args[0])
                [Convert]::ToBase64String([byte[]](@(0x30, 0x39) + $bytes[2..23] + @(3, 0x22, 0, (2 + ($bytes[90] -band 1))) + $bytes[27..58]))
            }
        }
    ) {
        Test-StrongboxSignature -Kind envelope -Field $fields -PublicKey (& $Edit $pair.PublicKey) -Signature $signature | Should -BeFalse
    }
}
