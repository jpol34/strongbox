# "The list", "Which list counts", "What a device keeps", points 4 and 5 of "The start of each run", points 3 and 5 of
# "Making a list" and "What a signature is worth" of docs/SYNC-API.md. Nothing here reads or writes a file.
# The server loads this file with SyncTrust.ps1 alone, so nothing here calls another file of the module.
# A call of a function or a method takes PowerShell up to 0.1 ms, so entries without a small bound are read by property
# and index and checked as one text. Texts are compared by .NET, because -ceq overlooks invisible characters.

$script:StrongboxListFields = @{
    list   = 'format', 'vaultId', 'version', 'ownerKey', 'members', 'former', 'vouched'
    member = 'deviceId', 'name', 'publicKey', 'signingKey', 'tokenHash', 'keys'
    former = 'deviceId', 'name', 'signingKey'
}
$script:StrongboxListPatterns = @{
    id         = '[0-9a-f]{32}'
    hash       = '[0-9a-f]{64}'
    name       = '[^\p{Cc}]+'
    # A text of JSON in which only quotes and backslashes are escaped.
    rawName    = '"(?:[^"\\\n]|\\["\\])*"'
    publicKey  = 'age1[a-z0-9]{1,1996}'
    # The 91 bytes of an uncompressed P-256 key in base64, whose first 27 are always the same.
    signingKey = 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE[A-Za-z0-9+/]{85}[AQgw]=='
    file       = '[A-Za-z0-9+/=]+'
    time       = '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'
}
# The pattern of each field of a device, and the word of Fault for it.
$script:StrongboxListForms = @{ deviceId = 'id'; name = 'name'; publicKey = 'publicKey'; signingKey = 'signingKey'; tokenHash = 'hash'; keys = 'file' }
$script:StrongboxListWords = @{
    deviceId = 'device-id'; name = 'name'; publicKey = 'public-key'; signingKey = 'signing-key'; tokenHash = 'token-hash'; keys = 'keys'
}
$script:StrongboxListMembers = 10
$script:StrongboxListPlaces = 2000
$script:StrongboxListBody = 1048576

function Test-StrongboxList {
    <#
    .SYNOPSIS
        Checks a list as it travels, and returns Signed, Right, Fault, ListHash and Content.
    .DESCRIPTION
        List and Signature may hold anything. Without OwnerKey the key inside the list is taken, and Signed then says
        only that the list was signed with that one.
        Fault is null or one fixed word. not-base64, too-large, unreadable and not-signed leave Signed false. Any other
        one comes with Signed true, unless the owner key inside was needed and is no key.
        Content is null for a list that is not signed. For one that is signed and not right it holds the version alone,
        so that nobody uses the rest. The version is null when it is itself what is wrong, or stands twice.
    #>
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $List,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $Signature,
        [AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $OwnerKey,
        [AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $VaultId
    )
    $ErrorActionPreference = 'Stop'
    $hasKey = $PSBoundParameters.ContainsKey('OwnerKey')
    $hasVault = $PSBoundParameters.ContainsKey('VaultId')
    if ($hasKey -and -not (Test-StrongboxListText $OwnerKey signingKey)) { throw (New-StrongboxListError 'OwnerKey is missing or no public key.') }
    if ($hasVault -and -not (Test-StrongboxListText $VaultId id)) { throw (New-StrongboxListError 'VaultId is missing or no vault ID.') }

    $result = [pscustomobject]@{ Signed = $false; Right = $false; Fault = $null; ListHash = $null; Content = $null }
    if ($List -is [string] -and $List.Length -gt $script:StrongboxListBody) { $result.Fault = 'too-large'; return $result }
    $bytes = ConvertFrom-StrongboxBase64 -Text $List
    if ($null -eq $bytes) { $result.Fault = 'not-base64'; return $result }
    $result.ListHash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()

    # Nobody without the owner key can have a list read that is made to be slow.
    if ($hasKey -and -not (Test-StrongboxSignature -Kind list -Field $result.ListHash -PublicKey $OwnerKey -Signature $Signature)) {
        $result.Fault = 'not-signed'
        return $result
    }
    $read = Read-StrongboxListText -Bytes $bytes
    $result.Fault = $read.Fault
    if (-not $read.IsRead) { return $result }
    if (-not $hasKey) {
        if ($null -eq $read.OwnerKey) { return $result }
        if (-not (Test-StrongboxSignature -Kind list -Field $result.ListHash -PublicKey $read.OwnerKey -Signature $Signature)) {
            $result.Fault = 'not-signed'
            return $result
        }
    }
    $result.Signed = $true
    if (-not $read.Fault) {
        if ($hasKey -and -not [string]::Equals($read.OwnerKey, $OwnerKey, [System.StringComparison]::Ordinal)) { $result.Fault = 'other-owner' }
        elseif ($hasVault -and -not [string]::Equals($read.Content.vaultId, $VaultId, [System.StringComparison]::Ordinal)) { $result.Fault = 'other-vault' }
    }
    $result.Right = -not $result.Fault
    $result.Content = $result.Right ? $read.Content : [pscustomobject]@{ version = $read.Version }
    $result
}

function Compare-StrongboxList {
    <#
    .SYNOPSIS
        Returns 1 when the first list is the greater one, -1 when the other is, and 0 for the same list.
    .DESCRIPTION
        Throws for a version or a hash that no list has, such as the null version of a list that is not right.
    #>
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $Version,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $ListHash,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $OtherVersion,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $OtherListHash
    )
    $ErrorActionPreference = 'Stop'
    foreach ($name in 'Version', 'OtherVersion') {
        $number = $PSBoundParameters[$name]
        if (($number -isnot [long] -and $number -isnot [int]) -or $number -lt 1) { throw (New-StrongboxListError "$name is missing or no version of a list.") }
    }
    foreach ($name in 'ListHash', 'OtherListHash') {
        if (-not (Test-StrongboxListText $PSBoundParameters[$name] hash)) { throw (New-StrongboxListError "$name is missing or no hash of a list.") }
    }
    if ([long]$Version -ne [long]$OtherVersion) { return [long]$Version -gt [long]$OtherVersion ? 1 : -1 }
    [Math]::Sign([string]::CompareOrdinal($ListHash, $OtherListHash))
}

