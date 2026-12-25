function Export-StrongboxBackup {
    <#
    .SYNOPSIS
        Writes every secret, with its notes, and the record of what was sent to one encrypted file, and returns its path.
    .DESCRIPTION
        The recovery key opens the file, and so does the restore-check key on this PC. The store is encrypted for this
        Windows account alone, so without a backup it is lost with the account.
        When any record cannot be read, the export fails with its name and writes no file.
    .PARAMETER Path
        The file to write, which must not exist yet. By default a new one in the home folder's backups folder.
    #>
    param([string] $Path)
    $ErrorActionPreference = 'Stop'
    $folder = $null
    if ($Path) {
        $file = Resolve-StrongboxFullPath -Path $Path
    } else {
        $folder = [IO.Path]::Combine((Get-StrongboxHome), 'backups')
        $file = [IO.Path]::Combine($folder, "strongbox-$([datetime]::UtcNow.ToString('yyyyMMdd\THHmmssfffffff\Z', [cultureinfo]::InvariantCulture)).age")
    }
    $keys = Read-StrongboxBackupKeys
    Write-StrongboxBackup -Path $file -Recipients $keys.RecoveryRecipient, (Get-StrongboxRecipient -Key $keys.CheckKey) -MakeFolder:($null -ne $folder)
    $file
}
