function New-StrongboxRecoveryKey {
    <#
    .SYNOPSIS
        Makes the key that opens the backups when every device is lost, and shows it once to copy onto two sheets.
    .DESCRIPTION
        The public half is saved after the key was typed back from both sheets. The private half is
        shown on the terminal and kept nowhere. Returns PublicKey, Fingerprint and Replaced, the
        fingerprint of the key before it, or nothing when the person stopped.

        -Check reads a typed key and returns whether it is the private half of the saved key. It
        returns nothing when the person stopped, and changes nothing.
    #>
    [CmdletBinding(DefaultParameterSetName = 'New')]
    param(
        [Parameter(ParameterSetName = 'New')] [switch] $Replace,
        [Parameter(ParameterSetName = 'Check')] [switch] $Check
    )
    $ErrorActionPreference = 'Stop'
    Assert-StrongboxPersonAtTerminal
    if ($Check) { Test-StrongboxTypedRecoveryKey } else { Add-StrongboxRecoveryKey -Replace:$Replace }
}

function Test-StrongboxTerminal {
    -not ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected)
}

function Test-StrongboxInteractiveUser {
    # On Windows, false for a service and for a task that runs without a signed-in user. Linux has no such mark.
    -not $IsWindows -or [Environment]::UserInteractive
}

function Assert-StrongboxPersonAtTerminal {
    # A terminal that a program made for itself, as with ssh -tt or tmux, looks like that of a person.
    $why = if (-not (Test-StrongboxTerminal)) { 'this is not a terminal' }
    elseif (-not (Test-StrongboxInteractiveUser)) { 'this session has no interactive user' }
    elseif ($null -ne $env:CLAUDECODE) { 'Claude started this session' }
    if ($why) {
        throw (New-StrongboxError -Id 'StrongboxPersonNeeded' -Category PermissionDenied -Message "Nothing was done: $why. The recovery key is only for a person at a terminal of their own.")
    }
}

function Add-StrongboxRecoveryKey {
    param([switch] $Replace)
    $ErrorActionPreference = 'Stop'
    $old = (Get-StrongboxBackupConfig).recoveryPublicKey
    if ($old -and -not $Replace) {
        throw (New-StrongboxError -Id 'StrongboxKeyExists' -Category ResourceExists -Message "Nothing was done: there is a recovery key already, with the fingerprint $(Get-StrongboxKeyFingerprint $old). 'strongbox backup key --replace' makes a new one. Backups made until then still need the older sheet, so keep it.")
    }
    $key = New-StrongboxAgeKey
    if (-not (Confirm-StrongboxPaperKey -Key $key.PrivateKey)) { return }
    $isDone = $false
    try {
        Save-StrongboxRecoveryPublicKey -PublicKey $key.PublicKey -Old $old
        $isDone = $true
    } finally {
        # Written past PowerShell's own output, which takes nothing more after Ctrl+C.
        if (-not $isDone) { [Console]::WriteLine((Get-StrongboxSheetAdvice -PublicKey $key.PublicKey) -join ' ') }
    }
}

function Get-StrongboxSheetAdvice {
    # What to do with the sheets after a save that did not end well.
    param([string] $PublicKey)
    $now = try { Get-StrongboxBackupConfig } catch { $null }
    if (-not $now -or $now.recoveryPublicKey -ceq $PublicKey) {
        return "The new key may have been saved or not. Keep all sheets, old and new, until 'strongbox backup key --check' tells which one is right."
    }
    'The new key was not saved. The key you just wrote down opens nothing: cross it out on every sheet.'
    if ($now.recoveryPublicKey) { "The key with the fingerprint $(Get-StrongboxKeyFingerprint $now.recoveryPublicKey) still counts: keep its sheets." }
}

function Test-StrongboxTypedRecoveryKey {
    $ErrorActionPreference = 'Stop'
    $saved = (Get-StrongboxBackupConfig).recoveryPublicKey
    if (-not $saved) {
        throw (New-StrongboxError -Id 'StrongboxKeyMissing' -Category ObjectNotFound -Message 'There is nothing to compare with: this device has no recovery key yet.')
    }
    while ($true) {
        $typed = Read-StrongboxHiddenText -Prompt "Type the key from the sheet, or 'stop'"
        if (Test-StrongboxStopWord $typed) { return }
        $public = Get-StrongboxAgePublicKey -Key $typed
        if ($public) { return $public -ceq $saved }
        Write-Host 'That is not a whole key, so something is mistyped or miswritten. Try again.'
    }
}

function Confirm-StrongboxPaperKey {
    <#
    .SYNOPSIS
        Shows a key once and returns whether it was typed back from both sheets; false means the person stopped.
    .DESCRIPTION
        The key goes past PowerShell's own output, because a transcript records that. Blanks and
        lower case do not matter. The caller sees to it that a person is at the terminal.
    #>
    param([Parameter(Mandatory)] [securestring] $Key)
    $ErrorActionPreference = 'Stop'
    Write-Host 'Write this key by hand on two sheets of paper. It is shown only once.'
    try {
        [Console]::Write((Format-StrongboxPaperKey -Key $Key))
        $answer = Read-StrongboxHiddenText -Prompt "Press Enter when it is on both sheets, or type 'stop'"
    } finally {
        # Screen, scroll-back, cursor to the top. In this order, because clearing the screen can fill the scroll-back.
        [Console]::Write("`e[2J`e[3J`e[H")
    }
    if (Test-StrongboxStopWord $answer) { return $false }

    foreach ($sheet in 'first', 'second') {
        while ($true) {
            $typed = Read-StrongboxHiddenText -Prompt "Type the key from the $sheet sheet, or 'stop'"
            if (Test-StrongboxStopWord $typed) { return $false }
            if ((ConvertTo-StrongboxPlainKey $typed) -ceq (ConvertTo-StrongboxPlainKey $Key)) { break }
            Write-Host "That is not the key. Try again. If the $sheet sheet itself is wrong, type 'stop' and start over with a new key."
        }
        Write-Host "The $sheet sheet is right."
    }
    $true
}

function Format-StrongboxPaperKey {
    # Groups of four, five to a line.
    param([securestring] $Key)
    $groups = @([regex]::Matches((ConvertTo-StrongboxPlainKey $Key), '.{1,4}').Value)
    $lines = for ($i = 0; $i -lt $groups.Count; $i += 5) { '    ' + ($groups[$i..([Math]::Min($i + 4, $groups.Count - 1))] -join ' ') }
    $newLine = [Environment]::NewLine
    $newLine + ($lines -join $newLine) + $newLine + $newLine
}

function Read-StrongboxHiddenText {
    param([string] $Prompt)
    Read-Host -Prompt $Prompt -AsSecureString
}

function ConvertTo-StrongboxPlainKey {
    # The key as text, without blanks and in capitals.
    param([securestring] $Key)
    ([System.Net.NetworkCredential]::new('', $Key).Password -replace '\s').ToUpperInvariant()
}

function Test-StrongboxStopWord {
    param([securestring] $Typed)
    # No answer at all means that the terminal is gone.
    $null -eq $Typed -or (ConvertTo-StrongboxPlainKey $Typed) -ceq 'STOP'
}
