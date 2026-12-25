function Get-StrongboxInputPiece {
    <#
    The texts to look for in arguments and error messages: the input as a whole and, because input can
    be a file of several values, each line and the value of each NAME=value line.
    Lines and values under four characters are left out, because they match ordinary text.
    -LinesOnly leaves out the bare values: a host or user name in an argument can equal one of them.
    #>
    param([byte[]] $InputBytes, [switch] $LinesOnly)
    $pieces = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($InputBytes.Length) {
        $text = [System.Text.Encoding]::UTF8.GetString($InputBytes)
        foreach ($whole in $text, $text.TrimEnd("`r", "`n"), $text.Trim()) {
            if ($whole.Trim()) { $null = $pieces.Add($whole) }
        }
        foreach ($line in $text.Split("`n")) {
            $line = $line.Trim()
            if ($line.Length -ge 4) { $null = $pieces.Add($line) }
            if (-not $LinesOnly -and $line -match '^\w+=(.*)$') {
                $value = $Matches[1]
                if ($value -match '^([''"])(.*)\1$') { $value = $Matches[2] }
                if ($value.Trim().Length -ge 4) { $null = $pieces.Add($value) }
            }
        }
    }
    , $pieces
}

function Hide-StrongboxInput {
    param([string] $Text, [System.Collections.Generic.HashSet[string]] $Pieces)
    $found = foreach ($piece in $Pieces) {
        if ($Text.Contains($piece, [StringComparison]::Ordinal)) { $piece }
    }
    if (-not $found) { return $Text }
    # One pass, longest first, so a short piece cannot break up a longer one or a mask.
    $pattern = @($found | Sort-Object -Property Length -Descending | ForEach-Object { [regex]::Escape($_) }) -join '|'
    [regex]::Replace($Text, $pattern, '[masked]', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Find-StrongboxTool {
    param([string] $Tool)
    foreach ($folder in "$env:PATH".Split([System.IO.Path]::PathSeparator)) {
        $folder = $folder.Trim().Trim('"')
        # A relative entry would run a program planted in the current folder.
        if (-not [System.IO.Path]::IsPathFullyQualified($folder)) { continue }
        foreach ($extension in '.exe', '.cmd') {
            $path = [System.IO.Path]::Combine($folder, "$Tool$extension")
            if ([System.IO.File]::Exists($path)) { return $path }
        }
    }
    $install = switch ($Tool) {
        'ssh' { "add Windows' OpenSSH Client under Settings, System, Optional features" }
        'railway' { 'run: npm install -g @railway/cli' }
        default { 'run: winget install FiloSottile.age' }
    }
    throw "$Tool was not found on the PATH. To install it, $install"
}

function ConvertTo-StrongboxQuotedArgument {
    # Always quoted: Git's programs expand wildcards and drop single quotes in an unquoted argument.
    # Inside quotes they read every \\ as one backslash; other programs do so only before a quote.
    param([string] $Argument, [switch] $ForGit)
    if ($ForGit) { return '"' + ($Argument -replace '[\\"]', '\$0') + '"' }
    '"' + ($Argument -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

function Resolve-StrongboxToolCall {
    <#
    Returns the program's path, or throws when Invoke-StrongboxTool would refuse the call. It starts nothing, so a
    sender can check a call before it records one.
    #>
    param(
        [Parameter(Mandatory)][string] $Tool,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]] $Arguments,
        [AllowNull()] $InputBytes
    )
    $ErrorActionPreference = 'Stop'
    if ($null -ne $InputBytes -and $InputBytes -isnot [byte[]]) {
        throw 'InputBytes must be a byte array. Nothing was started.'
    }
    $path = Find-StrongboxTool $Tool
    $isCmd = $path.EndsWith('.cmd', [StringComparison]::OrdinalIgnoreCase)
    if ($isCmd -and $path.Contains('%')) { throw "$Tool is at $path, and a .cmd cannot be started safely from a path with a percent sign." }
    $refused = Get-StrongboxInputPiece $InputBytes -LinesOnly

    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $which = "Argument $($i + 1) for $Tool"
        foreach ($piece in $refused) {
            if ($Arguments[$i].Contains($piece, [StringComparison]::Ordinal)) {
                throw "$which contains text from its input. A value may only travel by stdin. Nothing was started."
            }
        }
        if ($Arguments[$i].Contains([char]0)) { throw "$which contains a zero byte. Nothing was started." }
        # cmd.exe can act on these even inside quotes, depending on how the script passes them on.
        if ($isCmd -and $Arguments[$i] -match '["%^&|<>!\x01-\x1f]') {
            throw "$which contains a character that cannot safely pass through ${path}: one of `" % ^ & | < > ! or a control character. Nothing was started."
        }
    }

    $path
}

function Invoke-StrongboxTool {
    param(
        [Parameter(Mandatory)][ValidateSet('ssh', 'railway', 'age', 'age-keygen')][string] $Tool,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]] $Arguments,
        # Untyped, because PowerShell's own conversion error would show the value.
        [AllowNull()] $InputBytes
    )
    $ErrorActionPreference = 'Stop'
    $path = Resolve-StrongboxToolCall -Tool $Tool -Arguments $Arguments -InputBytes $InputBytes
    $isCmd = $path.EndsWith('.cmd', [StringComparison]::OrdinalIgnoreCase)

    # ssh keeps the first value it sees for an option, so these win over later ones.
    $all = $Tool -eq 'ssh' ? @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15') + $Arguments : $Arguments
    $isGit = -not $isCmd -and [System.IO.File]::Exists((Join-Path (Split-Path $path) 'msys-2.0.dll'))
    $line = @($all | ForEach-Object { ConvertTo-StrongboxQuotedArgument $_ -ForGit:$isGit }) -join ' '

    $start = [System.Diagnostics.ProcessStartInfo]::new()
    if ($isCmd) {
        $start.FileName = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
        $start.Arguments = "/d /e:on /v:off /s /c `"`"$path`" $line`""
        # Keeps cmd.exe from running a program of the same name in the current folder.
        $start.Environment['NoDefaultCurrentDirectoryInExePath'] = '1'
    } else {
        $start.FileName = $path
        $start.Arguments = $line
    }
    $start.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $start
    $started = $false
    # Short waits in a loop let Ctrl+C stop the call.
    $wait = { param($Task) while ([System.Threading.Tasks.Task]::WaitAny(@($Task), 100) -lt 0) { } }
    try {
        $started = $process.Start()
        # Both outputs are read while stdin is written: a full pipe on one side would block the other.
        $output = [System.IO.MemoryStream]::new()
        $errors = [System.IO.MemoryStream]::new()
        $readOutput = $process.StandardOutput.BaseStream.CopyToAsync($output)
        $readErrors = $process.StandardError.BaseStream.CopyToAsync($errors)
        $stdin = $process.StandardInput.BaseStream
        if ($InputBytes.Length) {
            $write = $stdin.WriteAsync($InputBytes, 0, $InputBytes.Length)
            & $wait $write
            # A program that exits early closes the pipe; its exit code tells the caller why.
            if ($write.IsFaulted -and $write.Exception.InnerException -isnot [System.IO.IOException]) {
                throw $write.Exception.InnerException
            }
        }
        $stdin.Dispose()
        & $wait $readOutput
        & $wait $readErrors
        $null = $readOutput.GetAwaiter().GetResult()
        $null = $readErrors.GetAwaiter().GetResult()
        while (-not $process.WaitForExit(100)) { }

        [pscustomobject]@{
            ExitCode  = $process.ExitCode
            Output    = [byte[]] $output.ToArray()
            ErrorText = Hide-StrongboxInput ([System.Text.Encoding]::UTF8.GetString($errors.ToArray())) (Get-StrongboxInputPiece $InputBytes)
        }
    } finally {
        if ($started -and -not $process.HasExited) { $process.Kill($true) }
        $process.Dispose()
    }
}
