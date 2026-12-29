#!/usr/bin/env pwsh
# backup.ps1
# Makes one encrypted file of everything Vaultwarden needs to come back, opens it, compares it, and
# hands it to every backup place. backup-vaultwarden.service runs it with the pwsh of the set
# `shared`:
#     ~/.local/state/strongbox-lapis/shared/current/bin/pwsh -NoProfile -SettingsFile <powershell.config.json> -File <this file>
#
# A run makes a file when something changed since the last one, and at least one a day. Any other run
# confirms by hash that the last file is still here and at each place. Exit code 20 means that
# something failed; ~/.strongbox/vaultwarden-backup-state.json then says what, for the check. Where
# that cannot be said, the file is set aside as <name>.broke-off, so that it never calls a failed run
# good, and the next run still knows the last backup. The unit does the same after any other code
# than 0 and 20, as after a kill or a script that pwsh cannot read.
#
# Names, addresses and what other programs print never reach the output or the state file.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$env:LD_LIBRARY_PATH = $null
$env:LD_PRELOAD = $null

# The run-time folder is memory that all services of this device share. A run needs twice the size
# of the data for its plain copies; past this it takes the private folder on the encrypted disk.
$mostMemory = 128MB
$spare = 100MB # what a run leaves free on the disk
$lockSeconds = 600 # a second run waits this long for the first
$failedCode = 20 # the unit knows it too; pwsh, shells and systemd give it no meaning
# What counts as a change. Without `devices`, whose times move whenever an app refreshes its sign-in.
$tables = 'ciphers', 'folders', 'folders_ciphers', 'attachments', 'sends', 'users', 'twofactor'

$reason = $null
$step = 'the start'
function Stop-Backup([string] $Text) {
    $script:reason = $Text
    throw $Text
}
function Test-FullDisk([string] $Text) { $Text -match 'no space left|disk is full|not enough space|disk quota' }

function Invoke-Private([string] $Name, [hashtable] $With = @{}) {
    & $module { param($Name, $With) & $Name @With } $Name $With
}

function Invoke-Sqlite {
    # Returns what sqlite3 prints, or feeds it to the hash. Names in the command are relative to the work folder.
    param([string] $Database, [string] $Command, [System.Security.Cryptography.IncrementalHash] $Hash)
    $start = [System.Diagnostics.ProcessStartInfo]::new($sqlite)
    foreach ($argument in '-batch', '-init', '/dev/null', '-cmd', '.timeout 5000', $Database, $Command) { $start.ArgumentList.Add($argument) }
    $start.WorkingDirectory = $work
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $process.StandardInput.Dispose()
        $errors = $process.StandardError.ReadToEndAsync()
        $text = ''
        if ($Hash) {
            $buffer = [byte[]]::new(65536)
            while (($count = $process.StandardOutput.BaseStream.Read($buffer, 0, $buffer.Length)) -gt 0) { $Hash.AppendData($buffer, 0, $count) }
        } else {
            $text = $process.StandardOutput.ReadToEnd()
        }
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) {
            if (Test-FullDisk $errors.Result) { Stop-Backup "there is no space left ($step)" }
            Stop-Backup "sqlite3 ended with exit code $($process.ExitCode) ($step)"
        }
        $text.Trim()
    } finally {
        $process.Dispose()
    }
}

function Invoke-Age([string[]] $Arguments, [byte[]] $InputBytes, [string] $Otherwise) {
    $result = Invoke-Private 'Invoke-StrongboxTool' @{ Tool = 'age'; Arguments = $Arguments; InputBytes = $InputBytes }
    if ($result.ExitCode -eq 0) { return }
    if (Test-FullDisk $result.ErrorText) { Stop-Backup "there is no space left ($step)" }
    Stop-Backup $Otherwise
}

