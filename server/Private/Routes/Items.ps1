# The health and item routes of sync protocol 2, and what all its routes share. docs/SYNC-API.md is the contract.

$script:StrongboxSyncKeptBytes = 72000

function Add-StrongboxItemsRoute {
    Register-StrongboxSyncPath -Method Get -Path '/v2/health' -NoToken -Answer 'Get-StrongboxSyncHealthAnswer'
    Register-StrongboxSyncPath -Method Get -Path '/v2/items' -Answer 'Get-StrongboxSyncItemsAnswer'
    Register-StrongboxSyncPath -Method Put -Path '/v2/items/:itemId' -Answer 'Save-StrongboxSyncItemAnswer'
    Register-StrongboxSyncPath -Method Get -Path '/v2/items/:itemId/history' -Answer 'Get-StrongboxSyncHistoryAnswer'
    Register-StrongboxSyncPath -Method Post -Path '/v2/items/:itemId/kept' -Answer 'Add-StrongboxSyncKeptAnswer'
}

function Register-StrongboxSyncPath {
    <#
    .SYNOPSIS
        Adds a route. Everything that a route shares with the others happens before its function is called.
    .PARAMETER Answer
        The name of the function that answers. It gets one object with DbPath, Now, DeviceId, Path (the
        parts of the path that have a name), Call (Gate.cs) and Settings (what the start script was given),
        and returns what New-StrongboxSyncAnswer makes.
    .PARAMETER NoToken
        The route needs no token and ignores one that is sent. DeviceId is null then.
    .PARAMETER SignIn
        For a route whose sign-in is not the token of a device: the name of the function that checks it. It gets
        the same object as Answer, and returns the answer that ends the request, or nothing.
    .PARAMETER AlsoStopped
        The route answers a stopped member too.
    .PARAMETER MostBytes
        The largest body that the route takes. The gate takes none above 1,048,576 bytes.
    #>
    param(
        [Parameter(Mandatory)][string] $Method,
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $Answer,
        [switch] $NoToken,
        [string] $SignIn,
        [switch] $AlsoStopped,
        [int] $MostBytes = 1048576
    )
    $route = @{ Path = $Path; Answer = $Answer; NoToken = [bool]$NoToken; SignIn = $SignIn; AlsoStopped = [bool]$AlsoStopped; MostBytes = $MostBytes }
    Add-PodeRoute -Method $Method -Path $Path -ArgumentList $route -ScriptBlock { param($Route) Invoke-StrongboxSyncRoute -Route $Route }
}

function Invoke-StrongboxSyncRoute {
    # Runs in Pode's runspaces. An error's own text can hold parts of a request, so none is sent or logged.
    param([hashtable] $Route)
    $call = $WebEvent.Request.Handler.Context.Data['Call']
    $call.Route = $Route.Path
    $settings = Get-PodeState -Name 'StrongboxSync'
    try {
        $answer = Get-StrongboxSyncRouteAnswer -Route $Route -Call $call -Settings $settings
        $json = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $answer.Body -Depth 100 -Compress))
        $status = $answer.Status
    } catch {
        $status = 500
        $word = 'server-error'
        if ($_.FullyQualifiedErrorId -like 'StrongboxSyncBusy*') {
            $status = 503
            $word = 'busy'
        } else {
            $settings.Log.Write((Get-StrongboxSyncErrorLine $_))
        }
        $json = [System.Text.Encoding]::UTF8.GetBytes("{""error"":""$word""}")
    }
    $call.Answer = $json
    $call.Status = $status
}

function Get-StrongboxSyncErrorLine {
    # The kind of an error and where it was thrown. SQLite's own words hold names of this server only.
    param([System.Management.Automation.ErrorRecord] $ErrorRecord)
    $exception = $ErrorRecord.Exception
    while ($exception.InnerException) { $exception = $exception.InnerException }
    $words = if ($exception.Message -cmatch '^sqlite3_\w+ failed: ') { ' ' + $exception.Message }
    $places = @($ErrorRecord.ScriptStackTrace -split '\r?\n' | Select-Object -First 3) -join ' '
    "error $($exception.GetType().Name)$words $places"
}

