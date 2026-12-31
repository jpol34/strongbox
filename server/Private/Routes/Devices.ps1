# The list and device routes of sync protocol 2. docs/SYNC-API.md is the contract.
# The functions of the list, such as Test-StrongboxList, are those of Strongbox/Private.

function Add-StrongboxDevicesRoute {
    Register-StrongboxSyncPath -Method Post -Path '/v2/first' -SignIn 'Get-StrongboxSyncFirstRefusal' -Answer 'Save-StrongboxSyncFirstAnswer'
    Register-StrongboxSyncPath -Method Get -Path '/v2/list' -AlsoStopped -Answer 'Get-StrongboxSyncListAnswer'
    Register-StrongboxSyncPath -Method Put -Path '/v2/list' -NoToken -Answer 'Save-StrongboxSyncListAnswer'
    Register-StrongboxSyncPath -Method Post -Path '/v2/invites' -MostBytes 65536 -Answer 'Add-StrongboxSyncInviteAnswer'
    Register-StrongboxSyncPath -Method Post -Path '/v2/join' -NoToken -MostBytes 65536 -Answer 'Save-StrongboxSyncJoinAnswer'
    Register-StrongboxSyncPath -Method Get -Path '/v2/join/:id' -NoToken -Answer 'Get-StrongboxSyncJoinStateAnswer'
    Register-StrongboxSyncPath -Method Get -Path '/v2/joins' -Answer 'Get-StrongboxSyncJoinsAnswer'
    Register-StrongboxSyncPath -Method Post -Path '/v2/devices/:id/stop' -Answer 'Add-StrongboxSyncStopAnswer'
}

function Read-StrongboxSyncText {
    <#
    .SYNOPSIS
        Returns these fields of a JSON object, or nothing for bytes that are no JSON object in UTF-8.
    .DESCRIPTION
        A field that is missing or null is null, and one that is no text, or that stands there twice, is false.
    #>
    param([byte[]] $Bytes, [string[]] $Name)
    try {
        # The parser leaves a text that is no UTF-8 for later.
        $null = [System.Text.UTF8Encoding]::new($false, $true).GetCharCount($Bytes)
        $json = [System.Text.Json.JsonDocument]::Parse([System.ReadOnlyMemory[byte]]$Bytes)
    } catch { return }
    try {
        $root = $json.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return }
        # Anybody can send an object with 200,000 fields, and a loop over them would take PowerShell a second.
        $there = [object[]]@($root.EnumerateObject().Name)
        # The name of a field that holds half of a surrogate pair is no text.
        if ([Array]::IndexOf($there, $null) -ge 0) { return }
        $texts = @{}
        foreach ($one in $Name) {
            $texts[$one] = $null
            $at = [Array]::IndexOf($there, $one)
            if ($at -lt 0) { continue }
            $texts[$one] = $false
            if ([Array]::LastIndexOf($there, $one) -ne $at) { continue }
            $value = $root.GetProperty($one)
            if ($value.ValueKind -eq [System.Text.Json.JsonValueKind]::Null) { $texts[$one] = $null }
            elseif ($value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) {
                # Half of a surrogate pair cannot be read.
                try { $texts[$one] = $value.GetString() } catch { $null = $_ }
            }
        }
        $texts
    } finally { $json.Dispose() }
}

function Get-StrongboxSyncFirstRefusal {
    # Comes before the size and the form of the body.
    param($Request)
    if (Get-StrongboxSyncList -DbPath $Request.DbPath) { return New-StrongboxSyncAnswer 409 'conflict' }
    if (Test-StrongboxSyncToken -Authorization $Request.Call.Authorization -TokenHash $Request.Settings.AdminTokenHash) { return }
    Get-StrongboxSyncFailureAnswer -DbPath $Request.DbPath -Call $Request.Call -Now $Request.Now
}

