function Find-StrongboxProgram {
    # Returns the full path of the .exe, .com, .cmd, .bat or .ps1 a command names.
    param([string] $Name)
    $extensions = '.exe', '.com', '.cmd', '.bat', '.ps1'
    $names = @($Name) * ([IO.Path]::GetExtension($Name) -in $extensions) + @($extensions | ForEach-Object { "$Name$_" })
    $isPath = $Name -match '[\\/:]'
    $folders = if ($isPath) { (Get-Location -PSProvider FileSystem).ProviderPath } else {
        # A relative entry would run a program planted in the current folder.
        "$env:PATH".Split([IO.Path]::PathSeparator) | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { [IO.Path]::IsPathFullyQualified($_) }
    }
    foreach ($folder in $folders) {
        foreach ($candidate in $names) {
            $path = [IO.Path]::GetFullPath($candidate, $folder)
            if ([IO.File]::Exists($path)) { return $path }
        }
    }
    $where = $isPath ? 'at that path' : 'on the PATH'
    throw (New-StrongboxError -Id 'StrongboxCommandRefused' -Category InvalidArgument -Message "Nothing was started: there is no program '$Name' $where. It must be an .exe, .com, .cmd, .bat or .ps1. For a command of a shell, start the shell, as in: pwsh -Command ... or cmd /c ... A program in the current folder needs .\ before its name.")
}

function ConvertTo-StrongboxBatchArgument {
    # cmd.exe reads the line before the program does. A doubled quote stays inside the quotes for both, so nothing
    # after it is taken as a command. %cd:~,% expands to nothing and keeps the percent sign before it from naming a variable.
    param([string] $Argument)
    '"' + ($Argument -replace '(\\*)"', '$1$1""' -replace '(\\+)$', '$1$1' -replace '%', '%%cd:~,%') + '"'
}

