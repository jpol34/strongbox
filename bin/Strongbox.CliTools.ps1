# What the files in bin/commands share: the interactive check, the gate, prompts and the clipboard.

function Test-InteractiveTerminal {
    -not ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected)
}

$script:SandboxSecretName = 'tools.StrongboxSelfTest'

function Assert-StrongboxNonInteractiveGate {
    <#
    Shared gate: prevents a script or automated agent from grabbing/ingesting a real secret when
    it's only trying to verify a command works. The sandbox secret is always safe to touch;
    anything else requires either a real interactive terminal (a human consciously typing this)
    or an explicit --real flag. $Verb is just the action name for the thrown message (e.g.
    'reveal', 'read the clipboard for', 'prompt for').
    #>
    param([string] $Name, [string[]] $ArgList, [string] $Verb)
    if ($Name -eq $script:SandboxSecretName) { return }
    if (Test-InteractiveTerminal) { return }
    if ($ArgList -contains '--real') { return }
    throw "Refusing to $Verb '$Name' in a non-interactive session without --real. Use '$script:SandboxSecretName' to test commands safely, or pass --real if you genuinely mean this one."
}

function Assert-RevealAllowed {
    param([string] $Name, [string[]] $ArgList)
    Assert-StrongboxNonInteractiveGate -Name $Name -ArgList $ArgList -Verb 'reveal'
}

function Assert-ClipboardReadAllowed {
    # Clipboard content is ambient - whatever happens to be sitting there - so an automated
    # caller shouldn't be able to silently ingest it any more than it should silently reveal a
    # real secret.
    param([string] $Name, [string[]] $ArgList)
    Assert-StrongboxNonInteractiveGate -Name $Name -ArgList $ArgList -Verb 'read the clipboard for'
}

function Assert-InteractivePromptAllowed {
    # Same gate, for the bare masked-prompt path: a non-interactive caller that omitted a value
    # entirely should get a fast, clear error, not a Read-Host call that hangs (or silently reads
    # garbage) against a non-terminal stdin.
    param([string] $Name, [string[]] $ArgList)
    Assert-StrongboxNonInteractiveGate -Name $Name -ArgList $ArgList -Verb 'prompt for'
}

$script:StrongboxSetFlagNames = '--rotation-days', '--owner', '--scope', '--project', '--from-clipboard'

function Test-StrongboxPositionalValueGiven {
    <#
    True when $Rest[1] is an actual positional value (including the '-' stdin sentinel) rather
    than the next recognized flag - i.e. the value was omitted and 'set' should fall through to
    --from-clipboard/interactive-prompt handling. Matches known flag names exactly rather than a
    '--*' wildcard, so a literal secret value that happens to start with '--' (e.g. a token) is
    still treated as the given value, not misread as "no value given".
    #>
    param([string[]] $Rest)
    $Rest.Count -gt 1 -and $Rest[1] -notin $script:StrongboxSetFlagNames
}

function ConvertFrom-StrongboxSecureString {
    param([System.Security.SecureString] $SecureString)
    $ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($SecureString)
    try {
        [System.Runtime.InteropServices.Marshal]::PtrToStringUni($ptr)
    } finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptr)
    }
}

function Read-StrongboxStdinValue {
    # Its own function purely so it's mockable in tests, rather than calling [Console]::In directly.
    [Console]::In.ReadToEnd().TrimEnd("`r", "`n")
}

function Get-StrongboxOptionValue {
    # The word after an option, or $null when the option or that word is missing.
    param([string[]] $ArgList, [string] $Option)
    $index = [array]::IndexOf($ArgList, $Option)
    if ($index -ge 0 -and $ArgList.Count -gt $index + 1) { return $ArgList[$index + 1] }
}

function ConvertTo-DisplayTable {
    param($InputObject)
    $InputObject | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
}

function Install-StrongboxWin32ClipboardType {
    # Compiled lazily (only when a real-value clipboard write actually happens - reveal or set
    # --from-clipboard) rather than unconditionally at script startup, so 'strongbox list'/'get'/
    # etc. on Windows don't pay the Add-Type compile cost for a type they never use.
    if ('StrongboxWin32Clipboard' -as [type]) { return }
    # Legacy Win32 clipboard API, used only so a real secret value written to the clipboard can
    # also carry the two extra formats Windows documents for opting a write out of Clipboard
    # History (Win+V) and cloud clipboard sync - Set-Clipboard has no way to set those. P/Invoke
    # rather than the WinRT DataPackage API: user32/kernel32 are stable from any Win32 process
    # (packaged or not), where WinRT type activation from an unpackaged pwsh.exe has known
    # reliability gaps (confirmed empirically: Clipboard.IsHistoryEnabled() fails to load its
    # WinRT type from this script's own pwsh process).
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class StrongboxWin32Clipboard {
    [DllImport("user32.dll", SetLastError = true)] public static extern bool OpenClipboard(IntPtr hWndNewOwner);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool CloseClipboard();
    [DllImport("user32.dll", SetLastError = true)] public static extern bool EmptyClipboard();
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SetClipboardData(uint uFormat, IntPtr hMem);
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern uint RegisterClipboardFormat(string lpszFormat);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalAlloc(uint uFlags, UIntPtr dwBytes);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalLock(IntPtr hMem);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GlobalUnlock(IntPtr hMem);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalFree(IntPtr hMem);
}
'@ -ErrorAction Stop
}

