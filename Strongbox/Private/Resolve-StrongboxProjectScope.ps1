$script:StrongboxProjectScopeCache = @{}

function Resolve-StrongboxProjectScope {
    <#
    .SYNOPSIS
        Resolves the current project's repo slug by walking up from $PWD to the nearest .git.
    .DESCRIPTION
        Returns $null when no .git directory is found between $PWD and the filesystem root, which
        means the caller is not inside any repo and only global-scoped secrets apply. When a repo
        is found, the slug is everything after the host in 'origin's URL (e.g. owner/repo, or a
        full nested path like group/subgroup/repo) - falling back to the repo folder's name when
        there's no origin remote or the URL has no parseable host segment. Throws when git cannot
        say, because a guessed slug would make an existing project secret look absent.

        Result is memoized per $PWD for the life of the process - callers like
        Import-StrongboxSecretEnv loop over many names from the same directory, and each call
        would otherwise re-walk the filesystem and re-shell out to git for an answer that can't
        change mid-loop.
    #>
    param()
    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $false

    if ($PWD.Provider.Name -ne 'FileSystem') { return $null }
    if ($script:StrongboxProjectScopeCache.ContainsKey($PWD.Path)) {
        return $script:StrongboxProjectScopeCache[$PWD.Path]
    }

    $result = $null
    $dir = Get-Item -LiteralPath $PWD
    while ($dir) {
        $gitPath = Join-Path $dir.FullName '.git'
        if (Test-Path -LiteralPath $gitPath) {
            $exitCode = $null
            try {
                $remoteUrl = git -C $dir.FullName remote get-url origin 2>$null
                $exitCode = $LASTEXITCODE
            } catch { }
            # git exits with 2 when the repo has no such remote.
            if ($exitCode -notin 0, 2) {
                $what = $null -eq $exitCode ? 'git could not be started' : "git failed with exit code $exitCode"
                throw (New-StrongboxError -Id 'StrongboxProjectUnknown' -Category ResourceUnavailable -Message "The project of the current folder is unknown: $what. Run 'git remote get-url origin' there to see why, or give the secret's full name, NAME::owner/repo.")
            }
            if ($exitCode -eq 0 -and $remoteUrl) {
                $trimmed = ($remoteUrl.Trim().TrimEnd('/')) -replace '\.git$', ''
                if ($trimmed -match '^(?:\w+://[^/]+/|[^/:]+:)(.+)$') {
                    $result = $matches[1]
                } else {
                    $result = ($trimmed -split '[/\\]')[-1]
                }
            } else {
                $result = $dir.Name
            }
            break
        }
        $dir = $dir.Parent
    }

    $script:StrongboxProjectScopeCache[$PWD.Path] = $result
    return $result
}
