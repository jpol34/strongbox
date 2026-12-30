# Made-up envelopes, lists and requests for Tests/SyncStorage.Tests.ps1 and the processes it starts.

# The server's wrapper asks for SQLite by its Linux name. On Windows a copy of the system's own SQLite is
# loaded under that name. A loaded library cannot be deleted, so the copy stays in the temp folder.
$noLibrary = $false
if ($IsWindows) {
    $library = Join-Path ([System.IO.Path]::GetTempPath()) 'strongbox-test-sqlite' 'libsqlite3.so.0'
    $original = Join-Path ([Environment]::SystemDirectory) 'winsqlite3.dll'
    if (-not (Test-Path -LiteralPath $library) -and (Test-Path -LiteralPath $original)) {
        [System.IO.Directory]::CreateDirectory((Split-Path $library)) | Out-Null
        Copy-Item -LiteralPath $original -Destination $library
    }
    $noLibrary = -not (Test-Path -LiteralPath $library)
    if (-not $noLibrary) { [System.Runtime.InteropServices.NativeLibrary]::Load($library) | Out-Null }
}

$clock = [datetime]::new(2030, 1, 5, 9, 30, 1, [DateTimeKind]::Utc)
$roomy = @{ RoomBytes = 100000000; RoomItems = 1000 }

function New-Id([int] $Number, [int] $Digits = 32) { $Number.ToString("x$Digits") }
function New-Envelope([int] $Item, [long] $Revision, [string] $Text = 'made-up') {
    [pscustomobject]@{
        itemId = New-Id $Item 64; revision = $Revision; keyEpoch = 1L; keyHash = 'aa' * 32
        nonce = 'QEFCQ0RFRkdISUpL'; tag = 'FSRyNKGRN7tX71lCYDXmCA=='; ciphertext = $Text; signature = 'c2lnbmF0dXJl'
    }
}
function Save-Revision([string] $Db, [int] $Device, [int] $Item, [long] $Revision, [hashtable] $More = @{}) {
    $given = @{ DeviceId = New-Id $Device; Envelope = New-Envelope $Item $Revision; ExpectedRevision = $Revision - 1; Now = $clock } + $roomy
    foreach ($name in $More.Keys) { $given[$name] = $More[$name] }
    Save-StrongboxSyncRevision -DbPath $Db @given
}
function Save-Conflict([string] $Db, [int] $Device, [int] $Item, [string] $Text = 'conflict', [long] $RoomBytes = 100000000) {
    Save-StrongboxSyncConflict -DbPath $Db -DeviceId (New-Id $Device) -Envelope (New-Envelope $Item 0 $Text) -Now $clock -RoomBytes $RoomBytes
}
function New-List([long] $Version, [int[]] $Device, [string] $Hash = (New-Id $Version 64)) {
    @{
        List = [System.Text.Encoding]::UTF8.GetBytes("made-up list $Version $Hash"); Signature = "signature of $Hash"; ListHash = $Hash; Version = $Version
        Members = @(foreach ($one in $Device) { [pscustomobject]@{ deviceId = New-Id $one; tokenHash = New-Id $one 64 } })
    }
}
function New-Join([int] $Invite, [int] $Device) {
    [pscustomobject]@{
        inviteId = New-Id $Invite; name = "device-$Device"; publicKey = "age1madeup$Device"; signingKey = "key-$Device"
        tokenHash = New-Id $Device 64; hmac = 'bb' * 32
    }
}

function New-FullStore([string] $Db) {
    # Something of every kind, so that a request can lose it. Devices 1 to 3 are members.
    Initialize-StrongboxSyncStore -DbPath $Db
    $list = New-List 1 1, 2, 3
    Save-StrongboxSyncFirstList -DbPath $Db @list | Out-Null
    Save-Revision $Db 1 1 1 | Out-Null
    foreach ($device in 1, 2, 3) {
        Save-Conflict $Db $device 1 | Out-Null
        Save-StrongboxSyncReport -DbPath $Db -DeviceId (New-Id $device) -Report ([pscustomobject]@{ deviceId = New-Id $device }) | Out-Null
        Add-StrongboxSyncInvite -DbPath $Db -InviteId (New-Id $device) -DeviceId (New-Id $device) -Now $clock | Out-Null
        Save-StrongboxSyncJoin -DbPath $Db -Join (New-Join $device ($device + 10)) -Now $clock | Out-Null
    }
    Add-StrongboxSyncInvite -DbPath $Db -InviteId (New-Id 4) -DeviceId (New-Id 1) -Now $clock | Out-Null
    foreach ($pair in @(1, 2), @(2, 1), @(3, 1), @(1, 3)) {
        Add-StrongboxSyncStop -DbPath $Db -DeviceId (New-Id $pair[0]) -StoppedBy (New-Id $pair[1]) -Now $clock | Out-Null
    }
    Add-StrongboxSyncFailure -DbPath $Db -Address '192.0.2.1' -Now $clock | Out-Null
}

