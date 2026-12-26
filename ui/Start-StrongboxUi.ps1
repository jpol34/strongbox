#Requires -Version 7.0
<#
.SYNOPSIS
    Runs the web page's server on 127.0.0.1. Needs the module Pode.
.DESCRIPTION
    Serves HTTPS when New-StrongboxCert.ps1 has made a certificate for the host name, else plain HTTP. Only the page's own
    files are served without the token, which 'strongbox serve token' makes.

    Ctrl+C stops the server. So does setting the named event 'Local\StrongboxPage-<process id>', which also reaches a server
    in a hidden window. Both take a value that the page copied in the last seconds off the clipboard; killing the process
    does not.
#>
param(
    [string] $HostName = 'strongbox.local',
    [int] $Port = 0
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Get-StrongboxPageServer.ps1')

try { Import-Module Pode } catch {
    throw "The web page needs the PowerShell module Pode, and it could not be loaded ($($_.Exception.GetBaseException().GetType().Name)). Run Install-Strongbox.ps1 to install it."
}
# Installed, the module is one folder up; in a checkout it is in Strongbox\.
$modulePath = '..\Strongbox.psd1', '..\Strongbox\Strongbox.psd1' | ForEach-Object { [IO.Path]::GetFullPath($_, $PSScriptRoot) } |
    Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
if (-not $modulePath) { throw "The Strongbox module that belongs to this page is not beside '$PSScriptRoot'. Run Install-Strongbox.ps1." }
Import-Module $modulePath

$cert = Get-ChildItem Cert:\CurrentUser\My -ErrorAction SilentlyContinue |
    Where-Object { $_.Subject -eq "CN=$HostName" -and $_.NotAfter -gt (Get-Date) } |
    Select-Object -First 1
$protocol = if ($cert) { 'Https' } else { 'Http' }
if ($Port -eq 0) { $Port = if ($protocol -eq 'Https') { 443 } else { 80 } }

$portSuffix = if (($protocol -eq 'Https' -and $Port -eq 443) -or ($protocol -eq 'Http' -and $Port -eq 80)) { '' } else { ":$Port" }
$scheme = $protocol.ToLower()
$displayUrl = "$scheme`://$HostName$portSuffix"
$fallbackUrl = "$scheme`://127.0.0.1$portSuffix"
if (-not $cert) {
    Write-Host "No trusted certificate found for $HostName - serving plain HTTP. Run New-StrongboxCert.ps1 for HTTPS." -ForegroundColor DarkYellow
}

function Get-PortHolder {
    # The name and id of the process that keeps this server off a port of 127.0.0.1, or nothing.
    param([int] $Port)
    $held = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Where-Object LocalAddress -In '127.0.0.1', '0.0.0.0', '::' | Select-Object -First 1
    if ($held) { "$((Get-Process -Id $held.OwningProcess -ErrorAction SilentlyContinue).ProcessName ?? 'an unknown program') (PID $($held.OwningProcess))" }
}

$running = Get-StrongboxPageServer -Port $Port | Select-Object -First 1
if ($running) {
    Write-Host "The web page is already running on $displayUrl ($fallbackUrl), PID $($running.Process.Id)." -ForegroundColor Cyan
    exit 0
}
$holder = Get-PortHolder -Port $Port
if ($holder) {
    [Console]::Error.WriteLine("Strongbox: the web page was not started, because port $Port is held by $holder.")
    exit 1
}

# Browsers resolve a bare host name to http://, so with nothing on port 80 the address without its scheme is refused.
# Only beside the default 443: another port is a deliberate choice, and over plain HTTP port 80 is the server itself.
$redirect = $false
if ($protocol -eq 'Https' -and $Port -eq 443) {
    # Pode binds its endpoints all at once, and one that fails stops the server. Only a bind shows that this one will not.
    try {
        $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 80)
        $probe.Start()
        $probe.Stop()
        $redirect = $true
    } catch {
        Write-Host "Port 80 cannot be used, because it is held by $((Get-PortHolder -Port 80) ?? 'Windows'), so http://$HostName does not lead to the page. Use the full $displayUrl." -ForegroundColor DarkYellow
    }
}

$stop = [Threading.EventWaitHandle]::new($false, 'ManualReset', "Local\StrongboxPage-$PID")
$page = @{
    Port        = $Port
    Protocol    = $protocol
    Thumbprint  = $cert.Thumbprint
    Redirect    = $redirect
    HostName    = $HostName
    HostPattern = "127\.0\.0\.1|localhost|$([regex]::Escape($HostName))"
    Files       = Join-Path $PSScriptRoot 'public'
    Stop        = $stop
}

