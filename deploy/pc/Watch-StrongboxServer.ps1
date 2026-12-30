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

    An alarm is told at once, then after 1, 2 and 4 days and once a week for as long as it lasts. One
    that is over leaves watch-state.json without a word. What a run cannot judge stays as it was.
    While this PC has no internet, no time without an answer is counted.

    It loads no module, opens no vault, and writes nothing on the Lapis or at the place. Every
    fetched backup stays in backups/. The name of the Lapis and the id of the place are in watch.json.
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
    [string] $StrongboxHome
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
$watchSpareSpace = 100MB
$watchFiles = @(
    foreach ($name in 'Private/Error', 'Private/LocalPath', 'Private/ManifestChange', 'Private/Tool', 'Private/LocalSecret', 'Private/BackupFile', 'Private/BackupPlace', 'Private/Notice', 'Public/Set-StrongboxRecoveryKey') {
        [System.IO.Path]::GetFullPath("$PSScriptRoot/../../Strongbox/$name.ps1")
    }
)
foreach ($file in $watchFiles) { . $file }

function Get-WatchTime { [datetime]::UtcNow }
function Wait-WatchPause { Start-Sleep -Seconds $watchPauseSeconds }
function Get-WatchFreeSpace([string] $Folder) { [System.IO.DriveInfo]::new($Folder).AvailableFreeSpace }
function Get-WatchHash([byte[]] $Bytes) { [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant() }
function Format-WatchTime([datetime] $Time) { $Time.ToLocalTime().ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) }

