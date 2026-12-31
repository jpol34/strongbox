# The time limit of one request, from the connection to the last field of the answer.
$script:StrongboxSyncSeconds = 20
$script:StrongboxSyncMaxAnswer = 4MB
$script:StrongboxSyncPauses = 1, 4

# The words that docs/SYNC-API.md gives each status. A proxy on the way answers with the same numbers,
# and its 401 or 404 must not be taken for what the server says about this device.
$script:StrongboxSyncWords = @{
    400 = 'bad-request'
    401 = 'unauthorized'
    403 = 'forbidden', 'stopped'
    404 = 'not-found'
    409 = 'too-many-devices', 'too-many-invites', 'conflict'
    413 = 'too-large'
    429 = 'too-many-failures'
    500 = 'server-error'
    503 = 'busy'
    507 = 'no-room'
}

function Invoke-StrongboxSyncRequest {
    <#
    .SYNOPSIS
        Sends one request to the sync server and returns Status and Body of its answer.
    .DESCRIPTION
        Throws StrongboxNoAnswer when no whole answer in the form of docs/SYNC-API.md came. Whether
        the server stored the request is open then. Throws StrongboxAddressRefused, or
        StrongboxTokenUnusable, before anything is sent. A 5xx other than 507 is tried twice more.
        In Body a whole number is a [long]. One that does not fit, or has a fraction, is a [double].
    #>
    param(
        [Parameter(Mandatory)] [ValidateSet('GET', 'PUT', 'POST', 'DELETE')] [string] $Method,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $ServerUrl,
        [AllowNull()] $Body,
        # Untyped, because PowerShell's own conversion error would show the token.
        [AllowNull()] $Token
    )
    $ErrorActionPreference = 'Stop'
    $uri = Get-StrongboxSyncUri -ServerUrl $ServerUrl -Path $Path
    if (-not $uri) {
        throw (New-StrongboxError -Id 'StrongboxAddressRefused' -Category InvalidArgument -Message 'Nothing was sent, because the address of the sync server cannot be used. It must be https://<host>, with a port if needed and nothing after it, or http://127.0.0.1 on the machine of the server.')
    }
    # .NET repeats a header it refuses in its error text.
    if ($null -ne $Token -and ($Token -isnot [securestring] -or
            -not [regex]::IsMatch([System.Net.NetworkCredential]::new('', $Token).Password, '\A[\x21-\x7e]+\z'))) {
        throw (New-StrongboxError -Id 'StrongboxTokenUnusable' -Category InvalidArgument -Message 'Nothing was sent, because the token is no secure string of visible ASCII characters without blanks.')
    }
    $json = $null -eq $Body ? $null : [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 100 -Compress))

    foreach ($pause in $script:StrongboxSyncPauses + 0) {
        $answer = Receive-StrongboxSyncAnswer -Method $Method.ToUpperInvariant() -Uri $uri -Json $json -Token $Token
        if (-not $pause -or $answer.Status -lt 500 -or $answer.Status -gt 599 -or $answer.Status -eq 507) { break }
        Start-Sleep -Seconds $pause
    }
    if ($answer.Why) { throw (New-StrongboxNoAnswer $answer.Why) }
    [pscustomobject]@{ Status = $answer.Status; Body = $answer.Body }
}

