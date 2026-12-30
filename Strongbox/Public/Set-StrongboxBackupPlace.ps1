function Set-StrongboxBackupPlace {
    <#
    .SYNOPSIS
        Adds a place that backups are copied to, or with -FetchOnly one they are only read from.
    .DESCRIPTION
        For ssh the target is a host that ssh knows, for rclone the name of a remote. The folder is
        a path on it. This command does not connect to the place. Every later call to an ssh place
        takes only a host key that is in known_hosts already, so connect to the host once with ssh
        and check its key before you use the place, on each device that uses it. For rclone the settings, the text of an rclone.conf, are read from stdin and
        kept as a device secret. They replace the earlier ones, so they must hold the remote of
        every rclone place. The same kind, target and folder again changes that place.
    .EXAMPLE
        Set-StrongboxBackupPlace -Kind ssh -Target backup-host -Folder backups/laptop
    .EXAMPLE
        Get-Content rclone.conf | pwsh -Command "Import-Module Strongbox; Set-StrongboxBackupPlace -Kind rclone -Target drive -Folder backups"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateSet('ssh', 'rclone')] [string] $Kind,
        [Parameter(Mandatory)] [string] $Target,
        [Parameter(Mandatory)] [string] $Folder,
        [switch] $FetchOnly
    )
    $ErrorActionPreference = 'Stop'

    $newPlace = [pscustomobject]@{
        id        = "$($Kind.ToLowerInvariant())-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        kind      = $Kind.ToLowerInvariant()
        target    = $Target
        folder    = $Folder
        direction = $FetchOnly ? 'fetch' : 'send'
    }
    Assert-StrongboxBackupPlace -Place $newPlace

    if ($newPlace.kind -ceq 'rclone') {
        $settings = Read-StrongboxRcloneSettings
        $remotes = @(Get-StrongboxRcloneRemote -Text $settings)
        $needed = @($Target) + @(Get-StrongboxBackupPlace | Where-Object kind -CEQ 'rclone' | ForEach-Object target)
        $lacking = @($needed | Select-Object -Unique | Where-Object { $_ -cnotin $remotes })
        if ($lacking) {
            throw (New-StrongboxError -Id 'StrongboxPlaceRefused' -Category InvalidData -Message "The settings of rclone on stdin were not saved: they have no remote named '$($lacking -join "', '")'.")
        }
        Save-StrongboxLocalSecret -Name 'rclone-config' -Bytes ([System.Text.Encoding]::UTF8.GetBytes($settings))
    }

    Update-StrongboxBackupConfig -Edit {
        param($config)
        $same = @($config.places | Where-Object { $_.kind -ceq $newPlace.kind -and $_.target -ceq $newPlace.target -and $_.folder -ceq $newPlace.folder })
        if ($same) { $same[0].direction = $newPlace.direction } else { $config.places += $newPlace }
        $config
    }
}

function Read-StrongboxRcloneSettings {
    # Not a parameter, because an argument shows in the list of processes.
    if (-not [Console]::IsInputRedirected) {
        throw (New-StrongboxError -Id 'StrongboxPlaceRefused' -Category InvalidArgument -Message 'Nothing was saved: pipe the settings of rclone, the text of its rclone.conf, to this command.')
    }
    # The reader leaves out a byte order mark, which rclone would take for a part of the first line.
    [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd()
}
