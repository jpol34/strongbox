function Remove-StrongboxSecret {
    <#
    .SYNOPSIS
        Removes a secret and its notes from the store.
    .DESCRIPTION
        Also removes a damaged record. The information stream names each target that still holds a copy and, in a
        project's folder, says which secret a short name stood for.
    .PARAMETER Name
        A name, or NAME::owner/repo. A short name is the secret that a read in this folder would give.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string] $Name,
        [Parameter(ValueFromRemainingArguments, DontShow)][object[]] $Extra
    )
    $ErrorActionPreference = 'Stop'
    if ($PSBoundParameters.ContainsKey('Extra')) { throw (New-StrongboxArgumentError) }
    try {
        $stored = (Resolve-StrongboxTarget -Name $Name).Name
    } catch {
        if ($_.FullyQualifiedErrorId -notlike 'StrongboxRecordDamaged*') { throw }
        # The error carries the stored name of the record that a read here would have used.
        $stored = $_.TargetObject
    }
    if (-not $stored) {
        throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Name $Name -Message "Secret '$Name' was not found.")
    }
    Remove-StrongboxRecord -Name $stored
    Write-StrongboxScopeNotice -Name $Name -Stored $stored -Done 'removed'
    Write-StrongboxSentNotice -Name $stored
}
