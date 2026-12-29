@{
    Section = 1
    Order   = 3
    Usage   = @'
  check                            Drift check: manifest vs. vault
'@
    Run     = {
        param([string[]] $Rest)
        Test-Strongbox
    }
}
