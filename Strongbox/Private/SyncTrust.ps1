# Signing keys, signatures and the owner key on paper, by "Conventions" and "Keys" of docs/SYNC-API.md.
# The server loads this file with SyncList.ps1 alone, so nothing here calls another file of the module.

$script:StrongboxBase32 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'
# What stands before the point in the DER form of an uncompressed P-256 key, with the 04 of the point.
$script:StrongboxPublicKeyStart = '3059301306072A8648CE3D020106082A8648CE3D03010703420004'
$script:StrongboxCurveOrder = 'FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551'

function New-StrongboxSigningKey {
    # Returns PrivateKey, the PKCS#8 bytes, and PublicKey, the text that others check with.
    $ErrorActionPreference = 'Stop'
    $pair = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    try { ConvertTo-StrongboxKeyPair -Pair $pair } finally { $pair.Dispose() }
}

function ConvertTo-StrongboxKeyPair {
    param([Parameter(Mandatory)][System.Security.Cryptography.ECDsa] $Pair)
    [pscustomobject]@{
        PrivateKey = $Pair.ExportPkcs8PrivateKey()
        PublicKey  = [Convert]::ToBase64String($Pair.ExportSubjectPublicKeyInfo())
    }
}

function New-StrongboxSignature {
    <#
    .SYNOPSIS
        Signs the fields of an envelope or a list and returns the signature as base64.
    .PARAMETER Field
        The fields after the word 'envelope' or 'list' in the signed text, in the order of docs/SYNC-API.md.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('envelope', 'list', IgnoreCase = $false)][string] $Kind,
        [Parameter(Mandatory)][string[]] $Field,
        [Parameter(Mandatory)][byte[]] $PrivateKey
    )
    $ErrorActionPreference = 'Stop'
    $bytes = [System.Text.UTF8Encoding]::new($false, $true).GetBytes((Get-StrongboxSignedText -Kind $Kind -Field $Field))
    $pair = [System.Security.Cryptography.ECDsa]::Create()
    try {
        $read = 0
        $pair.ImportPkcs8PrivateKey($PrivateKey, [ref]$read)
        [Convert]::ToBase64String($pair.SignData($bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation))
    } finally {
        $pair.Dispose()
    }
}

function Test-StrongboxSignature {
    <#
    .SYNOPSIS
        Returns whether the signature over the fields was made with the private half of the key.
    .DESCRIPTION
        False also for a key, a signature or fields that do not have their one form. The parameters take
        any type, because a field out of an answer can hold anything and a failed binding is another error.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('envelope', 'list', IgnoreCase = $false)][string] $Kind,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][object] $Field,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][object] $PublicKey,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][object] $Signature
    )
    $ErrorActionPreference = 'Stop'
    foreach ($text in $Field) { if ($text -isnot [string]) { return $false } }
    $key = ConvertFrom-StrongboxBase64 -Text $PublicKey -Length 91
    $given = ConvertFrom-StrongboxBase64 -Text $Signature -Length 64
    if ($null -eq $key -or $null -eq $given) { return $false }
    if (-not [Convert]::ToHexString($key).StartsWith($script:StrongboxPublicKeyStart, [System.StringComparison]::Ordinal)) { return $false }
    $pair = [System.Security.Cryptography.ECDsa]::Create()
    try {
        $bytes = [System.Text.UTF8Encoding]::new($false, $true).GetBytes((Get-StrongboxSignedText -Kind $Kind -Field $Field))
        $read = 0
        $pair.ImportSubjectPublicKeyInfo($key, [ref]$read)
        $pair.VerifyData($bytes, $given, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation)
    } catch {
        $false
    } finally {
        $pair.Dispose()
    }
}

function Get-StrongboxSignedText {
    # Throws for a field with a '|', because then two sets of fields could give one text.
    param([Parameter(Mandatory)][string] $Kind, [Parameter(Mandatory)][string[]] $Field)
    $count = @{ envelope = 8; list = 1 }[$Kind]
    if ($Field.Count -ne $count) { throw "The signed text of kind '$Kind' has $count fields." }
    foreach ($text in $Field) {
        if ($text.Contains('|', [System.StringComparison]::Ordinal)) { throw 'A field of a signed text holds a |.' }
    }
    "strongbox-sync/2|$Kind|" + [string]::Join('|', $Field)
}

function ConvertFrom-StrongboxBase64 {
    # Returns the bytes, or null when the text is not standard base64 with padding, has another length or
    # more bytes than MaxLength.
    param([AllowNull()][object] $Text, [int] $Length = -1, [int] $MaxLength = [int]::MaxValue)
    if ($Text -isnot [string]) { return }
    # A text of the wrong size is not decoded.
    if ($Length -ge 0 -and $Text.Length -ne 4 * [Math]::Ceiling($Length / 3)) { return }
    if ($Text.Length -gt 4 * [Math]::Ceiling($MaxLength / 3)) { return }
    try { $bytes = [Convert]::FromBase64String($Text) } catch { return }
    # .NET also reads blanks and unused bits, which would give one content several texts.
    if (-not [string]::Equals([Convert]::ToBase64String($bytes), $Text, [System.StringComparison]::Ordinal)) { return }
    if ($bytes.Length -gt $MaxLength -or ($Length -ge 0 -and $bytes.Length -ne $Length)) { return }
    , $bytes
}

