function Test-StrongboxSecret {
    <#
    .SYNOPSIS
        Says whether a secret exists, without reading its value.
    .DESCRIPTION
        False means that the store works and holds no such secret. Anything that stands in the way of knowing is an error.
    .PARAMETER Name
        A name, or NAME::owner/repo for another project's secret.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Position = 0)][string] $Name)
    $ErrorActionPreference = 'Stop'
    $null -ne (Resolve-StrongboxTarget -Name $Name)
}
