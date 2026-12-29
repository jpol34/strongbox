@{
    Section = 2
    Order   = 3
    Usage   = @'
  generate <name> [--length N] [--rotation-days N] [--owner X] [--force]
                                    Store a new random password without printing it (24
                                    characters by default). Refuses to replace an existing
                                    secret unless --force; use 'reveal' to copy it
'@
    Run     = {
        param([string[]] $Rest)
        $name = $Rest[0]
        if (-not $name -or $name -like '--*') { throw "Usage: strongbox generate <name> [--length N] [--rotation-days N] [--owner X] [--force]" }
        if ($Rest -contains '--scope' -or $Rest -contains '--project') { throw "strongbox generate stores global secrets only. Use 'strongbox set' for a project secret." }
        $params = @{ Name = $name; Force = ($Rest -contains '--force') }
        $length = Get-StrongboxOptionValue $Rest '--length'
        if ($null -ne $length) { $params.Length = [int]$length }
        $rotationDays = Get-StrongboxOptionValue $Rest '--rotation-days'
        if ($null -ne $rotationDays) { $params.RotationDays = [int]$rotationDays }
        $owner = Get-StrongboxOptionValue $Rest '--owner'
        if ($null -ne $owner) { $params.Owner = $owner }
        New-StrongboxPassword @params
        Write-Host "Generated and stored '$name'. Copy it with: strongbox reveal $name"
    }
}