function Read-StrongboxSyncPages {
    <#
    .SYNOPSIS
        Reads all pages of a route and returns Status and Entries.
    .DESCRIPTION
        Entries is null when Status is not 200. Throws StrongboxNoAnswer when the pages do not come
        whole, so a part is never taken for everything. A 403 here always means stopped.
    .PARAMETER Before
        Called before each page. What it throws ends the reading, so a run can break off for one that
        waits, also when a server names new pages without end.
    #>
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [ValidateSet('items', 'entries', 'conflicts')] [string] $Field,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $ServerUrl,
        # Untyped, because PowerShell's own conversion error would show the token.
        [Parameter(Mandatory)] $Token,
        [scriptblock] $Before
    )
    $ErrorActionPreference = 'Stop'
    $entries = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $page = $Path
    while ($true) {
        if ($Before) { $null = & $Before }
        $answer = Invoke-StrongboxSyncRequest -Method GET -Path $page -ServerUrl $ServerUrl -Token $Token
        if ($answer.Status -ne 200) { return [pscustomobject]@{ Status = $answer.Status; Entries = $null } }

        # By their exact names, because PowerShell finds a field in any spelling.
        $list = $answer.Body.PSObject.Properties.Where({ $_.Name -ceq $Field })
        $next = $answer.Body.PSObject.Properties.Where({ $_.Name -ceq 'next' })
        if (-not $list.Count -or $list[0].Value -isnot [array]) { throw (New-StrongboxNoAnswer 'a page has no list of entries.') }
        foreach ($entry in $list[0].Value) {
            if ($entry -isnot [System.Management.Automation.PSCustomObject]) { throw (New-StrongboxNoAnswer 'a page has an entry that is no object.') }
            $entries.Add($entry)
        }
        if (-not $next.Count) { throw (New-StrongboxNoAnswer 'a page does not say whether it is the last.') }
        $after = $next[0].Value
        if ($null -eq $after) { return [pscustomobject]@{ Status = 200; Entries = $entries.ToArray() } }

        if ($after -isnot [string] -or -not $after) { throw (New-StrongboxNoAnswer 'a page names no usable next one.') }
        if (-not $list[0].Value.Count) { throw (New-StrongboxNoAnswer 'a page without an entry names a next one.') }
        if (-not $seen.Add($after)) { throw (New-StrongboxNoAnswer 'the pages go in a circle.') }
        $page = "${Path}?after=$([uri]::EscapeDataString($after))"
        if (-not (Get-StrongboxSyncUri -ServerUrl $ServerUrl -Path $page)) { throw (New-StrongboxNoAnswer 'a page names no usable next one.') }
    }
}

function New-StrongboxNoAnswer {
    param([string] $Why)
    New-StrongboxError -Id 'StrongboxNoAnswer' -Category ConnectionError -Message "The sync server gave no answer that counts: $Why"
}

function Get-StrongboxSyncUri {
    # Returns null for an address that is refused, and for a path that would be sent in another form than given.
    param([string] $ServerUrl, [string] $Path)
    # As text, because [uri] turns http://127.1 and other spellings into 127.0.0.1.
    if ($ServerUrl -notmatch '\A(https://[^\s\\/?#@]+|http://127\.0\.0\.1(:[0-9]+)?)/?\z') { return }
    $server = $null
    if (-not [uri]::TryCreate($ServerUrl, [UriKind]::Absolute, [ref]$server)) { return }
    $origin = $server.GetLeftPart([UriPartial]::Authority)
    $whole = $null
    if (-not $Path.StartsWith('/v2/', [StringComparison]::Ordinal) -or
        -not [uri]::TryCreate("$origin$Path", [UriKind]::Absolute, [ref]$whole) -or
        $whole.PathAndQuery -cne $Path) { return }
    $whole
}

