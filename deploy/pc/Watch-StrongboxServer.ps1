#Requires -Version 7.0
<#
.SYNOPSIS
    Watches the Lapis from this PC, and fetches the newest backup of the logins from the backup place.
.DESCRIPTION
    A run asks the Lapis once over ssh for health.json and the state of its backup, fetches the newest
    file from the fetch-only place into backups/, compares it, and raises a notification for each alarm:

        answer            no answer for a day
        check:<name>      a check of the Lapis is bad
        fingerprint       its recovery key is not the one of this PC
        fetch             no backup fetched and confirmed for 48 hours
        copy              a backup with the wrong hash
        host-key          the Lapis or the place shows another host key, or an unknown one
        offline           no run of a week had internet
        watch             a part of the watch itself failed
        size              the backups of the logins on this PC take more than 1 GB

    An alarm is told at once, then after 1, 2 and 4 days and once a week for as long as it lasts. When
    another trouble shows up under an open alarm, it is told at once and the days start again. A
    trouble that was seen in the last 7 days is not another one, so texts that take turns follow the
    days of the last one. An alarm that is over leaves watch-state.json without a word. What a run
    cannot judge stays as it was. While this PC has no internet, no time without an answer is counted.

    It loads no module, opens no vault, and writes nothing on the Lapis or at the place. Every
    fetched backup stays in backups/: one that the Lapis has not named ends in .unconfirmed, and one
    with a wrong hash in .differs. The name of the Lapis and the id of the place are in watch.json.

    -Install copies the script and its files to a folder of its own under LOCALAPPDATA, and the task
    runs that copy, whatever happens to the checkout. Run it again to bring the copy up to date.
    -Uninstall removes the task and the copy.
.EXAMPLE
    pwsh -NoProfile -File Watch-StrongboxServer.ps1 -Install -Server example-host
.EXAMPLE
    pwsh -NoProfile -File Watch-StrongboxServer.ps1 -Uninstall
#>
[CmdletBinding(DefaultParameterSetName = 'Watch')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Install')] [switch] $Install,
    # The name ssh knows the Lapis by. Needed the first time only.
    [Parameter(ParameterSetName = 'Install')] [string] $Server,
    # The id of the fetch-only place in backup-config.json. Needed where there are several.
    [Parameter(ParameterSetName = 'Install')] [string] $Place,
    [Parameter(Mandatory, ParameterSetName = 'Uninstall')] [switch] $Uninstall,
    # Stands for the variable STRONGBOX_HOME, which a scheduled task cannot be given.
    [string] $StrongboxHome,
    # The hash of the files that -Install copied. The task gives it, and other files are not run.
    [string] $Sum
)
$ErrorActionPreference = 'Stop'
if ($StrongboxHome) { $env:STRONGBOX_HOME = $StrongboxHome }

$watchTask = 'Strongbox watch'
$dailyTask = 'Strongbox daily' # the daily job of Install-StrongboxTimers.ps1, which runs this script too
$watchBackupName = '\Avaultwarden-\d{8}T\d{13}Z\.tar\.age\z'
$watchTries = 3
$watchPauseSeconds = 300
$watchServerSeconds = 60
$watchPlaceSeconds = 900
$watchMostAnswer = 1MB
# The vault is saved on the same disk. One save writes a few copies of a store of some MB, and the rest is
# for what Windows and other programs take until somebody has acted on the alarm.
$watchSpareSpace = 2GB
$watchMostStored = 1GB
$watchForgetDays = 7
$watchRoot = [System.IO.Path]::GetFullPath("$PSScriptRoot/../..")
$watchFiles = @(
    foreach ($name in 'Private/Error', 'Private/LocalPath', 'Private/ManifestChange', 'Private/Tool', 'Private/LocalSecret', 'Private/BackupFile', 'Private/BackupPlace', 'Private/Notice', 'Public/Set-StrongboxRecoveryKey') {
        "Strongbox/$name.ps1"
    }
)

function Get-WatchHash([byte[]] $Bytes) { [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant() }
function Get-WatchSum([System.Collections.IDictionary] $Parts) {
    # One hash for the names and the bytes of all files.
    Get-WatchHash ([System.Text.Encoding]::UTF8.GetBytes(-join $(foreach ($name in $Parts.Keys) { "$(Get-WatchHash $Parts[$name])  $name`n" })))
}

# First and alone, because it is what tells that another file cannot be loaded.
. "$watchRoot/Strongbox/Private/Notice.ps1"
try {
    # Each file is read once, so a run that is under way does not notice when they are replaced.
    $watchParts = [ordered]@{ 'deploy/pc/Watch-StrongboxServer.ps1' = [System.IO.File]::ReadAllBytes($PSCommandPath) }
    foreach ($name in $watchFiles) { $watchParts[$name] = [System.IO.File]::ReadAllBytes("$watchRoot/$name") }
    if ($Sum -and $Sum -cne (Get-WatchSum $watchParts)) { throw 'The files are not those that -Install copied.' }
    $watchTexts = @(foreach ($name in $watchFiles) { [System.Text.Encoding]::UTF8.GetString($watchParts[$name]).TrimStart([char]0xFEFF) })
    foreach ($text in $watchTexts) { . ([scriptblock]::Create($text)) }
} catch {
    if ($Install -or $Uninstall -or $MyInvocation.InvocationName -ceq '.') { throw }
    Write-Host "watch: $($_.Exception.Message)"
    Show-StrongboxNotification -Text 'The watch of the Lapis did not start on this PC, because its files are missing or damaged. Run Watch-StrongboxServer.ps1 -Install from an intact checkout.'
    exit 1
}

function Get-WatchTime { [datetime]::UtcNow }
function Wait-WatchPause { Start-Sleep -Seconds $watchPauseSeconds }
function Get-WatchFreeSpace([string] $Folder) { [System.IO.DriveInfo]::new($Folder).AvailableFreeSpace }
function Format-WatchTime([datetime] $Time) { $Time.ToLocalTime().ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) }