function Get-FileHashText([string] $Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-DataFile([string] $Root) {
    # Returns the files beside the database, by their names below Root. Vaultwarden may delete a folder meanwhile.
    for ($try = 1; ; $try++) {
        try {
            $names = [string[]]@(
                foreach ($folder in 'attachments', 'sends') {
                    if (-not [System.IO.Directory]::Exists("$Root/$folder")) { continue }
                    foreach ($file in [System.IO.Directory]::GetFiles("$Root/$folder", '*', 'AllDirectories')) {
                        [System.IO.Path]::GetRelativePath($Root, $file).Replace('\', '/')
                    }
                }
                foreach ($file in [System.IO.Directory]::GetFiles($Root, 'rsa_key*')) { [System.IO.Path]::GetFileName($file) }
                if ([System.IO.File]::Exists("$Root/config.json")) { 'config.json' }
            )
            [Array]::Sort($names, [StringComparer]::Ordinal)
            return $names
        } catch [System.IO.DirectoryNotFoundException] {
            if ($try -ge 10) { throw }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Get-ContentMark([string] $Root) {
    # A hash of what counts as a change, keyed with the check key, so that nobody can try out guesses on it.
    $hash = [System.Security.Cryptography.IncrementalHash]::CreateHMAC('SHA256', $checkKey)
    try {
        $hash.AppendData([System.Text.Encoding]::UTF8.GetBytes("vaultwarden-content`n"))
        $null = Invoke-Sqlite -Database 'copy/data/db.sqlite3' -Command ".dump $tables" -Hash $hash
        # An upload writes its row first, so a file can come without a change in the database.
        foreach ($name in Get-DataFile $Root) {
            $file = [System.IO.FileInfo]::new("$Root/$name")
            if (-not $file.Exists) { continue }
            $hash.AppendData([System.Text.Encoding]::UTF8.GetBytes("$name $($file.Length)`n"))
            # The keys and the settings can change and keep their size. An upload gets a new name.
            if (-not $name.Contains('/')) { $hash.AppendData([System.IO.File]::ReadAllBytes($file.FullName)) }
        }
        [System.Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant()
    } finally {
        $hash.Dispose()
    }
}

function Remove-PlainCopy {
    foreach ($folder in $workFolders) {
        if ([System.IO.Directory]::Exists($folder)) { [System.IO.Directory]::Delete($folder, $true) }
    }
}

function New-WorkFolder {
    # Makes the folder for the plain copies and returns its path.
    $size = 0
    foreach ($name in @('db.sqlite3', 'db.sqlite3-wal') + @(Get-DataFile $data)) {
        $file = [System.IO.FileInfo]::new("$data/$name")
        if ($file.Exists) { $size += $file.Length }
    }
    # Vaultwarden cannot save on a full disk, so a backup must not fill it. With the plain copies on the
    # disk, the opened tar, the files from it and the encrypted file lie there side by side.
    if ([System.IO.DriveInfo]::new($backups).AvailableFreeSpace -lt 3 * $size + $spare) { Stop-Backup 'the disk has too little free space for a backup' }
    $folder = $workFolders[-1]
    if ($workFolders.Count -gt 1 -and 2 * $size -le $mostMemory -and [System.IO.DriveInfo]::new($env:XDG_RUNTIME_DIR).AvailableFreeSpace -ge 4 * $size) {
        $folder = $workFolders[0]
    }
    $null = Invoke-Private 'New-StrongboxPrivateFolder' @{ Path = $folder }
    $folder
}

function Get-Count([string] $Database) {
    $counts = Invoke-Sqlite -Database $Database -Command "SELECT (SELECT count(*) FROM users) || ' ' || (SELECT count(*) FROM ciphers)"
    if ($counts -notmatch '\A\d+ \d+\z') { Stop-Backup "the users and logins cannot be counted ($step)" }
    $counts
}

function Copy-Rest {
    # Copies all but the database, which is copied first: a file that comes later does no harm, and
    # the next run sees it. One that goes in between was deleted by its owner.
    foreach ($name in Get-DataFile $data) {
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName("$work/copy/data/$name"))
        try { [System.IO.File]::Copy("$data/$name", "$work/copy/data/$name") } catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] { }
    }
    $lacking = 0
    foreach ($name in (Invoke-Sqlite -Database 'copy/data/db.sqlite3' -Command "SELECT cipher_uuid || '/' || id FROM attachments").Split("`n").Trim()) {
        if ($name -and -not [System.IO.File]::Exists("$work/copy/data/attachments/$name")) { $lacking++ }
    }
    if ($lacking) { Write-Host "backup: Vaultwarden itself has no file for $lacking of its attachments" }

    # What a rebuild needs to get the same programs.
    foreach ($folder in 'versions', 'locks') { $null = [System.IO.Directory]::CreateDirectory("$work/copy/$folder") }
    foreach ($lane in [System.IO.Directory]::GetDirectories($states)) {
        $versions = "$lane/current/share/strongbox-lapis/versions"
        if (-not [System.IO.File]::Exists($versions)) { continue }
        $name = [System.IO.Path]::GetFileName($lane)
        # A file from the Nix store is read-only, and so would its copy be.
        [System.IO.File]::WriteAllBytes("$work/copy/versions/$name", [System.IO.File]::ReadAllBytes($versions))
        # Without a lock of its own, a lane is built from the one of the checkout.
        $lock = [System.IO.File]::Exists("$lane/flake.lock") ? "$lane/flake.lock" : "$here/../flake.lock"
        [System.IO.File]::WriteAllBytes("$work/copy/locks/$name.lock", [System.IO.File]::ReadAllBytes($lock))
    }
    $config = "$env:HOME/.config/strongbox-lapis/config.env"
    if ([System.IO.File]::Exists($config)) { [System.IO.File]::Copy($config, "$work/copy/config.env") } else { Write-Host 'backup: there is no config.env to keep' }
}

function Get-FolderHash([string] $Folder) {
    # Returns the hash of each file by its name.
    $hashes = [System.Collections.Generic.SortedDictionary[string, string]]::new([StringComparer]::Ordinal)
    foreach ($file in [System.IO.Directory]::GetFiles($Folder, '*', 'AllDirectories')) {
        $hashes[[System.IO.Path]::GetRelativePath($Folder, $file)] = Get-FileHashText $file
    }
    $hashes
}

function New-Backup([string[]] $Recipients) {
    # Returns the name, hash and time of a new file that was opened and compared.
    $script:step = 'copying the data'
    $time = [datetime]::UtcNow
    $name = "vaultwarden-$($time.ToString('yyyyMMddTHHmmssfffffff', [cultureinfo]::InvariantCulture))Z.tar.age"
    $newFile = "$backups/$name.tmp"
    $counts = Get-Count 'copy/data/db.sqlite3'
    Copy-Rest
    $mark = Get-ContentMark "$work/copy/data"
    $held = Get-FolderHash "$work/copy"
    [System.Formats.Tar.TarFile]::CreateFromDirectory("$work/copy", "$work/copy.tar", $false)
    [System.IO.Directory]::Delete("$work/copy", $true)
    try {
        $script:step = 'encrypting'
        Invoke-Age -Arguments (@($Recipients.ForEach({ '-r'; $_ })) + '-o', $newFile, "$work/copy.tar") -Otherwise 'age did not encrypt the backup'
        [System.IO.File]::Delete("$work/copy.tar")

        $script:step = 'opening the new backup'
        $sha256 = Get-FileHashText $newFile
        Invoke-Age -Arguments '-d', '-i', '-', '-o', "$work/opened.tar", $newFile -InputBytes ($checkKey + [byte]10) -Otherwise 'the new backup does not open with the check key, so it was not kept'
        $null = [System.IO.Directory]::CreateDirectory("$work/opened")
        [System.Formats.Tar.TarFile]::ExtractToDirectory("$work/opened.tar", "$work/opened", $false)
        [System.IO.File]::Delete("$work/opened.tar")
        $opened = Get-FolderHash "$work/opened"
        if ("$($opened.GetEnumerator())" -cne "$($held.GetEnumerator())") { Stop-Backup 'the new backup does not hold what was copied, so it was not kept' }
        if ((Invoke-Sqlite -Database 'opened/data/db.sqlite3' -Command 'PRAGMA integrity_check') -cne 'ok') {
            Stop-Backup 'the database in the new backup is damaged, so it was not kept'
        }
        if ((Get-Count 'opened/data/db.sqlite3') -cne $counts) { Stop-Backup 'the new backup lacks users or logins, so it was not kept' }

        $script:step = 'saving the new backup'
        $file = [System.IO.File]::Open($newFile, 'Open', 'ReadWrite')
        try { $file.Flush($true) } finally { $file.Dispose() }
        if (-not $IsWindows) { [System.IO.File]::SetUnixFileMode($newFile, 'UserRead, UserWrite') }
        # The hash comes first, so a file with its final name always has one.
        # Both are flushed, because after a power cut a file without its hash counts as damaged.
        Invoke-Private 'Write-StrongboxPrivateFile' @{ Path = "$backups/$name.sha256"; Bytes = [System.Text.Encoding]::ASCII.GetBytes("$sha256  $name`n") }
        [System.IO.File]::Move($newFile, "$backups/$name", $false)
    } finally {
        [System.IO.File]::Delete($newFile)
        if (-not [System.IO.File]::Exists("$backups/$name")) { [System.IO.File]::Delete("$backups/$name.sha256") }
    }
    @{ Name = $name; Sha256 = $sha256; MadeAt = $time.ToString('o', [cultureinfo]::InvariantCulture); Mark = $mark }
}

function Test-Unchanged([string] $Path) {
    # Whether the file has the hash it was made with. One that cannot be read counts as damaged.
    try { (Get-FileHashText $Path) -ceq [System.IO.File]::ReadAllText("$Path.sha256").Split(' ')[0] } catch { $false }
}

function Send-ToPlace([object] $Place, [string] $Name, [string] $Sha256) {
    # Returns what is wrong, or nothing when the place has this file as its newest and lacks no other.
    $there = @(Invoke-Private 'Get-StrongboxPlaceList' @{ Place = $Place } | Where-Object { $_ -clike 'vaultwarden-*' })
    if ($there -ccontains $Name) {
        $bytes = Invoke-Private 'Read-StrongboxFromPlace' @{ Place = $Place; Name = $Name }
        if ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)) -ne $Sha256) { return 'the copy there is not the file that was sent' }
    } else {
        Invoke-Private 'Copy-StrongboxToPlace' @{ Place = $Place; Path = "$backups/$Name" }
    }
    if ($there -and [string]::CompareOrdinal($there[-1], $Name) -gt 0) { return 'a file with a later time is there' }
    # What the place missed while it was away. A damaged file stays here for a person to look at.
    $damaged = @(foreach ($file in [System.IO.Directory]::GetFiles($backups, 'vaultwarden-*.tar.age')) {
        $older = [System.IO.Path]::GetFileName($file)
        if ($older -ceq $Name -or $there -ccontains $older) { continue }
        if (Test-Unchanged $file) { $null = Invoke-Private 'Copy-StrongboxToPlace' @{ Place = $Place; Path = $file } } else { $older }
    })
    if ($damaged) { "not sent, because it is damaged on this device: $($damaged[0])$($damaged.Count -gt 1 ? " and $($damaged.Count - 1) more" : '')" }
}

function Read-State {
    $brokeOff = -not [System.IO.File]::Exists($stateFile) -and [System.IO.File]::Exists($asideFile)
    $from = $brokeOff ? $asideFile : $stateFile
    $read = try { Invoke-Private 'ConvertFrom-StrongboxJson' @{ Text = [System.IO.File]::ReadAllText($from) } } catch { $null }
    $state = [ordered]@{ format = 1; file = $null; sha256 = $null; madeAt = $null; lastVerifiedAt = $null; recipientFingerprint = $null; content = $null; error = $null; places = [ordered]@{} }
    # A damaged file counts as none, and then a new backup is made.
    if ($read -isnot [System.Management.Automation.PSCustomObject] -or $read.format -ne 1) { return $state }
    foreach ($field in 'file', 'sha256', 'madeAt', 'lastVerifiedAt', 'recipientFingerprint', 'content') {
        if ($read.$field -is [string]) { $state[$field] = $read.$field }
    }
    if ($read.places -is [System.Management.Automation.PSCustomObject]) {
        foreach ($place in $read.places.PSObject.Properties) {
            $state.places[$place.Name] = [ordered]@{ file = $place.Value.file; lastVerifiedAt = $place.Value.lastVerifiedAt; error = $place.Value.error }
            # This run saves its state before it reaches the places, and one of them may be why the last run hung.
            if ($brokeOff) { $state.places[$place.Name].error ??= 'not reached since a run that broke off' }
        }
    }
    if ($brokeOff) { Write-Host "backup: the last run broke off, so the last backup is known from $([System.IO.Path]::GetFileName($asideFile))" }
    $state
}

function Save-State {
    $newFile = "$stateFile.tmp"
    [System.IO.File]::Delete($newFile)
    $text = (ConvertTo-Json -InputObject $state -Depth 5) + "`n"
    try {
        Invoke-Private 'Write-StrongboxPrivateFile' @{ Path = $newFile; Bytes = [System.Text.Encoding]::UTF8.GetBytes($text) }
        [System.IO.File]::Move($newFile, $stateFile, $true)
        [System.IO.File]::Delete($asideFile)
    } finally {
        [System.IO.File]::Delete($newFile)
    }
}

function Save-Failure {
    # Returns whether the state no longer calls the backup good.
    if ($state) {
        $state.error = $reason
        try { $null = Save-State; return $true } catch { Write-Host 'backup: the state file cannot be written' }
    }
    # Setting it aside needs no space and no module.
    try {
        if ([System.IO.File]::Exists($stateFile)) {
            try { [System.IO.File]::Move($stateFile, $asideFile, $true) } catch { [System.IO.File]::Delete($stateFile) }
        }
        $true
    } catch {
        Write-Host 'backup: the last state cannot be set aside'
        $false
    }
}

function Get-Lock {
    # Waiting helps only while another program holds the lock: EWOULDBLOCK on Linux, a sharing violation on Windows.
    $held = $IsWindows ? 0x80070020 : 11
    $waited = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            return [System.IO.FileStream]::new("$states/vaultwarden/backup.lock", 'OpenOrCreate', 'ReadWrite', 'None')
        } catch {
            if ($_.Exception.GetBaseException().HResult -ne $held) { throw }
        }
        if ($waited.Elapsed.TotalSeconds -ge $lockSeconds) {
            $script:overtaken = $true
            Stop-Backup "another backup did not end within $lockSeconds seconds"
        }
        Start-Sleep -Milliseconds (Get-Random -Minimum 10 -Maximum 50)
    }
}

