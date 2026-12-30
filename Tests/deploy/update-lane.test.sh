#!/usr/bin/env bash
# Runs `update-lane` from a copied checkout with stand-ins for nix, systemctl, Vaultwarden, bw and
# sqlite3, and the real `start`, `checks/service` and openssl. Then it takes what is on the disk before
# each step of an update, as a kill or a power cut would leave it, and looks at what the service starts
# with. The job nix runs it with real sets (update-lane-real.test.sh).
set -u
unset LD_LIBRARY_PATH LD_PRELOAD STRONGBOX_HOME INVOCATION_ID RUNTIME_DIRECTORY LANE_RUN
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1
source=$here/../../deploy/lapis

# Each half takes minutes, so they run beside each other, with folders and a port of their own.
if [ $# -eq 0 ]; then
    said=$(mktemp) || exit 1
    bash "$0" kills >"$said" 2>&1 &
    kills=$!
    bash "$0" cases &
    cases=$!
    trap 'rm -f "$said"' EXIT
    trap 'kill "$kills" "$cases"; wait; exit 143' TERM
    wait "$cases"
    code=$?
    wait "$kills" || code=1
    cat "$said"
    exit "$code"
fi

work=$(mktemp -d) || exit 1
memory=$(mktemp -d -p /dev/shm) || { rm -rf "${work:?}"; exit 1; }
clean_up() {
    [ ! -s "$work/service-pid" ] || kill -KILL "$(cat "$work/service-pid")" 2>/dev/null
    pkill -KILL -f "$work/" 2>/dev/null
    rm -rf "${work:?}" "${memory:?}"
}
trap clean_up EXIT
trap 'exit 143' TERM
mkdir -p "$work/tools" "$work/tmp" "$work/parts" "$work/store" "$work/behaviour" "$work/checkout/deploy"
export WORK=$work TMPDIR=$work/tmp
cp -r "$source" "$work/checkout/deploy/lapis"
lapis=$work/checkout/deploy/lapis
export LAPIS=$lapis
lane=$lapis/shared/update-lane
chmod +x "$lane" "$lapis/shared/"*-secret "$lapis/vaultwarden/start" "$lapis/vaultwarden/checks/"*
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
echo "$port" >"$lapis/vaultwarden/port"
# Shorter waits.
sed -i 's/^get_well=.*/get_well=4/; s/sleep 0.2$/sleep 0.05/; s/sleep 2$/sleep 0.1/; s/\.timeout 10000/.timeout 3000/' "$lane"
sed -i 's/^patience=10 /patience=0 /' "$lapis/vaultwarden/checks/service"
sed -i 's/^ends_within=15 /ends_within=3 /' "$lapis/vaultwarden/start"

# ---- the programs of a set ----

# What a version does wrong stands in $work/behaviour/<version>.
cat >"$work/parts/vaultwarden" <<STUB
#!/usr/bin/python3
work, real_port = "$work", "$port"
STUB
cat >>"$work/parts/vaultwarden" <<'STUB'
import datetime, http.server, os, pathlib, re, shutil, signal, sqlite3, ssl, sys, time
from uuid import uuid4
version = next(line.split()[1] for line in (pathlib.Path(sys.argv[0]).parents[1] / "share/strongbox-lapis/versions").read_text().splitlines()
               if line.startswith("vaultwarden "))
if sys.argv[1:] == ["--version"]:
    print(version)
    sys.exit()
note = lambda name, text: open(f"{work}/{name}", "a").write(text + "\n")
does = pathlib.Path(f"{work}/behaviour/{version}")
does = does.read_text().split() if does.exists() else []
port, data = os.environ["ROCKET_PORT"], os.environ["DATA_FOLDER"]
is_service = port == real_port
note("starts", f"{version} {'service' if is_service else 'check'} {data} {os.environ['DOMAIN']} {os.environ.get('JOB_POLL_INTERVAL_MS')}")
service_stopped = not os.path.exists(f"{work}/service-pid")
if not os.path.exists(data + "/db.sqlite3"):
    note("wrong", f"{version} makes an empty vault")
database = sqlite3.connect(data + "/db.sqlite3", isolation_level=None)
database.execute("PRAGMA journal_mode = WAL")
database.execute("CREATE TABLE IF NOT EXISTS __diesel_schema_migrations (version TEXT)")
knows = {"1"} | ({"2"} if "migrates" in does else set()) | ({"3"} if "further" in does else set())
there = {row[0] for row in database.execute("SELECT version FROM __diesel_schema_migrations")}
if there - knows:
    note("wrong", f"{version} {'service' if is_service else 'check'} meets data of a newer version")
    sys.exit("made-up error: the database is newer")
if "dead" in does or "dead-service" in does and is_service or "dead-second" in does and service_stopped:
    sys.exit("made-up error")
if "2" in knows - there:
    database.execute("ALTER TABLE ciphers ADD COLUMN made_up TEXT DEFAULT 'x'")
    database.execute("UPDATE users SET key_id = NULL")
    database.execute("INSERT INTO __diesel_schema_migrations VALUES ('2')")
if "3" in knows - there:
    database.execute("ALTER TABLE folders ADD COLUMN made_up TEXT")
    database.execute("INSERT INTO __diesel_schema_migrations VALUES ('3')")
if "stamps" in does and knows - there:
    # Values that are made anew each time: a time, a row's own ID and, with `points`, an ID of another row
    # or, with `noise`, a text.
    database.execute("ALTER TABLE ciphers ADD COLUMN moved_at DATETIME")
    database.execute("CREATE TABLE marks (uuid TEXT PRIMARY KEY, cipher_uuid TEXT)")
    for (uuid,) in database.execute("SELECT uuid FROM ciphers").fetchall():
        now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S.%f")
        database.execute("UPDATE ciphers SET moved_at = ? WHERE uuid = ?", (now, uuid))
        database.execute("INSERT INTO marks VALUES (?, ?)", (str(uuid4()), uuid))
    if "points" in does:
        database.execute("ALTER TABLE ciphers ADD COLUMN folder_uuid TEXT")
        database.execute("UPDATE ciphers SET folder_uuid = ?", (str(uuid4()),))
    if "noise" in does:
        database.execute("UPDATE users SET password_hint = 'made-up ' || hex(randomblob(4))")
    if "dates" in does:
        database.execute("UPDATE sends SET deletion_date = datetime('now', (99999 + abs(random() % 99999)) || ' seconds') WHERE uuid = 'send-2'")
if "new-table" in does and knows - there:
    database.execute("CREATE TABLE new_things (uuid TEXT)")
if "rewrites" in does and knows - there:
    # As Vaultwarden 1.38.0 moves a security key: another form, and a new ID each time.
    database.execute("UPDATE twofactor SET uuid = hex(randomblob(8)), data = '[' || data || ']' WHERE atype = 4")
if ("eats" in does or "dead-eats" in does) and is_service:
    database.execute("DELETE FROM ciphers WHERE uuid = 'id-2'")
for how in "moves", "removes":
    folder = pathlib.Path(data, "attachments")
    if folder.exists() and (f"{how}-files" in does or f"{how}-files-service" in does and is_service):
        folder.rename(data + "/attachments-2") if how == "moves" else shutil.rmtree(folder)
if "touches" in does:
    database.execute("UPDATE users SET updated_at = strftime('%Y-%m-%d %H:%M:%f', 'now')")
if ("ruins" in does or "ruins-part" in does) and is_service:
    # The whole database, or only the page with the logins.
    database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    page = 1 if "ruins" in does else database.execute("SELECT rootpage FROM sqlite_master WHERE name = 'ciphers'").fetchone()[0]
    size = database.execute("PRAGMA page_size").fetchone()[0]
    database.close()
    with open(data + "/db.sqlite3", "r+b") as file:
        file.seek((page - 1) * size)
        file.write(b"x" * size)
    sys.exit("made-up error")
if ("dead-eats" in does or "then-ends" in does) and is_service:
    sys.exit("made-up error")
if "loses" in does:
    database.execute("DELETE FROM ciphers WHERE uuid = 'id-2'")
if "renames" in does:
    database.execute("ALTER TABLE sends RENAME TO parcels")
if "drops-empty" in does:
    database.execute("DROP TABLE IF EXISTS made_up_empty")

# Vaultwarden does so with each change by a person.
def stamp():
    database.execute("UPDATE users SET updated_at = ?", (datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S.%f"),))
def save(name):
    stamp()
    database.execute("INSERT INTO ciphers (uuid, name, password) VALUES (?, ?, ?)", (f"id-{name}", name, "made-up-word-" + name))
# What Vaultwarden 1.38.0 writes when somebody signs in with a code or a passkey.
def sign_in():
    database.executescript("""
        UPDATE twofactor SET last_used = last_used + 1 WHERE atype = 0;
        UPDATE twofactor SET uuid = hex(randomblob(8)), data = json_replace(data, '$[0].credential.cred.counter', 9) WHERE atype = 7;
        INSERT INTO twofactor VALUES (hex(randomblob(8)), 'user-1', 1004, 1, 'made-up challenge', 0);
        UPDATE users SET updated_at = datetime('now'), password_hash = 'more rounds';
        INSERT INTO devices VALUES ('device-9'); INSERT INTO auth_requests VALUES ('request-9')""")

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        status, text = 200, ""
        if self.path == "/":
            text = "" if "no-page" in does or "no-page-service" in does and is_service else "<script src=made-up></script>"
            if "saves" in does and is_service:
                save("phone")
                does.remove("saves")
            if "edits" in does and is_service:
                stamp()
                database.execute("UPDATE ciphers SET password = 'made-up-word-new' WHERE uuid = 'id-1'")
            if "signs-in" in does and is_service:
                sign_in()
            if "new-table" in does and is_service:
                database.execute("INSERT INTO new_things VALUES ('of a person')")
                does.remove("new-table")
            if "late-file" in does and is_service:
                pathlib.Path(data, "attachments/id-1/file-late").write_text("made-up attachment")
        elif self.path == "/logins":
            # As bw 2026.11.2 does with each sign-in where there is none.
            database.execute("UPDATE users SET key_id = 'made-up ID', updated_at = datetime('now') WHERE key_id IS NULL")
            rows = database.execute("SELECT uuid, name, password FROM ciphers ORDER BY uuid").fetchall()
            rows = [] if "empty" in does else rows[:1] if "half" in does else rows
            text = "".join(f"{row[0]}\t{row[1]}\t{'other' if 'other-value' in does else row[2]}\n" for row in rows)
        elif self.path.startswith("/save/"):
            save(self.path[6:])
        elif self.path == "/sign-in":
            sign_in()
        self.answer(status, text)
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if "opens" in does:
            self.answer(200, '"made-up-token"')
        else:
            self.answer(400, '{"message":"Registration not allowed or user already exists"}')
    def answer(self, status, text):
        self.send_response(status)
        self.send_header("Content-Length", str(len(text.encode())))
        self.end_headers()
        self.wfile.write(text.encode())
    def log_message(self, *arguments):
        pass

files = re.fullmatch(r'\{certs="(.+)",key="(.+)"\}', os.environ["ROCKET_TLS"])
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(files[1], files[2])
class Server(http.server.HTTPServer):
    allow_reuse_address = True
server = Server((os.environ["ROCKET_ADDRESS"], int(port)), Handler)
server.socket = context.wrap_socket(server.socket, server_side=True)
def end(*arguments):
    database.close()
    os._exit(0)
signal.signal(signal.SIGTERM, signal.SIG_IGN if "deaf" in does and service_stopped and not is_service else end)
while True:
    server.handle_request()
STUB
cat >"$work/parts/sqlite3" <<STUB
#!/usr/bin/env bash
[ "\$1" != --version ] || exit 0
exec /usr/bin/python3 "$here/sqlite3-stand-in.py" "\$@"
STUB
printf '#!/bin/bash\nexec %q "$@"\n' "$(command -v openssl)" >"$work/parts/openssl"
printf '#!/bin/bash\n[ ! -e %q ]\n' "$work/bw-is-broken" >"$work/parts/bw"
printf '#!/bin/bash\n' >"$work/parts/age"
chmod +x "$work/parts/"*

# Reads what the server shows, with the bw of the set that it is told, and keeps nothing.
cat >"$lapis/vaultwarden/logins" <<'STUB'
#!/usr/bin/env bash
echo "$LOGINS_PROGRAMS $*" >>"$WORK/logins-calls"
[ -x "$LOGINS_PROGRAMS/bin/bw" ] && [[ $LOGINS_SESSION == "$XDG_RUNTIME_DIR"/*/session ]] || exit 1
[ "$1" != list ] || mkdir "$LOGINS_SESSION" 2>/dev/null || { echo 'an old session folder' >>"$WORK/wrong"; exit 1; }
echo 'made-up-name-in-an-error' >&2
[ ! -e "$WORK/logins-code" ] || exit "$(cat "$WORK/logins-code")"
rows=$(curl -s -m 5 --cacert "$HOME/.local/share/strongbox-lapis/tls/ca.pem" "$LOGINS_SERVER/logins") || exit 1
case $1 in
    list) cut -f 1,2 <<<"$rows" ;;
    get)
        value=$(awk -F '\t' '$2 == "update-check" { print $3 }' <<<"$rows")
        [ -n "$value" ] || exit 3
        printf %s "$value"
        ;;
esac
STUB

# ---- the tools ----

# A made-up lock file has one line per program: <lane> <program> <version>.
cat >"$work/tools/nix" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$WORK/nix.log"
shift 2 # --extra-experimental-features and its value
case "$1 $2" in
    'flake update')
        [ ! -e "$WORK/offline" ] || { echo 'error: made-up: no network' >&2; exit 1; }
        folder=${5#path:}
        input=${3#nixpkgs-}
        { grep -v "^$input " "$folder/flake.lock"; grep "^$input " "$WORK/newest.lock"; } >"$folder/new" && mv "$folder/new" "$folder/flake.lock"
        exit
        ;;
esac
command=$1 installable=${!#} link='' dry=''
while [ $# -gt 0 ]; do
    case "$1" in
        --out-link) link=$2; shift ;;
        --dry-run) dry=1 ;;
    esac
    shift
done
if [[ $installable == path:* ]]; then
    folder=${installable#path:} attribute=${installable#*#}
    folder=${folder%%#*} lane=${attribute%%.*}
    versions=$(sed -n "s/^$lane //p" "$folder/flake.lock") && [ -n "$versions" ] || exit 1
    path=$WORK/store/$(sha256sum <<<"$lane $versions $(cat "$WORK/rebuilt" 2>/dev/null)" | cut -c1-12)-$lane
else
    path=$installable
fi
case $command:$dry in
    eval:)
        case $installable in
            *.outPath) printf %s "$path" ;;
            *.versions) printf '%s\n' "$versions" ;;
            *) exit 1 ;;
        esac
        ;;
    build:1)
        printf 'these 2 derivations will be built:\n  /nix/store/0a1b-versions.drv\n  /nix/store/0a1b-strongbox-lapis-%s.drv\n' "$lane" >&2
        [ ! -e "$WORK/not-built" ] || echo '  /nix/store/0a1b-vaultwarden-9.9.9.drv' >&2
        printf 'these 3 paths will be fetched (1.0 MiB download, 2.0 MiB unpacked):\n  /nix/store/0a1b-openssl-3.6\n' >&2
        ;;
    build:)
        [ ! -e "$WORK/build-fails" ] || exit 1
        if [ ! -d "$path" ]; then
            mkdir -p "$path/bin" "$path/share/strongbox-lapis" || exit 1
            cp "$WORK/parts/"* "$path/bin/"
            printf '%s\n' "$versions" >"$path/share/strongbox-lapis/versions"
        fi
        [ -z "$link" ] || ln -sfnT "$path" "$link"
        ;;
esac
STUB
# Vaultwarden's unit runs `start` as a process of its own, as systemd would.
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
unset LANE_RUN
echo "$*" >>"$WORK/systemctl.log"
[ ! -e "$WORK/no-systemctl" ] || { echo 'Failed to connect to bus' >&2; exit 1; }
[ "$1" = --user ] || exit 1
file=$WORK/service-pid
runs() { [ -s "$file" ] && kill -0 "$(cat "$file")" 2>/dev/null; }
end() {
    ! runs || { kill "$(cat "$file")"; while runs; do sleep 0.02; done; }
    rm -f "$file"
}
# Holds the database for as many seconds as $WORK/holds says, from the stop of the new version until the
# next start.
hold() {
    setsid bash -c 'for fd in /proc/$$/fd/*; do fd=${fd##*/}; [ "$fd" -le 2 ] || eval "exec $fd>&-"; done; exec "$@"' x \
        python3 - "$HOME/.local/share/strongbox-lapis/vaultwarden/db.sqlite3" "$(cat "$WORK/holds")" "$WORK/holder" >/dev/null 2>&1 <<'PY' &
import os, sqlite3, sys, time
database = sqlite3.connect(sys.argv[1], isolation_level=None)
database.execute("PRAGMA locking_mode = EXCLUSIVE")
database.execute("BEGIN EXCLUSIVE")
open(sys.argv[3] + ".new", "w").write(str(os.getpid()))
os.rename(sys.argv[3] + ".new", sys.argv[3])
time.sleep(float(sys.argv[2]))
PY
    for _ in $(seq 500); do [ ! -s "$WORK/holder" ] || break; sleep 0.01; done
}
unit=${!#}
case "$2 $unit" in
    'show '*)
        case "$*" in
            *' ActiveState '*' vaultwarden.service') if runs; then echo active; else echo inactive; fi ;;
            *' ActiveState '*) echo inactive ;;
            *' ActiveEnterTimestampMonotonic '*) echo 0 ;;
            *' ExecMainStatus '*) cat "$WORK/backup-code" ;;
            *) echo 'made-up' ;;
        esac
        ;;
    'is-active vaultwarden.service') if runs; then echo active; else echo inactive; exit 3; fi ;;
    'is-active made-up-'*) if [ -e "$WORK/made-up-down" ]; then echo activating; exit 3; else echo active; fi ;;
    'is-active '*) echo inactive; exit 3 ;;
    'stop vaultwarden.service')
        [ ! -e "$WORK/does-not-stop" ] || exit 1
        end
        [ ! -e "$WORK/holds" ] || [ -e "$WORK/holder" ] || ! grep -q '^1.39.0 service' "$WORK/starts" || hold
        ;;
    'start vaultwarden.service')
        [ ! -s "$WORK/holder" ] || kill "$(cat "$WORK/holder")" 2>/dev/null
        if ! runs; then
            # The service holds no lock of the lane.
            setsid bash -c 'for fd in /proc/$$/fd/*; do fd=${fd##*/}; [ "$fd" -le 2 ] || eval "exec $fd>&-"; done
                echo $$ >"$WORK/service-pid"; exec "$LAPIS/vaultwarden/start"' </dev/null >>"$WORK/service-said" 2>&1 &
            for _ in $(seq 500); do [ ! -s "$file" ] || break; sleep 0.01; done
        fi
        ;;
    'start backup-vaultwarden.service')
        code=$(cat "$WORK/backup-code")
        echo backup >>"$WORK/starts"
        printf '{\n  "format": 1,\n  "lastVerifiedAt": "%s",\n  "error": %s,\n  "places": {}\n}\n' \
            "$(date -u +%FT%T.%NZ)" "$(cat "$WORK/backup-error")" >"$HOME/.strongbox/vaultwarden-backup-state.json"
        [ "$code" = 0 ]
        ;;
    'restart made-up-'*) echo "$(readlink "$HOME/.local/state/strongbox-lapis/shared/current")" >>"$WORK/restarts" ;;