function Test-WatchOnline {
    # Windows knows whether this PC has internet. Where that cannot be told, time without an answer counts.
    try { [bool](Get-WatchNetwork).IsConnectedToInternet } catch { $true }
}

function Get-WatchNetwork {
    if (-not $IsWindows) { throw 'Only Windows has this list of networks.' }
    [Activator]::CreateInstance([type]::GetTypeFromCLSID([guid]'DCB00C01-570F-4A9B-8D69-199FDBA5723B'))
}

function ConvertTo-WatchTime($Text) {
    # Returns the time in UTC, or null for anything but the form that health.json and the state files use.
    $time = [datetime]::MinValue
    if ($Text -is [string] -and $Text -cmatch '\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,7})?Z\z' -and
        [datetime]::TryParse($Text, [cultureinfo]::InvariantCulture, 'RoundtripKind', [ref]$time)) { $time }
}

function ConvertTo-WatchText([string] $Text, [int] $Longest = 200) {
    # What another device or program wrote, on one line of printable ASCII.
    $clean = ($Text -replace '[^\x21-\x7e]+', ' ').Trim()
    $clean.Length -gt $Longest ? $clean.Substring(0, $Longest) + '...' : $clean
}

function Invoke-WatchLimited {
    # Runs the block with the functions of Strongbox in a runspace of its own, because a call that
    # hangs can only be stopped from outside. Stopping it also ends the program that it runs.
    param([scriptblock] $Do, [hashtable] $With, [int] $Seconds)
    $shell = [powershell]::Create()
    try {
        $null = $shell.AddScript({
                param($Texts, $Do, $With)
                $ErrorActionPreference = 'Stop'
                foreach ($text in $Texts) { . ([scriptblock]::Create($text)) }
                & ([scriptblock]::Create($Do)) @With
            }.ToString()).AddParameters(@{ Texts = $watchTexts; Do = $Do.ToString(); With = $With })
        $run = $shell.BeginInvoke()
        if (-not $run.AsyncWaitHandle.WaitOne([timespan]::FromSeconds($Seconds))) {
            $shell.Stop()
            throw (New-StrongboxError -Id 'WatchTimeout' -Category OperationTimeout -Message "It did not end within $Seconds seconds.")
        }
        try { $shell.EndInvoke($run) } catch { throw ($_.Exception.InnerException.ErrorRecord ?? $_) }
    } finally {
        $shell.Dispose()
    }
}

function Read-WatchAnswer {
    <#
    Asks the Lapis for both files in one call that changes nothing there. Returns Ok, HostKey, Why (words
    of this script), Detail (cleaned words of ssh), Health and Backup.
    The answer is text of another device: only what has the known form is used, and nothing of it is run.
    #>
    param([string] $Server)
    $answer = [pscustomobject]@{ Ok = $false; HostKey = $false; Why = $null; Detail = $null; Health = $null; Backup = $null }
    try {
        $result = Invoke-WatchLimited -Seconds $watchServerSeconds -With @{ Server = $Server } -Do {
            param($Server)
            $command = 'cd || exit 1;',
                'for file in .local/state/strongbox-lapis/health.json .strongbox/vaultwarden-backup-state.json; do',
                'echo "strongbox-watch ${file##*/} $(head -c 300000 "$file" 2>/dev/null | base64 | tr -d "\n")";',
                'done' -join ' '
            Invoke-StrongboxTool -Tool ssh -Environment @{ LD_LIBRARY_PATH = $null } -Arguments @(
                '-T', '-o', 'StrictHostKeyChecking=yes', '-o', 'UpdateHostKeys=no', '-o', 'ServerAliveInterval=15'
                '-o', 'ClearAllForwardings=yes', '-o', 'ForwardAgent=no', $Server, "sh -c '$command'")
        }
    } catch {
        $answer.Why = $_.FullyQualifiedErrorId -like 'WatchTimeout*' ? 'ssh did not end in time' : 'ssh could not be run'
        $answer.Detail = ConvertTo-WatchText $_.Exception.Message
        return $answer
    }
    if ($result.ExitCode -ne 0) {
        $answer.HostKey = Test-WatchHostKey $result.ErrorText
        $answer.Why = $answer.HostKey ? 'its host key is not the known one' : "ssh ended with exit code $($result.ExitCode)"
        $answer.Detail = ConvertTo-WatchText $result.ErrorText
        return $answer
    }
    if ($result.Output.Length -gt $watchMostAnswer) { $answer.Why = 'its answer is too long'; return $answer }

    $files = @{}
    foreach ($line in [regex]::Matches([System.Text.Encoding]::Latin1.GetString($result.Output), '(?m)^strongbox-watch (health|vaultwarden-backup-state)\.json ([A-Za-z0-9+/=]*)\r?$')) {
        $files[$line.Groups[1].Value] = try {
            ConvertFrom-StrongboxJson -Text ([System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($line.Groups[2].Value)))
        } catch { $null }
    }
    $answer.Backup = Select-WatchBackup $files['vaultwarden-backup-state']
    $health = $files['health']
    $at = (Test-WatchHealth $health) ? (ConvertTo-WatchTime $health.at) : $null
    if (-not $at) { $answer.Why = 'its health.json is missing or damaged'; return $answer }
    # write-health runs every 5 minutes, so an older file means that it stopped.
    if ([Math]::Abs(((Get-WatchTime) - $at).TotalMinutes) -gt 15) {
        $answer.Why = "its health.json is of $(Format-WatchTime $at), or a clock is wrong"
        return $answer
    }
    $answer.Health = $health
    $answer.Ok = $true
    $answer
}

function Join-WatchAnswer([object] $Earlier, [object] $Later) {
    # Returns the later answer, with what an earlier one of the same run said and this one lacks.
    if ($Earlier.Ok -and -not $Later.Ok) {
        $Later.Ok = $true
        $Later.Health = $Earlier.Health
    }
    if ($Earlier.HostKey) { $Later.HostKey = $true }
    $Later.Backup ??= $Earlier.Backup
    $Later
}

