function New-StrongboxPassword {
    <#
    .SYNOPSIS
        Generate a random password and store it in the vault without ever returning it.
    .DESCRIPTION
        Refuses to replace an existing secret unless -Force is given: the old value may be the only
        copy of a password some site still expects.
    #>
    param(
        [Parameter(Mandatory)][string] $Name,
        [ValidateRange(12, 128)][int] $Length = 24,
        [string] $Owner,
        [int] $RotationDays,
        [switch] $Force
    )
    Assert-StrongboxVault

    $existing = Get-SecretInfo -Vault $script:StrongboxVaultName -ErrorAction Stop |
        Where-Object Name -eq $Name
    if ($existing -and -not $Force) {
        throw "New-StrongboxPassword: '$Name' already exists. Pass -Force to replace it."
    }

    $params = @{ Name = $Name; Value = New-StrongboxRandomString -Length $Length }
    if ($Owner) { $params.Owner = $Owner }
    if ($RotationDays) { $params.RotationDays = $RotationDays }
    Set-StrongboxSecret @params
}