function Resolve-StrongboxTrust {
    <#
    .SYNOPSIS
        Says whom this device trusts under the list that counts, and what is wrong between that list and what it keeps.
    .DESCRIPTION
        Members are the entries of the list whose device is not former here. Signers are the devices that this one
        keeps, each with its signing key. Vouched are the hashes it keeps as vouched for.
        Lacks has one entry for each device and vault key that this device keeps and the list has not: What is 'device'
        or 'key', with DeviceId and Name or with KeyEpoch. RemovalOpen are the IDs for which the run ends and the
        removal has to be made whole. OwnIdFormer says that this device has to leave and join again.
    .PARAMETER Content
        The Content of the list that counts, from Test-StrongboxList.
    .PARAMETER Kept
        The content of the secret sync-keys, with the field vouched. Throws when it lacks a device, a former member or a
        vault key of the list: the list has to be taken again first.
    .PARAMETER ListKey
        The field keys of this device's age file in that list. The list itself does not show which vault keys it brings,
        so without it a missing one could not be told.
    #>
    param(
        [Parameter(Mandatory)][object] $Content,
        [Parameter(Mandatory)][object] $Kept,
        [Parameter(Mandatory)][string] $DeviceId,
        [AllowNull()][AllowEmptyCollection()][object] $ListKey
    )
    $ErrorActionPreference = 'Stop'
    $own = Assert-StrongboxListInput -Content $Content -Kept $Kept -DeviceId $DeviceId
    $brought = Get-StrongboxListKeySet -Keys $ListKey -Part 'ListKey'
    $keptKeys = Get-StrongboxListKeySet -Keys $Kept.keys -Part 'Kept.keys'
    foreach ($key in $brought.Keys) {
        if ($null -eq $keptKeys[$key]) { throw (New-StrongboxListError 'Kept.keys lacks a vault key of the list, which has to be taken again first.') }
    }

    $onList = New-StrongboxListSet $Content.members.deviceId
    $named = New-StrongboxListSet $Content.members.deviceId, $Content.former.deviceId
    $former = [hashtable]::new([System.StringComparer]::Ordinal)
    $lacks = [System.Collections.Generic.List[object]]::new()
    $open = [System.Collections.Generic.List[string]]::new()
    foreach ($device in $Kept.known) {
        $id = $device.deviceId
        if ($device.former) { $former[$id] = $true }
        if (-not $named[$id]) { $lacks.Add([pscustomobject]@{ What = 'device'; DeviceId = $id; Name = $device.name; KeyEpoch = $null }) }
        if (-not $device.former -or [string]::Equals($id, $DeviceId, [System.StringComparison]::Ordinal)) { continue }
        # An earlier ID of this device may be missing from the list, and no other one.
        $isOpen = $onList[$id] -or (-not $named[$id] -and -not [string]::Equals($device.signingKey, $own.signingKey, [System.StringComparison]::Ordinal))
        if ($isOpen) { $open.Add($id) }
    }
    foreach ($key in $Kept.keys) {
        if (-not $brought["$($key.epoch)|$($key.key)"]) { $lacks.Add([pscustomobject]@{ What = 'key'; DeviceId = $null; Name = $null; KeyEpoch = [long]$key.epoch }) }
    }
    [pscustomobject]@{
        Members     = @(foreach ($member in $Content.members) { if (-not $former[$member.deviceId]) { $member } })
        Signers     = @(foreach ($device in $Kept.known) { [pscustomobject]@{ deviceId = $device.deviceId; signingKey = $device.signingKey } })
        Vouched     = [string[]]$Kept.vouched
        Lacks       = $lacks.ToArray()
        RemovalOpen = $open.ToArray()
        OwnIdFormer = [bool]$former[$DeviceId]
    }
}