function Test-WatchHostKey([string] $Text) { $Text -match 'Host key verification failed|HOST IDENTIFICATION HAS CHANGED' }

function Test-WatchHealth($Health) {
    if ($Health -isnot [System.Management.Automation.PSCustomObject] -or $Health.checks -isnot [array] -or -not $Health.checks.Count) { return $false }
    foreach ($check in $Health.checks) {
        if ($check -isnot [System.Management.Automation.PSCustomObject] -or $check.name -isnot [string] -or $check.text -isnot [string] -or
            $check.level -cnotin 'ok', 'note', 'bad' -or $check.name -cnotmatch '\A[A-Za-z0-9._?/-]{1,511}\z') { return $false }
    }
    $true
}

function Select-WatchBackup($State) {
    # Returns file and sha256 only as a pair, and any field that has not its form as null.
    $isBackup = $State.file -is [string] -and $State.file -cmatch $watchBackupName -and $State.sha256 -is [string] -and $State.sha256 -cmatch '\A[0-9a-f]{64}\z'
    $isPrint = $State.recipientFingerprint -is [string] -and $State.recipientFingerprint -cmatch '\A[0-9a-f]{16}\z'
    [pscustomobject]@{
        file                 = $isBackup ? $State.file : $null
        sha256               = $isBackup ? $State.sha256 : $null
        recipientFingerprint = $isPrint ? $State.recipientFingerprint : $null
    }
}

function Receive-WatchBackup {
    <#
    Fetches the newest file, compares it and saves it in backups/. Returns Ok, HostKey, Behind (the place has
    another newest file than the Lapis names), Why, Detail, Differs (what to say of a wrong hash), Mark
    (which hashes differ), File and Sha256. Confirmed holds the File and Sha256 of the last good fetch.
    #>
    param([string] $PlaceId, [object] $Reported, [object] $Confirmed)
    $fetch = [pscustomobject]@{ Ok = $false; HostKey = $false; Behind = $false; Why = $null; Detail = $null; Differs = $null; Mark = $null; File = $null; Sha256 = $null }
    $fetched = $null
    try {
        $place = @(Get-StrongboxBackupPlace | Where-Object { $_.id -ceq $PlaceId -and $_.direction -ceq 'fetch' })
        if ($place.Count -ne 1) { $fetch.Why = 'the fetch-only place is not in the backup settings of this PC'; return $fetch }
        $folder = Get-StrongboxLocalPath -Item 'backups'
        $room = (Get-WatchFreeSpace (Get-StrongboxLocalPath)) - $watchSpareSpace
        $fetched = Invoke-WatchLimited -Seconds $watchPlaceSeconds -With @{ Place = $place[0]; Form = $watchBackupName; Folder = $folder; Room = $room } -Do {
            param($Place, $Form, $Folder, $Room)
            $names = @(@(Get-StrongboxPlaceList -Place $Place) -cmatch $Form)
            if (-not $names) { return }
            # A file that is here already takes no more room.
            if (-not [System.IO.File]::Exists([System.IO.Path]::Combine($Folder, $names[-1]))) {
                $size = Get-StrongboxPlaceFileSize -Place $Place -Name $names[-1]
                if ($null -ne $size -and $size -gt $Room) { return [pscustomobject]@{ IsTooBig = $true } }
            }
            [pscustomobject]@{
                Name  = $names[-1]
                Side  = [System.Text.Encoding]::Latin1.GetString((Read-StrongboxFromPlace -Place $Place -Name "$($names[-1]).sha256"))
                Bytes = Read-StrongboxFromPlace -Place $Place -Name $names[-1]
            }
        }
    } catch {
        $fetch.HostKey = Test-WatchHostKey $_.Exception.Message
        $fetch.Why = switch -Wildcard ($_.FullyQualifiedErrorId) {
            'WatchTimeout*' { 'the place did not answer in time' }
            'StrongboxSignInExpired*' { 'sign in to Google Drive again' }
            'StrongboxPlaceRefused*' { 'the settings of the place cannot be used' }
            'StrongboxFileDamaged*' { 'the backup settings of this PC are damaged' }
            default { $fetch.HostKey ? 'the host key of the place is not the known one' : 'the place did not answer, or its file cannot be read' }
        }
        $fetch.Detail = ConvertTo-WatchText $_.Exception.Message
        return $fetch
    }
    if (-not $fetched) { $fetch.Why = 'the place holds no backup of the logins'; return $fetch }
    if ($fetched.IsTooBig) { $fetch.Why = 'this PC has too little free disk space'; return $fetch }

    $name = $fetched.Name
    $hash = Get-WatchHash $fetched.Bytes
    $isNamed = $Reported.file -ceq $name
    $isChanged = $isNamed -and $Confirmed.File -ceq $name -and $Confirmed.Sha256 -cne $Reported.sha256
    try {
        if (-not [System.IO.Directory]::Exists($folder)) { $null = New-StrongboxPrivateFolder -Path $folder }
        $path = Join-Path $folder $name
        # Only the holder of the lock uses this name, so what is there was left by a run that broke off.
        [System.IO.File]::Delete("$path.fetched")
        $here = [System.IO.File]::Exists($path) ? (Get-WatchHash ([System.IO.File]::ReadAllBytes($path))) : $null

        # The hash that the Lapis reports decides which file is the right one.
        $isRight = $isNamed -and -not $isChanged -and $hash -ceq $Reported.sha256
        $isSideRight = $fetched.Side -ceq "$hash  $name`n"
        if ($isChanged) {
            $fetch.Differs = "The Lapis now names another hash for the file $name than the one that was confirmed before. No file in backups was replaced."
        } elseif ($isNamed -and -not $isRight) {
            $fetch.Differs = "The file $name at the backup place is not the one that the Lapis made. It is kept in backups with a name that ends in .differs."
        } elseif (-not $isSideRight) {
            $fetch.Differs = "The file $name at the backup place does not fit the hash beside it."
        } elseif ($here -and $here -cne $hash) {
            $fetch.Differs = "The file $name on this PC is not the one at the backup place. Both are kept in backups, one with a name that ends in .differs."
        }
        if ($isNamed -and -not $isChanged -and $here -and $here -cne $Reported.sha256) {
            [System.IO.File]::Move($path, "$path.$($here.Substring(0, 16)).differs", $true)
            $here = $null
        }
        if ($fetch.Differs) {
            $fetch.Why = 'a hash differs'
            $fetch.Mark = "$hash $($isNamed ? $Reported.sha256 : 'not named') $($fetch.Differs)"
            if (-not $isRight) {
                if ($here -cne $hash) { Save-WatchFile -Path "$path.$($hash.Substring(0, 16)).differs" -Bytes $fetched.Bytes }
                return $fetch
            }
        }
        $unconfirmed = "$path.$($hash.Substring(0, 16)).unconfirmed"
        if (-not $isNamed) {
            # Anyone can encrypt to a public key, so only the word of the Lapis gives a file its own name here.
            if (-not $here) { Save-WatchFile -Path $unconfirmed -Bytes $fetched.Bytes }
            $fetch.Behind = $true
            $fetch.Why = $Reported.file ? 'the newest file at the place is not the last one that the Lapis made' : 'the Lapis has not named its last backup yet'
            return $fetch
        }
        if (-not $here) { Save-WatchFile -Path $path -Bytes $fetched.Bytes }
        [System.IO.File]::Delete($unconfirmed)
        $side = "$path.sha256"
        if (-not [System.IO.File]::Exists($side) -or [System.IO.File]::ReadAllText($side) -cne "$hash  $name`n") {
            [System.IO.File]::Delete($side)
            Save-WatchFile -Path $side -Bytes ([System.Text.Encoding]::ASCII.GetBytes("$hash  $name`n"))
        }
        if (-not $isSideRight) { return $fetch }
    } catch {
        $fetch.Why = $_.FullyQualifiedErrorId -like 'WatchNoSpace*' ? 'this PC has too little free disk space' : 'the file could not be saved on this PC'
        $fetch.Detail = ConvertTo-WatchText $_.Exception.Message
        return $fetch
    }
    $fetch.File = $name
    $fetch.Sha256 = $hash
    $fetch.Ok = $true
    $fetch
}

