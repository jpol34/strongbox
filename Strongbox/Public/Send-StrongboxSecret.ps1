function Send-StrongboxRailwayItem {
    <#
    .SYNOPSIS
        Sets the items' variables on a Railway service one at a time, and returns the closing advice.
    .DESCRIPTION
        For Send-StrongboxSecret, which holds the send lock. Stops at the first failure with an error that says where
        each variable stands.
    #>
    param(
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][object] $Target,
        [Parameter(Mandatory)][object[]] $Items
    )
    $sent = @{ Project = $Project; Target = $Target.Id; Place = "$($Target.Project)/$($Target.Environment)/$($Target.Service)" }
    $place = '--project', $Target.Project, '--environment', $Target.Environment, '--service', $Target.Service
    # An absent program must not leave a record of a send that never began.
    $null = Find-StrongboxTool 'railway'

    for ($i = 0; $i -lt $Items.Count; $i++) {
        $item = $Items[$i]
        $begun = $false
        try {
            Save-StrongboxSent @sent -Records $item.Record -State may-hold
            $begun = $true
            $arguments = @('variable', 'set', $item.Env, '--stdin', '--skip-deploys') + $place
            $result = Invoke-StrongboxTool -Tool railway -Arguments $arguments -InputBytes $script:StrongboxValueUtf8.GetBytes($item.Value)
            if ($result.ExitCode -ne 0) { throw "railway ended with exit code $($result.ExitCode). $($result.ErrorText.Trim())" }
            # The record is per secret, so one with a second variable still to come is not sent yet.
            $later = @($Items | Select-Object -Skip ($i + 1))
            if (-not ($later | Where-Object { [object]::ReferenceEquals($_.Record, $item.Record) })) {
                Save-StrongboxSent @sent -Records $item.Record -State sent
            }
        } catch {
            $list = { param($Group) $Group ? ($Group.Env -join ', ') : 'none' }
            $done = @($Items | Select-Object -First $i)
            $unsure = @(if ($begun) { $item })
            $not = @($Items | Select-Object -Skip ($begun ? $i + 1 : $i))
            throw (New-StrongboxError -Id 'StrongboxSendFailed' -Name $Target.Id -Message "The send to target '$($Target.Id)' stopped at $($item.Env). Sent: $(& $list $done). May have been sent: $(& $list $unsure). Not sent: $(& $list $not). The reason: $($_.Exception.Message)")
        }
    }
    "A redeploy of the service '$($Target.Service)' is needed before it uses them; this command never deploys."
}

function Send-StrongboxSecret {
    <#
    .SYNOPSIS
        Sends a target of the current repo's strongbox.json the secrets its entry lists, and no others.
    .DESCRIPTION
        Every listed secret is read before the first is sent, so one that is absent or cannot be read means that nothing
        is sent. An absent secret marked optional is left out and named. What the target received is recorded: see
        Get-StrongboxSentList. A Railway variable is never deleted, and nothing is deployed.
    .PARAMETER Target
        The target's name in strongbox.json.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Position = 0)][string] $Target)
    $ErrorActionPreference = 'Stop'

    if (-not $Target) {
        throw (New-StrongboxError -Id 'StrongboxTargetRefused' -Category InvalidArgument -Message 'Nothing was sent: name a target of strongbox.json.')
    }
    $file = Read-StrongboxProjectFile
    if (-not $file) {
        throw (New-StrongboxError -Id 'StrongboxTargetRefused' -Category InvalidArgument -Name $Target -Message 'Nothing was sent: the current folder is in no repo with a strongbox.json, or there is no strongbox.json at its root.')
    }
    $entry = $file.Targets | Where-Object Id -EQ $Target
    if (-not $entry) {
        throw (New-StrongboxError -Id 'StrongboxTargetRefused' -Category InvalidArgument -Name $Target -Message "Nothing was sent: strongbox.json has no target '$Target'.")
    }
    $sender = switch ($entry.Kind) {
        'railway' { 'Send-StrongboxRailwayItem' }
        'run' { throw (New-StrongboxError -Id 'StrongboxTargetRefused' -Category InvalidArgument -Name $entry.Id -Message "Nothing was sent: target '$($entry.Id)' is of kind run, whose secrets go to a command. Use 'strongbox run' with this target.") }
        default { throw (New-StrongboxError -Id 'StrongboxTargetRefused' -Category InvalidArgument -Name $entry.Id -Message "Nothing was sent: target '$($entry.Id)' is of kind $_, which this command cannot send to.") }
    }
    # The file is found by the folder's path, and secrets by where a link in that path leads.
    if ((Resolve-StrongboxProjectScope) -cne $file.Project) {
        throw (New-StrongboxError -Id 'StrongboxTargetRefused' -Category InvalidArgument -Name $entry.Id -Message "Nothing was sent: the current folder is a link into another repo than the one whose strongbox.json applies. Go to the root of '$($file.Project)' and try again.")
    }

    $lock = Enter-StrongboxSendLock -Project $file.Project -Target $entry.Id
    try {
        $items = [Collections.Generic.List[object]]::new()
        $absent = [Collections.Generic.List[string]]::new()
        $skipped = [Collections.Generic.List[string]]::new()
        # Two declared names can lead to one record. It is read once, so that both variables get the same value.
        $read = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($variable in $entry.Secrets) {
            $secret = $file.Secrets | Where-Object Env -CEQ $variable
            $record = Resolve-StrongboxTarget -Name $secret.Name
            if ($record -and -not $read.ContainsKey($record.Name)) {
                $read[$record.Name] = [pscustomobject]@{ Record = $record; Value = Read-StrongboxValue -Record $record -Use target }
            }
            # An empty value counts as absent, as it does for every reader.
            if ($record -and $read[$record.Name].Value) {
                $items.Add([pscustomobject]@{ Env = $variable; Record = $read[$record.Name].Record; Value = $read[$record.Name].Value })
            } elseif ($secret.Optional) {
                $skipped.Add($variable)
            } else {
                $absent.Add("'$($secret.Name)'")
            }
        }
        if ($absent.Count) {
            throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Name $entry.Id -Message "Nothing was sent to target '$($entry.Id)'. These secrets it lists were not found: $($absent -join ', ').")
        }

        $left = $skipped.Count ? " Left out, because they are optional and not in the store: $($skipped -join ', ')." : ''
        if (-not $items.Count) { return "Nothing was sent: target '$($entry.Id)' has no secrets to receive.$left" }
        $advice = & $sender -Project $file.Project -Target $entry -Items $items.ToArray()
        "Sent to target '$($entry.Id)': $($items.Env -join ', ').$left $advice"
    } finally {
        Exit-StrongboxLock -Lock $lock
    }
}
