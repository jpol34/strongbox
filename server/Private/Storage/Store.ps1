# The database of sync protocol 2. docs/SYNC-API.md says what it holds and why.

$script:StrongboxSyncSchema = '1'

# The current envelope of an item stands in items and in history. room counts it once.
$script:StrongboxSyncTables = @'
CREATE TABLE meta (name TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE items (
    item_id TEXT PRIMARY KEY, revision INTEGER NOT NULL CHECK (revision > 0), key_epoch INTEGER NOT NULL, key_hash TEXT NOT NULL,
    nonce TEXT NOT NULL, tag TEXT NOT NULL, signature TEXT NOT NULL, device_id TEXT NOT NULL,
    updated_at TEXT NOT NULL, bytes INTEGER NOT NULL, ciphertext TEXT NOT NULL
);
CREATE TABLE history (
    entry INTEGER PRIMARY KEY AUTOINCREMENT,
    item_id TEXT NOT NULL, revision INTEGER NOT NULL, key_epoch INTEGER NOT NULL, key_hash TEXT NOT NULL,
    nonce TEXT NOT NULL, tag TEXT NOT NULL, signature TEXT NOT NULL, device_id TEXT NOT NULL,
    updated_at TEXT NOT NULL, bytes INTEGER NOT NULL, ciphertext TEXT NOT NULL
);
CREATE INDEX history_of_item ON history (item_id, entry);
CREATE UNIQUE INDEX one_use_of_a_revision ON history (item_id, revision) WHERE revision > 0;
CREATE TABLE conflicts (
    item_id TEXT NOT NULL, revision INTEGER NOT NULL CHECK (revision = 0), key_epoch INTEGER NOT NULL, key_hash TEXT NOT NULL,
    nonce TEXT NOT NULL, tag TEXT NOT NULL, signature TEXT NOT NULL, device_id TEXT NOT NULL,
    updated_at TEXT NOT NULL, bytes INTEGER NOT NULL, ciphertext TEXT NOT NULL,
    PRIMARY KEY (item_id, device_id)
);
CREATE TABLE room (device_id TEXT PRIMARY KEY, bytes INTEGER NOT NULL, new_items INTEGER NOT NULL);
CREATE TABLE list (
    id INTEGER PRIMARY KEY CHECK (id = 1), list TEXT NOT NULL, signature TEXT NOT NULL,
    list_hash TEXT NOT NULL, version INTEGER NOT NULL
);
CREATE TABLE members (device_id TEXT PRIMARY KEY, token_hash TEXT NOT NULL UNIQUE);
CREATE TABLE stops (
    device_id TEXT NOT NULL, stopped_by TEXT NOT NULL, stopped_at TEXT NOT NULL,
    PRIMARY KEY (device_id, stopped_by)
);
CREATE TABLE invites (invite_id TEXT PRIMARY KEY, device_id TEXT NOT NULL, expires_at TEXT NOT NULL);
CREATE TABLE joins (
    invite_id TEXT PRIMARY KEY, name TEXT NOT NULL, public_key TEXT NOT NULL, signing_key TEXT NOT NULL,
    token_hash TEXT NOT NULL, hmac TEXT NOT NULL, asked_at TEXT NOT NULL
);
CREATE TABLE health (device_id TEXT PRIMARY KEY, report TEXT NOT NULL);
CREATE TABLE failures (
    id INTEGER PRIMARY KEY AUTOINCREMENT, address TEXT NOT NULL UNIQUE, first_at TEXT NOT NULL, count INTEGER NOT NULL
);
'@

function Initialize-StrongboxSyncStore {
    <#
    .SYNOPSIS
        Creates the tables in a new database, and refuses one that this server does not know.
    #>
    param([Parameter(Mandatory)][string] $DbPath)
    Invoke-StrongboxSyncTransaction -DbPath $DbPath -Do {
        param($Connection)
        $tables = @(Invoke-SqliteQuery -SQLiteConnection $Connection -Query "SELECT name FROM sqlite_master WHERE type = 'table'")
        if ($tables.Count -eq 0) {
            Invoke-SqliteQuery -SQLiteConnection $Connection -Query $script:StrongboxSyncTables
            Invoke-SqliteQuery -SQLiteConnection $Connection -Query "INSERT INTO meta (name, value) VALUES ('schema', @schema)" `
                -SqlParameters @{ schema = $script:StrongboxSyncSchema }
            return
        }
        $schema = if ($tables.name -ccontains 'meta') {
            (Invoke-SqliteQuery -SQLiteConnection $Connection -Query "SELECT value FROM meta WHERE name = 'schema'").value
        }
        if ($schema -cne $script:StrongboxSyncSchema) {
            throw "The database '$DbPath' has the schema '$schema'. This server knows only '$($script:StrongboxSyncSchema)'."
        }
    }
    # Readers go on while a request writes.
    Invoke-SqliteQuery -DataSource $DbPath -Query 'PRAGMA journal_mode = WAL' | Out-Null
}

function Invoke-StrongboxSyncTransaction {
    <#
    .SYNOPSIS
        Runs a block with an open connection as one transaction, and returns what the block returns.
    .DESCRIPTION
        The write lock is taken before the block reads anything, so what it read still holds when it
        writes. With -ReadOnly the block sees one state of the database and takes no lock. When the
        block throws, nothing of it is stored. A database that stays busy throws StrongboxSyncBusy.
    #>
    param(
        [Parameter(Mandatory)][string] $DbPath,
        [Parameter(Mandatory)][scriptblock] $Do,
        [switch] $ReadOnly
    )
    $ErrorActionPreference = 'Stop'
    $connection = $null
    try {
        $connection = New-SQLiteConnection -DataSource $DbPath
        # An answer says that the request is stored, so a commit has to reach the disk.
        Invoke-SqliteQuery -SQLiteConnection $connection -Query 'PRAGMA synchronous = FULL'
        Invoke-SqliteQuery -SQLiteConnection $connection -Query ($ReadOnly ? 'BEGIN' : 'BEGIN IMMEDIATE')
        $result = & $Do $connection
        Invoke-SqliteQuery -SQLiteConnection $connection -Query 'COMMIT'
        $result
    } catch {
        if ($_.Exception.Message -notlike '*database is locked*') { throw }
        throw [System.Management.Automation.ErrorRecord]::new(
            [System.TimeoutException]::new('The database stayed busy.', $_.Exception),
            'StrongboxSyncBusy', [System.Management.Automation.ErrorCategory]::ResourceBusy, $null)
    } finally {
        # Closing takes back a transaction that was not committed.
        if ($connection) { $connection.Close() }
    }
}

function ConvertTo-StrongboxSyncTime {
    # Times in this form sort as text.
    param([Parameter(Mandatory)][datetime] $Time)
    $Time.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
}
