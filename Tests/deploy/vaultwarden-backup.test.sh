#!/usr/bin/env bash
# needs: pwsh
# Runs `backup.ps1` from a copied checkout with made-up logins, the real age and sqlite3, and an rclone
# that copies into folders. Also runs in the Git Bash of Windows. The job nix runs the real thing.
set -u
unset LD_LIBRARY_PATH LD_PRELOAD
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || exit 1
for program in age sqlite3 jq; do
    command -v "$program" >/dev/null || { echo "  $program is not here"; exit 1; }
done

windows=''
[[ $OSTYPE != msys* ]] || windows=1
work=$(mktemp -d) || exit 1
[ -z "$windows" ] || work=$(cygpath -m "$work")
running=()
clean_up() {
    rm -f "$work/held" "$work/saving"
    for pid in ${running[@]+"${running[@]}"}; do kill -KILL "$pid" 2>/dev/null; done
    wait 2>/dev/null
    rm -rf "${work:?}"
}
trap clean_up EXIT
mkdir -p "$work/tools" "$work/checkout/deploy/lapis"
cp -r "$repo/Strongbox" "$work/checkout/"
cp -r "$repo/deploy/lapis/shared" "$repo/deploy/lapis/vaultwarden" "$repo/deploy/lapis/flake.lock" "$work/checkout/deploy/lapis/"
script=$work/checkout/deploy/lapis/vaultwarden/backup.ps1
check=$work/checkout/deploy/lapis/vaultwarden/checks/backup
unit=$work/checkout/deploy/lapis/vaultwarden/units/backup-vaultwarden.service
settings=$work/checkout/deploy/lapis/vaultwarden/powershell.config.json
start=(pwsh -NoProfile -NonInteractive)
# On Windows the settings file of pwsh may be what lets it run scripts at all.
[ -n "$windows" ] || start+=(-SettingsFile "$settings")

# The real age. $work/age-mode changes what it does when it encrypts:
#   full  the disk is full after some bytes
#   cut   the file loses its second half
#   hold  it makes $work/held and waits until that is gone
cat >"$work/tools/age" <<STUB
#!/usr/bin/env bash
work='$work' real='$(command -v age)'
STUB
cat >>"$work/tools/age" <<'STUB'
printf '%s\n' "$*" >>"$work/age-arguments"
[ "$1" = -r ] || exec "$real" "$@"
plain=${!#}
echo "$plain" >"$work/plain-path"
new=$6
case "$(cat "$work/age-mode" 2>/dev/null)" in
    full)
        echo 'made-up first bytes' >"$new"
        echo 'age: error: write /made-up-path: no space left on device' >&2
        exit 1
        ;;
    cut)
        "$real" "$@" || exit
        truncate -s $(($(stat -c %s "$new") / 2)) "$new"
        ;;
    hold)
        echo 'made-up first bytes' >"$new"
        touch "$work/held"
        while [ -e "$work/held" ]; do sleep 0.1; done
        exit 1
        ;;
    *) exec "$real" "$@" ;;
esac
STUB
# Each remote is a folder. $work/mode-<remote> is `away`, `expired` or `hang`, which makes $work/held
# and waits until that is gone.
cat >"$work/tools/rclone" <<STUB
#!/usr/bin/env bash
work='$work'
STUB
cat >>"$work/tools/rclone" <<'STUB'
shift 3
command=$1
shift
paths=()
for argument in "$@"; do
    [[ $argument == *:* ]] || continue
    remote=${argument%%:*}
    paths+=("$work/places/$remote/${argument#*:}")
done
case "$(cat "$work/mode-$remote" 2>/dev/null)" in
    away) echo 'dial tcp: lookup made-up-host: no such host' >&2; exit 1 ;;
    expired) echo 'oauth2: invalid_grant for made-up-host' >&2; exit 1 ;;
    hang)
        touch "$work/held"
        while [ -e "$work/held" ]; do sleep 0.1; done
        exit 1
        ;;
esac
file=${paths[0]}
case "$command" in
    lsf) [ -d "$file" ] || exit 3; find "$file" -maxdepth 1 -type f -printf '%f\n' ;;
    rcat) mkdir -p "${file%/*}" && cat >"$file" ;;
    hashsum) sha256sum <"$file" ;;
    cat) cat "$file" ;;
    deletefile) rm "$file" ;;
    moveto) mv "$file" "${paths[1]}" ;;
    *) exit 9 ;;