function New-StrongboxOwnerKey {
    # Returns Key, the 52 characters for the sheet, and PublicKey.
    $ErrorActionPreference = 'Stop'
    $pair = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $number = $null
    try {
        $number = $pair.ExportParameters($true).D
        [pscustomobject]@{
            Key       = ConvertTo-StrongboxOwnerKeyText -Number $number
            PublicKey = [Convert]::ToBase64String($pair.ExportSubjectPublicKeyInfo())
        }
    } finally {
        if ($number) { [System.Security.Cryptography.CryptographicOperations]::ZeroMemory($number) }
        $pair.Dispose()
    }
}

function ConvertTo-StrongboxOwnerKeyText {
    # The private number, the highest byte first, in base32 without padding.
    param([Parameter(Mandatory)][byte[]] $Number)
    $text = [securestring]::new()
    $held = 0
    $bits = 0
    foreach ($byte in $Number) {
        $held = (($held -shl 8) -bor $byte) -band 0xFFF
        $bits += 8
        while ($bits -ge 5) {
            $bits -= 5
            $text.AppendChar($script:StrongboxBase32[($held -shr $bits) -band 31])
        }
    }
    if ($bits) { $text.AppendChar($script:StrongboxBase32[($held -shl (5 - $bits)) -band 31]) }
    $text.MakeReadOnly()
    $text
}

function ConvertFrom-StrongboxOwnerKey {
    <#
    .SYNOPSIS
        Returns PrivateKey (PKCS#8) and PublicKey for an owner key as typed, or null for a text that is no whole key.
    .DESCRIPTION
        Blanks, hyphens and lower case do not matter. Whether it is the right key shows only when the
        caller compares PublicKey.
    #>
    param([Parameter(Mandatory)][securestring] $Key)
    $ErrorActionPreference = 'Stop'
    $number = ConvertFrom-StrongboxOwnerKeyText -Key $Key
    if ($null -eq $number) { return }
    $parts = [System.Security.Cryptography.ECParameters]::new()
    $parts.Curve = [System.Security.Cryptography.ECCurve+NamedCurves]::nistP256
    $parts.D = $number
    $pair = [System.Security.Cryptography.ECDsa]::Create()
    try {
        $pair.ImportParameters($parts)
        ConvertTo-StrongboxKeyPair -Pair $pair
    } finally {
        [System.Security.Cryptography.CryptographicOperations]::ZeroMemory($number)
        $pair.Dispose()
    }
}

function ConvertFrom-StrongboxOwnerKeyText {
    # Returns the 32 bytes of the private number, or null.
    param([Parameter(Mandatory)][securestring] $Key)
    $number = [byte[]]::new(32)
    $isWhole = $false
    # Read character by character, because a .NET string of the key could not be cleared.
    $memory = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($Key)
    try {
        $held = 0
        $bits = 0
        $digits = 0
        $at = 0
        for ($i = 0; $i -lt $Key.Length; $i++) {
            $char = [char][uint16]([System.Runtime.InteropServices.Marshal]::ReadInt16($memory, 2 * $i) -band 0xFFFF)
            if ([char]::IsWhiteSpace($char) -or $char -eq [char]'-') { continue }
            $code = [int]$char
            $value = if ($code -ge 65 -and $code -le 90) { $code - 65 }
            elseif ($code -ge 97 -and $code -le 122) { $code - 97 }
            elseif ($code -ge 50 -and $code -le 55) { $code - 24 }
            else { return }
            if (++$digits -gt 52) { return }
            $held = (($held -shl 5) -bor $value) -band 0xFFF
            $bits += 5
            if ($bits -ge 8) {
                $bits -= 8
                $number[$at++] = ($held -shr $bits) -band 0xFF
            }
        }
        # 52 characters hold four bits more than the number. They are zero in every key that was made.
        if ($digits -ne 52 -or ($held -band 0xF)) { return }
        $isWhole = Test-StrongboxPrivateNumber -Number $number
        if ($isWhole) { , $number }
    } finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($memory)
        if (-not $isWhole) { [System.Security.Cryptography.CryptographicOperations]::ZeroMemory($number) }
    }
}

function Test-StrongboxPrivateNumber {
    # A private number of P-256 is at least 1 and below the order of the curve.
    param([Parameter(Mandatory)][byte[]] $Number)
    if (-not ($Number -ne 0)) { return $false }
    $order = [Convert]::FromHexString($script:StrongboxCurveOrder)
    for ($i = 0; $i -lt 32; $i++) {
        if ($Number[$i] -ne $order[$i]) { return $Number[$i] -lt $order[$i] }
    }
    $false
}
