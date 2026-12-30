@{
    Section = 1
    Order   = 1
    Usage   = @'
  list [--json]                    List every tracked secret (name/owner/purpose/rotation/stale)
'@
    Run     = {
        param([string[]] $Rest)
        $json = $Rest -contains '--json'
        $result = Get-StrongboxSecretList
        if ($json) { $result | ConvertTo-Json -Depth 4 } else { ConvertTo-DisplayTable $result }
    }
}