function Get-StrongboxSyncRouteAnswer {
    # The checks that come before those of the route, in the order under "Statuses".
    param([hashtable] $Route, $Call, [hashtable] $Settings)
    $now = Get-StrongboxSyncNow -Settings $Settings
    # Pode finds a path in any case.
    if ($WebEvent.Path -cnotmatch "^$($WebEvent.Route.Path)\z") { return New-StrongboxSyncAnswer 404 'not-found' }

    $request = [pscustomobject]@{
        DbPath = $Settings.DbPath; Now = $now; DeviceId = $null; Path = $WebEvent.Parameters; Call = $Call; Settings = $Settings
    }
    if ($Route.SignIn) {
        $refusal = & $Route.SignIn $request
        if ($refusal) { return $refusal }
    } elseif (-not $Route.NoToken) {
        $member = Find-StrongboxSyncMember -DbPath $Settings.DbPath -Authorization $Call.Authorization
        if (-not $member) { return Get-StrongboxSyncFailureAnswer -DbPath $Settings.DbPath -Call $Call -Now $now }
        $request.DeviceId = $Call.Device = $member.device_id
        if ($member.stopped -ceq '1' -and -not $Route.AlsoStopped) { return New-StrongboxSyncAnswer 403 'stopped' }
    }
    if ($Call.BodyTooLarge -or $Call.Body.Length -gt $Route.MostBytes) { return New-StrongboxSyncAnswer 413 'too-large' }

    $answer = & $Route.Answer $request
    # A list took the device away after its token was checked, or a list came without the owner's signature.
    if ($answer.Status -eq 401) { return Get-StrongboxSyncFailureAnswer -DbPath $Settings.DbPath -Call $Call -Now $now }
    $answer
}

function Get-StrongboxSyncNow {
    param([hashtable] $Settings)
    if (-not $Settings.ClockFile) { return [datetime]::UtcNow }
    [datetime]::Parse([System.IO.File]::ReadAllText($Settings.ClockFile).Trim(), [cultureinfo]::InvariantCulture, 'AdjustToUniversal, AssumeUniversal')
}

function Get-StrongboxSyncTokenHashHex {
    # The tokenHash of docs/SYNC-API.md: the SHA-256 of the token's text in hex.
    param([string] $Token)
    [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Token))).ToLowerInvariant()
}

