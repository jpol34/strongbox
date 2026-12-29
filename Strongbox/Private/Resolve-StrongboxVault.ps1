$script:StrongboxVaultName = 'Strongbox'

function Assert-StrongboxVault {
    <#
    .SYNOPSIS
        Throws a setup-hint error if the Strongbox vault isn't registered yet, and opens one that has a password.
    #>
    $vault = Get-SecretVault -Name $script:StrongboxVaultName -ErrorAction SilentlyContinue
    if (-not $vault) {
        throw "Strongbox vault not registered. Run Register-StrongboxVault.ps1 (or Install-StrongboxPrerequisites.ps1) from this repo first."
    }
    Open-StrongboxVault
}

function Open-StrongboxVault {
    <#
    .SYNOPSIS
        Opens a vault that has a password with the one this device keeps, and does nothing for one without.
    .DESCRIPTION
        Never prompts. SecretStore gives one error text for a refused password and for a damaged file.
        Its error gets through only when the password is proven right, so that a repair can follow.
        In every other case the error is StrongboxVaultLocked, which starts no repair.
    #>
    $ErrorActionPreference = 'Stop'
    if (-not (Test-StrongboxStoreNeedsPassword)) { return }
    if (Test-StrongboxStoreOpen) { return }

    $password = Read-StrongboxVaultPassword
    try {
        Unlock-StrongboxStore -Password $password
    } catch {
        $problem = $_
        $copy = try { Read-StrongboxStoreCopy } catch { $null }
        if ($copy -and (Test-StrongboxPasswordProven -Copy $copy -Password $password)) { throw $problem }
        throw (New-StrongboxLockedError 'The password this device keeps was refused, or the files of the store are damaged or gone.')
    }
}

function New-StrongboxLockedError([string] $Why) {
    # Callers take these three words for an absent secret, so no reason may bring them in. For the same
    # cause the error has no inner exception.
    if ($Why -match 'not found|missing|unreadable') { $Why = 'The password this device keeps cannot be used.' }
    New-StrongboxError -Id 'StrongboxVaultLocked' -Category AuthenticationError -Message "The Strongbox vault has a password and did not open. $Why No file of the store was changed."
}

function Read-StrongboxVaultPassword {
    $ErrorActionPreference = 'Stop'
    try { $bytes = Read-StrongboxLocalSecret -Name vault-password }
    catch { throw (New-StrongboxLockedError $_.Exception.Message) }
    if (-not $bytes) { throw (New-StrongboxLockedError 'This device keeps no password for it.') }
    ConvertTo-StrongboxPassword ([System.Text.Encoding]::UTF8.GetString($bytes))
}

function ConvertTo-StrongboxPassword([string] $Text) {
    $password = [securestring]::new()
    foreach ($letter in $Text.ToCharArray()) { $password.AppendChar($letter) }
    $password.MakeReadOnly()
    $password
}

function Get-StrongboxNewVaultPassword {
    <#
    .SYNOPSIS
        Returns the password for a new store and keeps it sealed, or returns nothing where a store gets none.
    .DESCRIPTION
        One that is kept already is used again, because older files of the store may need it.
    #>
    $ErrorActionPreference = 'Stop'
    if ($IsWindows) { return }
    $sealing = Get-StrongboxSealing
    if ($sealing.State -eq 'none') { return }
    if ($sealing.State -ne 'works') { throw "No vault was made, because this device cannot seal its password now. $($sealing.Why)" }
    if (-not (Read-StrongboxLocalSecret -Name vault-password)) {
        Save-StrongboxLocalSecret -Name vault-password -Bytes ([System.Text.Encoding]::UTF8.GetBytes((New-StrongboxRandomString -Length 48)))
    }
    Read-StrongboxVaultPassword
}

function Test-StrongboxStoreExists {
    # Settings alone are what a registration leaves that was stopped before it made the store.
    $folder = Get-StrongboxStoreFolder
    [System.IO.File]::Exists((Join-Path $folder 'storefile')) -or
    [System.IO.File]::Exists((Join-Path $folder $script:StrongboxStoreCopyName))
}

