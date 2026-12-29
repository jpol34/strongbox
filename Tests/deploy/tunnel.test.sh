#!/usr/bin/env bash
# Runs the tunnel's start script and checks from a made-up checkout, with stand-ins for cloudflared,
# bwrap, pasta, systemctl and curl. Nothing here talks to Cloudflare. The checks also run once with the
# real curl against a server on this machine. own-network has a test of its own.
set -u
unset STRONGBOX_HOME
source_folder=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis" && pwd) || exit 1

work=$(mktemp -d) || exit 1
server=''
clean_up() {
    [ -z "$server" ] || kill "$server" 2>/dev/null
    rm -rf "${work:?}"
}
trap clean_up EXIT
mkdir -p "$work/tools" "$work/checkout/shared" "$work/checkout/vaultwarden" "$work/checkout/strongbox" "$work/run"
cp -r "$source_folder/tunnel" "$work/checkout/tunnel"
chmod 644 "$work/checkout/tunnel/units/"*
cp "$source_folder/shared/open-secret" "$work/checkout/shared/"
echo 18443 >"$work/checkout/vaultwarden/port"
tunnel=$work/checkout/tunnel
token=bWFkZS11cC10b2tlbg==

export HOME=$work/home
state=$HOME/.local/state/strongbox-lapis
config=$HOME/.config/strongbox-lapis
mkdir -p "$state/shared/current/bin" "$config/sealed" "$HOME/.config/systemd/user" "$HOME/.cloudflared"
echo 'tunnel: made-up-other' >"$HOME/.cloudflared/config.yml"

# start gives cloudflared an empty environment and shows it few files. The folder of the
# certificates is one of them, so the stand-in finds its orders there. It cannot write anywhere, so
# it tells what it sees in lines of its output, which begin with "seen". A line with the token would
# not get through, so it looks for the token itself.
seen=$HOME/.local/share/strongbox-lapis/tls
mkdir -p "$seen"
cat >"$state/shared/current/bin/cloudflared" <<STUB
#!/usr/bin/env bash
work=$seen
STUB
cat >>"$state/shared/current/bin/cloudflared" <<'STUB'
token=$(cat "${!#}")
printf 'seen argument %s\n' "$@"
env | sed 's/^/seen variable /'
[[ $* != *"$token"* ]] || echo 'seen the token in an argument'
[[ $(env) != *"$token"* ]] || echo 'seen the token in the environment'
echo "seen token $(printf %s "$token" | sha256sum)"
echo "seen mode $(stat -c '%a' "${!#}")"
echo "seen config $(sha256sum <"$3")"
if (: >>"$work/order") 2>/dev/null || (: >"$work/made") 2>/dev/null; then echo 'seen the certificates open to writing'; fi
if (: >>"$3") 2>/dev/null || (: >>"${!#}") 2>/dev/null; then echo 'seen the settings or the token open to writing'; fi
[ ! -e "$work/log" ] || cat "$work/log" >&2
case $(cat "$work/order") in
    run)
        trap 'echo "seen asked"; exit 0' TERM
        echo 'seen started'
        while :; do sleep 0.05; done
        ;;
    slow)
        trap 'sleep 1; echo "seen asked"; exit 0' TERM
        echo 'seen started'
        while :; do sleep 0.05; done
        ;;
    crash) kill -KILL $$ ;;
    *) exit "$(cat "$work/order")" ;;
esac
STUB
for tool in bwrap pasta; do
    {
        echo '#!/usr/bin/python3'
        echo 'import os'
        [ $tool != pasta ] || echo "os.environ['PASTA_LOG'] = '$work/pasta-arguments'"
        cat "$source_folder/../../Tests/deploy/$tool-stand-in.py"
    } >"$state/shared/current/bin/$tool"
