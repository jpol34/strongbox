function Get-StrongboxEntry {
    <#
    .SYNOPSIS
        One entry per secret: every kept manifest entry, plus every other secret in the vault.
    .DESCRIPTION
        Set-StrongboxSecret writes only to the vault, so the vault, not the manifest, decides
        which secrets exist. Throws when the vault or the manifest cannot be read, since a partial
        answer would silently shorten a backup. A missing manifest counts as an empty one. Info is
        $null for a kept manifest entry with no vault secret; an entry with any other status
        appears only while the vault still holds it.
    #>
    $ErrorActionPreference = 'Stop'
    $kept, $retired = @(Read-StrongboxManifest).Where(
        { $_.status -in 'keep', 'keep-unverified' }, 'Split')

    # One bulk call: each -Name-filtered call scans the whole vault.
    $infoByName = @{}
    foreach ($i in (Get-SecretInfo -Vault $script:StrongboxVaultName)) { $infoByName[$i.Name] = $i }

    $tracked = @{}
    foreach ($e in @($kept) + @($retired)) {
        $resolved = Resolve-StrongboxManifestScope -Entry $e
        $internalName = Resolve-StrongboxSecretStoreName -Name $e.newName -Scope $resolved.Scope -Project $resolved.Project
        $isKept = $e.status -in 'keep', 'keep-unverified'
        if (-not $isKept -and ($tracked.ContainsKey($internalName) -or -not $infoByName.ContainsKey($internalName))) { continue }
        $tracked[$internalName] = $true
        [pscustomobject]@{
            InternalName = $internalName
            Scope        = $resolved.Scope
            Project      = $resolved.Project
            Entry        = $e
            Info         = $infoByName[$internalName]
        }
    }

    # GetEnumerator, because .Keys would return a secret named 'Keys' instead of the key list.
    foreach ($internalName in ($infoByName.GetEnumerator().Name | Sort-Object)) {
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
