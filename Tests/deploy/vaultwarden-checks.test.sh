#!/usr/bin/env bash
# Runs Vaultwarden's checks from a copied checkout with a stand-in for Vaultwarden that answers over
# TLS, a stand-in for systemctl and made-up logs. The real openssl and curl do the rest. The job nix
# runs them with the real Vaultwarden and systemd.
set -u
unset TZ STRONGBOX_HOME
source=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis" && pwd) || exit 1

work=$(mktemp -d) || exit 1
server=''
clean_up() {
    [ -z "$server" ] || kill -KILL "$server" 2>/dev/null
    rm -rf "${work:?}"
}
trap clean_up EXIT
mkdir -p "$work/tools" "$work/set/bin" "$work/say" "$work/checkout/deploy/lapis"
export WORK=$work HOME=$work/home
cp -r "$source/vaultwarden" "$work/checkout/deploy/lapis/"
lane=$work/checkout/deploy/lapis/vaultwarden
chmod +x "$lane/checks/"*
ln -s "$(command -v openssl)" "$work/set/bin/openssl"

state=$HOME/.local/state/strongbox-lapis/vaultwarden
tls=$HOME/.local/share/strongbox-lapis/tls
units=$HOME/.config/systemd/user
log=$state/vaultwarden.log
mkdir -p "$state" "$tls" "$units" "$HOME/.strongbox"

# Says what $work/state-<unit> holds, one "<property>=<value>" to a line.
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
[ ! -e "$WORK/no-systemctl" ] || exit 1
[ "$1 $2 $3 $5" = '--user show -p --value' ] || exit 2
sed -n "s/^$4=//p" "$WORK/state-$6"
STUB
# NOW, in seconds, takes the place of the clock.
cat >"$work/tools/date" <<STUB
#!/usr/bin/env bash
if [ -n "\${NOW-}" ] && [ "\$*" = +%s ]; then echo "\$NOW"; else exec "$(command -v date)" "\$@"; fi
STUB
chmod +x "$work/tools/"*
export PATH=$work/tools:$PATH

# Answers <method> <path> with $work/say/<name>: a status, then the body. `hang` never answers.
cat >"$work/server.py" <<'SERVER'
import http.server, ssl, sys, time
work, port = sys.argv[1], int(sys.argv[2])
names = {"GET /alive": "alive", "GET /": "page",
         "POST /identity/accounts/register/send-verification-email": "sign-up"}

