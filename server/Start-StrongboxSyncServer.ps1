#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pode'; RequiredVersion = '2.14.1' }
<#
.SYNOPSIS
    The server of sync protocol 2, on 127.0.0.1 only. docs/SYNC-API.md is its contract.
.DESCRIPTION
    Reads the admin token as one line from stdin and keeps only its hash, in memory. It answers until its
    process ends. Its database is strongbox-sync-2.db and its log sync-server.log, both in the data folder.
.PARAMETER RoomBytes
    How many bytes of envelopes one device can store.
.PARAMETER RoomItems
    How many new items one device can store.
.PARAMETER LogBytes
    The most that the log grows to. Its newest part is kept.
.PARAMETER HealthFile
    The health file of this machine, which GET /v2/status shows.
.PARAMETER ClockFile
    For tests: a file that holds the time, such as 2030-01-05T09:30:00Z.
.PARAMETER GateBounds
    For tests: other values for the public fields of the gate, by their names in Gate.cs.
#>
param(
    [Parameter(Mandatory)][ValidateRange(1, 65535)][int] $Port,
    [Parameter(Mandatory)][string] $DataFolder,
    [ValidateRange(0, [long]::MaxValue)][long] $RoomBytes = 100000000,
    [ValidateRange(0, [long]::MaxValue)][long] $RoomItems = 1000,
    [ValidateRange(1000, [long]::MaxValue)][long] $LogBytes = 20000000,
    [string] $HealthFile = "$HOME/.local/state/strongbox-lapis/health.json",
    [string] $ClockFile,
    [hashtable] $GateBounds = @{}
)
$ErrorActionPreference = 'Stop'

$adminToken = [Console]::In.ReadLine()
if ([string]::IsNullOrWhiteSpace($adminToken)) { throw 'The admin token has to come on stdin, as one line.' }

Import-Module Pode -RequiredVersion 2.14.1
Import-Module (Join-Path $PSScriptRoot 'StrongboxSync.psm1') -DisableNameChecking
Add-Type -Path (Join-Path $PSScriptRoot 'Gate.cs') -ReferencedAssemblies @(
    [Pode.Protocols.Http.PodeHttpListener].Assembly.Location
    'System.Net.Sockets', 'System.Net.Primitives', 'System.Text.Json', 'System.Collections', 'System.Linq', 'System.Memory', 'System.Runtime', 'System.Threading'
    'System.Private.Uri', 'Microsoft.Win32.Primitives', 'System.ComponentModel.Primitives', 'System.Collections.NonGeneric', 'System.Runtime.Extensions', 'System.Text.Encoding.Extensions'
) -CompilerOptions '-nowarn:CS1701'

$DataFolder = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($DataFolder)
if (-not [System.IO.Directory]::Exists($DataFolder)) {
    if ($IsWindows) { [System.IO.Directory]::CreateDirectory($DataFolder) | Out-Null }
    else { [System.IO.Directory]::CreateDirectory($DataFolder, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute') | Out-Null }
}
$settings = @{
    DbPath         = Join-Path $DataFolder 'strongbox-sync-2.db'
    RoomBytes      = $RoomBytes
    RoomItems      = $RoomItems
    ClockFile      = $ClockFile ? $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ClockFile) : $null
    HealthFile     = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($HealthFile)
    AdminTokenHash = Get-StrongboxSyncTokenHashHex $adminToken
    Log            = [Strongbox.Sync.Log]::new((Join-Path $DataFolder 'sync-server.log'), $LogBytes)
}
$adminToken = $null
Initialize-StrongboxSyncStore -DbPath $settings.DbPath

try { $gate = [Strongbox.Sync.Gate]::new($Port, $settings.Log) }
catch [System.Net.Sockets.SocketException] { throw "Port $Port of 127.0.0.1 cannot be used: $($_.Exception.InnerException.SocketErrorCode)." }
foreach ($name in $GateBounds.Keys) { $gate.$name = $GateBounds[$name] }

# Pode needs a port of its own to start. The gate closes it before it lets a request in.
$finder = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$finder.Start()
$podePort = $finder.LocalEndpoint.Port
$finder.Stop()

$threads = 2
try {
    # Pode finds commands of imported modules in its runspaces, and none that this script defines.
    Start-PodeServer -Threads $threads -Daemon -IgnoreServerConfig -ScriptBlock {
        Add-PodeEndpoint -Address 127.0.0.1 -Port $podePort -Protocol Http
        Set-PodeState -Name 'StrongboxSync' -Value $settings | Out-Null
        foreach ($add in Get-Command -Module StrongboxSync -Name 'Add-Strongbox*Route' -CommandType Function) { & $add }
        Register-PodeEvent -Type Running -Name 'OpenGate' -ArgumentList $gate, $Port, $threads -ScriptBlock {
            param($Gate, $Port, $Threads)
            # Pode logs an error of an event and goes on, but a server with its gate closed is of no use.
            try { $Gate.Open((& (Get-Module Pode) { $PodeContext.Server.Http.Listener }), $Threads) }
            catch { [Console]::Error.WriteLine('The gate does not open.'); [Environment]::Exit(1) }
            [Console]::WriteLine("The sync server answers on 127.0.0.1:$Port.")
        }
    }
} finally {
    $gate.Dispose()
}
