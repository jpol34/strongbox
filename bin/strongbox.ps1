#Requires -Version 7.0
# The command line of Strongbox. It holds no store logic: every command calls the module that lies beside it.
# There is no param block, because PowerShell would then take '--' and words such as '-v' for itself.
$ErrorActionPreference = 'Stop'

$usage = [ordered]@{
    list     = 'strongbox list [--json]'
    check    = 'strongbox check'
    get      = 'strongbox get <name> [--real]'
    set      = 'strongbox set <name> [<value>|-|--from-clipboard [--real]] [--purpose X] [--owner X] [--scope project [--project owner/repo]]'
    note     = 'strongbox note <name> [--purpose X] [--owner X]'
    generate = 'strongbox generate <name> [--length N] [--purpose X] [--owner X] [--force]'
    remove   = 'strongbox remove <name> [--force]'
    reveal   = 'strongbox reveal <name> [--stdout] [--real]'
    run      = 'strongbox run [--target X] [--] <command> [<arguments>]'
    send     = 'strongbox send <target>'
    sent     = 'strongbox sent [--json]'
    backup   = 'strongbox backup now|daily|status|fetch, host <host> [<folder>], restore <file> [--into <folder>] [--force], or key [--replace]'
    serve    = 'strongbox serve start|stop|status [--port N], or token'
}

function Show-Usage {
    @'
strongbox <command> [<arguments>]

Using secrets
  run [--target X] [--] <command>  Run a program with the secrets of this repo's strongbox.json in its environment,
                                   and mask them in its output. --target gives it those of one target only.
                                   In PowerShell, a '--' that belongs to the program needs another one before it:
                                   strongbox run -- npm test -- --watch
  send <target>                    Send a target of strongbox.json the secrets it lists
  sent [--json]                    List what each target received, and whether that is still current

The store
  list [--json]                    List every secret with its notes. Shows no values
  check                            Check that every secret opens, that this repo's are there, and that backups are made
  set <name> [<value>|-]           Store a secret. Without a value it asks for one and hides what you type;
                                   '-' reads the value from stdin, or from a PowerShell pipeline. There, lines are
                                   joined with a line feed; 'Get-Content -Raw' keeps a file's own line ends. When a
                                   program pipes in other letters than plain ASCII, run this first:
                                   [Console]::OutputEncoding = [Text.UTF8Encoding]::new()
                                   In PowerShell, put single quotes around a value or a note given as an argument.
                                   A background job takes only '-' with a pipeline, or --from-clipboard, as last word
      --from-clipboard             Take the value from the clipboard, and clear the clipboard afterwards
      --purpose X, --owner X       Notes, kept beside the value. Empty text clears one
      --scope project              Store it for one project, where it hides a global secret of the same name
      --project owner/repo         That project. Without it, the current folder's repo
  note <name> [--purpose X] [--owner X]
                                   Change the notes, and leave the value alone
  generate <name> [--length N] [--purpose X] [--owner X] [--force]
                                   Store a new random password without showing it: 24 characters, or 12 to 128 with
                                   --length. --force replaces an existing secret
  remove <name> [--force]          Remove a secret. At a terminal it asks first, unless --force is given

Showing a secret
  get <name> [--real]              Print a value
  reveal <name> [--stdout] [--real]
                                   Copy a value to the clipboard for 30 seconds, or print it with --stdout
  When nobody is at a terminal, these two and 'set --from-clipboard' refuse any secret but tools.StrongboxSelfTest,
  unless --real is given.

Backups
  backup key [--replace]           Make the recovery key, which opens the backups when this PC is gone
  backup host <host> [<folder>]    Say which ssh host the backups are copied to
  backup now                       Back up now. This also happens by itself after every change
  backup daily                     Also check the newest copy on the host
  backup status                    Show the last good backups
  backup fetch                     Copy the newest backup on the host to this PC
  backup restore <file> [--into <folder>] [--force]
                                   Restore a backup. --into restores into another folder; --force also replaces
                                   secrets that can still be read

The web page
  serve start [--port N]           Start the web page in the background, and show its address
  serve stop [--port N]            Stop it
  serve status [--port N]          Show whether it is running, and its address
                                   Without --port, these three look at ports 443 and 80
  serve token                      Make a new token for the page and copy it for 60 seconds. The old one stops working.
                                   Works only for a person at a terminal

  help                             Show this text. So does --help or -h after any command but run

A secret of another project is named NAME::owner/repo.
'@
}

function ConvertTo-Text {
    # PowerShell gives a typed 007 as a number, and as the text that was typed only to a parameter of type string.
    param([string] $Text)
    $Text
}

function ConvertTo-Word {
    # Refuses what no longer shows the text that was typed: 0070,0123 comes as the numbers 70 and 123, and {abc} without
    # its braces. The program of 'run' may get a script block, as any program does.
    param([object] $Item, [switch] $IsRun)
    if ($Item -is [array] -and -not @($Item | Where-Object { $_ -isnot [string] }).Count) { return $Item -join ',' }
    $isLost = $Item -is [scriptblock] ? -not $IsRun : ($Item -is [Collections.IEnumerable] -and $Item -isnot [string])
    # Such as a SecureString, whose text is the name of its type.
    if ($isLost -or ($null -ne $Item -and $Item -isnot [string] -and "$Item" -ceq $Item.GetType().ToString())) {
        $message = 'Nothing was done: PowerShell has changed a word before Strongbox got it. Put single quotes around a word with a comma, braces or parentheses.'
        throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new($message), 'StrongboxCommandRefused', 'InvalidArgument', $null)
    }
    ConvertTo-Text $Item
}

