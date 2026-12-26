function Receive-StrongboxBackup {
    <#
    .SYNOPSIS
        Copies the newest backup on the backup host to this PC, and returns its path.
    .DESCRIPTION
        For a restore with Import-StrongboxBackup. Needs the host set with Set-StrongboxBackupHost, and no key, so the
        file is not opened: only its SHA-256 is compared with the host's.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $ErrorActionPreference = 'Stop'
    $storeHome = Get-StrongboxHome
    $place = Read-StrongboxBackupHost -StoreHome $storeHome
    $name = @(Get-StrongboxHostBackupName -Place $place)[-1]
    if (-not $name) {
        throw (New-StrongboxError -Id 'StrongboxBackupUnusable' -Category ResourceUnavailable -Message "There is no backup in '$($place.Folder)' on '$($place.HostName)'.")
    }
    $bytes = Read-StrongboxHostBackup -Place $place -Name $name
    $path = [IO.Path]::Combine($storeHome, 'backups', $name)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    $here = Read-StrongboxFile -Path $path
    if ($null -eq $here) {
        try { Write-StrongboxNewFile -Path $path -Bytes $bytes } catch {
            throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Message "The backup was not saved: '$path' could not be written ($($_.Exception.GetBaseException().GetType().Name)).")
        }
    } elseif (-not [Linq.Enumerable]::SequenceEqual([byte[]]$here, [byte[]]$bytes)) {
        throw (New-StrongboxError -Id 'StrongboxBackupUnusable' -Category ResourceExists -Message "The backup on '$($place.HostName)' differs from '$path', which has the same name, so one of them is damaged. Try to restore the one here. If it does not open, move it away and run this again.")
    }
    $path
}