esac
STUB
cat >"$work/tools/systemd-creds" <<'STUB'
#!/usr/bin/env bash
case $1 in
    --help) echo '   --user   Select user-scoped credential encryption' ;;
    encrypt) base64 -w0 | rev ;;
    decrypt) rev "${@: -2:1}" | base64 -d ;;
esac
STUB
cat >"$work/tools/df" <<'STUB'
#!/usr/bin/env bash
printf ' Avail\n%s\n' "$(cat "$WORK/free")"
STUB
# A sync takes seconds on some machines, and a kill loses nothing that was written.
printf '#!/bin/bash\n[ -z "${LANE_RUN-}" ] || echo "- sync $*" >>"$WORK/steps"\n' >"$work/tools/sync"
# Each step of the lane that changes something is counted. While $work/recording is there, what lies on
# the disk and in memory before the step is kept, and whether the service runs.
copy=$(command -v cp)
for tool in mv cp ln rm systemctl; do
    [ $tool != systemctl ] && real=$(command -v $tool) || { real=$work/tools/real-systemctl; mv "$work/tools/systemctl" "$real"; }
    cat >"$work/tools/$tool" <<STUB
#!/bin/bash
real=$real tool=$tool copy=$copy
STUB
    cat >>"$work/tools/$tool" <<'STUB'
