@{
    Section = 5
    Order   = 1
    Usage   = @'
  serve start                      Start the web UI server (idempotent - safe if already running)
  serve stop                       Stop it, if running
  serve status                     Show whether it's running and its URL
'@
    Run     = {
        param([string[]] $Rest)
        . (Join-Path $PSScriptRoot '..' '..' 'Get-StrongboxListeningProcess.ps1')

        function Find-StrongboxServerProcess {
            foreach ($port in 443, 80) {
                $proc = Get-StrongboxListeningProcess -Port $port
                if ($proc) {
                    return [pscustomobject]@{ Port = $port; Process = $proc }
                }
            }
            return $null
        }

        $sub = $Rest[0]
        switch ($sub) {
            'start' {
                $existing = Find-StrongboxServerProcess
                if ($existing) {
                    Write-Host "Already running on port $($existing.Port) (PID $($existing.Process.Id))."
                    return
                }
                $uiScript = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' 'ui' 'Start-StrongboxUi.ps1')).Path
                if ($IsWindows) {
                    Start-Process pwsh -ArgumentList '-NoProfile', '-File', $uiScript -WindowStyle Hidden
                } else {
                    # -WindowStyle is Windows-only; Linux has no window to hide - just detach it
                    # from this shell so it keeps running after the CLI command returns.
                    Start-Process pwsh -ArgumentList '-NoProfile', '-File', $uiScript
                }
                # The Pode server takes a couple seconds to bind - poll rather than assume.
                $found = $null
                for ($i = 0; $i -lt 10 -and -not $found; $i++) {
                    Start-Sleep -Seconds 1
                    $found = Find-StrongboxServerProcess
                }
                if ($found) {
                    $scheme = if ($found.Port -eq 443) { 'https' } else { 'http' }
                    Write-Host "Started on $scheme`://strongbox.local (PID $($found.Process.Id))."
                } else {
                    Write-Host "Started, but couldn't confirm it's listening yet - check 'strongbox serve status' shortly." -ForegroundColor Yellow
                }
            }
            'stop' {
                $existing = Find-StrongboxServerProcess
                if (-not $existing) { Write-Host "Not running."; return }
                if ($existing.Process.ProcessName -ne 'pwsh') {
                    Write-Host "Port $($existing.Port) is held by $($existing.Process.ProcessName) (PID $($existing.Process.Id)), not a pwsh process - not stopping something that might not be Strongbox." -ForegroundColor Yellow
                    return
                }
                Stop-Process -Id $existing.Process.Id -Force
                Write-Host "Stopped (was PID $($existing.Process.Id) on port $($existing.Port))."
            }
            'status' {
                $existing = Find-StrongboxServerProcess
                if (-not $existing) { Write-Host "Not running."; return }
                $scheme = if ($existing.Port -eq 443) { 'https' } else { 'http' }
                Write-Host "Running on $scheme`://strongbox.local (PID $($existing.Process.Id), port $($existing.Port))."
            }
            default { throw "Usage: strongbox serve start|stop|status" }
        }
    }
}