function New-StrongboxClipboardBlock {
    # Allocates a moveable global memory block, copies $Bytes into it, and returns the handle.
    # Throws (rather than silently proceeding with a null pointer) if either GlobalAlloc or
    # GlobalLock fails.
    param([byte[]] $Bytes)
    $GMEM_MOVEABLE = 0x0002
    $hMem = [StrongboxWin32Clipboard]::GlobalAlloc($GMEM_MOVEABLE, [UIntPtr]::new([uint64]$Bytes.Length))
    if ($hMem -eq [IntPtr]::Zero) { throw "GlobalAlloc failed while writing to the clipboard." }
    $ptr = [StrongboxWin32Clipboard]::GlobalLock($hMem)
    if ($ptr -eq [IntPtr]::Zero) {
        [StrongboxWin32Clipboard]::GlobalFree($hMem) | Out-Null
        throw "GlobalLock failed while writing to the clipboard."
    }
    [System.Runtime.InteropServices.Marshal]::Copy($Bytes, 0, $ptr, $Bytes.Length)
    [StrongboxWin32Clipboard]::GlobalUnlock($hMem) | Out-Null
    return $hMem
}

function Set-StrongboxClipboardWindows {
    <#
    Writes $Value to the clipboard as CF_UNICODETEXT, plus two extra clipboard formats Windows
    documents for legacy (non-WinRT) apps to opt out of Clipboard History and cloud clipboard
    sync: "CanIncludeInClipboardHistory" and "CanUploadToCloudClipboard", each a 4-byte DWORD of
    0 (excluded). Only used for real secret values - clearing to an empty string has nothing to
    protect, so that path stays on plain Set-Clipboard (see Set-StrongboxClipboard below).
    #>
    param([string] $Value)
    Install-StrongboxWin32ClipboardType
    $CF_UNICODETEXT = 13
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($Value + "`0")

    # OpenClipboard can transiently fail while another app (a clipboard manager, a screenshot
    # tool, Windows' own History service) briefly holds it - Set-Clipboard retries internally, so
    # match that instead of throwing on the first failure.
    $opened = $false
    for ($i = 0; $i -lt 5 -and -not $opened; $i++) {
        $opened = [StrongboxWin32Clipboard]::OpenClipboard([IntPtr]::Zero)
        if (-not $opened) { Start-Sleep -Milliseconds 100 }
    }
    if (-not $opened) { throw "Could not open the clipboard after several attempts (another app may be holding it)." }

    $allocated = [System.Collections.Generic.List[IntPtr]]::new()
    try {
        [StrongboxWin32Clipboard]::EmptyClipboard() | Out-Null

        $hMem = New-StrongboxClipboardBlock -Bytes $bytes
        $allocated.Add($hMem)
        if ([StrongboxWin32Clipboard]::SetClipboardData($CF_UNICODETEXT, $hMem) -eq [IntPtr]::Zero) {
            throw "SetClipboardData failed while writing the clipboard value."
        }
        $allocated.Remove($hMem) | Out-Null   # ownership transferred to the system on success

        foreach ($formatName in 'CanIncludeInClipboardHistory', 'CanUploadToCloudClipboard') {
            $fmt = [StrongboxWin32Clipboard]::RegisterClipboardFormat($formatName)
            $flagMem = New-StrongboxClipboardBlock -Bytes ([System.BitConverter]::GetBytes([int32]0))
            $allocated.Add($flagMem)
            if ([StrongboxWin32Clipboard]::SetClipboardData($fmt, $flagMem) -eq [IntPtr]::Zero) {
                # Best-effort: the real value is already on the clipboard, so don't fail the
                # whole write over a missed history-exclusion flag - just warn and move on.
                Write-Warning "Could not set the '$formatName' clipboard-history exclusion flag."
                continue
            }
            $allocated.Remove($flagMem) | Out-Null
        }
    } finally {
        # Anything still in $allocated means its SetClipboardData call never succeeded - free it
        # rather than leaking it, since ownership never actually transferred to the system.
        foreach ($leftover in $allocated) { [StrongboxWin32Clipboard]::GlobalFree($leftover) | Out-Null }
        [StrongboxWin32Clipboard]::CloseClipboard() | Out-Null
    }
}

