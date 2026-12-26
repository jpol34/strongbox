function New-StrongboxAgeKey {
    # Returns a new private key of age's default type, which comes and goes in memory only.
    $made = Invoke-StrongboxTool -Tool age-keygen -Arguments @()
    $key = @($script:StrongboxValueUtf8.GetString($made.Output).Split("`n").Trim() -cmatch '\AAGE-SECRET-KEY-')
    if ($made.ExitCode -ne 0 -or $key.Count -ne 1) {
        throw (New-StrongboxError -Id 'StrongboxKeyFailed' -Message "No key was made: age-keygen ended with exit code $($made.ExitCode) and $($key.Count) keys.")
    }
    $key[0]
}

function Wait-StrongboxKeySaved {
    # Hidden, because someone may paste the key here by mistake.
    $typed = Read-Host -Prompt 'Press Enter once it is saved, or type stop' -AsSecureString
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
    $entry = "strongbox-recovery-$([datetime]::Now.ToString('yyyy-MM-dd-HHmm', [cultureinfo]::InvariantCulture))"
    $unchanged = "$($null -ne $before ? 'The backup keys from before stay in use.' : 'No backup can be made yet.') If you saved an entry '$entry', delete it: no backup uses that key."

    $check = New-StrongboxAgeKey
    $key = New-StrongboxAgeKey
    $recipient = Get-StrongboxRecipient -Key $key
    $done = $false
    try {
        Set-StrongboxClipboard -Value $key
        if ($older) { Write-Host 'The backups made so far open only with the older recovery key. Keep its entry, and save this key as a new one.' }
        Write-Host @"

Step 1 of 2: save the key

A new recovery key is on the clipboard. If this PC is lost, it is the only thing that opens your backups. It is not
shown here and not kept on this PC.

In Google Password Manager (passwords.google.com), add a new entry:
  Site      any address you will recognise, such as strongbox.local
  Username  $entry
  Password  paste the key
Save the entry. Keep this window open until the last step: closing it leaves the key on the clipboard.

"@
        if ((Wait-StrongboxKeySaved).Trim() -eq 'stop') {
            throw (New-StrongboxError -Id 'StrongboxKeyNotSaved' -Category OperationStopped -Message "Stopped. Nothing was written. $unchanged")
        }
        if (-not (Clear-StrongboxClipboardKey -Key $key)) {
            throw (New-StrongboxError -Id 'StrongboxClipboardFailed' -Category ResourceUnavailable -Message "Nothing was written: the key could not be taken off the clipboard, so pasting it would not show that it is saved. $unchanged")
        }

        Write-Host @"

Step 2 of 2: prove that it is saved

The key is off the clipboard now, and backups do not use it yet. Reload the Password Manager page, open the entry
'$entry', copy its password and paste it here. It stays hidden.

This command cannot see where a paste comes from. Take it from the saved entry and from nowhere else: that is the only
proof that the key is really there. If the entry is not there, type stop and start again.

"@
        while ($true) {
            $pasted = Read-StrongboxRecoveryKey
            if ($pasted.Trim() -eq 'stop') {
                throw (New-StrongboxError -Id 'StrongboxKeyNotSaved' -Category OperationStopped -Message "Stopped. Nothing was written. $unchanged")
            }
            $public = $null
            try { $public = Get-StrongboxRecipient -Key $pasted } catch { if ($_.FullyQualifiedErrorId -notlike 'StrongboxKeyRefused*') { throw } }
            if ($public -ceq $recipient) { break }
            Write-Host "That is not the key this command made, and nothing was written. Copy the password of '$entry' and paste it again, or type stop."
        }

        $lock = Enter-StrongboxLock -StoreHome $storeHome
        try {
            $now = Read-StrongboxFile -Path $path
            if (($null -eq $now) -ne ($null -eq $before) -or ($null -ne $now -and -not [Linq.Enumerable]::SequenceEqual([byte[]]$now, [byte[]]$before))) {
                throw (New-StrongboxError -Id 'StrongboxKeysExist' -Category ResourceExists -Message "Nothing was written: the backup keys on this PC were changed while this command ran, and those stay in use. If you saved an entry '$entry', delete it: no backup uses that key.")
            }
            try {
                Write-StrongboxFile -Path $path -Bytes (ConvertTo-StrongboxBackupKeyBytes -CheckKey $check -RecoveryRecipient $recipient)
            } catch {
                throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Message "Nothing was written: '$path' could not be written or replaced ($($_.Exception.GetBaseException().GetType().Name)). $unchanged")
            }
            $kept = Read-StrongboxBackupKeys
            if ($kept.CheckKey -cne $check -or $kept.RecoveryRecipient -cne $recipient) {
                throw (New-StrongboxError -Id 'StrongboxKeysDamaged' -Category InvalidData -Message "The backup keys were written to '$path', and something else was read back. Run this again with -Replace.")
            }
        } finally { Exit-StrongboxLock -Lock $lock }
        $done = $true
    } finally {
        # Runs after Ctrl+C too.
        $cleared = Clear-StrongboxClipboardKey -Key $key
        if (-not $cleared) { [Console]::Error.WriteLine('Strongbox: the clipboard could not be cleared, so it may still hold the recovery key. Copy something else now.') }
        if ($done) {
            Write-Host "`nDone. The key you saved is the right one, and backups made from now on open with it."
            if ($cleared) { Write-Host 'It is no longer on the clipboard.' }
            Write-Host "Your browser's own copy may be in Windows' clipboard history. Press Win+V, and delete it there if you see it."
            if ($older) { Write-Host 'Backups made before now still need the older recovery key. Do not delete its entry.' }
        }
    }
}
