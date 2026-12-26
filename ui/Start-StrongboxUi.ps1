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

# Installed, the module is one folder up; in a checkout it is in Strongbox\.
$modulePath = '..\Strongbox.psd1', '..\Strongbox\Strongbox.psd1' | ForEach-Object { [IO.Path]::GetFullPath($_, $PSScriptRoot) } |
    Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
if (-not $modulePath) { throw "The Strongbox module that belongs to this page is not beside '$PSScriptRoot'. Run Install-Strongbox.ps1." }

# .NET's store and list of listeners, because the cmdlets for them take seconds to load.
$certStore = [Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser')
try {
    $certStore.Open('ReadOnly')
    $cert = $certStore.Certificates | Where-Object { $_.Subject -eq "CN=$HostName" -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
} finally { $certStore.Dispose() }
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

if ([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners().Port -contains $Port) {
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

$pode = Get-Module Pode -ListAvailable | Select-Object -First 1
# Pode loads its whole source twice into each of its runspaces, used or not, which makes its own start several times
# longer. The quick start replaces that, and relies on the inside of this version. Another one starts in its own way.
$quick = $null
if ($pode.Version -eq '2.14.1') {
    # What the runspaces of the page need. Pode, once it runs, adds Variables and the server's script adds Functions.
    $quick = [hashtable]::Synchronized(@{
            Pode      = Join-Path $pode.ModuleBase 'Pode.Internal.psd1'
            Strongbox = $modulePath
        })
    $state = [initialsessionstate]::CreateDefault()
    $state.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new('PageStart', $quick, $null))
    # Pode runs this command first in each runspace. In the one that answers, Pode has replaced it by then. The other only
    # waits for the stop, so it leaves the first seconds to the one that answers.
    $state.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new('Set-PodeCurrentRunspaceName', {
                param([string] $Name)
                foreach ($variable in $PageStart.Variables.GetEnumerator()) { Set-Variable -Name $variable.Key -Value $variable.Value -Scope Global }
                $tokens = $PodeContext.Tokens
                $null = [Threading.WaitHandle]::WaitAny(@($tokens.Start.Token.WaitHandle, $tokens.Terminate.Token.WaitHandle))
                $null = $tokens.Terminate.Token.WaitHandle.WaitOne(5000)
                Import-Module $PageStart.Pode -Global -DisableNameChecking -ErrorAction Stop
                Set-PodeCurrentRunspaceName -Name $Name
            }.ToString()))
    $quick.Pool = [runspacefactory]::CreateRunspacePool(1, 3, $state, $Host)
    $quick.Pool.ThreadOptions = 'ReuseThread'
    $quick.Pool.Open()
    # The runspace that answers loads all it needs while this one loads Pode.
    $quick.Loader = [powershell]::Create()
    $quick.Loader.RunspacePool = $quick.Pool
    $quick.Loading = $quick.Loader.AddScript({ Import-Module $PageStart.Pode, $PageStart.Strongbox -Global -DisableNameChecking -ErrorAction Stop }.ToString()).BeginInvoke()
}
try { Import-Module ($pode.Path ?? 'Pode') } catch {
    throw "The web page needs the PowerShell module Pode, and it could not be loaded ($($_.Exception.GetBaseException().GetType().Name)). Run Install-Strongbox.ps1 to install it."
}
# Pode loads the modules of this session into its runspaces.
if (-not $quick) { Import-Module $modulePath }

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
    $null = Set-PodeState -Name settings -Value $page

    # Pode opens a websocket for whoever asks, before any check here, and keeps each message in memory. This turns that off.
    # Pode before 2.13 lacks the switch, and refuses a websocket on an HTTP endpoint by itself.
    $noSockets = @{}
    if ((Get-Command Add-PodeEndpoint).Parameters.ContainsKey('NoAutoUpgradeWebSockets')) { $noSockets.NoAutoUpgradeWebSockets = $true }

    # Pode gives a route without an endpoint name to every endpoint, so the page's routes name theirs. None is then served
    # by the redirect.
    if ($page.Protocol -eq 'Https') {
        Add-PodeEndpoint -Address 127.0.0.1 -Port $page.Port -Protocol Https -Name main -CertificateThumbprint $page.Thumbprint -CertificateStoreName My -CertificateStoreLocation CurrentUser @noSockets
    } else {
        Add-PodeEndpoint -Address 127.0.0.1 -Port $page.Port -Protocol Http -Name main @noSockets
    }

    if ($page.Redirect) {
        Add-PodeEndpoint -Address 127.0.0.1 -Port 80 -Protocol Http -Name redirect @noSockets
        Add-PodeRoute -Method * -Path * -EndpointName redirect -ScriptBlock {
            $page = Get-PodeState -Name settings
            # The host that was asked for, so that the certificate matches the name in the address bar. Pode's own redirect
            # would send everyone to 'localhost'. An unknown host is never sent back, since that would redirect anywhere.
            $asked = ($WebEvent.Request.Headers['Host'] -split ':')[0]
            if ($asked -notmatch "\A($($page.HostPattern))\z") { $asked = $page.HostName }
            # 302, because a browser keeps a 301, which would break the page once it runs without a certificate.
            Move-PodeResponseUrl -Protocol Https -Port $page.Port -Address $asked
        }
    }

    # A timer of Pode's costs a runspace with all of Pode in it, and Pode's own cache would bring one. This one is empty.
    Add-PodeCacheStorage -Name none -Default -Get { } -Set { } -Remove { } -Test { $false } -Clear { }
    $null = [powershell]::Create().AddScript({
            param($Stop, $Tokens)
            $null = $Stop.WaitOne()
            $Tokens.Terminate.Cancel()
        }).AddArgument($page.Stop).AddArgument((& (Get-Module Pode) { $PodeContext.Tokens })).BeginInvoke()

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
        $page = Get-PodeState -Name settings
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

    if ($quick) {
        $quick.Functions = @{ 'Write-PageAnswer' = "${function:Write-PageAnswer}"; 'Test-PageCaller' = "${function:Test-PageCaller}" }
        & (Get-Module Pode) {
            param($Quick)
            $Quick.Variables = @{ PodeContext = $PodeContext.RunspaceState.Variables['PodeContext'][0].Value; PodeLocale = $PodeLocale; Console = $Host; PODE_SCOPE_RUNSPACE = $true }
            # The page has no log, and an enabled one takes a runspace. A restart would need the pool that the stop closes.
            $PodeContext.Server.Logging.Logger.IsEnabled = $false
            $PodeContext.Server.AllowedActions.Restart = $false
            # Pode's other pools open empty, because nothing runs in them.
            $PodeContext.Server.AutoImport.Modules.ExportOnly = $true
            $PodeContext.RunspaceState = [initialsessionstate]::CreateDefault()
            $script:PageStart = $Quick
            $script:OpenPools = ${function:Open-PodeRunspacePool}
            function script:Open-PodeRunspacePool {
                & $script:OpenPools
                $null = $script:PageStart.Loader.EndInvoke($script:PageStart.Loading)
                $PodeContext.RunspacePools.Web.Pool.Dispose()
                $PodeContext.RunspacePools.Web.Pool = $script:PageStart.Pool
                # The pool has one runspace, so this runs in the loaded one.
                $script:PageStart.Loader.Commands.Clear()
                $null = $script:PageStart.Loader.AddScript({
                        foreach ($variable in $PageStart.Variables.GetEnumerator()) { Set-Variable -Name $variable.Key -Value $variable.Value -Scope Global }
                        foreach ($function in $PageStart.Functions.GetEnumerator()) { Set-Item -LiteralPath "function:global:$($function.Key)" -Value $function.Value }
                    }.ToString()).Invoke()
                if ($script:PageStart.Loader.HadErrors) { throw "The web page could not start: $($script:PageStart.Loader.Streams.Error[0])" }
            }
        } $quick
    }

    foreach ($action in 'list', 'reveal', 'copy', 'save', 'remove') {
        Add-PodeRoute -Method Post -Path "/api/page/$action" -EndpointName main -ArgumentList $action -Middleware { Test-PageCaller } -ScriptBlock {
            param($Action)
            try {
                $body = $null
                if ($WebEvent.Data -is [string]) { $body = ConvertFrom-Json -InputObject $WebEvent.Data -DateKind String }
                $name = $body.name -is [string] ? $body.name : ''
                $result = & (Get-Module Strongbox) { param($Action, $Name, $Body) Invoke-StrongboxPageAction -Action $Action -Name $Name -Body $Body } $Action $name $body
                Write-PageAnswer $result.Status $result.Body
            } catch {
                # The error can quote the request, so it goes no further.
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

    # One route for each file. Pode's static routes would also serve files outside the folder, for a path with '..\' in it.
    foreach ($file in Get-ChildItem -LiteralPath $page.Files -Recurse -File) {
        $path = '/' + [IO.Path]::GetRelativePath($page.Files, $file.FullName).Replace('\', '/')
        foreach ($at in $path, ($path -eq '/index.html' ? '/' : $null)) {
            if ($at) { Add-PodeRoute -Method Get -Path $at -EndpointName main -ArgumentList $file.FullName -ScriptBlock { param($File) Write-PodeFileResponse -Path $File } }
        }
    }
}

Write-Host "The web page is starting on $displayUrl (or $fallbackUrl)." -ForegroundColor Cyan
try {
    # One thread: each has its own copy of the module, and a copy to the clipboard must know the one before it.
    # The root is a folder without a 'public' in it, because Pode serves that one by itself, in the same unsafe way.
    Start-PodeServer -Threads 1 -RootPath $page.Files -ScriptBlock $server
} finally {
    if ([AppDomain]::CurrentDomain.GetData('StrongboxPageCopy')) {
        Import-Module $modulePath
        & (Get-Module Strongbox) { Clear-StrongboxPageCopy }
    }
    $null = $stop.Set()
    $stop.Dispose()
}