function Receive-StrongboxSyncAnswer {
    <#
    .SYNOPSIS
        Sends a request once and returns Status, Body and Why, the reason why the answer does not
        count, or null. Status is null when there was none.
    .DESCRIPTION
        The tasks of .NET are looked at and never allowed to throw, because their error texts repeat
        what the server sent, which can be the token, and PowerShell keeps each error in $Error.
    #>
    param([string] $Method, [uri] $Uri, [byte[]] $Json, $Token)
    $result = [pscustomobject]@{ Status = $null; Body = $null; Why = $null }
    $stop = [System.Threading.CancellationTokenSource]::new([timespan]::FromSeconds($script:StrongboxSyncSeconds))
    $handler = [System.Net.Http.SocketsHttpHandler]@{
        AllowAutoRedirect         = $false
        UseProxy                  = $false
        UseCookies                = $false
        Credentials               = $null
        ActivityHeadersPropagator = $null
        # The rest of an answer that is left is not read.
        ResponseDrainTimeout      = [timespan]::Zero
    }
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), $Uri)
    $response = $null
    $late = "it did not come whole within $($script:StrongboxSyncSeconds) seconds."
    # Waits in short steps, so that Ctrl+C works.
    $wait = {
        param([System.Threading.Tasks.Task] $Task)
        while ([System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]@($Task), 100) -lt 0) { }
        if ($Task.IsCompletedSuccessfully) { return $true }
        $kind = $Task.Exception.InnerException.HttpRequestError
        $result.Why = $stop.IsCancellationRequested ? $late : "the connection failed or broke off$($kind ? " ($kind)" : '')."
        $false
    }
    try {
        if ($null -ne $Token) {
            $request.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', [System.Net.NetworkCredential]::new('', $Token).Password)
        }
        # .NET sends a request without a content up to three times more when the connection closes without a word.
        $request.Content = [System.Net.Http.ByteArrayContent]::new($Json ?? [byte[]]::new(0))
        if ($null -ne $Json) { $request.Content.Headers.ContentType = 'application/json' }
        $sending = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $stop.Token)
        if (-not (& $wait $sending)) { return $result }
        $response = $sending.Result
        $status = $result.Status = [int]$response.StatusCode
        if ($status -ge 300 -and $status -le 399) { $result.Why = "it was a redirect ($status), and none is followed."; return $result }
        if ($status -ne 200 -and -not $script:StrongboxSyncWords.ContainsKey($status)) {
            $result.Why = "status $status is not one of the sync server."
            return $result
        }
        $type = $response.Content.Headers.ContentType
        if ($type.MediaType -ne 'application/json' -or ($type.CharSet -and $type.CharSet.Trim('"') -ne 'utf-8')) {
            $result.Why = "it was not JSON in UTF-8 (status $status)."
            return $result
        }

        $opening = $response.Content.ReadAsStreamAsync($stop.Token)
        if (-not (& $wait $opening)) { return $result }
        $kept = [System.IO.MemoryStream]::new()
        $buffer = [byte[]]::new(81920)
        do {
            # One byte above the bound is enough to know.
            $room = $script:StrongboxSyncMaxAnswer + 1 - $kept.Length
            $reading = $opening.Result.ReadAsync($buffer, 0, [Math]::Min($buffer.Length, $room), $stop.Token)
            if (-not (& $wait $reading)) { return $result }
            $kept.Write($buffer, 0, $reading.Result)
            if ($kept.Length -gt $script:StrongboxSyncMaxAnswer) { $result.Why = 'it was larger than 4 MB.'; return $result }
        } while ($reading.Result)

        $kept.Position = 0
        $parsing = [System.Text.Json.JsonDocument]::ParseAsync($kept, [System.Text.Json.JsonDocumentOptions]::new(), $stop.Token)
        $body = $null
        if (& $wait $parsing) {
            try {
                $body = ConvertFrom-StrongboxSyncElement -Element $parsing.Result.RootElement -Stop $stop.Token
            } catch {
                # An unusable field: the check below says so.
            } finally {
                $parsing.Result.Dispose()
            }
        }
        $result.Why = if ($stop.IsCancellationRequested) {
            $late
        } elseif ($body -isnot [System.Management.Automation.PSCustomObject]) {
            "it was no whole JSON object in UTF-8 (status $status)."
        } elseif ($status -ne 200 -and ($body.error -isnot [string] -or $body.error -cnotin $script:StrongboxSyncWords[$status])) {
            "status $status came without the word that the sync server gives with it."
        }
        if (-not $result.Why) { $result.Body = $body }
        $result
    } finally {
        $stop.Cancel()
        # An answer that is left open keeps its connection.
        if ($response) { $response.Dispose() }
        $request.Dispose()
        $client.Dispose()
        $stop.Dispose()
    }
}

function ConvertFrom-StrongboxSyncElement {
    # Unlike ConvertFrom-StrongboxJson it refuses a field that comes twice, of which one would hide the other,
    # and it ends with the time limit: millions of small values take minutes.
    param([System.Text.Json.JsonElement] $Element, [System.Threading.CancellationToken] $Stop)
    if ($Stop.IsCancellationRequested) { throw 'The time is up.' }
    switch ($Element.ValueKind) {
        'Object' {
            $fields = [ordered]@{}
            foreach ($property in $Element.EnumerateObject()) {
                # An object of PowerShell can have no field without a name, and the protocol knows none.
                if (-not $property.Name) { continue }
                if ($fields.Contains($property.Name)) { throw 'A field comes twice.' }
                # Most fields are texts, and a call for each would make a full page take seconds.
                $value = $property.Value
                $fields[$property.Name] = $value.ValueKind -eq [System.Text.Json.JsonValueKind]::String ? $value.GetString() : (ConvertFrom-StrongboxSyncElement $value $Stop)
            }
            [pscustomobject]$fields
        }
        'Array' { , @(foreach ($item in $Element.EnumerateArray()) { ConvertFrom-StrongboxSyncElement $item $Stop }) }
        'String' { $Element.GetString() }
        'Number' {
            $whole = [long]0
            if ($Element.TryGetInt64([ref]$whole)) { $whole } else { $Element.GetDouble() }
        }
        'True' { $true }
        'False' { $false }
        default { $null }
    }
}
