@{
    Section = 2
    Order   = 4
    Usage   = @'
  remove <name> [--force]           Delete a secret (prompts for confirmation unless --force)
'@
    Run     = {
        param([string[]] $Rest)
        $name = $Rest[0]
        if (-not $name) { throw "Usage: strongbox remove <name> [--force]" }
        $force = $Rest -contains '--force'
        if (-not $force) {
            $confirm = Read-Host "Delete '$name'? Type the name again to confirm"
            if ($confirm -ne $name) { Write-Host "Cancelled."; return }
        }
        Remove-StrongboxSecret -Name $name
        Write-Host "Removed '$name'."
    }
}
