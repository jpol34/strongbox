function Send-StrongboxRailwayItem {
    <#
    .SYNOPSIS
        Sets the items' variables on a Railway service one at a time, and returns the closing advice.
    .DESCRIPTION
        For Send-StrongboxSecret, which holds the send lock. Stops at the first failure with an error that says where
        each variable stands. A call that would be refused is found before the first one is made.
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
    $calls = @(foreach ($item in $Items) {
            $call = @{
                Tool       = 'railway'
                Arguments  = @('variable', 'set', $item.Env, '--stdin', '--skip-deploys') + $place
                InputBytes = $script:StrongboxValueUtf8.GetBytes($item.Value)
            }
            try { $null = Resolve-StrongboxToolCall @call } catch {
                throw (New-StrongboxError -Id 'StrongboxSendRefused' -Category InvalidArgument -Name $Target.Id -Message "Nothing was sent to target '$($Target.Id)': $($item.Env) cannot be sent. $($_.Exception.Message)")
            }
            $call
        })

    for ($i = 0; $i -lt $Items.Count; $i++) {
        $item = $Items[$i]
        $begun = $false
        try {
            Save-StrongboxSent @sent -Records $item.Record -State may-hold
            $begun = $true
            $call = $calls[$i]
            $result = Invoke-StrongboxTool @call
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

# What the host runs as: sh -c '<this>' strongbox '<path>' <byte count>. It holds no single quote, so that every login
# shell passes it on unchanged. The new file is made beside the old one, so that mv is one rename.
# Each check is written '[ good ] || fail', because a test that ends in an error counts as false.
$script:StrongboxReceiveScript = @'
umask 077;
cd || exit 1;
file=./$1; folder=${file%/*}; name=${file##*/}; new=;
clean() { if [ -n "$new" ]; then rm -f "$new/new"; rmdir "$new"; new=; fi; };
fail() { clean; echo "$1" >&2; exit 1; };
trap clean EXIT;
trap "exit 1" HUP INT PIPE TERM;
mkdir -p "$folder" || exit 1;
for old in "$folder/.$name.strongbox."??????; do
  [ -d "$old" ] || continue;
  rm -f "$old/new" || fail "What an earlier send left could not be removed, so the old file was kept.";
  rmdir "$old";
done;
[ ! -d "$file" ] || fail "The path is a folder on the host.";
new=$(mktemp -d "$folder/.$name.strongbox.XXXXXX") && [ -d "$new" ] || fail "The temporary folder could not be made.";
: > "$new/new" && chmod 600 "$new/new" && cat > "$new/new" || fail "The new file could not be written.";
[ "$(wc -c < "$new/new")" -eq "$2" ] || fail "The input was incomplete, so the old file was kept.";
sync "$new/new" || fail "The new file could not be saved to disk, so the old one was kept.";
mv -f "$new/new" "$file" || fail "The new file could not be moved into place.";
sync "$folder" || fail "The new file is in place, but that could not be saved to disk."
'@ -split '\r?\n\s*' -join ' '

function Send-StrongboxSshItem {
    <#
    .SYNOPSIS
        Replaces a target's file on a host with one that holds the items and nothing else, and returns the closing advice.
    .DESCRIPTION
        For Send-StrongboxSecret, which holds the send lock. Without items the file becomes empty. The host keeps the old
        file until all of the new one has arrived.
    #>
    param(
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][object] $Target,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Items
    )
    $refuse = { param($Why) New-StrongboxError -Id 'StrongboxSendRefused' -Category InvalidArgument -Name $Target.Id -Message "Nothing was sent to target '$($Target.Id)': $Why" }
    if ($Target.Path -match '(^|/)\.?\z') { throw (& $refuse 'its path must end in a file name.') }
    # sh and Docker Compose read such a line differently, and no shell variable can hold a zero byte.
    $unfit = @($Items | Where-Object { $_.Value -match "[\r\n'\0]" })
    if ($unfit) { throw (& $refuse "a value with a line break, a single quote or a zero byte cannot go into its file. That is the case for $($unfit.Env -join ', ').") }

    $null = Find-StrongboxTool 'ssh'
    $bytes = $script:StrongboxValueUtf8.GetBytes(-join ($Items | ForEach-Object { "$($_.Env)='$($_.Value)'`n" }))
    $path = $Target.Path.Replace("'", "'\''")
    $call = @{
        Tool       = 'ssh'
        # ServerAliveInterval ends a call whose connection died; without it the send would wait on.
        Arguments  = '-T', '-o', 'ServerAliveInterval=15', $Target.Host, "sh -c '$script:StrongboxReceiveScript' strongbox '$path' $($bytes.Length)"
        InputBytes = $bytes
    }
    try { $null = Resolve-StrongboxToolCall @call } catch { throw (& $refuse $_.Exception.Message) }

    $sent = @{ Project = $Project; Target = $Target.Id; Place = "$($Target.Host):$($Target.Path)"; Records = @($Items | ForEach-Object Record); Replace = $true }
    $begun = $false
    try {
        Save-StrongboxSent @sent -State may-hold
        $begun = $true
        $result = Invoke-StrongboxTool @call
        if ($result.ExitCode -ne 0) { throw "ssh ended with exit code $($result.ExitCode). $($result.ErrorText.Trim())" }
        Save-StrongboxSent @sent -State sent
    } catch {
        $all = $Items.Count ? ($Items.Env -join ', ') : 'none'
        $unsure, $not = $begun ? ($all, 'none') : ('none', $all)
        throw (New-StrongboxError -Id 'StrongboxSendFailed' -Name $Target.Id -Message "The send to target '$($Target.Id)' did not finish. Its file is the old one or the new one, never a part of one. May have been sent: $unsure. Not sent: $not. The reason: $($_.Exception.Message)")
    }
    "A program on '$($Target.Host)' uses the new file '$($Target.Path)' once it reads it again."
}

function Send-StrongboxSecret {
    <#
    .SYNOPSIS
        Sends a target of the current repo's strongbox.json the secrets its entry lists, and no others.
    .DESCRIPTION
        Every listed secret is read before the first is sent, so one that is absent or cannot be read means that nothing
        is sent. An absent secret marked optional is left out and named. What the target received is recorded: see
        Get-StrongboxSentList. A Railway variable is never deleted, and nothing is deployed. A file on a host is replaced
        whole, so a target of kind ssh with nothing to receive gets an empty file.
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
        'ssh' { 'Send-StrongboxSshItem' }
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
        if (-not $items.Count -and $entry.Kind -ne 'ssh') { return "Nothing was sent: target '$($entry.Id)' has no secrets to receive.$left" }
        $advice = & $sender -Project $file.Project -Target $entry -Items $items.ToArray()
        $said = $items.Count ? "Sent to target '$($entry.Id)': $($items.Env -join ', ')." : "Target '$($entry.Id)' has no secrets to receive, so its file was replaced with an empty one."
        "$said$left $advice"
    } finally {
        Exit-StrongboxLock -Lock $lock
    }
}
