#!/usr/bin/env bash
# Runs `restore` from a copied checkout with made-up backups and keys, typed at a real terminal of its
# own. Where age or sqlite3 is missing a stand-in does its work. The job nix runs the real thing, with
# a backup of the real server.
set -u
unset LD_LIBRARY_PATH LD_PRELOAD STRONGBOX_HOME
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1
command -v python3 >/dev/null || { echo '  python3 is not here'; exit 1; }

work=$(mktemp -d) || exit 1
running=()
clean_up() {
    rm -f "$work/held"
    for pid in ${running[@]+"${running[@]}"}; do kill -KILL "$pid" 2>/dev/null; done
    wait 2>/dev/null
    rm -rf "${work:?}"
}
trap clean_up EXIT
mkdir -p "$work/tools" "$work/nix/age/bin" "$work/nix/sqlite/bin" "$work/checkout/deploy" "$work/tmp" "$work/builds" "$work/revisions"
export WORK=$work TMPDIR=$work/tmp
cp -r "$here/../../deploy/lapis" "$work/checkout/deploy/"
lapis=$work/checkout/deploy/lapis
restore=$lapis/vaultwarden/restore

age=$(command -v age) && echo '  age: the real one' || {
    echo '  age: a stand-in, because it is not here'
    age=$here/age-stand-in.py
}
sqlite=$(command -v sqlite3) && echo '  sqlite3: the real one' || {
    echo '  sqlite3: a stand-in, because it is not here'
    sqlite=$here/sqlite3-stand-in.py
}
# Starts either kind. A stand-in is a file for python3.
program() { if [[ $1 == *.py ]]; then printf 'python3 %q' "$1"; else printf %q "$1"; fi; }

# Keeps what could show the key, and does what $work/mode says:
#   full  the disk is full after some bytes
#   hold  it opens the backup, makes $work/held and waits until that is gone
cat >"$work/tools/age" <<STUB
#!/usr/bin/env bash
real() { $(program "$age") "\$@"; }
STUB
cat >>"$work/tools/age" <<'STUB'
[ "$1" = -d ] || { real "$@"; exit; }
for process in /proc/[0-9]*; do
    tr '\0' ' ' <"$process/cmdline"
    echo
    tr '\0' '\n' <"$process/environ"
done >>"$WORK/processes" 2>/dev/null
case "$(cat "$WORK/mode" 2>/dev/null)" in
    full)
        echo 'made-up first bytes' >"$5"
        echo 'age: error: write /made-up-path: no space left on device' >&2
        exit 1
        ;;
    hold)
        real "$@" || exit
        echo "$PPID" >"$WORK/restore-pid"
        touch "$WORK/held"
        while [ -e "$WORK/held" ]; do sleep 0.1; done
        ;;
    *) real "$@" ;;
