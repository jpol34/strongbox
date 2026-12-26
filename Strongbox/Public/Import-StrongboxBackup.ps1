function Import-StrongboxBackup {
    <#
    .SYNOPSIS
        Restores a backup made by Export-StrongboxBackup, after asking for the recovery key.
    .DESCRIPTION
        Adds the secrets the store lacks and replaces those that are damaged or that Windows cannot open. Healthy ones
        stay as they are. A record that another program holds open stops the import before anything is written.
        Other writes to the store wait until the import has ended. One new backup is then asked for.
        The records of what each target holds are merged with the backup's, and what only the backup has shows as may
        hold in Get-StrongboxSentList. So does an entry of this home that a send known only to the backup may have
        replaced. Where such a record was damaged, the target is also listed as one that may hold any secret.
    .PARAMETER Path
        The backup file.
    .PARAMETER Into
        Restores into this folder as if it were the home folder, and leaves the real one alone.
    .PARAMETER Force
        Replaces healthy secrets too, and first names each that was changed after the backup was made.
    #>
    param(
        [Parameter(Mandatory)][string] $Path,
        [ValidateNotNullOrWhiteSpace()][string] $Into,
        [switch] $Force
    )
    $ErrorActionPreference = 'Stop'
    $file = Resolve-StrongboxFullPath -Path $Path
    if (-not [IO.File]::Exists($file)) {
        throw (New-StrongboxError -Id 'StrongboxBackupUnusable' -Category InvalidArgument -Message "Nothing was restored: there is no backup file at '$file'.")
    }
    $storeHome = $Into ? (Resolve-StrongboxFullPath -Path $Into) : (Get-StrongboxHome)
    $backup = Read-StrongboxBackup -Path $file -Key (Read-StrongboxRecoveryKey)
    # An import that stops halfway has changed the store too.
    try { Restore-StrongboxBackup -Backup $backup -StoreHome $storeHome -Force:$Force } finally { Request-StrongboxBackup -StoreHome $storeHome }
}
