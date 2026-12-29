# New-StrongboxLinuxStore also starts this file as a script, in a fresh pwsh with MakeStore.
param([switch] $MakeStore)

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
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    for ($try = 1; ; $try++) {
        $script:StrongboxOpenedStamp = $null
        # Taken first: a file that changes from here on is opened again by the next call.
        $stamp = Get-StrongboxStoreStamp
        try {
            Unlock-StrongboxStore -Password $password
            $script:StrongboxOpenedStamp = $stamp
            return
        } catch {
            $problem = $_
        }
        # On a slow device one try can take all the time.
        if ($try -ge 3 -and $clock.Elapsed -ge $script:StrongboxOpenWait) { break }
        # SecretStore writes in place, so another process can be in the middle of a save.
        Start-Sleep -Milliseconds 100
    }
    $copy = try { Read-StrongboxStoreCopy } catch { $null }
    if ($copy -and (Test-StrongboxPasswordProven -Copy $copy -Password $password)) { throw $problem }
    throw (New-StrongboxLockedError 'The password this device keeps was refused, or the files of the store are damaged or gone.')
}

$script:StrongboxOpenWait = [timespan]::FromSeconds(2)
$script:StrongboxOpenedStamp = $null

function Get-StrongboxStoreStamp {
    # The store file starts with a hash over all the rest. The same content gives the same hash, so the
    # write time tells a file that was changed and changed back.
    # Returns nothing when the file is gone or cannot be opened now.
    try {
        $stream = [System.IO.FileStream]::new((Join-Path (Get-StrongboxStoreFolder) 'storefile'), 'Open', 'Read', 'ReadWrite, Delete')
        try {
            $start = [byte[]]::new(36)
            $count = $stream.Read($start, 0, 36)
            "$([System.IO.File]::GetLastWriteTimeUtc($stream.SafeFileHandle).Ticks) $([Convert]::ToHexString($start, 0, $count))"
        } finally {
            $stream.Dispose()
        }
    } catch [System.IO.IOException], [System.UnauthorizedAccessException] { }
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
        One that is kept already is used again, because older files of the store may need it. The
        caller holds the vault lock, or two callers would each keep one.
    #>
    $ErrorActionPreference = 'Stop'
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
    foreach ($file in 'storefile', $script:StrongboxStoreCopyName) {
        $path = Join-Path $folder $file
        if ([System.IO.File]::Exists($path) -and -not (Test-StrongboxStoppedFile $path)) { return $true }
    }
    $false
}

function Test-StrongboxStoppedFile([string] $Path) {
    # Whether this is an empty file left by a stop while Strongbox made this very store. SecretStore
    # makes its files empty before it writes them.
    $ErrorActionPreference = 'Stop'
    if ([System.IO.Path]::GetFileName($Path) -cnotin $script:StrongboxStoreFiles) { return $false }
    $file = [System.IO.FileInfo]::new($Path)
    if (-not $file.Exists -or $file.LinkTarget -or $file.Length) { return $false }
    $marker = Get-StrongboxLocalPath -Item 'making-store'
    [System.IO.File]::Exists($marker) -and [System.IO.File]::ReadAllText($marker) -ceq (Get-StrongboxStoreFolder)
}

function New-StrongboxLinuxStore {
    <#
    .SYNOPSIS
        Makes the store of a device that has none, and never prompts. Returns 'password' or 'none' for
        what protects it, or 'exists' when there is a store already.
    .DESCRIPTION
        SecretStore keeps the HOME it saw first in a process, and this one may have used it under
        another HOME. So a fresh process, the end of this file, looks for a store and makes it.
    #>
    $ErrorActionPreference = 'Stop'
    $start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')))
    foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $PSCommandPath, '-MakeStore') { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.Environment['NO_COLOR'] = '1'
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $process = [System.Diagnostics.Process]::Start($start)
    $process.StandardInput.Dispose()
    $errors = $process.StandardError.ReadToEndAsync()
    $line = Read-StrongboxHelperLine -Process $process
    $process.StandardOutput.Dispose()
    $process.WaitForExit()
    if (-not $line) { throw "The process that makes the secret store ended with exit code $($process.ExitCode) and without an answer. $($errors.Result.Trim())" }
    if ($line.object.error) { throw $line.object.error }
    $line.object.made
}