if [ -n "${LANE_RUN-}" ] && [ -s "$WORK/kill-before" ] && [[ "$tool $*" == $(cat "$WORK/kill-before") ]]; then
    : >"$WORK/kill-before"
    kill -KILL "$(cat "$WORK/lane-pid")"
    exit 1
fi
if [ -n "${LANE_RUN-}" ] && [[ $tool != systemctl || " $* " == *' start '* || " $* " == *' stop '* ]] &&
    [[ $(tr '\0' ' ' <"/proc/$PPID/cmdline") != *vaultwarden/start* && $* != *"$TMPDIR"* ]]; then
    count=$(($(cat "$WORK/count") + 1))
    echo "$count" >"$WORK/count"
    echo "$count $tool $*" >>"$WORK/steps"
    if [ -e "$WORK/recording" ]; then
        mkdir "$WORK/at/$count"
        "$copy" -a "$HOME" "$WORK/at/$count/home"
        "$copy" -a "$XDG_RUNTIME_DIR" "$WORK/at/$count/run"
        [ ! -s "$WORK/service-pid" ] || ! kill -0 "$(cat "$WORK/service-pid")" 2>/dev/null || : >"$WORK/at/$count/service-runs"
    fi
fi
exec "$real" "$@"
STUB
done
chmod +x "$work/tools/"* "$lapis/vaultwarden/logins"
export PATH=$work/tools:$PATH

# ---- helpers ----

passed=0 failed=0
check() {
    if "${@:2}"; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "  not ok: $1"
        [ -z "${loud-}" ] || sed 's/^/    /' "$work/out"
    fi
}
not() { ! "$@"; }
lock() { printf '%s\n' "vaultwarden vaultwarden $2" "vaultwarden bitwarden-cli ${3-2026.11.2}" 'shared age 1.4.0' 'strongbox sqlite 3.54.1' >"$1"; }
newest() { lock "$work/newest.lock" "$@"; }
does() { echo "${*:2}" >"$work/behaviour/$1"; }
set_of() { grep -lsx "vaultwarden $1" "$work/store/"*/share/strongbox-lapis/versions | sed 's|/share/.*||'; }
end_service() {
    [ ! -s "$work/service-pid" ] || kill -KILL "$(cat "$work/service-pid")" 2>/dev/null
    pkill -KILL -f "$work/store/" 2>/dev/null
    rm -f "$work/service-pid"
}
fresh() {
    end_service
    rm -f "$work/"{wrong,starts,steps,offline,not-built,build-fails,no-systemctl,rebuilt,kill-before,made-up-down,other-bad,does-not-stop,bw-is-broken,holds,holder,logins-code,logins-calls,nix.log,systemctl.log,restarts,behaviour/*}
    : >"$work/starts"
    echo 0 >"$work/count"
    echo 0 >"$work/backup-code"
    echo null >"$work/backup-error"
    echo 90000000000 >"$work/free"
    [[ $HOME != "$work/"* ]] || rm -rf "${HOME:?}" "${XDG_RUNTIME_DIR:?}"
    HOME=$(mktemp -d "$work/home.XXXXXX") || exit 1
    XDG_RUNTIME_DIR=$(mktemp -d "$memory/run.XXXXXX") || exit 1
    export HOME XDG_RUNTIME_DIR
    state=$HOME/.local/state/strongbox-lapis/vaultwarden
    data=$HOME/.local/share/strongbox-lapis/vaultwarden
    sealed=$HOME/.config/strongbox-lapis/sealed
    mkdir -p "$state" "$data/attachments/id-1" "$sealed" "$HOME/.config/systemd/user" "$HOME/.strongbox"
    ln -s "$lapis/vaultwarden/units/"* "$HOME/.config/systemd/user/"
    echo 'DOMAIN=https://vault.example' >"$HOME/.config/strongbox-lapis/config.env"
    if [ -d "$work/tls" ]; then
        cp -r "$work/tls" "${data%/*}/"
        cp "$work/tls-key" "$sealed/vaultwarden-tls-key"
    fi
    for name in bw-client-id bw-client-secret bw-master-password; do echo made-up >"$sealed/$name.plain"; done
    lock "$lapis/flake.lock" 1.38.0
    nix --extra-experimental-features x build --out-link "$state/current" "path:$lapis#vaultwarden"
    python3 - "$data/db.sqlite3" <<'PY'
import sqlite3, sys
database = sqlite3.connect(sys.argv[1])
database.executescript("""
    CREATE TABLE users (uuid TEXT PRIMARY KEY, email TEXT, updated_at DATETIME, password_hash TEXT, key_id TEXT, password_hint TEXT); CREATE TABLE devices (uuid TEXT);
    CREATE TABLE ciphers (uuid TEXT PRIMARY KEY, name TEXT, password TEXT, deleted_at DATETIME);CREATE TABLE auth_requests (uuid TEXT);
    CREATE TABLE folders (uuid TEXT); CREATE TABLE folders_ciphers (uuid TEXT); CREATE TABLE sends (uuid TEXT, deletion_date DATETIME);
    CREATE TABLE twofactor (uuid TEXT PRIMARY KEY, user_uuid TEXT, atype INTEGER, enabled BOOLEAN, data TEXT, last_used INTEGER);
    CREATE TABLE attachments (id TEXT, cipher_uuid TEXT); CREATE TABLE made_up_empty (uuid TEXT); CREATE TABLE collections (uuid TEXT);
    CREATE TABLE org_policies (uuid TEXT);
    CREATE TABLE __diesel_schema_migrations (version TEXT); INSERT INTO __diesel_schema_migrations VALUES ('1');
    INSERT INTO users (uuid, email, updated_at, password_hash) VALUES ('user-1', 'made-up@mail.example', '2026-01-01 00:00:00', 'made-up-hash');
    INSERT INTO twofactor VALUES ('second-1', 'user-1', 0, 1, 'made-up code', 1), ('second-2', 'user-1', 4, 1, '"made-up key"', 0),
        ('second-3', 'user-1', 7, 1, '[{"id":1,"name":"made up","credential":{"cred":{"cred_id":"bWFkZQ","counter":3}}}]', 0);
    INSERT INTO sends VALUES ('send-1', '2020-01-01 00:00:00.123456'), ('send-2', '2090-01-01 00:00:00.123456');
    INSERT INTO ciphers (uuid, name, password) VALUES ('id-1', 'first', 'made-up-word-1'), ('id-2', 'second', 'made-up-word-2'), ('id-3', 'update-check', 'made-up-word-3');
    INSERT INTO attachments VALUES ('file-1', 'id-1');""")
PY
    echo 'made-up key' >"$data/rsa_key.pem"
    echo 'made-up attachment' >"$data/attachments/id-1/file-1"
    mkdir -p "$data/sends/send-1" "$data/sends/send-2"
    echo 'made-up file' | tee "$data/sends/send-1/file-2" >"$data/sends/send-2/file-3"
    saved='first second update-check'
    boot
    if [ ! -d "$work/tls" ]; then
        cp -r "${data%/*}/tls" "$work/tls"
        cp "$sealed/vaultwarden-tls-key" "$work/tls-key"
    fi
    : >"$work/starts"
}
# <SQL> Changes the data beside the server.
change() { python3 -c 'import sqlite3, sys; d = sqlite3.connect(sys.argv[1], timeout=9); d.execute(sys.argv[2]); d.commit()' "$data/db.sqlite3" "$1"; }
# <data folder> <SQL> [the answer that is expected]
value() { python3 -c 'import sqlite3, sys; print(*sqlite3.connect(sys.argv[1]).execute(sys.argv[2]).fetchone())' "$1/db.sqlite3" "$2"; }
value_is() { [ "$(value "$1" "$2")" = "$3" ] || { echo "  $(value "$1" "$2")"; return 1; }; }
ask() { curl -s -m 5 --cacert "${data%/*}/tls/ca.pem" "https://localhost:$port$1"; }
answers() {
    local _
    for _ in $(seq 40); do
        ! ask /alive || return 0
        [ -s "$work/service-pid" ] && kill -0 "$(cat "$work/service-pid")" 2>/dev/null || return 1
        sleep 0.05
    done
    return 1
}
# The service starts at each boot.
boot() { systemctl --user start vaultwarden.service; answers; }
save() { ask "/save/$1" && saved+=" $1"; }
# The service shows every login that was ever saved.
all_there() {
    local name shown
    answers
    shown=$(ask /logins | cut -f 2)
    for name in $saved; do grep -qxF "$name" <<<"$shown" || { echo "  lost: $name"; return 1; }; done
}
nothing_wrong() { [ ! -e "$work/wrong" ] || { sed 's/^/  /' "$work/wrong"; return 1; }; }
run() {
    LANE_RUN=1 bash -c 'echo $$ >"$WORK/lane-pid"; exec "$@"' x "$lane" "$@" >"$work/out" 2>&1
    code=$?
    cat "$work/out" >>"$work/all-output"
    return "$code"
}
# <version> The programs that are installed, run, and stand in the device's lock file.
version_is() {
    local ran
    # Empty when the service still runs since its first start.
    ran=$(grep ' service ' "$work/starts" | tail -n 1 | cut -d ' ' -f 1)
    [ "$(sed -n 's/^vaultwarden //p' "$state/current/share/strongbox-lapis/versions")" = "$1" ] &&
        [ "${ran:-1.38.0}" = "$1" ] && answers &&
        if [ -e "$state/flake.lock" ]; then grep -qxF "vaultwarden vaultwarden $1" "$state/flake.lock"; else [ "$1" = 1.38.0 ]; fi
}
result() { [[ $(head -n 1 "$state/update") == "$1 "* && $(sed -n 2p "$state/update") == *"$2"* ]] || { echo "  $(cat "$state/update")"; return 1; }; }
# The folders of the runs.
state_of() { cut -d ' ' -f 1 "$1/state"; }
old_version() { sed -n 's/^vaultwarden //p' "$1/old/share/strongbox-lapis/versions"; }
# <taken|undone> [number from the end]
folder_of() { grep -ls "^$1 " "$data.updates/"*/state | sort | tail -n "${2-1}" | head -n 1 | sed 's|/state$||'; }
copies() { ls "$data.updates" 2>/dev/null | wc -l; }
# <folder> <days> As if its run had been so long ago.
age() { sed -i -E "s/^([a-z]+) [0-9]+/\1 $((EPOCHSECONDS + (7 - $2) * 86400))/" "$1/state"; }
# <version> [folder] The programs that --back would return to.
leads_back_to() { [ "$(old_version "${2:-$(folder_of taken)}")" = "$1" ]; }
# No mark, no copy with logins but those that are kept, and no folder of a run that is open or half gone.
# What a folder holds belongs to one run: the programs, their lock file, and data that they can read.
tidy() {
    local found folder version
    found=$(ls -A "$state" "${data%/*}" "$XDG_RUNTIME_DIR" | grep -E 'mark$|update-check|put-back|\.new$|strongbox-update|strongbox-vaultwarden-check')
    [ -z "$found" ] || { echo "  left: $found"; return 1; }
    for folder in "$data.updates/"*; do
        [ -e "$folder" ] || continue
        found=$(state_of "$folder"):$(ls -A "$folder" | grep -vxE 'after(-again)*|left-out|old|old\.lock|way' | paste -sd ' ')
        [[ $found == @(taken|undone):'columns data key left stamps state versions' || $found == undone:'data key state versions' ]] ||
            { echo "  $folder: $found"; return 1; }
        version=$(old_version "$folder")
        if [ -e "$folder/old.lock" ]; then grep -qxF "vaultwarden vaultwarden $version" "$folder/old.lock"; else [ "$version" = 1.38.0 ]; fi ||
            { echo "  $folder: another lock file than that of $version"; return 1; }
        case $(value "$folder/data" 'SELECT max(version) FROM __diesel_schema_migrations') in
            1) ;;
            2) grep -qs migrates "$work/behaviour/$version" ;;
            3) grep -qs further "$work/behaviour/$version" ;;
        esac || { echo "  $folder: $version cannot read its data"; return 1; }
    done
}
# <folder> <text> The health file names what is gone, the folder and its last day, also when it cuts the text.
tells_loss() {
    local said
    said=$(health update)
    [[ $said != ok* && $(cut -d ' ' -f 2- <<<"$said" | cut -c 1-197) == \
        "Until $(date -d "@$(cut -d ' ' -f 2 "$1/state")" +%F), ~/${1#"$HOME/"} holds what was removed or changed since the update: $2"* ]] ||
        { echo "  $said"; return 1; }
}
no_loss() { ! grep -hE '^[a-z]+ [0-9]+ +[^ ]' "$data.updates/"*/state 2>/dev/null; }
checkout_is_clean() { [ "$(sha256sum "$lapis/flake.lock" "$lapis/flake.nix")" = "$lock_before" ]; }
health() { "$lapis/vaultwarden/checks/$1" 2>&1; }
says() { [[ $(health "$1") == "$2 "*"${3-}"* ]] || { echo "  $(health "$1")"; return 1; }; }
# <version> <text> The lane fails, the old programs run, and nothing else changed.
stays_at() {
    check "$2: it fails" [ "$code" -eq "${3-1}" ]
    check "$2: the old version runs" version_is "$1"
    check "$2: with every login" all_there
    check "$2: nothing is left" tidy
    check "$2: no wrong pair of programs and data" nothing_wrong
}
never_on_real_data() { not grep -q "^$1 service " "$work/starts"; }
was_stopped() { grep -q '^--user stop vaultwarden.service' "$work/systemctl.log"; }

