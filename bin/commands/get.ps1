@{
    Section = 2
    Order   = 1
    Usage   = @'
  get <name> [--real]               Print a secret's value to stdout (for scripting/piping)
'@
    Run     = {
        param([string[]] $Rest)
        $name = $Rest[0]
        if (-not $name) { throw "Usage: strongbox get <name> [--real]" }
        Assert-RevealAllowed -Name $name -ArgList $Rest
        Get-StrongboxSecret -Name $name
    }
}
