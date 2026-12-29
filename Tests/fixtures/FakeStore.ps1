# Stands in for SecretManagement and SecretStore inside a copy of the module. Its functions hide the
# cmdlets, so no real vault is reached. The store is a JSON file with a hash and a file with a random
# key that the hash depends on, both written in place, in the folder FAKE_STORE names. Files in
# FAKE_STORE_ORDERS make a call fail, or its process die, in a chosen way.

function Get-StrongboxStoreFolder { $env:FAKE_STORE }

$script:RealStoreWait = $script:StrongboxStoreWait
$script:StrongboxStoreWait = [timespan]::FromSeconds(1)
# 'write' or 'read' in a helper process.
$script:FakeRole = [Environment]::GetCommandLineArgs()[-1]

function Test-FakeOrder([string] $Name, [switch] $Once) {
    $path = Join-Path $env:FAKE_STORE_ORDERS $Name
    $given = [System.IO.File]::Exists($path)
    if ($given -and $Once) { [System.IO.File]::Delete($path) }
    $given
}

function Test-FakeOrderFor([string] $Name, [string] $Point) {
    # The order file holds a wildcard for the point.
    $path = Join-Path $env:FAKE_STORE_ORDERS $Name
    [System.IO.File]::Exists($path) -and $Point -like [System.IO.File]::ReadAllText($path).Trim()
}

function Test-FakeDeath([string] $Point) {
    if (Test-FakeOrderFor 'die-at-always' $Point) { return $true }
    if (-not (Test-FakeOrderFor 'die-at' $Point)) { return $false }
    # With this order the first such point is passed.
    if (Test-FakeOrder 'pass-one' -Once) { return $false }
    Test-FakeOrder 'die-at' -Once
}

function Test-FakePassingFailure {
    # The order file holds how many reads still fail.
    $path = Join-Path $env:FAKE_STORE_ORDERS 'failures-left'
    if (-not [System.IO.File]::Exists($path)) { return $false }
    $left = [int][System.IO.File]::ReadAllText($path)
    if ($left -gt 0) { [System.IO.File]::WriteAllText($path, "$($left - 1)") }
    $left -gt 0
}

function Stop-FakeProcess {
    [System.Diagnostics.Process]::GetCurrentProcess().Kill()
    Start-Sleep -Seconds 60
}

function Remove-FakeFile([string] $Name) { [System.IO.File]::Delete((Join-Path $env:FAKE_STORE $Name)) }

$script:RealWriteStoreFile = ${function:Write-StrongboxStoreFile}
function Write-StrongboxStoreFile($Name, $Bytes) {
    if (Test-FakeOrderFor 'fail-file' $Name) { throw [System.IO.IOException]::new('There is no room.') }
    & $script:RealWriteStoreFile -Name $Name -Bytes $Bytes
    if (Test-FakeDeath "file $Name") { Stop-FakeProcess }
}

$script:RealReadStoreCopy = ${function:Read-StrongboxStoreCopy}
function Read-StrongboxStoreCopy {
    # The first step of a helper that opens the store.
    if ($script:FakeRole -eq 'read' -and (Test-FakeOrder 'vanish-before-read' -Once)) { Remove-FakeFile 'storefile' }
    & $script:RealReadStoreCopy
}

$script:RealWriteHelperLine = ${function:Write-StrongboxHelperLine}
function Write-StrongboxHelperLine($Start, $Object) {
    if (Test-FakeDeath "cut $script:FakeRole $Start") {
        $line = "$Start $(ConvertTo-StrongboxWire $Object)"
        [Console]::Out.Write($line.Substring(0, $line.Length - 3))
        [Console]::Out.Flush()
        Stop-FakeProcess
    }
    & $script:RealWriteHelperLine -Start $Start -Object $Object
}

