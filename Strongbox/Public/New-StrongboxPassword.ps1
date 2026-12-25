function New-StrongboxPassword {
    <#
    .SYNOPSIS
        Generate a random password and store it in the vault without ever returning it.
    .DESCRIPTION
        Refuses to replace an existing secret unless -Force is given: the old value may be the only
        copy of a password some site still expects. Replacing keeps the stored owner and rotation
        policy unless new ones are given.

        Adds a manifest entry for a new name, since backups only cover names in the manifest.
    .PARAMETER Scope
        Same meaning as in Set-StrongboxSecret. A 'Global' password is refused while a project
        entry of the same name shadows it here, because reading it back would return the other one.
    #>
    param(
        [Parameter(Mandatory)][string] $Name,
        [ValidateRange(12, 128)][int] $Length = 24,
        [string] $Owner,
        [int] $RotationDays,
        [ValidateSet('Global', 'Project')][string] $Scope = 'Global',
        [string] $Project,
        [switch] $Force
    )
    Assert-StrongboxVault

    if ($Scope -eq 'Project') {
        if (-not $Project) { $Project = Resolve-StrongboxProjectScope }
        if (-not $Project) { throw "New-StrongboxPassword: -Scope Project requires -Project, or being run inside a git repo to infer it." }
    } else {
        $Project = $null
    }
    $internalName = Resolve-StrongboxSecretStoreName -Name $Name -Scope $Scope.ToLowerInvariant() -Project $Project

    $vaultEntries = @(Get-SecretInfo -Vault $script:StrongboxVaultName -ErrorAction Stop)
    $currentProject = Resolve-StrongboxProjectScope
    if ($Scope -eq 'Global' -and $currentProject) {
        $shadow = Resolve-StrongboxSecretStoreName -Name $Name -Scope 'project' -Project $currentProject
        if ($vaultEntries.Name -contains $shadow) {
            throw "New-StrongboxPassword: '$Name' has an entry for project '$currentProject' that would hide a global one here. Pass -Scope Project, or run outside that project."
        }
    }
    $existing = $vaultEntries | Where-Object Name -eq $internalName | Select-Object -First 1
    if ($existing -and -not $Force) {
        throw "New-StrongboxPassword: '$Name' already exists. Pass -Force to replace it."
    }

    if ($existing.Metadata) {
        if (-not $Owner -and $existing.Metadata.ContainsKey('Owner')) { $Owner = $existing.Metadata['Owner'] }
        if (-not $RotationDays -and $existing.Metadata.ContainsKey('RotationDays')) { $RotationDays = $existing.Metadata['RotationDays'] }
    }

    # Read before anything is stored, so an unreadable manifest stops the run first.
    $manifestPath = Get-StrongboxManifestPath
    $manifest = @(if (Test-Path -LiteralPath $manifestPath) {
            Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        })

    $params = @{ Name = $Name; Value = New-StrongboxRandomString -Length $Length; Scope = $Scope }
    if ($Project) { $params.Project = $Project }
    if ($Owner) { $params.Owner = $Owner }
    if ($RotationDays) { $params.RotationDays = $RotationDays }
    Set-StrongboxSecret @params

    $entry = $manifest | Where-Object {
        $resolved = Resolve-StrongboxManifestScope -Entry $_
        $_.newName -eq $Name -and $resolved.Scope -eq $Scope -and "$($resolved.Project)" -eq "$Project"
    } | Select-Object -First 1
    if (-not $entry) {
        $new = [ordered]@{ oldName = $Name; newName = $Name; usedBy = @(); purpose = ''; status = 'keep' }
        if ($Project) { $new.scope = 'project'; $new.project = $Project }
        $entry = [pscustomobject]$new
        $manifest += $entry
    }
    if ($RotationDays) { $entry | Add-Member -NotePropertyName rotationDays -NotePropertyValue $RotationDays -Force }
    ConvertTo-Json -InputObject $manifest -Depth 6 | Set-Content -LiteralPath $manifestPath -ErrorAction Stop
}
