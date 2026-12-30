#!/usr/bin/env bash
# Runs `start` from a copied checkout with stand-ins for Vaultwarden, sqlite3, systemctl and
# systemd-creds, and with the real openssl. vaultwarden-real.test.sh uses the real Vaultwarden.
set -u
unset INVOCATION_ID RUNTIME_DIRECTORY
source=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis" && pwd) || exit 1

work=$(mktemp -d) || exit 1
running=()
clean_up() {
    for pid in ${running[@]+"${running[@]}"}; do kill -KILL "$pid" 2>/dev/null; done
    pkill -KILL -f "$work/" 2>/dev/null
    rm -rf "${work:?}"
}
trap clean_up EXIT
mkdir "$work/tools" "$work/tmp" "$work/set" "$work/set/bin"
export WORK=$work TMPDIR=$work/tmp
lapis=$work/checkout/deploy/lapis
export START=$lapis/vaultwarden/start
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
fixed=$port

# The real openssl, with a record of its arguments.
cat >"$work/set/bin/openssl" <<STUB
#!/bin/bash
printf '%s\n' "\$@" >>"$work/openssl-arguments"
exec "$(command -v openssl)" "\$@"
STUB
# Gets no environment but the one of `start`, so the folder stands in the text.
cat >"$work/set/bin/vaultwarden" <<STUB
#!/usr/bin/python3
work = "$work"
STUB
cat >>"$work/set/bin/vaultwarden" <<'STUB'
import http.server, os, re, signal, sqlite3, ssl, sys, time

with open(work + "/environment", "w") as file:
    file.writelines(f"{name}={value}\n" for name, value in os.environ.items())
say = lambda text: (sys.stdout.write(text), sys.stdout.flush())
stamp = lambda target, level: time.strftime("[%Y-%m-%d %H:%M:%S.000]") + f"[{target}][{level}] "
say("| Starting Vaultwarden |\n")
data = os.environ["DATA_FOLDER"]
database = sqlite3.connect(data + "/db.sqlite3", isolation_level=None)
database.execute("CREATE TABLE IF NOT EXISTS users (email TEXT)")

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/say":
            say(open(work + "/say").read().replace("NOW", time.strftime("%Y-%m-%d %H:%M:%S.000")))
        if self.path == "/register":
            database.execute("INSERT INTO users VALUES ('made-up@example.com')")
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()
    def log_message(self, *arguments):
        pass

files = re.fullmatch(r'\{certs="(.+)",key="(.+)"\}', os.environ["ROCKET_TLS"])
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(files[1], files[2])
try:
    server = http.server.HTTPServer((os.environ["ROCKET_ADDRESS"], int(os.environ["ROCKET_PORT"])), Handler)
except OSError:
    sys.exit("Error: the port is in use")
server.socket = context.wrap_socket(server.socket, server_side=True)
def end(*arguments):
    say(stamp("vaultwarden", "INFO") + "ended\n")
    os._exit(0)
signal.signal(signal.SIGTERM, end)
say(stamp("start", "INFO") + f"Rocket has launched from https://127.0.0.1:{os.environ['ROCKET_PORT']}\n")
while True:
    server.handle_request()
STUB
cat >"$work/set/bin/sqlite3" <<'STUB'
#!/usr/bin/python3
import sqlite3, sys
try:
    print(sqlite3.connect(sys.argv[-2]).execute(sys.argv[-1]).fetchone()[0])
except sqlite3.Error as error:
    sys.exit(str(error))
STUB
# TUNNEL is the state of the tunnel's unit. The unit that opens sign-ups is run as systemd would.
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$WORK/calls"
state=$WORK/opening
case "$*" in
    '--user is-active strongbox-tunnel.service') echo "${TUNNEL-inactive}" ;;
    '--user is-active vaultwarden-open-signups.service') cat "$state" 2>/dev/null || echo inactive ;;
    '--user show -p InvocationID --value vaultwarden-open-signups.service') cat "$WORK/invocation" 2>/dev/null ;;
    '--user start vaultwarden-open-signups.service')
        echo made-up-invocation >"$WORK/invocation"
        echo active >"$state"
        (
            TUNNEL=${TUNNEL_LATER-${TUNNEL-inactive}} INVOCATION_ID=made-up-invocation \
                "$START" --open-signups >>"$WORK/unit" 2>&1 &
            echo $! >"$WORK/unit-pid"
            wait $! && echo inactive >"$state" || echo failed >"$state"
        ) </dev/null >/dev/null 2>&1 &
        until [ -s "$WORK/unit-pid" ]; do sleep 0.05; done
        ;;
    '--user stop vaultwarden-open-signups.service')
        [ "$(cat "$state")" = active ] || exit 0
        kill "$(cat "$WORK/unit-pid")"
        while [ "$(cat "$state")" = active ]; do sleep 0.05; done
        ;;