function Test-StrongboxEnvelopeCounts {
    <#
    .SYNOPSIS
        Returns whether an envelope that opens counts, by the table under "What a signature is worth".
    .PARAMETER Trust
        What Resolve-StrongboxTrust returned.
    .PARAMETER Taken
        The hashes of the envelopes of this item that this device took or sent. Null is none.
    #>
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $EnvelopeHash,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object] $DeviceId,
        [Parameter(Mandatory)][object] $Trust,
        [AllowNull()][AllowEmptyCollection()][AllowEmptyString()][string[]] $Taken
    )
    $ErrorActionPreference = 'Stop'
    foreach ($field in 'Members', 'Signers', 'Vouched') {
        if ($Trust.$field -isnot [System.Collections.IList]) { throw (New-StrongboxListError "Trust.$field is missing or no list.") }
    }
    if (-not (Test-StrongboxListText $EnvelopeHash hash) -or -not (Test-StrongboxListText $DeviceId id)) { return $false }
    if ([Array]::IndexOf([string[]]@($Trust.Members.deviceId), $DeviceId) -ge 0) { return $true }
    $isKnownHash = ($null -ne $Taken -and [Array]::IndexOf($Taken, $EnvelopeHash) -ge 0) -or [Array]::IndexOf([string[]]$Trust.Vouched, $EnvelopeHash) -ge 0
    $isKnownHash -and [Array]::IndexOf([string[]]@($Trust.Signers.deviceId), $DeviceId) -ge 0
}

function New-StrongboxListContent {
    <#
    .SYNOPSIS
        Works out the list that follows the one that counts, by point 3 of "Making a list".
    .DESCRIPTION
        Returns Content, Keys, LeftOut, Size, AlreadyHeld and Fault.
        Content has null in the field keys of each member. The caller puts the age files there and writes the text with
        ConvertTo-StrongboxDeviceListText. Keys are the vault keys that go into each file beside the new one, whose epoch
        is the version of Content. LeftOut names each device that made hashes without a place, with their Count. Size is
        the number of bytes of the request, computed with all places of vouched taken.
        Content is null when AlreadyHeld is true or Fault holds a word: too-many-devices, too-large, own-id-former,
        own-id-removed, unknown-device for an ID in Remove that this device never saw, add-is-removed when the keys of
        Add are those of a member that has to go, no-version-left, or a word of Test-StrongboxList for what Add holds.
    .PARAMETER Item
        The items of sync-state.json. Of each it takes envelopeHash, maker and updatedAt of the envelope last seen, seen
        and vouchedThere. It has to be given when a member goes, also one that is former here and still on the list.
    .PARAMETER Kept
        What the device keeps. It has to hold all that the list brings, so Resolve-StrongboxTrust is called first. This
        function throws when a device is missing or no vault key has the version of the list as its epoch. Only
        Resolve-StrongboxTrust tells two keys of one epoch apart, and only it sees that an older key is missing.
    .PARAMETER Add
        The device to add, with deviceId, name, publicKey, signingKey and tokenHash.
    #>
    param(
        [Parameter(Mandatory)][object] $Content,
        [Parameter(Mandatory)][object] $Kept,
        [Parameter(Mandatory)][string] $DeviceId,
        [AllowNull()][AllowEmptyCollection()][object[]] $Item,
        [AllowNull()][object] $Add,
        [AllowNull()][AllowEmptyCollection()][AllowEmptyString()][string[]] $Remove
    )
    $ErrorActionPreference = 'Stop'
    foreach ($name in 'Item', 'Add', 'Remove') {
        if ($PSBoundParameters.ContainsKey($name) -and $null -eq $PSBoundParameters[$name]) { throw (New-StrongboxListError "$name is null.") }
    }
    foreach ($id in $Remove) { if (-not (Test-StrongboxListText $id id)) { throw (New-StrongboxListError 'Remove holds something else than a device ID.') } }
    $null = Assert-StrongboxListInput -Content $Content -Kept $Kept -DeviceId $DeviceId
    $null = Get-StrongboxListKeySet -Keys $Kept.keys -Part 'Kept.keys'

    $result = [pscustomobject]@{ Content = $null; Keys = @(); LeftOut = @(); Size = $null; AlreadyHeld = $false; Fault = $null }
    $known = [hashtable]::new([System.StringComparer]::Ordinal)
    foreach ($device in $Kept.known) { $known[$device.deviceId] = $device }
    $removed = New-StrongboxListSet $Remove
    if ($known[$DeviceId].former) { $result.Fault = 'own-id-former'; return $result }
    if ($removed[$DeviceId]) { $result.Fault = 'own-id-removed'; return $result }
    foreach ($id in $Remove) { if ($null -eq $known[$id]) { $result.Fault = 'unknown-device'; return $result } }

    $isThere = $false
    if ($null -ne $Add) {
        foreach ($member in $Content.members) {
            if (-not (Test-StrongboxListSameKeys $member $Add)) { continue }
            if ($removed[$member.deviceId] -or $known[$member.deviceId].former) { $result.Fault = 'add-is-removed'; return $result }
            $isThere = $true
        }
    }
    $formerThere = New-StrongboxListSet $Content.former.deviceId
    $isRemoved = $true
    foreach ($id in $Remove) { if (-not $formerThere[$id]) { $isRemoved = $false } }
    if (($null -ne $Add -or $Remove.Count) -and $isRemoved -and ($null -eq $Add -or $isThere)) { $result.AlreadyHeld = $true; return $result }
    if ($null -ne $Add -and -not $isThere) {
        foreach ($field in 'deviceId', 'name', 'publicKey', 'signingKey', 'tokenHash') {
            if (-not (Test-StrongboxListText $Add.$field $script:StrongboxListForms[$field])) { $result.Fault = $script:StrongboxListWords[$field]; return $result }
        }
        # Half of a surrogate pair has no bytes in UTF-8.
        try { $null = [System.Text.UTF8Encoding]::new($false, $true).GetByteCount($Add.name) } catch { $result.Fault = 'name'; return $result }
        # An ID that this device knows can be no new one. As a member it would be former no more.
        if ($null -ne $known[$Add.deviceId]) { $result.Fault = 'device-twice'; return $result }
    }
    if ($Content.version -eq [long]::MaxValue) { $result.Fault = 'no-version-left'; return $result }
    # Each list brings a vault key of its version. Without it the new list would drop that key.
    if ($Kept.keys.epoch -notcontains $Content.version) { throw (New-StrongboxListError 'Kept.keys lacks the vault key of the list, which has to be taken again first.') }

    $members = @(
        foreach ($member in $Content.members) {
            if (-not $removed[$member.deviceId] -and -not $known[$member.deviceId].former) { Copy-StrongboxListMember $member }
        }
        if ($null -ne $Add -and -not $isThere) { Copy-StrongboxListMember $Add }
    )
    $before = New-StrongboxListSet $Content.members.deviceId
    $after = New-StrongboxListSet $members.deviceId
    foreach ($id in $before.Keys) {
        if (-not $after[$id] -and -not $PSBoundParameters.ContainsKey('Item')) { throw (New-StrongboxListError 'Item is missing. What the removed device wrote could not be vouched for.') }
    }
    $places = Get-StrongboxListVouched -Vouched $Kept.vouched -Item $Item -Before $before -After $after
    $next = [pscustomobject]@{
        format   = 2
        vaultId  = $Content.vaultId
        version  = [long]$Content.version + 1
        ownerKey = $Content.ownerKey
        members  = $members
        former   = @(foreach ($device in $Kept.known) {
                if (-not $after[$device.deviceId]) { [pscustomobject]@{ deviceId = $device.deviceId; name = $device.name; signingKey = $device.signingKey } }
            })
        vouched  = $places.Vouched
    }
    foreach ($member in $members) { $member.keys = 'AA==' }
    $bytes = [System.Text.UTF8Encoding]::new($false, $true).GetBytes((ConvertTo-StrongboxDeviceListText -Content $next))
    $read = Read-StrongboxListText -Bytes $bytes
    if ($read.Fault) { $result.Fault = $read.Fault; return $result }

    foreach ($member in $members) { $member.keys = $null }
    $result.Size = Get-StrongboxListRequestSize -Bytes $bytes.Length -Members $members.Count -Vouched $next.vouched.Count -Keys $Kept.keys -Version $next.version
    if ($result.Size -gt $script:StrongboxListBody) { $result.Fault = 'too-large'; return $result }
    $result.Content = $next
    $result.Keys = @($Kept.keys)
    $result.LeftOut = @(foreach ($maker in $places.LeftOut.Keys) {
            [pscustomobject]@{ DeviceId = $maker; Name = $known[$maker].name; Count = $places.LeftOut[$maker] }
        })
    $result
}

