# The names of the backups that a place holds. The characters mean nothing to a shell or to rclone.
$script:StrongboxPlaceFile = '(strongbox-[0-9A-Za-z._-]+|(vaultwarden|syncdb)-[0-9A-Za-z._-]+\.tar)\.age'
$script:StrongboxAgeStart = "age-encryption.org/v1`n"

function Get-StrongboxBackupPlace {
    # Returns the places set up, each with id, kind, target, folder and direction.
    @((Get-StrongboxBackupConfig).places)
}

function Copy-StrongboxToPlace {
    <#
    .SYNOPSIS
        Copies one encrypted backup to a place, with <name>.sha256 beside it.
    .DESCRIPTION
        The copy gets its name only when its SHA-256 is that of the file here. A copy that is there
        already is compared again. Another file under the name is never replaced and throws.
    #>
    param([Parameter(Mandatory)] [object] $Place, [Parameter(Mandatory)] [string] $Path)
    $ErrorActionPreference = 'Stop'
    Assert-StrongboxBackupPlace -Place $Place
    if ($Place.direction -cne 'send') {
        throw (New-StrongboxError -Id 'StrongboxPlaceReadOnly' -Category PermissionDenied -Message "Nothing was copied to $(Get-StrongboxPlaceLabel $Place): it is set up for fetching only.")
    }
    # The file stays open, so that on Windows nothing can change it during the copy.
    $file = Open-StrongboxFileToSend -Path $Path
    try {
        $name = [System.IO.Path]::GetFileName($file.Name)
        $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($file)).ToLowerInvariant()
        if ($Place.kind -ceq 'ssh') {
            $null = Invoke-StrongboxPlaceScript -Place $Place -Script put -Name $name -Hash $hash -InputBytes ([System.IO.File]::ReadAllBytes($file.Name))
        } else {
            Copy-StrongboxToRclone -Place $Place -Path $file.Name -Name $name -Hash $hash
        }
    } finally {
        $file.Dispose()
    }
}

function Read-StrongboxFromPlace {
    <#
    .SYNOPSIS
        Returns the bytes of a backup at the place, or of the <name>.sha256 beside it.
    .DESCRIPTION
        It does not compare the two: a caller that finds a difference still needs the bytes.
    #>
    param([Parameter(Mandatory)] [object] $Place, [Parameter(Mandatory)] [string] $Name)
    $ErrorActionPreference = 'Stop'
    Assert-StrongboxBackupPlace -Place $Place
    if ($Name -cnotmatch "\A$script:StrongboxPlaceFile(\.sha256)?\z") {
        throw (New-StrongboxError -Id 'StrongboxFileRefused' -Category InvalidArgument -Message "'$Name' is not the name of a backup.")
    }
    $label = Get-StrongboxPlaceLabel $Place
    if ($Place.kind -ceq 'rclone') {
        $bytes = (Invoke-StrongboxRclone -Place $Place -Arguments 'cat', (Get-StrongboxRclonePath $Place $Name)).Output
        if (-not $bytes.Length) { throw (New-StrongboxError -Id 'StrongboxPlaceFailed' -Category ReadError -Message "'$Name' at $label is empty.") }
        return , $bytes
    }

    $output = Invoke-StrongboxPlaceScript -Place $Place -Script get -Name $Name
    # Latin-1 has one character for each byte. A login's start-up files may print something before the line that counts.
    $text = [System.Text.Encoding]::Latin1.GetString($output)
    if ($text -cmatch '(?:\A|\n)strongbox-file ([0-9a-f]{64})\n') {
        $hash = $Matches[1]
        $start = $text.IndexOf($Matches[0], [StringComparison]::Ordinal) + $Matches[0].Length
        $bytes = [byte[]]::new($output.Length - $start)
        [Array]::Copy($output, $start, $bytes, 0, $bytes.Length)
        if ($bytes.Length -and [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)) -eq $hash) { return , $bytes }
    }
    throw (New-StrongboxError -Id 'StrongboxPlaceFailed' -Category ReadError -Message "'$Name' arrived from $label empty, incomplete or changed.")
}