# Not indented, because it is most of this file.
if [ "$1" = cases ]; then

# ---- a good version ----

loud=1
fresh
lock_before=$(sha256sum "$lapis/flake.lock" "$lapis/flake.nix")
newest 1.39.0
does 1.39.0 migrates drops-empty
mkdir "$XDG_RUNTIME_DIR/strongbox-logins"
touch "$XDG_RUNTIME_DIR/strongbox-logins/"{lock,data}
save before
check "a good version is taken" run vaultwarden
check "it runs as the service" version_is 1.39.0
check "with every login" all_there
check "the result says so" result ok 'updated: vaultwarden 1.39.0'
check "nothing is left" tidy
check "no wrong pair of programs and data" nothing_wrong
check "the checkout stays as it is" checkout_is_clean
check "each version was tried twice on a copy, and the new one started once more" \
    [ "$(grep -c "check $data.update-check https://localhost:" "$work/starts")" = 5 ]
check "without the jobs that delete" [ "$(grep ' check ' "$work/starts" | grep -c ' 0$')" = 5 ]
check "a check never has the public address" not grep -q ' check .*vault.example' "$work/starts"
check "the order: a start of the new, old, new, backup, old, new, the service" \
    [ "$(cut -d ' ' -f 1,2 "$work/starts" | paste -sd , -)" = '1.39.0 check,1.38.0 check,1.39.0 check,backup,1.38.0 check,1.39.0 check,1.39.0 service' ]
check "each version is read with its own bw" [ "$(cut -d ' ' -f 1 "$work/logins-calls" | sort | uniq -c | awk '{ print $1 }' | paste -sd , -)" = 4,4 ]
first=$(folder_of taken)
check "the data from before is kept" [ -e "$first/data/attachments/id-1/file-1" ]
check "so are the programs" [ "$(readlink "$first/old")" = "$(set_of 1.38.0)" ]
check "in one folder" [ "$(copies)" = 1 ]
check "a hash of each row is kept, and nothing else of it" \
    not grep -qvE '^((ciphers|users|twofactor|attachments|sends) [0-9a-f]{64}|files-of-[a-z]+ [0-9]+/[a-z]+-[12]/file-[123])( [0-9]*)?$' "$first/left"
check "of each table, and each file" [ "$(cut -d ' ' -f 1 "$first/left" | uniq -c | awk '{ print $2 $1 }' | paste -sd , -)" = \
    attachments1,ciphers4,files-of-attachments1,files-of-sends2,sends2,twofactor3,users1 ]
check "no loss is told" no_loss
step_of() { grep -nE "$1" "$work/steps" | head -n 1 | cut -d : -f 1; }
for file in 'data\.new' 'update-check\.new' '[0-9]/left' 'state\.new' 'flake\.lock\.new'; do
    check "$file is on the disk before the new programs are there" [ "$(step_of "^- sync .*$file")" -lt "$(step_of ' ln .*/current$')" ]
done
check "in a link that Nix made" grep -qF -- "build --out-link $first/old" "$work/nix.log"
check "the copy that logins keeps is gone, but for its lock" [ "$(ls "$XDG_RUNTIME_DIR/strongbox-logins")" = lock ]
check "the check of the service is ok" says service ok
check "so is that of the update" says update ok 'updated: vaultwarden 1.39.0'
check "no login, address or word of a login is printed" not grep -qE 'made-up-(word|name)|first|mail.example|vault.example' "$work/all-output" "$state/update"
save after
starts=$(wc -l <"$work/starts")
check "a second run takes nothing" run vaultwarden
check "and says so" result ok 'the programs are the newest'
check "the service was not touched" [ "$(wc -l <"$work/starts")" = "$starts" ]
check "the data from before stays" [ -d "$first/data" ]
age "$first" 6
run vaultwarden
check "for 7 days" [ -d "$first/data" ]
age "$first" 7
run vaultwarden
check "then it goes, with the programs" [ ! -e "$first" ]
check "and there is nothing to go back to" not run --back vaultwarden
check "and the logins stay" all_there

# A second update has a lock file of the device to go back to.
newest 1.40.0
does 1.40.0 migrates
check "the next version is taken" run vaultwarden
check "and runs" version_is 1.40.0
newest 1.41.0
does 1.41.0 migrates dead-second
check "a bad one after it" not run vaultwarden
stays_at 1.40.0 'a bad one after a good one'
check "the failed one leaves the way back alone" leads_back_to 1.39.0
check "and keeps the data from before it too" value_is "$(folder_of undone)/data" "SELECT count(*) FROM ciphers WHERE name = 'after'" 1
# A clock that ran ahead.
first=$(folder_of taken)
age "$first" -100
run vaultwarden
check "a time that is too far ahead becomes 7 days" [ "$(cut -d ' ' -f 2 "$first/state")" -le $((EPOCHSECONDS + 7 * 86400)) ]
echo >"$first/state"
run vaultwarden
check "and a damaged state does too" grep -qE '^undone [0-9]{10} *$' "$first/state"
check "the copy stays" [ -d "$first/data" ]

# ---- versions that are refused ----

# <behaviour> <text> [the state in which it is found] Never meets the real data.
refused() {
    fresh
    newest 1.39.0
    does 1.39.0 $1
    run vaultwarden
    stays_at 1.38.0 "$1"
    check "$1: never on the real data" never_on_real_data 1.39.0
    check "$1: the reason is told" result bad "$2"
    check "$1: the health file shows it" says update bad "$2"
}
refused 'migrates dead' 'the new version does not start'
check "a version that fails on the copy does not stop the service" not was_stopped
check "and is tried again" [ ! -e "$state/update-refused" ]
check "and leaves no copy" [ "$(copies)" = 0 ]
refused 'migrates empty' 'the new version shows other logins'
check "an empty vault does not stop the service" not was_stopped
refused half 'the new version shows other logins'
refused other-value 'another value for the login update-check'
refused loses 'other numbers of rows in ciphers'
refused renames 'other numbers of rows in sends'
refused removes-files 'removes or changes files of attachments'
refused moves-files 'removes or changes files of attachments'
refused no-page 'web page'
refused opens 'sign-ups are closed'

refused 'migrates dead-second' 'the new version does not start'
check "a version that fails after the stop is found then" was_stopped
check "and the data from before the stop stays" [ -e "$(folder_of undone)/data/attachments/id-1/file-1" ]
save later
run vaultwarden
check "it is not tried in the service again" [ "$(grep -c '^1.39.0' "$work/starts")" = 3 ]
check "and that stays bad" says update bad 'are not tried again'
newest 1.39.1
check "the version after it is taken" run vaultwarden
check "with every login" all_there
check "and the refusal is forgotten" [ ! -e "$state/update-refused" ]

# ---- versions that fail as the service ----

for behaviour in 'migrates dead-service' 'dead-service' 'migrates no-page-service' 'migrates rewrites no-page-service signs-in' \
    'migrates touches no-page-service' 'migrates eats no-page-service' 'migrates removes-files-service then-ends' \
    'migrates stamps points no-page-service' 'migrates stamps noise no-page-service' \
    'migrates stamps dates no-page-service' dead-eats 'removes-files-service then-ends' 'moves-files-service then-ends' \
    'migrates stamps no-page-service' 'migrates stamps rewrites then-ends'; do
    fresh
    newest 1.39.0
    does 1.39.0 $behaviour
    save before
    mkdir "$XDG_RUNTIME_DIR/strongbox-logins"
    touch "$XDG_RUNTIME_DIR/strongbox-logins/"{lock,data}
    run vaultwarden
    stays_at 1.38.0 "$behaviour"
    check "$behaviour: it was the service for a moment" grep -q '^1.39.0 service' "$work/starts"
    check "$behaviour: the reason is told" result bad 'does not get well as the service'
    check "$behaviour: what logins kept is gone" [ "$(ls "$XDG_RUNTIME_DIR/strongbox-logins")" = lock ]
    check "$behaviour: the attachment is there" [ -e "$data/attachments/id-1/file-1" ]
    check "$behaviour: the rows have their old form" value_is "$data" 'SELECT data FROM twofactor WHERE atype = 4' '"made-up key"'
    check "$behaviour: the data from before stays" [ -e "$(folder_of undone)/data/attachments/id-1/file-1" ]
    check "$behaviour: no loss is told" no_loss
done
check "what the version makes anew each time is said" grep -qF 'into ciphers.moved_at,marks.uuid, which is left out' "$work/out"
check "the data that it had is kept too" value_is "$(folder_of undone)/after" 'SELECT max(version) FROM __diesel_schema_migrations' 2
# A person's change is seen beside them. After a sign-in, a login that is gone, and a text or an ID of another
# row that is made anew, are taken for one.
for behaviour in 'migrates stamps no-page-service edits' 'migrates eats no-page-service signs-in' \
    'migrates stamps points no-page-service signs-in' 'migrates stamps noise no-page-service signs-in'; do
    fresh
    newest 1.39.0
    does 1.39.0 $behaviour
    run vaultwarden
    check "$behaviour: the new programs stay" version_is 1.39.0
    check "$behaviour: that is told" result bad 'logins were changed since the update'
    check "$behaviour: with the columns" grep -q 'other values in \(ciphers.*\|users.password_hint\)$' "$work/out"
done
check "$behaviour: it is said before" grep -qF 'writes another value each time into users.password_hint' "$work/out"

# So is an entry of a kind that only the new version knows, and a file that comes without a new stamp.
for behaviour in 'migrates new-table no-page-service' 'migrates late-file no-page-service'; do
    fresh
    newest 1.39.0
    does 1.39.0 $behaviour
    run vaultwarden
    check "$behaviour: the new programs stay" version_is 1.39.0
    check "$behaviour: that is told" result bad 'logins were changed since the update'
    check "$behaviour: nothing is told as lost" no_loss
    case $behaviour in
        *new-table*) check "$behaviour: the entry is there" value_is "$data" 'SELECT uuid FROM new_things' 'of a person' ;;
        *) check "$behaviour: the file is there" [ -e "$data/attachments/id-1/file-late" ] ;;
    esac
