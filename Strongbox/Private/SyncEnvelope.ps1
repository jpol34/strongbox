# "Item ID", "Payloads", "Normal form and `base`" and "Envelope" of docs/SYNC-API.md. Nothing here reads
# or writes a file. Texts are compared by .NET or with a regex, because -ceq overlooks invisible characters.
# Whoever holds a vault key fills an envelope as they like, and one call of a function or method takes
# PowerShell up to 0.1 ms. So nothing here makes a call for each entry of a list that has no small bound.

$script:StrongboxSizeLimit = 64000
$script:StrongboxPayloadFields = @{
    item     = 'format', 'kind', 'itemId', 'recordId', 'name', 'project', 'value', 'deleted', 'notes', 'lastRotated', 'changedAt', 'changedBy', 'settles'
    conflict = 'format', 'kind', 'itemId', 'name', 'project', 'foundAt', 'choices'
    notes    = 'purpose', 'usedBy', 'owner', 'rotationDays', 'status', 'oldName'
    choice   = 'origin', 'payload'
}

function Split-StrongboxInternalName {
    # Returns Name and Project. Project is null where the whole is the name.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $InternalName)
    $at = $InternalName.LastIndexOf('::', [System.StringComparison]::Ordinal)
    if ($at -lt 1 -or $at + 2 -eq $InternalName.Length) {
        return [pscustomobject]@{ Name = $InternalName; Project = $null }
    }
    [pscustomobject]@{ Name = $InternalName.Substring(0, $at); Project = $InternalName.Substring($at + 2) }
}

function Join-StrongboxInternalName($Payload) {
    $null -eq $Payload.project ? $Payload.name : "$($Payload.name)::$($Payload.project)"
}

function Get-StrongboxItemId {
    param([Parameter(Mandatory)][string] $InternalName, [Parameter(Mandatory)][byte[]] $Key)
    $ErrorActionPreference = 'Stop'
    $text = [System.Text.UTF8Encoding]::new($false, $true).GetBytes($InternalName.ToLowerInvariant())
    Get-StrongboxDerivedHmac -Key $Key -Info 'strongbox-sync/2 item-id' -Bytes $text
}

function Get-StrongboxItemBase {
    <#
    .SYNOPSIS
        Returns the base of a content, or with -ValueOnly its valueBase.
    .DESCRIPTION
        The content need not have the form of a payload: a text as rotationDays or usedBy counts too.
        Throws an EncoderFallbackException, which repeats no text, when a text holds half of a surrogate pair.
        The form refuses such a content, so a caller that takes others has to catch it for the one item.
    #>
    param([Parameter(Mandatory)][object] $Payload, [Parameter(Mandatory)][byte[]] $Key, [switch] $ValueOnly)
    $ErrorActionPreference = 'Stop'
    $form = Get-StrongboxNormalForm -Payload $Payload -ValueOnly:$ValueOnly
    try {
        Get-StrongboxDerivedHmac -Key $Key -Info 'strongbox-sync/2 base' -Bytes $form
    } finally {
        [System.Security.Cryptography.CryptographicOperations]::ZeroMemory($form)
    }
}

function Get-StrongboxDerivedHmac {
    param([byte[]] $Key, [string] $Info, [byte[]] $Bytes)
    $ErrorActionPreference = 'Stop'
    if ($Key.Length -ne 32) { throw 'A base key has 32 bytes.' }
    $derived = [System.Security.Cryptography.HKDF]::DeriveKey([System.Security.Cryptography.HashAlgorithmName]::SHA256, $Key, 32,
        [byte[]]::new(0), [System.Text.Encoding]::UTF8.GetBytes($Info))
    try {
        [Convert]::ToHexString([System.Security.Cryptography.HMACSHA256]::HashData($derived, $Bytes)).ToLowerInvariant()
    } finally {
        [System.Security.Cryptography.CryptographicOperations]::ZeroMemory($derived)
    }
}

function Get-StrongboxNormalForm {
    # Returns the bytes of the normal form.
    param([Parameter(Mandatory)][object] $Payload, [switch] $ValueOnly)
    $ErrorActionPreference = 'Stop'
    $lines = Get-StrongboxContentLine -Payload $Payload -ValueOnly:$ValueOnly
    , [System.Text.UTF8Encoding]::new($false, $true).GetBytes([string]::Join('', [string[]]@($lines)))
}

