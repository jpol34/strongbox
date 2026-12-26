function New-StrongboxAgeKey {
    # Returns a new private key of age's default type, which comes and goes in memory only.
    $made = Invoke-StrongboxTool -Tool age-keygen -Arguments @()
    $key = @($script:StrongboxValueUtf8.GetString($made.Output).Split("`n").Trim() -cmatch '\AAGE-SECRET-KEY-')
    if ($made.ExitCode -ne 0 -or $key.Count -ne 1) {
        throw (New-StrongboxError -Id 'StrongboxKeyFailed' -Message "No key was made: age-keygen ended with exit code $($made.ExitCode) and $($key.Count) keys.")
    }
    $key[0]
}

function Read-StrongboxStepAnswer {
    # Hidden, because someone may paste the key here by mistake.
    param([Parameter(Mandatory)][string] $Prompt)
    $typed = Read-Host -Prompt $Prompt -AsSecureString
    [Net.NetworkCredential]::new('', $typed).Password
}

function Clear-StrongboxClipboardKey {
    # Returns true once the clipboard has been read and does not hold the key. Anything else on it stays.
    param([Parameter(Mandatory)][string] $Key)
    for ($i = 0; $i -lt 20; $i++) {
        try {
            if ("$(Get-StrongboxClipboard)".Trim() -cne $Key) { return $true }
            Set-StrongboxClipboard -Value ''
            if ("$(Get-StrongboxClipboard)".Trim() -cne $Key) { return $true }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    $false
}

function Get-StrongboxRecoveryEntryName {
    # Made from the public key, so that no two keys share a name and the name of the key in use can be told from its file.
    param([Parameter(Mandatory)][string] $Recipient)
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($script:StrongboxUtf8.GetBytes($Recipient)))
    "strongbox-recovery-$($hash.Substring(0, 8).ToLowerInvariant())"
}

function Test-StrongboxSameBytes {
    # Null stands for a file that does not exist.
    param([AllowNull()][AllowEmptyCollection()][byte[]] $First, [AllowNull()][AllowEmptyCollection()][byte[]] $Second)
    if ($null -eq $First -or $null -eq $Second) { return $null -eq $First -and $null -eq $Second }
    [Linq.Enumerable]::SequenceEqual($First, $Second)
}

function New-StrongboxRecoveryKey {
    <#
    .SYNOPSIS
        Makes the recovery key, which opens the backups when this PC is gone, and has you save it and prove that it is saved.
    .DESCRIPTION
        For a person at a terminal only. The key goes to the clipboard, outside its history, to be saved in Google Password
        Manager, and is then taken off the clipboard. Pasting the saved key back sets the backups up. The key itself is
        never written, printed or kept here.
    .PARAMETER Replace
        Make new keys although this PC has some. Backups made before then still need the older recovery key.
    #>
    [CmdletBinding()]
    param([switch] $Replace)
    $ErrorActionPreference = 'Stop'
    if (-not (Test-StrongboxInteractive)) {
        throw (New-StrongboxError -Id 'StrongboxKeyRefused' -Category PermissionDenied -Message "No key was made: only a person at a terminal can make the recovery key, and nobody is at one. Git Bash's own window does not count as a terminal: use PowerShell or Windows Terminal.")
    }
    if ($env:CLAUDECODE -eq '1') {
        throw (New-StrongboxError -Id 'StrongboxKeyRefused' -Category PermissionDenied -Message 'No key was made: this terminal was started by Claude Code, and only a person can make the recovery key. Open a terminal yourself and run it there.')
    }

    $storeHome = Get-StrongboxHome
    $path = [IO.Path]::Combine($storeHome, 'backup-keys.json')
    if (-not [IO.Directory]::Exists([IO.Path]::Combine($storeHome, 'store'))) { throw (New-StrongboxStoreAbsentError -StoreHome $storeHome) }
    if (-not $Replace -and [IO.Path]::Exists($path)) {
        throw (New-StrongboxError -Id 'StrongboxKeysExist' -Category ResourceExists -Message 'No key was made: this PC has backup keys already, and they stay in use. -Replace makes new ones, and backups made before then still need the older key.')
    }
    # Null when there are none. Compared before the write, so that keys another run made meanwhile are not lost.
    $before = Read-StrongboxFile -Path $path
    $backups = [IO.Path]::Combine($storeHome, 'backups')
    $older = $null -ne $before -or ([IO.Directory]::Exists($backups) -and [IO.Directory]::GetFiles($backups, '*.age').Length)
    $check = New-StrongboxAgeKey
    $key = New-StrongboxAgeKey
    $recipient = Get-StrongboxRecipient -Key $key
    $entry = Get-StrongboxRecoveryEntryName -Recipient $recipient
    $oldEntry = $null
    if ($null -ne $before) { try { $oldEntry = Get-StrongboxRecoveryEntryName -Recipient (Read-StrongboxBackupKeys).RecoveryRecipient } catch { } }
    $keepOld = 'Keep any other strongbox-recovery entry you have: older backups may need its key.'
    if ($oldEntry) { $keepOld = "Keep the entry '$oldEntry' too: the backups made with its key open with no other key. $keepOld" }
    # True only while backup-keys.json cannot hold this run's key. After a write that may have worked, $keepAll is said.
    $unused = "If you saved the entry '$entry', delete it: no backup uses its key."
    $keepAll = "Delete no entry. Keep the entry '$entry'. $keepOld Then run this command again with -Replace."
    $done = $false
    try {
        if ($older) { Write-Host $keepOld }
        Write-Host @"

This makes the key that opens your backups if this PC is lost. You save it in Google Password Manager. It is not
shown here and not kept on this PC.

Step 1 of 3: prepare the entry
  1. Open passwords.google.com and add a new password.
  2. As the site, type strongbox.local
  3. As the username, type or copy $entry
  4. Leave the password empty and the form open.

"@
        if ((Read-StrongboxStepAnswer -Prompt 'Press Enter to copy the key, or type stop').Trim() -eq 'stop') {
            throw (New-StrongboxError -Id 'StrongboxKeyNotSaved' -Category OperationStopped -Message 'Stopped. Your backup setup has not changed. Close the form without saving it.')
        }

        try {
            Set-StrongboxClipboard -Value $key -MarksRequired
        } catch {
            throw (New-StrongboxError -Id 'StrongboxClipboardFailed' -Category ResourceUnavailable -Message "$($_.Exception.Message) Your backup setup has not changed. Close the form without saving it, and run this command again.")
        }
        Write-Host @"

Step 2 of 3: save the key
  1. The key is on the clipboard now. Paste it into the password field.
  2. Save the entry.

Until it is saved, copy nothing else and keep this window open. If something else gets pasted, type stop and run this
command again.

"@
        if ((Read-StrongboxStepAnswer -Prompt 'Press Enter once it is saved, or type stop').Trim() -eq 'stop') {
            throw (New-StrongboxError -Id 'StrongboxKeyNotSaved' -Category OperationStopped -Message "Stopped. Your backup setup has not changed. $unused")
        }
        if (-not (Clear-StrongboxClipboardKey -Key $key)) {
            throw (New-StrongboxError -Id 'StrongboxClipboardFailed' -Category ResourceUnavailable -Message "Nothing was written: the key could not be taken off the clipboard, so pasting it would not show that it is saved. $unused Then run this command again.")
        }

        Write-Host @"

Step 3 of 3: check that it is saved
  1. Reload the Password Manager page.
  2. Open the entry $entry
  3. Copy its password.
  4. Paste it here and press Enter. It stays hidden.

Copy it from the saved entry only: this command cannot see where a paste comes from. If the entry is missing, type stop
and run this command again.

"@
        while ($true) {
            $pasted = Read-StrongboxRecoveryKey
            if ($pasted.Trim() -eq 'stop') {
                throw (New-StrongboxError -Id 'StrongboxKeyNotSaved' -Category OperationStopped -Message "Stopped. Your backup setup has not changed. $unused")
            }
            $public = $null
            try { $public = Get-StrongboxRecipient -Key $pasted } catch { if ($_.FullyQualifiedErrorId -notlike 'StrongboxKeyRefused*') { throw } }
            if ($public -ceq $recipient) { break }
            Write-Host "That is not the new key. Copy the password of '$entry' and paste it again. If that fails too, type stop and run this command again."
        }

        $lock = Enter-StrongboxLock -StoreHome $storeHome
        try {
            try {
                $now = Read-StrongboxFile -Path $path
            } catch {
                throw (New-StrongboxError -Id 'StrongboxKeysBlocked' -Category ResourceBusy -Message "Nothing was written: '$path' cannot be opened, perhaps because another program is using it ($($_.Exception.GetBaseException().GetType().Name)). $unused Close that program, then run this command again.")
            }
            if (-not (Test-StrongboxSameBytes $now $before)) {
                throw (New-StrongboxError -Id 'StrongboxKeysExist' -Category ResourceExists -Message "Nothing was written: the backup keys on this PC were changed while this command ran, and those stay in use. $unused")
            }
            try {
                Write-StrongboxFile -Path $path -Bytes (ConvertTo-StrongboxBackupKeyBytes -CheckKey $check -RecoveryRecipient $recipient)
            } catch {
                $fault = $_.Exception.GetBaseException().GetType().Name
                $same = $false
                try { $same = Test-StrongboxSameBytes (Read-StrongboxFile -Path $path) $before } catch { }
                $message = $same ? "Nothing was written: '$path' could not be written or replaced ($fault). $unused" : "Writing '$path' failed ($fault), and it may hold the new backup keys all the same. $keepAll"
                throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Message $message)
            }
            try {
                $kept = Read-StrongboxBackupKeys
            } catch {
                if ($_.FullyQualifiedErrorId -like 'StrongboxKeysBlocked*') {
                    throw (New-StrongboxError -Id 'StrongboxKeysBlocked' -Category ResourceBusy -Message "The new backup keys were written to '$path', and could not be checked, perhaps because another program is using the file. $keepAll")
                }
                $kept = $null
            }
            if ($kept.CheckKey -cne $check -or $kept.RecoveryRecipient -cne $recipient) {
                throw (New-StrongboxError -Id 'StrongboxKeysDamaged' -Category InvalidData -Message "The new backup keys were written to '$path', and something else was read back. $keepAll")
            }
        } finally { Exit-StrongboxLock -Lock $lock }
        $done = $true
    } finally {
        # Runs after Ctrl+C too.
        $cleared = Clear-StrongboxClipboardKey -Key $key
        if (-not $cleared) { [Console]::Error.WriteLine('Strongbox: the clipboard could not be cleared, so it may still hold the recovery key. Copy something else now.') }
        if ($done) {
            Write-Host "`nDone. Keep the entry '$entry': its key opens every backup made from now on."
            Write-Host $keepOld
            if ($cleared) { Write-Host 'The key is no longer on the clipboard.' }
            Write-Host "Your browser's copy may be in Windows' clipboard history. Press Win+V, and delete it there if you see it."
        }
    }
}