function Open-StrongboxPlainStore {
    # Opens a store without a password, and makes its files when there are only settings. GetInstance
    # without a cmdlet never prompts.
    [Microsoft.PowerShell.SecretStore.LocalSecretStore]::GetInstance() | Out-Null
}

function Assert-StrongboxNoStore {
    # Throws for anything a store or its owner may have left. Only settings may be there, and what a
    # stopped making left empty.
    $ErrorActionPreference = 'Stop'
    $folder = Get-StrongboxStoreFolder
    $left = @(if ([System.IO.Directory]::Exists($folder)) {
            [System.IO.Directory]::GetFileSystemEntries($folder) | Where-Object {
                [System.IO.Path]::GetFileName($_) -ne 'storeconfig' -and -not (Test-StrongboxStoppedFile $_)
            }
        })
    $manifest = Get-StrongboxManifestPath
    if ([System.IO.File]::Exists($manifest)) { $left += $manifest }
    if ((Test-StrongboxStoreExists) -or $left) {
        throw "No new secret store was made, because this device seems to have had one: $(Join-StrongboxName $left). Bring that store back, or move these files away."
    }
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
    # Whether this process holds what the store file holds now. SecretStore keeps what it read, and only
    # a new unlock makes it read the file again at once.
    $stamp = Get-StrongboxStoreStamp
    $stamp -and $stamp -ceq $script:StrongboxOpenedStamp -and (Test-StrongboxStoreUnlocked)
}

function Test-StrongboxStoreUnlocked {
    # A password with a time limit can run out during a call, so it does not count. GetInstance without
    # a cmdlet never prompts.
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

if ($MakeStore) {
    # Stands in no function, so that no process can call it that has used SecretStore before: the reset
    # deletes the store under the HOME that SecretStore saw first.
    $ErrorActionPreference = 'Stop'
    if ([Environment]::GetCommandLineArgs()[-1] -cne '-MakeStore' -or 'Microsoft.PowerShell.SecretStore.LocalSecretStore' -as [type]) {
        throw 'A secret store is made in a process of its own only. Run Register-StrongboxVault.ps1.'
    }
    & (Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox.psd1') -PassThru -DisableNameChecking) {
        $reply = try {
            # One lock from the look for a store and a kept password to the end, so that two
            # registrations never make two passwords.
            $made = Invoke-StrongboxLocked -Do {
                if (Test-StrongboxStoreExists) { return 'exists' }
                Assert-StrongboxNoStore
                $password = Get-StrongboxNewVaultPassword
                $settings = $password ? @{ Authentication = 'Password'; Password = $password; PasswordTimeout = -1 } : @{ Authentication = 'None' }

                foreach ($file in $script:StrongboxStoreFiles) {
                    $path = Join-Path (Get-StrongboxStoreFolder) $file
                    if (Test-StrongboxStoppedFile $path) { [System.IO.File]::Delete($path) }
                }
                $marker = Get-StrongboxLocalPath -Item 'making-store'
                [System.IO.File]::WriteAllText($marker, (Get-StrongboxStoreFolder))
                # Set-SecretStoreConfiguration asks a person for a password when there are no settings yet.
                Reset-SecretStore @settings -Interaction None -Force -Confirm:$false -WarningAction SilentlyContinue -ErrorAction Stop | Out-Null
                if ($password) { Open-StrongboxVault } else { Open-StrongboxPlainStore }
                [System.IO.File]::Delete($marker)
                $password ? 'password' : 'none'
            }
            @{ made = $made }
        } catch {
            @{ error = $_.Exception.GetBaseException().Message }
        }
        Write-StrongboxHelperLine -Start REPLY -Object $reply
    }
}