function Test-Typed {
    # Whether this is one text that shows what was typed. PowerShell marks a word that it takes for a parameter, such as
    # the -a of -a[b], and can have cut it at any character. It gives an unquoted 1.50 as a number that still has its
    # text. Any other number may have been typed in another way: 70 can come from (0070).
    param([object] $Item)
    if ($null -eq $Item -or $Item.PSObject.Properties['<CommandParameterName>']) { return $false }
    if ($Item -is [string]) { return $true }
    [Type]::GetTypeCode($Item.GetType()) -in 5..15 -and (ConvertTo-Text $Item) -cne "$Item"
}

function Test-CutCall {
    # Whether PowerShell can have cut a word without a mark, in this call or in one that passed its words on: after a bare
    # '--', which it drops, or where two words touch, as in 'a'b. The words do not show either, so the calls are read.
    # A function that declares its parameters passes on the two halves of -a:b without their mark.
    param([object[]] $Items)
    foreach ($frame in Get-PSCallStack) {
        $call = $frame.InvocationInfo.Statement
        # An older PowerShell does not give the call. It is empty where there is none.
        if ($null -eq $call) { return $true }
        $tree = [Management.Automation.Language.Parser]::ParseInput($call, [ref] $null, [ref] $null)
        $typed = $tree.Find({ $args[0] -is [Management.Automation.Language.CommandAst] }, $false)
        if (-not $typed) { continue }
        $end = -1
        foreach ($word in $typed.CommandElements | Select-Object -Skip 1) {
            # A bare '--' is a parameter whose name is a dash. A script block never passes for a text.
            if ($word -is [Management.Automation.Language.CommandParameterAst] -and $word.ParameterName -match '\A[-\u2013-\u2015]\z') { return $true }
            if ($word -is [Management.Automation.Language.CommandParameterAst] -and $word.Extent.Text -match '\A[^:]+:' -and $Items -ccontains $Matches[0]) { return $true }
            if ($word.Extent.StartOffset -eq $end -and $word -isnot [Management.Automation.Language.ScriptBlockExpressionAst]) { return $true }
            $end = $word.Extent.EndOffset
        }
    }
    $false
}

function ConvertTo-WordList {
    # Turns $args back into the words that were typed. For 'set', any word can be the value or push another into its
    # place, so each has to be certain and none is put together from pieces.
    param([object[]] $Items)
    if ($Items.Count -and $Items[0] -eq 'set') {
        $isCertain = -not (Test-CutCall $Items)
        # -h only shows the help.
        foreach ($item in $Items) { $isCertain = $isCertain -and ((Test-Typed $item) -or ($item -is [string] -and $item -eq '-h')) }
        if (-not $isCertain) {
            $message = 'Nothing was stored: PowerShell did not pass a word on as the one text that was typed. Put single quotes around the value and each note, also around a number, and leave out a bare --. Do so in this call and in the call of any script or function that runs it. If that does not help, pass - and pipe the value in.'
            throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new($message), 'StrongboxCommandRefused', 'InvalidArgument', $null)
        }
        return $Items | ForEach-Object { ConvertTo-Text $_ }
    }
    $isRun = $Items.Count -and $Items[0] -eq 'run'
    for ($i = 0; $i -lt $Items.Count; $i++) {
        # PowerShell splits an unquoted -a:b after the colon, and gives '-a: b' just as -a:b. A quoted '-a:' before another
        # word is joined to it too. It takes the three longer dashes for a dash.
        $hasRest = $i + 1 -lt $Items.Count -and $Items[$i] -is [string] -and $Items[$i] -match '\A[-\u2013-\u2015][^-]' -and $Items[$i].EndsWith(':')
        $word = ConvertTo-Word $Items[$i] -IsRun:$isRun
        if ($hasRest) {
            $i++
            $word += ConvertTo-Word $Items[$i] -IsRun:$isRun
        }
        $word
    }
}

function Get-ProcessWordList {
    # When this script is what its process runs, returns the words after it as Windows has them: for 'pwsh -File',
    # PowerShell drops the colon of -a:b. Returns null otherwise.
    param([string] $Script)
    $all = [Environment]::GetCommandLineArgs()
    for ($i = 1; $i -lt $all.Count; $i++) {
        $path = try { [IO.Path]::GetFullPath($all[$i]) } catch { $null }
        if ([string]::Equals($path, $Script, 'OrdinalIgnoreCase')) { return , [string[]]@($all | Select-Object -Skip ($i + 1)) }
    }
}

function Write-Line {
    # On stderr itself, so that stdout holds nothing but the result.
    param([string] $Text)
    [Console]::Error.WriteLine("Strongbox: $Text")
}

