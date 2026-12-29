@{
    Section = 2
    Order   = 5
    Usage   = @'
  reveal <name> [--stdout] [--real] Copy a secret to the clipboard (auto-clears after 30s);
                                    --stdout prints it instead, for cases where you truly need
                                    that (accepts the same exposure tradeoff -reveal in the web
                                    UI/browser copy button already accepts)

  'get'/'reveal'/'set --from-clipboard' refuse to touch anything but tools.StrongboxSelfTest (a
  permanent, harmless sandbox value - always fine to touch) when run non-interactively (no real
  terminal attached - e.g. from a script or an AI agent's tool calls) unless you pass --real. A
  human typing at a real interactive prompt never sees this gate.
'@
    Run     = {
        param([string[]] $Rest)
        $name = $Rest[0]
        if (-not $name) { throw "Usage: strongbox reveal <name> [--stdout] [--real]" }
        Assert-RevealAllowed -Name $name -ArgList $Rest
        $value = Get-StrongboxSecret -Name $name
        if ($Rest -contains '--stdout') { $value } else { Set-ClipboardWithAutoClear -Value $value }
    }
}