function Get-StrongboxPlaceList {
    # Returns the names of the backups at the place in ordinal order, and none when its folder is not there.
    param([Parameter(Mandatory)] [object] $Place)
    $ErrorActionPreference = 'Stop'
    Assert-StrongboxBackupPlace -Place $Place
    $output = if ($Place.kind -ceq 'ssh') {
        Invoke-StrongboxPlaceScript -Place $Place -Script list
    } else {
        Get-StrongboxRcloneList -Place $Place
    }
    $names = [string[]]@(@([System.Text.Encoding]::UTF8.GetString([byte[]]$output).Split("`n").Trim()) -cmatch "\A$script:StrongboxPlaceFile\z")
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $names
}

function Get-StrongboxPlaceLabel {
    param([Parameter(Mandatory)] [object] $Place)
    "the $($Place.kind) place '$($Place.target):$($Place.folder)'"
}

function Assert-StrongboxBackupPlace {
    param([Parameter(Mandatory)] [object] $Place)
    $refuse = { param($Why) New-StrongboxError -Id 'StrongboxPlaceRefused' -Category InvalidArgument -Message "The backup place is refused: $Why" }
    if ($Place.kind -cnotin 'ssh', 'rclone') { throw (& $refuse 'its kind must be ssh or rclone.') }
    if ($Place.direction -cnotin 'send', 'fetch') { throw (& $refuse 'its direction must be send or fetch.') }
    # ssh would read a leading dash as an option.
    if ($Place.kind -ceq 'ssh' -and "$($Place.target)" -notmatch '\A[^-\s\x00-\x1f\x7f][^\s\x00-\x1f\x7f]*\z') {
        throw (& $refuse 'the host must be a name that ssh knows, without blanks and not starting with a dash.')
    }
    # With a colon or a comma in it rclone would read more than a name.
    if ($Place.kind -ceq 'rclone' -and "$($Place.target)" -notmatch '\A[\w.+@][\w.+@ -]*(?<! )\z') {
        throw (& $refuse 'the target must be the name of a remote in the settings of rclone, without its colon.')
    }
    if (-not "$($Place.folder)".Trim() -or "$($Place.folder)" -match '\A[\s~-]|[\x00-\x1f\x7f\\]|(\A|/)\.\.(/|\z)|\A/+\z') {
        throw (& $refuse "the folder must be a path with forward slashes and without '..', '~' or a dash at its start.")
    }
}

