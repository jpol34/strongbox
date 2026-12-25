function Show-StrongboxSecret {
    <#
    .SYNOPSIS
        Shows a secret to a person: prints its value, or copies it to the clipboard for a short while.
    .DESCRIPTION
        Refused when nobody is at a terminal, unless -Real is given or the secret is tools.StrongboxSelfTest.
    .PARAMETER Name
        A name, or NAME::owner/repo for another project's secret.
    .PARAMETER To
        print or clipboard.
    .PARAMETER Real
        Show the value even when nobody is at a terminal.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string] $Name,
        [string] $To,
        [switch] $Real
    )
    $ErrorActionPreference = 'Stop'
    # The gate knows more uses than these two, and one of them is not logged.
    if ($To -notin 'print', 'clipboard') {
        throw (New-StrongboxError -Id 'StrongboxUseRefused' -Category InvalidArgument -Message 'No value was read: -To must be print or clipboard.')
    }
    $value = ''
    $record = Resolve-StrongboxTarget -Name $Name
    if ($record) { $value = Read-StrongboxValue -Record $record -Use $To -Real:$Real }
    if ($value.Length -eq 0) {
        throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Name $Name -Message "Secret '$Name' was not found.")
    }
    if ($To -eq 'print') { $value } else { Copy-StrongboxValue -Value $value }
}