function Save-WatchFile([string] $Path, [byte[]] $Bytes) {
    # The file gets its name only when what reached the disk is what was given.
    if ([System.IO.File]::Exists($Path)) { return }
    if ((Get-WatchFreeSpace ([System.IO.Path]::GetDirectoryName($Path))) -lt $Bytes.Length + $watchSpareSpace) {
        throw (New-StrongboxError -Id 'WatchNoSpace' -Category ResourceUnavailable -Message 'There is too little free disk space.')
    }
    $newFile = "$Path.fetched"
    [System.IO.File]::Delete($newFile)
    try {
        Write-StrongboxPrivateFile -Path $newFile -Bytes $Bytes
        if ((Get-WatchHash ([System.IO.File]::ReadAllBytes($newFile))) -cne (Get-WatchHash $Bytes)) { throw 'The disk of this PC did not keep the file as it was.' }
        [System.IO.File]::Move($newFile, $Path, $false)
    } finally {
        [System.IO.File]::Delete($newFile)
    }
}

function Get-WatchStored {
    # The bytes of all backups of the logins on this PC, with those set aside.
    $folder = [System.IO.DirectoryInfo]::new((Get-StrongboxLocalPath -Item 'backups'))
    $stored = 0L
    if ($folder.Exists) { foreach ($file in $folder.EnumerateFiles('vaultwarden-*')) { $stored += $file.Length } }
    $stored
}

function Read-WatchState([datetime] $Now) {
    # Returns the state, and an empty one with Damaged set where the file cannot be read.
    $path = Get-StrongboxLocalPath -Item 'watch-state.json'
    $state = [pscustomobject]@{
        Damaged = $false; Offline = $null; OnlineAt = $null; Reported = $null; Alarms = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        Server  = [pscustomobject]@{ GoodAt = $null; FailingSince = $null; Failed = 0; Error = $null; Detail = $null }
        Fetch   = [pscustomobject]@{ GoodAt = $null; FailingSince = $null; Failed = 0; Error = $null; Detail = $null; File = $null; Sha256 = $null }
    }
    # A time ahead of the clock was written while the clock was wrong.
    $time = { param($Text) $read = ConvertTo-WatchTime $Text; $read -and $read -gt $Now ? $Now : $read }
    try {
        $text = Invoke-StrongboxFileRetry -What "'$path'" -Do { [System.IO.File]::ReadAllText($path) }
        $read = ConvertFrom-StrongboxJson -Text $text
        if ($read.format -ne 1 -or $read.alarms -isnot [array]) { throw 'This is not a state of format 1.' }
        $state.Offline = & $time $read.offlineSince
        $state.OnlineAt = & $time $read.lastOnlineAt
        $state.Reported = Select-WatchBackup $read.reported
        $state.Server.GoodAt = & $time $read.server.lastAnswerAt
        $state.Server.FailingSince = & $time $read.server.failingSince
        $state.Server.Failed = [int]$read.server.failedRuns
        $state.Fetch.GoodAt = & $time $read.fetch.lastVerifiedAt
        $state.Fetch.FailingSince = & $time $read.fetch.failingSince
        $state.Fetch.Failed = [int]$read.fetch.failedRuns
        $state.Fetch.File = $read.fetch.file
        $state.Fetch.Sha256 = $read.fetch.sha256
        foreach ($alarm in $read.alarms) {
            $one = New-WatchAlarm
            $one.Since = (& $time $alarm.since) ?? $Now
            $one.ToldAt = & $time $alarm.lastToldAt
            $one.Told = [int]$alarm.told
            $one.Text = [string]$alarm.text
            foreach ($mark in $alarm.marks) { $one.Seen[$mark.text] = (& $time $mark.seenAt) ?? $Now }
            $state.Alarms[$alarm.key] = $one
        }
    } catch [System.IO.FileNotFoundException] {
    } catch {
        $state.Damaged = $true
    }
    $state
}