done

# A database that somebody holds is not ruined. For a moment it is waited for, and after that the data stays.
fresh
newest 1.39.0
does 1.39.0 migrates no-page-service
echo 1 >"$work/holds"
run vaultwarden
check "a database that is locked for a moment: it was" [ -s "$work/holder" ]
stays_at 1.38.0 'a database that is locked for a moment'
fresh
newest 1.39.0
does 1.39.0 migrates no-page-service saves
echo 60 >"$work/holds"
run vaultwarden
saved+=' phone'
check "a database that stays locked: it was" [ -s "$work/holder" ]
check "a database that stays locked: the new programs stay" version_is 1.39.0
check "a database that stays locked: with the login saved since" all_there
check "a database that stays locked: nothing is told as lost" no_loss
check "a database that stays locked: nothing is left" tidy

# Data that cannot be read any more is moved away, and told. The logins from before come back.
nobody_can_read() { [ -s "$1/db.sqlite3" ] && not value "$1" 'SELECT group_concat(name) FROM ciphers' 2>/dev/null; }
for behaviour in 'migrates ruins' ruins 'migrates ruins-part' ruins-part; do
    fresh
    newest 1.39.0
    does 1.39.0 $behaviour
    save before
    run vaultwarden
    stays_at 1.38.0 "$behaviour"
    check "$behaviour: the reason is told" result bad 'does not get well as the service'
    check "$behaviour: what cannot be read is kept" nobody_can_read "$(folder_of undone)/after"
    check "$behaviour: and told" tells_loss "$(folder_of undone)" tables-that-cannot-be-read
done
fresh
newest 1.39.0
does 1.39.0 migrates ruins
echo "ln *$(readlink "$state/current") */current" >"$work/kill-before"
run vaultwarden
check "killed on that way back" [ "$code" -eq 137 ]
systemctl --user start vaultwarden.service
sleep 1
run --settle vaultwarden
check "data that is ruined twice: the old version runs" version_is 1.38.0
check "data that is ruined twice: with every login" all_there
kept=$(folder_of undone)
check "data that is ruined twice: both are kept" eval 'nobody_can_read "$kept/after" && nobody_can_read "$kept/after-again"'
check "data that is ruined twice: that is told" tells_loss "$kept" tables-that-cannot-be-read
check "data that is ruined twice: nothing else is left" tidy

fresh
newest 1.39.0
does 1.39.0 no-page-service saves
run vaultwarden
saved+=' phone'
stays_at 1.38.0 'a phone saves a login, and the old programs can read the data'
fresh
newest 1.39.0
does 1.39.0 migrates no-page-service saves
run vaultwarden
saved+=' phone'
check "where they cannot read it, the new programs stay" version_is 1.39.0
check "with the login of the phone" all_there
check "and that is told" result bad 'logins were changed since the update'
check "the data from before is still there" leads_back_to 1.38.0
check "and none of its rows is gone" no_loss
check "no wrong pair of programs and data" nothing_wrong
check "nothing else is left" tidy

# A login that is changed and not added, and then the nights after it.
fresh
newest 1.39.0
does 1.39.0 migrates no-page-service edits
run vaultwarden
check "a changed login keeps the new programs too" version_is 1.39.0
check "with the change" value_is "$data" "SELECT password FROM ciphers WHERE uuid = 'id-1'" made-up-word-new
check "which is told as one since the update" tells_loss "$(folder_of taken)" ciphers
check "the next night has nothing newer" not run vaultwarden
check "and does not say that all is well" result bad 'the running version does not get well'
does 1.39.0 migrates dead
systemctl --user stop vaultwarden.service
newest 1.39.1
does 1.39.1 migrates empty
check "a later version is refused when it and the broken one show no logins" not run vaultwarden
check "and that is told" result bad 'the new version does not show all logins'
newest 1.39.2
does 1.39.2 migrates half
check "so is one that shows a part of them" not run vaultwarden
check "and that is told too" result bad 'the new version does not show all logins'
newest 1.39.3
does 1.39.3 migrates
check "a later one takes the place of the broken one" run vaultwarden
check "and runs" version_is 1.39.3
check "with every login" all_there
check "nothing is left" tidy
check "nor a note of the broken one" [ ! -e "$state/update-stayed" ]

# A version that had to stay and gets well.
fresh
newest 1.39.0
does 1.39.0 migrates no-page-service edits
run vaultwarden
check "a version that had to stay is refused" grep -qx 'vaultwarden 1.39.0' "$state/update-refused"
systemctl --user stop vaultwarden.service
does 1.39.0 migrates
boot
echo 1 >"$work/rebuilt"
check "well again, and built again, it is taken" run vaultwarden
check "and that is told" result ok 'the same versions, built again'
check "nothing is refused" [ ! -e "$state/update-refused" ]
fresh
newest 1.39.0
does 1.39.0 migrates no-page-service edits
run vaultwarden
newest 1.39.1
does 1.39.1 migrates dead-second
run vaultwarden
check "a version after it is refused too" grep -qx 'vaultwarden 1.39.1' "$state/update-refused"
systemctl --user stop vaultwarden.service
does 1.39.0 migrates
boot
run vaultwarden
check "and stays so when the first is well again" result bad 'are not tried again'
check "which is not named any more" [ ! -e "$state/update-stayed" ]

# A version that removes a login or files as the service, and ends or runs on. It is told as long as the
# data from before is there.
while read -r behaviour lost now stays; do
    fresh
    newest 1.39.0
    does 1.39.0 "${behaviour//,/ }"
    run vaultwarden
    [ "$stays" = 1.39.0 ] && word=taken || word=undone
    kept=$(folder_of $word)
    check "$behaviour: $stays runs" version_is "$stays"
    check "$behaviour: what is gone is told, and where it is" tells_loss "$kept" "$lost"
    check "$behaviour: the run itself says so" grep -qF "in $lost. The data from before stays for 7 days in ~/${kept#"$HOME/"}" "$work/out"
    check "$behaviour: the file is there" [ -e "$kept/data/attachments/id-1/file-1" ]
    check "$behaviour: so is the login" value_is "$kept/data" "SELECT name FROM ciphers WHERE uuid = 'id-2'" second
    check "$behaviour: the data lost the one or the other" \
        [ "$(value "$data" "SELECT count(*) FROM ciphers WHERE uuid = 'id-2'"):$(ls "$data/attachments" 2>/dev/null)" = "$now" ]
    check "$behaviour: nothing else is left" tidy
    run vaultwarden
    check "$behaviour: it is told on the next night" tells_loss "$kept" "$lost"
    [ $word = undone ] || check "$behaviour: on which all else is well" result ok 'the programs are the newest'
    age "$kept" 6
    run vaultwarden
    check "$behaviour: and as long as the data stays" tells_loss "$kept" "$lost"
    age "$kept" 7
    run vaultwarden
    check "$behaviour: which is 7 days" [ ! -e "$kept" ]