function ConvertTo-CliText {
    # The module names its own parameters. Here they are written with two dashes and in lower case.
    param([string] $Text)
    [regex]::Replace($Text, '(?<![\w-])-(Force|Into|Owner|Project|Purpose|Replace|Scope)\b', { param($Match) "--$($Match.Groups[1].Value.ToLowerInvariant())" })
}

function Read-Option {
    <#
    Splits a command's words into Words and Options. -Valued options take the next word, or what follows a '='.
    An error never repeats a word, because any of them can be a part of a value.
    #>
    param([string] $Usage, [string[]] $From, [string[]] $Valued = @(), [string[]] $Switches = @(), [int] $Least = 0, [int] $Most = 0, [switch] $AnyLast)
    $words = [Collections.Generic.List[string]]::new()
    $options = @{}
    $retired = 'Nothing was done: --rotation-days is retired, because Strongbox no longer keeps rotation days. Leave it out.'
    for ($i = 0; $i -lt $From.Count; $i++) {
        $word = $From[$i]
        $name, $rest = $word -split '=', 2
        if ($name -eq '--rotation-days') { throw $retired }
        if ($word -in $Switches) {
            $options[$word] = $true
        } elseif ($name -in $Valued) {
            if ($null -eq $rest) {
                $i++
                if ($i -lt $From.Count -and ($From[$i] -split '=', 2)[0] -eq '--rotation-days') { throw $retired }
                if ($i -ge $From.Count -or $From[$i].StartsWith('--')) { throw "Nothing was done: $name needs a value after it. Write one that starts with two dashes as $name=<value>. Usage: $Usage" }
                $rest = $From[$i]
            }
            $options[$name] = $rest
        } elseif ($word.StartsWith('--') -and -not ($AnyLast -and $words.Count -eq $Most - 1)) {
            throw "Nothing was done: there is an option this command does not have. Usage: $Usage"
        } else {
            $words.Add($word)
        }
    }
    if ($words.Count -gt $Most) { throw "Nothing was done: there are too many words. Put quotes around one that has spaces. Usage: $Usage" }
    if ($words.Count -lt $Least -or ($Least -and -not $words[0])) { throw "Usage: $Usage" }
    @{ Words = $words; Options = $options }
}

function Select-Note {
    # The module's parameters for the options that were given. An empty note is passed on, because it clears one.
    param([hashtable] $Options, [string[]] $Names)
    $given = @{}
    foreach ($name in $Names) { if ($Options.ContainsKey("--$name")) { $given[$name] = $Options["--$name"] } }
    $given
}

function Read-StandardInput {
    # As UTF-8, whatever the console's code page. The line end that echo and most programs add is not part of the value.
    if (-not [Console]::IsInputRedirected) { return [Console]::In.ReadToEnd().TrimEnd("`r", "`n") }
    $memory = [IO.MemoryStream]::new()
    [Console]::OpenStandardInput().CopyTo($memory)
    $utf8 = [Text.UTF8Encoding]::new($false)
    $text = $utf8.GetString($memory.ToArray())
    if (-not [Linq.Enumerable]::SequenceEqual([byte[]]$utf8.GetBytes($text), [byte[]]$memory.ToArray())) {
        throw 'Nothing was stored: what came in on stdin is not UTF-8 text.'
    }
    if ($text.StartsWith([char]0xFEFF)) { $text = $text.Substring(1) }
    $text.TrimEnd("`r", "`n")
}

function Read-PipedValue {
    # Get-Content gives lines without their line ends, so they are joined with a line feed. A number is refused, because its text can differ from what was typed.
    param([object[]] $Items)
    if (@($Items | Where-Object { $_ -isnot [string] }).Count) { throw 'Nothing was stored: what came in through the pipeline is not text. Put single quotes around it.' }
    ($Items -join "`n").TrimEnd("`r", "`n")
}

function Clear-CopiedValue {
    # Returns true once the clipboard has been read and does not hold the value. Anything else on it stays.
    param([string] $Value)
    & $module {
        param($Value)
        for ($i = 0; $i -lt 20; $i++) {
            # Set-Clipboard fails without an error while another program holds the clipboard, and only with this type
            # loaded does reading it say so.
            try {
                Install-StrongboxWin32ClipboardType
                if (-not [string]::Equals((Get-StrongboxClipboard), $Value, 'Ordinal')) { return $true }
                Set-StrongboxClipboard -Value ''
                if (-not [string]::Equals((Get-StrongboxClipboard), $Value, 'Ordinal')) { return $true }
            } catch { }
            Start-Sleep -Milliseconds 500
        }
        $false
    } $Value
}

function Get-StoredName {
    # The full name of the secret that a name stands for here, also of a damaged one. Nothing when there is none.
    param([string] $Name)
    & $module {
        param($Name)
        try { (Resolve-StrongboxTarget -Name $Name).Name } catch {
            if ($_.FullyQualifiedErrorId -notlike 'StrongboxRecordDamaged*') { throw }
            $_.TargetObject
        }
    } $Name
}