esac
STUB
printf '#!/usr/bin/env bash\nexec %s "$@"\n' "$(program "$sqlite")" >"$work/tools/sqlite3"
# $work/unit-state is what systemd says about Vaultwarden. An empty file stands for no answer.
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
[ "$*" != '--user is-active vaultwarden.service' ] || { cat "$WORK/unit-state"; exit; }
echo inactive
STUB
cat >"$work/tools/systemd-creds" <<'STUB'
#!/usr/bin/env bash
[ -e "$WORK/cannot-seal" ] || echo '     --user   Select user-scoped credential encryption'
STUB
# <lock file> <lane> Prints <lane>-<revision>, as write_lock was told.
revision_in() {
    local rev
    while read -r rev; do
        grep -s "^$2-" "$WORK/revisions/$rev"
    done < <(sed -n 's/.*"rev": "\([0-9a-f]*\)".*/\1/p' "$1" 2>/dev/null)
}
# Builds nothing. The versions of a set are the file in $work/builds that is named like the revision.
{
    echo '#!/usr/bin/env bash'
    declare -f revision_in
} >"$work/tools/nix"
cat >>"$work/tools/nix" <<'STUB'
printf '%s\n' "$*" >>"$WORK/nix-arguments"
case "$*" in
    *' build '*'nixpkgs-shared#age nixpkgs-shared#sqlite^bin') printf '%s\n' "$WORK/nix/age" "$WORK/nix/sqlite" ;;
    *' eval '*)
        [ ! -e "$WORK/offline" ] || exit 1
        flake=${!#}
        flake=${flake#path:}
        [ -f "${flake%%#*}/flake.nix" ] || exit 1
        lane=${flake#*#}
        lane=${lane%.versions}
        cat "$WORK/builds/$(revision_in "${flake%%#*}/flake.lock" "$lane")"
        ;;
    *) exit 1 ;;
esac
STUB
# $work/mv-kills is a part of the last argument at which the restore is killed, $work/mv-fails one at
# which the move fails. With $work/mv-fails-back the old data cannot be moved back either.
cat >"$work/tools/mv" <<STUB
#!/usr/bin/env bash
real=$(command -v mv)
STUB
cat >>"$work/tools/mv" <<'STUB'
matches() { [ -s "$WORK/$1" ] && [[ ${!#} == *"$(cat "$WORK/$1")" ]]; }
if matches mv-kills "$@"; then kill -KILL "$PPID"; exit 1; fi
if matches mv-fails "$@" && [[ $* == *strongbox-restore* ]]; then exit 1; fi
if matches mv-fails "$@" && [ -e "$WORK/mv-fails-back" ] && [[ $* == *before-restore* ]]; then exit 1; fi
exec "$real" "$@"
STUB
# It runs while the key is typed.
cat >"$work/tools/stty" <<STUB
#!/usr/bin/env bash
env >>"\$WORK/processes"
exec $(command -v stty) "\$@"
STUB
chmod +x "$work/tools/"*
cp "$work/tools/age" "$work/nix/age/bin/"
cp "$work/tools/sqlite3" "$work/nix/sqlite/bin/"
export PATH=$work/tools:$PATH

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
not() { ! "$@"; }
eventually() {
    for _ in $(seq 200); do
        "$@" && return
        sleep 0.1
    done
    return 1
}

# Made-up keys. The checksum is worked out here a second time, on its own. The first key has a 0 and
# an L, which are easily written as O and 1.
python3 - "$work" <<'PY' || exit 1
import os, sys
LETTERS = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
def polymod(values):
    check = 1
    for value in values:
        top = check >> 25
        check = (check & 0x1FFFFFF) << 5 ^ value
        for i, factor in enumerate((0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3)):
            check ^= factor if top >> i & 1 else 0
    return check
def key():
    name = "age-secret-key-"
    number = int.from_bytes(os.urandom(32), "big") << 4
    data = [number >> 5 * i & 31 for i in reversed(range(52))]
    head = [ord(c) >> 5 for c in name] + [0] + [ord(c) & 31 for c in name]
    check = polymod(head + data + [0] * 6) ^ 1
    return (name + "1" + "".join(LETTERS[v] for v in data + [check >> 5 * (5 - i) & 31 for i in range(6)])).upper()
first = key()
while "0" not in first[16:] or "L" not in first[16:]:
    first = key()
for name, text in (("key", first), ("other-key", key())):
    with open(f"{sys.argv[1]}/{name}", "w") as file:
        file.write(text + "\n")
PY
key=$(cat "$work/key")
if [[ $age == *.py ]]; then
    recipient=$(python3 "$age" recipient <"$work/key")
else
    recipient=$(age-keygen -y "$work/key") || exit 1
fi
groups() { fold -w 4 | paste -sd ' ' -; }
{
    groups <"$work/key"
    echo yes
} >"$work/typed"
groups <"$work/other-key" >"$work/typed-other"

# <file> <time> <revision> Writes a lock file as Nix does. $work/revisions says which <lane>-<revision>
# stands behind each hash in it.
write_lock() {
    python3 - "$@" <<'PY'
import hashlib, json, os, sys
file, time, revision = sys.argv[1:]
nodes = {}
for lane in ("shared", "strongbox", "vaultwarden"):
    rev = hashlib.sha1(f"{lane}-{revision}".encode()).hexdigest()
    with open(f"{os.environ['WORK']}/revisions/{rev}", "w") as new:
        new.write(f"{lane}-{revision}\n")
    source = {"owner": "NixOS", "repo": "nixpkgs", "type": "github"}
    nodes[f"nixpkgs-{lane}"] = {
        "locked": {"lastModified": int(time), "narHash": "sha256-bWFkZSB1cA/+=", "rev": rev, **source},
        "original": {"ref": "nixos-unstable", **source},
    }
nodes["root"] = {"inputs": {name: name for name in nodes}}
with open(file, "w") as new:
    json.dump({"nodes": nodes, "root": "root", "version": 7}, new, indent=2)
PY
}
# What `nix eval` says about each revision.
for lane in shared strongbox vaultwarden; do
    printf '%s 1.38.0\nmade-up-tool 2.10\n' "$lane" >"$work/builds/$lane-backup"
    printf '%s 1.37.2\nmade-up-tool 2.9\n' "$lane" >"$work/builds/$lane-older"
    printf '%s 1.39.0\nmade-up-tool 2.11\n' "$lane" >"$work/builds/$lane-newer"
    printf '%s 1.39.0\nmade-up-tool 2.9\n' "$lane" >"$work/builds/$lane-mixed"
done

# Makes $work/copy, what backup.ps1 puts into its tar.
make_copy() {
    rm -rf "${work:?}/copy"
    mkdir -p "$work/copy/data/attachments/login-1" "$work/copy/data/sends/send-1" "$work/copy/versions" "$work/copy/locks"
    "$work/tools/sqlite3" -batch "$work/copy/data/db.sqlite3" "PRAGMA journal_mode = WAL;
        CREATE TABLE users (uuid TEXT PRIMARY KEY, email TEXT);
        CREATE TABLE ciphers (uuid TEXT PRIMARY KEY, data TEXT, updated_at DATETIME);
        CREATE TABLE attachments (id TEXT PRIMARY KEY, cipher_uuid TEXT);
        INSERT INTO users VALUES ('user-1', 'somebody@mail.example');
        INSERT INTO ciphers VALUES ('login-1', 'made-up', '2026-01-02 03:04:05.678'),
            ('login-2', 'made-up', '2025-01-02 03:04:05.678'), ('login-3', 'made-up', '2024-01-02 03:04:05.678');
        INSERT INTO attachments VALUES ('file-1', 'login-1'), ('file-2', 'login-2')" >/dev/null || exit 1
    printf 'made-up-1' >"$work/copy/data/attachments/login-1/file-1"
    head -c 200000 /dev/urandom >"$work/copy/data/sends/send-1/file-2"
    printf 'made-up key' >"$work/copy/data/rsa_key.pem"
    chmod 777 "$work/copy/data/rsa_key.pem"
    for lane in shared strongbox vaultwarden; do
        cp "$work/builds/$lane-backup" "$work/copy/versions/$lane"
        write_lock "$work/copy/locks/$lane.lock" 2000 backup
    done
    printf 'DOMAIN=https://vault.example\nSYNC_DOMAIN=none\n' >"$work/copy/config.env"
}
encrypt() { "$work/tools/age" -r "$recipient" -o "$2" "$1" 2>/dev/null || { echo '  no backup was made'; exit 1; }; }
# <file> [option of tar]... As .NET writes it: names without ./ and in the PAX format.
pack() {
    rm -f "$1"
    tar --format=pax -C "$work/copy" "${@:2}" -cPf "$work/copy.tar" $(ls "$work/copy") && encrypt "$work/copy.tar" "$1"
}
make_copy
backup=$work/vaultwarden-20260101T0000000000000Z.tar.age
pack "$backup"
write_lock "$lapis/flake.lock" 1000 older

fresh() {
    HOME=$(mktemp -d "$work/home.XXXXXX") || exit 1
    XDG_RUNTIME_DIR=$(mktemp -d "$work/run.XXXXXX") || exit 1
    export HOME XDG_RUNTIME_DIR
    lanes=$HOME/.local/state/strongbox-lapis
    service=$HOME/.local/share/strongbox-lapis/vaultwarden
    config=$HOME/.config/strongbox-lapis/config.env
    rm -f "$work/"{mode,mv-kills,mv-fails,mv-fails-back,offline,held,cannot-seal,restore-pid}
    : >"$work/nix-arguments"
    echo inactive >"$work/unit-state"
}
local=https://localhost:$(cat "$lapis/vaultwarden/port")
limit=''
# <lines to type> [argument]... With $limit as the only folder of programs, when it is set.
run() {
    PATH=${limit:-$PATH} python3 "$here/type-at-prompt.py" "$1" bash "$restore" "${@:2}" >"$work/out" 2>&1
    code=$?
    cat "$work/out" >>"$work/all-output"
    return "$code"
}
fails() { run "$@"; [ "$code" -eq 1 ]; }
says() { grep -qF -- "$1" "$work/out"; }
files() { find "$HOME" -mindepth 1 -printf '%P %y %m\n' | sort; }
nothing_there() { [ -z "$(files)" ]; }
holds_all() {
    diff -r --exclude=db.sqlite3 "$work/copy/data" "$1" &&
        [ "$("$work/tools/sqlite3" -batch "$1/db.sqlite3" 'SELECT count(*) FROM ciphers')" = 3 ]
}
nothing_plain() { [ -z "$(find "$work"/home.* -name '.*strongbox-restore*')" ]; }
lock_of() {
    local found
    found=$(revision_in "$lanes/$1/flake.lock" "$1")
    echo "${found#*-}"
}
install_lane() {
    mkdir -p "$lanes/$1/current/share/strongbox-lapis"
    cp "$work/builds/$1-$2" "$lanes/$1/current/share/strongbox-lapis/versions"
}
old_data() {
    mkdir -p "$service"
    echo 'made-up old data' >"$service/db.sqlite3"
}

# A machine on which nothing is installed.
fresh
echo stale >"$work/copy/data/db.sqlite3-wal"
pack "$work/with-wal.tar.age"
rm "$work/copy/data/db.sqlite3-wal"
check "a restore into the folder of Vaultwarden" run "$work/typed" "$work/with-wal.tar.age" "$service"
check "every file is there, and the wal is not" holds_all "$service"
check "it counts" says '1 accounts, 3 logins and notes, 2 attachments'
check "it says that the old machine lacked a file" says 'The files of 1 attachments'
check "only this user can read it" [ -z "$(find "$HOME" -perm /077)" ]
for lane in shared strongbox vaultwarden; do
    check "the lock of $lane is that of the backup" cmp -s "$work/copy/locks/$lane.lock" "$lanes/$lane/flake.lock"
done
check "config.env names this machine alone" [ "$(sed -n 's/^DOMAIN=//p' "$config")" = "$local" ]
check "it keeps the address of the vault" grep -qxF '# DOMAIN=https://vault.example' "$config"
check "and the other settings" grep -qx 'SYNC_DOMAIN=none' "$config"
check "it shows whose vault it is, masked" says 'so***@m***.example'
check "and the mail address nowhere" not says 'somebody@'
check "and the newest change" says '2026-01-02 03:04 UTC'
check "and the address of the vault" says 'https://vault.example'
check "it says which second step works" says 'Passkeys and security keys do not work at this address'
command=$(sed -n "s/^ *\(sed -i .*\)/\1/p" "$work/out")
bash -c "$command"
check "the printed command brings the address back" [ "$(sed -n 's/^DOMAIN=//p' "$config")" = https://vault.example ]
check "it says what comes next" says "bash '$lapis/install.sh' vaultwarden"
check "and first shared" says "bash '$lapis/install.sh' shared"
check "and which version" says 'Vaultwarden 1.38.0'
check "and where to sign in" says "https://localhost:$(cat "$lapis/vaultwarden/port")"
check "no start without a seal where the machine can seal" not says allow-plain-file
check "no plain copy is left" nothing_plain
check "the programs were looked at while age ran" grep -q strongbox "$work/processes"
check "again into the same folder is refused" fails "$work/typed" "$backup" "$service"
check "and names the way" says '--replace-stopped'

# How the key is typed.
fresh
{
    tr 'A-Z' 'a-z' <"$work/key"
    echo Y
} >"$work/lines"
check "small letters without blanks" run "$work/lines" "$backup" "$HOME/new"
check "another folder gets everything too" holds_all "$HOME/new"
check "and it says that this is a copy" says 'only a copy to look at'
check "the folder of Vaultwarden stays away" [ ! -e "$service" ]
check "so do the lock files and config.env" [ "$(ls -A "$HOME")" = new ]
check "it says which program wrote it" says 'Vaultwarden 1.38.0'
fresh
mkdir "$HOME/empty"
{
    fold -w 20 "$work/key"
    echo yes
} >"$work/lines"
check "Enter after each line, into an empty folder" run "$work/lines" "$backup" "$HOME/empty"
check "everything is there" holds_all "$HOME/empty"
check "it counts what was typed" says '40 of 74'
fresh
body=${key:16}
body=${body//0/o}
printf 'agesecretkeyl%s\nyes\n' "${body//L/1}" >"$work/lines"
check "O for 0, 1 for L and no dashes" run "$work/lines" "$backup" "$HOME/new"

fresh
{
    echo "${key:0:71}"
    echo
    echo "${key}Q"
    echo "${key:0:41}B${key:42}"
    # The last letter becomes another one.
    [ "${key:73}" = Q ] && echo "${key:0:73}P" || echo "${key:0:73}Q"
    echo "${key:1:73}Q"
    cat "$work/typed"
} >"$work/lines"
check "after five slips the key is right" run "$work/lines" "$backup" "$HOME/new"
check "one was too short" says 'and this has 71'
check "one too long" says 'and this has 75'
check "one had a letter of no key" says 'at place 2 of group 11'
check "one a wrong letter" says 'A character is wrong'
check "one a wrong beginning" says 'The key begins with AGE-SECRET-KEY-1'
check "everything is there" holds_all "$HOME/new"
fresh
echo "${key:0:30}" >"$work/lines"
check "the end of the typing ends it" fails "$work/lines" "$backup" "$HOME/new/below"
check "and leaves nothing" nothing_there
check "a key from a pipe is refused" not bash "$restore" "$backup" "$HOME/new" <"$work/typed" 2>"$work/out"
check "and it says why" says 'typed at a terminal'

# A wrong key.
fresh
check "a wrong key fails" fails "$work/typed-other" "$backup" "$service"
check "and it says so" says 'does not open this file'
check "nothing is written" nothing_there
mkdir "$HOME/empty"
check "a wrong key again" fails "$work/typed-other" "$backup" "$HOME/empty"
check "leaves the empty folder empty" [ "$(files)" = "empty d $(stat -c %a "$HOME/empty")" ]

# The question. Only a yes goes on.
for answer in '' no yess 'y e s' end-of-typing; do
    fresh
    old_data
    before=$(files)
    groups <"$work/key" >"$work/lines"
    [ "$answer" = end-of-typing ] || echo "$answer" >>"$work/lines"
    check "the answer '$answer' stops it" fails "$work/lines" --replace-stopped "$backup" "$service"
    check "the answer '$answer' is told" says 'Nothing was changed'
    check "the answer '$answer' changes nothing" [ "$(files)" = "$before" ]
done

# Files that are damaged or something else.
size=$(stat -c %s "$backup")
broken=$work/broken.tar.age
flip() {
    cp "$backup" "$broken"
    python3 - "$broken" "$1" <<'PY'
import sys
with open(sys.argv[1], "r+b") as file:
    file.seek(int(sys.argv[2]))
    byte = file.read(1)[0]
    file.seek(int(sys.argv[2]))
    file.write(bytes([byte ^ 1]))
PY
}
# <what> <text>
refuses_broken() {
    fresh
    check "$1 is refused" fails "$work/typed" "$broken" "$service"
    check "$1 is named" says "$2"
    check "$1 writes nothing" nothing_there
}
flip $((size / 2))
refuses_broken 'a changed byte' 'is damaged'
flip $((size - 1))
refuses_broken 'a changed last byte' 'is damaged'
head -c $((size / 2)) "$backup" >"$broken"
refuses_broken 'a cut file' 'is damaged'
head -c 60 "$backup" >"$broken"
refuses_broken 'a file cut in its beginning' 'is damaged'
: >"$broken"
refuses_broken 'an empty file' 'its beginning is damaged'
echo 'made-up text' >"$broken"
refuses_broken 'a text file' 'is not a backup'
flip 3
refuses_broken 'a changed first line' 'its beginning is damaged'
flip 60
echo "$(sha256sum <"$backup" | cut -d ' ' -f 1)  vaultwarden.tar.age" >"$broken.sha256"
refuses_broken 'a changed key part with its hash beside it' 'is damaged'
rm "$broken.sha256"
echo '{ "format": 3, "made-up": 1 }' >"$work/text"
encrypt "$work/text" "$broken"
refuses_broken 'a backup of the secrets' 'is not a backup of Vaultwarden'
tar -C "$work/copy" -cf "$work/copy.tar" config.env versions
encrypt "$work/copy.tar" "$broken"
refuses_broken 'a tar without a database' 'is not a backup of Vaultwarden'
ln -s /made-up "$work/copy/data/link"
pack "$broken"
refuses_broken 'a link' 'leads out of its folder'
rm "$work/copy/data/link"
ln "$work/copy/data/rsa_key.pem" "$work/copy/data/second"
pack "$broken"
refuses_broken 'a hard link' 'leads out of its folder'
rm "$work/copy/data/second"
mkfifo "$work/copy/data/pipe"
pack "$broken"
refuses_broken 'a pipe' 'leads out of its folder'
rm "$work/copy/data/pipe"
pack "$broken" --transform 's,^config.env,data/../../../escaped,'
refuses_broken 'a name with dots' 'leads out of its folder'
pack "$broken" --transform "s,^config.env,$work/escaped,"
refuses_broken 'a full path' 'leads out of its folder'
check "nothing got out" [ -z "$(find "$work" -name escaped)" ]

# Files that open, but that backup.ps1 did not write.
lock=$work/copy/locks/shared.lock
cp "$lock" "$work/kept"
# <what> <text of sed>
refuses_lock() {
    sed "$2" "$work/kept" >"$lock"
    check "$1 is a change" not cmp -s "$lock" "$work/kept"
    pack "$broken"
    refuses_broken "$1" 'names programs from another place'
}
refuses_lock 'a lock with another owner' '0,/NixOS/s//somebody/'
refuses_lock 'a lock with another repo' '0,/"nixpkgs"/s//"made-up"/'
refuses_lock 'a lock with another kind' '0,/"github"/s//"gitlab"/'
refuses_lock 'a lock with another host' '0,/"owner"/s//"host": "example.com",\n        "owner"/'
refuses_lock 'a lock with an address' '0,/"owner"/s//"url": "https:\/\/example.com",\n        "owner"/'
refuses_lock 'a lock with a hidden name' '0,/"owner"/s//"\\u0068ost": "example.com",\n        "owner"/'
refuses_lock 'a lock with one more source' '0,/"nixpkgs-shared": {/s//"other": { "locked": { "type": "path", "path": "\/made-up" } },\n    &/'
refuses_lock 'a lock without its lane' 's/nixpkgs-shared/nixpkgs-other/'
cp "$work/kept" "$lock"
check "the lock file of this repo is of that form" cp "$here/../../deploy/lapis/flake.lock" "$lock"
pack "$broken"
fresh
check "and is taken" run "$work/typed" "$broken" "$service"
cp "$work/kept" "$lock"

escape=$(printf '\033')
versions=$work/copy/versions/vaultwarden
cp "$versions" "$work/kept"
for line in "vaultwarden 1.38.0${escape}[2J" 'vaultwarden 1.38.0 and then run this' 'vaultwarden $(made-up)'; do
    echo "$line" >>"$versions"
    pack "$broken"
    refuses_broken 'a version that is a text' 'does not name the versions'
    check "a version that is a text is not shown" not says "${line#vaultwarden }"
    cp "$work/kept" "$versions"
done

cp -a "$work/copy" "$work/copy.kept"
rm "$versions"
pack "$broken"
refuses_broken 'a backup that does not say its version' 'does not name the versions'
cp "$work/kept" "$versions"
mkdir "$work/copy/data/templates"
touch "$work/copy/data/templates/page.hbs" "$work/copy/data/.env"
printf 'DOMAIN=https://vault.example/%s[2J\nMADE_UP=1%s[2J\n' "$escape" "$escape" >"$work/copy/config.env"
"$work/tools/sqlite3" -batch "$work/copy/data/db.sqlite3" "UPDATE users SET email = 'so' || char(27) || '[2J' || char(10) || 'body@' || char(27) || 'x.' || char(27) || 'y';
    UPDATE ciphers SET updated_at = char(27) || '[2J'"
pack "$broken"
fresh
check "a backup with more than belongs in it" run "$work/typed" "$broken" "$service"
check "loses that" [ "$(ls -A "$service")" = "$(printf '%s\n' attachments db.sqlite3 rsa_key.pem sends)" ]
check "and it says so" says '2 names in its data are left out'
check "no text of it moves the terminal" not grep -q "$escape" "$work/out"
check "nor stands in config.env" not grep -q "$escape" "$config"
check "an address that is none is not shown" says 'names no address'
rm -r "$work/copy"
cp -a "$work/copy.kept" "$work/copy"

# The backup of a machine that was restored itself.
cat >"$work/copy/config.env" <<TEXT
DOMAIN=$local
# DOMAIN=https://vault.example
SYNC_DOMAIN=none
TEXT
pack "$work/again.tar.age"
fresh
check "a backup of a restored machine" run "$work/typed" "$work/again.tar.age" "$service"
check "shows the address of the vault" says 'https://vault.example'
check "and keeps it" [ "$(grep -c DOMAIN=https "$config") $(grep -c '^# DOMAIN=https://vault.example$' "$config")" = '2 1' ]
rm "$work/copy/config.env"
pack "$work/again.tar.age"
fresh
check "a backup without config.env" run "$work/typed" "$work/again.tar.age" "$service"
check "still gets one for this machine" [ "$(cat "$config")" = "DOMAIN=$local" ]
rm -r "$work/copy"
cp -a "$work/copy.kept" "$work/copy"

cp "$work/copy/data/db.sqlite3" "$work/whole.sqlite3"
head -c 6000 "$work/whole.sqlite3" >"$work/copy/data/db.sqlite3"
pack "$broken"
refuses_broken 'a damaged database' 'the database in'
cp "$work/whole.sqlite3" "$work/copy/data/db.sqlite3"

# A disk that is full.
fresh
echo full >"$work/mode"
check "a full disk fails" fails "$work/typed" "$backup" "$service"
check "and it says so" says 'the disk is full'
check "nothing is left" nothing_there

# [lines to type] Starts a run that waits while age is at work.
start_held() {
    echo hold >"$work/mode"
    rm -f "$work/held"
    TYPE_AHEAD=$work/ahead python3 "$here/type-at-prompt.py" "${1:-$work/typed}" bash "$restore" "$backup" "$service" >"$work/out" 2>&1 &
    held=$!
    running+=("$held")
    eventually [ -e "$work/held" ]
}

# What is typed before the question was on the screen does not answer it.
# <what> <typed while age works> <typed at the question> <exit code>
types_ahead() {
    fresh
    {
        groups <"$work/key"
        echo "$3"
    } >"$work/lines"
    check "a run is held for $1" start_held "$work/lines"
    printf "$2" >"$work/ahead.new"
    mv "$work/ahead.new" "$work/ahead"
    check "$1 is typed" eventually [ ! -e "$work/ahead" ]
    rm "$work/held"
    wait "$held"
    code=$?
    check "$1 typed early does not answer the question" [ "$code" -eq "$4" ]
}
types_ahead 'an Enter' '\n' yes 0
check "the yes after it does" holds_all "$service"
types_ahead 'a yes' 'yes\n' no 1
check "the no after it stops the run" nothing_there
types_ahead 'a y without Enter' y '' 1
check "the Enter after it stops the run" nothing_there

# Runs that are ended.
fresh
check "a run is held with its plain copy" start_held
check "the plain copy is private" [ "$(stat -c %a "${service%/*}/.vaultwarden.strongbox-restore")" = 700 ]
rm -f "$work/mode"
check "a second run at the same time is refused" fails "$work/typed" "$backup" "$service"
check "and it says why" says 'another restore'
kill -TERM "$(cat "$work/restore-pid")"
rm "$work/held"
wait "$held"
check "an ended run ends with its signal" [ $? -eq 143 ]
check "and leaves nothing" nothing_there
check "a run is held again" start_held
kill -KILL "$(cat "$work/restore-pid")"
wait "$held"
rm "$work/held"
check "a killed run leaves the folder empty" [ ! -e "$service" ]
check "and its plain copy" not nothing_plain
rm -f "$work/mode"
sleep 0.5
check "the next run ends well" run "$work/typed" "$backup" "$service"
check "it has everything" holds_all "$service"
check "and it removed the plain copy" nothing_plain

# The lock files.
fresh
write_lock "$work/lock" 1500 older
for lane in shared vaultwarden; do
    mkdir -p "$lanes/$lane"
    cp "$work/lock" "$lanes/$lane/flake.lock"
    install_lane "$lane" older
done
install_lane strongbox older
check "a restore over older programs" run "$work/typed" "$backup" "$service"
for lane in shared strongbox vaultwarden; do
    check "$lane gets the lock of the backup" [ "$(lock_of $lane)" = backup ]
done
check "no older program can start on the new data" [ ! -e "$lanes/vaultwarden/current" ]
check "the older set goes aside" [ -e "$(ls -d "$lanes/vaultwarden/"current.before-restore-*)/share" ]
check "and it says so" says 'older than those of the backup'
check "and does not promise that it stays there" says 'a clean-up of Nix may remove them'
check "sets that do not touch the data stay" [ -e "$lanes/shared/current" ]
check "the older lock is kept" cmp -s "$work/lock" "$(ls "$lanes/vaultwarden/"flake.lock.before-restore-*)"

fresh
mkdir -p "$lanes/vaultwarden"
write_lock "$lanes/vaultwarden/flake.lock" 3000 newer
check "a restore over newer programs" run "$work/typed" "$backup" "$service"
check "leaves the newer lock" [ "$(lock_of vaultwarden)" = newer ]
check "a newer set stays" [ -z "$(find "$lanes" -name 'current.before-restore-*')" ]
check "their versions were asked" grep -q 'eval.*#vaultwarden\.versions' "$work/nix-arguments"

# The lock file was updated, and the set was not built yet.
for revision in newer backup; do
    fresh
    install_lane vaultwarden older
    write_lock "$lanes/vaultwarden/flake.lock" 3000 "$revision"
    check "a $revision lock beside an older set" run "$work/typed" "$backup" "$service"
    check "a $revision lock stays" [ "$(lock_of vaultwarden)" = "$revision" ]
    check "the older set beside a $revision lock goes aside" [ ! -e "$lanes/vaultwarden/current" ]
done
fresh
install_lane vaultwarden newer
write_lock "$lanes/vaultwarden/flake.lock" 3000 newer
check "a newer set under a newer lock" run "$work/typed" "$backup" "$service"
check "stays" [ -e "$lanes/vaultwarden/current" ]

# Nix is here and gives no answer.
fresh
mkdir -p "$lanes/vaultwarden"
write_lock "$lanes/vaultwarden/flake.lock" 3000 newer
touch "$work/offline"
before=$(files)
check "programs that nobody can compare are refused" fails "$work/typed" "$backup" "$service"
check "and it says why" says 'Nix does not say which programs'
check "and nothing changes" [ "$(files)" = "$before" ]

# A copy to look at, on a machine whose own Vaultwarden runs.
for revision in newer older mixed; do
    fresh
    install_lane vaultwarden "$revision"
    write_lock "$lanes/vaultwarden/flake.lock" 1500 "$revision"
    old_data
    echo active >"$work/unit-state"
    before=$(files)
    check "a look beside $revision programs" run "$work/typed" "$backup" "$HOME/look"
    check "a look beside $revision programs shows no command for them" not says "$lanes"
    check "a look beside $revision programs changes no other file" [ "$(files | grep -v '^look')" = "$before" ]
done

# <what> <text>
refuses_programs() {
    before=$(files)
    check "$1 is refused" fails "$work/typed" "$backup" "$service"
    check "$1 is named" says "$2"
    check "$1 changes nothing" [ "$(files)" = "$before" ]
    check "$1 has a way out" says "mv '$lanes/vaultwarden'"
}
for revision in older mixed; do
    fresh
    mkdir -p "$lanes/vaultwarden"
    write_lock "$lanes/vaultwarden/flake.lock" 3000 "$revision"
    refuses_programs "a later lock with $revision programs" 'made-up-tool 2.9 instead of 2.10'
done
fresh
install_lane vaultwarden older
write_lock "$lapis/flake.lock" 3000 older
refuses_programs "an older set of a later checkout" 'vaultwarden 1.37.2 instead of 1.38.0'
write_lock "$lapis/flake.lock" 1000 older
fresh
install_lane vaultwarden newer
refuses_programs "a backup of older programs than the installed" 'vaultwarden 1.38.0 instead of 1.39.0'
command=$(sed -n "s/^ *\(mv '.*\)/\1/p" "$work/out")
bash -c "$command"
check "the way out leads to the logins" run "$work/typed" "$backup" "$service"
check "with the programs of the backup" [ "$(lock_of vaultwarden)" = backup ]

fresh
mkdir -p "$lanes/shared"
write_lock "$lanes/shared/flake.lock" 3000 mixed
check "other lanes stop nothing" run "$work/typed" "$backup" "$service"
check "but it says so" says 'The programs of shared stay'
check "and they stay" [ "$(lock_of shared)" = mixed ]
fresh
cp "$work/copy/locks/vaultwarden.lock" "$lapis/flake.lock"
install_lane vaultwarden backup
check "with the same programs installed" run "$work/typed" "$backup" "$service"
check "the lane goes on with the lock of the checkout" [ ! -e "$lanes/vaultwarden/flake.lock" ]
write_lock "$lapis/flake.lock" 1000 older

# Data that is there already.
fresh
old_data
mkdir -p "${config%/*}"
echo 'made-up settings' >"$config"
for state in active activating deactivating; do
    echo "$state" >"$work/unit-state"
    check "it refuses while the service is $state" fails "$work/typed" --replace-stopped "$backup" "$service"
    check "and says how to stop it" says 'systemctl --user stop vaultwarden.service'
done
: >"$work/unit-state"
exec {open}<"$service/db.sqlite3"
check "it refuses while a program holds the data" fails "$work/typed" --replace-stopped "$backup" "$service"
exec {open}<&-
check "and says so" says 'a running program uses'
check "the data is untouched" grep -q 'old data' "$service/db.sqlite3"
echo inactive >"$work/unit-state"
check "without the word it refuses" fails "$work/typed" "$backup" "$service"
mkdir "$HOME/full"
touch "$HOME/full/file"
check "another full folder is refused" fails "$work/typed" --replace-stopped "$backup" "$HOME/full"
check "a folder in that of Vaultwarden too" fails "$work/typed" "$backup" "$service/new"
ln -s "$service" "$HOME/link"
check "it knows the folder through a link" fails "$work/typed" "$backup" "$HOME/link"
check "and says what it holds" says 'holds data already'
echo "$service" >"$work/mv-fails"
check "a move that fails" fails "$work/typed" --replace-stopped "$backup" "$service"
check "brings the old data back" grep -q 'old data' "$service/db.sqlite3"
install_lane vaultwarden older
check "a move that fails over an older set" fails "$work/typed" --replace-stopped "$backup" "$service"
check "brings that back too" [ -e "$lanes/vaultwarden/current/share" ]
touch "$work/mv-fails-back"
check "a move back that fails too" fails "$work/typed" --replace-stopped "$backup" "$service"
aside=$(find "${service%/*}" -maxdepth 1 -name 'vaultwarden.before-restore-*')
check "names the place of the old data" says "The data that was there is now in $aside"
check "no program starts without it" [ ! -e "$lanes/vaultwarden/current" ]
rm "$work/mv-fails" "$work/mv-fails-back" "$lanes/vaultwarden/flake.lock"
mv "$aside" "$service"
rm -r "$lanes/vaultwarden/current.before-restore-"*
mkdir -p "$lanes/vaultwarden"
(
    exec 9>>"$lanes/vaultwarden/backup.lock"
    flock 9
    touch "$work/backing-up"
    eventually grep -q 'Waiting until the backup' "$work/out"
    rm "$work/backing-up"
) &
eventually [ -e "$work/backing-up" ]
kept=$XDG_RUNTIME_DIR/strongbox-logins
mkdir "$kept"
mkdir -p "$service.updates/1000000000/data" "$service.updates/1000000001"
echo 'taken 2000000000 ciphers' >"$service.updates/1000000000/state"
echo 'open 2000000000' >"$service.updates/1000000001/state"
touch "$kept/lock" "$kept/data.json" "$lanes/vaultwarden/update-mark"
check "with the word it replaces the data" run "$work/typed" --replace-stopped "$backup" "$service"
check "what logins had kept is gone, but for its lock" [ "$(ls "$kept")" = lock ]
check "an update that was cut off is over" [ "$(cat "$service.updates/1000000001/state")" = 'undone 2000000000' ]
check "and what an update kept stays" [ "$(cat "$service.updates/1000000000/state")" = 'taken 2000000000 ciphers' ]
check "with its mark" [ ! -e "$lanes/vaultwarden/update-mark" ]
check "after a backup has ended" [ ! -e "$work/backing-up" ]
check "for which it waited" says 'Waiting until the backup'
check "everything is there" holds_all "$service"
aside=$(find "${service%/*}" -maxdepth 1 -name 'vaultwarden.before-restore-*')
check "the old data is kept" grep -q 'old data' "$aside/db.sqlite3"
check "and it says where" says "$aside"
check "config.env stays" grep -q 'made-up settings' "$config"
check "and it says that it differs" says 'names another address'

# Killed between the two moves.
fresh
old_data
echo "$service" >"$work/mv-kills"
run "$work/typed" --replace-stopped "$backup" "$service"
check "a kill between the moves" [ "$code" -ne 0 ]
check "leaves no half of the new data" [ ! -e "$service" ]
check "and the old data" grep -q 'old data' "${service%/*}"/vaultwarden.before-restore-*/db.sqlite3
check "whose place it had named" says "$(ls -d "${service%/*}"/vaultwarden.before-restore-*)"
rm "$work/mv-kills"
check "the next run ends well" run "$work/typed" "$backup" "$service"
check "with everything" holds_all "$service"
check "and no plain copy" nothing_plain

# Where the programs come from.
mkdir "$work/only"
for name in bash awk cat chmod cmp cp cut date df dirname env find flock grep head ls mkdir python3 readlink rm rmdir sed sha256sum sleep sort stat sync tail tar touch tr; do
    ln -s "$(command -v "$name")" "$work/only/$name"
done
cp "$work/tools/mv" "$work/tools/systemctl" "$work/tools/systemd-creds" "$work/tools/stty" "$work/only/"
fresh
limit=$work/only
check "without programs and Nix it fails" fails "$work/typed" "$backup" "$service"
check "and says what to install" says 'sudo apt install age sqlite3'
check "nothing is written" nothing_there
cp "$work/tools/nix" "$work/only/"
check "with Nix alone it fetches them" run "$work/typed" "$backup" "$service"
check "and lacks no other program" not says 'command not found'
check "as this checkout pins them" grep -qF -- "--inputs-from path:$lapis" "$work/nix-arguments"
check "everything is there" holds_all "$service"
fresh
rm "$work/only/nix"
mkdir -p "$lanes/shared/current/bin" "$lanes/vaultwarden/current/bin"
cp "$work/tools/age" "$lanes/shared/current/bin/"
cp "$work/tools/sqlite3" "$lanes/vaultwarden/current/bin/"
touch "$work/cannot-seal"
check "with the installed sets it takes theirs" run "$work/typed" "$backup" "$service"
check "it says that Nix is missing" says 'first install Nix'
check "and how to start where nothing can be sealed" says "start' --allow-plain-file"
fresh
mkdir -p "$lanes/shared/current/bin" "$lanes/vaultwarden"
cp "$work/tools/age" "$work/tools/sqlite3" "$lanes/shared/current/bin/"
write_lock "$lanes/vaultwarden/flake.lock" 3000 newer
check "without Nix nobody can compare the programs" fails "$work/typed" "$backup" "$service"
check "and it says what to do" says 'Install Nix first'
limit=''

# The caller's exported names do not carry the key into the environment of a program.
fresh
(
    export key=1 typed=1 body=1 line=1 all=1 rest=1 letter=1 before=1 value=1 values=1
    run "$work/typed" "$backup" "$HOME/new"
)
check "a restore with exported names" holds_all "$HOME/new"

# Wrong arguments.
fresh
for arguments in '' "$backup" "$backup $HOME/a $HOME/b" "--made-up $backup $HOME/a"; do
    # shellcheck disable=SC2086
    bash "$restore" $arguments >"$work/out" 2>&1
    check "the wrong arguments '${arguments//"$work"/}' give the usage" [ $? -eq 2 ]
done
check "the usage names the folder of Vaultwarden" says "$service"
check "a file that is not there" fails "$work/typed" "$work/made-up" "$service"
check "nothing is written" nothing_there

# The key, over all the runs above.
check "the processes were looked at in each run" [ "$(grep -c '/restore .*tar\.age' "$work/processes")" -gt 30 ]
check "the key was in no argument and no environment" not grep -qiF -e "${key:16:20}" -e "${key:40:20}" -e "${key:16:4} ${key:20:4}" "$work/processes"
check "not in any output" not grep -qiF -e "${key:16:4}${key:20:4}" -e "${key:16:4} ${key:20:4}" "$work/all-output"
check "and in no file" [ -z "$(grep -rliF -e "${key:20:20}" -e "${key:20:4} ${key:24:4}" "$work"/home.* "$work/tmp" "$work/checkout")" ]
check "its public half is in no output and no file" not grep -rqF -- "$recipient" "$work/all-output" "$work"/home.*
check "bash put nothing into the folder for temporary files" [ -z "$(ls -A "$work/tmp")" ]

echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