function New-WatchAlarm {
    # Seen holds each mark that was told, with the last time it was found. Marks are those of this run.
    [pscustomobject]@{
        Since = $null; ToldAt = $null; Told = 0; Text = $null; Marks = @(); IsNew = $false
        Seen  = [System.Collections.Generic.Dictionary[string, datetime]]::new([StringComparer]::Ordinal)
    }
}

function Save-WatchState([object] $State, [datetime] $Now, [string] $NoticeError) {
    $text = { param($Time) $Time ? $Time.ToString('o', [cultureinfo]::InvariantCulture) : $null }
    $alarms = foreach ($key in $State.Alarms.Keys) {
        $alarm = $State.Alarms[$key]
        $marks = foreach ($mark in $alarm.Seen.Keys) { [ordered]@{ text = $mark; seenAt = & $text $alarm.Seen[$mark] } }
        [ordered]@{ key = $key; since = & $text $alarm.Since; lastToldAt = & $text $alarm.ToldAt; told = $alarm.Told; text = $alarm.Text; marks = @($marks) }
    }
    Write-WatchJson -Item 'watch-state.json' -Value ([ordered]@{
            format       = 1
            lastRunAt    = & $text $Now
            lastOnlineAt = & $text $State.OnlineAt
            offlineSince = & $text $State.Offline
            server       = [ordered]@{ lastAnswerAt = & $text $State.Server.GoodAt; failingSince = & $text $State.Server.FailingSince; failedRuns = $State.Server.Failed; error = $State.Server.Error; detail = $State.Server.Detail }
            reported     = $State.Reported
            fetch        = [ordered]@{
                file = $State.Fetch.File; sha256 = $State.Fetch.Sha256; lastVerifiedAt = & $text $State.Fetch.GoodAt
                failingSince = & $text $State.Fetch.FailingSince; failedRuns = $State.Fetch.Failed; error = $State.Fetch.Error; detail = $State.Fetch.Detail
            }
            noticeError  = $NoticeError ? $NoticeError : $null
            alarms       = @($alarms)
        })
}

function Write-WatchJson([string] $Item, [object] $Value) {
    $path = Get-StrongboxLocalPath -Item $Item
    $newFile = "$path.tmp"
    [System.IO.File]::Delete($newFile)
    try {
        Write-StrongboxPrivateFile -Path $newFile -Bytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 5) + "`n"))
        Invoke-StrongboxFileRetry -What "'$path'" -Do { [System.IO.File]::Move($newFile, $path, $true) }
    } finally {
        [System.IO.File]::Delete($newFile)
    }
}

function Read-WatchSettings {
    $path = Get-StrongboxLocalPath -Item 'watch.json'
    if (-not [System.IO.File]::Exists($path)) { return }
    $settings = try { ConvertFrom-StrongboxJson -Text ([System.IO.File]::ReadAllText($path)) } catch { $null }
    if ($settings.format -eq 1 -and $settings.server -is [string] -and (Test-WatchServerName $settings.server) -and $settings.place -is [string]) { $settings }
}

# ssh would read a leading dash as an option.
function Test-WatchServerName([string] $Name) { $Name -match '\A[^-\s\x00-\x1f\x7f][^\s\x00-\x1f\x7f]*\z' }

function Set-WatchPart {
    # Notes whether the Lapis answered, or the fetch went well, and since when it has not.
    # Gap is how many hours ago the last run with internet was, and WasOffline whether runs without it came after that one.
    param([object] $Part, [object] $Result, [datetime] $Now, [bool] $Online, [double] $Gap, [bool] $WasOffline)
    $Part.Error = $Result.Ok ? $null : $Result.Why
    $Part.Detail = $Result.Ok ? $null : $Result.Detail
    if ($Result.Ok) {
        $Part.GoodAt = $Now
        $Part.FailingSince = $null
        $Part.Failed = 0
    } elseif (-not $Online) {
        $Part.Error = "this PC had no internet ($($Result.Why))"
    } else {
        # While this PC was off or offline it did not ask, so that time says nothing.
        if (-not $Part.FailingSince) {
            $Part.FailingSince = $Part.GoodAt -and -not $WasOffline -and ($Now - $Part.GoodAt).TotalHours -le 36 ? $Part.GoodAt : $Now
        } elseif ($Part.Failed -lt 2 -and $Gap -gt ($WasOffline ? 36 : 96)) {
            # A third failed run in a row counts whatever lies between, or a PC that is on once a week would never tell.
            $Part.FailingSince = $Now
        }
        $Part.Failed++
    }
}

function Test-WatchLasting([object] $Part, [datetime] $Now, [int] $Hours) {
    # Daily runs are not a full day apart, so an hour is let off.
    $Part.FailingSince -and ($Now - $Part.FailingSince).TotalHours -ge $Hours - 1
}

function ConvertTo-WatchMark([string] $Text) {
    # The troubles that a text names, without the numbers that change from day to day. The id of a place keeps its digits.
    foreach ($part in (ConvertTo-WatchText $Text 1000) -split '; ') {
        $part -replace '(?<![\w-])((?:ssh|rclone)-[0-9a-f]{8})(?![\w-])|\d+(?:[.,:]\d+)*', { $_.Groups[1].Success ? $_.Value : '#' }
    }
}

function New-WatchFound([string] $Text, [string[]] $Marks) {
    # Marks say which troubles the text is about. A mark that is new is told at once.
    [pscustomobject]@{ Text = $Text; Marks = $Marks }
}

