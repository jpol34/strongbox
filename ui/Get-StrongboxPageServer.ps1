function Get-StrongboxPageServer {
    <#
    .SYNOPSIS
        Returns the Process, Port and Address of each running web page server.
    .DESCRIPTION
        A server is a PowerShell process that has Start-StrongboxUi.ps1 in its command line and listens on 127.0.0.1. One
        that also redirects port 80 to HTTPS gives one row, with its HTTPS port.
    .PARAMETER Port
        Only the servers that listen on one of these ports. The one that redirects port 80 counts for 80 too.
    #>
    param([int[]] $Port)
    $listeners = Get-NetTCPConnection -State Listen -LocalAddress '127.0.0.1' -ErrorAction SilentlyContinue | Group-Object -Property OwningProcess
    if (-not $listeners) { return }
    $servers = Get-CimInstance -ClassName Win32_Process -Filter "Name = 'pwsh.exe' OR Name = 'powershell.exe'" |
        Where-Object CommandLine -Match '(?<![\w-])Start-StrongboxUi\.ps1(?![\w.-])'
    foreach ($server in $servers) {
        $ports = @(($listeners | Where-Object Name -EQ "$($server.ProcessId)").Group.LocalPort | Where-Object { $_ })
        if (-not $ports -or ($Port -and -not ($ports | Where-Object { $_ -in $Port }))) { continue }
        $process = Get-Process -Id $server.ProcessId -ErrorAction SilentlyContinue
        if (-not $process) { continue }
        [pscustomobject]@{ Process = $process; Port = [int]($ports | Measure-Object -Maximum).Maximum; Address = '127.0.0.1' }
    }
}
