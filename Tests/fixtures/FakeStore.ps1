# Stands in for SecretManagement and SecretStore inside a copy of the module. Its functions hide the
# cmdlets, so no real vault is reached. The store is one JSON file with a hash, written in place, in
# the folder FAKE_STORE names. Files in FAKE_STORE_ORDERS make the next call fail in a chosen way.

function Get-StrongboxStoreFolder { $env:FAKE_STORE }

function Get-SecretVault { if (-not (Test-FakeOrder 'no-vault')) { [pscustomobject]@{ Name = 'Strongbox' } } }

function Test-FakeOrder([string] $Name, [switch] $Once) {
    $path = Join-Path $env:FAKE_STORE_ORDERS $Name
    $given = [System.IO.File]::Exists($path)
    if ($given -and $Once) { [System.IO.File]::Delete($path) }
    $given
}

function Stop-FakeProcess {
    [System.Diagnostics.Process]::GetCurrentProcess().Kill()
    Start-Sleep -Seconds 60
}

function Write-FakeTrace([string] $Call) {
    # What anyone on the machine could see of this process.
    $seen = @{
        call        = $Call
        process     = $PID
        arguments   = [Environment]::GetCommandLineArgs()
        environment = @([Environment]::GetEnvironmentVariables().GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })
    }
    [System.IO.File]::AppendAllText((Join-Path $env:FAKE_STORE_ORDERS 'trace'), (ConvertTo-Json $seen -Compress) + "`n")
}

function Get-FakeHash([string] $Text) {
    [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text)))
}

function Read-FakeStore {
    $path = Join-Path $env:FAKE_STORE 'storefile'
    if (-not [System.IO.File]::Exists($path)) { Write-FakeStore @{} }
    $hash, $text = [System.IO.File]::ReadAllText($path) -split "`n", 2
    if ($hash -ne (Get-FakeHash $text)) { throw 'Store file integrity check failed.' }
    [System.IO.File]::ReadAllText((Join-Path $env:FAKE_STORE 'storeaux')) | Out-Null
    ConvertFrom-StrongboxWire $text
}

function Write-FakeStore([hashtable] $Items) {
    $text = ConvertTo-StrongboxWire $Items
    $bytes = [System.Text.Encoding]::UTF8.GetBytes((Get-FakeHash $text) + "`n" + $text)
    [System.IO.File]::WriteAllText((Join-Path $env:FAKE_STORE 'storeaux'), 'key')
    $stream = [System.IO.File]::OpenWrite((Join-Path $env:FAKE_STORE 'storefile'))
    try {
        if (Test-FakeOrder 'die-in-write' -Once) {
            $stream.Write($bytes, 0, 70)
            $stream.Flush($true)
            Stop-FakeProcess
        }
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.SetLength($bytes.Length)
    } finally {
        $stream.Dispose()
    }
}

function Set-Secret {
    [CmdletBinding()] param($Name, $Secret, $Vault)
    Write-FakeTrace 'set'
    if (Test-FakeOrder 'refuse-value') { throw 'The store refused the value.' }
    $items = Read-FakeStore
    if (Test-FakeOrder 'spoil-value' -Once) { $Secret = "$Secret?" }
    if (Test-FakeOrder 'spoil-value-always') { $Secret = 'spoiled' }
    $items[$Name] = @{ value = $Secret; metadata = @{} }
    Write-FakeStore $items
}

function Set-SecretInfo {
    [CmdletBinding()] param($Name, $Vault, $Metadata)
    if (Test-FakeOrder 'die-before-note' -Once) { Stop-FakeProcess }
    if (Test-FakeOrder 'two-notes-only') {
        $script:FakeNotes++
        if ($script:FakeNotes -gt 2) { throw 'cannot write metadata' }
    }
    $items = Read-FakeStore
    $items[$Name].metadata = $Metadata
    Write-FakeStore $items
}

function Get-SecretInfo {
    [CmdletBinding()] param($Name, $Vault)
    $items = Read-FakeStore
    foreach ($key in $items.Keys) { if ($key -like $Name) { [pscustomobject]@{ Name = $key; Metadata = $items[$key].metadata } } }
}

function Get-Secret {
    [CmdletBinding()] param($Name, $Vault, [switch] $AsPlainText)
    Write-FakeTrace 'get'
    (Read-FakeStore)[$Name].value
}

function Remove-Secret {
    [CmdletBinding()] param($Name, $Vault)
    $items = Read-FakeStore
    if (-not $items.ContainsKey($Name)) { throw 'Secret not found' }
    $items.Remove($Name)
    Write-FakeStore $items
}