function Get-WatchFinding {
    # Returns Found, the text and marks of each alarm by its key with the gravest first, and Judged, the keys that a run may clear.
    param([object] $State, [object] $Answer, [object] $Fetch, [bool] $Online, [string[]] $Failures, [long] $Stored, [datetime] $Now)
    # The names of two checks can differ in case only.
    $found = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    $judged = [System.Collections.Generic.List[string]]@('watch', 'size')
    if ($Failures) { $found['watch'] = New-WatchFound "The watch of the Lapis has a problem: $($Failures -join '; ')." $Failures }

    $keys = @(
        if ($Answer.HostKey) { 'The Lapis' }
        if ($Fetch.HostKey) { 'The backup place' }
    )
    if ($keys) { $found['host-key'] = New-WatchFound "$($keys -join ' and ') did not show the host key that this PC knows. Nothing was accepted. Find out why before you change known_hosts." $keys }
    if ($Answer.Ok -and $Fetch.Ok) { $judged.Add('host-key') }

    if ($Fetch.Differs) { $found['copy'] = New-WatchFound $Fetch.Differs $Fetch.Mark }

    $print = $Answer.Backup.recipientFingerprint
    if ($print) {
        try {
            $key = (Get-StrongboxBackupConfig).recoveryPublicKey
            $judged.Add('fingerprint')
            $own = $key ? (Get-StrongboxKeyFingerprint -PublicKey $key) : $null
            if ($own -and $own -cne $print) { $found['fingerprint'] = New-WatchFound "The Lapis makes its backups for the recovery key $print, and this PC knows $own." "$print $own" }
        } catch {
            $why = 'the backup settings of this PC cannot be read'
            $found['watch'] ??= New-WatchFound "The watch of the Lapis has a problem: $why." $why
        }
    }

    if ($Online) {
        $judged.Add('offline')
        if (Test-WatchLasting $State.Server $Now 24) { $found['answer'] = New-WatchFound "The Lapis has given no good answer since $(Format-WatchTime $State.Server.FailingSince): $($Answer.Why)." (ConvertTo-WatchMark $Answer.Why) }
        if (Test-WatchLasting $State.Fetch $Now 48) { $found['fetch'] = New-WatchFound "No backup of the logins was fetched and confirmed since $(Format-WatchTime $State.Fetch.FailingSince): $($Fetch.Why)." $Fetch.Why }
    } elseif (($Now - $State.Offline).TotalDays -ge 7) {
        $found['offline'] = New-WatchFound "The Lapis is not watched: this PC had no internet in any run since $(Format-WatchTime $State.Offline)." 'offline'
    }
    if ($Fetch.Ok) { $judged.AddRange([string[]]('fetch', 'copy')) }
    if ($Answer.Ok) {
        $judged.Add('answer')
        foreach ($name in $State.Alarms.Keys) { if ($name.StartsWith('check:', [StringComparison]::Ordinal)) { $judged.Add($name) } }
        foreach ($check in $Answer.Health.checks) {
            if ($check.level -ceq 'bad') { $found["check:$($check.name)"] = New-WatchFound "The Lapis says $(ConvertTo-WatchText $check.name 60) is bad: $(ConvertTo-WatchText $check.text)" (ConvertTo-WatchMark $check.text) }
        }
    }
    if ($Stored -gt $watchMostStored) {
        # Told again at once when they have doubled.
        $found['size'] = New-WatchFound "The backups of the logins on this PC take $([Math]::Round($Stored / 1GB, 1)) GB, and nothing removes them. Decide which of the files in the folder backups can go." "size $([Math]::Floor([Math]::Log2($Stored / 1GB)))"
    }
    [pscustomobject]@{ Found = $found; Judged = $judged }
}

function Update-WatchAlarm {
    # Brings the alarms up to date and returns the keys of those to tell now.
    param([object] $State, [object] $Finding, [datetime] $Now)
    foreach ($key in @($State.Alarms.Keys)) {
        if ($key -cin $Finding.Judged -and -not $Finding.Found.Contains($key)) { $null = $State.Alarms.Remove($key) }
    }
    foreach ($key in $Finding.Found.Keys) {
        if (-not $State.Alarms.ContainsKey($key)) {
            $State.Alarms[$key] = New-WatchAlarm
            $State.Alarms[$key].Since = $Now
        }
        $alarm = $State.Alarms[$key]
        $alarm.Text = $Finding.Found[$key].Text
        $alarm.Marks = $Finding.Found[$key].Marks
        foreach ($mark in @($alarm.Seen.Keys)) {
            if (($Now - $alarm.Seen[$mark]).TotalDays -gt $watchForgetDays) { $null = $alarm.Seen.Remove($mark) }
        }
        $alarm.IsNew = $false
        foreach ($mark in $alarm.Marks) {
            if ($alarm.Seen.ContainsKey($mark)) { $alarm.Seen[$mark] = $Now } else { $alarm.IsNew = $true }
        }
        $days = [Math]::Min(7, [Math]::Pow(2, [Math]::Min(10, $alarm.Told - 1)))
        if ($alarm.IsNew -or -not $alarm.Told -or -not $alarm.ToldAt -or ($Now - $alarm.ToldAt).TotalHours -ge 24 * $days - 1) { $key }
    }
}

