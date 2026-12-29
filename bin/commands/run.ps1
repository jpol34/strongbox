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
                                    PowerShell also cuts an unquoted -a.b in two, and run joins it
                                    again. A function that hands on its words must use @args for
                                    that: in a copy of them, such as @words, a cut stays
'@
    Run     = {
        param([string[]] $Rest)
        $usage = 'Usage: strongbox run [--env VAR=secret.name]... [--] <command> [args]'

        # PowerShell cuts an unquoted -a.b or -a:b in two. The text of the call shows which words were typed as one.
        # Returns for each word whether it belongs to the one before it, or null when the call does not tell.
        $findCuts = {
            param([int] $Level, [int] $Count)
            $statement = $Level -lt $calls.Count ? $calls[$Level].InvocationInfo.Statement : $null
            if (-not $statement) { return }
            $tree = [Management.Automation.Language.Parser]::ParseInput($statement, [ref] $null, [ref] $null)
            $call = $tree.Find({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true)
            if (-not $call) { return }
            $before = [Collections.Generic.List[bool]]::new()
            $after = [Collections.Generic.List[bool]]::new()
            $list = $before
            $splat = $null
            $isDashGone = $false
            $end = -1
            foreach ($word in $call.CommandElements | Select-Object -Skip 1) {
                $isJoined = $word.Extent.StartOffset -eq $end
                $end = $word.Extent.EndOffset
                if ($word -is [Management.Automation.Language.VariableExpressionAst] -and $word.Splatted) {
                    if ($splat) { return }
                    $splat = $word
                    $list = $after
                    continue
                }
                if ($word -is [Management.Automation.Language.CommandParameterAst]) {
                    # PowerShell takes the first bare '--' out.
                    if (-not $isDashGone -and $word.Extent.Text -match '\A[-\u2013-\u2015]{2}\z') { $isDashGone = $true; continue }
                    if ($word.Argument) {
                        $list.Add($isJoined)
                        $isJoined = $word.Argument.Extent.StartOffset -eq $word.Extent.StartOffset + $word.ParameterName.Length + 2
                    }
                }
                $list.Add($isJoined)
            }
            $left = $Count - $before.Count - $after.Count
            if ($left -lt 0 -or ($left -and -not $splat)) { return }
            # The words of a function's @args were typed in the call of that function. Those of any other list are whole.
            $middle = if ($left -and $splat.VariablePath.UserPath -eq 'args') { & $findCuts ($Level + 1) $left } else { @($false) * $left }
            if ($left -and $null -eq $middle) { return }
            @($before) + @($middle) + @($after)
        }

        $calls = @(Get-PSCallStack)
        $whole = $null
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
        if ($null -eq $whole) {
            # The first word is 'run'.
            $cuts = & $findCuts 1 ($Rest.Count + 1)
            $words = [Collections.Generic.List[string]]::new()
            for ($i = 0; $i -lt $Rest.Count; $i++) {
                if ($i -and $null -eq $cuts -and $Rest[$i - 1] -match '\A-[^-]' -and
                    ($Rest[$i - 1].EndsWith(':') -or $Rest[$i] -match '\A[.\[]' -or ($Rest[$i - 1] -match '=\d+\z' -and $Rest[$i] -match '\A0?\.\d'))) {
                    throw 'Nothing was started: PowerShell may have cut a word in two, such as -a.b or -a:b, and this call does not show it. Put the words in a list, each in single quotes, and pass that: strongbox run -- program @words'
                }
                if ($i -and $cuts -and $cuts[$i + 1]) { $words[$words.Count - 1] += $Rest[$i] } else { $words.Add($Rest[$i]) }
            }
            $whole = $words.ToArray()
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
