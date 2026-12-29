function Set-StrongboxRecoveryKey {
    <#
    .SYNOPSIS
        Makes this device encrypt its backups to a recovery key that was made on another device.
    .DESCRIPTION
        Takes the public half, which is no secret, and makes a check key for this device. Returns
        PublicKey, Fingerprint and Replaced, the fingerprint of another key this device had before.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $PublicKey)
    $ErrorActionPreference = 'Stop'
    $new = $PublicKey.Trim()
    $refuse = { param($Why) New-StrongboxError -Id 'StrongboxKeyRefused' -Category InvalidArgument -Message "Nothing was saved: $Why" }
    # No message repeats the word, because it can be the private half.
    if ($new -match 'AGE-SECRET-KEY') {
        throw (& $refuse 'that is a private key, and the history of this shell may hold it now. Replace that key, and give this command the public one, which starts with age1.')
    }
    if ($new -cnotmatch '\Aage1[02-9ac-hj-np-z]{58}\z') {
        throw (& $refuse 'that is not a public key Strongbox can use. It starts with age1 and has 62 characters.')
    }
    # Only age itself knows whether the checksum in the key fits.
    if ((Invoke-StrongboxTool -Tool age -Arguments '-e', '-r', $new -InputBytes ([byte[]](1, 2, 3))).ExitCode -ne 0) {
        throw (& $refuse 'age does not accept that public key, so it is probably mistyped.')
    }

    $config = Get-StrongboxBackupConfig
    if ($config.recoveryPublicKey -ceq $new -and (Test-StrongboxCheckKey -PublicKey $config.checkPublicKey)) {
        return [pscustomobject]@{ PublicKey = $new; Fingerprint = Get-StrongboxKeyFingerprint $new; Replaced = $null }
    }
    Save-StrongboxRecoveryPublicKey -PublicKey $new -Old $config.recoveryPublicKey
}

function Save-StrongboxRecoveryPublicKey {
    # Saves the public key with a new check key. Old is the key the settings must still hold.
    param([Parameter(Mandatory)] [string] $PublicKey, [AllowNull()] $Old)
    $ErrorActionPreference = 'Stop'
    # One variable, because the block below sees the variables of Update-StrongboxBackupConfig first.
    $recoveryChange = @{ PublicKey = $PublicKey; Old = $Old; Check = New-StrongboxAgeKey; Before = $null; Touched = $false; Done = $false }
    try {
        Update-StrongboxBackupConfig -Edit {
            param($config)
            if ("$($config.recoveryPublicKey)" -cne "$($recoveryChange.Old)") {
                throw (New-StrongboxError -Id 'StrongboxKeyExists' -Category ResourceExists -Message 'Nothing was saved: another run changed the recovery key in the meantime.')
            }
            # A check key that does not open is no loss.
            $recoveryChange.Before = try { Read-StrongboxLocalSecret -Name 'backup-check-key' } catch { $null }
            $recoveryChange.Touched = $true
            Save-StrongboxLocalSecret -Name 'backup-check-key' -Bytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-StrongboxPlainKey $recoveryChange.Check.PrivateKey)))
            $config.recoveryPublicKey = $recoveryChange.PublicKey
            $config.checkPublicKey = $recoveryChange.Check.PublicKey
            $config
        }
        $recoveryChange.Done = $true
    } finally {
        # The settings still name the check key from before, also after Ctrl+C.
        if ($recoveryChange.Touched -and -not $recoveryChange.Done -and $recoveryChange.Before -and
            (Get-StrongboxBackupConfig).checkPublicKey -cne $recoveryChange.Check.PublicKey) {
            Save-StrongboxLocalSecret -Name 'backup-check-key' -Bytes $recoveryChange.Before
        }
    }
    [pscustomobject]@{
        PublicKey   = $PublicKey
        Fingerprint = Get-StrongboxKeyFingerprint $PublicKey
        Replaced    = $Old -and $Old -cne $PublicKey ? (Get-StrongboxKeyFingerprint $Old) : $null
    }
}

function Test-StrongboxCheckKey {
    # Whether this device has the private half of the check key that its settings name.
    param([AllowNull()] [AllowEmptyString()] [string] $PublicKey)
    if (-not $PublicKey) { return $false }
    $kept = try { Read-StrongboxLocalSecret -Name 'backup-check-key' } catch { $null }
    if (-not $kept) { return $false }
    $key = [System.Net.NetworkCredential]::new('', [System.Text.Encoding]::UTF8.GetString($kept)).SecurePassword
    (Get-StrongboxAgePublicKey -Key $key) -ceq $PublicKey
}

function New-StrongboxAgeKey {
    # Returns PublicKey (text) and PrivateKey (securestring) of a new age key pair.
    $ErrorActionPreference = 'Stop'
    # The classic kind: the public half of the other kind has about 2000 characters, and a person passes it on by hand.
    # age encrypts to keys of one kind only, so the check key is of the same kind.
    $result = Invoke-StrongboxTool -Tool age-keygen -Arguments '-pq=false'
    $text = [System.Text.Encoding]::UTF8.GetString($result.Output)
    $public = [regex]::Match($text, '(?m)^# public key: (age1[02-9ac-hj-np-z]{58})\r?$').Groups[1].Value
    $private = [regex]::Match($text, '(?m)^(AGE-SECRET-KEY-1[0-9A-Z]{58})\r?$').Groups[1].Value
    if ($result.ExitCode -ne 0 -or -not $public -or -not $private) {
        # What age-keygen wrote can hold the key, so none of it is repeated.
        throw (New-StrongboxError -Id 'StrongboxKeyFailed' -Message "No key was made: age-keygen ended with exit code $($result.ExitCode) and gave no key of the classic kind. It must know the option -pq=false, as age 1.4.0 does.")
    }
    [pscustomobject]@{ PublicKey = $public; PrivateKey = [System.Net.NetworkCredential]::new('', $private).SecurePassword }
}

function Get-StrongboxAgePublicKey {
    # Returns the public half of a private key, or null for a text that is no whole key.
    param([Parameter(Mandatory)] [securestring] $Key)
    $text = ConvertTo-StrongboxPlainKey $Key
    if ($text -cnotmatch '\AAGE-SECRET-KEY-(PQ-)?1[0-9A-Z]+\z') { return $null }
    $result = Invoke-StrongboxTool -Tool age-keygen -Arguments '-y' -InputBytes ([System.Text.Encoding]::UTF8.GetBytes("$text`n"))
    if ($result.ExitCode -ne 0) { return $null }
    [System.Text.Encoding]::UTF8.GetString($result.Output).Trim()
}

function Get-StrongboxKeyFingerprint {
    # The first 16 hex digits of the SHA-256 of a public key.
    param([Parameter(Mandatory)] [string] $PublicKey)
    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($PublicKey))).Substring(0, 16).ToLowerInvariant()
}
