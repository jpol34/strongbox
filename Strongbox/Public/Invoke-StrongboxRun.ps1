function Find-StrongboxProgram {
    # Returns the full path of the program a command names: on Windows an .exe, .com, .cmd, .bat or .ps1, elsewhere an
    # executable file.
    param([string] $Name)
    $isPath = $Name -match ($IsWindows ? '[\\/:]' : '/')
    $folders = if ($isPath) { (Get-Location -PSProvider FileSystem).ProviderPath } else {
        # A relative entry would run a program planted in the current folder.
        "$env:PATH".Split([IO.Path]::PathSeparator) | ForEach-Object { $IsWindows ? $_.Trim().Trim('"') : $_ } | Where-Object { [IO.Path]::IsPathFullyQualified($_) }
    }
    $names = @($Name)
    if ($IsWindows) {
        $extensions = '.exe', '.com', '.cmd', '.bat', '.ps1'
        $names = @($Name) * ([IO.Path]::GetExtension($Name) -in $extensions) + @($extensions | ForEach-Object { "$Name$_" })
    }
    foreach ($folder in $folders) {
        foreach ($candidate in $names) {
            $path = [IO.Path]::GetFullPath($candidate, $folder)
            if ([IO.File]::Exists($path) -and (Test-StrongboxExecutable $path)) { return $path }
        }
    }
    $where = $isPath ? 'at that path' : 'on the PATH'
    $hint = $IsWindows ?
        'It must be an .exe, .com, .cmd, .bat or .ps1. For a command of a shell, start the shell, as in: pwsh -Command ... or cmd /c ... A program in the current folder needs .\ before its name.' :
        'It must be an executable file. For a command of a shell, start the shell, as in: sh -c ... A program in the current folder needs ./ before its name.'
    throw (New-StrongboxError -Id 'StrongboxCommandRefused' -Category InvalidArgument -Message "Nothing was started: there is no program '$Name' $where. $hint")
}

function ConvertTo-StrongboxBatchArgument {
    # cmd.exe reads the line before the program does. A doubled quote stays inside the quotes for both, so nothing
    # after it is taken as a command. %cd:~,% expands to nothing and keeps the percent sign before it from naming a variable.
    param([string] $Argument)
    '"' + ($Argument -replace '(\\*)"', '$1$1""' -replace '(\\+)$', '$1$1' -replace '%', '%%cd:~,%') + '"'
}

