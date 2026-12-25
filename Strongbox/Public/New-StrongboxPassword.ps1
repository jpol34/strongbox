function New-StrongboxPassword {
    <#
    .SYNOPSIS
        Generate a random password and store it in the vault without ever returning it.
    .DESCRIPTION
        Global secrets only. The manifest entry is written before the vault, because backups only
        cover names in the manifest and this vault may hold the only copy of the value.

        Refuses to replace an existing secret unless -Force is given: the old value may be the only
        copy of a password some site still expects. A synced manifest entry counts as existing even
        when this device's vault does not hold its value. Replacing keeps the stored owner and
        rotation policy unless new ones are given.
    #>
    param(
        [Parameter(Mandatory)][string] $Name,
        [ValidateRange(12, 128)][int] $Length = 24,
        [string] $Owner,
        [ValidateRange(1, 3650)][int] $RotationDays,
        [switch] $Force
    )
    Assert-StrongboxVault

    $vaultEntries = @(Get-SecretInfo -Vault $script:StrongboxVaultName -ErrorAction Stop)
    $manifestPath = Get-StrongboxManifestPath
    $manifest = @(if (Test-Path -LiteralPath $manifestPath) {
            Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        })

    # Reading the name back in this project would return the project's value, not the new one.
    $currentProject = Resolve-StrongboxProjectScope
    if ($currentProject) {
        $shadow = Resolve-StrongboxSecretStoreName -Name $Name -Scope 'project' -Project $currentProject
        $syncedShadow = $manifest | Where-Object {
            $_.newName -eq $Name -and $_.scope -eq 'project' -and $_.project -eq $currentProject -and $_.synced
        }
        if ($vaultEntries.Name -contains $shadow -or $syncedShadow) {
            throw "New-StrongboxPassword: '$Name' has an entry for project '$currentProject' that would hide a global one here. Run this outside that project."
        }
    }

    $existing = $vaultEntries | Where-Object Name -eq $Name | Select-Object -First 1
    $entry = $manifest | Where-Object {
        $_.newName -eq $Name -and (Resolve-StrongboxManifestScope -Entry $_).Scope -eq 'global'
    } | Select-Object -First 1
    if (-not $Force) {
        if ($existing) { throw "New-StrongboxPassword: '$Name' already exists. Pass -Force to replace it." }
        if ($entry.synced) { throw "New-StrongboxPassword: '$Name' already exists on the sync server. Pull it, or pass -Force to replace it." }
    }

    $metadata = if ($existing.Metadata) { $existing.Metadata } else { @{} }
    if (-not $Owner -and $metadata.ContainsKey('Owner')) { $Owner = $metadata['Owner'] }
    $days = if ($RotationDays) { $RotationDays }
    elseif ($entry.rotationDays) { [int]$entry.rotationDays }
    elseif ($metadata.ContainsKey('RotationDays')) { [int]$metadata['RotationDays'] }

    if (-not $entry) {
        $entry = [pscustomobject][ordered]@{ oldName = $Name; newName = $Name; usedBy = @(); purpose = ''; status = 'keep' }
        $manifest += $entry
    }
    if ($entry.status -notin 'keep', 'keep-unverified') { $entry | Add-Member -NotePropertyName status -NotePropertyValue 'keep' -Force }
    if ($days) { $entry | Add-Member -NotePropertyName rotationDays -NotePropertyValue $days -Force }
    ConvertTo-Json -InputObject $manifest -Depth 6 | Set-Content -LiteralPath $manifestPath -ErrorAction Stop

    $params = @{ Name = $Name; Value = New-StrongboxRandomString -Length $Length }
    if ($Owner) { $params.Owner = $Owner }
    if ($days) { $params.RotationDays = $days }
    Set-StrongboxSecret @params
    if ($entry.synced) {
        Write-Warning "'$Name' is synced, and the new password is only on this device. Run 'strongbox sync push $Name' before any pull, or the pull will overwrite it."
    }
}
