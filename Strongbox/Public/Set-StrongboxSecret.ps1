function Set-StrongboxSecret {
    <#
    .SYNOPSIS
        Stores a secret's value, with notes beside it.
    .DESCRIPTION
        Notes that are not given stay as they are, and an empty one is cleared. Each target that is left with an
        out-of-date copy is named on the information stream.
    .PARAMETER Name
        A name, or NAME::owner/repo for that project's secret, whatever -Scope says.
    .PARAMETER Scope
        Global (the default) stores the secret for every folder. Project stores it for one project, where it hides a
        global secret of the same name.
    .PARAMETER Project
        The project for -Scope Project. Without it, the current folder's repo.
    .PARAMETER IfAbsent
        Fail when the secret exists, and leave it as it is.
    #>
    # No parameter is mandatory or validated here: PowerShell's own error for one does not stop a caller that silences errors.
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string] $Name,
        [Parameter(Position = 1)][string] $Value,
        [string] $Purpose,
        [string] $Owner,
        [string] $Scope = 'Global',
        [string] $Project,
        [switch] $IfAbsent
    )
    $ErrorActionPreference = 'Stop'

    if ($Scope -notin 'Global', 'Project') {
        throw (New-StrongboxError -Id 'StrongboxScopeRefused' -Category InvalidArgument -Name $Name -Message "The scope '$Scope' is refused: use Global or Project.")
    }
    if ($Value -ceq 'System.Security.SecureString') {
        throw (New-StrongboxError -Id 'StrongboxValueRefused' -Category InvalidArgument -Name $Name -Message "The value for secret '$Name' is refused: it is a SecureString, and only text can be stored.")
    }

    $own = (Split-StrongboxStoredName -Name $Name).Project
    if ($PSBoundParameters.ContainsKey('Project')) {
        $problem = if (-not $Project) { 'it is empty' }
        elseif ($null -ne $own) { if (-not [string]::Equals($own, $Project, 'OrdinalIgnoreCase')) { "the name '$Name' holds another project" } }
        elseif ($Scope -ne 'Project') { 'it is used only with -Scope Project' }
        if ($problem) {
            throw (New-StrongboxError -Id 'StrongboxProjectRefused' -Category InvalidArgument -Name $Name -Message "The project '$Project' is refused: $problem.")
        }
    }
    $stored = $Name
    if ($null -eq $own -and $Scope -eq 'Project') {
        if (-not $Project) { $Project = Resolve-StrongboxProjectScope }
        if (-not $Project) {
            throw (New-StrongboxError -Id 'StrongboxProjectUnknown' -Category InvalidArgument -Name $Name -Message "Secret '$Name' was not saved: the current folder is in no repo, so its project is unknown. Pass -Project, or go to the project's folder.")
        }
        $stored = "${Name}::$Project"
        # A name that ends in a colon would hand it to the project.
        if ((Split-StrongboxStoredName -Name $stored).Short.Length -ne $Name.Length) {
            throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Name $Name -Message "The secret name '$Name' is refused: a project's secret cannot have a name that ends in a colon.")
        }
    }
    # Checked here, because the writer's name is mandatory and an empty one would give PowerShell's own error.
    $null = Get-StrongboxRecordPath -Name $stored -StoreHome (Get-StrongboxHome)

    $record = @{ Name = $stored; Value = $Value; IfAbsent = $IfAbsent }
    foreach ($note in 'Purpose', 'Owner') { if ($PSBoundParameters.ContainsKey($note)) { $record[$note] = $PSBoundParameters[$note] } }
    Save-StrongboxRecord @record
    Write-StrongboxSentNotice -Name $stored
}

function Write-StrongboxSentNotice {
    # Runs after the store has changed, so nothing in here may fail or ask.
    param([Parameter(Mandatory)][string] $Name)
    $lines = try {
        foreach ($row in Get-StrongboxSentList) {
            $target = "Target '$($row.Target)' of '$($row.Project)'"
            if (-not $row.Name) {
                "$target may hold a copy of '$Name': the record of what it holds cannot be read."
            } elseif ([string]::Equals($row.Name, $Name, 'OrdinalIgnoreCase') -and $row.State -notin 'current', 'may hold') {
                $place = $row.Place ? " at $($row.Place)" : ''
                $copy = $row.State -eq 'removed' ? "a copy of '$Name', which is no longer in the store" : "an out-of-date copy of '$Name'"
                "$target$place holds, or may hold, $copy."
            }
        }
    } catch {
        "'$Name' was changed in the store, but the targets that hold an earlier copy cannot be listed: $($_.Exception.Message)"
    }
    $action = $InformationPreference -in 'SilentlyContinue', 'Ignore' ? $InformationPreference : 'Continue'
    $lines | Select-Object -Unique | ForEach-Object { Write-Information $_ -InformationAction $action }
}