esac
STUB
# SEAL: broken does not encrypt, kill ends `start` meanwhile, none cannot seal at all.
cat >"$work/tools/systemd-creds" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = --help ]; then
    [ "${SEAL-}" = none ] || echo '   --user   Select user-scoped credential encryption'
    exit 0
fi
if [ "$1" = encrypt ]; then
    case "${SEAL-}" in
        broken) cat >/dev/null; exit 1 ;;
        kill) cat >/dev/null; kill -KILL "$(cat "$WORK/start-pid")"; exit 1 ;;
    esac
    for process in /proc/[0-9]*; do
        tr '\0' ' ' <"$process/cmdline"
        echo
        tr '\0' '\n' <"$process/environ"
    done >>"$WORK/processes" 2>/dev/null
    printf 'stand-in:%s' "$(base64 -w0 | rev)"
else
    sealed=$(cat "${@: -2:1}")
    printf '%s' "${sealed#stand-in:}" | rev | base64 -d
fi
STUB
chmod +x "$work/tools/"* "$work/set/bin/"*
export PATH=$work/tools:$PATH

passed=0 failed=0
check() {
    if "${@:2}"; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "  not ok: $1"
    fi
}
not() { ! "$@"; }
fresh() {
    rm -rf "${work:?}/checkout"
    mkdir -p "$lapis"
    cp -r "$source/shared" "$source/vaultwarden" "$lapis/"
    chmod +x "$START" "$lapis/shared/"*-secret
    chmod -x "$lapis/vaultwarden/units/"*
    port=$fixed
    echo "$port" >"$lapis/vaultwarden/port"
    rm -f "$work/"{openssl-arguments,environment,calls,opening,invocation,unit,unit-pid,processes,say}
    HOME=$(mktemp -d "$work/home.XXXXXX") || exit 1
    XDG_RUNTIME_DIR=$(mktemp -d "$work/run.XXXXXX") || exit 1
    export HOME XDG_RUNTIME_DIR
    config=$HOME/.config/strongbox-lapis/config.env
    sealed=$HOME/.config/strongbox-lapis/sealed/vaultwarden-tls-key
    data=$HOME/.local/share/strongbox-lapis/vaultwarden
    tls=$HOME/.local/share/strongbox-lapis/tls
    state=$HOME/.local/state/strongbox-lapis/vaultwarden
    log=$state/vaultwarden.log
    opened=$XDG_RUNTIME_DIR/strongbox-vaultwarden/tls.key
    mkdir -p "$state" "$HOME/.config/strongbox-lapis"
    ln -s "$work/set" "$state/current"
    echo 'DOMAIN=https://vault.example' >"$config"
}
# Changes one of the limits at the top of `start`.
limit() { sed -i "s/^$1=.*/$1=$2/" "$START"; }
ask() { curl -s -m 5 -o /dev/null -w '%{http_code}' --cacert "$tls/ca.pem" "https://localhost:$port$1"; }
alive() { [ "$(ask /alive)" = 200 ]; }
soon() {
    local _
    for _ in $(seq 100); do
        ! "$@" || return 0
        sleep 0.1
    done
    return 1
}
# In the background, until it answers or ends.
start() {
    port=$fixed
    "$START" "$@" >"$work/out" 2>"$work/err" &
    pid=$!
    running+=("$pid")
    echo "$pid" >"$work/start-pid"
    for _ in $(seq 150); do
        kill -0 "$pid" 2>/dev/null || break
        ! alive || return 0
        sleep 0.1
    done
    wait "$pid" 2>/dev/null
    code=$?
    return 1
}
gone() { ! kill -0 "$pid" 2>/dev/null; }
stop() {
    kill "$pid"
    wait "$pid" 2>/dev/null
    code=$?
}
refused() { ! start "$@" && [ "$code" -ne 0 ]; }
says() { grep -qF -- "$1" "$work/err"; }
sets() { grep -qxF -- "$1" "$work/environment"; }
logged() { grep -qF -- "$1" "$log"; }
say() {
    cat >"$work/say"
    ask /say >/dev/null
}
print_of() { openssl x509 -in "$1" -noout -fingerprint 2>&1; }