function New-StrongboxProgramStart {
    # Turns a command into the way to start it, or throws when one of its arguments cannot be passed on unchanged.
    param([string[]] $Command)
    if (-not $Command -or -not $Command[0]) {
        throw (New-StrongboxError -Id 'StrongboxCommandRefused' -Category InvalidArgument -Message 'Nothing was started: name a program to run.')
    }
    $path = Find-StrongboxProgram $Command[0]
    $arguments = @($Command | Select-Object -Skip 1)
    $isBatch = [IO.Path]::GetExtension($path) -in '.cmd', '.bat'
    for ($i = 0; $i -lt $arguments.Count; $i++) {
        $fault = if ($arguments[$i].Contains([char]0)) { 'a zero byte' } elseif ($isBatch -and $arguments[$i] -match '[\r\n]') { "a line break, which cannot pass through $path" }
        if ($fault) {
            throw (New-StrongboxError -Id 'StrongboxCommandRefused' -Category InvalidArgument -Message "Nothing was started: argument $($i + 1) contains $fault.")
        }
    }

    $start = [Diagnostics.ProcessStartInfo]::new()
    $longest = 32766
    if ($isBatch) {
        $longest = 8191
        $start.FileName = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
        $line = @(@($path) + $arguments | ForEach-Object { ConvertTo-StrongboxBatchArgument $_ }) -join ' '
        $start.Arguments = "/d /e:on /v:off /s /c `"$line`""
    } else {
        $forGit = $false
        if ([IO.Path]::GetExtension($path) -eq '.ps1') {
            $arguments = @('-NoProfile', '-File', $path) + $arguments
            $path = Join-Path $PSHOME 'pwsh.exe'
        } else {
            $folder = [IO.Path]::GetDirectoryName($path)
            # Git's bin\bash.exe and bin\sh.exe hand their line on to the ones in usr\bin.
            $forGit = [IO.File]::Exists([IO.Path]::Combine($folder, 'msys-2.0.dll')) -or
                ([IO.Path]::GetFileName($path) -in 'bash.exe', 'sh.exe' -and [IO.File]::Exists([IO.Path]::GetFullPath('..\usr\bin\msys-2.0.dll', $folder)))
        }
        $start.FileName = $path
        $start.Arguments = @($arguments | ForEach-Object { ConvertTo-StrongboxQuotedArgument $_ -ForGit:$forGit }) -join ' '
    }
    # The three are the quotes around the program and the space after it.
    if ($start.FileName.Length + $start.Arguments.Length + 3 -gt $longest) {
        throw (New-StrongboxError -Id 'StrongboxCommandRefused' -Category InvalidArgument -Message "Nothing was started: the command is too long. Windows takes at most $longest characters for this program, quotes included.")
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

function Invoke-StrongboxRun {
    <#
    .SYNOPSIS
        Runs a program with the secrets of the current repo's strongbox.json in its environment, and masks them in its output.
    .DESCRIPTION
        Returns the program's exit code. Its output is not in the pipeline: it goes to the stdout and stderr of this
        process as it is written, with each value replaced by [strongbox:NAME], where NAME is the secret's stored name.
        The program shares this process's stdin. The call lasts until the program and everything that holds its output have ended.

        Nothing is started when a secret is absent, unless it is marked optional: that one is left out and named on stderr.
        Values under four characters are not masked, and are named there too, as are values whose lines are all that short.
        A line that short in a longer value is masked only as part of the whole value. A program that writes a value in another
        form, such as base64 or JSON with escaped quotes, shows it. So does one that cuts a value short, as a formatted table
        does with a long column: the part it prints is not masked.
        Output that ends, without a line end, in four or more characters that start a value is masked there, whatever they are.
    .PARAMETER Target
        A target of strongbox.json, whose secrets are the only ones given. One of kind run is recorded: see Get-StrongboxSentList.
        Without it the program gets every secret of the file that has a variable name.
    .PARAMETER Command
        The program, by name or path, and its arguments. An .exe, .com, .cmd, .bat or .ps1.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([string] $Target, [Parameter(Position = 0)][string[]] $Command)
    $ErrorActionPreference = 'Stop'

    $start = New-StrongboxProgramStart $Command
    $file = Read-StrongboxProjectFile
    if (-not $file) {
        throw (New-StrongboxError -Id 'StrongboxTargetRefused' -Category InvalidArgument -Message 'Nothing was started: the current folder is in no repo with a strongbox.json, or there is no strongbox.json at its root.')
    }
    $entry = $null
    if ($PSBoundParameters.ContainsKey('Target')) {
        $entry = $file.Targets | Where-Object Id -EQ $Target
        if (-not $entry) {
            throw (New-StrongboxError -Id 'StrongboxTargetRefused' -Category InvalidArgument -Name $Target -Message "Nothing was started: strongbox.json has no target '$Target'.")
        }
    }
    # The file is found by the folder's path, and secrets by where a link in that path leads.
    if ((Resolve-StrongboxProjectScope) -cne $file.Project) {
        throw (New-StrongboxError -Id 'StrongboxTargetRefused' -Category InvalidArgument -Message "Nothing was started: the current folder is a link into another repo than the one whose strongbox.json applies. Go to the root of '$($file.Project)' and try again.")
    }

    $recorded = $entry.Kind -ceq 'run'
    $lock = $recorded ? (Enter-StrongboxSendLock -Project $file.Project -Target $entry.Id) : $null
    try {
        $absent = [Collections.Generic.List[string]]::new()
        $skipped = [Collections.Generic.List[string]]::new()
        # Two declared names can lead to one record. It is read once, so that both variables get the same value.
        $read = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($secret in $file.Secrets | Where-Object { $_.Env -and (-not $entry -or $_.Env -cin $entry.Secrets) }) {
            $record = Resolve-StrongboxTarget -Name $secret.Name
            if ($record -and -not $read.ContainsKey($record.Name)) {
                $read[$record.Name] = [pscustomobject]@{ Name = $record.Name; Record = $record; Value = Read-StrongboxValue -Record $record -Use child }
            }
            # An empty value counts as absent, as it does for every reader.
            if ($record -and $read[$record.Name].Value) {
                $value = $read[$record.Name].Value
                if ($value.Contains([char]0) -or $value.Length -gt 32766) {
                    throw (New-StrongboxError -Id 'StrongboxValueRefused' -Category InvalidArgument -Name $secret.Name -Message "Nothing was started: the value of secret '$($secret.Name)' holds a zero byte or is longer than 32766 characters, and no environment variable can carry it.")
                }
                $start.Environment[$secret.Env] = $value
            } elseif ($secret.Optional) {
                $skipped.Add($secret.Env)
            } else {
                $absent.Add("'$($secret.Name)'")
            }
        }
        if ($absent.Count) {
            throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Message "Nothing was started. These secrets were not found: $($absent -join ', ').")
        }
        $given = @($read.Values | Where-Object Value)
        $mask = New-StrongboxMask $given
        if ($skipped.Count) { [Console]::Error.WriteLine("Strongbox: left out, because they are optional and not in the store: $($skipped -join ', ').") }
        Write-StrongboxShortWarning $mask.Short

        $recorded = $recorded -and $given.Count
        if ($recorded) {
            $sent = @{ Project = $file.Project; Target = $entry.Id; Place = ''; Records = $given.Record }
            $path = Get-StrongboxSentPath -Project $file.Project -Target $entry.Id -StoreHome (Get-StrongboxHome)
            $before = [IO.File]::Exists($path) ? (Read-StrongboxFile -Path $path) : $null
            Save-StrongboxSent @sent -State may-hold
        }
        try {
            $code = Invoke-StrongboxMaskedProgram -Start $start -Mask $mask
        } catch {
            # Windows refused the program, so the target received nothing. The send lock keeps other writers of this file away.
            if ($recorded -and $_.FullyQualifiedErrorId -like 'StrongboxRunFailed*') {
                if ($null -eq $before) { [IO.File]::Delete($path) } else { Write-StrongboxFile -Path $path -Bytes $before }
            }
            throw
        }
        if ($recorded -and $code -eq 0) {
            try { Save-StrongboxSent @sent -State sent } catch {
                [Console]::Error.WriteLine("Strongbox: the program ended well, but target '$($entry.Id)' stays listed as may hold: $($_.Exception.Message)")
            }
        }
        $code
    } finally {
        if ($lock) { Exit-StrongboxLock -Lock $lock }
    }
}
