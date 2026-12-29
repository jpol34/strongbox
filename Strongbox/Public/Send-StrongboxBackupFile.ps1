function Send-StrongboxBackupFile {
    <#
    .SYNOPSIS
        Copies one encrypted backup to every place of this device that is not for fetching only.
    .DESCRIPTION
        Takes strongbox-*.age, vaultwarden-*.tar.age and syncdb-*.tar.age, encrypted by age. A place
        that fails does not keep the file from the others: the error comes at the end and names each
        place that failed. A second call sends what is lacking. It throws when there is no place to
        send to.
    .EXAMPLE
        Send-StrongboxBackupFile -Path ~/.strongbox/backups/strongbox-20260102T0304050000000Z.age
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)
    $ErrorActionPreference = 'Stop'

    (Open-StrongboxFileToSend -Path $Path).Dispose()
    $places = @(Get-StrongboxBackupPlace | Where-Object direction -CNE 'fetch')
    if (-not $places) {
        throw (New-StrongboxError -Id 'StrongboxPlaceAbsent' -Category ResourceUnavailable -Message "'$Path' was not copied anywhere, because this device has no place to send backups to. Set-StrongboxBackupPlace adds one.")
    }
    $failures = @(foreach ($place in $places) {
        try { Copy-StrongboxToPlace -Place $place -Path $Path } catch { $_ }
    })
    if ($failures.Count -eq 1) { throw $failures[0] }
    if ($failures) {
        throw (New-StrongboxError -Id 'StrongboxPlaceFailed' -Category ConnectionError -Message ($failures.ForEach({ $_.Exception.Message }) -join [Environment]::NewLine))
    }
}