function Read-NewValue {
    # The value for 'set', from the one place that was named.
    param([string] $Name, [string[]] $Words, [hashtable] $Options)
    # PowerShell runs what stands before an unquoted & as a background job, which gets neither the rest of the line nor the
    # calls that Test-CutCall reads. Only a last word that is known can be told from the first part of one.
    $isGiven = $Words.Count -gt 1 -and -not ($isPiped -and $Words[1] -eq '-')
    if ($Host.Name -eq 'ServerRemoteHost' -and ($isGiven -or $rest[-1] -notin '-', '--from-clipboard', '--real')) {
        throw 'Nothing was stored: this is a background job, or a remote session. PowerShell starts a job at an & without quotes, and cuts the word there. Put single quotes around the value and each note. If that does not help, pipe the value in and make - the last word.'
    }
    $isPerson = & $module { Test-StrongboxInteractive }
    if ($Options['--from-clipboard']) {
        if ($Words.Count -gt 1) { throw 'Nothing was stored: give a value or --from-clipboard, not both.' }
        # The clipboard holds whatever was copied last, so a script may not take it by accident.
        if (-not $isPerson -and -not $Options['--real'] -and $Name -ne 'tools.StrongboxSelfTest') {
            throw "Nothing was stored: reading the clipboard for '$Name' is refused, because nobody is at a terminal. Pipe the value in with 'strongbox set <name> -', or add --real if you mean the clipboard."
        }
        $value = & $module { Get-StrongboxClipboard }
        if (-not $value) { throw 'Nothing was stored: the clipboard holds no text.' }
        return $value
    }
    if ($Words.Count -gt 1) {
        if ($Words[1] -eq '-') { return $isPiped ? (Read-PipedValue $piped) : (Read-StandardInput) }
        if ($Words[1].StartsWith('--')) {
            throw "Nothing was stored: the value starts with two dashes, and 'set' has no such option. If it is the value, pass - and pipe it in. Usage: $($usage.set)"
        }
        Write-Line "a value given as an argument can stay in the shell's history. Leave it out to be asked for it, or pass - and pipe it in."
        return $Words[1]
    }
    if (-not $isPerson) { throw "Nothing was stored: no value was given, and nobody is at a terminal to type one. Pipe it in with 'strongbox set <name> -'." }
    [Net.NetworkCredential]::new('', (Read-Host -Prompt "Value for '$Name'" -AsSecureString)).Password
}

function Invoke-Noted {
    # Runs a writing command, and shows on stderr what it says on the information stream.
    param([scriptblock] $Action)
    & $Action 6>&1 | ForEach-Object { if ($_ -is [Management.Automation.InformationRecord]) { Write-Line (ConvertTo-CliText "$_") } else { $_ } }
}

function Format-Rows {
    param([object[]] $Rows)
    if ($Rows) { ($Rows | Format-Table -AutoSize -Wrap | Out-String -Width 200).Trim("`r", "`n") }
}

function Format-Time {
    param($Time)
    if ($Time -is [datetime]) { $Time.ToLocalTime().ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) }
}

function Show-List {
    param([object[]] $Secrets)
    Format-Rows @(foreach ($secret in $Secrets) {
            [pscustomobject]@{
                Name      = $secret.Name
                Owner     = $secret.Owner
                Changed   = $secret.Damaged ? 'damaged' : ($secret.Blocked ? 'cannot be opened' : (Format-Time $secret.Changed))
                'Sent to' = @($secret.Targets | ForEach-Object { "$($_.Target) ($($_.State))" } | Select-Object -Unique) -join ', '
                Purpose   = $secret.Purpose
            }
        })
}

function Show-SentList {
    param([object[]] $Rows)
    Format-Rows @(foreach ($row in $Rows) {
            [pscustomobject]@{
                Project = $row.Project
                Target  = $row.Target
                Secret  = $row.Name ? $row.Name : '(may hold any)'
                State   = $row.State
                Time    = Format-Time $row.Time
                Place   = $row.Place
            }
        })
    foreach ($row in $Rows) {
        if ($row.Note) { "Target '$($row.Target)' of '$($row.Project)', at $(Format-Time $row.Time): $($row.Note)" }
    }
}

function Show-BackupStatus {
    & $module {
        $storeHome = Get-StrongboxHome
        $show = { param($Text) $time = ConvertTo-StrongboxTime $Text; $time ? $time.ToLocalTime().ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) : 'at an unknown time' }
        $place = try { (Read-StrongboxBackupHost -StoreHome $storeHome).Place } catch { $_.Exception.Message }
        "Backup host:           $place"
        $keys = [IO.File]::Exists([IO.Path]::Combine($storeHome, 'backup-keys.json'))
        "Backup keys:           $($keys ? 'made' : "none. Run 'strongbox backup key' in a terminal.")"
        try {
            $state = (Read-StrongboxNoteFile -Path ([IO.Path]::Combine($storeHome, 'backup-state.json')) -Fields $script:StrongboxStateFields) ?? @{}
            "Last good backup:      $($state.lastGoodFile ? "$($state.lastGoodFile), $(& $show $state.lastGoodAt)" : 'none')"
            "Last copy on the host: $($state.piFile ? "$($state.piFile), $(& $show $state.piAt), $($state.piPlace)" : 'none')"
            "Last good daily run:   $($state.lastDailyAt ? (& $show $state.lastDailyAt) : 'none')"
            if ($state.lastError) { "Last error:            $($state.lastError)" }
        } catch { "Last backups:          unknown, because backup-state.json is damaged or cannot be opened." }
        try {
            $due = Read-StrongboxBackupDue -StoreHome $storeHome
            "Backup owed:           $($due ? "since $(& $show $due.since)" : 'no')"
        } catch { "Backup owed:           unknown, because backup-due is damaged or cannot be opened." }
    } | ForEach-Object { ConvertTo-CliText $_ }
}