done <<'CASES'
eats,no-page-service,saves ciphers 0:id-1 1.38.0
eats,no-page-service,signs-in ciphers 0:id-1 1.38.0
migrates,eats ciphers 0:id-1 1.39.0
removes-files-service files-of-attachments 1: 1.39.0
migrates,removes-files-service files-of-attachments 1: 1.39.0
CASES
# A way back that brings the data although the old programs can read what is there, killed.
for step in 'mv -T *put-back */vaultwarden' 'ln */current'; do
    fresh
    save before
    newest 1.39.0
    does 1.39.0 dead-eats
    [[ $step == mv* ]] || step="ln *$(readlink "$state/current") */current"
    echo "$step" >"$work/kill-before"
    run vaultwarden
    check "killed before ${step%% *} on the way back from a loss" [ "$code" -eq 137 ]
    boot
    run --settle vaultwarden
    stays_at 1.38.0 "killed before ${step%% *} on the way back from a loss" 0
    check "killed before ${step%% *} on the way back from a loss: nothing is told as lost" no_loss
done
# A disk that is full by the time the data should come back.
sed -i '2i if [ -e "$WORK/full" ] \&\& [[ "$*" == *put-back.new* ]]; then echo "cp: No space left on device" >\&2; exit 1; fi' "$work/tools/cp"
fresh
newest 1.39.0
does 1.39.0 dead-eats
: >"$work/full"
run vaultwarden
check 'a full disk on the way back from a loss: the old version runs' version_is 1.38.0
check 'a full disk on the way back from a loss: it is told' tells_loss "$(folder_of undone)" ciphers
check 'a full disk on the way back from a loss: nothing is left' tidy
fresh
newest 1.39.0
does 1.39.0 migrates eats then-ends
: >"$work/full"
run vaultwarden
check 'a full disk after a migration: the way back waits for room' [ -n "$(folder_of open)" ]
rm "$work/full"
run vaultwarden
check 'a full disk after a migration: with room, the old version runs' version_is 1.38.0
check 'a full disk after a migration: with every login' all_there
fresh
newest 1.39.0
does 1.39.0 migrates eats
run vaultwarden
kept=$(folder_of taken)
newest 1.40.0
does 1.40.0 migrates
run vaultwarden
check "the next version has its own way back" leads_back_to 1.39.0
check "and leaves the data with the login" value_is "$kept/data" "SELECT name FROM ciphers WHERE uuid = 'id-2'" second
check "which is still told" tells_loss "$kept" ciphers
cp -a "$kept" "$data.updates/9000000000"
check "a second loss is counted" tells_loss "$kept" 'ciphers (and 1 more there)'

# When room is short, at the first look and at the second. Each copy stays its 7 days.
fresh
newest 1.39.0
does 1.39.0 migrates
run vaultwarden
cp -a "$(folder_of taken)" "$data.updates/1000000001"
sed -i 's/^taken/undone/' "$data.updates/1000000001/state"
for free in $((3 * 1024 ** 3 - 1)) $((3 * 1024 ** 3)); do
    [ "$free" -lt $((3 * 1024 ** 3)) ] || newest 1.40.0
    echo "$free" >"$work/free"
    check "with $free bytes free nothing is updated" not run vaultwarden
    check "with $free bytes free: that is told" result bad 'not updated: less than 4 GB of disk space is free'
    check "with $free bytes free: each copy stays" [ "$(copies)" = 2 ]
done
echo 90000000000 >"$work/free"
check "and the way back leads on" run --back vaultwarden

# A server of the check that does not end when it is told to.
fresh
newest 1.39.0
does 1.39.0 migrates deaf
began=$SECONDS
check "a server that is deaf is ended" run vaultwarden
check "soon" [ $((SECONDS - began)) -lt 60 ]
check "and the service runs" version_is 1.39.0
only_the_service_runs() {
    ! pgrep -f "$lapis/vaultwarden/start --check" >/dev/null && [ "$(pgrep -fc "$work/store/.*/bin/vaultwarden")" = 1 ]
}
for behaviour in 'migrates' 'migrates deaf'; do
    fresh
    newest 1.39.0
    does 1.39.0 $behaviour
    run vaultwarden &
    runner=$!
    for _ in $(seq 1500); do
        [ "$(grep -c '^1.39.0 check' "$work/starts")" -lt 3 ] || break
        sleep 0.02
    done
    kill -KILL "$(cat "$work/lane-pid")"
    wait "$runner" 2>/dev/null
    began=$SECONDS
    check "killed during the second check ($behaviour): --settle is content" run --settle vaultwarden
    check "killed during the second check ($behaviour): soon" [ $((SECONDS - began)) -lt 40 ]
    check "killed during the second check ($behaviour): the old version runs" version_is 1.38.0
    check "killed during the second check ($behaviour): with every login" all_there
    check "killed during the second check ($behaviour): nothing is left" tidy
    check "killed during the second check ($behaviour): only the service runs" only_the_service_runs
done

# Near the end of its time a failure says nothing about the version.
fresh
newest 1.39.0
does 1.39.0 dead-second
sed -i 's/^stopped_for=900 /stopped_for=50 /' "$lane"
run vaultwarden
stays_at 1.38.0 'a check without time'
check "a version is not blamed for it" [ ! -e "$state/update-refused" ]
sed -i 's/^stopped_for=50 /stopped_for=900 /' "$lane"

# ---- going back on request ----

for behaviour in '' migrates; do
    fresh
    newest 1.39.0
    does 1.39.0 $behaviour
    run vaultwarden
    [ -n "$behaviour" ] || save after
    # A sign-in, and what the server does by itself with a send that is past its time.
    ask /sign-in
    change "DELETE FROM sends WHERE uuid = 'send-1'"
    rm -r "$data/sends/send-1"
    check "back '$behaviour'" run --back vaultwarden
    check "back '$behaviour': the old version runs" version_is 1.38.0
    check "back '$behaviour': with every login" all_there
    check "back '$behaviour': it is told" result note 'went back on request to: vaultwarden 1.38.0'
    check "back '$behaviour': no loss is told" no_loss
    check "back '$behaviour': the data from before each stop stays" [ "$(copies)" = 2 ]
    check "back '$behaviour': nothing is left" tidy
    check "back '$behaviour': no wrong pair" nothing_wrong
    newest 1.39.0 2026.11.3
    run vaultwarden
    check "back '$behaviour': the next run leaves it so, also with another bw" version_is 1.38.0
    check "back '$behaviour': a second time there is nothing" not run --back vaultwarden
done
for change in 'a new file' 'a file that is gone' "INSERT INTO ciphers (uuid, name) VALUES ('id-9', 'after')" "UPDATE ciphers SET password = 'made-up-word-new' WHERE uuid = 'id-1'" \
    "DELETE FROM ciphers WHERE uuid = 'id-1'" "INSERT INTO collections VALUES ('made-up')" "DELETE FROM sends WHERE uuid = 'send-2'" \
    "INSERT INTO org_policies VALUES ('made-up')" "UPDATE twofactor SET data = json_insert(data, '\$[1]', json('{\"name\":\"another\"}')) WHERE atype = 7"; do
    fresh
    newest 1.39.0
    does 1.39.0 migrates
    run vaultwarden
    case $change in
        'a new file') echo made-up >"$data/attachments/id-1/file-9" ;;
        'a file that is gone') rm "$data/sends/send-2/file-3" ;;
        *) change "$change" ;;
    esac
    [[ $change == *twofactor* || $change == *org_policies* ]] || change "UPDATE users SET updated_at = '2026-02-02 00:00:00'"
    check "back past '$change' is refused" not run --back vaultwarden
    check "and that is told" result bad 'logins were changed since the update'
    check "the new version runs" version_is 1.39.0
    check "it is not refused from then on" [ ! -e "$state/update-refused" ]
    check "and the way back stays" leads_back_to 1.38.0
    check "nothing else is left" tidy
done
fresh
newest 1.39.0
run vaultwarden
change "UPDATE ciphers SET password = 'made-up-word-new' WHERE uuid = 'id-1'"
kept=$(folder_of taken)
age "$kept" 6
check "back where the old programs can read the data" run --back vaultwarden
check "the change stays" value_is "$data" "SELECT password FROM ciphers WHERE uuid = 'id-1'" made-up-word-new
check "and so does the data from before the update, which is named" tells_loss "$kept" ciphers
check "for 7 days from now on" [ "$(cut -d ' ' -f 2 "$kept/state")" -gt $((EPOCHSECONDS + 7 * 86400 - 60)) ]
check "with what was there" value_is "$kept/data" "SELECT password FROM ciphers WHERE uuid = 'id-1'" made-up-word-1

# What the version did by itself does not hinder --back.
fresh
newest 1.39.0
does 1.39.0 migrates eats
run vaultwarden
check "back from a version that removed a login" run --back vaultwarden
check "it runs" version_is 1.38.0
check "with that login" all_there
check "which is not told as lost any more" no_loss
# Nor does data that cannot be read any more.
for behaviour in '' dead-service; do
    fresh
    newest 1.39.0
    does 1.39.0 migrates
    run vaultwarden
    systemctl --user stop vaultwarden.service
    echo made-up >"$data/db.sqlite3"
    rm -f "$data/db.sqlite3-"*
    does 1.38.0 $behaviour
    run --back vaultwarden
    [ -z "$behaviour" ] && now=1.38.0 word=taken || now=1.39.0 word=undone
    check "back from ruined data '$behaviour': $now runs" version_is $now
    check "back from ruined data '$behaviour': with every login" all_there
    check "back from ruined data '$behaviour': the other is kept" grep -qx made-up "$(folder_of $word)/after/db.sqlite3"
    check "back from ruined data '$behaviour': and told" tells_loss "$(folder_of $word)" tables-that-cannot-be-read
done

fresh
newest 1.39.0
run vaultwarden
systemctl --user stop vaultwarden.service
: >"$data/db.sqlite3"
rm -f "$data/db.sqlite3-"*
check "back from an empty file" run --back vaultwarden
check "back from an empty file: with every login" all_there
check "back from an empty file: and told" tells_loss "$(folder_of taken)" tables-that-cannot-be-read