function ConvertTo-StrongboxDeviceListText {
    # The JSON of a list, with the fields in the order of the document and no blanks between its parts.
    param([Parameter(Mandatory)][object] $Content)
    $ErrorActionPreference = 'Stop'
    $name = { '"' + ([string]$args[0]).Replace('\', '\\').Replace('"', '\"') + '"' }
    $members = foreach ($m in $Content.members) {
        if ($m.keys -isnot [string] -or -not $m.keys.Length) { throw (New-StrongboxListError 'Content.members.keys is missing: each member needs its age file.') }
        '{"deviceId":"' + $m.deviceId + '","name":' + (& $name $m.name) + ',"publicKey":"' + $m.publicKey + '","signingKey":"' + $m.signingKey +
        '","tokenHash":"' + $m.tokenHash + '","keys":"' + $m.keys + '"}'
    }
    $former = foreach ($f in $Content.former) { '{"deviceId":"' + $f.deviceId + '","name":' + (& $name $f.name) + ',"signingKey":"' + $f.signingKey + '"}' }
    $vouched = $Content.vouched.Count ? '"' + [string]::Join('","', [string[]]$Content.vouched) + '"' : ''
    '{"format":2,"vaultId":"' + $Content.vaultId + '","version":' + $Content.version + ',"ownerKey":"' + $Content.ownerKey + '","members":[' +
    [string]::Join(',', [string[]]@($members)) + '],"former":[' + [string]::Join(',', [string[]]@($former)) + '],"vouched":[' + $vouched + ']}'
}

function Read-StrongboxListText {
    # Returns IsRead, Fault, Version, OwnerKey and Content. IsRead is false for bytes that are no JSON object in UTF-8.
    # Version and OwnerKey are there as far as they have their form, whatever else is wrong. Content is whole or null.
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)
    $read = [pscustomobject]@{ IsRead = $false; Fault = 'unreadable'; Version = $null; OwnerKey = $null; Content = $null }
    $json = $null
    try {
        # The reader of JSON does not check the bytes inside of texts.
        $null = [System.Text.UTF8Encoding]::new($false, $true).GetCharCount($Bytes)
        $json = [System.Text.Json.JsonDocument]::Parse([System.ReadOnlyMemory[byte]]$Bytes)
    } catch {
        return $read
    }
    try { $fault = Read-StrongboxListForm -Root $json.RootElement -Read $read } finally { $json.Dispose() }
    # An empty result is no plain null.
    $read.Fault = $null -eq $fault ? $null : $fault
    $read.IsRead = -not [string]::Equals($read.Fault, 'unreadable', [System.StringComparison]::Ordinal)
    $read
}

function Read-StrongboxListForm {
    # Fills Read and returns the word for the first sentence on the form that the list breaks, or nothing.
    param([Parameter(Mandatory)][System.Text.Json.JsonElement] $Root, [Parameter(Mandatory)][object] $Read)
    $top = Read-StrongboxListEntry -Entries (, $Root) -Count 1 -Part list -NoObject 'unreadable'
    if ([string]::Equals($top.Fault, 'field-twice', [System.StringComparison]::Ordinal)) {
        $versions = @(foreach ($property in $Root.EnumerateObject()) { if ([string]::Equals($property.Name, 'version', [System.StringComparison]::Ordinal)) { $property.Value } })
        if ($versions.Count -eq 1) { $Read.Version = Read-StrongboxListNumber $versions[0] }
    }
    if ($top.Fault) { return $top.Fault }
    $format, $vaultId, $version, $ownerKey, $members, $former, $vouched = foreach ($column in $top.Columns) { , $column[0] }
    $Read.Version = Read-StrongboxListNumber $version
    $Read.OwnerKey = Read-StrongboxListColumn (, $ownerKey) signingKey
    if ($Read.OwnerKey) { $Read.OwnerKey = $Read.OwnerKey[0] }
    if ((Read-StrongboxListNumber $format) -ne 2) { return 'format' }
    $vault = Read-StrongboxListColumn (, $vaultId) id
    if ($null -eq $vault) { return 'vault-id' }
    if ($null -eq $Read.Version) { return 'version' }
    if ($null -eq $Read.OwnerKey) { return 'owner-key' }

    $isList = foreach ($part in $members, $former, $vouched) { $null -ne $part -and $part.ValueKind -eq [System.Text.Json.JsonValueKind]::Array }
    if (-not $isList[0] -or -not $members.GetArrayLength()) { return 'members' }
    if ($members.GetArrayLength() -gt $script:StrongboxListMembers) { return 'too-many-devices' }
    $memberTexts = Read-StrongboxListDevice -List $members -Part member
    if ($memberTexts.Fault) { return $memberTexts.Fault }
    if (-not $isList[1]) { return 'former' }
    $formerTexts = Read-StrongboxListDevice -List $former -Part former
    if ($formerTexts.Fault) { return $formerTexts.Fault }

    $ids = New-StrongboxListSet $memberTexts.deviceId, $formerTexts.deviceId
    if ($ids.Count -ne $memberTexts.deviceId.Length + $formerTexts.deviceId.Length) { return 'device-twice' }
    foreach ($field in 'tokenHash', 'publicKey', 'signingKey') {
        if ((New-StrongboxListSet $memberTexts[$field]).Count -ne $memberTexts.deviceId.Length) { return $script:StrongboxListWords[$field] + '-twice' }
    }

    if (-not $isList[2]) { return 'vouched' }
    $count = $vouched.GetArrayLength()
    if ($count -gt $script:StrongboxListPlaces) { return 'too-many-vouched' }
    $hashes = Read-StrongboxListColumn ([object[]]@(foreach ($hash in $vouched.EnumerateArray()) { $hash })) hash
    if ($null -eq $hashes) { return 'vouched' }
    if ((New-StrongboxListSet $hashes).Count -ne $count) { return 'vouched-twice' }

    $m = $memberTexts
    $f = $formerTexts
    $Read.Content = [pscustomobject]@{
        format   = 2
        vaultId  = $vault[0]
        version  = $Read.Version
        ownerKey = $Read.OwnerKey
        members  = @(for ($i = 0; $i -lt $m.deviceId.Length; $i++) {
                [pscustomobject]@{
                    deviceId = $m.deviceId[$i]; name = $m.name[$i]; publicKey = $m.publicKey[$i]
                    signingKey = $m.signingKey[$i]; tokenHash = $m.tokenHash[$i]; keys = $m.keys[$i]
                }
            })
        former   = @(for ($i = 0; $i -lt $f.deviceId.Length; $i++) {
                [pscustomobject]@{ deviceId = $f.deviceId[$i]; name = $f.name[$i]; signingKey = $f.signingKey[$i] }
            })
        vouched  = $hashes
    }
}

function Read-StrongboxListDevice {
    # Returns the texts of the members or of the former members, field by field, or a Fault.
    param([Parameter(Mandatory)][System.Text.Json.JsonElement] $List, [Parameter(Mandatory)][ValidateSet('member', 'former')][string] $Part)
    $noObject = @{ member = 'members'; former = 'former' }[$Part]
    $entries = Read-StrongboxListEntry -Entries $List.EnumerateArray() -Count $List.GetArrayLength() -Part $Part -NoObject $noObject
    if ($entries.Fault) { return @{ Fault = $entries.Fault } }
    $texts = @{ Fault = $null }
    $at = 0
    foreach ($field in $script:StrongboxListFields[$Part]) {
        $column = $entries.Columns[$at++]
        $texts[$field] = Read-StrongboxListColumn $column ($script:StrongboxListForms[$field])
        $isGood = $null -ne $texts[$field]
        if ($isGood -and $at -eq 2) { $isGood = Test-StrongboxListName -Names $texts.name -Column $column }
        if ($isGood -and $at -eq 6) {
            foreach ($file in $texts.keys) { if ($null -eq (ConvertFrom-StrongboxBase64 -Text $file)) { $isGood = $false } }
        }
        if (-not $isGood) { return @{ Fault = $script:StrongboxListWords[$field] } }
    }
    $texts
}

function Test-StrongboxListName {
    # The size of names that have the characters of one, and how they are written in the list.
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Names, [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Column)
    $utf8 = [System.Text.UTF8Encoding]::new($false, $true)
    # A character takes at most three bytes.
    foreach ($name in $Names) { if ($name.Length -gt 33 -and ($name.Length -gt 100 -or $utf8.GetByteCount($name) -gt 100)) { return $false } }
    if (-not $Names.Length) { return $true }
    $raw = [string[]]@(foreach ($element in $Column) { $element.GetRawText() })
    [regex]::IsMatch([string]::Join("`n", $raw), (Get-StrongboxListPattern rawName))
}

function Read-StrongboxListEntry {
    # Returns for each field of Part a column with what each entry holds there, null where it is missing. Names are
    # compared exactly. A field that this protocol knows and that stands twice in one entry is a Fault, because two
    # readers could take another one.
    param([Parameter(Mandatory)][object] $Entries, [Parameter(Mandatory)][int] $Count, [Parameter(Mandatory)][string] $Part, [Parameter(Mandatory)][string] $NoObject)
    $fields = $script:StrongboxListFields[$Part]
    $place = [hashtable]::new([System.StringComparer]::Ordinal)
    $columns = [object[]]::new($fields.Count)
    for ($i = 0; $i -lt $fields.Count; $i++) { $place[$fields[$i]] = $i; $columns[$i] = [object[]]::new($Count) }
    $object = [System.Text.Json.JsonValueKind]::Object
    $row = 0
    foreach ($entry in $Entries) {
        if ($entry.ValueKind -ne $object) { return @{ Fault = $NoObject } }
        $found = 0
        foreach ($property in $entry.EnumerateObject()) {
            $name = $property.Name
            # The name of a field that holds half of a surrogate pair is no text.
            if ($null -eq $name) { return @{ Fault = 'unreadable' } }
            $at = $place[$name]
            if ($null -eq $at) { continue }
            if ($null -ne $columns[$at][$row]) { return @{ Fault = 'field-twice' } }
            $columns[$at][$row] = $property.Value
            $found++
        }
        $row++
        # An entry without all its fields is a fault already, and reading on would only take time.
        if ($found -lt $fields.Count) { break }
    }
    @{ Fault = $null; Columns = $columns }
}

function Read-StrongboxListColumn {
    # Returns the texts of a column, or null when one is missing, is no text or has not the form.
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]] $Column, [Parameter(Mandatory)][string] $Form)
    if (-not $Column.Length) { return , [string[]]::new(0) }
    $string = [System.Text.Json.JsonValueKind]::String
    foreach ($element in $Column) { if ($null -eq $element -or $element.ValueKind -ne $string) { return } }
    # Half of a surrogate pair cannot be read.
    try { $all = [string]::Join("`n", $Column) } catch { return }
    if (-not [regex]::IsMatch($all, (Get-StrongboxListPattern $Form))) { return }
    $texts = $all.Split("`n")
    # A text with a line feed in it comes apart into two.
    if ($texts.Length -eq $Column.Length) { , $texts }
}

