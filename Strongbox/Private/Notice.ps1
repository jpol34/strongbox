function ConvertTo-StrongboxTime {
    # The time in a text that Get-StrongboxNow wrote, or null.
    param([string] $Text)
    $time = [datetime]::MinValue
    if ([datetime]::TryParseExact($Text, 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind', [ref] $time)) { $time.ToUniversalTime() }
}

function Get-StrongboxBackupProblem {
    <#
    .SYNOPSIS
        Returns one line when backups are overdue or failing, and nothing when they are well or were never set up.
    .DESCRIPTION
        The line names every reason. A file that is damaged or cannot be opened is a reason too.
    #>
    $ErrorActionPreference = 'Stop'
    $storeHome = Get-StrongboxHome
    $configPath, $keysPath, $statePath, $duePath = 'config.json', 'backup-keys.json', 'backup-state.json', 'backup-due' | ForEach-Object { [IO.Path]::Combine($storeHome, $_) }
    if (-not [IO.File]::Exists($configPath)) { return }
    $now = [datetime]::UtcNow
    $show = { param($Time) $Time.ToLocalTime().ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) }

    $reasons = @(
        if (-not [IO.File]::Exists($keysPath)) { "There are no backup keys, so no backup can be made. Run 'strongbox backup key' in a terminal." }

        $since = $null
        try {
            $null = Read-StrongboxBackupHost -StoreHome $storeHome
            $since = ConvertTo-StrongboxTime (Read-StrongboxNoteFile -Path $configPath -Fields 'since').since
            if (-not $since) { "The file '$configPath' does not say when backups were set up. Delete it, then run 'strongbox backup host <host>'." }
        } catch { $_.Exception.Message }

        $state = $lastDaily = $null
        try {
            $state = (Read-StrongboxNoteFile -Path $statePath -Fields $script:StrongboxStateFields) ?? @{}
            $lastDaily = ConvertTo-StrongboxTime $state.lastDailyAt
            if ($state.lastDailyAt -and -not $lastDaily) { $state = $null }
        } catch { $state = $null }
        if (-not $state) { "How the last backups went is unknown, because '$statePath' is damaged or cannot be opened." }

        $errorPath = [IO.Path]::Combine($storeHome, $script:StrongboxDailyErrorFile)
        try {
            $note = Read-StrongboxNoteFile -Path $errorPath -Fields 'at', 'lastDailyError', 'olderDailyError', 'olderError'
            if ($note -and -not $note.lastDailyError) { throw 'No reason.' }
        } catch {
            $note = @{
                lastDailyError = "The reason is unknown, because '$errorPath' is damaged or cannot be opened."
                olderDailyError = $state.lastDailyError
                olderError = $state.lastError
            }
        }
        if ($note) {
            # A note that could not be removed must not hide a later good run or a later error. Windows tells the time of a
            # file that cannot be read too. A good run noted in the future says nothing about what came later.
            $at = (ConvertTo-StrongboxTime $note.at) ?? [IO.File]::GetLastWriteTimeUtc($errorPath)
            $isOld = $lastDaily -and $lastDaily -le $now -and $at -le $lastDaily
            if ($isOld -or ($state.lastDailyError -and $state.lastDailyError -cne $note.olderDailyError)) { $note = $null }
        }
        $dailyError = $note ? $note.lastDailyError : $state.lastDailyError
        if ($dailyError) { "The last daily backup run failed: $dailyError" }

        $noted = @($since, $lastDaily) -ne $null
        if ($state -and $noted) {
            # A time noted while the clock was wrong must not keep this quiet for years.
            $latest = $noted | Where-Object { ($_ - $now).TotalDays -le 3 } | Sort-Object | Select-Object -Last 1
            if (-not $latest) {
                "No daily backup run is known to have gone well: the times noted lie in the future."
            } elseif (($now - $latest).TotalDays -gt 3) {
                "No daily backup run has gone well since $($latest -eq $since ? 'backups were set up on ' : '')$(& $show $latest)."
            }
        }

        try {
            $due = Read-StrongboxBackupDue -StoreHome $storeHome
            if ($due) {
                $owed = ConvertTo-StrongboxTime $due.since
                if (-not $owed) { throw 'No time.' }
                if ([Math]::Abs(($now - $owed).TotalDays) -gt 1) {
                    "A backup has been owed since $(& $show $owed)."
                    $lastError = $state.lastError
                    if ($note -and (-not $lastError -or $lastError -ceq $note.olderError)) { $lastError = $dailyError }
                    if ($state -and -not $lastError) {
                        'No run has reported a failure, so one may be stuck. Restarting Windows ends it.'
                    } elseif ($lastError -cne $dailyError) {
                        "The last try failed: $lastError"
                    }
                }
            }
        } catch { "Whether a backup is owed is unknown, because '$duePath' is damaged or cannot be opened." }
    )
    # What ssh said may have several lines.
    if ($reasons) { ($reasons -join ' ' -replace '[\s\p{Cc}]+', ' ').Trim() }
}

# Runs in Windows PowerShell, because PowerShell 7 cannot reach this part of Windows. The long name is that of Windows
# PowerShell itself: Windows shows notifications only for a program in the start menu.
$script:StrongboxToastScript = @'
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
'@

function Show-StrongboxNotification {
    # Raises a Windows notification. Throws when Windows refuses it.
    param([Parameter(Mandatory)][string] $Text)
    $ErrorActionPreference = 'Stop'
    $start = [Diagnostics.ProcessStartInfo]::new([IO.Path]::Combine([Environment]::SystemDirectory, 'WindowsPowerShell\v1.0\powershell.exe'))
    foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', $script:StrongboxToastScript) { $start.ArgumentList.Add($argument) }
    $start.Environment['STRONGBOX_TOAST'] = "<toast><visual><binding template=`"ToastGeneric`"><text>Strongbox</text><text>$([Security.SecurityElement]::Escape($Text))</text></binding></visual></toast>"
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        # The scheduler starts no daily run while the last one still waits here.
        $isDone = $process.WaitForExit(60000)
        if (-not $isDone) { $process.Kill($true) }
        if (-not $isDone -or $process.ExitCode -ne 0) {
            throw (New-StrongboxError -Id 'StrongboxNotificationFailed' -Category NotSpecified -Message 'The notification could not be shown.')
        }
    } finally { $process.Dispose() }
}