function Send-WatchAlarm {
    # Raises one notification for each alarm. Windows cuts a long text, so more than five share the last by name.
    # Returns what went wrong.
    param([object] $State, [string[]] $Keys, [datetime] $Now)
    $single = $Keys.Count -gt 5 ? 4 : $Keys.Count
    $notices = @(
        for ($i = 0; $i -lt $single; $i++) { @{ Keys = @($Keys[$i]); Text = $State.Alarms[$Keys[$i]].Text } }
        if ($single -lt $Keys.Count) {
            $rest = $Keys[$single..($Keys.Count - 1)]
            $names = @(foreach ($key in $rest) { ConvertTo-WatchText $key 60 })
            $list = $names[0]
            for ($named = 1; $named -lt $names.Count -and $list.Length + $names[$named].Length -le 180; $named++) { $list += ", $($names[$named])" }
            if ($named -lt $names.Count) { $list += " and $($names.Count - $named) others" }
            @{ Keys = $rest; Text = "$($rest.Count) more alarms about the Lapis, all in watch-state.json: $list" }
        }
    )
    foreach ($notice in $notices) {
        try { $null = Show-StrongboxNotification -Text $notice.Text } catch { ConvertTo-WatchText $_.Exception.Message; continue }
        foreach ($key in $notice.Keys) {
            $alarm = $State.Alarms[$key]
            $alarm.Told = $alarm.IsNew ? 1 : $alarm.Told + 1
            $alarm.ToldAt = $Now
            foreach ($mark in $alarm.Marks) { $alarm.Seen[$mark] = $Now }
        }
    }
}

function Invoke-Watch {
    # One run. Returns 0, or 1 when the watch could not do its own work.
    $lockFile = Get-StrongboxLocalPath -Item 'watch-state.json.lock'
    try {
        $lock = [System.IO.FileStream]::new($lockFile, 'OpenOrCreate', 'ReadWrite', 'None')
    } catch {
        # A lock that is held gives a sharing violation on Windows and EWOULDBLOCK on Linux.
        if ($_.Exception.GetBaseException().HResult -ne ($IsWindows ? 0x80070020 : 11)) { throw }
        Write-Host 'watch: another run is under way'
        return 0
    }
    try {
        $state = Read-WatchState (Get-WatchTime)
        $failures = @(if ($state.Damaged) { 'its last state could not be read, so it starts to count anew' })
        $settings = Read-WatchSettings
        $answer = $fetch = [pscustomobject]@{ Ok = $false; Why = 'watch.json is missing or damaged; run Watch-StrongboxServer.ps1 -Install' }
        if ($settings) {
            for ($try = 1; $try -le $watchTries; $try++) {
                # A backup can be made between the two looks, so then both are looked at again.
                if ($try -eq 1 -or -not ($answer.Ok -or $answer.HostKey) -or $fetch.Behind) { $answer = Join-WatchAnswer -Earlier $answer -Later (Read-WatchAnswer -Server $settings.server) }
                if ($answer.Backup.file) { $state.Reported = $answer.Backup }
                if (-not ($fetch.Ok -or $fetch.HostKey -or $fetch.Differs)) { $fetch = Receive-WatchBackup -PlaceId $settings.place -Reported $state.Reported -Confirmed $state.Fetch }
                if (($answer.Ok -or $answer.HostKey) -and ($fetch.Ok -or $fetch.HostKey -or $fetch.Differs)) { break }
                if ($try -lt $watchTries) { Wait-WatchPause }
            }
        } else {
            $failures += $answer.Why
        }

        $now = Get-WatchTime
        $online = $answer.Ok -or $answer.HostKey -or $answer.Backup -or $fetch.Ok -or $fetch.HostKey -or $fetch.Differs -or $fetch.Behind -or (Test-WatchOnline)
        $asking = @{
            Now = $now; Online = $online; WasOffline = [bool]$state.Offline
            Gap = $state.OnlineAt ? ($now - $state.OnlineAt).TotalHours : [double]::PositiveInfinity
        }
        $state.Offline = $online ? $null : ($state.Offline ?? $now)
        if ($online) { $state.OnlineAt = $now }
        if ($settings) {
            Set-WatchPart -Part $state.Server -Result $answer @asking
            Set-WatchPart -Part $state.Fetch -Result $fetch @asking
        }
        if ($fetch.Ok) { $state.Fetch.File = $fetch.File; $state.Fetch.Sha256 = $fetch.Sha256 }

        $finding = Get-WatchFinding -State $state -Answer $answer -Fetch $fetch -Online $online -Failures $failures -Stored (Get-WatchStored) -Now $now
        $due = @(Update-WatchAlarm -State $state -Finding $finding -Now $now)
        $noticeErrors = @(Send-WatchAlarm -State $state -Keys $due -Now $now)
        Save-WatchState -State $state -Now $now -NoticeError ($noticeErrors | Select-Object -First 1)
        Write-Host "watch: the Lapis: $($answer.Ok ? 'answered' : $state.Server.Error); the backup: $($fetch.Ok ? 'fetched and confirmed' : $state.Fetch.Error); alarms: $($state.Alarms.Count), told now: $($due.Count - $noticeErrors.Count)"
        [int]($failures.Count -gt 0 -or $noticeErrors.Count -gt 0)
    } finally {
        $lock.Dispose()
    }
}

function Start-Watch {
    # A run that cannot save its state would forget what it told and since when it counts, so each one says so.
    try {
        Invoke-Watch
    } catch {
        Write-Host "watch: $(ConvertTo-WatchText $_.Exception.Message)"
        Show-StrongboxNotification -Text "The watch of the Lapis did not finish on this PC ($($_.Exception.GetBaseException().GetType().Name))."
        1
    }
}

