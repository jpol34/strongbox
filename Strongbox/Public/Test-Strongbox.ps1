function Test-Strongbox {
    <#
    .SYNOPSIS
        Checks that every secret can be opened, that the store has those the current project requires, and that backups are made.
    .DESCRIPTION
        Returns one line with the number of secrets when all is well. Otherwise writes each problem to stderr and throws.
        A target for which it is unknown what it holds is a note on stderr and not a problem, because the store is sound.
    #>
    [CmdletBinding()]
    param()
    $ErrorActionPreference = 'Stop'
    $problems = [Collections.Generic.List[string]]::new()

    # The unusable ones first, so that they are named even when the values cannot be checked.
    $records = @(Get-StrongboxRecord | Sort-Object -Stable { -not ($_.Damaged -or $_.Blocked) })
    $next = 0
    while ($next -lt $records.Count) {
        # A refused record ends the pipeline, and the next one starts after it.
        try {
            $records | Select-Object -Skip $next | Read-StrongboxValue -Use check | ForEach-Object {
                if ($_.Length -eq 0) { $problems.Add("The value of secret '$($records[$next].Name)' is empty. Restore it from a backup, or set it again.") }
                $next++
            }
        } catch {
            if ($_.FullyQualifiedErrorId -like 'StrongboxReadNotLogged*') {
                $left = $records.Count - $next
                $problems.Add("The values of $left $($left -eq 1 ? 'secret was' : 'secrets were') not checked, because the check could not be recorded in reads.log. Try again once no other program holds that file.")
                break
            }
            $problems.Add($_.Exception.Message)
            $next++
        }
    }

    $file = $null
    try { $file = Read-StrongboxProjectFile } catch { $problems.Add($_.Exception.Message) }
    if ($file) {
        $names = [Collections.Generic.HashSet[string]]::new([string[]]@($records.Name), [StringComparer]::OrdinalIgnoreCase)
        foreach ($name in $file.Secrets | Where-Object { -not $_.Optional } | ForEach-Object Name | Select-Object -Unique) {
            $own = $null -eq (Split-StrongboxStoredName -Name $name).Project ? "${name}::$($file.Project)" : $name
            if (-not $names.Contains($own) -and -not $names.Contains($name)) {
                $problems.Add("Secret '$name' is required by this project's strongbox.json, and is not in the store.")
            }
        }
    }

    $line = Get-StrongboxBackupProblem
    if ($line) { $problems.Add($line) }

    try {
        foreach ($row in Get-StrongboxSentList | Where-Object { -not $_.Name }) {
            [Console]::Error.WriteLine("Strongbox: note: target '$($row.Target)' of '$($row.Project)' may hold a copy of any secret: what it holds is unknown.")
        }
    } catch {
        [Console]::Error.WriteLine("Strongbox: note: the targets that hold copies cannot be listed: $($_.Exception.Message)")
    }

    if ($problems.Count) {
        foreach ($problem in $problems) { [Console]::Error.WriteLine("Strongbox: $problem") }
        throw (New-StrongboxError -Id 'StrongboxCheckFailed' -Category InvalidResult -Message "The Strongbox check found $($problems.Count) $($problems.Count -eq 1 ? 'problem' : 'problems'). Run 'strongbox check' to see $($problems.Count -eq 1 ? 'it' : 'each one').")
    }
    "The Strongbox check found no problems in $($records.Count) $($records.Count -eq 1 ? 'secret' : 'secrets')."
}