function Test-StrongboxStoreNeedsPassword {
    # Opens and makes nothing. When it cannot tell, the answer is yes, which starts no repair.
    $ErrorActionPreference = 'Stop'
    if ($IsWindows) { return $false }
    if (-not [System.IO.File]::Exists((Join-Path (Get-StrongboxStoreFolder) 'storeconfig'))) {
        # Without its settings SecretStore would make a new store and ask a person for a password.
        return @(Get-StrongboxLocalSecretForm | Where-Object {
                [System.IO.File]::Exists((Get-StrongboxLocalPath -Item "local/vault-password.$_")) }).Count -gt 0
    }
    Import-Module Microsoft.PowerShell.SecretStore
    # SecretStore has no public way to read this without opening the store.
    $property = [Microsoft.PowerShell.SecretStore.LocalSecretStore].GetProperty('PasswordRequired', [System.Reflection.BindingFlags]'NonPublic, Public, Static')
    if (-not $property) { return $true }
    "$($property.GetValue($null))" -ne 'NotRequired'
}

function Test-StrongboxStoreOpen {
    # Whether this process has the store open for good. A password with a time limit can run out during
    # a call, so such a store is opened anew. GetInstance without a cmdlet never prompts.
    if (-not [System.IO.File]::Exists((Join-Path (Get-StrongboxStoreFolder) 'storeconfig'))) { return $false }
    try { [Microsoft.PowerShell.SecretStore.LocalSecretStore]::GetInstance().Configuration.PasswordTimeout -lt 0 } catch { $false }
}

function Unlock-StrongboxStore {
    param([Parameter(Mandatory)][securestring] $Password)
    $ErrorActionPreference = 'Stop'
    # SecretStore would make new files under this password in place of ones that are gone.
    foreach ($file in 'storeconfig', 'storefile') {
        if (-not [System.IO.File]::Exists((Join-Path (Get-StrongboxStoreFolder) $file))) { throw "The secret store has no $file." }
    }
    Unlock-SecretStore -Password $Password
}

function Test-StrongboxRepairAllowed {
    # Whether the last good copy may take the place of the store's files.
    param([Parameter(Mandatory)][hashtable] $Copy)
    $ErrorActionPreference = 'Stop'
    if (-not (Test-StrongboxStoreNeedsPassword)) { return $true }
    Test-StrongboxPasswordProven -Copy $Copy -Password (Read-StrongboxVaultPassword)
}

function Test-StrongboxPasswordProven {
    # The password is proven right when it opens the last good copy and nobody can have changed it since:
    # SecretStore writes its settings file whenever the password changes, and at no save.
    param([Parameter(Mandatory)][hashtable] $Copy, [Parameter(Mandatory)][securestring] $Password)
    $ErrorActionPreference = 'Stop'
    $folder = Get-StrongboxStoreFolder
    $settings = Join-Path $folder 'storeconfig'
    if (-not [System.IO.File]::Exists($settings)) { return $false }
    if ([System.IO.File]::GetLastWriteTimeUtc($settings) -gt [System.IO.File]::GetLastWriteTimeUtc((Join-Path $folder $script:StrongboxStoreCopyName))) { return $false }
    Test-StrongboxCopyPassword -Copy $Copy -Password $Password
}

# The fixed salt of SecretStore 1.0.6.
$script:StrongboxStoreSalt = [Convert]::FromHexString('9A923ACC077CED84F85F9EF36CEBA367945FCDBE6DB8745C9B0C0663005B36FA')

function Test-StrongboxCopyPassword {
    # Checks the password as SecretStore 1.0.6 does. Its store file starts with the length of a hash and
    # an HMAC-SHA256 over the rest, whose key comes from the password. No secret is decrypted.
    param([Parameter(Mandatory)][hashtable] $Copy, [Parameter(Mandatory)][securestring] $Password)
    $ErrorActionPreference = 'Stop'
    [byte[]] $file = $Copy.storefile
    if ($file.Length -le 36 -or [System.BitConverter]::ToInt32($file, 0) -ne 32) { return $false }
    $letters = [System.Text.Encoding]::Unicode.GetBytes([System.Net.NetworkCredential]::new('', $Password).Password)
    $key = [System.Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2(
        $letters, $script:StrongboxStoreSalt, 1000, [System.Security.Cryptography.HashAlgorithmName]::SHA1, 64)
    $hmac = [System.Security.Cryptography.HMACSHA256]::new([byte[]]$key)
    try { $hash = $hmac.ComputeHash($file, 36, $file.Length - 36) } finally { $hmac.Dispose() }
    [Convert]::ToHexString($hash) -ceq [Convert]::ToHexString($file, 4, 32)
}