function Get-StrongboxContentLine {
    # Returns the lines of the normal form. AsSpelled leaves the capitals in name and project.
    param([Parameter(Mandatory)][object] $Payload, [switch] $ValueOnly, [switch] $AsSpelled)
    $ErrorActionPreference = 'Stop'
    $utf8 = [System.Text.UTF8Encoding]::new($false, $true)
    $line = { param($Field, $Text) if ("$Text".Length) { "${Field}:$($utf8.GetByteCount("$Text")):$Text`n" } }

    if (-not $ValueOnly) {
        foreach ($field in 'name', 'project') {
            $text = "$($Payload.$field)"
            & $line $field ($AsSpelled ? $text : $text.ToLowerInvariant())
        }
    }
    if ($Payload.deleted -is [bool] -and $Payload.deleted) { return & $line deleted 'true' }
    if ($null -eq $Payload.value) { throw 'This content has neither a value nor a removal.' }
    "value:$($utf8.GetByteCount("$($Payload.value)")):$($Payload.value)`n"
    if ($ValueOnly) { return }

    $notes = $Payload.notes
    & $line purpose $notes.purpose
    $users = [string[]]@(foreach ($user in $notes.usedBy) { if ("$user".Length) { "$user" } })
    $sizes = [Array]::ConvertAll($users, [System.Converter[string, int]]$utf8.GetByteCount)
    for ($i = 0; $i -lt $users.Length; $i++) { "usedBy:$($sizes[$i]):$($users[$i])`n" }
    & $line owner $notes.owner
    $days = "$($notes.rotationDays)"
    if ($days -cmatch '\A0[0-9]+\z') { $days = $days.TrimStart('0').PadLeft(1, '0') }
    & $line rotationDays $days
    if (-not (Test-StrongboxSameValue $notes.status 'keep')) { & $line status $notes.status }
    & $line oldName $notes.oldName
}

function Get-StrongboxContentSize {
    # The size by "Transport and sign-in": quotes, backslashes and control characters as their JSON escapes.
    param([Parameter(Mandatory)][object] $Payload)
    $ErrorActionPreference = 'Stop'
    $lines = [string[]]@(Get-StrongboxContentLine -Payload $Payload -AsSpelled)
    $text = [string]::Join('', $lines)
    # The line feed at the end of each line is no part of a text.
    $controls = [regex]::Count($text, '[\x00-\x1F]') - $lines.Length
    80 + [System.Text.UTF8Encoding]::new($false, $true).GetByteCount($text) + [regex]::Count($text, '["\\]') + 5 * $controls
}

function Get-StrongboxCipherLimit([string] $Kind) {
    # The most bytes of ciphertext, by "Transport and sign-in". They are as many as those of the plaintext.
    (Test-StrongboxSameValue $Kind 'conflict') ? 750000 : 72000
}

function Get-StrongboxFormFault {
    <#
    .SYNOPSIS
        Says why a payload, or a conflict with its choices, has not the form under "Payloads". Returns nothing when it has it.
    .DESCRIPTION
        The reason names fields and never what they hold.
    #>
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $Payload)
    if (-not (Test-StrongboxFieldObject $Payload)) { return 'it is no object' }
    if (-not (Test-StrongboxWholeNumber $Payload.format 2 2)) { return 'its format is not 2' }
    if (-not (Test-StrongboxTextLike $Payload.kind '\A(item|kept|conflict)\z')) { return 'its kind is none of item, kept and conflict' }
    if (-not (Test-StrongboxTextLike $Payload.itemId '\A[0-9a-f]{64}\z')) { return 'its itemId is no item ID' }
    $fault = Get-StrongboxNameFault -Payload $Payload
    if ($fault) { return $fault }
    if (Test-StrongboxSameValue $Payload.kind 'conflict') { return Get-StrongboxConflictFault -Conflict $Payload }
    Get-StrongboxContentFault -Payload $Payload
}

function Get-StrongboxNameFault {
    param([Parameter(Mandatory)][object] $Payload)
    if ($null -eq $Payload.name) { return 'its name is missing' }
    foreach ($field in 'name', 'project') {
        $fault = Get-StrongboxTextFault -Field $field -Text $Payload.$field
        if ($fault) { return $fault }
    }
    if (-not $Payload.name.Length) { return 'its name is empty' }
    $split = Split-StrongboxInternalName -InternalName (Join-StrongboxInternalName $Payload)
    if (-not (Test-StrongboxSameValue $split.Name $Payload.name) -or -not (Test-StrongboxSameValue $split.Project $Payload.project)) {
        return 'its name and project are not split at the last ::'
    }
    if ($Payload.name.StartsWith('psht:', [System.StringComparison]::Ordinal)) { return 'its name begins with psht:' }
    if (Test-StrongboxDateLike $Payload.name) { return 'its name begins like a date' }
}

