function New-StrongboxPageToken {
    <#
    .SYNOPSIS
        Makes a new token for the web page and puts it on the clipboard for 60 seconds.
    .DESCRIPTION
        For a person at a terminal only. The earlier token stops working. Only the new token's hash is stored, and the token
        itself is never printed.
    #>
    [CmdletBinding()]
    param()
    $ErrorActionPreference = 'Stop'
    if (-not (Test-StrongboxInteractive)) {
        throw (New-StrongboxError -Id 'StrongboxPageTokenRefused' -Category PermissionDenied -Message "No token was made: only a person at a terminal can make the web page's token, and nobody is at one. Git Bash's own window does not count as a terminal: use PowerShell or Windows Terminal.")
    }
    if ($env:CLAUDECODE -eq '1') {
        throw (New-StrongboxError -Id 'StrongboxPageTokenRefused' -Category PermissionDenied -Message "No token was made: this terminal was started by Claude Code, and only a person can make the web page's token. Open a terminal yourself and run it there.")
    }
    $storeHome = Get-StrongboxHome
    if (-not [IO.Directory]::Exists([IO.Path]::Combine($storeHome, 'store'))) { throw (New-StrongboxStoreAbsentError -StoreHome $storeHome) }

    $seconds = 60
    $token = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
    $note = [ordered]@{ hash = Get-StrongboxPageTokenHash -Token $token; made = Get-StrongboxNow } | ConvertTo-Json
    try {
        # Copied first, so that a clipboard that refuses the token leaves the earlier one working.
        Set-StrongboxClipboard -Value $token -MarksRequired
        $path = Get-StrongboxPageTokenPath
        try {
            Write-StrongboxFile -Path $path -Bytes $script:StrongboxUtf8.GetBytes($note)
        } catch {
            throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Message "No token was made, and any earlier one still works: '$path' could not be written or replaced ($($_.Exception.GetBaseException().GetType().Name)).")
        }
        Write-Host "The new token is on the clipboard for $seconds seconds. Paste it into the web page now. The earlier token no longer works."
        Start-Sleep -Seconds $seconds
    } finally {
        # Runs after Ctrl+C too.
        if (-not (Clear-StrongboxClipboardKey -Key $token)) {
            [Console]::Error.WriteLine('Strongbox: the clipboard could not be cleared, so it may still hold the token. Copy something else now.')
        }
    }
    Write-Host 'The token is no longer on the clipboard.'
}
