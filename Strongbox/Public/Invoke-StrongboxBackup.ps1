function Invoke-StrongboxBackup {
    <#
    .SYNOPSIS
        Backs the store up here and on the backup host, and throws when either copy is not good.
    .DESCRIPTION
        Runs by itself after every change. A backup counts as good only after it was opened with the restore-check key and
        compared with the store. When the last good one still holds what the store holds, no new file is made.
        A failure is kept as lastError in backup-state.json, and the backup stays owed until a later run succeeds.
        That of a daily run is also kept as lastDailyError until a daily run succeeds, and Windows shows a notification.
        When backup-state.json cannot take it, as when Windows refuses a lock, backup-daily-error.json holds it.
        Waits for another run to end. No backup is ever deleted.
    .PARAMETER Daily
        Also sends the host every backup it lacks, then fetches its newest one, opens it and compares it with the store.
    #>
    [CmdletBinding()]
    param([switch] $Daily)
    $ErrorActionPreference = 'Stop'
    $storeHome = $null
    trap {
        # A reason that cannot be kept, or a notification that cannot be shown, must not hide why the run failed.
        if ($Daily) {
            $why = $_.Exception.Message
            try { Set-StrongboxDailyError -StoreHome $storeHome -Message $why } catch { }
            try { Show-StrongboxNotification -Text "The daily backup failed. Run 'strongbox check' to see why." } catch { }
        }
        break
    }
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
                        $change = @{ lastError = $null }
                        # A daily run has its daily round behind it here, whichever round this was.
                        if ($Daily) { $change.lastDailyError = $null }
                        Set-StrongboxBackupState -StoreHome $storeHome -Change $change
                        # The check passes over one that stays, because it is older than this run.
                        if ($Daily) { try { Clear-StrongboxDailyError -StoreHome $storeHome } catch { } }
                        $isDone = Complete-StrongboxBackupDue -StoreHome $storeHome -Id $id
                    } else {
                        # A writer or an import is at work.
                        Start-Sleep -Seconds 1
                    }
                } catch {
                    $fault = $_
                    $made = Set-StrongboxBackupFault -StoreHome $storeHome -Message $fault.Exception.Message -Daily:$Daily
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