function Get-StrongboxContentFault {
    # What an item or a kept content needs besides ID, kind and name.
    param([Parameter(Mandatory)][object] $Payload)
    if (Test-StrongboxSameValue $Payload.kind 'kept') {
        if ($null -ne $Payload.recordId) { return 'it is a kept content with a recordId' }
    } elseif (-not (Test-StrongboxTextLike $Payload.recordId '\A[0-9a-f]{32}\z')) {
        return 'its recordId is missing or no record ID'
    }
    if ($Payload.deleted -isnot [bool]) { return 'its deleted is neither true nor false' }
    if ($Payload.deleted) {
        if ($null -ne $Payload.value -or $null -ne $Payload.notes) { return 'it is a removal with a value or notes' }
    } else {
        if ($null -eq $Payload.value) { return 'its value is missing' }
        $fault = Get-StrongboxTextFault -Field value -Text $Payload.value
        if (-not $fault) { $fault = Get-StrongboxNotesFault -Notes $Payload.notes }
        if ($fault) { return $fault }
    }
    foreach ($field in 'lastRotated', 'changedAt') {
        $fault = Get-StrongboxTextFault -Field $field -Text $Payload.$field
        if ($fault) { return $fault }
        if ($null -ne $Payload.$field -and $Payload.$field.Length -gt 40) { return "its $field has more than 40 characters" }
    }
    if (-not (Test-StrongboxTextLike $Payload.changedBy '\A[0-9a-f]{32}\z')) { return 'its changedBy is no device ID' }
    if ($Payload.settles -isnot [System.Collections.IList]) { return 'its settles is no list' }
    $settles = 'its settles holds something else than a base'
    foreach ($base in $Payload.settles) { if ($base -isnot [string] -or $base.Length -ne 64) { return $settles } }
    if ([regex]::IsMatch([string]::Join('', [string[]]$Payload.settles), '[^0-9a-f]')) { return $settles }
    if ($Payload.settles.Count -and (Test-StrongboxSameValue $Payload.kind 'kept')) { return 'it is a kept content that settles something' }
    if ((Get-StrongboxContentSize -Payload $Payload) -gt $script:StrongboxSizeLimit) { return 'it is too large' }
}

function Get-StrongboxNotesFault {
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $Notes)
    if (-not (Test-StrongboxFieldObject $Notes)) { return 'its notes are missing or no object' }
    foreach ($field in 'purpose', 'owner', 'status', 'oldName') {
        $fault = Get-StrongboxTextFault -Field $field -Text $Notes.$field
        if ($fault) { return $fault }
    }
    if ($null -ne $Notes.owner -and (Test-StrongboxDateLike $Notes.owner)) { return 'its owner begins like a date' }
    if ($null -ne $Notes.rotationDays -and -not (Test-StrongboxWholeNumber $Notes.rotationDays 0 ([int]::MaxValue))) {
        return 'its rotationDays is no whole number from 0 to 2147483647'
    }
    if ($null -eq $Notes.usedBy) { return }
    if ($Notes.usedBy -isnot [System.Collections.IList]) { return 'its usedBy is no list' }
    foreach ($user in $Notes.usedBy) {
        if ($null -eq $user) { return 'its usedBy has an empty entry' }
        if ($user -isnot [string]) { return 'its usedBy is no text' }
        if (-not $user.Length) { return 'its usedBy has an empty entry' }
    }
    # With a line feed between them two halves do not become a pair.
    Get-StrongboxTextFault -Field usedBy -Text ([string]::Join("`n", [string[]]$Notes.usedBy))
}

function Get-StrongboxConflictFault {
    param([Parameter(Mandatory)][object] $Conflict)
    if ($null -eq $Conflict.foundAt) { return 'its foundAt is missing' }
    $fault = Get-StrongboxTextFault -Field foundAt -Text $Conflict.foundAt
    if ($fault) { return $fault }
    if ($Conflict.choices -isnot [System.Collections.IList] -or $Conflict.choices.Count -lt 1 -or $Conflict.choices.Count -gt 100) {
        return 'it has not between 1 and 100 choices'
    }
    for ($i = 0; $i -lt $Conflict.choices.Count; $i++) {
        $choice = $Conflict.choices[$i]
        if (-not (Test-StrongboxFieldObject $choice)) { return "its choice $i is no object" }
        if (-not (Test-StrongboxTextLike $choice.origin ($i ? '\A(record|outside|server)\z' : '\Aserver\z'))) { return "its choice $i has an origin it cannot have" }
        $payload = $choice.payload
        if (-not (Test-StrongboxFieldObject $payload) -or -not (Test-StrongboxSameValue $payload.kind ($i ? 'kept' : 'item'))) {
            return "its choice $i is not of the kind it has to be"
        }
        # Where the server has nothing, choice 0 is a removal that no record made.
        if (-not $i -and $payload.deleted -is [bool] -and $payload.deleted -and $null -eq $payload.recordId) {
            $payload = Copy-StrongboxFieldObject $payload
            $payload.recordId = '0' * 32
        }
        $fault = Get-StrongboxFormFault -Payload $payload
        if ($fault) { return "in its choice ${i}: $fault" }
    }
}