done
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
[ "$*" = '--user show -p ActiveState --value strongbox-tunnel.service' ] || exit 1
[ "${ACTIVE:-active}" != broken ] || exit 1
echo "${ACTIVE:-active}"
STUB
# READY is the status of the metrics address. For a public name, ANSWER_<first label> holds
# "<exit code> <status> <address> <cf-ray> <body>", with - for an empty ray.
cat >"$work/tools/curl" <<'STUB'
#!/usr/bin/env bash
url=${!#}
printf '%s\n' "$*" >>"$WORK/curl.log"
if [[ $url == http://127.0.0.1:*/ready ]]; then
    printf '%s' "${READY:-200}"
    [ "${READY:-200}" != 000 ]
    exit
fi
if [[ $url == http://127.0.0.1:*/config ]]; then
    printf '%s' "${CONFIG-}"
    exit
fi
name=${url#https://}
variable=ANSWER_${name%%.*}
read -r code status ip ray body <<<"${!variable-}"
[ "$ray" != - ] || ray=''
printf '%s\n%s %s %s' "$body" "$status" "$ip" "$ray"
exit "$code"
STUB
chmod +x "$work/tools/"* "$state/shared/current/bin/"*
export WORK=$work
real_path=$PATH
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
has() { grep -qF -- "$2" "$1"; }
seen() { grep -qxF -- "seen $1" "$work/out"; }
saw_nothing() { ! grep -q '^seen ' "$work/out"; }
soon() {
    for _ in $(seq 200); do
        if "$@"; then return 0; fi
        sleep 0.05
    done
    return 1
}
gone() { ! kill -0 "$1" 2>/dev/null; }
prepare() {
    echo "$1" >"$seen/order"
    rm -f "$seen/log" "$work/pasta-arguments"
    : >"$work/out"
    printf '%s\n' "$token" >"$config/sealed/tunnel-token.plain"
}
begin() {
    TUNNEL_TOKEN=made-up-foreign TUNNEL_ORIGIN_CERT=/made-up LD_PRELOAD='' RUNTIME_DIRECTORY=$work/run \
        setpriv --no-new-privs "$tunnel/start" >"$work/out" 2>&1 &
    starter=$!
}
finish() { wait "$starter"; code=$?; }
empty_run() { [ -z "$(ls -A "$work/run")" ]; }
service() { "$tunnel/checks/service" 2>&1; }
says() { [[ $said == "$1"* ]]; }
silent() { [[ $said != *"$1"* ]]; }

# The files.

for file in start checks/service checks/public-names; do
    check "$file can be run" [ -x "$source_folder/tunnel/$file" ]
done
address=$(cat "$tunnel/metrics-address")
check "the metrics address is this device only" [ "${address%:*}" = 127.0.0.1 ]
port=${address##*:}
check "the metrics port is not one that cloudflared takes by itself" [ "$port" -lt 20241 -o "$port" -gt 20245 ]
if command -v systemd-analyze >/dev/null; then
    unit=$tunnel/units/strongbox-tunnel.service
    check "systemd accepts the unit" systemd-analyze --user verify "$unit"
    said=$(systemd-analyze --user verify "$unit" 2>&1)
    check "systemd has nothing to say about the unit" [ -z "$said" ]
fi

# Nothing is installed yet.

said=$(service)
check "never installed: the service check gives a note" says 'note the tunnel is not installed'
said=$("$tunnel/checks/public-names")
check "never installed: the names check gives a note" says 'note the tunnel is not installed'

# A run that is stopped.

ln -s "$tunnel/units/strongbox-tunnel.service" "$HOME/.config/systemd/user/"
prepare run
printf 'INF Registered tunnel connection connIndex=0\nERR odd %s\n' "$token" >"$seen/log"
mkdir -p "$state/tunnel"
echo 'an old reason' >"$state/tunnel/reason"
begin
check "cloudflared starts" soon seen started
ps -ww -eo args >"$work/processes"
check "the token is in no process list" not has "$work/processes" "$token"
check "the token is in no argument" not seen 'the token in an argument'
check "the token is not in the environment" not seen 'the token in the environment'
check "no variable of another tunnel comes in" not grep -q '^seen variable .*\(made-up-foreign\|TUNNEL_TOKEN\|TUNNEL_ORIGIN_CERT\)' "$work/out"
check "the home folder of cloudflared is the run-time folder" seen "variable HOME=$work/run"
check "cloudflared gets the token" seen "token $(printf %s "$token" | sha256sum)"
check "only the user reads the token" seen 'mode 600'
check "the certificates are read-only" not seen 'the certificates open to writing'
check "the settings and the token are read-only" not seen 'the settings or the token open to writing'
check "the arguments are these" [ "$(sed -n 's/^seen argument //p' "$work/out")" = "tunnel
--config
$tunnel/config.yml
--no-autoupdate
--metrics
$address
run
--token-file
$work/run/token" ]
check "it reads the settings" seen "config $(sha256sum <"$tunnel/config.yml")"
for variable in TUNNEL_MANAGEMENT_DIAGNOSTICS=false TUNNEL_EDGE_IP_VERSION=4 TUNNEL_NO_PRECHECKS=true; do
    check "cloudflared gets $variable" seen "variable $variable"
done
check "nobody knows the name for its management" grep -qE '^seen variable TUNNEL_MANAGEMENT_HOSTNAME=[0-9a-f-]{36}\.invalid$' "$work/out"
check "it reaches the port of the lane that has one" grep -qzP -- '--tcp-ns\n18443\n' "$work/pasta-arguments"
check "its metrics can be asked from this device" grep -qzP -- "--tcp-ports\n${address/:/\/}\n" "$work/pasta-arguments"
check "the log is passed on" soon has "$work/out" 'INF Registered tunnel connection'
check "a log line with the token is left out" soon has "$work/out" 'a line with the token was left out'
check "a connection clears the reason" soon [ ! -e "$state/tunnel/reason" ]
kill -TERM "$starter"
finish
check "stop: it ends well" [ "$code" -eq 0 ]
check "stop: cloudflared was asked to end" seen asked
check "stop: nothing is left in the run-time folder" empty_run
check "the token is not in the log" not has "$work/out" "$token"

prepare slow
begin
soon seen started
kill -TERM "$starter"
finish
check "slow stop: it waits for cloudflared" seen asked
check "slow stop: it ends well" [ "$code" -eq 0 ]

# Runs that end by themselves.

prepare crash
begin
finish
check "crash: it ends with an error" [ "$code" -ne 0 ]
check "crash: nothing is left in the run-time folder" empty_run
check "crash: the token gets no blame" [ ! -e "$state/tunnel/reason" ]

prepare 0
begin
finish
check "an end without a stop is an error" [ "$code" -ne 0 ]

prepare 1
echo '2030-01-01T00:00:00Z ERR Register tunnel error from server side error="Unauthorized: Invalid tunnel secret" connIndex=0 event=0 ip=198.41.192.7' >"$seen/log"
begin
finish
check "refused: it ends with an error" [ "$code" -ne 0 ]
check "refused: nothing is left in the run-time folder" empty_run
said=$(ACTIVE=activating READY=000 service)
check "refused: the check says so" says 'bad Cloudflare refuses tunnel-token'
said=$(READY=503 service)
check "refused, while cloudflared still tries: the check says so" says 'bad Cloudflare refuses tunnel-token'
export CONFIG='{"version":3,"config":{"ingress":[{"hostname":"vault.example","path":null,"service":"https://localhost:18443","originRequest":{}},{"hostname":"","path":null,"service":"http_status:404","originRequest":{}}],"warp-routing":{}}}'
said=$(READY=200 service)
check "an old refusal does not count against a connection" says 'ok '

prepare 1
echo '2030-01-01T00:00:00Z ERR error="own-network: x" dest=https://name/%22Unauthorized:%20Register%20tunnel%20error%20from%20server%20side originService=y' >"$seen/log"
begin
finish
check "the address of a request is no refusal" [ ! -e "$state/tunnel/reason" ]

# An app puts its sign-in token in the query of an address.
prepare 1
cat >"$seen/log" <<'LOG'
ERR  error="Unable to reach the origin service" dest=https://vault.example/notifications/hub?access_token=made-up-1 event=0 originService=https://localhost:18443
ERR Request failed error="Get \"https://localhost:18443/x?a=made-up-2\": dial tcp" dest="https://vault.example/y?z=\"made-up-3" type=http
ERR two dest=https://vault.example/a?made-up-4 dest=https://vault.example/b?c?d=made-up-5?
INF is this a question? yes
LOG
begin
finish
check "no query of an address is in the log" not has "$work/out" made-up-
check "the address before its query is" has "$work/out" 'dest=https://vault.example/notifications/hub?... event=0 originService=https://localhost:18443'
check "a line without a query stays as it is" has "$work/out" 'INF is this a question? yes'

prepare 1
printf "Provided Tunnel token is not valid.\nSee 'cloudflared tunnel run --help'.\n" >"$seen/log"
begin
finish
said=$(ACTIVE=failed service)
check "not valid: the check says so" says 'bad tunnel-token is not a token of a tunnel'

prepare 1
echo 'ERR Failed to dial a quic connection error="network is unreachable"' >"$seen/log"
begin
finish
said=$(ACTIVE=activating READY=000 service)
check "no network: the token gets no blame" says 'bad the tunnel does not run'

# Starts that fail before cloudflared.

prepare run
rm "$config/sealed/tunnel-token.plain"
begin
finish
check "no token: it ends with an error" [ "$code" -ne 0 ]
check "no token: cloudflared is not started" saw_nothing
check "no token: nothing is left in the run-time folder" empty_run
said=$(ACTIVE=activating service)
check "no token: the check says so" says 'bad there is no value named tunnel-token'

printf 'made-up sealed bytes' >"$config/sealed/tunnel-token"
printf '#!/usr/bin/env bash\nexit 1\n' >"$work/tools/systemd-creds"
chmod +x "$work/tools/systemd-creds"
begin
finish
said=$(ACTIVE=activating service)
check "a token that does not open: the check says so" says 'bad tunnel-token cannot be opened on this device'
check "a token that does not open: nothing is left in the run-time folder" empty_run
rm "$config/sealed/tunnel-token" "$work/tools/systemd-creds"

prepare run
echo 'made up of words' >"$config/sealed/tunnel-token.plain"
begin
finish
said=$(ACTIVE=activating service)
check "another text: the check says so" says 'bad tunnel-token is not a token of a tunnel'
check "another text: it is not shown" not has "$work/out" 'made up of words'

prepare run
mv "$state/shared/current/bin/cloudflared" "$work/cloudflared"
begin
finish
said=$(ACTIVE=activating service)
check "no cloudflared: the check says so" says 'bad cloudflared is missing'
mv "$work/cloudflared" "$state/shared/current/bin/cloudflared"

# The ports.

port_file() {
    prepare run
    begin
    finish
    said=$(ACTIVE=activating READY=000 service)
    check "$1: the check says so" says "bad $2"
    check "$1: cloudflared is not started" saw_nothing
    check "$1: nothing is left in the run-time folder" empty_run
}
mv "$work/checkout/vaultwarden/port" "$work/port-file"
port_file "no lane has a port" 'no lane names a port'
for text in '' 0 65536 all 18443,18444 $'18443\n22' "${address##*:}"; do
    printf '%s\n' "$text" >"$work/checkout/strongbox/port"
    port_file "the port '${text//$'\n'/ }'" 'the file strongbox/port does not hold one port'
done
echo 18080 >"$work/checkout/strongbox/port"
for lanes in '18080' '18443,18080'; do
    prepare run
    begin
    soon seen started
    kill -TERM "$starter"
    finish
    check "the lanes that have a port give $lanes" grep -qzP -- "--tcp-ns\n$lanes\n" "$work/pasta-arguments"
    mv "$work/port-file" "$work/checkout/vaultwarden/port" 2>/dev/null
done

# No network of its own, no cloudflared.

prepare run
mv "$state/shared/current/bin/pasta" "$work/pasta"
printf '#!/usr/bin/env bash\nexit 1\n' >"$state/shared/current/bin/pasta"
chmod +x "$state/shared/current/bin/pasta"
begin
finish
said=$(ACTIVE=activating READY=000 service)
check "pasta fails: the check says so" says 'bad pasta cannot make a network of its own'
check "pasta fails: cloudflared is not started" saw_nothing
check "pasta fails: nothing is left in the run-time folder" empty_run
mv "$work/pasta" "$state/shared/current/bin/pasta"

prepare run
begin
soon seen started
kill -KILL "$(pgrep -f "$state/shared/current/bin/pasta --foreground")"
finish
said=$(ACTIVE=activating READY=000 service)
check "pasta ends: that is an error" [ "$code" -ne 0 ]
check "pasta ends: the check says so" says 'bad pasta ended by itself'
check "pasta ends: nothing is left in the run-time folder" empty_run

prepare run
"$tunnel/start" >"$work/out" 2>&1
check "without a run-time folder it does not start" saw_nothing

# The other answers of the service check.

rm -f "$state/tunnel/reason"
said=$(CONFIG=${CONFIG/18443/18080} service)
check "the port of the other lane is ours too" says 'ok '
for route in https://localhost:22 http://192.168.1.1:80 ssh://localhost:18443 http://localhost:184430 unix:/run/user/1000/bus \
    unix+tls:/x bastion socks-proxy hello_world https://localhost:18443.example; do
    said=$(CONFIG=${CONFIG/http_status:404/$route} service)
    check "the route $route is bad" says 'bad Cloudflare gives the tunnel a route that is not ours'
    check "the route $route is not shown" silent "$route"
done
said=$(CONFIG=${CONFIG/https:\/\/localhost:18443/http:\/\/localhost:18443} service)
check "Vaultwarden without https is bad" says 'bad Cloudflare gives the tunnel a route that is not ours'
for place in '"originRequest":{}},{"hostname":"","path"|"originRequest":{"noTLSVerify":true}},{"hostname":"","path"' '"warp-routing"|"originRequest":{"connectTimeout":30,"noTLSVerify":true},"warp-routing"'; do
    changed=${CONFIG/"${place%|*}"/"${place#*|}"}
    check "the made-up settings were changed" [ "$changed" != "$CONFIG" ]
    said=$(CONFIG=$changed service)
    check "a route with certificate checking off is bad" says 'bad Cloudflare gives the tunnel a route with certificate checking off'
    said=$(CONFIG=${changed/true/false} service)
    check "a route that says it is on is good" says 'ok '
done
said=$(CONFIG='' service)
check "no answer about the routes is a note" says 'note the tunnel is connected'
said=$(READY=503 service)
check "no connection is bad" says 'bad the tunnel has no connection to Cloudflare'
check "no connection: both causes are named" says 'bad the tunnel has no connection to Cloudflare; the network may be away, or its addresses are no longer those in own-network'
said=$(READY=000 service)
check "no answer is bad" says 'bad the tunnel runs and does not say'
said=$(ACTIVE=inactive READY=200 service)
check "another program on the port does not count" says 'bad the tunnel does not run'
said=$(ACTIVE=broken service)
check "no answer of systemctl is bad" says 'bad systemctl --user does not answer'
mv "$HOME/.config/systemd/user/strongbox-tunnel.service" "$work/link"
said=$(service)
check "a unit that is gone is bad" says 'bad strongbox-tunnel.service is not linked'
mv "$work/link" "$HOME/.config/systemd/user/strongbox-tunnel.service"

# The public names.

good_vault='0 200 104.16.0.1 made-up-ray "2030-01-01T00:00:00.000000Z"'
good_sync='0 200 104.16.0.1 made-up-ray { "ok": true }'
names() {
    said=$(ANSWER_vault=${1-$good_vault} ANSWER_sync=${2-$good_sync} "$tunnel/checks/public-names" 2>&1)
    code=$?
}
set_names() { printf '%s\n' "$@" >"$config/config.env"; }
one_line() { [ "$code" -eq 0 ] && [[ $said != *$'\n'* && ${#said} -le 200 && $said != *example* ]]; }
bad_name() {
    names "${@:3}"
    check "$1" says "bad $2"
    check "$1: one line without the address" one_line
}

set_names 'DOMAIN=https://vault.example' 'SYNC_DOMAIN="https://sync.example"'
: >"$work/curl.log"
names
check "both names answer" says 'ok DOMAIN and SYNC_DOMAIN'
check "each name is looked up at a public resolver" [ "$(grep -c -- '--doh-url https://1.1.1.1/dns-query' "$work/curl.log")" -eq 2 ]
check "Vaultwarden is asked for its sign of life" has "$work/curl.log" 'https://vault.example/alive'
check "the sync server is asked for its health" has "$work/curl.log" 'https://sync.example/v2/health'
check "certificates are checked" not grep -qE -- '(^| )(-k|--insecure)( |$)' "$work/curl.log"

bad_name "no answer" 'DOMAIN gives no answer' '28 000   '
bad_name "wrong certificate" 'DOMAIN has a wrong certificate' '60 000   '
bad_name "no such name" 'DOMAIN is not found' '6 000   '
bad_name "status 530" 'DOMAIN has no tunnel behind it' '0 530 104.16.0.1 made-up-ray error code: 1033'
bad_name "status 502" 'DOMAIN reaches the tunnel but not the service' '0 502 104.16.0.1 made-up-ray x'
bad_name "status 404" 'DOMAIN answers with status 404' '0 404 104.16.0.1 made-up-ray x'
bad_name "a redirect" 'DOMAIN answers with a redirect' '0 302 104.16.0.1 made-up-ray x'
bad_name "another page" 'DOMAIN answers with the page of something else' '0 200 104.16.0.1 made-up-ray <html>'
for local in 127.0.0.1 10.1.2.3 172.20.0.1 192.168.1.5 100.100.0.1 ::1 fd00::1 fe80::1; do
    bad_name "the local address $local" 'DOMAIN was answered from a local address' "0 200 $local made-up-ray \"2030-01-01T00:00:00Z\""
done
bad_name "not through Cloudflare" 'DOMAIN was not answered through Cloudflare' '0 200 203.0.113.5 - "2030-01-01T00:00:00Z"'
bad_name "the second name" 'SYNC_DOMAIN has no tunnel' "$good_vault" '0 530 104.16.0.1 made-up-ray x'
bad_name "both names" 'DOMAIN is not found by a public resolver, or the network is away; SYNC_DOMAIN is not found' '6 000   ' '6 000   '

set_names 'SYNC_DOMAIN=https://sync.example'
bad_name "DOMAIN is not set" 'DOMAIN is not set'
set_names 'DOMAIN=https://vault.example'
bad_name "SYNC_DOMAIN is not set" 'SYNC_DOMAIN is not set'
set_names 'DOMAIN=http://vault.example' 'SYNC_DOMAIN=https://sync.example'
bad_name "plain http" 'DOMAIN is not of the form'
set_names 'DOMAIN=https://vault.example' 'SYNC_DOMAIN=none'
names
check "a name that is not open yet is a note" says 'note DOMAIN answers from outside, and SYNC_DOMAIN is not open yet'
bad_name "not open yet, and the first name is down" 'DOMAIN has no tunnel' '0 530 104.16.0.1 made-up-ray x'
rm "$config/config.env"
bad_name "no config.env" 'config.env cannot be read'

# The real curl against a server on this machine: only the way to it is changed.

real_curl=$(PATH=$real_path command -v curl)
if [ -n "$real_curl" ] && command -v python3 >/dev/null && command -v openssl >/dev/null; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=vault.example \
        -addext subjectAltName=DNS:vault.example -keyout "$work/key" -out "$work/certificate" 2>/dev/null
    cat >"$work/server.py" <<'PY'
import http.server, ssl, sys

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'"2030-01-01T00:00:00.000000Z"'
        self.send_response(530 if self.headers["Host"].startswith("sync") else 200)
        self.send_header("cf-ray", "made-up-ray")
        # Python ends TLS without a word, which curl takes for a broken answer when no length is given.
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *arguments):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(sys.argv[1], sys.argv[2])
server.socket = context.wrap_socket(server.socket, server_side=True)
print(server.server_port, flush=True)
server.serve_forever()
PY
    python3 "$work/server.py" "$work/certificate" "$work/key" >"$work/port" 2>/dev/null &
    server=$!
    soon [ -s "$work/port" ]
    cat >"$work/tools/curl" <<STUB
#!/usr/bin/env bash
arguments=()
while [ \$# -gt 0 ]; do
    if [ "\$1" = --doh-url ]; then shift; else arguments+=("\$1"); fi
    shift
done
exec "$real_curl" -q \${TRUST:+--cacert "\$TRUST"} --connect-to "::127.0.0.1:$(cat "$work/port")" "\${arguments[@]}"
STUB
    set_names 'DOMAIN=https://vault.example' 'SYNC_DOMAIN=none'
    # Prints what the check said when a row fails.
    real_name() {
        local before=$failed
        "$@"
        [ "$failed" -eq "$before" ] || echo "    the check said: $said"
    }
    real_name bad_name "real curl, a certificate that nobody trusts" 'DOMAIN has a wrong certificate'
    export TRUST=$work/certificate
    real_name bad_name "real curl, a server on this device" 'DOMAIN was answered from a local address'
    sed -i 's/^    \[\[ \$1 =~ ^172.*/    return 1/; s/ | 127\.\*//' "$tunnel/checks/public-names"
    names
    real_name check "real curl, with this device taken for outside" says 'note DOMAIN answers from outside'
    set_names 'DOMAIN=https://sync.example' 'SYNC_DOMAIN=none'
    real_name bad_name "real curl, the name is not in the certificate" 'DOMAIN has a wrong certificate'
    kill "$server"
    wait "$server" 2>/dev/null
    server=''
    set_names 'DOMAIN=https://vault.example' 'SYNC_DOMAIN=none'
    real_name bad_name "real curl, nobody listens" 'DOMAIN gives no answer'
fi

echo "  $passed passed, $failed failed"
[ "$failed" -eq 0 ]
