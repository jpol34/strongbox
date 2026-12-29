# Version 1 and the ID of the DPAPI provider, {df9d8cd0-1501-11d1-8c7a-00c04fc297eb}.
$script:StrongboxDpapiStart = '01000000D08C9DDF0115D1118C7A00C04FC297EB'

function Save-StrongboxLocalSecret {
    <#
    .SYNOPSIS
        Keeps the bytes under the name, sealed so that only this user on this device can open them.
    .DESCRIPTION
        A device that cannot seal keeps them in a file only the user can read. One that has sealed
        before never does: there the save throws. The sealed bytes are opened and compared before
        they replace an older file, so a failed save leaves that file as it was.
    #>
    param(
        [Parameter(Mandatory)] [ValidatePattern('\A[a-z0-9]+(-[a-z0-9]+)*\z')] [string] $Name,
        # Untyped, because PowerShell's own conversion error would show the value.
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] $Bytes
    )
    $ErrorActionPreference = 'Stop'
    $refuse = {
        param($Why)
        New-StrongboxError -Id 'StrongboxLocalSecretFailed' -Name $Name -Message "The device secret '$Name' was not saved: $Why".Trim()
    }
    if ($Bytes -isnot [byte[]]) { throw (& $refuse 'it must be a byte array.') }
    # An empty file is one that was cut off, so an empty secret could not be told from a damaged one.
    if (-not $Bytes.Length) { throw (& $refuse 'it is empty.') }

    $folder = Get-StrongboxLocalPath -Item 'local'
    if (-not [System.IO.Directory]::Exists($folder)) { New-StrongboxPrivateFolder -Path $folder }

    $form = @(Get-StrongboxLocalSecretForm)[0]
    if ($form -eq 'cred') {
        $sealing = Test-StrongboxSealing
        if (-not $sealing.Works) {
            if (@([System.IO.Directory]::EnumerateFiles($folder, '*.cred')).Count) {
                throw (& $refuse "this device has sealed secrets before and cannot now. $($sealing.Why)")
            }
            $form = 'plain'
        }
    }
    try {
        $sealed = Protect-StrongboxLocalBytes -Form $form -Name $Name -Bytes $Bytes
        $opened = Unprotect-StrongboxLocalBytes -Form $form -Name $Name -Bytes $sealed
    } catch {
        throw (& $refuse "sealing it failed. $($_.Exception.GetBaseException().Message)")
    }
    if (-not $sealed.Length -or -not [System.Linq.Enumerable]::SequenceEqual([byte[]]$opened, [byte[]]$Bytes)) {
        throw (& $refuse 'what was sealed does not open again.')
    }

    $path = Join-Path $folder "$Name.$form"
    $newFile = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        Write-StrongboxPrivateFile -Path $newFile -Bytes $sealed
        Invoke-StrongboxFileRetry -What "'$path'" -Do { Move-StrongboxManifestFile -From $newFile -To $path -Overwrite $true }
        if ($form -eq 'cred') { [System.IO.File]::Delete((Join-Path $folder "$Name.plain")) }
    } catch {
        throw (& $refuse $_.Exception.GetBaseException().Message)
    } finally {
        [System.IO.File]::Delete($newFile)
    }
}

function Read-StrongboxLocalSecret {
    <#
    .SYNOPSIS
        Returns the bytes kept under the name, or null when there are none.
    .DESCRIPTION
        Throws for a file that is damaged, was sealed under another name, by another user or on
        another device, or cannot be read.
    #>
    param([Parameter(Mandatory)] [ValidatePattern('\A[a-z0-9]+(-[a-z0-9]+)*\z')] [string] $Name)
    $ErrorActionPreference = 'Stop'
    $refuse = {
        param($Why)
        New-StrongboxError -Id 'StrongboxLocalSecretUnusable' -Category InvalidData -Name $Name -Message "The device secret '$Name' cannot be opened: $Why"
    }
    $forms = @(Get-StrongboxLocalSecretForm)
    # The first form again: a save can replace a plain file by a sealed one between the two looks.
    foreach ($form in $forms + $forms[0]) {
        $path = Get-StrongboxLocalPath -Item "local/$Name.$form"
        $kept = try {
            Invoke-StrongboxFileRetry -What "'$path'" -Do { , [System.IO.File]::ReadAllBytes($path) }
        } catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
            continue
        } catch {
            throw (& $refuse $_.Exception.GetBaseException().Message)
        }
        $opened = $null
        $why = try {
            if ($kept.Length) { $opened = Unprotect-StrongboxLocalBytes -Form $form -Name $Name -Bytes $kept }
        } catch {
            $_.Exception.GetBaseException().Message
        }
        if (-not $opened.Length) {
            throw (& $refuse "'$path' is damaged, or was not made under this name by this user on this device. $why".Trim())
        }
        return , [byte[]]$opened
    }
    $null
}

function Get-StrongboxLocalSecretForm {
    # The file endings this system uses, best first.
    $IsWindows ? @('dpapi') : @('cred', 'plain')
}

function Test-StrongboxSealing {
    # Seals a text that is no secret. A program that is there can still lack --user or its service.
    $result = try {
        Invoke-StrongboxTool -Tool systemd-creds -Arguments 'encrypt', '--user', '--name=strongbox-test', '-', '-' -InputBytes ([System.Text.Encoding]::UTF8.GetBytes('not a secret'))
    } catch {
        return [pscustomobject]@{ Works = $false; Why = $_.Exception.Message }
    }
    $works = $result.ExitCode -eq 0 -and $result.Output.Length -gt 0
    [pscustomobject]@{
        Works = $works
        Why   = $works ? '' : "systemd-creds ended with exit code $($result.ExitCode). $($result.ErrorText)".Trim()
    }
}

function Protect-StrongboxLocalBytes {
    param([string] $Form, [string] $Name, [byte[]] $Bytes)
    switch ($Form) {
        'dpapi' { , [System.Security.Cryptography.ProtectedData]::Protect($Bytes, [System.Text.Encoding]::UTF8.GetBytes($Name), 'CurrentUser') }
        'cred' { , (Invoke-StrongboxSealingTool -Do encrypt -Name $Name -Bytes $Bytes) }
        'plain' { , $Bytes }
    }
}

function Unprotect-StrongboxLocalBytes {
    param([string] $Form, [string] $Name, [byte[]] $Bytes)
    switch ($Form) {
        'dpapi' {
            # Windows ignores the ID at the start of what it sealed, so a change there would pass.
            if ([System.Convert]::ToHexString($Bytes, 0, [Math]::Min(20, $Bytes.Length)) -ne $script:StrongboxDpapiStart) { throw 'It is not a file that DPAPI made.' }
            , [System.Security.Cryptography.ProtectedData]::Unprotect($Bytes, [System.Text.Encoding]::UTF8.GetBytes($Name), 'CurrentUser')
        }
        'cred' { , (Invoke-StrongboxSealingTool -Do decrypt -Name $Name -Bytes $Bytes) }
        'plain' { , $Bytes }
    }
}

function Invoke-StrongboxSealingTool {
    param([string] $Do, [string] $Name, [byte[]] $Bytes)
    $result = Invoke-StrongboxTool -Tool systemd-creds -Arguments $Do, '--user', "--name=$Name", '-', '-' -InputBytes $Bytes
    if ($result.ExitCode -ne 0) { throw "systemd-creds ended with exit code $($result.ExitCode)." }
    , $result.Output
}