function Test-WatchOnline {
    # Windows knows whether this PC has internet. Where that cannot be told, time without an answer counts.
    if (-not $IsWindows) { return $true }
    try {
        $networks = [Activator]::CreateInstance([type]::GetTypeFromCLSID([guid]'DCB00C01-570F-4A9B-8D69-199FDBA5723B'))
        [bool]$networks.IsConnectedToInternet
    } catch { $true }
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
                param($Files, $Do, $With)
                $ErrorActionPreference = 'Stop'
                foreach ($file in $Files) { . $file }
                & ([scriptblock]::Create($Do)) @With
            }.ToString()).AddParameters(@{ Files = $watchFiles; Do = $Do.ToString(); With = $With })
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
    another newest file than the Lapis names), Why, Detail, Differs (what to say of a wrong hash), File
    and Sha256.
    #>
    param([string] $PlaceId, [object] $Reported)
    $fetch = [pscustomobject]@{ Ok = $false; HostKey = $false; Behind = $false; Why = $null; Detail = $null; Differs = $null; File = $null; Sha256 = $null }
    $fetched = $null
    try {
        $place = @(Get-StrongboxBackupPlace | Where-Object { $_.id -ceq $PlaceId -and $_.direction -ceq 'fetch' })
        if ($place.Count -ne 1) { $fetch.Why = 'the fetch-only place is not in the backup settings of this PC'; return $fetch }
        $fetched = Invoke-WatchLimited -Seconds $watchPlaceSeconds -With @{ Place = $place[0]; Form = $watchBackupName } -Do {
            param($Place, $Form)
            $names = @(@(Get-StrongboxPlaceList -Place $Place) -cmatch $Form)
            if (-not $names) { return }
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

    $name = $fetched.Name
    $hash = Get-WatchHash $fetched.Bytes
    $isNamed = $Reported.file -ceq $name
    try {
        $folder = Get-StrongboxLocalPath -Item 'backups'
        if (-not [System.IO.Directory]::Exists($folder)) { $null = New-StrongboxPrivateFolder -Path $folder }
        $path = Join-Path $folder $name
        # Only the holder of the lock uses this name, so what is there was left by a run that broke off.
        [System.IO.File]::Delete("$path.fetched")
        $here = [System.IO.File]::Exists($path) ? (Get-WatchHash ([System.IO.File]::ReadAllBytes($path))) : $null

        # The hash that the Lapis reports decides which file is the right one.
        $isRight = $isNamed -and $hash -ceq $Reported.sha256
        $isSideRight = $fetched.Side -ceq "$hash  $name`n"
        if ($isNamed -and -not $isRight) {
            $fetch.Differs = "The file $name at the backup place is not the one that the Lapis made. It is kept in backups with a name that ends in .differs."
        } elseif (-not $isSideRight) {
            $fetch.Differs = "The file $name at the backup place does not fit the hash beside it."
        } elseif ($here -and $here -cne $hash) {
            $fetch.Differs = "The file $name on this PC is not the one at the backup place. Both are kept in backups, one with a name that ends in .differs."
        }
        if ($isNamed -and $here -and $here -cne $Reported.sha256) {
            [System.IO.File]::Move($path, "$path.$($here.Substring(0, 16)).differs", $true)
            $here = $null
        }
        if ($fetch.Differs) {
            $fetch.Why = 'a hash differs'
            if (-not $isRight) {
                if ($here -cne $hash) { Save-WatchFile -Path "$path.$($hash.Substring(0, 16)).differs" -Bytes $fetched.Bytes }
                return $fetch
            }
        }
        if (-not $here) { Save-WatchFile -Path $path -Bytes $fetched.Bytes }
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
    if (-not $isNamed) {
        $fetch.Behind = $true
        $fetch.Why = $Reported.file ? 'the newest file at the place is not the last one that the Lapis made' : 'the Lapis has not named its last backup yet'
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

function Read-WatchState([datetime] $Now) {
    # Returns the state, and an empty one with Damaged set where the file cannot be read.
    $path = Get-StrongboxLocalPath -Item 'watch-state.json'
    $state = [pscustomobject]@{
        Damaged = $false; Offline = $null; Reported = $null; Alarms = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        Server  = [pscustomobject]@{ GoodAt = $null; FailingSince = $null; Error = $null; Detail = $null }
        Fetch   = [pscustomobject]@{ GoodAt = $null; FailingSince = $null; Error = $null; Detail = $null; File = $null; Sha256 = $null }
    }
    # A time ahead of the clock was written while the clock was wrong.
    $time = { param($Text) $read = ConvertTo-WatchTime $Text; $read -and $read -gt $Now ? $Now : $read }
    try {
        $text = Invoke-StrongboxFileRetry -What "'$path'" -Do { [System.IO.File]::ReadAllText($path) }
        $read = ConvertFrom-StrongboxJson -Text $text
        if ($read.format -ne 1 -or $read.alarms -isnot [array]) { throw 'This is not a state of format 1.' }
        $state.Offline = & $time $read.offlineSince
        $state.Reported = Select-WatchBackup $read.reported
        $state.Server.GoodAt = & $time $read.server.lastAnswerAt
        $state.Server.FailingSince = & $time $read.server.failingSince
        $state.Fetch.GoodAt = & $time $read.fetch.lastVerifiedAt
        $state.Fetch.FailingSince = & $time $read.fetch.failingSince
        $state.Fetch.File = $read.fetch.file
        $state.Fetch.Sha256 = $read.fetch.sha256
        foreach ($alarm in $read.alarms) {
            $state.Alarms[$alarm.key] = [pscustomobject]@{ Since = (& $time $alarm.since) ?? $Now; ToldAt = & $time $alarm.lastToldAt; Told = [int]$alarm.told; Text = [string]$alarm.text }
        }
    } catch [System.IO.FileNotFoundException] {
    } catch {
        $state.Damaged = $true
    }
    $state
}

function Save-WatchState([object] $State, [datetime] $Now, [string] $NoticeError) {
    $text = { param($Time) $Time ? $Time.ToString('o', [cultureinfo]::InvariantCulture) : $null }
    $alarms = foreach ($key in $State.Alarms.Keys) {
        $alarm = $State.Alarms[$key]
        [ordered]@{ key = $key; since = & $text $alarm.Since; lastToldAt = & $text $alarm.ToldAt; told = $alarm.Told; text = $alarm.Text }
    }
    Write-WatchJson -Item 'watch-state.json' -Value ([ordered]@{
            format       = 1
            lastRunAt    = & $text $Now
            offlineSince = & $text $State.Offline
            server       = [ordered]@{ lastAnswerAt = & $text $State.Server.GoodAt; failingSince = & $text $State.Server.FailingSince; error = $State.Server.Error; detail = $State.Server.Detail }
            reported     = $State.Reported
            fetch        = [ordered]@{
                file = $State.Fetch.File; sha256 = $State.Fetch.Sha256; lastVerifiedAt = & $text $State.Fetch.GoodAt
                failingSince = & $text $State.Fetch.FailingSince; error = $State.Fetch.Error; detail = $State.Fetch.Detail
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
    param([object] $Part, [object] $Result, [datetime] $Now, [bool] $Online)
    $Part.Error = $Result.Ok ? $null : $Result.Why
    $Part.Detail = $Result.Ok ? $null : $Result.Detail
    if ($Result.Ok) {
        $Part.GoodAt = $Now
        $Part.FailingSince = $null
    } elseif (-not $Online) {
        $Part.Error = "this PC had no internet ($($Result.Why))"
    } elseif (-not $Part.FailingSince) {
        # After a longer gap this PC was off or offline and did not ask, so the gap says nothing.
        $Part.FailingSince = $Part.GoodAt -and ($Now - $Part.GoodAt).TotalHours -le 36 ? $Part.GoodAt : $Now
    }
}

function Test-WatchLasting([object] $Part, [datetime] $Now, [int] $Hours) {
    # Daily runs are not a full day apart, so an hour is let off.
    $Part.FailingSince -and ($Now - $Part.FailingSince).TotalHours -ge $Hours - 1
}

function Get-WatchFinding {
    # Returns Found, the text of each alarm by its key with the gravest first, and Judged, the keys that a run may clear.
    param([object] $State, [object] $Answer, [object] $Fetch, [bool] $Online, [string[]] $Failures, [datetime] $Now)
    $found = [ordered]@{}
    $judged = [System.Collections.Generic.List[string]]@('watch')
    if ($Failures) { $found['watch'] = "The watch of the Lapis has a problem: $($Failures -join '; ')." }

    $keys = @(
        if ($Answer.HostKey) { 'The Lapis' }
        if ($Fetch.HostKey) { 'The backup place' }
    )
    if ($keys) { $found['host-key'] = "$($keys -join ' and ') did not show the host key that this PC knows. Nothing was accepted. Find out why before you change known_hosts." }
    if ($Answer.Ok -and $Fetch.Ok) { $judged.Add('host-key') }

    if ($Fetch.Differs) { $found['copy'] = $Fetch.Differs }

    $print = $Answer.Backup.recipientFingerprint
    if ($print) {
        try {
            $key = (Get-StrongboxBackupConfig).recoveryPublicKey
            $judged.Add('fingerprint')
            $own = $key ? (Get-StrongboxKeyFingerprint -PublicKey $key) : $null
            if ($own -and $own -cne $print) { $found['fingerprint'] = "The Lapis makes its backups for the recovery key $print, and this PC knows $own." }
        } catch {
            $found['watch'] ??= 'The watch of the Lapis has a problem: the backup settings of this PC cannot be read.'
        }
    }

    if ($Online) {
        $judged.Add('offline')
        if (Test-WatchLasting $State.Server $Now 24) { $found['answer'] = "The Lapis has given no good answer since $(Format-WatchTime $State.Server.FailingSince): $($Answer.Why)." }
        if (Test-WatchLasting $State.Fetch $Now 48) { $found['fetch'] = "No backup of the logins was fetched and confirmed since $(Format-WatchTime $State.Fetch.FailingSince): $($Fetch.Why)." }
    } elseif (($Now - $State.Offline).TotalDays -ge 7) {
        $found['offline'] = "The Lapis is not watched: this PC had no internet in any run since $(Format-WatchTime $State.Offline)."
    }
    if ($Fetch.Ok) { $judged.AddRange([string[]]('fetch', 'copy')) }
    if ($Answer.Ok) {
        $judged.Add('answer')
        foreach ($name in $State.Alarms.Keys) { if ($name.StartsWith('check:', [StringComparison]::Ordinal)) { $judged.Add($name) } }
        foreach ($check in $Answer.Health.checks) {
            if ($check.level -ceq 'bad') { $found["check:$($check.name)"] = "The Lapis says $(ConvertTo-WatchText $check.name 60) is bad: $(ConvertTo-WatchText $check.text)" }
        }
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
        if (-not $State.Alarms.ContainsKey($key)) { $State.Alarms[$key] = [pscustomobject]@{ Since = $Now; ToldAt = $null; Told = 0; Text = $null } }
        $alarm = $State.Alarms[$key]
        $alarm.Text = $Finding.Found[$key]
        $days = [Math]::Min(7, [Math]::Pow(2, [Math]::Min(10, $alarm.Told - 1)))
        if (-not $alarm.Told -or -not $alarm.ToldAt -or ($Now - $alarm.ToldAt).TotalHours -ge 24 * $days - 1) { $key }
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
            @{ Keys = $rest; Text = "$($rest.Count) more alarms about the Lapis, all in watch-state.json: $(ConvertTo-WatchText ($rest -join ', '))" }
        }
    )
    foreach ($notice in $notices) {
        try { $null = Show-StrongboxNotification -Text $notice.Text } catch { ConvertTo-WatchText $_.Exception.Message; continue }
        foreach ($key in $notice.Keys) { $State.Alarms[$key].Told++; $State.Alarms[$key].ToldAt = $Now }
    }
}

function Invoke-Watch {
    # One run. Returns 0, or 1 when the watch could not do its own work.
    $lock = try {
        [System.IO.FileStream]::new((Get-StrongboxLocalPath -Item 'watch-state.json.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [System.IO.IOException] { $null }
    if (-not $lock) { Write-Host 'watch: another run is under way'; return 0 }
    try {
        $state = Read-WatchState (Get-WatchTime)
        $failures = @(if ($state.Damaged) { 'its last state could not be read, so it starts to count anew' })
        $settings = Read-WatchSettings
        $answer = $fetch = [pscustomobject]@{ Ok = $false; Why = 'watch.json is missing or damaged; run Watch-StrongboxServer.ps1 -Install' }
        if ($settings) {
            for ($try = 1; $try -le $watchTries; $try++) {
                # A backup can be made between the two looks, so then both are looked at again.
                if ($try -eq 1 -or -not ($answer.Ok -or $answer.HostKey) -or $fetch.Behind) { $answer = Read-WatchAnswer -Server $settings.server }
                if ($answer.Backup.file) { $state.Reported = $answer.Backup }
                if (-not ($fetch.Ok -or $fetch.HostKey -or $fetch.Differs)) { $fetch = Receive-WatchBackup -PlaceId $settings.place -Reported $state.Reported }
                if (($answer.Ok -or $answer.HostKey) -and ($fetch.Ok -or $fetch.HostKey -or $fetch.Differs)) { break }
                if ($try -lt $watchTries) { Wait-WatchPause }
            }
        } else {
            $failures += $answer.Why
        }

        $now = Get-WatchTime
        $online = $answer.Ok -or $answer.HostKey -or $answer.Backup -or $fetch.Ok -or $fetch.HostKey -or $fetch.Differs -or $fetch.Behind -or (Test-WatchOnline)
        $state.Offline = $online ? $null : ($state.Offline ?? $now)
        if ($settings) {
            Set-WatchPart -Part $state.Server -Result $answer -Now $now -Online $online
            Set-WatchPart -Part $state.Fetch -Result $fetch -Now $now -Online $online
        }
        if ($fetch.Ok) { $state.Fetch.File = $fetch.File; $state.Fetch.Sha256 = $fetch.Sha256 }

        $finding = Get-WatchFinding -State $state -Answer $answer -Fetch $fetch -Online $online -Failures $failures -Now $now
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
    # conhost --headless is what keeps the console of pwsh from showing.
    $arguments = "--headless `"$(Get-WatchShell)`" -NoProfile -NonInteractive -File `"$PSCommandPath`""
    if ($env:STRONGBOX_HOME) { $arguments += " -StrongboxHome `"$([System.IO.Path]::TrimEndingDirectorySeparator($env:STRONGBOX_HOME))`"" }
    $action = New-ScheduledTaskAction -Execute ([System.IO.Path]::Combine([Environment]::SystemDirectory, 'conhost.exe')) -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -Daily -At '12:00'
    # Only a task in the session of the user can show a notification.
    $principal = New-ScheduledTaskPrincipal -UserId "$([Environment]::UserDomainName)\$([Environment]::UserName)" -LogonType Interactive -RunLevel Limited
    $options = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([timespan]::FromHours(2))
    $null = Register-ScheduledTask -TaskName $watchTask -Action $action -Trigger $trigger -Principal $principal -Settings $options -Force
    Write-Host "The task '$watchTask' runs the watch every day at 12:00, or as soon as this PC is on after that."
}

function Get-WatchShell {
    # The folder of a pwsh from the Store has its version in its name, and the alias stays after an update.
    $alias = "$env:LOCALAPPDATA\Microsoft\WindowsApps\pwsh.exe"
    $PSHOME -like '*\WindowsApps\*' -and [System.IO.Path]::Exists($alias) ? $alias : [Environment]::ProcessPath
}

function Uninstall-Watch {
    if (Get-ScheduledTask -TaskName $watchTask -ErrorAction Ignore) {
        $null = Unregister-ScheduledTask -TaskName $watchTask -Confirm:$false
        Write-Host "The task '$watchTask' is removed. watch.json stays, and the task '$dailyTask' reads it."
    }
}

# Dot-sourced, it only defines its functions.
if ($MyInvocation.InvocationName -ceq '.') { return }
if ($Install) { Install-Watch -Server $Server -PlaceId $Place; return }
if ($Uninstall) { Uninstall-Watch; return }
exit (Start-Watch)