function Read-StrongboxListNumber($Element) {
    # Returns a whole number from 1 up, or null.
    if ($null -eq $Element -or $Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Number) { return }
    $number = 0L
    if ($Element.TryGetInt64([ref]$number) -and $number -ge 1) { $number }
}

function Get-StrongboxListPattern([string] $Form) {
    # Fits one or more texts of this form with a line feed between them.
    $one = $script:StrongboxListPatterns[$Form]
    "\A$one(?:\n$one)*\z"
}

function Test-StrongboxListText($Text, [string] $Form) {
    $Text -is [string] -and [regex]::IsMatch($Text, "\A$($script:StrongboxListPatterns[$Form])\z")
}

function New-StrongboxListSet($Texts) {
    # A set that compares ordinally. Texts can hold lists of texts.
    $set = [hashtable]::new([System.StringComparer]::Ordinal)
    foreach ($text in $Texts) {
        if ($text -is [string]) { $set[$text] = $true }
        else { foreach ($one in $text) { if ($null -ne $one) { $set[$one] = $true } } }
    }
    $set
}

function New-StrongboxListError([string] $Message) {
    [System.Management.Automation.ErrorRecord]::new([System.ArgumentException]::new($Message), 'StrongboxListInputUnfit', 'InvalidArgument', $null)
}