function Open-StrongboxFileToSend {
    # Returns the open file. Throws for anything that is not a backup encrypted by age.
    param([Parameter(Mandatory)] [string] $Path)
    # .NET does not follow PowerShell's current folder.
    $full = [System.IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
    $refuse = { param($Why) New-StrongboxError -Id 'StrongboxFileRefused' -Category InvalidArgument -Message "'$full' was not copied anywhere: $Why" }
    if ([System.IO.Path]::GetFileName($full) -cnotmatch "\A$script:StrongboxPlaceFile\z") {
        throw (& $refuse 'its name is not that of a backup: strongbox-*.age, vaultwarden-*.tar.age or syncdb-*.tar.age.')
    }
    if (-not [System.IO.File]::Exists($full)) { throw (& $refuse 'there is no such file.') }
    $file = [System.IO.FileStream]::new($full, 'Open', 'Read', 'Read')
    $good = $false
    try {
        $start = [byte[]]::new($script:StrongboxAgeStart.Length)
        $read = $file.ReadAtLeast($start, $start.Length, $false)
        $good = [System.Text.Encoding]::Latin1.GetString($start, 0, $read) -ceq $script:StrongboxAgeStart
        if (-not $good) { throw (& $refuse 'it is not encrypted by age.') }
        $file.Position = 0
        $file
    } finally {
        if (-not $good) { $file.Dispose() }
    }
}

# What the host runs as: sh -c '<one of these>' strongbox '<folder>' '<file name>' '<SHA-256>'. None holds a single quote.
# Each check is written '[ good ] || fail', because a test that ends in an error counts as false.
$script:StrongboxPlaceScripts = @{}
foreach ($entry in @{
        # The .sha256 file comes first, so a copy with its name always has one.
        put  = @'
new=; side=;
clean() { [ -z "$new" ] || rm -f "$new"; [ -z "$side" ] || rm -f "$side"; new=; side=; };
fits() { sum=$(sha256sum < "$1") && [ "${sum%% *}" = "$hash" ]; };
trap clean EXIT;
trap "exit 1" HUP INT PIPE TERM;
mkdir -p "$folder" || exit 1;
rm -f "$folder/.$name".??????;
if [ -e "$folder/$name" ]; then
  [ -f "$folder/$name" ] && fits "$folder/$name" || fail "Another file has this name there already, and it was not replaced.";
else
  new=$(mktemp "$folder/.$name.XXXXXX") && [ -f "$new" ] || fail "The temporary file could not be made.";
  cat > "$new" || fail "The copy could not be written.";
  fits "$new" || fail "The copy arrived incomplete or changed, so it was not kept.";
  sync "$new" || fail "The copy could not be saved to disk, so it was not kept.";
fi;
side=$(mktemp "$folder/.$name.XXXXXX") && [ -f "$side" ] || fail "The temporary file could not be made.";
echo "$hash  $name" > "$side" && sync "$side" && mv -f "$side" "$folder/$name.sha256" || fail "The .sha256 file could not be written.";
[ -z "$new" ] || mv -f "$new" "$folder/$name" || fail "The copy could not be moved into place.";
sync "$folder" || fail "The copy is in place, but that could not be saved to disk."
'@
        list = @'
[ -e "$folder" ] || exit 0;
[ -d "$folder" ] && [ -r "$folder" ] && [ -x "$folder" ] || fail "The backup folder cannot be read.";
for file in "$folder"/strongbox-*.age "$folder"/vaultwarden-*.tar.age "$folder"/syncdb-*.tar.age; do
  [ ! -f "$file" ] || echo "${file##*/}";
done
'@
        get  = @'
sum=$(sha256sum < "$folder/$name") || fail "The backup cannot be read.";
echo "strongbox-file ${sum%% *}";
cat "$folder/$name" || fail "The backup cannot be read."
'@
    }.GetEnumerator()) {
    $script:StrongboxPlaceScripts[$entry.Key] = @'
umask 077;
fail() { echo "$1" >&2; exit 1; };
cd || exit 1;
case "$1" in /*) folder=$1;; *) folder=./$1;; esac;
name=$2; hash=$3;
'@, $entry.Value -join "`n" -split '\r?\n\s*' -join ' '
}

function Invoke-StrongboxPlaceScript {
    # Returns what the script printed on the host, as bytes, or throws.
    param(
        [Parameter(Mandatory)] [object] $Place,
        [Parameter(Mandatory)] [ValidateSet('put', 'list', 'get')] [string] $Script,
        [string] $Name,
        [string] $Hash,
        [byte[]] $InputBytes
    )
    $values = @($Place.folder, $Name, $Hash | ForEach-Object { "'$($_.Replace("'", "'\''"))'" }) -join ' '
    # ServerAliveInterval ends a call whose connection died; without it the call would wait on.
    $arguments = '-T', '-o', 'ServerAliveInterval=15', $Place.target, "sh -c '$($script:StrongboxPlaceScripts[$Script])' strongbox $values"
    $result = Invoke-StrongboxTool -Tool ssh -Arguments $arguments -InputBytes $InputBytes -InputIsEncrypted -Environment @{ LD_LIBRARY_PATH = $null }
    if ($result.ExitCode -ne 0) {
        throw (New-StrongboxError -Id 'StrongboxPlaceFailed' -Category ConnectionError -Message "$(Get-StrongboxPlaceLabel $Place) did not do what was asked: ssh ended with exit code $($result.ExitCode). $($result.ErrorText)".Trim())
    }
    , $result.Output
}

function Copy-StrongboxToRclone {
    param([object] $Place, [string] $Path, [string] $Name, [string] $Hash)
    $label = Get-StrongboxPlaceLabel $Place
    $there = @([System.Text.Encoding]::UTF8.GetString((Get-StrongboxRcloneList -Place $Place)).Split("`n").Trim())
    # What a killed copy of this file left.
    foreach ($left in $there -cmatch "\A\.$([regex]::Escape($Name))\.[0-9a-f]{32}\.part\z") {
        $null = Invoke-StrongboxRclone -Place $Place -Arguments 'deletefile', (Get-StrongboxRclonePath $Place $left)
    }

    $isThere = $there -ccontains $Name
    $checked = $isThere ? $Name : ".$Name.$([guid]::NewGuid().ToString('N')).part"
    $isPart = $false
    try {
        if (-not $isThere) {
            $isPart = $true
            $null = Invoke-StrongboxRclone -Place $Place -Arguments 'copyto', $Path, (Get-StrongboxRclonePath $Place $checked)
        }
        # --download hashes the bytes that come back and not what the remote says about them.
        $answer = (Invoke-StrongboxRclone -Place $Place -Arguments 'hashsum', 'sha256', '--download', (Get-StrongboxRclonePath $Place $checked)).Output
        if (-not [System.Text.Encoding]::UTF8.GetString($answer).StartsWith("$Hash ", [StringComparison]::Ordinal)) {
            if ($isThere) { throw (New-StrongboxError -Id 'StrongboxPlaceFailed' -Category ResourceExists -Message "Another file has the name '$Name' at $label already, and it was not replaced.") }
            throw (New-StrongboxError -Id 'StrongboxPlaceFailed' -Category InvalidData -Message "The copy of '$Name' arrived at $label incomplete or changed, so it was not kept.")
        }
        # The .sha256 file comes first, so a copy with its name always has one.
        $null = Invoke-StrongboxRclone -Place $Place -Arguments 'rcat', (Get-StrongboxRclonePath $Place "$Name.sha256") -InputBytes ([System.Text.Encoding]::ASCII.GetBytes("$Hash  $Name`n"))
        if (-not $isThere) {
            $null = Invoke-StrongboxRclone -Place $Place -Arguments 'moveto', (Get-StrongboxRclonePath $Place $checked), (Get-StrongboxRclonePath $Place $Name)
            $isPart = $false
        }
    } catch {
        if ($isPart -and $_.FullyQualifiedErrorId -notlike 'StrongboxSignInExpired*') {
            # The first error is the one to report, and the next copy of this file removes what stays.
            try { $null = Invoke-StrongboxRclone -Place $Place -Arguments 'deletefile', (Get-StrongboxRclonePath $Place $checked) } catch { }
        }
        throw
    }
}

function Get-StrongboxRclonePath {
    param([object] $Place, [string] $Name)
    "$($Place.target):$($Place.folder.TrimEnd('/'))/$Name"
}

function Get-StrongboxRcloneList {
    # Returns the names of all files in the folder, as bytes with one name to a line.
    param([object] $Place)
    # rclone ends with 3 when the folder is not there.
    , (Invoke-StrongboxRclone -Place $Place -Arguments 'lsf', '--files-only', (Get-StrongboxRclonePath $Place '') -Accept 0, 3).Output
}

function Invoke-StrongboxRclone {
    <#
    .SYNOPSIS
        Runs rclone with the settings of this device and returns what Invoke-StrongboxTool returns.
    .DESCRIPTION
        The settings are in a private file during the call only. A token that rclone refreshes is
        dropped with that file: Google's lasting sign-in stays the same, and saving the file could
        undo settings that were given meanwhile.
    #>
    param(
        [Parameter(Mandatory)] [object] $Place,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [byte[]] $InputBytes,
        [int[]] $Accept = 0
    )
    $label = Get-StrongboxPlaceLabel $Place
    $settings = Read-StrongboxLocalSecret -Name 'rclone-config'
    if (-not $settings) {
        throw (New-StrongboxError -Id 'StrongboxPlaceRefused' -Category ResourceUnavailable -Message "$label cannot be used: this device has no settings for rclone. Set-StrongboxBackupPlace saves them.")
    }

    # Any RCLONE_ variable could name other settings or a log file.
    $variables = [hashtable]::new([StringComparer]::Ordinal)
    $variables['LD_LIBRARY_PATH'] = $null
    foreach ($name in [Environment]::GetEnvironmentVariables().get_Keys()) {
        if ($name -like 'RCLONE_*') { $variables[$name] = $null }
    }

    $folder = New-StrongboxRunFolder
    $after = ''
    try {
        $file = Join-Path $folder 'rclone.conf'
        Write-StrongboxPrivateFile -Path $file -Bytes $settings
        $result = Invoke-StrongboxTool -Tool rclone -Arguments (@('--config', $file, '--ask-password=false') + $Arguments) -InputBytes $InputBytes -Environment $variables
        # Without the file there is only no new token to mask.
        try { $after = [System.IO.File]::ReadAllText($file) } catch { }
    } finally {
        Remove-StrongboxRunFolder -Path $folder
    }

    if ($result.ExitCode -in $Accept) { return $result }
    if ($result.ErrorText -match 'rclone config reconnect|invalid_grant') {
        throw (New-StrongboxError -Id 'StrongboxSignInExpired' -Category AuthenticationError -Message "$label cannot be used: sign in to Google Drive again, and give the new settings of rclone to Set-StrongboxBackupPlace.")
    }
    $why = Hide-StrongboxInput -Text $result.ErrorText -Pieces (Get-StrongboxRcloneSecret -Text ([System.Text.Encoding]::UTF8.GetString($settings)), $after)
    throw (New-StrongboxError -Id 'StrongboxPlaceFailed' -Category ConnectionError -Message "$label did not do what was asked: rclone ended with exit code $($result.ExitCode). $why".Trim())
}

function Get-StrongboxRcloneSecret {
    # Returns each value of the settings and each text inside a token. Under four characters they match ordinary text.
    param([AllowEmptyString()] [string[]] $Text)
    $found = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($line in $Text.Split("`n")) {
        if ($line -notmatch '\A\s*([^\s=#;\[][^=]*?)\s*=\s*(.{4,}?)\s*\z' -or $Matches[1] -in 'type', 'scope') { continue }
        $value = $Matches[2]
        $null = $found.Add($value)
        foreach ($part in [regex]::Matches($value, '"((?:[^"\\]|\\.){4,})"(?!\s*:)')) { $null = $found.Add($part.Groups[1].Value) }
    }
    , $found
}

function New-StrongboxRunFolder {
    # Returns a new private folder, on Linux in the run-time folder, which is memory, where there is one.
    $base = if (-not $IsWindows -and $env:XDG_RUNTIME_DIR -and [System.IO.Directory]::Exists($env:XDG_RUNTIME_DIR)) {
        $env:XDG_RUNTIME_DIR
    } else {
        Get-StrongboxLocalPath
    }
    # What a killed process left. Its number is in the name.
    foreach ($left in [System.IO.Directory]::GetDirectories($base, 'strongbox-rclone-*')) {
        if ([System.IO.Path]::GetFileName($left) -match '\Astrongbox-rclone-(\d{1,9})-' -and -not (Get-Process -Id $Matches[1] -ErrorAction Ignore)) {
            Remove-StrongboxRunFolder -Path $left
        }
    }
    $path = Join-Path $base "strongbox-rclone-$PID-$([guid]::NewGuid().ToString('N'))"
    $null = New-StrongboxPrivateFolder -Path $path
    $path
}

function Remove-StrongboxRunFolder {
    # rclone puts a new file and an old one beside its settings while it saves a token.
    param([Parameter(Mandatory)] [string] $Path)
    try {
        Invoke-StrongboxFileRetry -What "The folder '$Path', which holds the settings of rclone and must be removed," -Do {
            foreach ($file in [System.IO.Directory]::GetFiles($Path)) { [System.IO.File]::Delete($file) }
            [System.IO.Directory]::Delete($Path, $false)
        }
    } catch [System.IO.DirectoryNotFoundException] {
        # Another process removed it first.
        return
    }
}
