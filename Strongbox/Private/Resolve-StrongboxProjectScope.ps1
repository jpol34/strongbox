function Invoke-StrongboxProjectGit {
    # Asks git about one repo, and returns its exit code and output lines. The exit code is null when git did not start.
    param([Parameter(Mandatory)][string] $GitPath, [Parameter(Mandatory)][string[]] $Arguments)
    try {
        $start = [System.Diagnostics.ProcessStartInfo]::new((Find-StrongboxTool 'git'))
        # Without --git-dir, git passes over a damaged repo and answers for the one around it.
        foreach ($argument in @("--git-dir=$GitPath") + $Arguments) { $start.ArgumentList.Add($argument) }
        # The caller's GIT_* variables, such as those git sets for a hook, can bring in another repo's settings.
        foreach ($name in @($start.Environment.Keys) -like 'GIT_*') { $null = $start.Environment.Remove($name) }
        $start.WorkingDirectory = [System.IO.Path]::GetDirectoryName($GitPath)
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $process = [System.Diagnostics.Process]::Start($start)
    } catch {
        return [pscustomobject]@{ ExitCode = $null; Lines = @() }
    }
    try {
        $errors = $process.StandardError.ReadToEndAsync()
        $output = $process.StandardOutput.ReadToEnd()
        $null = $errors.GetAwaiter().GetResult()
        $process.WaitForExit()
        [pscustomobject]@{ ExitCode = $process.ExitCode; Lines = @($output -split '\r?\n' | Where-Object { $_ }) }
    } finally { $process.Dispose() }
}

function Resolve-StrongboxProjectScope {
    <#
    .SYNOPSIS
        Resolves the current project's repo slug by walking up from $PWD to the nearest .git.
    .DESCRIPTION
        Returns $null when no .git is found between $PWD and the filesystem root, which means the
        caller is not inside any repo and only global-scoped secrets apply. When a repo is found,
        the slug is everything after the host in 'origin's URL (e.g. owner/repo, or a full nested
        path like group/subgroup/repo), or the URL's last part when it has no parseable host
        segment. Without an origin it is the name of the main checkout's folder, also in a linked
        worktree. Throws when git cannot say, because a guessed slug would make an existing project
        secret look absent.

        The answer is read anew on each call: a folder can become a repo, and an origin can change,
        while a session is open.
    #>
    param()
    $ErrorActionPreference = 'Stop'

    if ($PWD.Provider.Name -ne 'FileSystem') { return $null }

    # Links are followed first: the parents of a junction are not those of the folder it leads to.
    $dir = [System.IO.DirectoryInfo]::new((Resolve-StrongboxFolderPath -Path $PWD.ProviderPath))
    while ($dir -and -not (Test-Path -LiteralPath (Join-Path $dir.FullName '.git'))) { $dir = $dir.Parent }
    if (-not $dir) { return $null }
    $gitPath = Join-Path $dir.FullName '.git'

    $answer = Invoke-StrongboxProjectGit -GitPath $gitPath -Arguments 'remote', 'get-url', 'origin'
    if ($answer.ExitCode -eq 0 -and $answer.Lines) {
        $trimmed = ($answer.Lines[0].Trim().TrimEnd('/')) -replace '\.git$', ''
        if ($trimmed -match '^(?:\w+://[^/]+/|[^/:]+:)(.+)$') { return $matches[1] }
        return ($trimmed -split '[/\\]')[-1]
    }

    $what = $null
    # git exits with 2 when the repo has no such remote.
    if ($answer.ExitCode -eq 2) {
        $answer = Invoke-StrongboxProjectGit -GitPath $gitPath -Arguments 'rev-parse', '--path-format=absolute', '--git-dir', '--git-common-dir'
        if ($answer.ExitCode -eq 0 -and $answer.Lines.Count -eq 2) {
            $own, $common = $answer.Lines | ForEach-Object { [System.IO.DirectoryInfo]::new($_) }
            # A main checkout, whose git data may be kept elsewhere, as a submodule's is.
            if ($own.FullName -eq $common.FullName) { return $dir.Name }
            if ($common.Name -eq '.git') { return $common.Parent.Name }
            $what = 'the repo has no origin, and this worktree does not lead to a main checkout'
        }
    }
    if (-not $what) {
        $what = $null -eq $answer.ExitCode ? 'git could not be started' : "git failed with exit code $($answer.ExitCode)"
    }
    throw (New-StrongboxError -Id 'StrongboxProjectUnknown' -Category ResourceUnavailable -Message "The project of the current folder is unknown: $what. Run 'git remote get-url origin' there to see why, or give the secret's full name, NAME::owner/repo.")
}