class Handler(http.server.BaseHTTPRequestHandler):
    def answer(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        name = names.get(f"{self.command} {self.path}")
        status, body = open(f"{work}/say/{name}").read().split("\n", 1) if name else ("404", "")
        if status == "hang":
            time.sleep(60)
        self.send_response(int(status))
        self.send_header("Content-Length", str(len(body.encode())))
        self.end_headers()
        self.wfile.write(body.encode())
    do_GET = do_POST = answer
    def log_message(self, *arguments):
        pass

context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(f"{work}/shown.pem", f"{work}/shown.key")
class Server(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
server = Server(("127.0.0.1", port), Handler)
server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
server.serve_forever()
SERVER

passed=0 failed=0
check() {
    if "${@:2}"; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "  not ok: $1"
    fi
}
# <check> <level> [text]
says() {
    local answer code
    answer=$("$lane/checks/$1" 2>"$work/errors")
    code=$?
    echo "$answer" >>"$work/all-answers"
    [[ $code -eq 0 && $answer == "$2 "* && $answer == *"${3-}"* && $answer != *$'\n'* && ${#answer} -le 204 &&
        $answer != *[!\ -~]* && ! -s $work/errors ]] ||
        { echo "  $1 ends with $code and says: $answer $(cat "$work/errors")"; return 1; }
}

port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
echo "$port" >"$lane/port"
# <days> <days of the CA> [names] Makes a CA and a certificate, as `start` does.
certificates() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days "$2" -subj '/CN=made-up CA' \
        -keyout "$work/ca.key" -out "$tls/ca.pem" -addext keyUsage=critical,keyCertSign 2>/dev/null
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=localhost \
        -keyout "$work/server.key" -out "$work/server.csr" 2>/dev/null
    openssl x509 -req -in "$work/server.csr" -CA "$tls/ca.pem" -CAkey "$work/ca.key" -set_serial 1 -days "$1" \
        -extfile <(echo "subjectAltName=${3-DNS:localhost,IP:127.0.0.1}") -out "$tls/server.pem" 2>/dev/null
}
serve() {
    [ -z "$server" ] || { kill "$server"; wait "$server"; } 2>/dev/null
    cp "$tls/server.pem" "$work/shown.pem"
    cp "$work/server.key" "$work/shown.key"
    # The delay stands for a start that is under way.
    { sleep "${1-0}"; exec python3 "$work/server.py" "$work" "$port"; } >/dev/null 2>&1 &
    server=$!
    [ -z "${1-}" ] || return 0
    for _ in $(seq 100); do
        ! curl -s -k -m 1 -o /dev/null "https://localhost:$port/none" || return 0
        sleep 0.1
    done
    echo '  the stand-in does not answer'
}
shut() { { kill "$server"; wait "$server"; } 2>/dev/null; server=''; }
answers() { printf '%s\n%s' "$2" "${3-}" >"$work/say/$1"; }
unit() { printf '%s\n' "${@:2}" >"$work/state-$1.service"; }
well() {
    answers alive 200 '"2026-01-01T00:00:00.000000Z"'
    answers page 200 '<!doctype html><html><script src="app/made-up.js"></script></html>'
    answers sign-up 400 '{"message":"Registration not allowed or user already exists"}'
    unit vaultwarden ActiveState=active Result=success
    unit vaultwarden-open-signups ActiveState=inactive ActiveEnterTimestampMonotonic=0
}

# Before the installation.
well
for name in service certificate sign-ins; do
    check "$name: a device without Vaultwarden is no alarm" says $name note 'not installed'
done
ln -s "$work/away" "$state/current"
check "programs that are gone are not a device without them: service" says service bad 'run install.sh vaultwarden'
check "certificate" says certificate bad 'openssl is missing'
check "sign-ins" says sign-ins bad 'has no log'
check "backup" says backup bad 'never backed up'
rm "$state/current"
ln -s "$work/away" "$units/vaultwarden.service"
check "nor is a unit that is gone: service" says service bad 'run install.sh vaultwarden'
check "certificate" says certificate bad 'openssl is missing'
check "sign-ins" says sign-ins bad 'has no log'
check "backup" says backup bad 'never backed up'
rm "$units/vaultwarden.service"
ln -s "$work/set" "$state/current"
check "a service that is not linked is bad" says service bad 'run install.sh vaultwarden'
check "a certificate that was never made is bad" says certificate bad ca.pem
check "no log is bad" says sign-ins bad 'has no log'
ln -s "$lane/units/vaultwarden.service" "$units/"

# The service.
sed -i 's/^patience=10 /patience=3 /' "$lane/checks/service" "$lane/checks/sign-ins"
# A machine that has just started has not run for as long as the units below.
uptime=100000
echo "$uptime.50 1.00" >"$work/uptime"
sed -i "s|/proc/uptime|$work/uptime|" "$lane/checks/service" "$lane/checks/sign-ins"
certificates 824 825
serve
check "a service that is well is good" says service ok 'sign-ups are closed'
answers alive 503
check "an /alive without its database is bad" says service bad '/alive gives 503'
well
check "and good again" says service ok
answers page 404
check "a missing web page is bad" says service bad 'web page'
answers page 200 '<html>'
check "one without its program too" says service bad 'web page'
well
check "and good again" says service ok
answers sign-up 200 '"made-up-token"'
check "open sign-ups are bad" says service bad 'sign-ups are open to everybody'
answers page 404
check "and do not hide behind another trouble" says service bad 'web page does not load: status 404; sign-ups are open'
well
for status in 404 429 500; do
    answers sign-up "$status"
    check "sign-ups that answer $status are bad" says service bad "cannot be told whether sign-ups are closed: status $status"
done
answers sign-up 400 'something else'
check "another refusal too" says service bad 'cannot be told'
well
check "and good again" says service ok

answers page hang
check "a page that hangs is bad" says service bad '/ gives no answer'
answers alive hang
check "a server that hangs is bad" says service bad '/alive gives no answer'
well
mv "$tls/ca.pem" "$work/ca.kept"
check "without the CA it is bad" says service bad 'CA of this device cannot be read'
: >"$tls/ca.pem"
check "with an empty one too" says service bad 'CA of this device cannot be read'
mv "$work/ca.kept" "$tls/ca.pem"
cp "$tls/ca.pem" "$work/ca.kept"
certificates 824 825
check "a server with the certificate of another CA is bad" says service bad 'does not fit'
serve
check "and good again" says service ok

mark=$state/update-mark
echo $((EPOCHSECONDS + 890)) >"$mark"
check "a service that answers during an update is good" says service ok
shut
unit vaultwarden ActiveState=inactive Result=success
check "an update may stop it for a while" says service note 'is being updated, for 15 more minutes at most'
for wrong in $((EPOCHSECONDS - 1)) $((EPOCHSECONDS + 1000)) made-up '' 99999999999999999999; do
    echo "$wrong" >"$mark"
    check "an update until '$wrong' is bad" says service bad 'run update-lane --settle vaultwarden'
done
rm "$mark"
unit vaultwarden ActiveState=active Result=success
check "a server that runs without an answer is bad" says service bad 'gives no answer'
unit vaultwarden ActiveState=inactive Result=success
check "a stopped service is bad" says service bad 'does not run'
unit vaultwarden ActiveState=failed Result=timeout
check "one that did not stop in time too" says service bad 'does not run'
unit vaultwarden ActiveState=activating Result=exit-code
check "one that ends again and again too" says service bad 'does not run'
for active in activating deactivating; do
    unit vaultwarden ActiveState=$active Result=timeout
    check "the monthly restart is no alarm while $active" says service note 'monthly restart'
done
# <seconds> [option of the unit]... The service runs since then.
runs_for() {
    unit vaultwarden ActiveState=active Result=success "ActiveEnterTimestampMonotonic=$(((uptime - $1) * 1000000))"
}
# <level> <text> What the last run of write-health wrote.
last_said() { printf '    { "name": "vaultwarden/service", "level": "%s", "since": "2026-01-01T00:00:00Z", "text": "%s" }\n' "$@" >"$health"; }
health=$HOME/.local/state/strongbox-lapis/health.json
runs_for 20
check "a service that has just started and does not answer yet is no alarm" says service note 'just started'
last_said ok 'made up'
check "also after a good run" says service note 'just started'
last_said note 'Vaultwarden is in its monthly restart'
check "and after the note of the monthly restart" says service note 'just started'
last_said note 'Vaultwarden has just started and does not answer yet'
check "at the next run it is bad, also when it started once more" says service bad 'gives no answer'
last_said bad 'made up'
check "and stays bad" says service bad 'gives no answer'
last_said ok 'made up'
runs_for 90
check "one that runs for longer is bad at once" says service bad 'gives no answer'
rm "$health"
runs_for 20
serve
certificates 824 825
check "another certificate is bad at once" says service bad 'does not fit'
well
serve 1.5
check "a start that is under way is waited for" says service ok
unit vaultwarden ActiveState=inactive

# The server for the first account.
shut
entered() { unit vaultwarden-open-signups "ActiveState=$1" "ActiveEnterTimestampMonotonic=$(((uptime - $2) * 1000000))"; }
entered active 5
check "sign-ups for the first account are no alarm" says service note 'for the first account'
entered deactivating 5
check "nor while they close" says service note 'for the first account'
entered active 1000
check "past their time they are" says service bad 'open for too long'
for since in '' -5 0x; do
    unit vaultwarden-open-signups ActiveState=active "ActiveEnterTimestampMonotonic=$since"
    check "and when their time cannot be read ('$since')" says service bad 'cannot be told for how long'
done
echo >"$work/uptime"
entered active 5
check "also when that of the device cannot" says service bad 'cannot be told for how long'
echo "$uptime.50 1.00" >"$work/uptime"
unit vaultwarden-open-signups ActiveState=failed ActiveEnterTimestampMonotonic=1
check "once they ended the service counts" says service bad 'does not run'
touch "$work/no-systemctl"
check "without systemctl it is bad" says service bad 'systemctl --user does not answer'
rm "$work/no-systemctl"
mkdir "$work/few"
for program in bash dirname; do ln -s "$(command -v $program)" "$work/few/"; done
without_curl() { [ "$(PATH=$work/few "$BASH" "$lane/checks/service")" = 'bad curl is missing on this device' ]; }
check "without curl it is bad" without_curl
well

# The certificate.
check "a new certificate is good" says certificate ok
certificates 46 825
check "46 days are enough" says certificate ok
certificates 44 825
check "44 are not" says certificate bad 'server.pem ends within 45 days'
certificates 824 44
check "the CA counts too" says certificate bad 'ca.pem ends within 45 days'
certificates 0 825
sleep 1
check "one that has ended is bad" says certificate bad 'server.pem has ended'
certificates 824 825 DNS:made-up.example,IP:127.0.0.1
check "one for another name is bad" says certificate bad 'does not fit'
certificates 824 825 DNS:localhost
check "one without the address too" says certificate bad 'does not fit'
certificates 824 825
cp "$work/ca.kept" "$tls/ca.pem"
check "one of another CA too" says certificate bad 'does not fit'
echo damaged >"$tls/server.pem"
check "a damaged one too" says certificate bad 'server.pem cannot be read'
certificates 824 825
check "a new one is good again" says certificate ok
rm "$state/current"
mkdir -p "$work/empty/bin"
ln -s "$work/empty" "$state/current"
check "without openssl it is bad" says certificate bad 'openssl is missing'
rm "$state/current"
ln -s "$work/set" "$state/current"

# Failed sign-ins. The lines are those of Vaultwarden 1.38.0 after `start` has cleaned them.
line() { echo "[$(date -d "$1" '+%F %T').123][$2][ERROR] $3"; }
wrong_password() { line "$1" vaultwarden::api::identity 'Username or password is incorrect. Try again. IP: 192.0.2.7. Username: (hidden)'; }
times() { for _ in $(seq "$1"); do "${@:2}"; done; }
: >"$log"
check "an empty log is good" says sign-ins ok '0 failed'
times 20 wrong_password '2 hours ago' >"$log"
check "a person who mistypes is no alarm" says sign-ins ok '20 failed'
wrong_password '1 minute ago' >>"$log"
check "more than 20 are bad" says sign-ins bad '21 failed'
{ times 30 wrong_password '25 hours ago'; times 3 wrong_password '23 hours ago'; } >"$log"
check "a day later they are good again" says sign-ins ok '3 failed'
{
    line '1 hour ago' vaultwarden::api::identity 'Invalid client_id. IP: 192.0.2.7.'
    line '1 hour ago' vaultwarden::api::core::two_factor::authenticator \
        'Invalid TOTP code! Server time: 2026-01-01 00:00:00 UTC IP: 2001:db8::7'
    line '1 hour ago' vaultwarden::api::identity 'Two-step token is invalid. Try again.'
    line '1 hour ago' vaultwarden::ratelimit 'Too many login requests'
} >"$log"
check "a wrong key, code and a try past the limit count" says sign-ins ok '4 failed'
{
    line '1 hour ago' vaultwarden::api::core::webauthn_login 'Invalid credential. IP: 192.0.2.7.'
    line '1 hour ago' vaultwarden::api::core::webauthn_login \
        'The token associated with your request is invalid or has expired. A valid token is required to continue.'
} >"$log"
check "a passkey that is refused counts" says sign-ins ok '2 failed'
{
    line '1 hour ago' vaultwarden::api::core::two_factor::authenticator 'TOTP code is not a number'
    line '1 hour ago' vaultwarden::api::core::two_factor::webauthn "Can't recover login challenge"
    line '1 hour ago' vaultwarden::api::core::two_factor::webauthn 'Credential not present'
    line '1 hour ago' error 'Webauthn.'
    line '1 hour ago' error 'Serde.'
    line '1 hour ago' error '2FA Remember token not provided or expired'
    line '1 hour ago' error 'Invalid two factor provider'
    line '1 hour ago' vaultwarden::api::identity 'Invalid two factor provider'
} >"$log"
check "every refused second factor counts" says sign-ins ok '8 failed'
line '1 hour ago' error 'IP: 192.0.2.7. Username: (hidden)' >"$log"
check "an app that is too old counts" says sign-ins ok '1 failed'
{
    times 30 line '1 hour ago' vaultwarden::api::identity 'Registration not allowed or user already exists'
    times 30 line '1 hour ago' vaultwarden::ratelimit 'Too many requests'
    times 30 line '1 hour ago' error '2FA token not provided'
    times 30 line '1 hour ago' vaultwarden::auth 'Token is invalid'
    times 30 line '1 hour ago' error 'Unable to refresh login credentials: Invalid refresh token'
    times 30 line '1 hour ago' vaultwarden::api::core::webauthn_login 'Unable to complete WebAuthn registration.'
    times 30 line '1 hour ago' vaultwarden::api::core::accounts "AuthRequest doesn't exist. User not found"
    times 30 line '1 hour ago' panic "thread 'made-up' panicked at 'IP: made up'"
} >"$log"
check "nothing else does, also not what the check of sign-ups causes" says sign-ins ok '0 failed'
{ line '3 days ago' start 'made up'; times 15 wrong_password '3 hours ago'; } >"$log.1"
times 15 wrong_password '1 hour ago' >"$log"
check "the older part of the log counts too" says sign-ins bad '30 failed'
rm "$log"
check "also in the moment when there is no other" says sign-ins ok '15 failed'
times 2 wrong_password '5 hours ago' >"$log.1"
: >"$log"
check "a log that fills up within a day is bad" says sign-ins bad 'fills up within a day'
{ line '2 years' start 'made up'; times 3 wrong_password '20 days ago'; } >"$log.1"
times 2 wrong_password '1 hour ago' >"$log"
check "a line from a clock that was ahead does not make a full log" says sign-ins ok '2 failed'
rm "$log.1"
times 21 wrong_password '2 hours' >"$log"
check "failures from before a change of the time zone count" says sign-ins bad '21 failed'

# A log that is no longer written.
wrong_password '3 days ago' >"$log"
touch -d '3 days ago' "$log"
runs_for 7200
check "a log that is no longer written is bad" says sign-ins bad 'no longer written'
touch -d '3 days' "$log"
check "one with a time ahead too" says sign-ins bad 'no longer written'
: >"$log"
touch -d '2 hours ago' "$log"
check "an empty one too" says sign-ins bad 'no longer written'
times 21 wrong_password '1 hour ago' >"$log"
touch -d '2 hours ago' "$log"
check "what it holds still counts" says sign-ins bad '21 failed'
wrong_password '3 days ago' >"$log"
touch -d '3 days ago' "$log"
{ sleep 1.5; wrong_password '1 minute ago' >>"$log"; } &
check "a line that comes meanwhile makes it good" says sign-ins ok 'failed sign-ins'
wait $!
touch -d '3 days ago' "$log"
runs_for 600
check "a server that has just started may not have written yet" says sign-ins ok '1 failed'
unit vaultwarden ActiveState=inactive
check "one that is stopped writes nothing" says sign-ins ok '1 failed'
touch "$work/no-systemctl"
check "without systemctl it cannot be told" says sign-ins bad 'systemctl --user does not answer'
rm "$work/no-systemctl"
runs_for 7200
touch -d '50 minutes ago' "$log"
check "less than an hour is no alarm" says sign-ins ok '1 failed'
well
rm "$log"
mkdir "$log"
check "a log that cannot be read is bad" says sign-ins bad 'cannot be read'
rmdir "$log"
wrong_password '1 hour ago' >"$log"
check "and good again" says sign-ins ok '1 failed'

# The backup: four days without a change, with a run at each hour that makes one file a day.
backup_state=$HOME/.strongbox/vaultwarden-backup-state.json
began=$(date +%s)
time_of() { date -u -d "@$1" +%FT%T.0000000Z; }
run_at() {
    cat >"$backup_state" <<STATE
{
  "format": 1,
  "madeAt": "$(time_of $(($1 - $1 % 86400)))",
  "lastVerifiedAt": "$(time_of "$1")",
  "error": null,
  "places": {
    "rclone-0000000a": {
      "file": "made-up",
      "lastVerifiedAt": "$(time_of "$1")",
      "error": null
    }
  }
}
STATE
}
four_days() {
    local hour
    for hour in $(seq 0 96); do
        run_at $((began + hour * 3600))
        # Just before the next run.
        NOW=$((began + hour * 3600 + 3599)) says backup ok || return 1
    done
}
check "four days of hourly runs without a change stay good" four_days
last=$((began + 96 * 3600))
check "25 hours after the last run it is good" eval 'NOW=$((last + 25 * 3600)) says backup ok'
check "26 hours after it is bad" eval 'NOW=$((last + 26 * 3600)) says backup bad "26 hours ago"'
run_at $((last + 26 * 3600))
check "the next run makes it good" eval 'NOW=$((last + 26 * 3600)) says backup ok'

# As a whole.
for name in backup certificate service sign-ins update; do
    check "$name can be started" [ -x "$source/vaultwarden/checks/$name" ]
done
check "every check has said something" [ "$(wc -l <"$work/all-answers")" -gt 100 ]
for secret in 192.0.2.7 2001:db8 example.invalid made-up "$HOME" Username token; do
    check "no text holds $secret" eval '! grep -F -- "$secret" "$work/all-answers"'
done

echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