function Get-Now { [datetime]::UtcNow.ToString('o', [cultureinfo]::InvariantCulture) }

function Test-LastBackup([string] $Mark, [string] $Fingerprint) {
    # Whether the last file still counts: made today, of the same content, for the same keys, and unchanged.
    if (-not $state.file -or $state.content -cne $Mark -or $state.recipientFingerprint -cne $Fingerprint) { return $false }
    if ("$($state.madeAt)".Split('T')[0] -cne (Get-Now).Split('T')[0]) { return $false }
    $file = "$backups/$($state.file)"
    if (-not [System.IO.File]::Exists($file)) { return $false }
    if ((Get-FileHashText $file) -ceq $state.sha256) { return $true }
    Write-Host "backup: damaged on this device: $($state.file)"
    $false
}

function Invoke-Backup {
    $script:step = 'reading the backup settings'
    $config = Invoke-Private 'Get-StrongboxBackupConfig'
    if (-not $config.recoveryPublicKey) { Stop-Backup 'no recovery key is set on this device yet, so nothing was backed up' }
    $script:checkKey = Invoke-Private 'Read-StrongboxLocalSecret' @{ Name = 'backup-check-key' }
    if (-not $config.checkPublicKey -or -not $checkKey) { Stop-Backup 'this device has no check key yet, so nothing was backed up' }
    $recipients = $config.recoveryPublicKey, $config.checkPublicKey
    if ($recipients -cnotmatch '\Aage1[0-9a-z]+\z') { Stop-Backup 'a key in the backup settings is not an age public key' }
    $fingerprint = Invoke-Private 'Get-StrongboxKeyFingerprint' @{ PublicKey = $config.recoveryPublicKey }
    if (-not [System.IO.File]::Exists("$data/db.sqlite3")) { Stop-Backup 'Vaultwarden has no database on this device' }

    $script:step = 'copying the database'
    $script:work = New-WorkFolder
    $null = [System.IO.Directory]::CreateDirectory("$work/copy/data")
    $null = Invoke-Sqlite -Database "$data/db.sqlite3" -Command '.backup copy/data/db.sqlite3'
    $found = Invoke-Sqlite -Database 'copy/data/db.sqlite3' -Command "SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name IN ('$($tables -join "', '")')"
    # A table under another name would hide its changes.
    if ($found -cne "$($tables.Count)") { Stop-Backup 'the database has other tables than this backup knows' }

    if (Test-LastBackup -Mark (Get-ContentMark $data) -Fingerprint $fingerprint) {
        Write-Host 'backup: nothing changed, and the last backup is unchanged'
    } else {
        $new = New-Backup $recipients
        $state.file = $new.Name
        $state.sha256 = $new.Sha256
        $state.madeAt = $new.MadeAt
        $state.content = $new.Mark
        $state.recipientFingerprint = $fingerprint
        Write-Host "backup: made and checked $($new.Name)"
    }
    # Before the places, which can take long.
    Remove-PlainCopy
    $places = @($config.places | Where-Object direction -CNE 'fetch')
    foreach ($id in @($state.places.get_Keys())) { if ($id -cnotin $places.id) { $state.places.Remove($id) } }
    # A new place is in the state before it is reached, so the check sees it when the run hangs there.
    foreach ($place in $places) { $state.places[$place.id] ??= [ordered]@{ file = $null; lastVerifiedAt = $null; error = $null } }
    $script:step = 'saving the state'
    $state.lastVerifiedAt = Get-Now
    $state.error = $null
    Save-State

    $script:step = 'reaching the places'
    $failed = 0
    foreach ($place in $places) {
        $entry = $state.places[$place.id]
        $entry.error = try { Send-ToPlace -Place $place -Name $state.file -Sha256 $state.sha256 } catch {
            switch -Wildcard ($_.FullyQualifiedErrorId) {
                'StrongboxSignInExpired*' { 'sign in to Google Drive again' }
                'StrongboxPlaceRefused*' { 'its settings on this device cannot be used' }
                default { 'it did not answer, or did not take the file' }
            }
        }
        if ($entry.error) {
            $failed++
            Write-Host "backup: the place $($place.id) has no confirmed copy: $($entry.error)"
        } else {
            $entry.file = $state.file
            $entry.lastVerifiedAt = Get-Now
        }
        Save-State
    }
    if (-not $places) { Stop-Backup 'there is no place to send backups to yet, so the only copy is on this device' }
    if (-not $failed) { Write-Host "backup: confirmed at $($places.Count) places" }
    $failed
}