esac
STUB
chmod +x "$work/tools/"* "$check"
if [ -n "$windows" ]; then
    for tool in age rclone; do
        printf '@"%s" "%%~dp0%s" %%*\r\n' "$(cygpath -w "$(command -v bash)")" "$tool" >"$work/tools/$tool.cmd"
    done
fi

# A folder of Strongbox with made-up keys, which every home folder starts from.
cat >"$work/setup.ps1" <<'PS'
param([string] $Checkout, [string] $Work)
$ErrorActionPreference = 'Stop'
$module = Import-Module "$Checkout/Strongbox/Strongbox.psd1" -PassThru -DisableNameChecking
& $module {
    param($Work)
    $save = {
        param($Name, $Text)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        # Whether this machine can seal is not the matter here.
        if ($IsWindows) { Save-StrongboxLocalSecret -Name $Name -Bytes $bytes }
        else { Write-StrongboxPrivateFile -Path (Get-StrongboxLocalPath -Item "local/$Name.plain") -Bytes $bytes }
    }
    if (-not $IsWindows) { New-StrongboxPrivateFolder -Path (Get-StrongboxLocalPath -Item 'local') }
    $recovery, $first, $other = 1..3 | ForEach-Object { New-StrongboxAgeKey }
    $plain = { param($Key) [System.Net.NetworkCredential]::new('', $Key.PrivateKey).Password }
    # The other check key is saved first and its file set aside.
    & $save 'backup-check-key' (& $plain $other)
    $file = [System.IO.Directory]::GetFiles((Get-StrongboxLocalPath -Item 'local'), 'backup-check-key.*')[0]
    [System.IO.File]::Move($file, "$Work/other-check-key")
    & $save 'backup-check-key' (& $plain $first)
    & $save 'rclone-config' "[made-up-one]`ntype = local`n[made-up-two]`ntype = local`n[made-up-far]`ntype = local`n"
    [System.IO.File]::WriteAllText("$Work/recovery-key", (& $plain $recovery) + "`n")
    [System.IO.File]::WriteAllText("$Work/check-key", (& $plain $first) + "`n")
    $null = Update-StrongboxBackupConfig -Edit {
        param($config)
        $config.recoveryPublicKey = $recovery.PublicKey
        $config.checkPublicKey = $first.PublicKey
        $config.places = @(
            [pscustomobject]@{ id = 'rclone-0000000a'; kind = 'rclone'; target = 'made-up-one'; folder = 'made-up-folder'; direction = 'send' }
            [pscustomobject]@{ id = 'rclone-0000000b'; kind = 'rclone'; target = 'made-up-two'; folder = 'made-up-folder'; direction = 'send' }
            [pscustomobject]@{ id = 'rclone-0000000c'; kind = 'rclone'; target = 'made-up-far'; folder = 'made-up-folder'; direction = 'fetch' }
        )
        $config
    }
} $Work
PS
mkdir "$work/template"
STRONGBOX_HOME=$work/template/strongbox pwsh -NoProfile -NonInteractive -File "$work/setup.ps1" "$work/checkout" "$work" ||
    { echo '  the made-up keys were not made'; exit 1; }

passed=0 failed=0
check() {
    if "${@:2}"; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "  not ok: $1"
        [ ! -e "$work/out" ] || sed 's/^/    /' "$work/out"
    fi
}
checker=$check
not() { ! "$@"; }
later() { [[ $1 > $2 ]]; }

