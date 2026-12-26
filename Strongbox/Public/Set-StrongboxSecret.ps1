function Set-StrongboxSecret {
    <#
    .SYNOPSIS
        Stores a secret's value, with notes beside it.
    .DESCRIPTION
        Notes that are not given stay as they are, and an empty one is cleared. The information stream names each target
        that is left with an out-of-date copy, and says when this folder's project has a secret that hides the global
        one just stored.
    .PARAMETER Name
        A name, or NAME::owner/repo for that project's secret, whatever -Scope says.
    .PARAMETER Value
        Text. A number is refused, because its text can differ from what was typed, as with leading zeros.
    .PARAMETER Scope
        Global (the default) stores the secret for every folder. Project stores it for one project, where it hides a
        global secret of the same name.
    .PARAMETER Project
        The project for -Scope Project. Without it, the current folder's repo.
    .PARAMETER IfAbsent
        Fail when the secret exists, and leave it as it is.
    #>
    # No parameter is mandatory or validated here, and the value has no type: PowerShell's own error does not stop a caller
    # that silences errors.
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string] $Name,
        [Parameter(Position = 1)][object] $Value,
        [string] $Purpose,
        [string] $Owner,
        [string] $Scope = 'Global',
        [string] $Project,
        [switch] $IfAbsent,
        [Parameter(ValueFromRemainingArguments, DontShow)][object[]] $Extra
    )
    $ErrorActionPreference = 'Stop'

    if ($PSBoundParameters.ContainsKey('Extra')) { throw (New-StrongboxArgumentError) }
    if ($Scope -notin 'Global', 'Project') {
        throw (New-StrongboxError -Id 'StrongboxScopeRefused' -Category InvalidArgument -Name $Name -Message "The scope '$Scope' is refused: use Global or Project.")
    }
    if ($null -ne $Value -and $Value -isnot [string]) {
        throw (New-StrongboxError -Id 'StrongboxValueRefused' -Category InvalidArgument -Name $Name -Message "The value for secret '$Name' is refused: it is of type $($Value.GetType().Name), and only text can be stored. Pass it as one string.")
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
    Write-StrongboxHiddenNotice -Name $stored
    Write-StrongboxSentNotice -Name $stored
}

function New-StrongboxArgumentError {
    # For -Extra, which takes what PowerShell would otherwise quote in an error of its own: it can be a part of a value.
    # The name is left out too, because a call that went wrong can hold a value there.
    New-StrongboxError -Id 'StrongboxArgumentRefused' -Category InvalidArgument -Message 'The call is refused, and nothing was changed: it has an argument too many or a parameter name that does not exist. It is not shown, because it can be part of a value. Quote a value that has spaces.'
}

function Write-StrongboxNotice {
    # Runs after the store has changed, so it may not fail or ask.
    param([string[]] $Lines)
    $action = $InformationPreference -in 'SilentlyContinue', 'Ignore' ? $InformationPreference : 'Continue'
    $Lines | Select-Object -Unique | ForEach-Object { Write-Information $_ -InformationAction $action }
}

function Write-StrongboxHiddenNotice {
    # Says when a read of the global secret just stored gives a project's secret here. Nothing in here may fail or ask.
    param([Parameter(Mandatory)][string] $Name)
    if ($null -ne (Split-StrongboxStoredName -Name $Name).Project) { return }
    $project = $null
    $line = try {
        $project = Resolve-StrongboxProjectScope
        if ($project -and (Get-StrongboxRecord -Name "${Name}::$project")) { 'hidden' }
    } catch {
        $problem = $_
        switch -Wildcard ($problem.FullyQualifiedErrorId) {
            # A name too long to be stored with this project cannot be hidden by one of its secrets.
            'StrongboxNameRefused*' { }
            'StrongboxRecordDamaged*' { 'hidden' }
            default { "'$Name' was stored as the global secret, but whether a project's secret hides it in this folder cannot be told: $($problem.Exception.Message)" }
        }
    }
    if ($line -eq 'hidden') {
        $line = "'$Name' was stored as the global secret, but project '$project' has its own, and a read of '$Name' in this folder uses that one. Its name is '${Name}::$project'."
    }
    if ($line) { Write-StrongboxNotice $line }
}

function Write-StrongboxScopeNotice {
    # Says which secret a short name stood for in a project's folder. Nothing in here may fail or ask.
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string] $Stored, [Parameter(Mandatory)][string] $Done)
    if ($null -ne (Split-StrongboxStoredName -Name $Name).Project) { return }
    $project = (Split-StrongboxStoredName -Name $Stored).Project
    if ($project) {
        Write-StrongboxNotice "The secret $Done is '$Stored', the one of project '$project'."
        return
    }
    $inProject = try { [bool](Resolve-StrongboxProjectScope) } catch { $true }
    if ($inProject) { Write-StrongboxNotice "The secret $Done is '$Stored', the global one." }
}

function Write-StrongboxSentNotice {
    # Runs after the store has changed, so nothing in here may fail or ask.
    param([Parameter(Mandatory)][string] $Name)
    $lines = try {
        foreach ($row in Get-StrongboxSentList) {
            $target = "Target '$($row.Target)' of '$($row.Project)'"
            if (-not $row.Name -and -not $row.Damaged -and -not $row.Blocked) {
                $where = $row.Settled.Count ? " somewhere other than $($row.Settled -join ' or ')" : ''
                "$target may hold an old copy of '$Name'${where}: a list of what was sent to it was damaged and restored from a backup, so some sends may be missing from it."
            } elseif (-not $row.Name) {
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
    if ($lines) { Write-StrongboxNotice $lines }
}