function Invoke-Backup {
    param([string[]] $Words)
    $read = @{ Usage = $usage.backup; From = [string[]]@($Words | Select-Object -Skip 1) }
    switch (@($Words)[0]) {
        'now' {
            $null = Read-Option @read
            Invoke-StrongboxBackup
            'The store is backed up, here and on the backup host.'
        }
        'daily' {
            $null = Read-Option @read
            Invoke-StrongboxBackup -Daily
            'The store is backed up, and the newest copy on the backup host opens and matches it.'
        }
        'status' {
            $null = Read-Option @read
            Show-BackupStatus
        }
        'host' {
            $words = (Read-Option @read -Least 1 -Most 2).Words
            $place = @{ HostName = $words[0] }
            if ($words.Count -gt 1) { $place.Folder = $words[1] }
            Set-StrongboxBackupHost @place
            "Backups are copied to '$($words[0])' from now on."
        }
        'fetch' {
            $null = Read-Option @read
            Receive-StrongboxBackup
        }
        'restore' {
            $given = Read-Option @read -Valued '--into' -Switches '--force' -Least 1 -Most 1
            $restore = Select-Note $given.Options 'into'
            Invoke-Noted { Import-StrongboxBackup -Path $given.Words[0] @restore -Force:([bool]$given.Options['--force']) }
        }
        'key' {
            $given = Read-Option @read -Switches '--replace'
            New-StrongboxRecoveryKey -Replace:([bool]$given.Options['--replace'])
        }
        default { throw "Usage: $($usage.backup)" }
    }
}

$pageHost = 'strongbox.local'
$pageStartSeconds = 30
# An ordinary stop can wait for the clipboard to be cleared.
$pageStopSeconds = 30

function Get-HostAddress {
    param([string] $Name)
    [Net.Dns]::GetHostAddresses($Name)
}