# Every request that writes, on a full store. The first list is made on an empty one.
$changes = [ordered]@{
    'first list'       = { param($Db) $list = New-List 1 1; Save-StrongboxSyncFirstList -DbPath $Db @list }
    'next list'        = { param($Db) $list = New-List 2 1, 2; Save-StrongboxSyncNextList -DbPath $Db @list -MadeFrom (New-Id 1 64) }
    'revision'         = { param($Db) Save-Revision $Db 1 1 2 @{ AlsoKeep = (New-Envelope 1 0 'one'), (New-Envelope 1 0 'two') } }
    'new item'         = { param($Db) Save-Revision $Db 2 2 1 }
    'kept'             = { param($Db) Add-StrongboxSyncKept -DbPath $Db -DeviceId (New-Id 1) -ItemId (New-Id 1 64) -Envelopes (New-Envelope 1 0), (New-Envelope 1 0) -Now $clock -RoomBytes 100000 }
    # More than SQLite holds in memory, so parts of it are on the disk before the commit.
    'large kept'       = { param($Db) Add-StrongboxSyncKept -DbPath $Db -DeviceId (New-Id 1) -ItemId (New-Id 1 64) -Envelopes (1..50 | ForEach-Object { New-Envelope 1 0 ('x' * 90000) }) -Now $clock -RoomBytes 100000000 }
    'conflict'         = { param($Db) Save-Conflict $Db 1 1 'another conflict' }
    'cleared conflict' = { param($Db) Remove-StrongboxSyncConflict -DbPath $Db -DeviceId (New-Id 1) -ItemId (New-Id 1 64) }
    'stop'             = { param($Db) Add-StrongboxSyncStop -DbPath $Db -DeviceId (New-Id 3) -StoppedBy (New-Id 2) -Now $clock }
    'invite'           = { param($Db) Add-StrongboxSyncInvite -DbPath $Db -InviteId (New-Id 9) -DeviceId (New-Id 1) -Now $clock.AddMinutes(10) }
    'join'             = { param($Db) Save-StrongboxSyncJoin -DbPath $Db -Join (New-Join 4 14) -Now $clock }
    'report'           = { param($Db) Save-StrongboxSyncReport -DbPath $Db -DeviceId (New-Id 1) -Report ([pscustomobject]@{ deviceId = 'new' }) }
    'failure'          = { param($Db) Add-StrongboxSyncFailure -DbPath $Db -Address '192.0.2.1' -Now $clock.AddMinutes(10) }
}

# What device 3 can store while a list removes it, on a full store. Each returns its result.
$lastWrites = [ordered]@{
    'revision' = { param($Db) (Save-Revision $Db 3 1 2 @{ AlsoKeep = @(New-Envelope 1 0 'kept') }).Result }
    'kept'     = { param($Db) (Add-StrongboxSyncKept -DbPath $Db -DeviceId (New-Id 3) -ItemId (New-Id 1 64) -Envelopes (New-Envelope 1 0) -Now $clock -RoomBytes 100000).Result }
    'conflict' = { param($Db) (Save-Conflict $Db 3 7).Result }
    'invite'   = { param($Db) Add-StrongboxSyncInvite -DbPath $Db -InviteId (New-Id 9) -DeviceId (New-Id 3) -Now $clock }
    'report'   = { param($Db) Save-StrongboxSyncReport -DbPath $Db -DeviceId (New-Id 3) -Report ([pscustomobject]@{ deviceId = 'new' }) }
}
function Remove-Device3([string] $Db) { $list = New-List 2 1, 2; (Save-StrongboxSyncNextList -DbPath $Db @list).Result }

