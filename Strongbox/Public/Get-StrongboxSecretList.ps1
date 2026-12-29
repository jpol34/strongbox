function Get-StrongboxSecretList {
    <#
    .SYNOPSIS
        Lists every secret's name, owner, purpose, rotation policy, and staleness -
        never values. The CLI equivalent of what the web UI's table shows.
    .DESCRIPTION
        Covers secrets that are only in the vault as well as those manifest.json describes.
    #>
    Assert-StrongboxVault
    foreach ($item in (Get-StrongboxEntry)) {
        $e = $item.Entry
        if ($e.status -notin 'keep', 'keep-unverified') { continue }
        $scope = $item.Scope
        $project = $item.Project
        $lastRotated = $item.Info.Metadata.LastRotated
        $rotationDays = $e.rotationDays
        $stale = $false
        if ($lastRotated -and $rotationDays) {
            $stale = ((Get-Date) - [datetime]$lastRotated).TotalDays -gt $rotationDays
        }
        [pscustomobject]@{
            Name = $e.newName
            Owner = $e.newName.Split('.')[0]
            Purpose = $e.purpose
            UsedBy = $e.usedBy
            RotationDays = $rotationDays
            LastRotated = $lastRotated
            Stale = $stale
            Scope = $scope
            Project = $project
            Synced = if ($null -ne $e.synced) { [bool]$e.synced } else { $false }
            SyncVersion = if ($null -ne $e.syncVersion) { [int]$e.syncVersion } else { 0 }
            SyncedAt = if ($e.syncedAt) { $e.syncedAt } else { $null }
        }
    }
}
