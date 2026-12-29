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
                                    PowerShell also cuts an unquoted -a.b in two. Run joins it
                                    again where the call shows it, and refuses a call where it may
                                    have happened out of sight. It cannot tell in a list that a
                                    script made from its own words earlier
'@
    Run     = {
        param([string[]] $Rest)
        $usage = 'Usage: strongbox run [--env VAR=secret.name]... [--] <command> [args]'

        # PowerShell cuts an unquoted -a.b or -a:b in two. The text of a call shows which words were typed as one.
        # Returns the words of a call after its name: Text, null for one that is no literal, Touches, whether it was typed
        # against the word before it, and IsSplat.
        $readCall = {
            param([string] $Statement)
            $tree = [Management.Automation.Language.Parser]::ParseInput($Statement, [ref] $null, [ref] $null)
            $call = $tree.Find({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true)
            $isDashGone = $false
            $end = -1
            foreach ($word in $call.CommandElements | Select-Object -Skip 1) {
                $touches = $word.Extent.StartOffset -eq $end
                $end = $word.Extent.EndOffset
                if ($word -is [Management.Automation.Language.CommandParameterAst]) {
                    # PowerShell takes the first bare '--' out.
                    if (-not $isDashGone -and $word.Extent.Text -match '\A[-\u2013-\u2015]{2}\z') { $isDashGone = $true; continue }
                    if (-not $word.Argument) { [pscustomobject]@{ Text = $word.Extent.Text; Touches = $touches; IsSplat = $false }; continue }
                    $name = $word.Extent.Text.Substring(0, $word.ParameterName.Length + 2)
                    [pscustomobject]@{ Text = $name; Touches = $touches; IsSplat = $false }
                    $touches = $word.Argument.Extent.StartOffset -eq $word.Extent.StartOffset + $name.Length
                    $word = $word.Argument
                }
                $text = if ($word -is [Management.Automation.Language.StringConstantExpressionAst]) { $word.Value }
                elseif ($word -is [Management.Automation.Language.ConstantExpressionAst]) { $word.Extent.Text }
                # A script block loses its braces, so it never matches.
                elseif ($word -is [Management.Automation.Language.ScriptBlockExpressionAst]) { $word.Extent.Text }
                [pscustomobject]@{ Text = $text; Touches = $touches; IsSplat = $word -is [Management.Automation.Language.VariableExpressionAst] -and $word.Splatted }
            }
        }

        # Whether a function has no parameters and does nothing but one call, so that its @args are the words it got.
        $isHandOn = {
            param([object] $Command)
            $function = $Command.ScriptBlock.Ast
            $body = $function -is [Management.Automation.Language.FunctionDefinitionAst] ? $function.Body : $function
            if (-not $body -or $function.Parameters -or $body.ParamBlock -or $body.DynamicParamBlock -or $body.BeginBlock -or $body.ProcessBlock) { return $false }
            $statements = $body.EndBlock.Statements
            $statements.Count -eq 1 -and $statements[0] -is [Management.Automation.Language.PipelineAst] -and $statements[0].PipelineElements.Count -eq 1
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
            $typed = @(foreach ($call in $calls | Select-Object -Skip 1) { , @(if ($call.InvocationInfo.Statement) { & $readCall $call.InvocationInfo.Statement }) })
            $level = 0
            while ($typed[$level].Count -eq 1 -and $typed[$level][0].IsSplat -and $calls[$level + 1].InvocationInfo.Statement -match '@args\s*\z' -and
                $level + 2 -lt $calls.Count -and (& $isHandOn $calls[$level + 2].InvocationInfo.MyCommand)) { $level++ }
            $own = $typed[$level]

            # Words are joined only when the text accounts for each one that came. The first is 'run'.
            $isKnown = $own.Count -eq $Rest.Count + 1 -and $own.IsSplat -notcontains $true
            for ($i = 0; $isKnown -and $i -lt $Rest.Count; $i++) {
                $isKnown = $null -eq $own[$i + 1].Text -or $own[$i + 1].Text -ceq $Rest[$i]
            }
            # A call further up can have cut a word that came here in a list.
            $isCutAbove = -not $calls[1].InvocationInfo.Statement -or @($typed | ForEach-Object { $_ }).Touches -contains $true
            $words = [Collections.Generic.List[string]]::new()
            for ($i = 0; $i -lt $Rest.Count; $i++) {
                if ($isKnown) {
                    if ($own[$i + 1].Touches) { $words[$words.Count - 1] += $Rest[$i] } else { $words.Add($Rest[$i]) }
                    continue
                }
                # '-C .' and '-I ../x' are ordinary words, so they are refused only when some word was cut.
                $looksCut = $i -and $Rest[$i - 1] -match '\A-[^-]' -and
                    ($Rest[$i - 1].EndsWith(':') -or $Rest[$i] -match '\A(\[|\.(?!\.?([\\/]|\z)))' -or ($Rest[$i - 1] -match '=\d+\z' -and $Rest[$i] -match '\A0?\.\d'))
                if ($isCutAbove -or $looksCut) {
                    throw 'Nothing was started: PowerShell may have cut a word in two, such as -a.b or -a:b, and this call does not show it. Put single quotes around such words, or call strongbox run without a function or a list in between.'
                }
                $words.Add($Rest[$i])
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
