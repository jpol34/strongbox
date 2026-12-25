function Get-StrongboxSentList {
    <#
    .SYNOPSIS
        Lists every target that holds, or may hold, a copy of a secret. Returns no values.
    .DESCRIPTION
        One row per target, place, secret and value sent. Place is where the target pointed at the time. A
        secret has more than one row at a place while a send of a newer value has begun and not ended. State is:
          current      the target received the value the store holds now
          may hold     a send of that value began, and its end was not recorded
          out of date  the secret has changed since
          removed      the store no longer holds the secret
          unknown      the secret's record, the store, or the target's own file cannot be read
        A target whose own file cannot be read has one row without a Name, and may hold any secret. Damaged says that
        the file does not parse, Blocked that it cannot be opened.
        A target whose damaged file was replaced from a backup has such a row too, after its other rows, and neither
        mark. It may hold any secret sent to it after Time, at any place but those in Settled, where a send has replaced
        everything since. Settled is null in every other row.
    #>
    [CmdletBinding()]
    param()
    $ErrorActionPreference = 'Stop'

    # Read before the store: a value that changes in between then shows as out of date, never as current.
    $sent = @(Get-StrongboxSentRecord)
    $secrets = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $usable = $true
    try {
        foreach ($record in Get-StrongboxRecord) { $secrets[$record.Name.ToLowerInvariant()] = $record }
    } catch {
        # With no sent record either, an empty list would claim that nothing was ever sent.
        if (-not $sent) { throw }
        $usable = $false
    }

    foreach ($file in $sent) {
        $row = [ordered]@{
            Project = $file.Project; Target = $file.Target; Place = $null; Name = $null; State = 'unknown'; Time = $null
            Damaged = $file.Damaged; Blocked = $file.Blocked; Settled = $null
        }
        if ($file.Damaged -or $file.Blocked) { [pscustomobject]$row; continue }
        foreach ($entry in $file.Entries) {
            $secret = $secrets[$entry.Name.ToLowerInvariant()]
            $row.Place = $entry.Place
            $row.Name = $entry.Name
            $row.Time = $entry.Time
            $row.State = if (-not $usable) { 'unknown' }
            elseif (-not $secret) { 'removed' }
            elseif ($secret.Damaged -or $secret.Blocked) { 'unknown' }
            elseif ($secret.ValueId -cne $entry.ValueId) { 'out of date' }
            elseif ($entry.State -eq 'may-hold') { 'may hold' }
            else { 'current' }
            [pscustomobject]$row
        }
        if ($file.Unknown) {
            $row.Place = $row.Name = $null
            $row.State = 'unknown'
            $row.Time = $file.Unknown.Since
            $row.Settled = @($file.Unknown.Settled | ForEach-Object Place)
            [pscustomobject]$row
        }
    }
}