# What Vaultwarden gets.
fresh
mkdir "$work/elsewhere"
echo 'SIGNUPS_ALLOWED=true' >"$work/elsewhere/.env"
printf '[default]\naddress = "0.0.0.0"\n' >"$work/elsewhere/Rocket.toml"
cd "$work/elsewhere" || exit 1
export SIGNUPS_ALLOWED=true ADMIN_TOKEN=made-up SIGNUPS_DOMAINS_WHITELIST=example.com ROCKET_ADDRESS=0.0.0.0 \
    ADMIN_TOKEN_FILE=/made-up ROCKET_PROFILE=debug CONFIG_FILE=/made-up INVITATIONS_ALLOWED=true
check "it starts" start
unset SIGNUPS_ALLOWED ADMIN_TOKEN SIGNUPS_DOMAINS_WHITELIST ROCKET_ADDRESS ADMIN_TOKEN_FILE ROCKET_PROFILE CONFIG_FILE INVITATIONS_ALLOWED
cd / || exit 1
runtime=$XDG_RUNTIME_DIR/strongbox-vaultwarden
sort >"$work/expected" <<SETTINGS
DATA_FOLDER=$data
DISABLE_ICON_DOWNLOAD=true
DOMAIN=https://vault.example
ENV_FILE=/dev/null
INVITATIONS_ALLOWED=false
IP_HEADER=CF-Connecting-IP
IP_HEADER_TRUSTED_PROXIES=127.0.0.1
LOGIN_RATELIMIT_MAX_BURST=5
LOGIN_RATELIMIT_SECONDS=60
LOG_LEVEL=error,start=info
ROCKET_ADDRESS=127.0.0.1
ROCKET_CONFIG=/dev/null
ROCKET_PORT=$port
ROCKET_TLS={certs="$tls/server.pem",key="$runtime/tls.key"}
SHOW_PASSWORD_HINT=false
SIGNUPS_ALLOWED=false
WEB_VAULT_FOLDER=$work/set/share/vaultwarden/vault
SETTINGS
# Python adds LC_CTYPE by itself.
grep -v '^LC_CTYPE=' "$work/environment" | sort >"$work/seen"
check "the settings are these and no others" diff "$work/expected" "$work/seen"

