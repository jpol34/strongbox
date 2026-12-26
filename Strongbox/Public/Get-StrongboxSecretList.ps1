function Get-StrongboxSecretList {
    <#
    .SYNOPSIS
        Lists every secret in the store with its notes and the targets that hold a copy. Returns no values.
    .DESCRIPTION
        Targets has one row for each copy: Project, Target, Place, State, Time, Damaged and Blocked, as Get-StrongboxSentList
        gives them. A target for which it is unknown what it holds may hold any secret, so it stands beside every one.
        With no secret in the store, a line on stderr names each such target instead.
        A secret whose record does not parse has Damaged set, and one whose file cannot be opened has Blocked set. Both
        have a name and a project only.
    #>
    [CmdletBinding()]
    param()
    $ErrorActionPreference = 'Stop'

    $records = @(Get-StrongboxRecord)
    $copies = @(Get-StrongboxSentList)
    if (-not $records) {
        foreach ($row in $copies | Where-Object { -not $_.Name }) {
            $why = 'what it holds is unknown'
            if ($row.Damaged -or $row.Blocked) {
                $path = Get-StrongboxSentPath -Project $row.Project -Target $row.Target -StoreHome (Get-StrongboxHome)
                $why = "its file '$path' $($row.Damaged ? 'is damaged' : 'cannot be opened')"
            }
            [Console]::Error.WriteLine("Strongbox: note: target '$($row.Target)' of '$($row.Project)' may hold a copy of any secret: $why. Run 'strongbox sent' to see it.")
        }
    }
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
