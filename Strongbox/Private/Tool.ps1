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
    $extensions = $IsWindows ? @('.exe', '.cmd') : @('')
    foreach ($folder in "$env:PATH".Split([System.IO.Path]::PathSeparator)) {
        if ($IsWindows) { $folder = $folder.Trim().Trim('"') }
        # A relative entry would run a program planted in the current folder.
        if (-not [System.IO.Path]::IsPathFullyQualified($folder)) { continue }
        foreach ($extension in $extensions) {
            $path = [System.IO.Path]::Combine($folder, "$Tool$extension")
            if ([System.IO.File]::Exists($path) -and (Test-StrongboxExecutable $path)) { return $path }
        }
    }
    $install = if ($IsWindows) {
        switch ($Tool) {
            'ssh' { "add Windows' OpenSSH Client under Settings, System, Optional features" }
            'rclone' { 'run: winget install Rclone.Rclone' }
            default { 'run: winget install FiloSottile.age' }
        }
    } else {
        $package = @{ ssh = 'openssh-client'; rclone = 'rclone'; 'systemd-creds' = 'systemd' }[$Tool] ?? 'age'
        "add the package $package"
    }
    throw "$Tool was not found on the PATH. To install it, $install"
}

function Test-StrongboxExecutable {
    param([string] $Path)
    if ($IsWindows) { return $true }
    # The mode of a link says nothing about the file it leads to.
    $target = [System.IO.File]::ResolveLinkTarget($Path, $true)
    $mode = [System.IO.File]::GetUnixFileMode($target ? $target.FullName : $Path)
    ($mode -band [System.IO.UnixFileMode]'UserExecute, GroupExecute, OtherExecute') -ne 0
}

function ConvertTo-StrongboxQuotedArgument {
    # Always quoted: Git's programs expand wildcards and drop single quotes in an unquoted argument.
    # Inside quotes they read every \\ as one backslash; other programs do so only before a quote.
    param([string] $Argument, [switch] $ForGit)
    if ($ForGit) { return '"' + ($Argument -replace '[\\"]', '\$0') + '"' }
    '"' + ($Argument -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

function New-StrongboxToolStart {
    # Returns how to start the program at Path. Throws for an argument that a .cmd would change or act on.
    param([string] $Tool, [string] $Path, [string[]] $Arguments)

    $start = [System.Diagnostics.ProcessStartInfo]::new($Path)
    if (-not $IsWindows) {
        foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
        return $start
    }

    $isCmd = $Path.EndsWith('.cmd', [StringComparison]::OrdinalIgnoreCase)
    $isGit = -not $isCmd -and [System.IO.File]::Exists((Join-Path (Split-Path $Path) 'msys-2.0.dll'))
    $line = @($Arguments | ForEach-Object { ConvertTo-StrongboxQuotedArgument $_ -ForGit:$isGit }) -join ' '
    if (-not $isCmd) {
        $start.Arguments = $line
        return $start
    }

    if ($Path.Contains('%')) { throw "$Tool is at $Path, and a .cmd cannot be started safely from a path with a percent sign." }
    foreach ($argument in $Arguments) {
        # cmd.exe can act on these even inside quotes, depending on how the script passes them on.
        if ($argument -match '["%^&|<>!\x01-\x1f]') {
            throw "An argument for $Tool contains a character that cannot safely pass through ${Path}: one of `" % ^ & | < > ! or a control character. Nothing was started."
        }
    }
    $start.FileName = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
    $start.Arguments = "/d /e:on /v:off /s /c `"`"$Path`" $line`""
    # Keeps cmd.exe from running a program of the same name in the current folder.
    $start.Environment['NoDefaultCurrentDirectoryInExePath'] = '1'
    $start
}

function Invoke-StrongboxTool {
    <#
    .SYNOPSIS
        Runs one of the programs Strongbox uses and returns ExitCode, Output (bytes) and ErrorText.
    .DESCRIPTION
        A value goes in as InputBytes, on stdin. An argument that holds a part of it is refused, and
        ErrorText has every part of it, and every text of Environment, masked. Environment adds to
        the variables of this process; a null value takes one away. With -InputIsEncrypted the
        input is neither looked for nor masked: it holds no value to protect, and a large file
        would take minutes.
    #>
    param(
        [Parameter(Mandatory)] [ValidateSet('age', 'age-keygen', 'ssh', 'rclone', 'systemd-creds')] [string] $Tool,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]] $Arguments,
        # Untyped, because PowerShell's own conversion error would show the value.
        [AllowNull()] $InputBytes,
        [hashtable] $Environment = @{},
        [switch] $InputIsEncrypted
    )
    $ErrorActionPreference = 'Stop'
    if ($null -ne $InputBytes -and $InputBytes -isnot [byte[]]) {
        throw 'InputBytes must be a byte array. Nothing was started.'
    }
    $path = Find-StrongboxTool $Tool

    $secret = $InputIsEncrypted ? $null : $InputBytes
    $refused = Get-StrongboxInputPiece $secret -LinesOnly
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $which = "Argument $($i + 1) for $Tool"
        foreach ($piece in $refused) {
            if ($Arguments[$i].Contains($piece, [StringComparison]::Ordinal)) {
                throw "$which contains text from its input. A value may only travel by stdin. Nothing was started."
            }
        }
        if ($Arguments[$i].Contains([char]0)) { throw "$which contains a zero byte. Nothing was started." }
    }

    # ssh keeps the first value it sees for an option, so these win over later ones.
    $all = $Tool -eq 'ssh' ? @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15') + $Arguments : $Arguments
    $start = New-StrongboxToolStart -Tool $Tool -Path $path -Arguments $all
    $masked = Get-StrongboxInputPiece $secret
    foreach ($name in $Environment.get_Keys()) {
        if ($null -eq $Environment[$name]) { $null = $start.Environment.Remove($name); continue }
        $text = [string]$Environment[$name]
        $start.Environment[$name] = $text
        if ($text.Trim().Length -ge 4) { $null = $masked.Add($text) }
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
            ErrorText = Hide-StrongboxInput ([System.Text.Encoding]::UTF8.GetString($errors.ToArray())) $masked
        }
    } finally {
        if ($started -and -not $process.HasExited) { $process.Kill($true) }
        $process.Dispose()
    }
}