function Copy-StrongboxFieldObject($Object) {
    $copy = @{}
    if ($Object -is [System.Collections.IDictionary]) { foreach ($name in $Object.Keys) { $copy[$name] = $Object[$name] } }
    else { foreach ($property in $Object.PSObject.Properties) { $copy[$property.Name] = $property.Value } }
    $copy
}

function Get-StrongboxTextFault([string] $Field, $Text) {
    if ($null -eq $Text) { return }
    if ($Text -isnot [string]) { return "its $Field is no text" }
    if ([regex]::IsMatch($Text, '[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]')) { return "its $Field holds half of a surrogate pair" }
}

function Test-StrongboxTextLike($Text, [string] $Pattern) { $Text -is [string] -and [regex]::IsMatch($Text, $Pattern) }

function Test-StrongboxDateLike([string] $Text) {
    # The store gives back a time in place of such a text.
    $Text.StartsWith('/Date(', [System.StringComparison]::Ordinal) -or [regex]::IsMatch($Text, '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T')
}

function Test-StrongboxWholeNumber($Number, [long] $From, [long] $To) {
    ($Number -is [int] -or $Number -is [long]) -and $Number -ge $From -and $Number -le $To
}

function Test-StrongboxFieldObject($Object) {
    $Object -is [System.Collections.IDictionary] -or $Object -is [System.Management.Automation.PSCustomObject]
}

function ConvertTo-StrongboxPayloadText {
    <#
    .SYNOPSIS
        Returns the JSON of a payload as it is encrypted. Throws for a payload without the form.
    #>
    param([Parameter(Mandatory)][object] $Payload)
    $ErrorActionPreference = 'Stop'
    $fault = Get-StrongboxFormFault -Payload $Payload
    if ($fault) { throw (New-StrongboxError -Id 'StrongboxNoForm' -Category InvalidData -Message "This item cannot be synced: $fault.") }
    ConvertTo-StrongboxPayloadJson -Payload $Payload
}

function ConvertTo-StrongboxPayloadJson {
    param([Parameter(Mandatory)][object] $Payload)
    $isConflict = Test-StrongboxSameValue $Payload.kind 'conflict'
    $fields = foreach ($field in $script:StrongboxPayloadFields[$isConflict ? 'conflict' : 'item']) {
        if ($Payload.deleted -and $field -in 'value', 'notes') { continue }
        $json = switch ($field) {
            'format' { '2' }
            'deleted' { $Payload.deleted ? 'true' : 'false' }
            'notes' { ConvertTo-StrongboxNotesJson -Notes $Payload.notes }
            'settles' { ConvertTo-StrongboxListJson $Payload.settles }
            'choices' {
                $choices = foreach ($choice in $Payload.choices) {
                    '{"origin":' + (ConvertTo-StrongboxTextJson $choice.origin) + ',"payload":' + (ConvertTo-StrongboxPayloadJson -Payload $choice.payload) + '}'
                }
                '[' + [string]::Join(',', [string[]]$choices) + ']'
            }
            default { ConvertTo-StrongboxTextJson $Payload.$field }
        }
        '"' + $field + '":' + $json
    }
    '{' + [string]::Join(',', [string[]]$fields) + '}'
}

function ConvertTo-StrongboxNotesJson {
    param([Parameter(Mandatory)][object] $Notes)
    $fields = foreach ($field in $script:StrongboxPayloadFields.notes) {
        $json = if ($null -eq $Notes.$field) { 'null' }
        elseif ($field -eq 'usedBy') { ConvertTo-StrongboxListJson $Notes.usedBy }
        elseif ($field -eq 'rotationDays') { "$($Notes.rotationDays)" }
        else { ConvertTo-StrongboxTextJson $Notes.$field }
        '"' + $field + '":' + $json
    }
    '{' + [string]::Join(',', [string[]]$fields) + '}'
}