sql() { sqlite3 -batch -cmd '.timeout 20000' "$data/db.sqlite3" "$1"; }
save_login() {
    sql "BEGIN IMMEDIATE; INSERT INTO ciphers VALUES ('$1', '2.bWFkZQ==|made-up'); UPDATE users SET saved = saved + 1; COMMIT"
}
fresh() {
    HOME=$(mktemp -d "$work/home.XXXXXX") || exit 1
    XDG_RUNTIME_DIR=$(mktemp -d "$work/run.XXXXXX") || exit 1
    STRONGBOX_HOME=$HOME/.strongbox
    export HOME XDG_RUNTIME_DIR STRONGBOX_HOME
    lanes=$HOME/.local/state/strongbox-lapis
    data=$HOME/.local/share/strongbox-lapis/vaultwarden
    backups=$STRONGBOX_HOME/backups
    state=$STRONGBOX_HOME/vaultwarden-backup-state.json
    in_memory=$XDG_RUNTIME_DIR/strongbox-vaultwarden-backup
    on_disk=$lanes/vaultwarden/backup-work
    rm -rf "${work:?}/places" "$work/"{age-mode,mode-made-up-one,mode-made-up-two,held,out,age-arguments,plain-path}
    cp -r "$work/template/strongbox" "$STRONGBOX_HOME"
    [ -n "$windows" ] || chmod 700 "$STRONGBOX_HOME"
    for lane in shared vaultwarden; do
        mkdir -p "$lanes/$lane/current/bin" "$lanes/$lane/current/share/strongbox-lapis"
        cp "$work/tools/"* "$lanes/$lane/current/bin/"
        echo "made-up-program-of-$lane 1.2.3" >"$lanes/$lane/current/share/strongbox-lapis/versions"
    done
    echo '{ "made-up": "lock of the device" }' >"$lanes/vaultwarden/flake.lock"
    mkdir -p "$HOME/.config/strongbox-lapis" "$data/attachments/login-1" "$data/sends/send-1" "$data/icon_cache"
    echo 'DOMAIN=https://vault.example' >"$HOME/.config/strongbox-lapis/config.env"
    sqlite3 -batch "$data/db.sqlite3" "PRAGMA journal_mode = WAL;
        CREATE TABLE users (uuid TEXT PRIMARY KEY, email TEXT, saved INTEGER);
        CREATE TABLE ciphers (uuid TEXT PRIMARY KEY, data TEXT);
        CREATE TABLE folders (uuid TEXT PRIMARY KEY, name TEXT);
        CREATE TABLE folders_ciphers (cipher_uuid TEXT, folder_uuid TEXT);
        CREATE TABLE attachments (id TEXT PRIMARY KEY, cipher_uuid TEXT, file_size INTEGER);
        CREATE TABLE sends (uuid TEXT PRIMARY KEY, data TEXT);
        CREATE TABLE twofactor (uuid TEXT PRIMARY KEY, data TEXT);
        CREATE TABLE devices (uuid TEXT PRIMARY KEY, updated_at TEXT);
        INSERT INTO users VALUES ('user-1', 'somebody@example.com', 0);
        INSERT INTO attachments VALUES ('file-1', 'login-1', 9);
        INSERT INTO devices VALUES ('device-1', '2026-01-01 00:00:00')" >/dev/null
    save_login login-1
    printf 'made-up-1' >"$data/attachments/login-1/file-1"
    printf 'made-up-2' >"$data/sends/send-1/file-2"
    printf 'made-up key' >"$data/rsa_key.pem"
    printf '{ "made-up": 1 }' >"$data/config.json"
    printf 'made-up icon' >"$data/icon_cache/example.com.png"
}
run() {
    "${start[@]}" -File "$script" >"$work/out" 2>&1
    code=$?
    cat "$work/out" >>"$work/all-output"
    cat "$state" >>"$work/all-output" 2>/dev/null
    return "$code"
}
fails() {
    run
    [ "$code" -eq 20 ] || { echo "  it ended with $code"; return 1; }
}
count() { find "${1:-$backups}" -maxdepth 1 -name 'vaultwarden-*.tar.age' 2>/dev/null | wc -l; }
says() { grep -qF -- "$1" "$work/out"; }
field() { jq -r ".$1" "$state" | tr -d '\r'; }
edit() { jq "$1" "$state" >"$work/edited" && cat "$work/edited" >"$state"; }
# <level> [text]
health() {
    local answer
    answer=$(bash "$checker")
    [[ $answer == "$1 "* && $answer == *"${2-}"* && $answer != *$'\n'* && ${#answer} -lt 200 ]] || { echo "  the check says: $answer"; return 1; }
}
nothing_plain() {
    [ ! -e "$in_memory" ] && [ ! -e "$on_disk" ] && [ -z "$(find "$STRONGBOX_HOME" -name '*.tmp')" ]
}
# <days or hours>, as in '1 day'
ago() { date -u -d "$1 ago" +%FT%T.0000000Z; }
open_backup() {
    rm -rf "${work:?}/opened"
    mkdir "$work/opened"
    age -d -i "$work/${2-recovery-key}" "$1" >"$work/opened.tar" && tar -xf "$work/opened.tar" -C "$work/opened" --force-local
}
newest() { find "$backups" -name 'vaultwarden-*.tar.age' | sort | tail -n 1; }
eventually() {
    for _ in $(seq 300); do
        "$@" && return
        sleep 0.1
    done
    return 1
}

# Before Jordan made the paper key.
fresh
echo '{ "format": 1, "recoveryPublicKey": null, "checkPublicKey": null, "places": [] }' >"$STRONGBOX_HOME/backup-config.json"
check "never backed up is bad" health bad 'never backed up'
mkdir -p "$in_memory" "$on_disk"
echo 'made-up' | tee "$in_memory/left" >"$on_disk/left"
check "without a recovery key it fails" fails
check "and says so" says 'no recovery key'
check "with one line" [ "$(wc -l <"$work/out")" -eq 1 ]
check "nothing plain is left, also not from before" nothing_plain
check "no backup is there" [ "$(count)" -eq 0 ]
check "age was not started" [ ! -e "$work/age-arguments" ]
check "the check says it" health bad 'no recovery key'
fresh
rm "$STRONGBOX_HOME/local/backup-check-key."*
check "without the check key it fails" fails
check "and says so" says 'no check key'
check "nothing plain is left" nothing_plain
check "the check says it" health bad 'no check key'

# While logins are being saved.
fresh
touch "$work/saving"
(
    number=100
    while [ -e "$work/saving" ]; do save_login "login-$((number += 1))"; done
) &
running+=("$!")
eventually [ "$(sql 'SELECT count(*) > 1 FROM ciphers')" = 1 ] || sleep 2
before=$(sql 'SELECT count(*) FROM ciphers')
check "a backup is made while logins are saved" run
after=$(sql 'SELECT count(*) FROM ciphers')
rm "$work/saving"
wait "${running[0]}"
check "logins were saved meanwhile: $before, $after" [ "$after" -gt "$before" ]
check "one file is there" [ "$(count)" -eq 1 ]
check "its name holds the time" grep -qE '/vaultwarden-[0-9]{8}T[0-9]{13}Z\.tar\.age$' <<<"$(newest)"
check "the paper key opens it" open_backup "$(newest)"
opened=$work/opened
check "the check key does too" open_backup "$(newest)" check-key
check "the database is whole" [ "$(sqlite3 "$opened/data/db.sqlite3" 'PRAGMA integrity_check' | tr -d '\r')" = ok ]
check "it is of one moment" [ "$(sqlite3 "$opened/data/db.sqlite3" 'SELECT saved - (SELECT count(*) FROM ciphers) FROM users' | tr -d '\r')" = 0 ]
for file in attachments/login-1/file-1 sends/send-1/file-2 rsa_key.pem config.json; do
    check "it holds $file" cmp -s "$data/$file" "$opened/data/$file"
done
check "no icons" [ ! -e "$opened/data/icon_cache" ]
check "the version of each program" grep -qF 'made-up-program-of-vaultwarden 1.2.3' "$opened/versions/vaultwarden"
check "of each lane" grep -qF 'made-up-program-of-shared 1.2.3' "$opened/versions/shared"
check "the lock of the device" cmp -s "$lanes/vaultwarden/flake.lock" "$opened/locks/vaultwarden.lock"
check "or that of the checkout" cmp -s "$repo/deploy/lapis/flake.lock" "$opened/locks/shared.lock"
check "config.env" cmp -s "$HOME/.config/strongbox-lapis/config.env" "$opened/config.env"
check "nothing plain is left" nothing_plain
check "the plain copy was in memory" grep -qF strongbox-vaultwarden-backup "$work/plain-path"
[ -n "$windows" ] || check "only this user can read it" [ "$(stat -c %a "$(newest)")" = 600 ]
name=$(basename "$(newest)")
hash=$(sha256sum <"$(newest)")
hash=${hash%% *}
check "the state names it" [ "$(field file)" = "$name" ]
check "with its hash" [ "$(field sha256)" = "$hash" ]
check "and no error" [ "$(field error)" = null ]
check "the state has the agreed fields" [ "$(field 'places | keys | join(",")')" = rclone-0000000a,rclone-0000000b ]
for place in one two; do
    folder=$work/places/made-up-$place/made-up-folder
    check "place $place has it" cmp -s "$(newest)" "$folder/$name"
    check "with its hash beside it" grep -qF "$hash" "$folder/$name.sha256"
done
check "a place for fetching got nothing" [ ! -e "$work/places/made-up-far" ]
check "no key is in an argument" not grep -q 'SECRET' "$work/age-arguments"
check "the check is good" health ok '2 places'

# Without a change.
check "a run after the changes" run
files=$(count)
newest=$(newest)
verified=$(field lastVerifiedAt) place_verified=$(field 'places["rclone-0000000b"].lastVerifiedAt')
sql "UPDATE devices SET updated_at = '2026-06-06 00:00:00'"
check "with only the time of a device changed it ends well" run
check "and makes no file" [ "$(count)" -eq "$files" ]
check "it moves the time" later "$(field lastVerifiedAt)" "$verified"
check "also of a place" later "$(field 'places["rclone-0000000b"].lastVerifiedAt')" "$place_verified"
check "nothing plain is left" nothing_plain
edit ".madeAt = \"$(ago '1 day')\""
check "the next day" run
check "it makes one" [ "$(count)" -eq $((files + 1)) ]
check "in the next hour" run
check "none" [ "$(count)" -eq $((files + 1)) ]
files=$(count)
for day in 1 2 3 4; do
    edit ".madeAt = \"$(ago '1 day')\""
    for _ in 1 2 3; do
        check "day $day without a change: it ends well" run
        check "day $day: the check is good" health ok
    done
    check "day $day: one file" [ "$(count)" -eq $((files + day)) ]
done
files=$(count)
changes() {
    check "$1: it ends well" run
    files=$((files + 1))
    check "$1: a new file" [ "$(count)" -eq "$files" ]
    check "$1: at each place" [ "$(count "$work/places/made-up-two/made-up-folder")" -eq "$files" ]
}
sql "UPDATE ciphers SET data = 'changed' WHERE uuid = 'login-1'"
changes 'a changed login'
check "with the change" open_backup "$(newest)"
check "in it" [ "$(sqlite3 "$work/opened/data/db.sqlite3" "SELECT data FROM ciphers WHERE uuid = 'login-1'" | tr -d '\r')" = changed ]
sql "INSERT INTO folders_ciphers VALUES ('login-1', 'folder-1')"
changes 'a login in another folder'
sql "INSERT INTO twofactor VALUES ('two-1', 'made-up')"
changes 'a second factor'
printf 'made-up upload' >"$data/attachments/login-1/file-3"
changes 'an upload that ends after its row was saved'
rm "$data/attachments/login-1/file-1"
changes 'an attachment without its file'
check "which it says" says 'no file for 1 of its attachments'
printf 'made-up kez' >"$data/rsa_key.pem"
changes 'a key of the same size'
printf '{ "made-up": 2 }' >"$data/config.json"
changes 'settings of the same size'
last=$(newest)
printf 'x' >>"$last"
changes 'a damaged last file'
check "which it names" says "damaged on this device: $(basename "$last")"

# Each failure once.
good=$(newest)
hash=$(sha256sum "$good")
verified=$(field lastVerifiedAt)
number=0
# <name> <text>
breaks() {
    sql "UPDATE ciphers SET data = 'changed $((number += 1))' WHERE uuid = 'login-1'"
    check "$1: it fails" fails
    check "$1: it says why" says "$2"
    check "$1: no file" [ "$(count)" -eq "$files" ]
    check "$1: nothing is left" nothing_plain
    check "$1: the last good file stays" [ "$(sha256sum "$good")" = "$hash" ]
    check "$1: it stays confirmed as of then" [ "$(field lastVerifiedAt)" = "$verified" ]
    check "$1: the check is bad" health bad "$2"
}
echo full >"$work/age-mode"
breaks 'a full disk' 'no space left'
echo cut >"$work/age-mode"
breaks 'a cut file' 'does not open'
rm "$work/age-mode"
saved=$(ls "$STRONGBOX_HOME/local/backup-check-key."*)
mv "$saved" "$work/right-check-key"
cp "$work/other-check-key" "$saved"
breaks 'a wrong key' 'does not open with the check key'
mv "$work/right-check-key" "$saved"
sql 'ALTER TABLE sends RENAME TO made_up'
breaks 'an unknown database' 'other tables'
sql 'ALTER TABLE made_up RENAME TO sends'
mv "$data" "$data.away"
check "no database: it fails" fails
check "and says why" says 'no database'
check "it makes none" [ ! -e "$data" ]
mv "$data.away" "$data"
changes 'after the failures'
check "the check is good again" health ok

# Places.
one=$work/places/made-up-one/made-up-folder two=$work/places/made-up-two/made-up-folder
echo away >"$work/mode-made-up-one"
verified=$(field 'places["rclone-0000000a"].lastVerifiedAt')
for try in 1 2; do
    sql "UPDATE ciphers SET data = 'away $try' WHERE uuid = 'login-1'"
    check "a place is away: it fails" fails
done
files=$((files + 2))
check "the files are made" [ "$(count)" -eq "$files" ]
check "the other place has them" [ "$(count "$two")" -eq "$files" ]
check "that place has not" [ "$(count "$one")" -eq $((files - 2)) ]
check "the run itself has no error" [ "$(field error)" = null ]
check "the time of the place stays" [ "$(field 'places["rclone-0000000a"].lastVerifiedAt')" = "$verified" ]
check "the check names the place" health bad rclone-0000000a
check "and not the other" not health bad rclone-0000000b
echo expired >"$work/mode-made-up-one"
check "a sign-in that ended: it fails" fails
check "the check says what to do" health bad 'sign in to Google Drive again'
rm "$work/mode-made-up-one"
check "the place is back" run
check "without a new file" [ "$(count)" -eq "$files" ]
check "it has every file" [ "$(count "$one")" -eq "$files" ]
check "the check is good" health ok
newest=$(newest)
printf 'x' >>"$two/$(basename "$newest")"
check "a copy changed at a place: it fails" fails
check "the check is bad" health bad 'not the file that was sent'
cp "$newest" "$two/"
touch "$two/vaultwarden-29990101T0000000000000Z.tar.age"
check "a later file at a place: it fails" fails
check "the check is bad" health bad 'later time'
rm "$two/vaultwarden-29990101T0000000000000Z.tar.age"
jq '.places = []' "$STRONGBOX_HOME/backup-config.json" >"$work/edited"
cat "$work/edited" >"$STRONGBOX_HOME/backup-config.json"
check "no place at all: it fails" fails
check "the check is bad" health bad 'no place'

# Files damaged here while a place was away.
fresh
check "a first run" run
echo away >"$work/mode-made-up-one"
missed=()
for try in 1 2 3; do
    sql "UPDATE ciphers SET data = 'away $try' WHERE uuid = 'login-1'"
    check "the place is away: it fails" fails
    missed+=("$(newest)")
done
rm "$work/mode-made-up-one"
one=$work/places/made-up-one/made-up-folder
damaged=$(basename "${missed[0]}")
printf 'x' >>"${missed[0]}"
hash=$(sha256sum "${missed[0]}")
check "with a damaged older file it fails" fails
check "the place does not get it" [ ! -e "$one/$damaged" ]
check "but the others" cmp -s "${missed[1]}" "$one/$(basename "${missed[1]}")"
check "also the newest" cmp -s "${missed[2]}" "$one/$(basename "${missed[2]}")"
check "the check names it" health bad "$damaged"
check "it stays as it is" [ "$(sha256sum "${missed[0]}")" = "$hash" ]
rm "$one/$(basename "${missed[1]}")"
rm "${missed[1]}.sha256"
check "a file without its hash: it fails" fails
check "it is not sent either" [ ! -e "$one/$(basename "${missed[1]}")" ]
check "the check counts both" health bad 'and 1 more'
rm "${missed[0]}" "${missed[1]}"
check "without them the run ends well" run
check "as the check says" health ok

# A failed run never leaves the good verdict of the last one.
fresh
check "a good run" run
check "is good" health ok
sql "UPDATE ciphers SET data = 'changed' WHERE uuid = 'login-1'"
echo full >"$work/age-mode"
mkdir "$state.tmp"
check "a failure that cannot be saved: it fails" fails
check "and says so" says 'the state file cannot be written'
check "the check is bad" health bad 'broke off'
rmdir "$state.tmp"
rm "$work/age-mode"
good_again() {
    check "$1: the next run ends well" run
    check "$1: the check is good again" health ok
}
good_again 'after it'
mv "$lanes/shared/current" "$lanes/shared/away"
check "no programs: it fails" fails
check "the check says it" health bad 'the programs are not here'
mv "$lanes/shared/away" "$lanes/shared/current"
good_again 'with the programs'
manifest=$work/checkout/Strongbox/Strongbox.psd1
mv "$manifest" "$manifest.away"
check "no module: it fails" fails
check "and says so" says 'loading the module failed'
check "the check is bad" health bad 'broke off'
mv "$manifest.away" "$manifest"
files=$(count)
good_again 'with the module'
check "it knows the last file, and makes no other" [ "$(count)" -eq "$files" ]
rm "$lanes/vaultwarden/backup.lock"
mkdir "$lanes/vaultwarden/backup.lock"
check "a lock that cannot be opened: it fails at once" fails
check "the check is bad" health bad 'broke off'
rmdir "$lanes/vaultwarden/backup.lock"
good_again 'with the lock'
if [ -z "$windows" ]; then
    # The size alone counts: the file takes up no space. Three times the size fits, and little more.
    free=$(df --output=avail -B1 "$data" | tail -n 1)
    truncate -s $(((free - 50000000) / 3)) "$data/attachments/login-1/large"
    check "a disk that a backup would fill: it fails" fails
    check "and says why" says 'too little free space'
    rm "$data/attachments/login-1/large"
    good_again 'with enough space'
fi

# What systemd runs after a run, with its two ways to write a dollar sign made one.
after_run() {
    EXIT_CODE=$1 EXIT_STATUS=$2 sh -c "$(sed -n "s/^ExecStopPost=-sh -c '\(.*\)'\$/\1/p" "$unit" | sed "s/\\\$\\\$/\$/g; s|%h|$HOME|g")"
}
check "the unit starts this script with these settings" \
    grep -q '^ExecStart=.* -SettingsFile "%Y/\.\./powershell\.config\.json" -File "%Y/\.\./backup\.ps1"$' "$unit"
if [ -z "$windows" ]; then
    # Only the pwsh of Linux has this log.
    level=$("${start[@]}" -Command '
        $config = [psobject].Assembly.GetType("System.Management.Automation.Configuration.PowerShellConfig")
        $instance = $config.GetField("Instance", [System.Reflection.BindingFlags]"Static, NonPublic").GetValue($null)
        "$($config.GetMethod("GetLogLevel", [System.Reflection.BindingFlags]"Instance, NonPublic").Invoke($instance, $null))"')
    check "with them pwsh writes no errors to the journal: $level" [ "$level" = LogAlways ]
fi
after_run exited 0
check "a run that ended well keeps its state" health ok
after_run exited 20
check "one that failed and said so too" health ok

# A script that pwsh cannot read, as after a merge that left its marks.
files=$(count)
whole=$script
script=${script%/*}/unreadable.ps1
{ echo '<<<<<<< HEAD'; cat "$whole"; } >"$script"
run
script=$whole
check "pwsh ends with a code of its own: $code" [ "$code" -ne 0 -a "$code" -ne 20 ]
check "until then the check is good" health ok
after_run exited "$code"
check "then it is bad" health bad 'broke off'
good_again 'with the right script'
check "it says where it knows the last file from" says 'known from vaultwarden-backup-state.json.broke-off'
check "it makes no other" [ "$(count)" -eq "$files" ]
check "nothing is set aside any more" [ ! -e "$state.broke-off" ]
good_again 'once more'
check "it does not say it again" not says 'broke off'

# Runs that are ended while a place hangs. The state does not know the place yet.
hung() {
    "${start[@]}" -File "$script" >"$work/out" 2>&1 &
    pid=$!
    running+=("$pid")
    check "$1: it hangs at the place" eventually [ -e "$work/held" ]
    check "$1: the check names the place meanwhile" health bad "$2"
    kill -KILL "$pid"
    wait "$pid" 2>/dev/null
    rm "$work/held"
    after_run killed TERM
    check "$1: then the check is bad" health bad 'broke off'
    check "$1: one new file in all" [ "$(count)" -eq $((files + 1)) ]
    [ -z "$windows" ] || sleep 2
}
sql "UPDATE ciphers SET data = 'changed for a slow place' WHERE uuid = 'login-1'"
edit 'del(.places["rclone-0000000a"])'
echo hang >"$work/mode-made-up-one"
hung 'a new place' 'rclone-0000000a was never confirmed'
hung 'again' 'rclone-0000000a: not reached since a run that broke off'
rm "$work/mode-made-up-one"
good_again 'the place answers'
check "still one new file" [ "$(count)" -eq $((files + 1)) ]

# One that waits for the lock too long, and the kill of the one that holds it.
sed 's/^\$lockSeconds = 600 /$lockSeconds = 1 /' "$script" >"${script%/*}/impatient.ps1"
sql "UPDATE ciphers SET data = 'changed again' WHERE uuid = 'login-1'"
echo hold >"$work/age-mode"
"${start[@]}" -File "$script" >"$work/out-2" 2>&1 &
holder=$!
running+=("$holder")
check "a run holds the lock" eventually [ -e "$work/held" ]
check "the check is not bad meanwhile" health ok
patient=$script
script=${script%/*}/impatient.ps1
check "another that waits too long fails" fails
script=$patient
check "and says why" says 'another backup did not end'
check "it leaves the verdict to the first" health ok
if [ -z "$windows" ]; then
    # Git Bash has no flock.
    after_run killed TERM
    check "so does one that is stopped while it waits" health ok
fi
kill -KILL "$holder"
wait "$holder" 2>/dev/null
rm "$work/held" "$work/age-mode"
after_run killed KILL
check "after the kill the check is bad" health bad 'broke off'
[ -z "$windows" ] || sleep 2
good_again 'after the kill'
after_run exited 203
check "a pwsh that does not start is bad too" health bad 'broke off'

# Two at once.
fresh
"${start[@]}" -File "$script" >"$work/out-2" 2>&1 &
second=$!
running+=("$second")
check "one of two at once ends well" run
check "the other too" wait "$second"
check "they make one file" [ "$(count)" -eq 1 ]
check "nothing plain is left" nothing_plain

# A killed run, with the plain copy in memory, and one too large for that.
killed() {
    echo hold >"$work/age-mode"
    "${start[@]}" -File "$script" >"$work/out" 2>&1 &
    pid=$!
    running+=("$pid")
    check "$1: it runs" eventually [ -e "$work/held" ]
    kill -KILL "$pid"
    wait "$pid" 2>/dev/null
    rm "$work/held" "$work/age-mode"
    check "$1: plain copies are left" [ -n "$(find "$2" -name '*.tar' 2>/dev/null)" ]
    # What Windows holds open for a moment.
    [ -z "$windows" ] || sleep 2
    check "$1: the next run ends well" run
    check "$1: nothing plain is left" nothing_plain
}
fresh
killed 'killed' "$in_memory"
head -c 70M /dev/zero >"$data/attachments/login-1/file-1"
killed 'killed with large files' "$on_disk"
check "the large file is in the backup" open_backup "$(newest)"
check "as it was" cmp -s "$data/attachments/login-1/file-1" "$work/opened/data/attachments/login-1/file-1"
rm -rf "${work:?}/opened" "$work/opened.tar" "$data/attachments/login-1/file-1"

# The check.
fresh
check "a first run" run
check "is good" health ok
edit ".madeAt = \"$(ago '4 days')\" | .lastVerifiedAt = \"$(ago '25 hours')\" | .places[].lastVerifiedAt = \"$(ago '25 hours')\""
check "25 hours are good, whatever the age of the file" health ok
edit ".places[\"rclone-0000000b\"].lastVerifiedAt = \"$(ago '27 hours')\""
check "27 hours at a place are bad" health bad 'rclone-0000000b was last confirmed 27 hours ago'
edit ".lastVerifiedAt = \"$(ago '27 hours')\""
check "27 hours here are bad" health bad 'the backup was last confirmed 27 hours ago'
edit ".lastVerifiedAt = \"2999-01-01T00:00:00.0000000Z\""
check "a time in the future is bad" health bad 'in the future'
edit '.lastVerifiedAt = null'
check "no time is bad" health bad 'never confirmed'
check "a run makes it good again" run
check "as the check says" health ok
edit '.places = { "made-up-host": { "file": null, "lastVerifiedAt": null, "error": "made up" } }'
check "an unknown id is bad" health bad 'one of the places'
check "and is not shown" not health bad 'made-up-host'
head -c 200 "$state" >"$work/edited"
cat "$work/edited" >"$state"
check "a cut state file is bad" health bad 'damaged'
check "a run makes a new one" run
check "as the check says" health ok
rm -r "$lanes/vaultwarden/current"
check "without Vaultwarden it is no alarm" health note

# What was printed and kept.
for secret in example.com vault.example made-up-one made-up-two made-up-folder made-up-host "$HOME" bWFkZ login-1 SECRET; do
    check "no output and no state holds $secret" not grep -qF -- "$secret" "$work/all-output"
done

echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
