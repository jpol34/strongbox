# Scripts outside the module load this file by itself, so it uses no other file of the module.

function Invoke-StrongboxToast {
    # Runs the program that shows a notification. Throws when it fails or hangs.
    param(
        [Parameter(Mandatory)] [Diagnostics.ProcessStartInfo] $Start,
        [int] $Milliseconds = 60000
    )
    $message = 'The notification could not be shown.'
    $cause = $process = $null
    try {
        $process = [Diagnostics.Process]::Start($Start)
        if (-not $process.WaitForExit($Milliseconds)) {
            $process.Kill($true)
            $process.WaitForExit()
        } elseif ($process.ExitCode -eq 0) {
            return
        } elseif ($process.ExitCode -eq 3) {
            $message = 'The notification could not be shown, because notifications are switched off in Windows for all programs or for Windows PowerShell.'
        }
    } catch {
        $cause = $_.Exception
    } finally {
        if ($process) { $process.Dispose() }
    }
    throw [Management.Automation.ErrorRecord]::new(
        [InvalidOperationException]::new($message, $cause), 'StrongboxNotificationFailed', 'NotSpecified', $null)
}

function Show-StrongboxNotification {
    <#
    .SYNOPSIS
        Raises a Windows notification, and writes the text to stderr on Linux.
    .DESCRIPTION
        Throws when the notification cannot be shown. The text holds check names and texts, never a value.
    #>
    param([Parameter(Mandatory)] [string] $Text)
    $ErrorActionPreference = 'Stop'
    if (-not $IsWindows) {
        [Console]::Error.WriteLine($Text)
        return
    }

    # Runs in Windows PowerShell, because PowerShell 7 cannot reach this part of Windows. The long name is that of
    # Windows PowerShell itself: Windows shows notifications only for a program in the start menu.
    # The setting is empty until Windows knows the program as a sender, so it is read after the first notification.
    $script = @'
$ErrorActionPreference = 'Stop'
try {
    $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $xml = [Windows.Data.Xml.Dom.XmlDocument]::new()
    $xml.LoadXml($env:STRONGBOX_TOAST)
    $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
    $notifier = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe')
    $notifier.Show($toast)
} catch { exit 1 }
if ($notifier.Setting -and "$($notifier.Setting)" -ne 'Enabled') { exit 3 }
'@
    # An XML reader turns a bare carriage return into a line feed.
    $escaped = [Security.SecurityElement]::Escape($Text).Replace("`r", '&#13;')
    $start = [Diagnostics.ProcessStartInfo]::new([IO.Path]::Combine([Environment]::SystemDirectory, 'WindowsPowerShell\v1.0\powershell.exe'))
    foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', $script) { $start.ArgumentList.Add($argument) }
    $start.Environment['STRONGBOX_TOAST'] = "<toast><visual><binding template=`"ToastGeneric`"><text>Strongbox</text><text>$escaped</text></binding></visual></toast>"
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    Invoke-StrongboxToast -Start $start
}