function ConvertTo-StrongboxListJson($List) {
    if (-not $List.Count) { return '[]' }
    # The entries are escaped as one text. No text with the form holds the first halves of two pairs side by side.
    $between = [string]::new([char]0xD800, 2)
    '[' + (ConvertTo-StrongboxTextJson ([string]::Join($between, [string[]]$List))).Replace($between, '","') + ']'
}

function ConvertTo-StrongboxTextJson($Text) {
    if ($null -eq $Text) { return 'null' }
    $escaped = $Text.Replace('\', '\\').Replace('"', '\"')
    if ([regex]::IsMatch($escaped, '[\x00-\x1F]')) {
        foreach ($code in 0..0x1F) { $escaped = $escaped.Replace([string][char]$code, ('\u{0:x4}' -f $code)) }
    }
    '"' + $escaped + '"'
}

function ConvertFrom-StrongboxPayloadElement {
    # Returns the fields this protocol knows, null where one is missing. Names are compared exactly, so
    # a field like "Value" beside "value" changes nothing. Throws a JsonException for a list or an object
    # where the form has none, so that nothing is read which cannot count.
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement] $Element,
        [Parameter(Mandatory)][ValidateSet('item', 'conflict', 'notes', 'choice')][string] $Part
    )
    $unfit = [System.Text.Json.JsonException]::new('This is not where the form has it.')
    if ($Element.ValueKind -ne 'Object') { throw $unfit }
    $fields = [ordered]@{}
    foreach ($name in $script:StrongboxPayloadFields[$Part]) {
        $child = [System.Text.Json.JsonElement]::new()
        $fields[$name] = $null
        if (-not $Element.TryGetProperty($name, [ref]$child) -or $child.ValueKind -eq 'Null') { continue }
        $fields[$name] = switch ($name) {
            'notes' { ConvertFrom-StrongboxPayloadElement -Element $child -Part notes }
            # A conflict in a choice is read as an item too, and its kind gives it away.
            'payload' { ConvertFrom-StrongboxPayloadElement -Element $child -Part item }
            { $_ -in 'usedBy', 'settles' } { , [System.Text.Json.JsonSerializer]::Deserialize($child, [string[]], [System.Text.Json.JsonSerializerOptions]::Default) }
            'choices' {
                if ($child.ValueKind -ne 'Array' -or $child.GetArrayLength() -gt 100) { throw $unfit }
                , @(foreach ($choice in $child.EnumerateArray()) { ConvertFrom-StrongboxPayloadElement -Element $choice -Part choice })
            }
            default {
                $whole = 0L
                switch ("$($child.ValueKind)") {
                    'String' { $child.GetString() }
                    'Number' { $child.TryGetInt64([ref]$whole) ? $whole : $child.GetDouble() }
                    'True' { $true }
                    'False' { $false }
                    default { throw $unfit }
                }
            }
        }
    }
    [pscustomobject]$fields
}

function Get-StrongboxKeyHash {
    param([Parameter(Mandatory)][byte[]] $Key, [Parameter(Mandatory)][string] $VaultId, [Parameter(Mandatory)][long] $KeyEpoch)
    $ErrorActionPreference = 'Stop'
    Get-StrongboxTextHash "strongbox-sync/2|vault-key|$VaultId|$KeyEpoch|$([Convert]::ToBase64String($Key))"
}

function Get-StrongboxTextHash([string] $Text) {
    [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.UTF8Encoding]::new($false, $true).GetBytes($Text))).ToLowerInvariant()
}

