$script:StrongboxClipboardSeconds = 30
$script:StrongboxClipboardStartSeconds = 10
$script:StrongboxClipboardClearing = $null

function New-StrongboxClipboardError {
    param([Parameter(Mandatory)][string] $Message)
    New-StrongboxError -Id 'StrongboxClipboardFailed' -Category ResourceUnavailable -Message $Message
}

function Install-StrongboxWin32ClipboardType {
    # Set-Clipboard cannot set the formats that keep a value out of the clipboard history and the cloud, so these calls do.
    if ('StrongboxWin32Clipboard' -as [type]) { return }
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
'@
}

function New-StrongboxClipboardBlock {
    # Returns a handle to movable global memory that holds the bytes. The clipboard takes no other kind.
    param([Parameter(Mandatory)][byte[]] $Bytes)
    $movable = 0x0002
    $handle = [StrongboxWin32Clipboard]::GlobalAlloc($movable, [UIntPtr]::new([uint64]$Bytes.Length))
    if ($handle -eq [IntPtr]::Zero) { throw (New-StrongboxClipboardError 'Nothing was copied: Windows gave no memory for the clipboard.') }
    $pointer = [StrongboxWin32Clipboard]::GlobalLock($handle)
    if ($pointer -eq [IntPtr]::Zero) {
        $null = [StrongboxWin32Clipboard]::GlobalFree($handle)
        throw (New-StrongboxClipboardError 'Nothing was copied: Windows could not lock the memory for the clipboard.')
    }
    [Runtime.InteropServices.Marshal]::Copy($Bytes, 0, $pointer, $Bytes.Length)
    $null = [StrongboxWin32Clipboard]::GlobalUnlock($handle)
    $handle
}

function Set-StrongboxClipboardWindows {
    # With -MarksRequired, a value that Windows may keep in its history does not stay on the clipboard.
    param([Parameter(Mandatory)][string] $Value, [switch] $MarksRequired)
    Install-StrongboxWin32ClipboardType
    $unicodeText = 13

    # Another program, such as a clipboard manager, can hold the clipboard for a moment.
    $opened = $false
    for ($i = 0; $i -lt 5 -and -not $opened; $i++) {
        $opened = [StrongboxWin32Clipboard]::OpenClipboard([IntPtr]::Zero)
        if (-not $opened) { Start-Sleep -Milliseconds 100 }
    }
    if (-not $opened) { throw (New-StrongboxClipboardError 'Nothing was copied: another program is holding the clipboard. Try again.') }

    # Windows owns a block once SetClipboardData accepts it. The rest are freed here.
    $owned = [Collections.Generic.List[IntPtr]]::new()
    try {
        $null = [StrongboxWin32Clipboard]::EmptyClipboard()

        $block = New-StrongboxClipboardBlock -Bytes ([Text.Encoding]::Unicode.GetBytes("$Value`0"))
        $owned.Add($block)
        if ([StrongboxWin32Clipboard]::SetClipboardData($unicodeText, $block) -eq [IntPtr]::Zero) {
            throw (New-StrongboxClipboardError 'Nothing was copied: Windows refused the text for the clipboard.')
        }
        $null = $owned.Remove($block)

        foreach ($formatName in 'CanIncludeInClipboardHistory', 'CanUploadToCloudClipboard') {
            $format = [StrongboxWin32Clipboard]::RegisterClipboardFormat($formatName)
            $block = [IntPtr]::Zero
            try {
                $block = New-StrongboxClipboardBlock -Bytes ([BitConverter]::GetBytes([int32]0))
                $owned.Add($block)
            } catch { }
            if ($block -eq [IntPtr]::Zero -or [StrongboxWin32Clipboard]::SetClipboardData($format, $block) -eq [IntPtr]::Zero) {
                if ($MarksRequired) {
                    # No other program can have read the value, because the clipboard has been open here all along.
                    $null = [StrongboxWin32Clipboard]::EmptyClipboard()
                    throw (New-StrongboxClipboardError "Nothing was copied: Windows refused the clipboard mark '$formatName', which keeps a value out of its clipboard history and the cloud.")
                }
                # The value is already on the clipboard, so the copy stands.
                [Console]::Error.WriteLine("Strongbox: the clipboard mark '$formatName' could not be set, so Windows may keep the copied value in its clipboard history or sync it.")
                continue
            }
            $null = $owned.Remove($block)
        }
    } finally {
        foreach ($block in $owned) { $null = [StrongboxWin32Clipboard]::GlobalFree($block) }
        $null = [StrongboxWin32Clipboard]::CloseClipboard()
    }
}

