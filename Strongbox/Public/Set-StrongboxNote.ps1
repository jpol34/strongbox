function Set-StrongboxNote {
    <#
    .SYNOPSIS
        Changes the notes of a stored secret, and leaves its value alone.
    .DESCRIPTION
        Only the notes given are changed, and an empty one is cleared. In a project's folder, the information stream says
        which secret a short name stood for.
    .PARAMETER Name
        A name, or NAME::owner/repo. A short name is the secret that a read in this folder would give.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string] $Name,
        [string] $Purpose,
        [string] $Owner,
        [Parameter(ValueFromRemainingArguments, DontShow)][object[]] $Extra
    )
    $ErrorActionPreference = 'Stop'
    if ($PSBoundParameters.ContainsKey('Extra')) { throw (New-StrongboxArgumentError) }
    $record = Resolve-StrongboxTarget -Name $Name
    if (-not $record) {
        throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Name $Name -Message "Secret '$Name' was not found.")
    }
    $notes = @{}
    foreach ($note in 'Purpose', 'Owner') { if ($PSBoundParameters.ContainsKey($note)) { $notes[$note] = $PSBoundParameters[$note] } }
    if (-not $notes.Count) {
        throw (New-StrongboxError -Id 'StrongboxNoteRefused' -Category InvalidArgument -Name $Name -Message "Nothing was changed for secret '$Name': pass -Purpose, -Owner or both.")
    }
    Save-StrongboxRecord -Name $record.Name @notes
    Write-StrongboxScopeNotice -Name $Name -Stored $record.Name -Done 'noted'
}