function New-StrongboxNonce {
    # Two envelopes under one key must never share a nonce.
    , [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(12)
}

function Protect-StrongboxItem {
    <#
    .SYNOPSIS
        Encrypts and signs a payload of any kind, and returns the fields a client sends, with deviceId.
    #>
    param(
        [Parameter(Mandatory)][object] $Payload,
        [Parameter(Mandatory)][byte[]] $Key,
        [Parameter(Mandatory)][string] $VaultId,
        [Parameter(Mandatory)][long] $Revision,
        [Parameter(Mandatory)][long] $KeyEpoch,
        [Parameter(Mandatory)][string] $DeviceId,
        [Parameter(Mandatory)][byte[]] $SigningKey
    )
    $ErrorActionPreference = 'Stop'
    $text = ConvertTo-StrongboxPayloadText -Payload $Payload
    if ($Key.Length -ne 32) { throw 'A vault key has 32 bytes.' }
    if (-not (Test-StrongboxTextLike $VaultId '\A[0-9a-f]{32}\z')) { throw 'The vault ID has not the form of one.' }
    if (-not (Test-StrongboxTextLike $DeviceId '\A[0-9a-f]{32}\z')) { throw 'The device ID has not the form of one.' }
    if ($KeyEpoch -lt 1) { throw 'A key epoch is a number from 1 up.' }
    if (-not (Test-StrongboxRevisionFits -Kind $Payload.kind -Revision $Revision)) {
        throw 'An envelope of kind item has a revision from 1 up, and any other has 0.'
    }

    $plain = [System.Text.UTF8Encoding]::new($false, $true).GetBytes($text)
    $aes = $null
    try {
        if ($plain.Length -gt (Get-StrongboxCipherLimit $Payload.kind)) {
            throw (New-StrongboxError -Id 'StrongboxTooLarge' -Category LimitsExceeded -Message "This item cannot be synced: its envelope is too large for the server: $($Payload.itemId).")
        }
        $nonce = New-StrongboxNonce
        $cipher = [byte[]]::new($plain.Length)
        $tag = [byte[]]::new(16)
        $aes = [System.Security.Cryptography.AesGcm]::new($Key, 16)
        $aes.Encrypt($nonce, $plain, $cipher, $tag, (Get-StrongboxAssociatedData -VaultId $VaultId -ItemId $Payload.itemId -Revision $Revision -KeyEpoch $KeyEpoch))
    } finally {
        if ($aes) { $aes.Dispose() }
        [System.Security.Cryptography.CryptographicOperations]::ZeroMemory($plain)
    }
    $envelope = [ordered]@{
        itemId     = "$($Payload.itemId)"
        revision   = $Revision
        keyEpoch   = $KeyEpoch
        keyHash    = Get-StrongboxKeyHash -Key $Key -VaultId $VaultId -KeyEpoch $KeyEpoch
        nonce      = [Convert]::ToBase64String($nonce)
        tag        = [Convert]::ToBase64String($tag)
        ciphertext = [Convert]::ToBase64String($cipher)
        signature  = $null
        deviceId   = $DeviceId
    }
    $fields = Get-StrongboxSignedField -Envelope (Read-StrongboxEnvelope -Envelope $envelope) -Kind $Payload.kind -VaultId $VaultId
    $envelope.signature = New-StrongboxSignature -Kind envelope -Field $fields -PrivateKey $SigningKey
    [pscustomobject]$envelope
}

function Unprotect-StrongboxItem {
    <#
    .SYNOPSIS
        Opens an envelope and returns Payload, Kind and EnvelopeHash, or throws when it does not open.
    .DESCRIPTION
        The error is StrongboxUnknownKey or StrongboxUnknownDevice when this device lacks the vault key or
        the signing key that the envelope names, and else StrongboxDoesNotOpen. Whether an envelope that
        opens counts is for the caller to decide.
    .PARAMETER KeyList
        The vault keys, each with epoch and key (base64).
    .PARAMETER Signer
        The known devices, each with deviceId and signingKey.
    .PARAMETER BaseKey
        Shows whether the item ID follows from the name inside.
    .PARAMETER Kind
        The kinds the caller asks for.
    #>
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $Envelope,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $KeyList,
        [Parameter(Mandatory)][string] $VaultId,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Signer,
        [Parameter(Mandatory)][byte[]] $BaseKey,
        [ValidateSet('item', 'kept', 'conflict', IgnoreCase = $false)][string[]] $Kind = 'item'
    )
    $ErrorActionPreference = 'Stop'
    if ($BaseKey.Length -ne 32) { throw 'A base key has 32 bytes.' }
    $read = Read-StrongboxEnvelope -Envelope $Envelope -Kind $Kind
    if (-not $read) { throw (New-StrongboxOpenError -Id 'StrongboxDoesNotOpen' -ItemId $Envelope.itemId) }
    $key = Find-StrongboxVaultKey -Envelope $read -KeyList $KeyList -VaultId $VaultId
    if ($null -eq $key) { throw (New-StrongboxOpenError -Id 'StrongboxUnknownKey' -ItemId $read.itemId) }
    try {
        $maker = $null
        foreach ($device in $Signer) { if (Test-StrongboxSameValue $device.deviceId $read.deviceId) { $maker = $device; break } }
        if ($null -eq $maker) { throw (New-StrongboxOpenError -Id 'StrongboxUnknownDevice' -ItemId $read.itemId) }

        $payload = Read-StrongboxSealedPayload -Envelope $read -Key $key -VaultId $VaultId -Kind $Kind
    } finally {
        [System.Security.Cryptography.CryptographicOperations]::ZeroMemory($key)
    }
    $opens = $null -ne $payload
    if ($opens) {
        $fields = Get-StrongboxSignedField -Envelope $read -Kind $payload.kind -VaultId $VaultId
        $opens = (Test-StrongboxSignature -Kind envelope -Field $fields -PublicKey $maker.signingKey -Signature $Envelope.signature) -and
            -not (Get-StrongboxFormFault -Payload $payload) -and (Test-StrongboxPayloadIsOf -ItemId $read.itemId -Payload $payload -BaseKey $BaseKey)
    }
    if (-not $opens) { throw (New-StrongboxOpenError -Id 'StrongboxDoesNotOpen' -ItemId $read.itemId) }
    [pscustomobject]@{
        Payload      = $payload
        Kind         = $payload.kind
        EnvelopeHash = Get-StrongboxTextHash (Get-StrongboxSignedText -Kind envelope -Field $fields)
    }
}

