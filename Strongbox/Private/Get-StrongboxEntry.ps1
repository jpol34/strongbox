function Get-StrongboxEntry {
    <#
    .SYNOPSIS
        One entry per secret: every kept manifest entry, plus every vault secret the manifest
        does not track.
    .DESCRIPTION
        Set-StrongboxSecret writes only to the vault, so the vault, not the manifest, decides
        which secrets exist. Throws when the vault cannot be listed, since a partial answer would
        silently shorten a backup. Info is $null for a manifest entry with no vault secret.
    #>
    $kept = @(Get-Content (Get-StrongboxManifestPath) -Raw | ConvertFrom-Json) |
        Where-Object { $_.status -in 'keep', 'keep-unverified' }

    # One bulk call: each -Name-filtered call scans the whole vault.
    $infoByName = @{}
    foreach ($i in (Get-SecretInfo -Vault $script:StrongboxVaultName -ErrorAction Stop)) { $infoByName[$i.Name] = $i }

    $tracked = @{}
    foreach ($e in $kept) {
        $resolved = Resolve-StrongboxManifestScope -Entry $e
        $internalName = Resolve-StrongboxSecretStoreName -Name $e.newName -Scope $resolved.Scope -Project $resolved.Project
        $tracked[$internalName] = $true
        [pscustomobject]@{
            InternalName = $internalName
            Scope        = $resolved.Scope
            Project      = $resolved.Project
            Entry        = $e
            Info         = $infoByName[$internalName]
        }
    }

    foreach ($internalName in ($infoByName.Keys | Sort-Object)) {
        if ($tracked.ContainsKey($internalName)) { continue }
        $info = $infoByName[$internalName]
        $separator = $internalName.LastIndexOf('::')
        $isProject = $separator -gt 0 -and $separator + 2 -lt $internalName.Length
        [pscustomobject]@{
            InternalName = $internalName
            Scope        = if ($isProject) { 'project' } else { 'global' }
            Project      = if ($isProject) { $internalName.Substring($separator + 2) } else { $null }
            Entry        = [pscustomobject]@{
                newName      = if ($isProject) { $internalName.Substring(0, $separator) } else { $internalName }
                rotationDays = $info.Metadata.RotationDays
                status       = 'keep'
            }
            Info         = $info
        }
    }
}
