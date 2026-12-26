function Set-StrongboxBackupHost {
    <#
    .SYNOPSIS
        Says which host the backups are copied to. Contacts no host.
    .PARAMETER HostName
        A name that ssh knows and can log in to without a password.
    .PARAMETER Folder
        The folder on the host, seen from the login's home. The first copy makes it when it is absent.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $HostName, [string] $Folder = 'strongbox-backups')
    $ErrorActionPreference = 'Stop'
    Assert-StrongboxBackupPlace -HostName $HostName -Folder $Folder
    $storeHome = Get-StrongboxHome
    $path = [IO.Path]::Combine($storeHome, 'config.json')
    $old = $null
    try {
        $old = Read-StrongboxNoteFile -Path $path -Fields 'since'
    } catch {
        # A damaged file is replaced. One that cannot be opened may be healthy.
        if ($_.FullyQualifiedErrorId -notlike 'StrongboxFileDamaged*') {
            throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category ResourceBusy -Message "The backup host was not changed: '$path' cannot be opened, perhaps because another program is using it.")
        }
    }
    $json = [ordered]@{ backupHost = $HostName; backupFolder = $Folder; since = $old.since ?? (Get-StrongboxNow) } | ConvertTo-Json
    try {
        # On a new PC this comes before the restore, which makes the store.
        $null = [IO.Directory]::CreateDirectory($storeHome)
        Write-StrongboxFile -Path $path -Bytes $script:StrongboxUtf8.GetBytes($json)
    } catch {
        throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Message "The backup host was not changed: '$path' could not be written ($($_.Exception.GetBaseException().GetType().Name)).")
    }
}