function Test-StrongboxSyncToken {
    <#
    .SYNOPSIS
        Tells whether the header Authorization holds the token with this hash, in constant time.
    #>
    param([string] $Authorization, [string] $TokenHash)
    if (-not $Authorization.StartsWith('Bearer ', [StringComparison]::Ordinal)) { return $false }
    [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals(
        [System.Text.Encoding]::ASCII.GetBytes((Get-StrongboxSyncTokenHashHex $Authorization.Substring(7))),
        [System.Text.Encoding]::ASCII.GetBytes($TokenHash))
}

function Find-StrongboxSyncMember {
    # Returns device_id and stopped ('1' or '0') of the member whose token it is, or nothing.
    param([string] $DbPath, [string] $Authorization)
    $members = Invoke-StrongboxSyncTransaction -DbPath $DbPath -ReadOnly -Do {
        param($Connection)
        Invoke-SqliteQuery -SQLiteConnection $Connection -Query `
            'SELECT device_id, token_hash, EXISTS (SELECT 1 FROM stops s WHERE s.device_id = m.device_id) AS stopped FROM members m'
    }
    $found = $null
    foreach ($member in $members) { if (Test-StrongboxSyncToken -Authorization $Authorization -TokenHash $member.token_hash) { $found = $member } }
    $found
}

function Get-StrongboxSyncFailureAnswer {
    <#
    .SYNOPSIS
        Counts a failed sign-in and returns 401, or 429 when the address had too many before.
    #>
    param([string] $DbPath, $Call, [datetime] $Now)
    if (Add-StrongboxSyncFailure -DbPath $DbPath -Address $Call.Address -Now $Now) { return New-StrongboxSyncAnswer 429 'too-many-failures' }
    New-StrongboxSyncAnswer 401 'unauthorized'
}

function New-StrongboxSyncAnswer {
    <#
    .SYNOPSIS
        Makes the answer of a route: a status with a body, or with the word of an error and its fields.
    #>
    param([int] $Status, $Body, [System.Collections.IDictionary] $Fields)
    if ($Status -ne 200) {
        $word = $Body
        $Body = [ordered]@{ error = $word }
        if ($Fields) { foreach ($name in $Fields.Keys) { $Body[$name] = $Fields[$name] } }
    }
    [pscustomobject]@{ Status = $Status; Body = $Body }
}

function Get-StrongboxSyncRefusal {
    # The answer to a body with something wrong in it, or nothing.
    param($Body)
    switch ($Body.Refused) {
        413 { New-StrongboxSyncAnswer 413 'too-large' }
        400 { New-StrongboxSyncAnswer 400 'bad-request' }
        403 { New-StrongboxSyncAnswer 403 'forbidden' }
    }
}

function Get-StrongboxSyncPageAnswer {
    <#
    .SYNOPSIS
        Answers with one page of the items, of an item's history or of the open conflicts.
    .PARAMETER Name
        The field that holds the entries.
    #>
    param($Request, [string] $Kind, [string] $Name, [string] $ItemId)
    $sent = [System.Web.HttpUtility]::ParseQueryString($Request.Call.Query).GetValues('after')
    if ($sent.Count -gt 1) { return New-StrongboxSyncAnswer 400 'bad-request' }
    $given = @{ DbPath = $Request.DbPath; Kind = $Kind; ItemId = $ItemId }
    if ($null -ne $sent) { $given.After = $sent[0] }
    $page = Get-StrongboxSyncPage @given
    if (-not $page) { return New-StrongboxSyncAnswer 400 'bad-request' }
    New-StrongboxSyncAnswer 200 ([ordered]@{ $Name = $page.Entries; next = $page.Next })
}

function Get-StrongboxSyncHealthAnswer { New-StrongboxSyncAnswer 200 @{ ok = $true } }

function Get-StrongboxSyncItemsAnswer {
    param($Request)
    Get-StrongboxSyncPageAnswer -Request $Request -Kind items -Name items
}

function Get-StrongboxSyncHistoryAnswer {
    param($Request)
    if (-not [Strongbox.Sync.RequestBody]::IsHex($Request.Path['itemId'], 64)) { return New-StrongboxSyncAnswer 400 'bad-request' }
    Get-StrongboxSyncPageAnswer -Request $Request -Kind history -Name entries -ItemId $Request.Path['itemId']
}

function Save-StrongboxSyncItemAnswer {
    param($Request)
    $itemId = $Request.Path['itemId']
    $body = [Strongbox.Sync.RequestBody]::new($Request.Call.Body)
    $expected = $body.Number('expectedRevision', 0)
    $envelope = $body.Envelope('envelope', $false, $script:StrongboxSyncKeptBytes, $itemId, $Request.DeviceId)
    $kept = $body.KeptEnvelopes('alsoKeep', $true, $script:StrongboxSyncKeptBytes, $itemId, $Request.DeviceId)
    # Taking one away cannot leave the 64 bits, adding one can.
    if (-not [Strongbox.Sync.RequestBody]::IsHex($itemId, 64) -or ($envelope -and $envelope.revision - 1 -ne $expected)) { $body.Refuse(400) }
    if ($body.Refused) { return Get-StrongboxSyncRefusal $body }

    $saved = Save-StrongboxSyncRevision -DbPath $Request.DbPath -DeviceId $Request.DeviceId -Envelope $envelope -ExpectedRevision $expected -AlsoKeep $kept `
        -Now $Request.Now -RoomBytes $Request.Settings.RoomBytes -RoomItems $Request.Settings.RoomItems
    switch ($saved.Result) {
        'stored' { New-StrongboxSyncAnswer 200 ([ordered]@{ revision = $envelope.revision; updatedAt = $saved.UpdatedAt }) }
        'no-member' { New-StrongboxSyncAnswer 401 'unauthorized' }
        'conflict' { New-StrongboxSyncAnswer 409 'conflict' @{ stored = $saved.Stored } }
        'no-room' { New-StrongboxSyncAnswer 507 'no-room' }
    }
}

function Add-StrongboxSyncKeptAnswer {
    param($Request)
    $itemId = $Request.Path['itemId']
    $body = [Strongbox.Sync.RequestBody]::new($Request.Call.Body)
    $kept = $body.KeptEnvelopes('envelopes', $false, $script:StrongboxSyncKeptBytes, $itemId, $Request.DeviceId)
    if (-not [Strongbox.Sync.RequestBody]::IsHex($itemId, 64)) { $body.Refuse(400) }
    if ($body.Refused) { return Get-StrongboxSyncRefusal $body }

    $added = Add-StrongboxSyncKept -DbPath $Request.DbPath -DeviceId $Request.DeviceId -ItemId $itemId -Envelopes $kept `
        -Now $Request.Now -RoomBytes $Request.Settings.RoomBytes
    switch ($added.Result) {
        'stored' { New-StrongboxSyncAnswer 200 @{ entries = $added.Entries } }
        'no-member' { New-StrongboxSyncAnswer 401 'unauthorized' }
        'no-room' { New-StrongboxSyncAnswer 507 'no-room' }
    }
}