function Set-StrongboxWindowsStart {
    # Fills in the program and its arguments as the one line of text that Windows starts a program with.
    param([Diagnostics.ProcessStartInfo] $Start, [string] $Path, [string[]] $Arguments)
    $longest = 32766
    if ([IO.Path]::GetExtension($Path) -in '.cmd', '.bat') {
        $longest = 8191
        $Start.FileName = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
        $line = @(@($Path) + $Arguments | ForEach-Object { ConvertTo-StrongboxBatchArgument $_ }) -join ' '
        $Start.Arguments = "/d /e:on /v:off /s /c `"$line`""
    } else {
        $forGit = $false
        if ([IO.Path]::GetExtension($Path) -eq '.ps1') {
            $Arguments = @('-NoProfile', '-File', $Path) + $Arguments
            $Path = Join-Path $PSHOME 'pwsh.exe'
        } else {
            $folder = [IO.Path]::GetDirectoryName($Path)
            # Git's bin\bash.exe and bin\sh.exe hand their line on to the ones in usr\bin.
            $forGit = [IO.File]::Exists([IO.Path]::Combine($folder, 'msys-2.0.dll')) -or
                ([IO.Path]::GetFileName($Path) -in 'bash.exe', 'sh.exe' -and [IO.File]::Exists([IO.Path]::GetFullPath('..\usr\bin\msys-2.0.dll', $folder)))
        }
        $Start.FileName = $Path
        $Start.Arguments = @($Arguments | ForEach-Object { ConvertTo-StrongboxQuotedArgument $_ -ForGit:$forGit }) -join ' '
    }
    # The three are the quotes around the program and the space after it.
    if ($Start.FileName.Length + $Start.Arguments.Length + 3 -gt $longest) {
        throw (New-StrongboxError -Id 'StrongboxCommandRefused' -Category InvalidArgument -Message "Nothing was started: the command is too long. Windows takes at most $longest characters for this program, quotes included.")
    }
}

function New-StrongboxProgramStart {
    # Turns a command into the way to start it, or throws when one of its arguments cannot be passed on unchanged.
    param([string[]] $Command)
    if (-not $Command -or -not $Command[0]) {
        throw (New-StrongboxError -Id 'StrongboxCommandRefused' -Category InvalidArgument -Message 'Nothing was started: name a program to run.')
    }
    $path = Find-StrongboxProgram $Command[0]
    $arguments = @($Command | Select-Object -Skip 1)
    $isBatch = $IsWindows -and [IO.Path]::GetExtension($path) -in '.cmd', '.bat'
    for ($i = 0; $i -lt $arguments.Count; $i++) {
        $fault = if ($arguments[$i].Contains([char]0)) { 'a zero byte' } elseif ($isBatch -and $arguments[$i] -match '[\r\n]') { "a line break, which cannot pass through $path" }
        if ($fault) {
            throw (New-StrongboxError -Id 'StrongboxCommandRefused' -Category InvalidArgument -Message "Nothing was started: argument $($i + 1) contains $fault.")
        }
    }

    $start = [Diagnostics.ProcessStartInfo]::new($path)
    if ($IsWindows) {
        Set-StrongboxWindowsStart -Start $start -Path $path -Arguments $arguments
    } else {
        foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    }
    $start.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
    $start.UseShellExecute = $false
    # Stdin is not redirected, so the child has the caller's own.
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start
}

function Invoke-StrongboxMaskedProgram {
    # Starts the program, copies its output to this process's stdout and stderr with the pieces masked, and returns its exit code.
    param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo] $Start, [Parameter(Mandatory)][object] $Mask)
    $latin = [Text.Encoding]::Latin1
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $Start
    $started = $false
    try {
        try { $started = $process.Start() } catch {
            throw (New-StrongboxError -Id 'StrongboxRunFailed' -Message "The program was not started: $($_.Exception.GetBaseException().Message)")
        }
        $open = [Collections.Generic.List[object]]::new()
        foreach ($pair in @($process.StandardOutput, [Console]::OpenStandardOutput()), @($process.StandardError, [Console]::OpenStandardError())) {
            $buffer = [byte[]]::new(65536)
            $from = $pair[0].BaseStream
            $open.Add([pscustomobject]@{ From = $from; To = $pair[1]; Buffer = $buffer; State = New-StrongboxMaskState; Read = $from.ReadAsync($buffer, 0, $buffer.Length) })
        }
        while ($open.Count) {
            # Short waits let Ctrl+C stop the call.
            if ([Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($open.Read), 100) -lt 0) { continue }
            foreach ($stream in @($open | Where-Object { $_.Read.IsCompleted })) {
                $count = $stream.Read.GetAwaiter().GetResult()
                $shown = Hide-StrongboxValue -Mask $Mask -State $stream.State -Text $latin.GetString($stream.Buffer, 0, $count) -Final:($count -eq 0)
                if ($shown) {
                    $bytes = $latin.GetBytes($shown)
                    $stream.To.Write($bytes, 0, $bytes.Length)
                }
                if ($count) { $stream.Read = $stream.From.ReadAsync($stream.Buffer, 0, $stream.Buffer.Length) } else { $null = $open.Remove($stream) }
            }
        }
        while (-not $process.WaitForExit(100)) { }
        $process.ExitCode
    } finally {
        if ($started -and -not $process.HasExited) { $process.Kill($true) }
        $process.Dispose()
    }
}

function Get-StrongboxRunSecret {
    # Returns the secrets to give, each with Name, Env and Optional: those of the current repo's strongbox.json that have
    # a variable, and those of -Env, which wins.
    param([hashtable] $Env)
    $file = Read-StrongboxProjectFile
    if (-not $file -and -not $Env.Count) {
        throw (New-StrongboxError -Id 'StrongboxRunRefused' -Category InvalidArgument -Message 'Nothing was started: no secret was named with --env, and the current folder is in no repo with a strongbox.json at its root.')
    }
    $wanted = [Collections.Generic.Dictionary[string, object]]::new($IsWindows ? [StringComparer]::OrdinalIgnoreCase : [StringComparer]::Ordinal)
    foreach ($secret in $file.Secrets | Where-Object Env) { $wanted[$secret.Env] = $secret }
    foreach ($pair in $Env.GetEnumerator()) {
        if ($pair.Key -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*\z' -or [string]::IsNullOrWhiteSpace($pair.Value)) {
            throw (New-StrongboxError -Id 'StrongboxRunRefused' -Category InvalidArgument -Message 'Nothing was started: --env takes VAR=secret.name, where VAR has only letters, digits and _, and does not start with a digit.')
        }
        $wanted[$pair.Key] = [pscustomobject]@{ Name = [string]$pair.Value; Env = $pair.Key; Optional = $false }
    }
    $wanted.Values
}

function Invoke-StrongboxRun {
    <#
    .SYNOPSIS
        Runs a program with secrets in its environment, and masks them in its output.
    .DESCRIPTION
        The secrets are those of the strongbox.json at the root of the current repo, and those of -Env.
        Returns the program's exit code. Its output is not in the pipeline: it goes to the stdout and stderr of this
        process as it is written, with each value replaced by [strongbox:NAME], where NAME is the secret's stored name.
        The program shares this process's stdin. The call lasts until the program and everything that holds its output have ended.

        Nothing is started when a secret is absent, unless it is marked optional: that one is left out and named on stderr.
        Values under four characters are not masked, and are named there too, as are values whose lines are all that short.
        A line that short in a longer value is masked only as part of the whole value. A program that writes a value in another
        form, such as base64 or JSON with escaped quotes, shows it. So does one that cuts a value short, as a formatted table
        does with a long column: the part it prints is not masked.
        Output that ends, without a line end, in four or more characters that start a value is masked there, whatever they are.
    .PARAMETER Env
        Names of secrets by the variable each goes in. One of these wins over the same variable of strongbox.json.
    .PARAMETER Command
        The program, by name or path, and its arguments. On Windows an .exe, .com, .cmd, .bat or .ps1, elsewhere any
        executable file. No shell reads the arguments.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([hashtable] $Env = @{}, [Parameter(Position = 0)][string[]] $Command)
    $ErrorActionPreference = 'Stop'

    $start = New-StrongboxProgramStart $Command
    $absent = [Collections.Generic.List[string]]::new()
    $skipped = [Collections.Generic.List[string]]::new()
    # Two names can lead to one secret. It is read once, so that both variables get the same value.
    $read = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($secret in Get-StrongboxRunSecret $Env) {
        $stored = (Resolve-StrongboxSecretTarget -Name $secret.Name).InternalName
        if (-not $read.ContainsKey($stored)) {
            $read[$stored] = [pscustomobject]@{ Name = $stored; Value = Get-StrongboxSecret -Name $secret.Name -Optional }
        }
        $value = $read[$stored].Value
        if (-not $value) {
            if ($secret.Optional) { $skipped.Add($secret.Env) } elseif (-not $absent.Contains("'$($secret.Name)'")) { $absent.Add("'$($secret.Name)'") }
            continue
        }
        $fault = if ($value.Contains([char]0)) { 'holds a zero byte' } elseif ($IsWindows -and $value.Length -gt 32766) { 'is longer than 32766 characters' }
        if ($fault) {
            throw (New-StrongboxError -Id 'StrongboxValueRefused' -Category InvalidArgument -Name $secret.Name -Message "Nothing was started: the value of secret '$($secret.Name)' $fault, and no environment variable can carry it.")
        }
        $start.Environment[$secret.Env] = $value
    }
    if ($absent.Count) {
        throw (New-StrongboxError -Id 'StrongboxSecretAbsent' -Category ObjectNotFound -Message "Nothing was started. These secrets were not found or could not be read: $($absent -join ', ').")
    }
    $mask = New-StrongboxMask @($read.Values | Where-Object Value)
    if ($skipped.Count) { [Console]::Error.WriteLine("Strongbox: left out, because they are optional and were not found or could not be read: $($skipped -join ', ').") }
    Write-StrongboxShortWarning $mask.Short
    Invoke-StrongboxMaskedProgram -Start $start -Mask $mask
}