function Get-PageScheme {
    # 'http' or 'https', whichever the server on this port of 127.0.0.1 answers. Nothing when it does not answer.
    param([int] $Port)
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    # The certificate is made for the host name, not for 127.0.0.1, and this request holds nothing to protect.
    $handler.ServerCertificateCustomValidationCallback = [Net.Http.HttpClientHandler]::DangerousAcceptAnyServerCertificateValidator
    $client = [Net.Http.HttpClient]::new($handler)
    # A request sent while the server starts can wait until it is up, so each try is short.
    $client.Timeout = [timespan]::FromSeconds(2)
    try {
        foreach ($scheme in 'http', 'https') {
            try {
                $client.GetAsync("${scheme}://127.0.0.1:$Port/", [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult().Dispose()
                return $scheme
            } catch {
                # An HTTPS server turns http away at once. One that is silent is not up yet.
                if ($_.Exception.InnerException -is [OperationCanceledException]) { return }
            }
        }
    } finally { $client.Dispose() }
}

function Format-PageAddress {
    param([string] $Scheme, [int] $Port)
    # The server listens on 127.0.0.1 alone, so the name is of use only when it leads there.
    $found = @(try { Get-HostAddress $pageHost } catch { })
    $isHere = $found -contains [Net.IPAddress]::Loopback -and -not ($found | Where-Object { -not [Net.IPAddress]::IsLoopback($_) })
    $suffix = $Port -eq ($Scheme -eq 'https' ? 443 : 80) ? '' : ":$Port"
    "${Scheme}://$($isHere ? $pageHost : '127.0.0.1')$suffix"
}

function Show-PageServer {
    param([object] $Server, [string] $State)
    $scheme = $null
    for ($i = 0; $i -lt 5 -and -not $scheme; $i++) {
        if ($i) { Start-Sleep -Milliseconds 500 }
        $scheme = Get-PageScheme $Server.Port
    }
    if (-not $scheme) { throw "The web page's server (PID $($Server.Process.Id)) is there on port $($Server.Port), and does not answer. Run 'strongbox serve stop' and 'strongbox serve start', with --port if you gave one before." }
    "The web page $State on $(Format-PageAddress $scheme $Server.Port) (PID $($Server.Process.Id))."
}

function Write-PortHolder {
    # Names each other program that holds one of the ports.
    param([int[]] $Ports, [object[]] $Servers)
    foreach ($port in $Ports) {
        $held = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalAddress -in '127.0.0.1', '0.0.0.0', '::' -and $_.OwningProcess -notin $Servers.Process.Id } | Select-Object -First 1
        if (-not $held) { continue }
        $name = (Get-Process -Id $held.OwningProcess -ErrorAction SilentlyContinue).ProcessName ?? 'an unknown program'
        Write-Line "port $port is held by $name (PID $($held.OwningProcess)), which is not the web page. It was left alone."
    }
}

function Write-PageTokenProblem {
    # An empty header is never right. The check throws when no token could be.
    try { $null = & $module { Test-StrongboxPageToken -Header '' } } catch { Write-Line $_.Exception.Message }
}

function Remove-OldServeLog {
    # A start that was killed leaves its file behind.
    foreach ($file in [IO.Directory]::GetFiles([IO.Path]::GetTempPath(), 'strongbox-serve-*.log')) {
        try { if ([IO.File]::GetLastWriteTimeUtc($file) -lt [datetime]::UtcNow.AddDays(-1)) { [IO.File]::Delete($file) } } catch { }
    }
}

function Start-PageServer {
    # Returns the page server that runs on one of the ports afterwards, and throws when there is none.
    param([int[]] $Ports, [string] $PortOption)
    $storeHome = & $module {
        $path = Get-StrongboxHome
        if (-not [IO.Directory]::Exists($path)) { throw (New-StrongboxStoreAbsentError -StoreHome $path) }
        $path
    }
    $log = [IO.Path]::Combine([IO.Path]::GetTempPath(), "strongbox-serve-$([guid]::NewGuid().ToString('N')).log")
    $server, $logText = [IO.Path]::GetFullPath('..\ui\Start-StrongboxUi.ps1', $PSScriptRoot), $log | ForEach-Object { "'$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($_))'" }
    # The server writes to the file itself. With Start-Process's own redirection it would also inherit the output of this
    # command, and a caller that captures that would wait until the server ends.
    $code = "`$log = [IO.StreamWriter]::new([IO.FileStream]::new($logText, 'Create', 'Write', 'ReadWrite, Delete')); `$log.AutoFlush = `$true; `$log = [IO.TextWriter]::Synchronized(`$log); [Console]::SetError(`$log); " +
        "try { & $server $PortOption *>&1 | ForEach-Object { `$log.WriteLine([string]`$_) } } catch { `$log.WriteLine([string]`$_); exit 1 }; exit `$LASTEXITCODE"
    $process = Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -ArgumentList "-NoProfile -Command `"$code`"" -WorkingDirectory $storeHome -WindowStyle Hidden -PassThru
    $isUp = $false
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not $process.HasExited -and $clock.Elapsed.TotalSeconds -lt $pageStartSeconds) {
            Start-Sleep -Milliseconds 250
            $own = Get-StrongboxPageServer -Port $Ports | Where-Object { $_.Process.Id -eq $process.Id }
            if ($own -and (Get-PageScheme $own.Port)) {
                $isUp = $true
                return $own
            }
        }
        $hasEnded = $process.HasExited
        if ($hasEnded) {
            # Another start can have been faster.
            $other = Get-StrongboxPageServer -Port $Ports | Select-Object -First 1
            if ($other) { return $other }
        }
        $said = if ([IO.File]::Exists($log)) {
            $reader = [IO.StreamReader]::new([IO.FileStream]::new($log, 'Open', 'Read', 'ReadWrite, Delete'))
            try { $reader.ReadToEnd().Trim() } finally { $reader.Dispose() }
        }
        $what = $hasEnded ? 'its server ended while it was starting' : "its server did not answer within $pageStartSeconds seconds, and was ended"
        throw "The web page was not started: $what. $($said ? "The server said:`n$said" : 'The server said nothing.')"
    } finally {
        # Also after Ctrl+C.
        if (-not $isUp -and -not $process.HasExited) {
            $process.Kill()
            $null = $process.WaitForExit(10000)
        }
        # The server still has the file open, and what it writes from now on goes nowhere.
        try { [IO.File]::Delete($log) } catch { }
    }
}

function Stop-PageServer {
    param([object] $Server)
    $process = $Server.Process
    $isAsked = $false
    try {
        $signal = [Threading.EventWaitHandle]::OpenExisting("Local\StrongboxPage-$($process.Id)")
        try { $isAsked = $signal.Set() } finally { $signal.Dispose() }
    } catch [Threading.WaitHandleCannotBeOpenedException] {
        # The server of version 1 has no such event.
    }
    if ($isAsked -and $process.WaitForExit($pageStopSeconds * 1000)) { return }
    if (-not $process.HasExited) { $process.Kill() }
    if (-not $process.WaitForExit(10000)) { throw "The web page's server (PID $($process.Id)) could not be stopped." }
    if ($isAsked) { Write-Line 'the server did not stop when asked, so it was ended. If you just copied a secret from the page, it may still be on the clipboard: copy something else now.' }
}