function Assert-StrongboxListInput {
    # Throws when Content is no list that was found right, or when Kept does not fit it. Returns the entry of this device.
    param([Parameter(Mandatory)][object] $Content, [Parameter(Mandatory)][object] $Kept, [Parameter(Mandatory)][string] $DeviceId)
    foreach ($field in 'members', 'former', 'vouched') {
        if ($Content.$field -isnot [System.Collections.IList]) { throw (New-StrongboxListError "Content.$field is missing or no list.") }
    }
    if ($Content.version -isnot [long] -and $Content.version -isnot [int]) { throw (New-StrongboxListError 'Content.version is missing or no version.') }
    if (-not (Test-StrongboxListText $Content.vaultId id)) { throw (New-StrongboxListError 'Content.vaultId is missing or no vault ID.') }
    if (-not (Test-StrongboxListText $Content.ownerKey signingKey)) { throw (New-StrongboxListError 'Content.ownerKey is missing or no public key.') }
    foreach ($field in 'known', 'vouched') {
        if ($Kept.$field -isnot [System.Collections.IList]) { throw (New-StrongboxListError "Kept.$field is missing or no list.") }
    }
    if (-not (Test-StrongboxListText $Kept.vaultId id)) { throw (New-StrongboxListError 'Kept.vaultId is missing or no vault ID.') }
    if (-not [string]::Equals($Kept.vaultId, $Content.vaultId, [System.StringComparison]::Ordinal)) { throw (New-StrongboxListError 'Kept.vaultId is that of another vault.') }
    if (-not (Test-StrongboxListText $DeviceId id)) { throw (New-StrongboxListError 'DeviceId is missing or no device ID.') }

    $known = [hashtable]::new([System.StringComparer]::Ordinal)
    foreach ($device in $Kept.known) {
        foreach ($field in 'deviceId', 'name', 'signingKey') {
            if ($device.$field -isnot [string] -or -not $device.$field.Length) { throw (New-StrongboxListError "Kept.known.$field is missing or no text.") }
        }
        if ($device.former -isnot [bool]) { throw (New-StrongboxListError 'Kept.known.former is missing or neither true nor false.') }
        if ($null -ne $known[$device.deviceId]) { throw (New-StrongboxListError 'Kept.known.deviceId stands twice.') }
        $known[$device.deviceId] = $device
    }
    foreach ($hash in $Kept.vouched) { if ($hash -isnot [string]) { throw (New-StrongboxListError 'Kept.vouched holds something else than a hash.') } }
    $isFit = -not $Kept.vouched.Count -or [regex]::IsMatch([string]::Join("`n", [string[]]$Kept.vouched), (Get-StrongboxListPattern hash))
    if (-not $isFit) { throw (New-StrongboxListError 'Kept.vouched holds something else than a hash.') }
    if ($Kept.vouched.Count -gt $script:StrongboxListPlaces) { throw (New-StrongboxListError 'Kept.vouched has more entries than there are places.') }

    # What the device keeps is older than its list. With it, a removal could be forgotten.
    $isBehind = $false
    foreach ($entry in $Content.members) { if ($null -eq $known[$entry.deviceId]) { $isBehind = $true } }
    foreach ($entry in $Content.former) { if (-not $known[$entry.deviceId].former) { $isBehind = $true } }
    if ($isBehind) { throw (New-StrongboxListError 'Kept.known lacks a device or a former member of the list, which has to be taken again first.') }

    foreach ($member in $Content.members) {
        if ([string]::Equals($member.deviceId, $DeviceId, [System.StringComparison]::Ordinal)) { return $member }
    }
    throw (New-StrongboxListError 'DeviceId is no member of the list that counts.')
}

