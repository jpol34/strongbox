# The routes of health reports and open conflicts of sync protocol 2. docs/SYNC-API.md is the contract.

$script:StrongboxSyncConflictBytes = 750000
# With ten reports, each as large as it can be, an answer stays below the 4 MB that a client reads.
$script:StrongboxSyncHealthFileBytes = 1048576

function Add-StrongboxReportsRoute {
    Register-StrongboxSyncPath -Method Put -Path '/v2/devices/:id/health' -MostBytes 65536 -Answer 'Save-StrongboxSyncReportAnswer'
    Register-StrongboxSyncPath -Method Get -Path '/v2/status' -Answer 'Get-StrongboxSyncStatusAnswer'
    Register-StrongboxSyncPath -Method Put -Path '/v2/conflicts/:itemId' -Answer 'Save-StrongboxSyncConflictAnswer'
    Register-StrongboxSyncPath -Method Delete -Path '/v2/conflicts/:itemId' -Answer 'Remove-StrongboxSyncConflictAnswer'
    Register-StrongboxSyncPath -Method Get -Path '/v2/conflicts' -Answer 'Get-StrongboxSyncConflictsAnswer'
}

function Save-StrongboxSyncReportAnswer {
    param($Request)
    $id = $Request.Path['id']
    $body = [Strongbox.Sync.RequestBody]::new($Request.Call.Body)
    $report = $body.Report()
    if (-not [string]::Equals($report.deviceId, $id) -or -not (Test-StrongboxListText $report.name name) -or
        [System.Text.Encoding]::UTF8.GetByteCount($report.name) -gt 100) { $body.Refuse(400) }
    if (-not [string]::Equals($id, $Request.DeviceId)) { $body.Refuse(403) }
    if ($body.Refused) { return Get-StrongboxSyncRefusal $body }

    switch (Save-StrongboxSyncReport -DbPath $Request.DbPath -DeviceId $Request.DeviceId -Report $report) {
        'stored' { New-StrongboxSyncAnswer 200 @{ ok = $true } }
        'no-member' { New-StrongboxSyncAnswer 401 'unauthorized' }
    }
}

function Get-StrongboxSyncStatusAnswer {
    param($Request)
    $room = Get-StrongboxSyncRoom -DbPath $Request.DbPath -DeviceId $Request.DeviceId
    New-StrongboxSyncAnswer 200 ([ordered]@{
            devices = @(Get-StrongboxSyncReports -DbPath $Request.DbPath)
            server  = Get-StrongboxSyncMachineHealth -Path $Request.Settings.HealthFile
            stored  = [ordered]@{ bytes = $room.Bytes; newItems = $room.NewItems }
        })
}

function Get-StrongboxSyncMachineHealth {
    # Returns null for a file that is missing or that cannot be read as a whole.
    param([string] $Path)
    try {
        if ([System.IO.FileInfo]::new($Path).Length -gt $script:StrongboxSyncHealthFileBytes) { return $null }
        $file = [Strongbox.Sync.RequestBody]::new([System.IO.File]::ReadAllBytes($Path))
    } catch { return $null }
    $health = $file.MachineHealth()
    if ($file.Refused) { return $null }
    $health
}

function Save-StrongboxSyncConflictAnswer {
    param($Request)
    $itemId = $Request.Path['itemId']
    $body = [Strongbox.Sync.RequestBody]::new($Request.Call.Body)
    $envelope = $body.Envelope('envelope', $true, $script:StrongboxSyncConflictBytes, $itemId, $Request.DeviceId)
    if (-not [Strongbox.Sync.RequestBody]::IsHex($itemId, 64)) { $body.Refuse(400) }
    if ($body.Refused) { return Get-StrongboxSyncRefusal $body }

    $saved = Save-StrongboxSyncConflict -DbPath $Request.DbPath -DeviceId $Request.DeviceId -Envelope $envelope -Now $Request.Now -RoomBytes $Request.Settings.RoomBytes
    switch ($saved.Result) {
        'stored' { New-StrongboxSyncAnswer 200 @{ ok = $true } }
        'no-member' { New-StrongboxSyncAnswer 401 'unauthorized' }
        'no-room' { New-StrongboxSyncAnswer 507 'no-room' }
    }
}

function Remove-StrongboxSyncConflictAnswer {
    param($Request)
    $itemId = $Request.Path['itemId']
    $named = [System.Web.HttpUtility]::ParseQueryString($Request.Call.Query).GetValues('deviceId')
    if (-not [Strongbox.Sync.RequestBody]::IsHex($itemId, 64) -or $named.Count -gt 1) { return New-StrongboxSyncAnswer 400 'bad-request' }
    if ($null -ne $named -and -not [string]::Equals($named[0], $Request.DeviceId)) { return New-StrongboxSyncAnswer 403 'forbidden' }
    Remove-StrongboxSyncConflict -DbPath $Request.DbPath -DeviceId $Request.DeviceId -ItemId $itemId
    New-StrongboxSyncAnswer 200 @{ ok = $true }
}

function Get-StrongboxSyncConflictsAnswer {
    param($Request)
    Get-StrongboxSyncPageAnswer -Request $Request -Kind conflicts -Name conflicts
}
