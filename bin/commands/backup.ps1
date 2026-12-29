@{
    Section = 3
    Order   = 1
    Usage   = @'
  backup export <path>             Back up manifest + every secret value to an encrypted file
                                    (prompts for a passphrase - never pass it as an argument,
                                    that would land in shell history and process-list args)
  backup import <path> [--force]   Restore from a backup file (prompts for the passphrase)
'@
    Run     = {
        param([string[]] $Rest)
        $sub = $Rest[0]
        $path = $Rest[1]
        if (-not $path) { throw "Usage: strongbox backup export|import <path> [--force]" }
        $pass = Read-Host -AsSecureString "Passphrase"
        switch ($sub) {
            'export' { Export-StrongboxBackup -Path $path -Passphrase $pass }
            'import' {
                $force = $Rest -contains '--force'
                Import-StrongboxBackup -Path $path -Passphrase $pass -Force:$force
            }
            default { throw "Usage: strongbox backup export|import <path> [--force]" }
        }
    }
}