function Get-StrongboxEnvelopeHash {
    <#
    .SYNOPSIS
        Returns the envelopeHash, also of an envelope that does not open here.
    .DESCRIPTION
        Kind is the one the caller asks for. Throws StrongboxDoesNotOpen for fields that no envelope can
        have, such as a nonce of another length: their hash could be that of another envelope. A ciphertext
        above the limit for its revision is refused too.
    #>
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $Envelope,
        [Parameter(Mandatory)][ValidateSet('item', 'kept', 'conflict', IgnoreCase = $false)][string] $Kind,
        [Parameter(Mandatory)][string] $VaultId
    )
    $ErrorActionPreference = 'Stop'
    $read = Read-StrongboxEnvelope -Envelope $Envelope
    if (-not $read) { throw (New-StrongboxOpenError -Id 'StrongboxDoesNotOpen' -ItemId $Envelope.itemId) }
    Get-StrongboxTextHash (Get-StrongboxSignedText -Kind envelope -Field (Get-StrongboxSignedField -Envelope $read -Kind $Kind -VaultId $VaultId))
}

function New-StrongboxOpenError {
    # An ID without the form is not repeated: whoever sent it could have put any text there.
    param([Parameter(Mandatory)][string] $Id, [AllowNull()][object] $ItemId)
    $about = (Test-StrongboxTextLike $ItemId '\A[0-9a-f]{64}\z') ? ": $ItemId" : ''
    New-StrongboxError -Id $Id -Category InvalidData -Message "this item was changed or does not belong here$about"
}

function Read-StrongboxEnvelope {
    # Returns the fields that are signed, with their bytes, or nothing when one of them has not its form.
    # Kind names what the envelope may hold. The kind inside shows only after decrypting.
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $Envelope,
        [string[]] $Kind = 'conflict'
    )
    $isGood = (Test-StrongboxFieldObject $Envelope) -and
        (Test-StrongboxTextLike $Envelope.itemId '\A[0-9a-f]{64}\z') -and
        (Test-StrongboxTextLike $Envelope.keyHash '\A[0-9a-f]{64}\z') -and
        (Test-StrongboxTextLike $Envelope.deviceId '\A[0-9a-f]{32}\z') -and
        (Test-StrongboxWholeNumber $Envelope.revision 0 ([long]::MaxValue)) -and
        (Test-StrongboxWholeNumber $Envelope.keyEpoch 1 ([long]::MaxValue))
    if (-not $isGood) { return }
    $nonce = ConvertFrom-StrongboxBase64 -Text $Envelope.nonce -Length 12
    $tag = ConvertFrom-StrongboxBase64 -Text $Envelope.tag -Length 16
    $largest = $Envelope.revision -eq 0 -and [Array]::IndexOf($Kind, 'conflict') -ge 0 ? 'conflict' : 'item'
    $cipher = ConvertFrom-StrongboxBase64 -Text $Envelope.ciphertext -MaxLength (Get-StrongboxCipherLimit $largest)
    if ($null -eq $nonce -or $null -eq $tag -or $null -eq $cipher) { return }
    @{
        itemId = $Envelope.itemId; keyHash = $Envelope.keyHash; deviceId = $Envelope.deviceId
        revision = [long]$Envelope.revision; keyEpoch = [long]$Envelope.keyEpoch
        nonce = $nonce; tag = $tag; ciphertext = $cipher
    }
}