$lock = $null
$overtaken = $false
$workFolders = @()
$work = $null
$checkKey = $null
$state = $null
$stateFile = $null
$told = $true
$failed = 1
try {
    try {
        if (-not $env:HOME) { Stop-Backup 'HOME is not set' }
        $here = $PSScriptRoot
        $states = "$env:HOME/.local/state/strongbox-lapis"
        $data = "$env:HOME/.local/share/strongbox-lapis/vaultwarden"
        # As in checks/backup. Not from the module, which may be what fails.
        $stateFile = "$($env:STRONGBOX_HOME ?? "$env:HOME/.strongbox")/vaultwarden-backup-state.json"
        $asideFile = "$stateFile.broke-off"

        $step = 'waiting for another backup to end'
        $lock = Get-Lock
        # Only the holder of the lock uses these folders, so what is there was left by a killed run.
        $workFolders = @(if ($env:XDG_RUNTIME_DIR -and [System.IO.Directory]::Exists($env:XDG_RUNTIME_DIR)) { "$env:XDG_RUNTIME_DIR/strongbox-vaultwarden-backup" }) + "$states/vaultwarden/backup-work"
        $step = 'removing what a killed run left'
        Remove-PlainCopy

        $step = 'loading the module'
        $module = Import-Module "$here/../../../Strongbox/Strongbox.psd1" -PassThru -DisableNameChecking
        $step = 'reading the last state'
        $state = Read-State
        $backups = Invoke-Private 'Get-StrongboxLocalPath' @{ Item = 'backups' }
        if (-not [System.IO.Directory]::Exists($backups)) { $null = Invoke-Private 'New-StrongboxPrivateFolder' @{ Path = $backups } }
        foreach ($left in [System.IO.Directory]::GetFiles($backups, 'vaultwarden-*.tmp')) { [System.IO.File]::Delete($left) }

        $step = 'looking for the programs'
        # One path for the whole run, also when an update moves the links meanwhile.
        $programs = foreach ($lane in 'shared', 'vaultwarden') {
            $current = "$states/$lane/current"
            if (-not [System.IO.Directory]::Exists($current)) { Stop-Backup "the programs are not here; run install.sh $lane" }
            $target = [System.IO.Directory]::ResolveLinkTarget($current, $true)
            "$($target ? $target.FullName : $current)/bin"
        }
        $env:PATH = @($programs) + $env:PATH -join [System.IO.Path]::PathSeparator
        $sqlite = (Get-Command sqlite3 -CommandType Application -ErrorAction Ignore | Select-Object -First 1).Source
        if (-not $sqlite) { Stop-Backup 'sqlite3 is not here; run install.sh vaultwarden' }

        $failed = Invoke-Backup
    } finally {
        Remove-PlainCopy
    }
} catch {
    $failed = 1
    $inner = $_.Exception.GetBaseException()
    # The text of an unforeseen error can hold a path or an address.
    if (-not $reason) {
        $reason = (Test-FullDisk $inner.Message) ?"there is no space left ($step)" : "$step failed ($($inner.GetType().Name))"
    }
    Write-Host "backup: $reason"
    # The run that holds the lock gives the verdict.
    if (-not $overtaken) { $told = $stateFile -and (Save-Failure) }
} finally {
    if ($lock) { $lock.Dispose() }
}
exit ($failed ? ($told ? $failedCode : 1) : 0)
