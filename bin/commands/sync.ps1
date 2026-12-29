@{
    Section = 4
    Order   = 1
    Usage   = @'
  sync init <server-url> [--device-name X]
                                    Register this device against a sync server (prompts for the
                                    sync passphrase and the server's admin bootstrap token)
  sync push [name]                 Push synced secrets (or just [name]) to the server
  sync pull [name] [--scope project --project X]
                                    Pull synced secrets (or just [name]) from the server.
                                    --scope is only needed the first time this device pulls a
                                    project-scoped secret it has no local record of yet
  sync status [--json]             Show local vs. remote sync version drift, without changing
                                    anything
'@
    Run     = {
        param([string[]] $Rest)
        $sub = $Rest[0]
        switch ($sub) {
            'init' {
                $serverUrl = $Rest[1]
                if (-not $serverUrl) { throw "Usage: strongbox sync init <server-url> [--device-name X]" }
                $deviceName = (Get-StrongboxOptionValue $Rest '--device-name') ?? $env:COMPUTERNAME
                $syncPass = Read-Host -AsSecureString "Sync passphrase (separate from your backup passphrase - you'll need this exact value on every other device)"
                $bootstrapToken = Read-Host -AsSecureString "Server admin bootstrap token"
                Initialize-StrongboxSync -ServerUrl $serverUrl -DeviceName $deviceName -SyncPassphrase $syncPass -BootstrapToken $bootstrapToken
            }
            'push' {
                Push-StrongboxSecret -Name $Rest[1]
            }
            'pull' {
                $params = @{}
                if ($Rest.Count -gt 1 -and $Rest[1] -notlike '--*') { $params.Name = $Rest[1] }
                $scope = Get-StrongboxOptionValue $Rest '--scope'
                if ($null -ne $scope) { $params.Scope = $scope }
                $project = Get-StrongboxOptionValue $Rest '--project'
                if ($null -ne $project) { $params.Project = $project }
                Pull-StrongboxSecret @params
            }
            'status' {
                $json = $Rest -contains '--json'
                $result = Get-StrongboxSyncStatus
                if ($json) { $result | ConvertTo-Json -Depth 4 } else { ConvertTo-DisplayTable $result }
            }
            default { throw "Usage: strongbox sync init|push|pull|status ..." }
        }
    }
}
