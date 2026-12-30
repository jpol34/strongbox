#Requires -Version 7.0
<#
.SYNOPSIS
    Idempotent: registers the 'Strongbox' SecretStore vault if not already registered.
.DESCRIPTION
    This aliases the same physical per-user SecretStore file as any other vault name you've
    registered against Microsoft.PowerShell.SecretStore on this machine - SecretStore has no
    per-vault-name storage path, so no data migration happens here.

    A store that exists keeps its settings. A new one opens without a prompt: on Linux with a random
    password that is kept sealed for this user on this device, elsewhere without a password.
.PARAMETER InFreshProcess
    For this script itself: says that it runs in the process it started on Linux.
#>
param([switch] $InFreshProcess)
$ErrorActionPreference = 'Stop'

if (-not $IsWindows -and -not $InFreshProcess) {
    # SecretManagement and SecretStore keep the HOME they saw first, which in this process can be
    # another than the one the environment names now.
    & (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -File $PSCommandPath -InFreshProcess
    if ($LASTEXITCODE) { throw "The Strongbox vault was not registered: the process that does it ended with exit code $LASTEXITCODE. Its error stands above." }
    return
}

$strongbox = Import-Module (Join-Path $PSScriptRoot 'Strongbox' 'Strongbox.psd1') -PassThru -Scope Local -DisableNameChecking
$storeIsNew = -not (& $strongbox { Test-StrongboxStoreExists })
# Before the vault is registered: SecretStore asks a person for a password when a registered vault has no store.
$made = if ($storeIsNew -and -not $IsWindows) { & $strongbox { New-StrongboxLinuxStore } }

$vaultName = 'Strongbox'
$register = {
    $existing = Get-SecretVault -Name $vaultName -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Host "Vault '$vaultName' is already registered."
    } else {
        Write-Host "Registering vault '$vaultName'..."
        Register-SecretVault -Name $vaultName -ModuleName Microsoft.PowerShell.SecretStore
    }

    if (-not $storeIsNew -or $made -eq 'exists') {
        Write-Host 'The secret store exists already and keeps its settings.'
    } elseif (-not $IsWindows) {
        Write-Host ($made -eq 'password' ? 'The secret store has a password, sealed for this user on this device.' : 'This device cannot seal a password, so the secret store has none.')
    } else {
        try {
            Set-SecretStoreConfiguration -Authentication None -Interaction None -Confirm:$false -ErrorAction Stop | Out-Null
        } catch {
            Write-Host "Note: could not set non-interactive SecretStore configuration (may already be set): $_"
        }
    }

    # Permanent, obviously-fake sandbox secret: gives anyone (human or an AI agent driving the CLI)
    # a safe, always-present target to test get/reveal/list against, so there's never a reason to
    # reach for a real secret name just to check a command works.
    $sandboxName = 'tools.StrongboxSelfTest'
    $sandboxValue = 'THIS IS A SAFE TEST VALUE - NOT A REAL SECRET'
    $sandboxIsNew = if (& $strongbox { Test-StrongboxStoreNeedsPassword }) {
        -not (& $strongbox {
                param($Name, $Value)
                Invoke-StrongboxVaultChange -Changes @{ Action = 'set'; InternalName = $Name; Value = $Value; Metadata = @{ Owner = 'tools' }; Expected = $null }
            } $sandboxName $sandboxValue)
    } elseif (-not (Get-SecretInfo -Vault $vaultName -Name $sandboxName -ErrorAction SilentlyContinue)) {
        Set-Secret -Name $sandboxName -Secret $sandboxValue -Vault $vaultName
        Set-SecretInfo -Name $sandboxName -Vault $vaultName -Metadata @{ Owner = 'tools' } -ErrorAction SilentlyContinue
        $true
    }
    if ($sandboxIsNew) {
        Write-Host "Provisioned permanent sandbox test secret '$sandboxName' (always safe to reveal/test with)."
    } else {
        Write-Host "Sandbox test secret '$sandboxName' already exists."
    }
}
# Two registrations at once would otherwise both find the vault unregistered, and the second would fail.
if ($IsWindows) { & $register } else { & $strongbox { param($Do) Invoke-StrongboxLocked -Do $Do } $register }

Get-SecretVault | Format-Table Name, ModuleName, IsDefault