function Invoke-Serve {
    param([string[]] $Words)
    $action = @($Words)[0]
    $read = @{ Usage = $usage.serve; From = [string[]]@($Words | Select-Object -Skip 1) }
    if ($action -eq 'token') {
        $null = Read-Option @read
        New-StrongboxPageToken
        return
    }
    if ($action -notin 'start', 'stop', 'status') { throw "Usage: $($usage.serve)" }
    $given = (Read-Option @read -Valued '--port').Options
    $ports = 443, 80
    $portOption = ''
    if ($given.ContainsKey('--port')) {
        $port = 0
        if (-not [int]::TryParse($given['--port'], [ref] $port) -or $port -lt 1 -or $port -gt 65535) { throw 'Nothing was done: --port needs a whole number, from 1 to 65535.' }
        $ports = @($port)
        $portOption = "-Port $port"
    }
    . ([IO.Path]::GetFullPath('..\ui\Get-StrongboxPageServer.ps1', $PSScriptRoot))
    $servers = @(Get-StrongboxPageServer -Port $ports)
    switch ($action) {
        'start' {
            Remove-OldServeLog
            $state = $servers ? 'is already running' : 'is running'
            if (-not $servers) { $servers = @(Start-PageServer -Ports $ports -PortOption $portOption) }
            foreach ($server in $servers) { Show-PageServer $server $state }
            Write-PageTokenProblem
        }
        'stop' {
            # An open handle keeps Windows from giving a server's id to another program, should the server end by itself
            # while the ones before it are stopped.
            foreach ($server in $servers) { try { $null = $server.Process.Handle } catch { if (-not $server.Process.HasExited) { throw } } }
            foreach ($server in $servers) {
                Stop-PageServer $server
                "The web page on port $($server.Port) was stopped (PID $($server.Process.Id))."
            }
        }
        'status' { foreach ($server in $servers) { Show-PageServer $server 'is running' } }
    }
    if (-not $servers) { "The web page is not running on port $($ports -join ' or ')." }
    Write-PortHolder $ports $servers
}

function Invoke-Program {
    # Returns the exit code of the program.
    param([string[]] $Words)
    $run = @{}
    $at = 0
    while ($at -lt $Words.Count) {
        $name, $rest = $Words[$at] -split '=', 2
        if ($name -ne '--target') { break }
        $at++
        if ($null -eq $rest) {
            if ($at -ge $Words.Count) { throw "Nothing was started: --target needs a value after it. Usage: $($usage.run)" }
            $rest = $Words[$at]
            $at++
        }
        $run.Target = $rest
    }
    if ($at -lt $Words.Count -and $Words[$at] -eq '--') { $at++ }
    if ($at -ge $Words.Count) { throw "Usage: $($usage.run)" }
    Invoke-StrongboxRun @run -Command ([string[]]@($Words | Select-Object -Skip $at))
}

function Write-BackupProblem {
    $line = try { & $module { Get-StrongboxBackupProblem } } catch { "Whether backups are well is unknown: $($_.Exception.Message)" }
    if ($line) { Write-Line (ConvertTo-CliText $line) }
}

function Wait-ClipboardClearing {
    # The clearing runs in this process, and would end with it.
    $clearing = & $module { $script:StrongboxClipboardClearing }
    if (-not $clearing) { return }
    Write-Line 'waiting until then. If you stop this command, the value stays on the clipboard.'
    while ($clearing.InvocationStateInfo.State -eq 'Running') { Start-Sleep -Milliseconds 100 }
}

function Invoke-StoreCommand {
    # Runs any command but 'run'.
    param([string] $Command, [string[]] $Words)
    $read = @{ Usage = $usage[$Command]; From = $Words }
    switch ($Command) {
        'list' {
            $given = Read-Option @read -Switches '--json'
            $secrets = @(Get-StrongboxSecretList)
            if ($given.Options['--json']) { ConvertTo-Json -InputObject $secrets -Depth 5 } else { Show-List $secrets }
        }
        'check' {
            $null = Read-Option @read
            Test-Strongbox
        }
        'get' {
            $given = Read-Option @read -Switches '--real' -Least 1 -Most 1
            Show-StrongboxSecret -Name $given.Words[0] -To print -Real:([bool]$given.Options['--real'])
        }
        'set' {
            # A second word that starts with two dashes gets through here, because Read-NewValue says how to store such a value.
            $given = Read-Option @read -Valued '--purpose', '--owner', '--scope', '--project' -Switches '--from-clipboard', '--real' -Least 1 -Most 2 -AnyLast
            $name = $given.Words[0]
            $notes = Select-Note $given.Options 'purpose', 'owner', 'scope', 'project'
            $value = Read-NewValue -Name $name -Words $given.Words -Options $given.Options
            Invoke-Noted { Set-StrongboxSecret -Name $name -Value $value @notes -InformationAction Continue }
            "Set '$name'."
            if ($given.Options['--from-clipboard']) {
                if (-not (Clear-CopiedValue $value)) { Write-Line 'the clipboard could not be cleared, so it may still hold the value. Copy something else now.' }
                Write-Line "the program you copied '$name' from may have left a copy in the Windows clipboard history. Press Win+V, and delete it there if you see it."
            }
        }
        'note' {
            $given = Read-Option @read -Valued '--purpose', '--owner' -Least 1 -Most 1
            $name = $given.Words[0]
            $notes = Select-Note $given.Options 'purpose', 'owner'
            Invoke-Noted { Set-StrongboxNote -Name $name @notes -InformationAction Continue }
            "Changed the notes of '$name'."
        }
        'generate' {
            if ($Words -match '^--(scope|project)(=|$)') { throw "Nothing was stored: 'generate' makes global secrets only. Use 'strongbox set' for a project's secret." }
            $given = Read-Option @read -Valued '--length', '--purpose', '--owner' -Switches '--force' -Least 1 -Most 1
            $name = $given.Words[0]
            $notes = Select-Note $given.Options 'purpose', 'owner'
            if ($given.Options.ContainsKey('--length')) {
                $length = 0
                if (-not [int]::TryParse($given.Options['--length'], [ref] $length)) { throw 'Nothing was stored: --length needs a whole number, from 12 to 128.' }
                $notes.Length = $length
            }
            Invoke-Noted { New-StrongboxPassword -Name $name @notes -Force:([bool]$given.Options['--force']) -InformationAction Continue }
            "Generated and stored '$name'. Copy it with: strongbox reveal $name"
        }
        'remove' {
            $given = Read-Option @read -Switches '--force' -Least 1 -Most 1
            $name = $given.Words[0]
            if (-not $given.Options['--force'] -and (& $module { Test-StrongboxInteractive })) {
                $stored = Get-StoredName $name
                $kind = $stored -like '*::*' ? 'the secret of one project' : 'the global secret'
                if ($stored -and (Read-Host -Prompt "Remove '$stored', $($kind)? Type '$name' to confirm") -ne $name) { return 'Cancelled. Nothing was removed.' }
            }
            Invoke-Noted { Remove-StrongboxSecret -Name $name -InformationAction Continue }
            "Removed '$name'."
        }
        'reveal' {
            $given = Read-Option @read -Switches '--stdout', '--real' -Least 1 -Most 1
            Show-StrongboxSecret -Name $given.Words[0] -To ($given.Options['--stdout'] ? 'print' : 'clipboard') -Real:([bool]$given.Options['--real'])
            if ($isOwnProcess -and -not $given.Options['--stdout']) { Wait-ClipboardClearing }
        }
        'send' {
            $given = Read-Option @read -Least 1 -Most 1
            Send-StrongboxSecret -Target $given.Words[0]
        }
        'sent' {
            $given = Read-Option @read -Switches '--json'
            $rows = @(Get-StrongboxSentList)
            if ($given.Options['--json']) { ConvertTo-Json -InputObject $rows -Depth 5 } else { Show-SentList $rows }
        }
        'backup' { Invoke-Backup $Words }
        'serve' { Invoke-Serve $Words }
    }
}

