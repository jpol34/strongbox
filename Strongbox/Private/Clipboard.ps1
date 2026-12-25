$script:StrongboxClipboardSeconds = 30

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
    param([Parameter(Mandatory)][string] $Value)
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
            $block = New-StrongboxClipboardBlock -Bytes ([BitConverter]::GetBytes([int32]0))
            $owned.Add($block)
            if ([StrongboxWin32Clipboard]::SetClipboardData($format, $block) -eq [IntPtr]::Zero) {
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
    # An empty value clears the clipboard. That path calls no other function of this module, because the clearing job has none.
    param([string] $Value)
    $ErrorActionPreference = 'Stop'
    if ($Value.Length -gt 0) { Set-StrongboxClipboardWindows -Value $Value } else { Set-Clipboard -Value '' }
}

function Get-StrongboxClipboard {
    Get-Clipboard -Raw -ErrorAction SilentlyContinue
}

function Copy-StrongboxValue {
    # Copies a value, and clears it after a while if the clipboard still holds it.
    param([Parameter(Mandatory)][string] $Value)
    $ErrorActionPreference = 'Stop'
    $seconds = $script:StrongboxClipboardSeconds
    Set-StrongboxClipboard -Value $Value
    [Console]::Error.WriteLine("Copied to the clipboard. It clears in $seconds s, unless this PowerShell session is closed first.")
    # The job runs in a runspace of its own, without this module's functions.
    $functions = [scriptblock]::Create(@"
function Set-StrongboxClipboard { ${function:Set-StrongboxClipboard} }
function Get-StrongboxClipboard { ${function:Get-StrongboxClipboard} }
"@)
    $null = Start-ThreadJob -InitializationScript $functions -ArgumentList $Value, $seconds -ScriptBlock {
        param($Copied, $Delay)
        Start-Sleep -Seconds $Delay
        try {
            if ([string]::Equals((Get-StrongboxClipboard), $Copied, 'Ordinal')) { Set-StrongboxClipboard -Value '' }
        } catch { }
    }
}
