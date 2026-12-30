@{
    Section = 2
    Order   = 2
    Usage   = @'
  set <name> [<value>|-|--from-clipboard] [--rotation-days N] [--owner X]
             [--scope project [--project X]]
                                    Write a secret. Omit <value> for a masked interactive prompt
                                    (no echo); pass '-' to read the value from stdin, for
                                    scripts; --from-clipboard reads it off the OS clipboard and
                                    clears the clipboard afterward (gated the same way get/reveal
                                    are below - clipboard content is ambient, not something an
                                    automated caller should silently grab). --scope project
                                    writes a project-scoped secret that shadows any global one of
                                    the same name while inside that project; --project defaults
                                    to the current repo when not given
'@
    Run     = {
        param([string[]] $Rest)
        $name = $Rest[0]
        $usage = "Usage: strongbox set <name> [<value>|-|--from-clipboard] [--rotation-days N] [--owner X] [--scope project [--project X]]"
        if (-not $name) { throw $usage }
        $positionalGiven = Test-StrongboxPositionalValueGiven -Rest $Rest
        $value = Resolve-StrongboxSetValue -Name $name `
            -PositionalValue $(if ($positionalGiven) { $Rest[1] }) `
            -ArgList $Rest -PositionalValueGiven:$positionalGiven
        if (-not $value) { throw $usage }
        $params = @{ Name = $name; Value = $value }
        $rotationDays = Get-StrongboxOptionValue $Rest '--rotation-days'
        if ($null -ne $rotationDays) { $params.RotationDays = [int]$rotationDays }
        $owner = Get-StrongboxOptionValue $Rest '--owner'
        if ($null -ne $owner) { $params.Owner = $owner }
        $scope = Get-StrongboxOptionValue $Rest '--scope'
        if ($null -ne $scope) { $params.Scope = $scope }
        $project = Get-StrongboxOptionValue $Rest '--project'
        if ($null -ne $project) { $params.Project = $project }
        Set-StrongboxSecret @params
        Write-Host "Set '$name'."
    }
}