function Get-StrongboxListKeySet {
    # Two keys can have one epoch, so a key is told by both.
    param([AllowNull()][AllowEmptyCollection()][object] $Keys, [Parameter(Mandatory)][string] $Part)
    if ($Keys -isnot [System.Collections.IList] -or -not $Keys.Count) { throw (New-StrongboxListError "$Part is missing or holds no vault key.") }
    $set = [hashtable]::new([System.StringComparer]::Ordinal)
    foreach ($key in $Keys) {
        if (($key.epoch -isnot [long] -and $key.epoch -isnot [int]) -or $key.epoch -lt 1) { throw (New-StrongboxListError "$Part.epoch is missing or no version of a list.") }
        if ($key.key -isnot [string] -or $key.key.Length -ne 44) { throw (New-StrongboxListError "$Part.key is missing or no vault key.") }
        $set["$($key.epoch)|$($key.key)"] = $true
    }
    $set
}

function Test-StrongboxListSameKeys($Member, $Device) {
    foreach ($field in 'publicKey', 'signingKey', 'tokenHash') {
        if ($Device.$field -isnot [string] -or -not [string]::Equals($Member.$field, $Device.$field, [System.StringComparison]::Ordinal)) { return $false }
    }
    $true
}

function Copy-StrongboxListMember($Device) {
    [pscustomobject]@{
        deviceId = $Device.deviceId; name = $Device.name; publicKey = $Device.publicKey
        signingKey = $Device.signingKey; tokenHash = $Device.tokenHash; keys = $null
    }
}