function Install-Watch([string] $Server, [string] $PlaceId) {
    $settings = Read-WatchSettings
    if (-not $Server) { $Server = $settings.server }
    if (-not $Server) { throw 'Nothing was installed: give the name that ssh knows the Lapis by, with -Server.' }
    if (-not (Test-WatchServerName $Server)) { throw 'Nothing was installed: the name of the Lapis must be one that ssh knows, without blanks and not starting with a dash.' }
    $config = Get-StrongboxBackupConfig
    $places = @($config.places | Where-Object direction -CEQ 'fetch')
    if (-not $PlaceId) { $PlaceId = $places.Count -eq 1 ? $places[0].id : $settings.place }
    if ($PlaceId -cnotin $places.id) {
        throw "Nothing was installed: name the fetch-only place with -Place. This PC has: $($places ? $places.id -join ', ' : 'none yet; Set-StrongboxBackupPlace -FetchOnly adds one')."
    }
    Write-WatchJson -Item 'watch.json' -Value ([ordered]@{ format = 1; server = $Server; place = $PlaceId })
    if (-not $config.recoveryPublicKey) { Write-Host 'This PC has no recovery key yet, so the one of the Lapis is not compared.' }

    if (Get-ScheduledTask -TaskName $dailyTask -ErrorAction Ignore) {
        Uninstall-Watch
        Write-Host "The task '$dailyTask' runs the watch, so it gets no task of its own."
        return
    }
    # The task changes over to the new copy in one step, so there is a whole one at any time.
    $copy = New-WatchCopy
    try {
        # conhost --headless is what keeps the console of pwsh from showing.
        $arguments = "--headless `"$(Get-WatchShell)`" -NoProfile -NonInteractive -Command `"$(Get-WatchCommand $copy)`""
        $action = New-ScheduledTaskAction -Execute ([System.IO.Path]::Combine([Environment]::SystemDirectory, 'conhost.exe')) -Argument $arguments
        $trigger = New-ScheduledTaskTrigger -Daily -At '12:00'
        # Only a task in the session of the user can show a notification.
        $principal = New-ScheduledTaskPrincipal -UserId "$([Environment]::UserDomainName)\$([Environment]::UserName)" -LogonType Interactive -RunLevel Limited
        $options = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([timespan]::FromHours(2))
        $null = Register-ScheduledTask -TaskName $watchTask -Action $action -Trigger $trigger -Principal $principal -Settings $options -Force
    } catch {
        [System.IO.Directory]::Delete($copy, $true)
        throw
    }
    Remove-WatchCopy -Except $copy
    Write-Host "The task '$watchTask' runs a copy of the watch every day at 12:00, or as soon as this PC is on after that."
}

function Get-WatchCommand([string] $Copy) {
    # What the task runs. A script that is gone, cut off or damaged cannot tell so itself. Then it leaves no
    # exit code, and this opens a message box, which needs no file of the copy.
    $quote = { param($Text) "'$([System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Text))'" }
    $call = "& $(& $quote ([System.IO.Path]::GetFullPath("$Copy/deploy/pc/Watch-StrongboxServer.ps1"))) -Sum $(Get-WatchSum $watchParts)"
    if ($env:STRONGBOX_HOME) { $call += " -StrongboxHome $(& $quote $env:STRONGBOX_HOME)" }
    $text = 'The watch of the Lapis cannot run on this PC, or cannot show a notification. Run Watch-StrongboxServer.ps1 -Install from an intact checkout.'
    # 4144 is a warning sign on a box that stays in front.
    "try { $call } catch { }; if (`$null -eq `$LASTEXITCODE) { `$null = (New-Object -ComObject WScript.Shell).Popup('$text', 0, 'Strongbox', 4144); exit 1 }; exit `$LASTEXITCODE"
}

function Get-WatchCopyRoot {
    if (-not $env:LOCALAPPDATA) { throw 'The folder for the copy of the watch is not known, because the variable LOCALAPPDATA is not set.' }
    [System.IO.Path]::Combine($env:LOCALAPPDATA, 'strongbox-watch')
}

function New-WatchCopy {
    # Writes the files that this run has read into a new folder, in the layout of the checkout, and returns the folder.
    $folder = [System.IO.Path]::Combine((Get-WatchCopyRoot), [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-StrongboxPrivateFolder -Path $folder
    try {
        $there = [ordered]@{}
        foreach ($name in $watchParts.Keys) {
            $path = "$folder/$name"
            $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($path))
            [System.IO.File]::WriteAllBytes($path, $watchParts[$name])
            $there[$name] = [System.IO.File]::ReadAllBytes($path)
        }
        if ((Get-WatchSum $there) -cne (Get-WatchSum $watchParts)) { throw 'The disk of this PC did not keep the copy of the watch as it was.' }
    } catch {
        [System.IO.Directory]::Delete($folder, $true)
        throw
    }
    $folder
}

function Remove-WatchCopy([string] $Except) {
    $root = Get-WatchCopyRoot
    if (-not [System.IO.Directory]::Exists($root)) { return }
    foreach ($folder in [System.IO.Directory]::GetDirectories($root)) {
        $name = [System.IO.Path]::GetFileName($folder)
        if ($name -cnotmatch '\A[0-9a-f]{8}\z' -or ($Except -and $name -ceq [System.IO.Path]::GetFileName($Except))) { continue }
        try { [System.IO.Directory]::Delete($folder, $true) } catch { Write-Host "A copy of the watch could not be removed, and the next -Install or -Uninstall tries again: $folder" }
    }
    if (-not [System.IO.Directory]::GetFileSystemEntries($root)) { [System.IO.Directory]::Delete($root) }
}

function Get-WatchShell([string] $From = $PSHOME) {
    # The folder of a pwsh from the Store has its version in its name, and the alias stays after an update.
    $alias = "$env:LOCALAPPDATA\Microsoft\WindowsApps\pwsh.exe"
    $From -like '*\WindowsApps\*' -and [System.IO.Path]::Exists($alias) ? $alias : [Environment]::ProcessPath
}

function Uninstall-Watch {
    if (Get-ScheduledTask -TaskName $watchTask -ErrorAction Ignore) {
        $null = Unregister-ScheduledTask -TaskName $watchTask -Confirm:$false
        Write-Host "The task '$watchTask' is removed. watch.json stays, and the task '$dailyTask' reads it."
    }
    Remove-WatchCopy
}

# Dot-sourced, it only defines its functions.
if ($MyInvocation.InvocationName -ceq '.') { return }
if ($Install) { Install-Watch -Server $Server -PlaceId $Place; return }
if ($Uninstall) { Uninstall-Watch; return }
exit (Start-Watch)