# Older programs that do not get well when --back brings them.
for behaviour in '' migrates; do
    fresh
    newest 1.39.0
    does 1.39.0 $behaviour
    run vaultwarden
    [ -n "$behaviour" ] || save after
    does 1.38.0 dead-service
    check "back '$behaviour' to a broken version" not run --back vaultwarden
    check "back '$behaviour' to a broken version: it had started" grep -q '^1.38.0 service' "$work/starts"
    check "back '$behaviour' to a broken version: the new one runs again" version_is 1.39.0
    check "back '$behaviour' to a broken version: with every login" all_there
    check "back '$behaviour' to a broken version: it is told" result bad 'not gone back: the programs from before the update do not get well'
    check "back '$behaviour' to a broken version: no loss" no_loss
    check "back '$behaviour' to a broken version: nothing is left" tidy
    check "back '$behaviour' to a broken version: no wrong pair" nothing_wrong
    check "back '$behaviour' to a broken version: the next night all is well" run vaultwarden
    does 1.38.0
    check "back '$behaviour' to a broken version: the way is still there" run --back vaultwarden
    check "back '$behaviour' to a broken version: and leads to it" version_is 1.38.0
done

fresh
newest 1.39.0
run vaultwarden
save after
does 1.38.0 dead-eats
check "back to a version that removes a login and ends" not run --back vaultwarden
check "back to a version that removes a login and ends: the new one runs again" version_is 1.39.0
check "back to a version that removes a login and ends: with every login" all_there
check "back to a version that removes a login and ends: no loss" no_loss
check "back to a version that removes a login and ends: nothing is left" tidy

# The nights after a change of Vaultwarden's version.
fresh
newest 1.39.0
does 1.39.0 migrates
run vaultwarden
newest 1.39.0 2026.11.3
check "a newer bw is taken" run vaultwarden
check "the way back stays that of the last version" leads_back_to 1.38.0 "$(folder_of taken 2)"
check "nothing is left" tidy
newest 1.40.0 2026.11.3
does 1.40.0 migrates dead-service
run vaultwarden
check "back, also after an update that failed" run --back vaultwarden
check "it leads to the first version" version_is 1.38.0
check "with every login" all_there
check "each run has its folder" [ "$(copies)" = 4 ]
check "and nothing else is left" tidy
check "and says so" result note 'went back on request to: vaultwarden 1.38.0,bitwarden-cli 2026.11.2'
fresh
newest 1.39.0
does 1.39.0 migrates
run vaultwarden
newest 1.40.0
does 1.40.0 migrates
run vaultwarden
check "the next version replaces the way back" leads_back_to 1.39.0
fresh
newest 1.38.0 2026.11.3
run vaultwarden
check "a newer bw alone can go back too" run --back vaultwarden
check "and says that Vaultwarden stays" \
    result note "went back on request to: bitwarden-cli 2026.11.2. Vaultwarden's own version stays 1.38.0"

# A pre-release is older than its release.
fresh
newest 1.39.0-rc1
run vaultwarden
check "a pre-release runs" version_is 1.39.0-rc1
newest 1.39.0
check "its release is taken" run vaultwarden
check "and runs" version_is 1.39.0
newest 1.39.0-rc2
run vaultwarden
check "the way round is refused" result note 'vaultwarden 1.39.0-rc2 is older than the running 1.39.0'

# A backup that is at work.
fresh
newest 1.39.0
flock "$state/backup.lock" sleep 60 &
holder=$!
run vaultwarden &
runner=$!
for _ in $(seq 1500); do
    [ ! -e "$(echo "$data.updates/"*/versions)" ] || break
    sleep 0.02
done
sleep 1
check "the service is not stopped during a backup" not was_stopped
check "nor is an update open" [ ! -e "$(echo "$data.updates/"*/state)" ]
pkill -P "$holder"
wait "$holder" 2>/dev/null
wait "$runner"
check "after it the new version runs" version_is 1.39.0

# ---- what stops a run ----

# <what> <level> <text> <command>...
stops() {
    fresh
    newest 1.39.0
    "${@:4}"
    run vaultwarden
    stays_at 1.38.0 "$1" "$([ "$2" = bad ] && echo 1 || echo 0)"
    check "$1: it is told" result "$2" "$3"
    check "$1: the service was not stopped" not was_stopped
}
stops 'no network' bad 'cannot be looked up' touch "$work/offline"
stops 'a failed build' bad 'cannot be fetched or built' touch "$work/build-fails"
stops 'a full disk' bad 'of disk space is free' eval 'echo 3000000000 >"$work/free"'
stops 'an older package' note 'bitwarden-cli 2026.9.0 is older than the running 2026.11.2' newest 1.39.0 2026.9.0
stops 'a version that nixpkgs has not built' note 'waiting until nixpkgs has built vaultwarden-9.9.9' touch "$work/not-built"
stops 'a bw that does not run' bad 'bw does not run' touch "$work/bw-is-broken"
stops 'a sealed value that does not fit' bad 'the running version, tried on a copy, does not give its logins' eval 'echo 1 >"$work/logins-code"'
stops 'a backup that failed' bad 'the backup before it failed' eval 'echo 20 >"$work/backup-code"; echo "\"made up\"" >"$work/backup-error"'
stops 'a backup that broke off' bad 'the backup before it broke off' eval 'echo 1 >"$work/backup-code"'
for name in offline full; do
    check "a failed run is bad in the health file" says update bad
done
fresh
newest 1.39.0
echo 20 >"$work/backup-code"
check "a backup that only a place did not take is enough" run vaultwarden
check "and the new version runs" version_is 1.39.0

fresh
newest 1.39.0
rm "$sealed/bw-master-password.plain"
check "without the sealed master password" run vaultwarden
check "it is taken after the count alone" version_is 1.39.0
check "and that is told" result note 'no login was read, because'
check "logins is not called" [ ! -e "$work/logins-calls" ]
fresh
newest 1.39.0
python3 -c 'import sqlite3, sys; d = sqlite3.connect(sys.argv[1]); d.execute("UPDATE ciphers SET name = ? WHERE uuid = ?", ("third", "id-3")); d.commit()' "$data/db.sqlite3"
saved='first second third'
check "without the login update-check" run vaultwarden
check "the names are compared, and that is told" result note 'not one login named update-check'

fresh
newest 1.39.0
systemctl --user stop vaultwarden.service
: >"$work/starts"
check "a service that somebody stopped" not run vaultwarden
check "is left alone" [ ! -s "$work/starts" ]
check "and that is told" result bad 'Vaultwarden does not run'
fresh
newest 1.39.0
touch "$work/no-systemctl"
check "without systemd's answer" not run vaultwarden
rm "$work/no-systemctl"
stays_at 1.38.0 'no answer of systemd'
fresh
newest 1.39.0
touch "$work/does-not-stop"
run vaultwarden
stays_at 1.38.0 'a service that does not stop'
check "a version is not blamed for it" [ ! -e "$state/update-refused" ]

# Two at once.
fresh
newest 1.39.0
sed -i 's/flock -w 120 /flock -w 1 /' "$lane"
before=$(cat "$state/update" 2>/dev/null)
flock "${state%/*}" sleep 20 &
holder=$!
sleep 0.3
check "beside install.sh, a restore or another lane" not run vaultwarden
check "nothing is looked for" not grep -q 'flake update' "$work/nix.log"
check "and the last result stays" [ "$(cat "$state/update" 2>/dev/null)" = "$before" ]
pkill -P "$holder"
wait "$holder" 2>/dev/null
sed -i 's/flock -w 1 /flock -w 120 /' "$lane"
for arguments in '' tunnel 'vaultwarden shared' '--other vaultwarden' ../shared; do
    # shellcheck disable=SC2086
    run $arguments
    check "'$arguments' is refused" [ "$code" -eq 2 ]
done

# A signal in the part where the service is down.
fresh
newest 1.39.0
does 1.39.0 migrates
run vaultwarden &
runner=$!
for _ in $(seq 600); do
    [ ! -e "$(echo "$data.updates/"*/state)" ] || break
    sleep 0.02
done
check "the check of the service waits meanwhile" [ -e "$state/update-mark" ]
sleep 0.3
check "it says for how long" says service note 'is being updated'
check "that of the update too" says update note 'is being looked for'
mkdir "$state/../shared"
nix --extra-experimental-features x build --out-link "$state/../shared/current" "path:$lapis#shared"
check "install.sh does not touch the lane" not bash "$lapis/install.sh" vaultwarden >"$work/out" 2>&1
check "and says why" grep -qF 'an update of vaultwarden runs' "$work/out"
kill -TERM "$(cat "$work/lane-pid")"
wait "$runner"
code=$?
stays_at 1.38.0 'a run that was ended' 143
check "and that is told" result bad 'the last run broke off'

# ---- the check of the service and of the update ----

fresh
echo $((EPOCHSECONDS - 1)) >"$state/update-mark"
check "a mark past its end is bad, although the service answers" says service bad 'did not come to its end'
echo $((EPOCHSECONDS + 5000)) >"$state/update-mark"
check "so is one that is too far ahead" says service bad 'did not come to its end'
echo made-up >"$state/update-mark"
check "and one without a time" says service bad 'did not come to its end'
rm "$state/update-mark"
check "without it the service is ok" says service ok
check "before the first run it is a note" says update note 'not updated yet'
touch -h -d '4 days ago' "$HOME/.config/systemd/user/update-vaultwarden.timer"
check "a timer that never ran is bad" says update bad 'no update of Vaultwarden ran for 4 days'
ago() { echo $((EPOCHSECONDS - $1 * 86400)); }
printf 'ok %s %s\nmade up\n' "$(ago 2)" "$(ago 2)" >"$state/update"
check "a run two days ago is ok" says update ok 'made up'
printf 'ok %s %s\nmade up\n' "$(ago 3)" "$(ago 3)" >"$state/update"
check "three days ago is bad" says update bad 'ran for 3 days'
printf 'note %s %s\nmade up\n' "$(ago 0)" "$(ago 13)" >"$state/update"
check "a note stays one" says update note 'made up'
printf 'note %s %s\nmade up\n' "$(ago 0)" "$(ago 14)" >"$state/update"
check "for 14 days" says update bad 'no newer programs for 14 days'
printf 'bad %s %s\nthe last run broke off\n' "$(ago 0)" "$(ago 1)" >"$state/update"
check "a killed run is bad" says update bad 'the last run broke off'
printf 'ok %s 0\nmade up\n' "$((EPOCHSECONDS + 9000))" >"$state/update"
check "a time to come is bad" says update bad 'clock'
echo damaged >"$state/update"
check "a damaged result is bad" says update bad damaged

# ---- the other lanes ----