$words = (Get-PSCallStack).Count -eq 1 ? (Get-ProcessWordList $PSCommandPath) : $null
$isOwnProcess = $null -ne $words
if ($isOwnProcess) {
    # As UTF-8, whatever the console's code page, which has no place for many letters. 'set <name> -' reads UTF-8 too.
    $utf8 = [Text.UTF8Encoding]::new($false)
    if ([Console]::IsOutputRedirected) {
        $writer = [IO.StreamWriter]::new([Console]::OpenStandardOutput(), $utf8)
        $writer.AutoFlush = $true
        [Console]::SetOut($writer)
    }
    if ([Console]::IsErrorRedirected) {
        $writer = [IO.StreamWriter]::new([Console]::OpenStandardError(), $utf8)
        $writer.AutoFlush = $true
        [Console]::SetError($writer)
    }
} else {
    $words = @(ConvertTo-WordList $args)
}
$command = @($words)[0]
$rest = [string[]]@($words | Select-Object -Skip 1)

if ($command -in $null, '', 'help', '-h', '--help' -or ($command -in @($usage.Keys) -and $command -ne 'run' -and ($rest -contains '--help' -or $rest -contains '-h'))) {
    Show-Usage
    return
}
if ($command -notin @($usage.Keys)) {
    [Console]::Error.WriteLine("Unknown command: $command`n`n$(Show-Usage)")
    exit 1
}

# In a process of its own, what is piped in comes on stdin.
# The variable is read by its name, because 'pwsh -File' reads all of stdin itself for a script that mentions it.
$isPiped = $command -eq 'set' -and -not $isOwnProcess -and $MyInvocation.ExpectingInput
if ($isPiped) { $piped = @((Get-Variable -Name input -ValueOnly) | ForEach-Object { , $_ }) }

try {
    # The installed copy first, then the checkout. A module found by name could be another version.
    $path = '..\Strongbox.psd1', '..\Strongbox\Strongbox.psd1' | ForEach-Object { [IO.Path]::GetFullPath($_, $PSScriptRoot) } | Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
    if (-not $path) { throw "The Strongbox module is not beside '$PSCommandPath'. Install Strongbox again." }
    $module = Import-Module $path -Scope Local -PassThru

    # These two print a value and nothing else.
    $isSilent = $command -eq 'get' -or ($command -eq 'reveal' -and $rest -contains '--stdout')
    if ($command -eq 'run') {
        Write-BackupProblem
        $code = Invoke-Program $rest
        exit $code
    }
    try {
        Invoke-StoreCommand $command $rest
    } catch {
        # A check that ran has named the backup problem among its own.
        if ($command -eq 'check' -and $_.FullyQualifiedErrorId -like 'StrongboxCheckFailed*') { $isSilent = $true }
        throw
    } finally {
        # Afterwards, so that a backup or a set-up that just went well is not called overdue.
        if (-not $isSilent) { Write-BackupProblem }
    }
} catch {
    $text = ConvertTo-CliText $_.Exception.Message
    if ($isOwnProcess) {
        Write-Line $text
        exit 1
    }
    # In the session of a caller, an error it can catch.
    $id = $_.FullyQualifiedErrorId -match '\A(\w+)(,|\z)' ? $Matches[1] : 'StrongboxCommandRefused'
    throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new($text, $_.Exception), $id, $_.CategoryInfo.Category, $_.TargetObject)
}