function Set-KillPoint([int] $At) {
    # Counts the statements that write, and kills this process in place of number $At.
    & (Get-Module StrongboxSync) {
        param($At)
        $script:killAt = $At
        $script:writes = 0
        if ($script:realQuery) { return }
        $script:realQuery = ${function:Invoke-SqliteQuery}
        function script:Invoke-SqliteQuery {
            param([string] $DataSource, [object] $SQLiteConnection, [string] $Query, [hashtable] $SqlParameters)
            if ($Query -match '^\s*(INSERT|UPDATE|DELETE|COMMIT)') {
                $script:writes++
                if ($script:writes -eq $script:killAt) {
                    [System.Diagnostics.Process]::GetCurrentProcess().Kill()
                    Start-Sleep -Seconds 60
                }
            }
            & $script:realQuery @PSBoundParameters
        }
    } $At
}
function Get-WriteCount { & (Get-Module StrongboxSync) { $script:writes } }

function Wait-Round([string] $Db, [int] $Side, [int] $LateMs = 0) {
    # Two processes meet here before each round, by a file that each makes for the other. One can go on late.
    $script:round++
    [System.IO.File]::WriteAllText("$Db.round-$($script:round)-$Side", '')
    $other = "$Db.round-$($script:round)-$(1 - $Side)"
    while (-not [System.IO.File]::Exists($other)) { }
    $until = [datetime]::UtcNow.AddMilliseconds($LateMs)
    while ([datetime]::UtcNow -lt $until) { }
}
$rounds = 1..15
# What two processes do at once. $Side is 0 or 1.
$races = [ordered]@{
    'revision'    = { param($Db, $Side, $Round) (Save-Revision $Db (1 + $Side) $Round 1).Result }
    'room'        = { param($Db, $Side, $Round) (Add-StrongboxSyncKept -DbPath $Db -DeviceId (New-Id (200 + $Round)) -ItemId (New-Id 99 64) -Envelopes (New-Envelope 99 0) -Now $clock -RoomBytes 700).Result }
    'new items'   = { param($Db, $Side, $Round) (Save-Revision $Db (100 + $Round) (100 + 2 * $Round + $Side) 1 @{ RoomItems = 1 }).Result }
    'first list'  = { param($Db, $Side, $Round) $list = New-List 1 1 (New-Id (1 + $Side) 64); (Save-StrongboxSyncFirstList -DbPath "$Db-empty-$Round" @list).Result }
    'two lists'   = { param($Db, $Side, $Round) $list = New-List (3 - $Side) 1; (Save-StrongboxSyncNextList -DbPath "$Db-two-$Round" @list).Result }
    'one version' = { param($Db, $Side, $Round) $list = New-List 2 1 (('a', 'b')[$Side] * 64); (Save-StrongboxSyncNextList -DbPath "$Db-tie-$Round" @list).Result }
    'made from'   = { param($Db, $Side, $Round) $list = New-List (2 + $Side) 1; (Save-StrongboxSyncNextList -DbPath "$Db-made-$Round" @list -MadeFrom (New-Id 1 64)).Result }
    'stop'        = {
        param($Db, $Side, $Round)
        $list = New-List 2 1, 2
        if ($Side) { (Save-StrongboxSyncNextList -DbPath "$Db-stop-$Round" @list).Result }
        else { Add-StrongboxSyncStop -DbPath "$Db-stop-$Round" -DeviceId (New-Id 2) -StoppedBy (New-Id 3) -Now $clock }
    }
    'first stop'  = { param($Db, $Side, $Round) Add-StrongboxSyncStop -DbPath $Db -DeviceId (New-Id (50 + $Round)) -StoppedBy (New-Id 50) -Now $clock.AddHours($Side) }
    'one invite'  = { param($Db, $Side, $Round) Add-StrongboxSyncInvite -DbPath $Db -InviteId (New-Id (500 + $Round)) -DeviceId (New-Id (300 + 2 * $Round + $Side)) -Now $clock }
    'last invite' = { param($Db, $Side, $Round) Add-StrongboxSyncInvite -DbPath $Db -InviteId (New-Id (600 + 2 * $Round + $Side)) -DeviceId (New-Id (70 + $Round)) -Now $clock }
    'join'        = { param($Db, $Side, $Round) Save-StrongboxSyncJoin -DbPath $Db -Join (New-Join (800 + $Round) (900 + $Side)) -Now $clock }
    'failures'    = { param($Db, $Side, $Round) @(1..8 | ForEach-Object { Add-StrongboxSyncFailure -DbPath $Db -Address "192.0.2.$Round" -Now $clock }) }
}