$server = {
    $null = Set-PodeState -Name page -Value $page

    # Pode gives a route without an endpoint name to every endpoint, so the page's routes name theirs. None is then served
    # by the redirect.
    if ($page.Protocol -eq 'Https') {
        Add-PodeEndpoint -Address 127.0.0.1 -Port $page.Port -Protocol Https -Name main -CertificateThumbprint $page.Thumbprint -CertificateStoreName My -CertificateStoreLocation CurrentUser
    } else {
        Add-PodeEndpoint -Address 127.0.0.1 -Port $page.Port -Protocol Http -Name main
    }

    if ($page.Redirect) {
        Add-PodeEndpoint -Address 127.0.0.1 -Port 80 -Protocol Http -Name redirect
        Add-PodeRoute -Method * -Path * -EndpointName redirect -ScriptBlock {
            $page = Get-PodeState -Name page
            # The host that was asked for, so that the certificate matches the name in the address bar. Pode's own redirect
            # would send everyone to 'localhost'. An unknown host is never sent back, since that would redirect anywhere.
            $asked = ($WebEvent.Request.Headers['Host'] -split ':')[0]
            if ($asked -notmatch "\A($($page.HostPattern))\z") { $asked = $page.HostName }
            # 302, because a browser keeps a 301, which would break the page once it runs without a certificate.
            Move-PodeResponseUrl -Protocol Https -Port $page.Port -Address $asked
        }
    }

    Add-PodeTimer -Name stop -Interval 1 -ScriptBlock {
        if ((Get-PodeState -Name page).Stop.WaitOne(0)) { Close-PodeServer }
    }

    Add-PodeMiddleware -Name SecurityHeaders -ScriptBlock {
        Add-PodeHeader -Name 'X-Content-Type-Options' -Value 'nosniff'
        Add-PodeHeader -Name 'Content-Security-Policy' -Value "default-src 'self'"
        return $true
    }

    # Passed on as text, because Pode's own reader turns text that looks like a date into a date.
    Add-PodeBodyParser -ContentType 'application/json' -ScriptBlock { param($Text) $Text }

    function Write-PageAnswer {
        param([int] $Status, [object] $Body)
        Add-PodeHeader -Name 'Cache-Control' -Value 'no-store'
        Write-PodeJsonResponse -StatusCode $Status -Value $Body
    }

    function Test-PageCaller {
        # Answers the request and returns false when it comes from another site or, unless -NoToken, lacks the token.
        param([switch] $NoToken)
        $page = Get-PodeState -Name page
        $origin = $WebEvent.Request.Headers['Origin']
        if ($origin -and $origin -notmatch "\A(https?://)?($($page.HostPattern))(:\d+)?\z") {
            Write-PageAnswer 403 @{ error = 'forbidden: bad origin' }
            return $false
        }
        $asked = $WebEvent.Request.Headers['Host']
        if ($asked -and $asked -notmatch "\A($($page.HostPattern))(:\d+)?\z") {
            Write-PageAnswer 403 @{ error = 'forbidden: bad host' }
            return $false
        }
        if ($NoToken) { return $true }

        try {
            if (& (Get-Module Strongbox) { param($Header) Test-StrongboxPageToken -Header $Header } $WebEvent.Request.Headers['Authorization']) { return $true }
            Write-PageAnswer 401 @{ error = "This is not the web page's token. Run 'strongbox serve token' in a terminal, and paste the token into the page." }
        } catch {
            $id = ($_.FullyQualifiedErrorId -split ',')[0]
            $text = $id -like 'Strongbox*' ? $_.Exception.Message : "The web page's token could not be checked."
            Write-PageAnswer ($id -in 'StrongboxPageTokenAbsent', 'StrongboxPageTokenDamaged' ? 401 : 500) @{ error = $text }
        }
        $false
    }

    foreach ($action in 'list', 'reveal', 'copy', 'save', 'remove') {
        Add-PodeRoute -Method Post -Path "/api/page/$action" -EndpointName main -ArgumentList $action -Middleware { Test-PageCaller } -ScriptBlock {
            param($Action)
            try {
                $body = $null
                if ($WebEvent.Data -is [string]) {
                    # The parser's error quotes the text, so it goes no further.
                    try { $body = ConvertFrom-Json -InputObject $WebEvent.Data -DateKind String } catch {
                        Write-PageAnswer 400 @{ error = 'The page sent a request that cannot be read.' }
                        return
                    }
                }
                $name = $body.name -is [string] ? $body.name : ''
                $result = & (Get-Module Strongbox) { param($Action, $Name, $Body) Invoke-StrongboxPageAction -Action $Action -Name $Name -Body $Body } $Action $name $body
                Write-PageAnswer $result.Status $result.Body
            } catch {
                Write-PageAnswer 500 @{ error = 'The web page could not do this.' }
            }
        }
    }

    # What the page script of version 1 asks for, each answered where that script shows it.
    $reload = 'This page is from before the switch. Press Ctrl+F5.'
    Add-PodeRoute -Method Get -Path '/api/secrets' -EndpointName main -ArgumentList $reload -Middleware { Test-PageCaller -NoToken } -ScriptBlock {
        param($Reload)
        Write-PageAnswer 200 @(@{ name = $Reload })
    }
    Add-PodeRoute -Method Get -Path '/api/secrets/:name/reveal' -EndpointName main -ArgumentList $reload -Middleware { Test-PageCaller -NoToken } -ScriptBlock {
        param($Reload)
        Write-PageAnswer 200 @{ value = $Reload }
    }
    Add-PodeRoute -Method Post -Path '/api/secrets' -EndpointName main -ArgumentList $reload -Middleware { Test-PageCaller -NoToken } -ScriptBlock {
        param($Reload)
        Write-PageAnswer 410 @{ error = $Reload }
    }
    Add-PodeRoute -Method Delete -Path '/api/secrets/:name' -EndpointName main -ArgumentList $reload -Middleware { Test-PageCaller -NoToken } -ScriptBlock {
        param($Reload)
        Write-PageAnswer 410 @{ error = $Reload }
    }

    Add-PodeStaticRoute -Path '/' -Source $page.Files -EndpointName main -FileBrowser:$false
}

# Pode loads every module of this session into each of its runspaces, and only the search above needs these two.
Get-Module NetTCPIP, CimCmdlets | Remove-Module

Write-Host "The web page is starting on $displayUrl (or $fallbackUrl)." -ForegroundColor Cyan
try {
    # One thread: each has its own copy of the module, and a copy to the clipboard must know the one before it.
    Start-PodeServer -Threads 1 -ScriptBlock $server
} finally {
    & (Get-Module Strongbox) { Clear-StrongboxPageCopy }
    $stop.Dispose()
}