function Get-SecretVault {
    if (Test-FakeDeath "$script:FakeRole open") { Stop-FakeProcess }
    if ($script:FakeRole -eq 'write' -and (Test-FakeOrder 'vanish-before-open' -Once)) { Remove-FakeFile 'storefile' }
    if (-not (Test-FakeOrder 'no-vault')) { [pscustomobject]@{ Name = 'Strongbox' } }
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

# A store with a file storeconfig has a password, on Windows too. Its hash depends on the password. As in
# SecretStore, a process keeps what it read at the unlock and does not see what others write.
$script:FakePassword = ''
$script:FakeHeld = $null
$script:StrongboxOpenWait = [timespan]::FromMilliseconds(300)
function Test-StrongboxStoreNeedsPassword { [System.IO.File]::Exists((Join-Path $env:FAKE_STORE 'storeconfig')) }
function Test-StrongboxStoreUnlocked { [bool]$script:FakePassword }

function Unlock-SecretStore {
    [CmdletBinding()] param([securestring] $Password)
    [System.IO.File]::AppendAllText((Join-Path $env:FAKE_STORE_ORDERS 'unlocks'), "$script:FakeRole`n")
    $script:FakePassword = [System.Net.NetworkCredential]::new('', $Password).Password
    $script:FakeHeld = $null
    try { $script:FakeHeld = ConvertTo-StrongboxWire (Read-FakeStore) } catch { $script:FakePassword = ''; throw }
}

function Reset-SecretStore {
    [CmdletBinding(SupportsShouldProcess)]
    param($Authentication, $Interaction, [securestring] $Password, $PasswordTimeout, [switch] $Force)
    $given = $PSBoundParameters
    $told = foreach ($name in 'Authentication', 'Interaction', 'Password', 'PasswordTimeout', 'Force') {
        if ($given.ContainsKey($name)) { "$name=$($given[$name])" }
    }
    [System.IO.File]::AppendAllText((Join-Path $env:FAKE_STORE_ORDERS 'resets'), "$told`n")
    if (Test-FakeOrder 'stop-in-reset' -Once) {
        foreach ($name in 'storeaux', 'storefile') { [System.IO.File]::WriteAllText((Join-Path $env:FAKE_STORE $name), '') }
        Stop-FakeProcess
    }
    Remove-FakeFile 'storefile'
    if (-not $Password) { return }
    [System.IO.File]::WriteAllText((Join-Path $env:FAKE_STORE 'storeconfig'), 'settings')
    $script:FakePassword = [System.Net.NetworkCredential]::new('', $Password).Password
    Write-FakeStore @{}
}

function Open-StrongboxPlainStore { Read-FakeStore | Out-Null }

# With the order 'seals' a device seals a new password, slowly the first time.
function Get-StrongboxSealing { [pscustomobject]@{ State = (Test-FakeOrder 'seals') ? 'works' : 'none'; Why = '' } }
$script:RealSaveLocalSecret = ${function:Save-StrongboxLocalSecret}
function Save-StrongboxLocalSecret($Name, $Bytes) {
    if (Test-FakeOrder 'slow-seal' -Once) {
        [System.IO.File]::WriteAllText((Join-Path $env:FAKE_STORE_ORDERS 'sealing'), '')
        Start-Sleep -Seconds 6
    }
    & $script:RealSaveLocalSecret -Name $Name -Bytes $Bytes
}

function Test-StrongboxCopyPassword([hashtable] $Copy, [securestring] $Password) {
    $hash, $text = [System.Text.Encoding]::UTF8.GetString($Copy.storefile) -split "`n", 2
    $hash -eq (Get-FakeHash "$([System.Text.Encoding]::UTF8.GetString($Copy.storeaux))$text$([System.Net.NetworkCredential]::new('', $Password).Password)")
}

function Read-FakeStore {
    if ($script:FakePassword -and $script:FakeHeld) { return ConvertFrom-StrongboxWire $script:FakeHeld }
    $path = Join-Path $env:FAKE_STORE 'storefile'
    # As in SecretStore, a missing file leads to a new and empty store with a new key.
    if (-not [System.IO.File]::Exists($path)) { Write-FakeStore @{} }
    try { $hash, $text = [System.IO.File]::ReadAllText($path) -split "`n", 2 }
    catch { throw "Unable to read from local store file with error: $($_.Exception.InnerException.Message)" }
    try { $key = [System.IO.File]::ReadAllText((Join-Path $env:FAKE_STORE 'storeaux')) }
    catch { throw "Unable to read from local key file with error: $($_.Exception.InnerException.Message)" }
    if ((Test-StrongboxStoreNeedsPassword) -and -not $script:FakePassword) {
        throw 'A valid password is required to access the Microsoft.PowerShell.SecretStore vault.'
    }
    if ($hash -ne (Get-FakeHash "$key$text$script:FakePassword") -or (Test-FakePassingFailure)) { throw 'Store file integrity check failed.' }
    $items = ConvertFrom-StrongboxWire $text
    # An error that would go away with an older store file.
    $refusal = Join-Path $env:FAKE_STORE_ORDERS 'refuse-with-outside-item'
    if ($items.ContainsKey('tools.Outside') -and [System.IO.File]::Exists($refusal)) { throw [System.IO.File]::ReadAllText($refusal) }
    $items
}

function Write-FakeStore([hashtable] $Items) {
    $path = Join-Path $env:FAKE_STORE 'storefile'
    $keyPath = Join-Path $env:FAKE_STORE 'storeaux'
    if (-not [System.IO.File]::Exists($path)) { [System.IO.File]::WriteAllText($keyPath, "key-$([guid]::NewGuid())") }
    $text = ConvertTo-StrongboxWire $Items
    $bytes = [System.Text.Encoding]::UTF8.GetBytes((Get-FakeHash "$([System.IO.File]::ReadAllText($keyPath))$text$script:FakePassword") + "`n" + $text)
    $stream = [System.IO.File]::OpenWrite($path)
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
    if ($script:FakePassword) { $script:FakeHeld = $text }
}

function Set-Secret {
    [CmdletBinding()] param($Name, $Secret, $Vault)
    Write-FakeTrace 'set'
    if (Test-FakeDeath 'write set') { Stop-FakeProcess }
    if (Test-FakeOrder 'refuse-value') { throw 'The store refused the value.' }
    $items = Read-FakeStore
    if (Test-FakeOrder 'spoil-value' -Once) { $Secret = 'spoiled' }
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
    if (Test-FakeOrder 'spoil-note-always') { $Metadata.Owner = 'spoiled-note' }
    $items = Read-FakeStore
    $items[$Name].metadata = $Metadata
    Write-FakeStore $items
    if (Test-FakeDeath 'write noted') { Stop-FakeProcess }
}

function Get-SecretInfo {
    [CmdletBinding()] param($Name, $Vault)
    $items = Read-FakeStore
    foreach ($key in $items.Keys) {
        if ($key -notlike $Name) { continue }
        # As in SecretStore, a note that looks like a date comes back as a date.
        [pscustomobject]@{ Name = $key; Metadata = ConvertTo-StrongboxWire $items[$key].metadata | ConvertFrom-Json -AsHashtable }
    }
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
