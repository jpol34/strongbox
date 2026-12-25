function Get-StrongboxSecretList {
    <#
    .SYNOPSIS
        Lists every secret in the store with its notes and the targets that hold a copy. Returns no values.
    .DESCRIPTION
        Targets has one row for each copy: Project, Target, Place, State, Time, Damaged and Blocked, as Get-StrongboxSentList
        gives them. A target for which it is unknown what it holds may hold any secret, so it stands beside every one.
        A secret whose record does not parse has Damaged set, and one whose file cannot be opened has Blocked set. Both
        have a name and a project only.
    #>
    [CmdletBinding()]
    param()
    $ErrorActionPreference = 'Stop'

    $records = @(Get-StrongboxRecord)
    $copies = @(Get-StrongboxSentList)
    foreach ($record in $records) {
        $held = $copies | Where-Object { -not $_.Name -or [string]::Equals($_.Name, $record.Name, 'OrdinalIgnoreCase') }
        [pscustomobject]@{
            Name    = $record.Name
            Project = $record.Project
            Purpose = $record.Purpose
            Owner   = $record.Owner
            Created = $record.Created
            Changed = $record.Changed
            Targets = @($held | Select-Object -Property * -ExcludeProperty Name)
            Damaged = $record.Damaged
            Blocked = $record.Blocked
        }
    }
}