function Save-StrongboxSyncFirstAnswer {
    param($Request)
    $body = Read-StrongboxSyncText -Bytes $Request.Call.Body -Name list, signature
    if (-not $body) { return New-StrongboxSyncAnswer 400 'bad-request' }
    $found = Test-StrongboxList -List $body.list -Signature $body.signature
    $list = $found.Content
    if (-not $found.Right -or $list.version -ne 1 -or $list.members.Count -ne 1 -or $list.former.Count -or $list.vouched.Count) {
        return New-StrongboxSyncAnswer 400 'bad-request'
    }
    $saved = Save-StrongboxSyncFirstList -DbPath $Request.DbPath -List ([Convert]::FromBase64String($body.list)) -Signature $body.signature `
        -ListHash $found.ListHash -Version $list.version -Members $list.members
    if ($saved.Result -cne 'stored') { return New-StrongboxSyncAnswer 409 'conflict' }
    New-StrongboxSyncAnswer 200 @{ listHash = $found.ListHash }
}

function Get-StrongboxSyncListAnswer {
    param($Request)
    $held = Get-StrongboxSyncList -DbPath $Request.DbPath
    # This list can have taken the device away after its token was checked.
    if ($held.Members.deviceId -cnotcontains $Request.DeviceId) { return New-StrongboxSyncAnswer 401 'unauthorized' }
    New-StrongboxSyncAnswer 200 ([ordered]@{ list = [Convert]::ToBase64String($held.List); signature = $held.Signature; stops = $held.Stops })
}

function Save-StrongboxSyncListAnswer {
    # The points 1 to 6 under "PUT /v2/list", in their order. 4 to 6 are in the transaction that stores.
    param($Request)
    $body = Read-StrongboxSyncText -Bytes $Request.Call.Body -Name list, signature, madeFrom
    if (-not $body -or $null -eq (ConvertFrom-StrongboxBase64 $body.list) -or $null -eq (ConvertFrom-StrongboxBase64 $body.signature)) {
        return New-StrongboxSyncAnswer 400 'bad-request'
    }
    $held = Get-StrongboxSyncList -DbPath $Request.DbPath
    if (-not $held) { return New-StrongboxSyncAnswer 404 'not-found' }

    # No list changes these two, so they are still those of the vault when the list is stored.
    $vault = Read-StrongboxSyncText -Bytes $held.List -Name ownerKey, vaultId
    $found = Test-StrongboxList -List $body.list -Signature $body.signature -OwnerKey $vault.ownerKey -VaultId $vault.vaultId
    if ($found.Fault -ceq 'not-signed') { return New-StrongboxSyncAnswer 401 'unauthorized' }
    if ($null -ne $body.madeFrom -and -not (Test-StrongboxListText $body.madeFrom hash)) { return New-StrongboxSyncAnswer 400 'bad-request' }
    if ($found.Fault -ceq 'too-many-devices') { return New-StrongboxSyncAnswer 409 'too-many-devices' }
    if (-not $found.Right) { return New-StrongboxSyncAnswer 400 'bad-request' }

    $saved = Save-StrongboxSyncNextList -DbPath $Request.DbPath -List ([Convert]::FromBase64String($body.list)) -Signature $body.signature `
        -ListHash $found.ListHash -Version $found.Content.version -Members $found.Content.members -MadeFrom $body.madeFrom
    switch ($saved.Result) {
        'conflict' { New-StrongboxSyncAnswer 409 'conflict' }
        { $_ -cin 'stored', 'unchanged' } { New-StrongboxSyncAnswer 200 @{ listHash = $found.ListHash } }
    }
}

function Add-StrongboxSyncInviteAnswer {
    param($Request)
    $body = Read-StrongboxSyncText -Bytes $Request.Call.Body -Name inviteId
    if (-not (Test-StrongboxListText $body.inviteId id)) { return New-StrongboxSyncAnswer 400 'bad-request' }
    switch (Add-StrongboxSyncInvite -DbPath $Request.DbPath -InviteId $body.inviteId -DeviceId $Request.DeviceId -Now $Request.Now) {
        'stored' { New-StrongboxSyncAnswer 200 @{ expiresAt = ConvertTo-StrongboxSyncTime $Request.Now.AddMinutes($script:StrongboxSyncInviteMinutes) } }
        'no-member' { New-StrongboxSyncAnswer 401 'unauthorized' }
        'conflict' { New-StrongboxSyncAnswer 409 'conflict' }
        'too-many' { New-StrongboxSyncAnswer 409 'too-many-invites' }
    }
}

function Save-StrongboxSyncJoinAnswer {
    param($Request)
    $forms = [ordered]@{ inviteId = 'id'; name = 'name'; publicKey = 'publicKey'; signingKey = 'signingKey'; tokenHash = 'hash'; hmac = 'hash' }
    $join = Read-StrongboxSyncText -Bytes $Request.Call.Body -Name @($forms.Keys)
    foreach ($field in $forms.Keys) {
        if (-not (Test-StrongboxListText $join.$field $forms[$field])) { return New-StrongboxSyncAnswer 400 'bad-request' }
    }
    if ([System.Text.Encoding]::UTF8.GetByteCount($join.name) -gt 100) { return New-StrongboxSyncAnswer 400 'bad-request' }
    $state = Save-StrongboxSyncJoin -DbPath $Request.DbPath -Join $join -Now $Request.Now
    if (-not $state) { return New-StrongboxSyncAnswer 404 'not-found' }
    New-StrongboxSyncAnswer 200 @{ state = $state }
}

function Get-StrongboxSyncJoinStateAnswer {
    param($Request)
    $id = $Request.Path['id']
    $state = if (Test-StrongboxListText $id id) { Get-StrongboxSyncJoinState -DbPath $Request.DbPath -InviteId $id -Now $Request.Now }
    if (-not $state) { return New-StrongboxSyncAnswer 404 'not-found' }
    New-StrongboxSyncAnswer 200 @{ state = $state }
}

function Get-StrongboxSyncJoinsAnswer {
    param($Request)
    New-StrongboxSyncAnswer 200 @{ joins = @(Get-StrongboxSyncJoins -DbPath $Request.DbPath -DeviceId $Request.DeviceId -Now $Request.Now) }
}

function Add-StrongboxSyncStopAnswer {
    param($Request)
    $id = $Request.Path['id']
    if (-not (Test-StrongboxListText $id id) -or [string]::Equals($id, $Request.DeviceId)) { return New-StrongboxSyncAnswer 400 'bad-request' }
    $stopped = Add-StrongboxSyncStop -DbPath $Request.DbPath -DeviceId $id -StoppedBy $Request.DeviceId -Now $Request.Now -CheckSender
    if (-not $stopped) { return New-StrongboxSyncAnswer 404 'not-found' }
    switch ($stopped) {
        'no-member' { New-StrongboxSyncAnswer 401 'unauthorized' }
        'stopped' { New-StrongboxSyncAnswer 403 'stopped' }
        default { New-StrongboxSyncAnswer 200 @{ stoppedAt = $stopped } }
    }
}
