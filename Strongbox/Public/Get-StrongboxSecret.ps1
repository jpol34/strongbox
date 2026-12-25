function Get-StrongboxSecret {
    <#
    .SYNOPSIS
        Returns a secret's value to a program.
    .DESCRIPTION
        A missing or empty secret is an error whose id starts with GetSecretNotFound. Every other failure has another id.
    .PARAMETER Name
        A name, or NAME::owner/repo for another project's secret.
    .PARAMETER Optional
        Return null for a missing secret. Every other failure is still an error.
    #>
    # No parameter is mandatory: PowerShell would prompt for it, or fail with the word "missing", which callers take for a missing secret.
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string] $Name,
        [switch] $Optional
    )
    $ErrorActionPreference = 'Stop'
    $value = ''
    $record = Resolve-StrongboxTarget -Name $Name
    if ($record) { $value = Read-StrongboxValue -Record $record -Use code }
    if ($value.Length -gt 0) { return $value }
    if ($Optional) { return $null }
    throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Name $Name -Message "Secret '$Name' was not found.")
}