function Get-StrongboxSignedField {
    # The fields behind the word 'envelope' in the signed text. Envelope comes from Read-StrongboxEnvelope.
    param([Parameter(Mandatory)][hashtable] $Envelope, [Parameter(Mandatory)][string] $Kind, [Parameter(Mandatory)][string] $VaultId)
    $hash = [System.Security.Cryptography.IncrementalHash]::CreateHash([System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        foreach ($part in 'nonce', 'tag', 'ciphertext') { $hash.AppendData([byte[]]$Envelope[$part]) }
        $contentHash = [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant()
    } finally {
        $hash.Dispose()
    }
    $Kind, $VaultId, $Envelope.itemId, "$($Envelope.revision)", "$($Envelope.keyEpoch)", $Envelope.keyHash, $Envelope.deviceId, $contentHash
}

function Get-StrongboxAssociatedData([string] $VaultId, [string] $ItemId, [long] $Revision, [long] $KeyEpoch) {
    , [System.Text.Encoding]::UTF8.GetBytes("strongbox-sync/2|$VaultId|$ItemId|$Revision|$KeyEpoch")
}

function Find-StrongboxVaultKey {
    # Returns the one key that the envelope names. Two keys can have one epoch.
    param([Parameter(Mandatory)][hashtable] $Envelope, [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $KeyList, [Parameter(Mandatory)][string] $VaultId)
    foreach ($entry in $KeyList) {
        if (-not (Test-StrongboxWholeNumber $entry.epoch $Envelope.keyEpoch $Envelope.keyEpoch)) { continue }
        $key = ConvertFrom-StrongboxBase64 -Text $entry.key -Length 32
        if ($null -eq $key) { continue }
        if (Test-StrongboxSameValue (Get-StrongboxKeyHash -Key $key -VaultId $VaultId -KeyEpoch $Envelope.keyEpoch) $Envelope.keyHash) { return , $key }
        [System.Security.Cryptography.CryptographicOperations]::ZeroMemory($key)
    }
}

function Read-StrongboxSealedPayload {
    # Returns the payload, or nothing when the envelope does not decrypt, holds no JSON object of one of
    # these kinds, or is no envelope for its kind by revision or size.
    param(
        [Parameter(Mandatory)][hashtable] $Envelope,
        [Parameter(Mandatory)][byte[]] $Key,
        [Parameter(Mandatory)][string] $VaultId,
        [Parameter(Mandatory)][string[]] $Kind
    )
    $ErrorActionPreference = 'Stop'
    $plain = [byte[]]::new($Envelope.ciphertext.Length)
    $aes = [System.Security.Cryptography.AesGcm]::new($Key, 16)
    $json = $null
    try {
        $data = Get-StrongboxAssociatedData -VaultId $VaultId -ItemId $Envelope.itemId -Revision $Envelope.revision -KeyEpoch $Envelope.keyEpoch
        $aes.Decrypt($Envelope.nonce, $Envelope.ciphertext, $Envelope.tag, $plain, $data)
        $json = [System.Text.Json.JsonDocument]::Parse([System.ReadOnlyMemory[byte]]$plain)
        $child = [System.Text.Json.JsonElement]::new()
        if ($json.RootElement.ValueKind -ne 'Object' -or -not $json.RootElement.TryGetProperty('kind', [ref]$child) -or $child.ValueKind -ne 'String') { return }
        $inside = $child.GetString()
        if ([Array]::IndexOf($Kind, $inside) -lt 0 -or -not (Test-StrongboxRevisionFits -Kind $inside -Revision $Envelope.revision)) { return }
        if ($Envelope.ciphertext.Length -gt (Get-StrongboxCipherLimit $inside)) { return }
        ConvertFrom-StrongboxPayloadElement -Element $json.RootElement -Part ((Test-StrongboxSameValue $inside 'conflict') ? 'conflict' : 'item')
    } catch [System.Security.Cryptography.CryptographicException], [System.Text.Json.JsonException], [System.InvalidOperationException] {
        return
    } finally {
        if ($json) { $json.Dispose() }
        $aes.Dispose()
        [System.Security.Cryptography.CryptographicOperations]::ZeroMemory($plain)
    }
}

function Test-StrongboxRevisionFits([string] $Kind, [long] $Revision) {
    (Test-StrongboxSameValue $Kind 'item') ? $Revision -ge 1 : $Revision -eq 0
}

function Test-StrongboxPayloadIsOf {
    # Whether the payload, and each choice of a conflict, names this item and has the name that gives its ID.
    param([Parameter(Mandatory)][string] $ItemId, [Parameter(Mandatory)][object] $Payload, [Parameter(Mandatory)][byte[]] $BaseKey)
    $all = @($Payload) + @(foreach ($choice in $Payload.choices) { $choice.payload })
    foreach ($one in $all) {
        if (-not (Test-StrongboxSameValue $one.itemId $ItemId)) { return $false }
        $id = Get-StrongboxItemId -InternalName (Join-StrongboxInternalName $one) -Key $BaseKey
        if (-not [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals([Convert]::FromHexString($id), [Convert]::FromHexString($ItemId))) { return $false }
    }
    $true
}
