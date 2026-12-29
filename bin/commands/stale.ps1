@{
    Section = 1
    Order   = 2
    Usage   = @'
  stale [--json]                   List only secrets past their rotation policy
'@
    Run     = {
        param([string[]] $Rest)
        $json = $Rest -contains '--json'
        $result = Get-StrongboxStaleSecrets
        if ($json) { $result | ConvertTo-Json -Depth 4 } else { ConvertTo-DisplayTable $result }
    }
}