function Set-StrongboxClipboard {
    param([string] $Value)
    if ($IsWindows) {
        if ($Value) {
            Set-StrongboxClipboardWindows -Value $Value
        } else {
            # Nothing to protect from history when clearing to empty - keep this on the plain
            # cmdlet so Set-ClipboardWithAutoClear's ThreadJob (which only ever clears) doesn't
            # need to re-declare the Add-Type'd P/Invoke class in its -InitializationScript.
            Set-Clipboard -Value $Value
        }
        return
    }
    # No universal clipboard cmdlet on Linux - shell out to whichever tool is actually
    # available (Wayland vs. X11, or neither on a headless box).
    foreach ($tool in 'wl-copy', 'xclip', 'xsel') {
        if (Get-Command $tool -ErrorAction SilentlyContinue) {
            $args = switch ($tool) {
                'xclip' { '-selection', 'clipboard' }
                'xsel' { '--clipboard', '--input' }
                default { @() }
            }
            $Value | & $tool @args
            return
        }
    }
    throw "No clipboard tool found (tried wl-copy, xclip, xsel). Install one, or use --stdout instead."
}

function Get-StrongboxClipboard {
    if ($IsWindows) { return Get-Clipboard -Raw -ErrorAction SilentlyContinue }
    # Same tool-preference order as Set-StrongboxClipboard - reading back with a different tool
    # than what wrote it can hit a different clipboard backend (X11 vs. Wayland) and never see
    # the value that was actually set.
    foreach ($tool in 'wl-paste', 'xclip', 'xsel') {
        if (Get-Command $tool -ErrorAction SilentlyContinue) {
            $args = switch ($tool) {
                'xclip' { '-selection', 'clipboard', '-o' }
                'xsel' { '--clipboard' }
                default { @() }
            }
            return (& $tool @args 2>$null) -join "`n"
        }
    }
    return $null
}

function Resolve-StrongboxSetValue {
    <#
    Resolves the plaintext value for 'strongbox set' from whichever source was used: a literal
    positional value, the '-' stdin sentinel, --from-clipboard, or - when none of those apply - a
    masked interactive prompt.
    #>
    param(
        [string] $Name,
        [string] $PositionalValue,
        [string[]] $ArgList,
        [switch] $PositionalValueGiven
    )
    if ($ArgList -contains '--from-clipboard') {
        Assert-ClipboardReadAllowed -Name $Name -ArgList $ArgList
        $value = Get-StrongboxClipboard
        if (-not $value) { throw "Clipboard is empty or unreadable." }
        Set-StrongboxClipboard -Value ''
        Write-Host "Note: the app you copied '$Name' from may already have left its own copy in Windows Clipboard History / cloud clipboard sync - Strongbox cannot retroactively scrub that." -ForegroundColor Yellow
        return $value
    }
    if ($PositionalValueGiven -and $PositionalValue -eq '-') {
        return Read-StrongboxStdinValue
    }
    if ($PositionalValueGiven) {
        return $PositionalValue
    }
    Assert-InteractivePromptAllowed -Name $Name -ArgList $ArgList
    $secure = Read-Host -AsSecureString "Value for '$Name'"
    return ConvertFrom-StrongboxSecureString -SecureString $secure
}

function Set-ClipboardWithAutoClear {
    param([string] $Value, [int] $ClearAfterSeconds = 30)
    Set-StrongboxClipboard -Value $Value
    Write-Host "Copied to clipboard (clears in ${ClearAfterSeconds}s - best-effort: won't fire if you close this shell first)."
    # Start-ThreadJob runs in its own runspace, which doesn't inherit this script's functions -
    # -InitializationScript re-declares them there from their own (already-defined) bodies.
    $initScript = [scriptblock]::Create(@"
function Set-StrongboxClipboard { ${function:Set-StrongboxClipboard} }
function Get-StrongboxClipboard { ${function:Get-StrongboxClipboard} }
"@)
    Start-ThreadJob -InitializationScript $initScript -ScriptBlock {
        param($Expected, $Delay)
        Start-Sleep -Seconds $Delay
        try {
            if ((Get-StrongboxClipboard) -eq $Expected) {
                Set-StrongboxClipboard -Value ''
            }
        } catch { }
    } -ArgumentList $Value, $ClearAfterSeconds | Out-Null
}
