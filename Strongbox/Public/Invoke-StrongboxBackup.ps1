function Invoke-StrongboxBackup {
    <#
    .SYNOPSIS
        Backs the store up here and on the backup host, and throws when either copy is not good.
    .DESCRIPTION
        Runs by itself after every change. A backup counts as good only after it was opened with the restore-check key and
        compared with the store. When the last good one still holds what the store holds, no new file is made.
        A failure is kept as lastError in backup-state.json, and the backup stays owed until a later run succeeds.
        Waits for another run to end. No backup is ever deleted.
    .PARAMETER Daily
        Also sends the host every backup it lacks, then fetches its newest one, opens it and compares it with the store.
    #>
    [CmdletBinding()]
    param([switch] $Daily)
    $ErrorActionPreference = 'Stop'
    $storeHome = Get-StrongboxHome
    $tried = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $dailyLeft = [bool]$Daily
    do {
        $lock = Enter-StrongboxLock -StoreHome $storeHome -Suffix backup
        try {
            do {
                $fault = $null
                $isDone = $false
                try {
                    # Left by a run that was killed. The lock shows that none is at work.
                    $folder = [IO.Path]::Combine($storeHome, 'backups')
                    if ([IO.Directory]::Exists($folder)) { foreach ($file in [IO.Directory]::GetFiles($folder, 'strongbox-*.age.unchecked*')) { [IO.File]::Delete($file) } }

                    $id = Enter-StrongboxBackupRound -StoreHome $storeHome
                    if ($id) { $null = $tried.Add($id) }
                    if (Invoke-StrongboxBackupRound -StoreHome $storeHome -Daily:$dailyLeft) {
                        $dailyLeft = $false
                        Set-StrongboxBackupState -StoreHome $storeHome -Change @{ lastError = $null }
                        $isDone = Complete-StrongboxBackupDue -StoreHome $storeHome -Id $id
                    } else {
                        # A writer or an import is at work.
                        Start-Sleep -Seconds 1
                    }
                } catch {
                    $fault = $_
                    $made = Set-StrongboxBackupFault -StoreHome $storeHome -Message $fault.Exception.Message
                    if ($made) { $null = $tried.Add($made) }
                }
            } until ($isDone -or $fault)
        } finally { Exit-StrongboxLock -Lock $lock }
        # A write that came while the lock was held started no run. An id tried before means that the last try failed.
        $next = $null
        $look = Enter-StrongboxLock -StoreHome $storeHome -Suffix due
        try { $next = (Read-StrongboxBackupDue -StoreHome $storeHome).id } catch { } finally { Exit-StrongboxLock -Lock $look }
    } while ($next -and -not $tried.Contains($next))
    if ($fault) { throw $fault }
}
