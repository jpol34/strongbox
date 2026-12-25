function Resolve-StrongboxTarget {
    <#
    .SYNOPSIS
        Returns the record a name stands for here, or null when there is none.
    .DESCRIPTION
        'NAME::owner/repo' is that project's secret from any folder. A short name is the secret of the current
        folder's project, else the global one. Throws when the store, the record or the project cannot be read,
        and never falls back to the global secret then.
    #>
    param([string] $Name)
    $ErrorActionPreference = 'Stop'

    if ($null -eq (Split-StrongboxStoredName -Name $Name).Project) {
        $project = Resolve-StrongboxProjectScope
        if ($project) {
            $record = $null
            try {
                $record = Get-StrongboxRecord -Name "${Name}::$project"
            } catch {
                # A name too long to be stored with this project can still be a global one.
                if ($_.FullyQualifiedErrorId -notlike 'StrongboxNameRefused*') { throw }
            }
            if ($record) { return $record }
        }
    }
    Get-StrongboxRecord -Name $Name
}