function Set-StrongboxClipboard {
    # An empty value clears the clipboard. That path calls no other function of this module, because the clearing has none.
    param([string] $Value, [switch] $MarksRequired)
    $ErrorActionPreference = 'Stop'
    if ($Value.Length -gt 0) { Set-StrongboxClipboardWindows -Value $Value -MarksRequired:$MarksRequired } else { Set-Clipboard -Value '' }
}

function Get-StrongboxClipboard {
    $text = Get-Clipboard -Raw -ErrorAction SilentlyContinue
    # Get-Clipboard gives no text and no error while another program holds the clipboard, so opening it tells the two apart.
    if (-not $text -and ('StrongboxWin32Clipboard' -as [type])) {
        if (-not [StrongboxWin32Clipboard]::OpenClipboard([IntPtr]::Zero)) { throw 'Another program is holding the clipboard.' }
        $null = [StrongboxWin32Clipboard]::CloseClipboard()
    }
    $text
}

function Start-StrongboxClipboardClearing {
    # Starts the clearing of the clipboard and returns it. It waits for $Shared.Copied, then for $Shared.Deadline.
    # It has a runspace of its own, because thread jobs queue behind the session's other ones.
    param([Parameter(Mandatory)][hashtable] $Shared)
    $script = @"
param(`$Shared)
function Set-StrongboxClipboard { ${function:Set-StrongboxClipboard} }
function Get-StrongboxClipboard { ${function:Get-StrongboxClipboard} }

"@ + {
        try {
            $Shared.Started.Set()
            $Shared.Copied.Wait()
            if ($null -eq $Shared.Value) { return }
            if ($Shared.Deadline) {
                $left = ($Shared.Deadline - [datetime]::UtcNow).TotalMilliseconds
                if ($left -gt 0) { Start-Sleep -Milliseconds $left }
            }
            # Set-Clipboard fails without an error while another program holds the clipboard, so each try reads it again.
            $there = [bool]$Shared.Deadline
            for ($i = 0; $i -lt 20; $i++) {
                try {
                    if (-not [string]::Equals((Get-StrongboxClipboard), $Shared.Value, 'Ordinal')) { return }
                    $there = $true
                    Set-StrongboxClipboard -Value ''
                    if (-not [string]::Equals((Get-StrongboxClipboard), $Shared.Value, 'Ordinal')) { return }
                } catch { }
                Start-Sleep -Milliseconds 500
            }
            # A copy that failed, on a clipboard nobody could read since, most likely never arrived.
            if ($there) { [Console]::Error.WriteLine('Strongbox: the clipboard could not be cleared, so it may still hold the copied value.') }
        } finally { $Shared.Value = $null }
    }.ToString()
    $clearing = [powershell]::Create()
    $null = $clearing.AddScript($script).AddArgument($Shared).BeginInvoke()
    $clearing
}

function Copy-StrongboxValue {
    # Copies a value, and clears it after a while if the clipboard still holds it. Copies nothing unless the clearing runs.
    param([Parameter(Mandatory)][string] $Value, [switch] $MarksRequired)
    $ErrorActionPreference = 'Stop'
    $seconds = $script:StrongboxClipboardSeconds
    $shared = @{ Value = $null; Deadline = $null; Started = [Threading.ManualResetEventSlim]::new(); Copied = [Threading.ManualResetEventSlim]::new() }
    try {
        $clearing = Start-StrongboxClipboardClearing -Shared $shared
        if (-not $shared.Started.Wait([timespan]::FromSeconds($script:StrongboxClipboardStartSeconds))) {
            throw (New-StrongboxClipboardError 'Nothing was copied: the task that clears the clipboard afterwards did not start. Try again.')
        }
        # Set before the copy, so that a copy stopped halfway with Ctrl+C is cleared too.
        $shared.Value = $Value
        Set-StrongboxClipboard -Value $Value -MarksRequired:$MarksRequired
        $shared.Deadline = [datetime]::UtcNow.AddSeconds($seconds)
    } finally {
        # Without a deadline, the clearing clears at once whatever of the value a failed copy left.
        $shared.Copied.Set()
    }

    # The clearing of an earlier copy would cut this one's time short when both hold the same value.
    if ($script:StrongboxClipboardClearing) { $script:StrongboxClipboardClearing.Dispose() }
    $script:StrongboxClipboardClearing = $clearing
    [Console]::Error.WriteLine("Copied to the clipboard. It clears in $seconds s, unless this PowerShell session is closed first.")
}
