@{
    Section = 2
    Order   = 6
    Usage   = @'
  run [--env VAR=secret.name]... [--] <command> [args]
                                    Run a program with the secrets of this repo's strongbox.json
                                    in its environment, and show [strongbox:NAME] in place of a
                                    value it prints. --env adds one more secret, or replaces the
                                    one the file gives that variable. Exits with the program's
                                    exit code. In PowerShell, a '--' that belongs to the program
                                    needs another one before it:
                                    strongbox run -- git log -- file
'@
    Run     = {
        param([string[]] $Rest)
        $usage = 'Usage: strongbox run [--env VAR=secret.name]... [--] <command> [args]'

        # PowerShell cuts an unquoted -a:b after the colon, and gives a typed '-a:' b the same way.
        $whole = [string[]]@(for ($i = 0; $i -lt $Rest.Count; $i++) {
                if ($i + 1 -lt $Rest.Count -and $Rest[$i] -match '\A-[^-].*:\z') { $i++; $Rest[$i - 1] + $Rest[$i] } else { $Rest[$i] }
            })
        $calls = @(Get-PSCallStack)
        if ($calls.Count -eq 2) {
            # The script is what this process runs, and 'pwsh -File' drops the colon of -a:b. The process has the words whole.
            $given = [Environment]::GetCommandLineArgs()
            for ($i = 1; $i -lt $given.Count; $i++) {
                $path = try { [IO.Path]::GetFullPath($given[$i]) } catch { $null }
                if ([string]::Equals($path, $calls[1].ScriptName, [StringComparison]::OrdinalIgnoreCase)) {
                    $whole = [string[]]@($given | Select-Object -Skip ($i + 2))
                    break
                }
            }
        }

        $variables = [hashtable]::new($IsWindows ? [StringComparer]::OrdinalIgnoreCase : [StringComparer]::Ordinal)
        $at = 0
        while ($at -lt $whole.Count -and $whole[$at] -cmatch '^--env(=|\z)') {
            # The word itself is not repeated, because it can be a value that was given by mistake.
            $pair = $whole[$at] -ceq '--env' ? $whole[++$at] : $whole[$at].Substring(6)
            $at++
            $variable, $name = "$pair" -split '=', 2
            if (-not $variable -or -not $name) { throw "Nothing was started: --env needs VAR=secret.name after it. $usage" }
            $variables[$variable] = $name
        }
        if ($at -lt $whole.Count -and $whole[$at] -ceq '--') { $at++ }
        elseif ($at -lt $whole.Count -and $whole[$at].StartsWith('-')) { throw "Nothing was started: there is an option this command does not have. $usage" }
        if ($at -ge $whole.Count) { throw $usage }
        exit (Invoke-StrongboxRun -Env $variables -Command ([string[]]@($whole | Select-Object -Skip $at)))
    }
}