mkdir -p "$lapis/made-up/units" "$lapis/made-up/checks"
printf '[Service]\nRestart=always\n' >"$lapis/made-up/units/made-up-service.service"
echo '# takes shared/current/bin/made-up' >"$lapis/made-up/start"
cat >"$lapis/made-up/checks/service" <<'STUB'
#!/usr/bin/env bash
if grep -qs "$(cat "$WORK/bad-age" 2>/dev/null || echo never)" "$HOME/.local/state/strongbox-lapis/shared/current/share/strongbox-lapis/versions"; then
    echo 'bad made up'
else
    echo 'ok made up'
fi
STUB
# Has nothing to do with the programs.
printf '#!/bin/bash\n[ -e "$WORK/other-bad" ] && echo "bad made up" || echo "ok made up"\n' >"$lapis/made-up/checks/other"
chmod +x "$lapis/made-up/checks/"*
for program in age-keygen rclone cloudflared pasta bwrap ssh pwsh; do cp "$work/parts/age" "$work/parts/$program"; done
shared_age() { sed -n 's/^age //p' "$state/../shared/current/share/strongbox-lapis/versions"; }
age_is() { [ "$(shared_age)" = "$1" ] || { echo "  $(shared_age)"; return 1; }; }
# <the version of age with which the service is not well>
fresh_shared() {
    fresh
    mkdir "$state/../shared"
    nix --extra-experimental-features x build --out-link "$state/../shared/current" "path:$lapis#shared"
    first=$(readlink "$state/../shared/current")
    updates=${data%/*}/shared.updates
    sed 's/age 1.4.0/age 1.5.0/' "$lapis/flake.lock" >"$work/newest.lock"
    echo "age $1" >"$work/bad-age"
}
for bad in never 1.5.0; do
    fresh_shared $bad
    if [ $bad = never ]; then
        check "shared: a good set" run shared
        check "shared: is there" age_is 1.5.0
        check "shared: what uses it was restarted with it" [ "$(cat "$work/restarts")" = "$(readlink "$state/../shared/current")" ]
        check "shared: the way back is kept" [ "$(readlink "$updates/"*/old)" = "$first" ]
        check "shared: back" run --back shared
        check "shared: to the first" age_is 1.4.0
        check "shared: which had no lock file of its own" [ ! -e "$state/../shared/flake.lock" ]
        check "shared: a second time there is nothing" not run --back shared
    else
        check "shared: a set with which a service is not well" not run shared
        check "shared: is taken back" age_is 1.4.0
        check "shared: the service has the old one again" [ "$(tail -n 1 "$work/restarts")" = "$first" ]
        check "shared: and has no lock file of its own" [ ! -e "$state/../shared/flake.lock" ]
        check "shared: no folder is left" [ -z "$(ls "$updates")" ]
    fi
    check "shared: Vaultwarden is left alone" not was_stopped
    check "shared: nothing is open" not grep -qs '^open' "$updates/"*/state
done
# Beside a check that is bad for another reason.
fresh_shared never
touch "$work/other-bad"
check "shared: a set is taken beside a check that was bad before" run shared
check "shared: and --back works beside it" run --back shared
check "shared: to the first set" age_is 1.4.0
# A run that was killed is judged by what it knew.
for bad in never 1.5.0; do
    fresh_shared $bad
    if [ $bad = never ]; then touch "$work/other-bad"; now=1.5.0; else now=1.4.0; fi
    echo '* restart made-up-*' >"$work/kill-before"
    run shared
    check "shared, killed: with the new set" age_is 1.5.0
    [ $bad = never ] || touch "$work/made-up-down"
    run --settle shared
    check "shared, killed: $now stays" age_is $now
    check "shared, killed: nothing is open" not grep -qs '^open' "$updates/"*/state
done
rm -r "$lapis/made-up"

fi

# ---- a kill before each step ----

# As settle-vaultwarden.service names them.
meets_a_condition() {
    local file
    while read -r file; do
        ! compgen -G "${file/\%h/$HOME}" >/dev/null || return 0
    done < <(sed -nE 's/^ConditionPathExists(Glob)?=\|//p' "$lapis/vaultwarden/units/settle-vaultwarden.service")
    return 1
}
installed() { sed -n 's/^vaultwarden //p' "$state/current/share/strongbox-lapis/versions"; }
# Whether the login that `eats` removes is there, or the health file tells where it is.
told() {
    if [ "$(value "$data" "SELECT count(*) FROM ciphers WHERE uuid = 'id-2'")" = 1 ]; then
        no_loss
    else
        tells_loss "$(grep -lE '^[a-z]+ [0-9]+ +[^ ]' "$data.updates/"*/state | sort | head -n 1 | sed 's|/state$||')" ciphers
    fi
}
# From when on that login is not expected.
eaten() { ! grep -qsw eats "$work/behaviour/$(installed)" || saved=${saved/ second/}; }
# <first|second|undone|back> <version that it brings> [its behaviour] Runs an update or --back once, and
# then goes on from what was there before each of its steps. All but the first begin with 1.39.0, which has
# a lock file of its own and a way back. With `power` everything has ended and the run-time folder is
# empty: the service starts, and then settle-vaultwarden.service on its conditions. With `process` only
# the lane has ended, and its unit settles it.
kill_everywhere() {
    local first='' steps at how hows='power process' label expected now before='' tried=' ' kept
    loud=''
    fresh
    save before
    if [ "$1" != first ]; then
        newest 1.39.0
        does 1.39.0 migrates
        run vaultwarden
        [ "$1" = back ] || save between
        check "$1: it begins with 1.39.0" version_is 1.39.0
    fi
    [ "$1" = back ] || { newest "$2"; does "$2" "${@:3}"; }
    kept=$saved
    rm -rf "$work/at" "$work/steps"
    mkdir "$work/at"
    echo 0 >"$work/count"
    : >"$work/recording"
    if [ "$1" = back ]; then run --back vaultwarden; else run vaultwarden; fi
    rm "$work/recording"
    steps=$(cat "$work/count")
    grep -v '^-' "$work/steps" >"$work/steps-kept"
    # Before a run is open only leftovers differ. Until the new programs are there, an update that is
    # undone is as any other.
    case $1 in
        undone) first=$(sed -n 's| ln .*/current$||p' "$work/steps-kept" | head -n 1) ;;
        *) first=$(sed -n 's| mv .*/state$||p' "$work/steps-kept" | head -n 1) ;;
    esac
    echo "  $1: steps $first to $steps"
    check "$1: the steps are counted" [ $((steps - first)) -gt 12 ]
    case $1 in undone | back) check "$1: the data from before comes back in them" grep -q 'mv .*put-back .*vaultwarden$' "$work/steps-kept" ;; esac
    for at in $([ "$1" = undone ] || echo 5 $((first / 2)) $((first - 1))) $(seq "$first" "$steps"); do
        # Some steps remove what is not there.
        now=$(cd "$work/at/$at" && find . ! -type d -printf '%P %y %s %l %T@\n' | sort | sha256sum)
        [ "$now" != "$before" ] || continue
        before=$now
        # The steps are those of the second, so each kind takes every other one.
        [ "$1" != first ] || { [ "$hows" = process ] && hows=power || hows=process; }
        for how in $hows; do
            end_service
            rm -rf "${HOME:?}" "${XDG_RUNTIME_DIR:?}" "$work/wrong"
            cp -a "$work/at/$at/home" "$HOME"
            cp -a "$work/at/$at/run" "$XDG_RUNTIME_DIR"
            saved=$kept
            label="$1, $how, killed before $(sed -n "${at}p" "$work/steps-kept" | sed 's|/[^ ]*/||g')"
            expected=''
            [ "$1" != undone ] || expected=1.39.0
            if [ "$how" = power ]; then
                find "$XDG_RUNTIME_DIR" -mindepth 1 -delete
                check "$label: the service starts" boot
                eaten
                check "$label: with every login" all_there
                if [ "$1" != undone ]; then
                    save booted
                elif [ $((at % 3)) -eq 0 ]; then
                    # Then the new version has to stay where it runs, although it is broken.
                    save booted
                    expected=$(installed)
                fi
                if meets_a_condition; then run --settle vaultwarden; else code=0; fi
            else
                [ ! -e "$work/at/$at/service-runs" ] || boot
                run --settle vaultwarden
            fi
            eaten
            check "$label: every login is there" all_there
            check "$label: nothing is open, and each folder holds one run" tidy
            check "$label: no wrong pair of programs and data" nothing_wrong
            check "$label: a loss is told, and nothing else as one" told
            if [ "$1 $(installed)" = "undone $2" ]; then
                check "$label: the broken version stays only for a login" [ "$expected" = "$2" ]
                check "$label: and that is told" says update bad 'the new programs stay'
            else
                check "$label: the service is well" says service ok
                check "$label: --settle is content" [ "$code" -eq 0 ]
            fi
            check "$label: the version" version_is "${expected:-$(installed)}"
            # The next run finds one of a few states.
            now=$how-$(installed)-$({ ls -A "$state" "${data%/*}"; grep -ho '^[a-z]*' "$data.updates/"*/state; ls -A "$data.updates/"*/; } 2>/dev/null |
                grep -v /| sha256sum | cut -c 1-12)
            [[ $tried != *" $now "* ]] || continue
            tried+="$now "
            # The way back leads to programs and data of one run, also after a login that would be lost.
            [ "$how" = process ] || save settled
            run vaultwarden
            eaten
            check "$label: the next run loses nothing" all_there
            check "$label: and leaves nothing" tidy
            check "$label: and no wrong pair" nothing_wrong
            check "$label: a loss is told on that night too" told
            case $1 in first | second) check "$label: the new version runs in the end" version_is "$2" ;; esac
            run --back vaultwarden
            check "$label: --back loses nothing" all_there
            check "$label: --back leaves nothing" tidy
            check "$label: --back makes no wrong pair" nothing_wrong
            check "$label: --back leaves programs with their lock file" version_is "$(installed)"
            check "$label: a loss is told after --back too" told
        done
    done
    echo "  $1: the next run was tried from $(wc -w <<<"$tried") states"
}
if [ "$1" = kills ]; then
    kill_everywhere first 1.39.0 migrates stamps
    kill_everywhere second 1.40.0 migrates eats
    kill_everywhere undone 1.40.0 migrates further stamps rewrites no-page-service
    kill_everywhere back 1.38.0
fi

check "$1: no login, address or word of a login was ever printed" not grep -qE 'made-up-(word|name)|mail.example|vault.example' "$work/all-output"
echo "  $1: $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