function Get-StrongboxListVouched {
    # Returns Vouched, in the order under "Making a list", and LeftOut, the number of hashes without a place for each maker.
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object] $Vouched,
        [AllowNull()][AllowEmptyCollection()][object[]] $Item,
        [Parameter(Mandatory)][hashtable] $Before,
        [Parameter(Mandatory)][hashtable] $After
    )
    $gone = [hashtable]::new([System.StringComparer]::Ordinal)
    $makers = [hashtable]::new([System.StringComparer]::Ordinal)
    $order = [System.Collections.Generic.List[string]]::new()
    Assert-StrongboxListItem -Item $Item
    foreach ($one in $Item) {
        $last = $one.envelopeHash
        # Without a last seen envelope the device does not know that the item moved on.
        if ($null -eq $last) { continue }
        foreach ($hash in $one.seen.envelopeHash) { $gone[$hash] = $true }
        foreach ($hash in $one.vouchedThere) { $gone[$hash] = $true }
        if ($After[$one.maker]) { continue }
        $makers[$last] = $one.maker
        # A time in another form than the server's comes last: nothing shows that it was early.
        $time = (Test-StrongboxListText $one.updatedAt time) ? $one.updatedAt : '~'
        $order.Add(($Before[$one.maker] ? '0' : '1') + $time + '|' + $last)
    }
    foreach ($one in $Item) { if ($null -ne $one.envelopeHash) { $gone[$one.envelopeHash] = $false } }

    $has = [hashtable]::new([System.StringComparer]::Ordinal)
    $kept = [string[]]@(foreach ($hash in $Vouched) { if (-not $gone[$hash] -and -not $has[$hash]) { $has[$hash] = $true; $hash } })
    $sorted = $order.ToArray()
    [Array]::Sort($sorted, [System.StringComparer]::Ordinal)
    $new = [string[]]@(foreach ($text in $sorted) { $hash = $text.Substring($text.Length - 64); if (-not $has[$hash]) { $has[$hash] = $true; $hash } })
    $all = [string[]]($kept + $new)
    $leftOut = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    for ($i = $script:StrongboxListPlaces; $i -lt $all.Length; $i++) { $leftOut[$makers[$all[$i]]] += 1 }
    $first = [string[]]::new([Math]::Min($all.Length, $script:StrongboxListPlaces))
    [Array]::Copy($all, $first, $first.Length)
    @{ Vouched = $first; LeftOut = $leftOut }
}

function Assert-StrongboxListItem {
    param([AllowNull()][AllowEmptyCollection()][object[]] $Item)
    foreach ($one in $Item) {
        foreach ($field in 'envelopeHash', 'maker', 'updatedAt', 'seen', 'vouchedThere') {
            $isThere = $one -is [System.Collections.IDictionary] ? $one.Contains($field) : $null -ne $one.PSObject.Properties[$field]
            if (-not $isThere) { throw (New-StrongboxListError "Item.$field is missing.") }
        }
        foreach ($field in 'seen', 'vouchedThere') {
            if ($one.$field -isnot [System.Collections.IList]) { throw (New-StrongboxListError "Item.$field is no list.") }
        }
        $hashes = @(foreach ($seen in $one.seen) { , $seen.envelopeHash }) + @($one.vouchedThere)
        foreach ($hash in $hashes) { if ($hash -isnot [string]) { throw (New-StrongboxListError 'Item.seen or Item.vouchedThere holds an entry without a hash.') } }
        if ($null -eq $one.envelopeHash) { continue }
        if (-not (Test-StrongboxListText $one.envelopeHash hash)) { throw (New-StrongboxListError 'Item.envelopeHash is no hash.') }
        if (-not (Test-StrongboxListText $one.maker id)) { throw (New-StrongboxListError 'Item.maker is no device ID.') }
        if ($null -ne $one.updatedAt -and $one.updatedAt -isnot [string]) { throw (New-StrongboxListError 'Item.updatedAt is no text.') }
    }
}

function Get-StrongboxListRequestSize {
    # The bytes of the PUT that brings a list, with all places of vouched taken. Bytes is the size of its text with
    # four characters in the field keys of each member. The numbers for an age file are those of age 1.4.0 under
    # "Making a list": 1,659 bytes on top of the JSON inside, whose parts beside the vault keys have at most 207.
    # Each further 64 KB of that JSON costs 16 bytes more.
    param([long] $Bytes, [int] $Members, [int] $Vouched, [object[]] $Keys, [long] $Version)
    $digits = "$Version".Length
    foreach ($key in $Keys) { $digits += "$($key.epoch)".Length }
    $inside = 207 + 64 * ($Keys.Count + 1) + $digits - 1
    $file = 1659 + $inside + 16 * [Math]::Floor(($inside - 1) / 65536)
    $places = $script:StrongboxListPlaces
    $full = $Bytes + $Members * (4 * [Math]::Ceiling($file / 3) - 4) + (67 * $places - 1) - ($Vouched ? 67 * $Vouched - 1 : 0)
    # The field names, the signature and madeFrom around the list.
    [long](4 * [Math]::Ceiling($full / 3) + 200)
}