# The certificate and the keys.
check "plain http gets no answer" not curl -s -m 5 -o /dev/null "http://localhost:$port/alive"
check "an unknown CA is not trusted" not curl -s -m 5 -o /dev/null "https://localhost:$port/alive"
check "the address is in the certificate too" curl -sS -m 5 -o /dev/null --cacert "$tls/ca.pem" "https://127.0.0.1:$port/alive"
check "the opened key is for this user only" [ "$(stat -c '%a %a' "$opened" | cut -d' ' -f1)" = 600 ]
check "its folder is for this user only" [ "$(stat -c %a "$runtime")" = 700 ]
check "the log is for this user only" [ "$(stat -c %a "$log")" = 600 ]
secret=$(sed -n 2p "$opened")
check "the key is there" [ ${#secret} -gt 20 ]
check "what was started is recorded" [ -s "$work/processes" ]
check "and every argument of openssl" grep -qxF genpkey "$work/openssl-arguments"
check "no private key is in an argument of openssl" not grep -qF -e "PRIVATE KEY" -e "$secret" "$work/openssl-arguments"
check "the key is nowhere else" [ "$(grep -rlF -- "$secret" "$HOME" "$XDG_RUNTIME_DIR" "$work/tmp")" = "$opened" ]
check "the key is in no argument and no environment" not grep -qF -- "$secret" "$work/processes"
check "no other key was written" not grep -rl 'PRIVATE KEY' "$HOME" "$work/tmp"
check "no private key is in the environment of a process" not grep -q 'PRIVATE KEY' "$work/processes"
check "nothing is left half made" [ "$(ls "$tls")" = $'ca.pem\nserver.pem' ]
check "a new certificate is told to the tunnel" grep -qF 'try-restart strongbox-tunnel.service' "$work/calls"
first=$(print_of "$tls/ca.pem")

stop
check "a stop ends well" [ "$code" -eq 0 ]
check "the opened key is gone after a stop" [ ! -e "$opened" ]
rm "$work/calls"
check "it starts again" start
check "with the same certificate" [ "$(print_of "$tls/ca.pem")" = "$first" ]
check "and the tunnel is left alone" not grep -qsF try-restart "$work/calls"
"$START" >"$work/out" 2>"$work/err" </dev/null
check "a taken port fails" [ $? -ne 0 ]
check "and the journal says why" says 'the port is in use'
check "while the first still answers" alive
stop

limit renew_before '$((900*86400))'
check "a certificate near its end is made again" start
second=$(print_of "$tls/ca.pem")
check "with a new CA" [ "$second" != "$first" ]
stop
SEAL=broken start
check "when sealing fails, the old certificate stays" [ "$(print_of "$tls/ca.pem")" = "$second" ]
check "and serves" alive
check "and it is said" says 'The old one is used'
stop
cp -r "$source/vaultwarden/start" "$START"
echo damaged >"$sealed"
start
check "a key that cannot be opened is made again" [ "$(print_of "$tls/ca.pem")" != "$second" ]
stop
cp "$tls/ca.pem" "$work/other.pem"
rm "$tls/server.pem"
check "a missing certificate is made again" start
stop
cp "$work/other.pem" "$tls/ca.pem"
check "certificates that do not belong together are made again" start
stop
check "with a chain that fits" openssl verify -CAfile "$tls/ca.pem" "$tls/server.pem" >/dev/null

fresh
check "without sealing it does not start" eval 'SEAL=broken refused'
check "and says so" says 'no certificate could be made'
check "and leaves no key" not grep -rl 'PRIVATE KEY' "$HOME" "$XDG_RUNTIME_DIR" "$work/tmp"
fresh
check "a kill while sealing ends it" eval 'SEAL=kill refused'
check "and leaves no key either" not grep -rl 'PRIVATE KEY' "$HOME" "$XDG_RUNTIME_DIR" "$work/tmp"
check "and the next start repairs it" start
stop

fresh
export SEAL=none
check "a device that cannot seal does not start by itself" refused
check "with --allow-plain-file it does" start --allow-plain-file
check "and keeps the key in a plain file" [ -s "$sealed.plain" ]
stop
unset SEAL

# What stops it.
fresh
rm "$config"
check "a missing config.env stops it" refused
check "with its name" says config.env
for line in '' 'DOMAIN=' 'OTHER=https://vault.example'; do
    echo "$line" >"$config"
    check "a config.env with '$line' stops it" refused
    check "with the name DOMAIN" says 'does not set DOMAIN'
done
for value in http://vault.example vault.example https://vault.example/path 'https://vault.example"'; do
    echo "DOMAIN=$value" >"$config"
    check "DOMAIN=$value stops it" refused
    check "without showing it" not says vault.example
done
printf 'DOMAIN=https://old.example\r\nDOMAIN="https://vault.example"  \n' >"$config"
check "quotes and spaces are fine" start
check "and the last line counts" sets DOMAIN=https://vault.example
stop
echo '{}' >"$data/config.json"
check "a config.json stops it" refused
check "with its name" says config.json
ln -sf /made-up "$data/config.json"
check "a link that leads nowhere too" refused
rm "$data/config.json" "$state/current"
check "missing programs stop it" refused
check "and it says what to do" says 'install.sh vaultwarden'
check "another word is refused" refused --made-up
check "two words too" refused --open-signups --allow-plain-file

# The log.
fresh
start
say <<'LINES'
[NOW][vaultwarden::api::identity][ERROR] Username or password is incorrect. Try again. IP: 192.0.2.7. Username: made up password.
[NOW][made-up][ERROR] something about made-up@example.com here
[NOW][made-up][ERROR] an error with
    made-up detail of it
[NOW][panic][ERROR] thread 'worker-1' panicked at 'made-up panic': a.rs:1
   0: made-up frame
[NOW][panic][ERROR] thread 'worker-2' panicked at 'made-up panic': a.rs:1
   0: made-up frame
[NOW][panic][ERROR] thread 'worker-1' panicked at 'another panic': b.rs:1
[NOW][made-up][ERROR] the last line
LINES
soon logged 'the last line'
check "the address of a failed sign-in is logged" logged 'Try again. IP: 192.0.2.7. Username: (hidden)'
check "what was typed as the name is not" not logged password.
check "no mail address is logged" not logged example.com
check "but the rest of its line is" logged 'something about (hidden) here'
check "lines without a time are left out" not grep -qE 'detail|frame' "$log"
check "the same panic is logged once" [ "$(grep -c 'made-up panic' "$log")" -eq 1 ]
check "and another one too" logged 'another panic'
check "the journal has the lines of the start" says 'Rocket has launched'
check "and none after it" not says 'the last line'
stop
check "the end is logged" logged ended

limit log_size 5000
start
for _ in 1 2 3 4; do
    for i in $(seq 60); do echo "[NOW][made-up][ERROR] line $i of many"; done | say
done
soon grep -q 'line 60' "$log"
check "the log stays small" [ "$(stat -c %s "$log")" -le 5000 ]
check "the older part too" [ "$(stat -c %s "$log.1")" -le 5000 ]
check "and is the only one" [ "$(ls "$state")" = $'current\nvaultwarden.log\nvaultwarden.log.1' ]
stop
limit log_size 200
check "a log that is already too large is put aside" start
stop

# Sign-ups.
fresh
sed -i 's/^        sleep 5$/        sleep 1/' "$START"
is_open() {
    port=$(sed -n 's/^Sign-ups open at https:\/\/localhost:\([0-9]*\) .*/\1/p' "$work/out")
    [ -n "$port" ] && [ "$(cat "$work/opening" 2>/dev/null)" = active ] && alive
}
# Runs `start --open-signups` as a person would, until it ends or sign-ups are open.
person() {
    : >"$work/out"
    "$START" --open-signups >"$work/out" 2>"$work/err" &
    pid=$!
    running+=("$pid")
    soon eval 'gone || is_open'
}
ends() { soon gone && { wait "$pid"; code=$?; }; }
closed() { soon not alive && soon eval '[ "$(cat "$work/opening")" != active ]'; }
tells() { grep -qF -- "$1" "$work/out"; }

person
check "sign-ups open" sets SIGNUPS_ALLOWED=true
check "and no other setting opens with them" [ "$(grep -v '^LC_CTYPE=\|^SIGNUPS_ALLOWED=' "$work/environment" | grep -c '')" -eq 16 ]
check "the person reads where" tells "https://localhost:$port"
check "it is not the fixed port" [ "$port" != "$fixed" ]
check "which gives no answer meanwhile" not curl -s -m 5 -o /dev/null --cacert "$tls/ca.pem" "https://localhost:$fixed/alive"
check "the port is above 1024" [ "$port" -gt 1024 ]
check "neither the log nor the journal shows it" not grep -qF ":$port" "$log" "$work/unit"
check "though both say that it runs" eval 'logged "Rocket has launched" && grep -qF "Rocket has launched" "$work/unit"'
one=$port
ask /register >/dev/null
check "the first account ends it" ends
check "and that is a good end" [ "$code" -eq 0 ]
check "and it is said" tells 'One account exists'
check "with how to start the tunnel" tells 'systemctl --user start strongbox-tunnel.service'
check "nothing answers any more" closed
check "the key is gone" [ ! -e "$opened" ]
check "and the port is forgotten" [ "$(ls -A "${opened%/*}")" = '' ]
rm "$work/environment"
person
check "with an account it is refused" eval 'ends && [ "$code" -ne 0 ]'
check "and says why" says 'an account exists'
check "and nothing was started" [ ! -e "$work/environment" ]
start
check "a normal start is closed" sets SIGNUPS_ALLOWED=false
check "at the fixed port" sets "ROCKET_PORT=$fixed"
stop

fresh
person
check "another run has another port" [ "$port" != "$one" ]
ask /register >/dev/null
ask /register >/dev/null
check "a second account is no good end" eval 'ends && [ "$code" -ne 0 ]'
check "and it is said" says '2 accounts exist'
check "without a word on starting the tunnel" not tells 'systemctl --user start'

# A port that is taken, or that a lane has, is passed over.
fresh
mkdir "$lapis/made-up"
echo 21001 >"$lapis/made-up/port"
python3 -c 'import socket, sys, time
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen()
print(s.getsockname()[1], flush=True)
time.sleep(600)' >"$work/busy" &
running+=("$!")
soon [ -s "$work/busy" ]
free=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
sed -i "s/SRANDOM % 64511/drawn[n++] - 1025/; s/^open_minutes=/drawn=($fixed 21001 $(cat "$work/busy") $free) n=0\n&/" "$START"
person
check "only a free port is taken" [ "$port" = "$free" ]
kill "$pid"
check "and it closes" closed
wait "$pid" 2>/dev/null

fresh
for state_of_tunnel in active activating reloading deactivating ''; do
    export TUNNEL=$state_of_tunnel
    person
    check "with the tunnel '$state_of_tunnel' it is refused" eval 'ends && [ "$code" -ne 0 ]'
    check "and says why" says strongbox-tunnel.service
done
check "and nothing was started" [ ! -e "$work/environment" ]
export TUNNEL=inactive TUNNEL_LATER=active
person
check "a tunnel that starts in between stops it too" eval 'ends && [ "$code" -ne 0 ]'
check "without opening" [ ! -e "$work/environment" ]
check "and it is said" says 'vaultwarden-open-signups.service failed'
check "with how to start the tunnel" tells 'systemctl --user start strongbox-tunnel.service'
unset TUNNEL TUNNEL_LATER

fresh
mkdir -p "$data"
echo 'not a database, but a file that is long enough to be looked at as one' >"$data/db.sqlite3"
person
check "accounts that cannot be counted refuse it" eval 'ends && [ "$code" -ne 0 ]'

fresh
person
echo 'not a database, but a file that is long enough to be looked at as one' >"$data/db.sqlite3"
kill "$pid"
check "accounts that cannot be counted afterwards are no good end" eval 'ends && [ "$code" -ne 0 ]'
check "and it is said" says 'the accounts cannot be counted'

for signal in HUP INT TERM; do
    fresh
    : >"$work/out"
    # A background program of a script ignores INT unless it is reset.
    setsid python3 -c 'import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_DFL)
os.execv(sys.argv[1], sys.argv[1:])' "$START" --open-signups >"$work/out" 2>"$work/err" &
    pid=$!
    running+=("$pid")
    soon is_open
    check "sign-ups are open before $signal" alive
    kill -s "$signal" "$pid"
    check "$signal closes them" closed
    check "and is no good end" eval 'ends && [ "$code" -gt 128 ]'
    check "but the accounts are told" tells 'No account was made'
done

fresh
limit open_minutes 0
person
check "the time ends it" ends
check "and it is closed" closed
check "and it is said that there is no account" tells 'No account was made'

fresh
person
kill -KILL "$pid"
wait "$pid" 2>/dev/null
unit=$(cat "$work/unit-pid")
check "a killed command leaves the unit, which has its own end" kill -0 "$unit"
kill "$unit"
check "and that closes them" closed

# The check of an update runs beside the service, on a copy.
fresh
start
service_pid=$pid
cp -r "$data" "$work/copy"
mkdir -p "$work/other-set/bin"
cp "$work/set/bin/"* "$work/other-set/bin/"
checking=$XDG_RUNTIME_DIR/strongbox-vaultwarden-check
"$START" --check "$work/other-set" "$work/copy" >"$work/out" 2>"$work/err" &
pid=$!
running+=("$pid")
check "a check tells its port" soon test -s "$checking/open-port"
port=$(cat "$checking/open-port" 2>/dev/null)
check "which is not that of the service" [ "$port" != "$fixed" ]
check "it answers there" soon alive
check "with the data it was given" sets "DATA_FOLDER=$work/copy"
check "with the web page of its set" sets "WEB_VAULT_FOLDER=$work/other-set/share/vaultwarden/vault"
check "with no public address" sets "DOMAIN=https://localhost:$port"
check "without jobs" sets JOB_POLL_INTERVAL_MS=0
check "closed to sign-ups" sets SIGNUPS_ALLOWED=false
check "with the same limit for sign-ins" sets LOGIN_RATELIMIT_MAX_BURST=5
check "its log is not that of the service" [ -s "$checking/log" ]
port=$fixed
check "the service goes on" alive
port=$(cat "$checking/open-port" 2>/dev/null)
stop
check "it ends with a signal" not alive
check "and leaves no key" [ ! -e "$checking/tls.key" ]
check "and no port" [ ! -e "$checking/open-port" ]
check "the service still has its key" [ -s "$opened" ]
pid=$service_pid
stop
check "never on the data of the service" refused --check "$work/other-set" "$data"
check "and says so" says 'must be a copy'
ln -s "$data" "$work/link"
check "also not behind a link" refused --check "$work/other-set" "$work/link"
check "nor without data" refused --check "$work/other-set" "$work/none"
check "nor without a set" refused --check "$work/none" "$work/copy"
check "nor with less" refused --check "$work/other-set"
before=$(cat "$tls/ca.pem")
rm "$sealed"*
check "a check makes no certificate" refused --check "$work/other-set" "$work/copy"
check "and leaves the one that is there" [ "$(cat "$tls/ca.pem")" = "$before" ]

# An update that was cut off between two renames.
fresh
mkdir -p "$data.put-back"
echo made-up >"$data.put-back/made-up-file"
check "it starts with the data that was to come back" start
check "in its place" [ -e "$data/made-up-file" ]
check "and nowhere else" [ ! -e "$data.put-back" ]
stop
mkdir "$data.put-back"
check "with data in its place it starts too" start
check "and leaves that data" [ -e "$data/made-up-file" ]
stop

# The units.
units=$source/vaultwarden/units
has() { grep -qxF -- "$2" "$units/$1"; }
check "the service is started again without end" has vaultwarden.service StartLimitIntervalSec=0
check "after a minute at most" has vaultwarden.service RestartMaxDelaySec=1min
check "and looks at its certificate every month" has vaultwarden.service RuntimeMaxSec=30d
check "a stranger cannot take the memory of the device" has vaultwarden.service MemoryMax=1G
if command -v systemd-analyze >/dev/null; then
    # systemd also looks for the program of each unit. The backup's is the pwsh of the set `shared`.
    shared=$HOME/.local/state/strongbox-lapis/shared/current/bin
    mkdir -p "$work/units" "$shared"
    printf '#!/bin/sh\n' >"$shared/pwsh"
    chmod +x "$shared/pwsh"
    for unit in "$units/"*; do ln -s "$lapis/vaultwarden/units/${unit##*/}" "$work/units/"; done
    answer=$(systemd-analyze --user --man=no --recursive-errors=no verify "$work/units/"*.service 2>&1)
    check "systemd accepts the units: $answer" [ $? -eq 0 ]
    check "and has nothing to say about ours" not grep -F "$work" <<<"$answer"
fi
check "the service starts with the device" has vaultwarden.service WantedBy=default.target
check "the opening unit never does" not grep -q '^\[Install\]' "$units/vaultwarden-open-signups.service"
check "systemd ends the opening unit" has vaultwarden-open-signups.service RuntimeMaxSec=15min
check "the tunnel and the service end it, and it ends them" has vaultwarden-open-signups.service \
    'Conflicts=vaultwarden.service strongbox-tunnel.service'
check "the service comes back after it" has vaultwarden-open-signups.service OnSuccess=vaultwarden.service
check "also when it failed" has vaultwarden-open-signups.service OnFailure=vaultwarden.service
hardening() { sed -n '/^# Shared by both units/,/^$/p' "$units/$1"; }
check "both units have the same limits" [ "$(hardening vaultwarden.service)" = "$(hardening vaultwarden-open-signups.service)" ]
check "and there are some" [ -n "$(hardening vaultwarden.service)" ]
check "an update is looked for clear of the nightly work and of the backup" has update-vaultwarden.timer \
    'OnCalendar=*-*-* 04:25:00 America/Chicago'
check "a run that was killed is brought to its end" has update-vaultwarden.service \
    'ExecStopPost=-"%Y/../../shared/update-lane" --settle vaultwarden'
check "also after a power cut" has settle-vaultwarden.service WantedBy=default.target
used='22 3000 5432 8317 20241 20660 39766 39883'
real=$(cat "$source/vaultwarden/port")
check "the port is free on the device, and below those of outgoing connections" \
    eval '[ "$real" -gt 3010 ] && [ "$real" -lt 32768 ] && [[ " $used " != *" $real "* ]]'

echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
