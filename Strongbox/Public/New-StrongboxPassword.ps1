function New-StrongboxPassword {
    <#
    .SYNOPSIS
        Stores a new random password without ever returning it.
    .DESCRIPTION
        Global secrets only. Refuses to replace an existing secret without -Force, because the old value may be the
        only copy of a password some site still expects. Replacing keeps the notes that are not given.
        Each target that is left with an out-of-date copy is named on the information stream.
    .PARAMETER Length
        12 to 128 characters.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string] $Name,
        [int] $Length = 24,
        [string] $Purpose,
        [string] $Owner,
        [switch] $Force,
        [Parameter(ValueFromRemainingArguments, DontShow)][object[]] $Extra
    )
    $ErrorActionPreference = 'Stop'
    if ($PSBoundParameters.ContainsKey('Extra')) { throw (New-StrongboxArgumentError) }

    $null = Get-StrongboxRecordPath -Name $Name -StoreHome (Get-StrongboxHome)
    if ($null -ne (Split-StrongboxStoredName -Name $Name).Project) {
        throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Name $Name -Message "The secret name '$Name' is refused: generated passwords are global, so the name cannot hold a project.")
    }
    if ($Length -lt 12 -or $Length -gt 128) {
        throw (New-StrongboxError -Id 'StrongboxLengthRefused' -Category InvalidArgument -Name $Name -Message "The length $Length is refused: a password takes 12 to 128 characters.")
    }

    # Reading the name back in this project would return the project's value, not the new one.
    $project = Resolve-StrongboxProjectScope
    if ($project) {
        $hiding = $null
        try {
            $hiding = Get-StrongboxRecord -Name "${Name}::$project"
        } catch {
            # A name too long to be stored with this project cannot be hidden by one of its secrets.
            if ($_.FullyQualifiedErrorId -notlike 'StrongboxNameRefused*') { throw }
        }
        if ($hiding) {
            throw (New-StrongboxError -Id 'StrongboxSecretHidden' -Category ResourceExists -Name $Name -Message "No password was made: '$Name' has a secret of project '$project' that would hide a global one here. Run this outside that project.")
        }
    }

    $record = @{ Name = $Name; Value = New-StrongboxRandomString -Length $Length; IfAbsent = -not $Force; Force = $Force }
    foreach ($note in 'Purpose', 'Owner') { if ($PSBoundParameters.ContainsKey($note)) { $record[$note] = $PSBoundParameters[$note] } }
    try {
        Save-StrongboxRecord @record
    } catch {
        if ($_.FullyQualifiedErrorId -notlike 'StrongboxSecretExists*') { throw }
        throw (New-StrongboxError -Id 'StrongboxSecretExists' -Category ResourceExists -Name $Name -Message "Secret '$Name' already exists. Pass -Force to replace it.")
    }
    Write-StrongboxSentNotice -Name $Name
}
