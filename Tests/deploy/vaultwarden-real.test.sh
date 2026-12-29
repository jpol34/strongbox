#!/usr/bin/env bash
# needs: vaultwarden
# Runs `start` with the real Vaultwarden of the installed set, in a home folder and at a port of
# its own, with made-up accounts. It touches neither the service of this device nor its data.
set -u
unset INVOCATION_ID RUNTIME_DIRECTORY
source=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis" && pwd) || exit 1
set=$(readlink -e "$HOME/.local/state/strongbox-lapis/vaultwarden/current") ||
    { echo '  install.sh vaultwarden has not run here'; exit 1; }

work=$(mktemp -d) || exit 1
pid=''
clean_up() {
    [ -z "$pid" ] || { kill "$pid" && wait "$pid"; } 2>/dev/null
    rm -rf "${work:?}"
}
trap clean_up EXIT
mkdir "$work/tools" "$work/run" "$work/elsewhere"
cp -r "$source" "$work/lapis"
export HOME=$work/home XDG_RUNTIME_DIR=$work/run
state=$HOME/.local/state/strongbox-lapis/vaultwarden
data=$HOME/.local/share/strongbox-lapis/vaultwarden
ca=$HOME/.local/share/strongbox-lapis/tls/ca.pem
log=$state/vaultwarden.log
mkdir -p "$state" "$HOME/.config/strongbox-lapis"
ln -s "$set" "$state/current"
echo 'DOMAIN=https://vault.example' >"$HOME/.config/strongbox-lapis/config.env"
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
fixed=$port
echo "$fixed" >"$work/lapis/vaultwarden/port"
# The user manager knows nothing of this run.
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    *is-active*) echo inactive ;;
    *InvocationID*) echo made-up-invocation ;;
esac
STUB
chmod +x "$work/tools/systemctl"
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
# <path> [option of curl]... Prints the status, and keeps the body in $work/body.
ask() { curl -s -m 20 -o "$work/body" -w '%{http_code}' --cacert "$ca" "${@:2}" "https://localhost:$port$1"; }
gives() { [ "$(ask "${@:2}")" = "$1" ] || { echo "  $2 does not give $1: $(head -c 300 "$work/body")"; return 1; }; }
start() {
    port=$fixed
    "$work/lapis/vaultwarden/start" --allow-plain-file "$@" >"$work/out" 2>&1 &
    wait_for
}
start_open() {
    port=''
    INVOCATION_ID=made-up-invocation "$work/lapis/vaultwarden/start" --open-signups >"$work/out" 2>&1 &
    wait_for
}
wait_for() {
    pid=$!
    for _ in $(seq 300); do
        [ -n "$port" ] || read -r port 2>/dev/null <"$XDG_RUNTIME_DIR/strongbox-vaultwarden/open-port"
        [ -z "$port" ] || [ "$(ask /alive)" != 200 ] || return 0
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    cat "$work/out"
    return 1
}
ended() {
    for _ in $(seq 300); do
        kill -0 "$pid" 2>/dev/null || { wait "$pid"; code=$?; pid=''; return "$code"; }
        sleep 0.1
    done
    return 1
}
stop() { kill "$pid" && ended; }
json=(-H 'Content-Type: application/json')
token_for() { ask /identity/accounts/register/send-verification-email "${json[@]}" -d "{\"email\":\"$1\",\"name\":\"Made Up\"}"; }
sign_up() {
    ask /identity/accounts/register/finish "${json[@]}" -d "{\"email\":\"$1\",\"emailVerificationToken\":\"$2\",
        \"kdf\":0,\"kdfIterations\":600000,\"masterPasswordHash\":\"bWFkZSB1cA==\",\"key\":\"2.bWFkZQ==|dXA=|dXA=\",
        \"keys\":{\"publicKey\":\"bWFkZQ==\",\"encryptedPrivateKey\":\"2.bWFkZQ==|dXA=|dXA=\"}}"
}
# <address> <name> <password>
sign_in() {
    ask /identity/connect/token -H "CF-Connecting-IP: $1" -H 'Bitwarden-Client-Version: 2026.12.0' \
        --data-urlencode "username=$2" --data-urlencode "password=$3" -d grant_type=password -d client_id=web \
        -d 'scope=api offline_access' -d device_identifier=00000000-0000-4000-8000-000000000001 \
        -d device_name=made-up -d device_type=9
}
accounts() { "$set/bin/sqlite3" "$data/db.sqlite3" 'SELECT count(*) FROM users'; }

# The first account.
check "it starts open for the first account" start_open
check "at another port than the fixed one" [ "$port" != "$fixed" ]
check "which gives no answer" not curl -s -m 5 -o /dev/null --cacert "$ca" "https://localhost:$fixed/alive"
check "and is not in the log" not grep -qF ":$port" "$log"
check "a token for the first account" [ "$(token_for first@example.com)" = 200 ]
first=$(tr -d '"' <"$work/body")
check "and one for a second" [ "$(token_for second@example.com)" = 200 ]
second=$(tr -d '"' <"$work/body")
status=$(sign_up first@example.com "$first")
check "the first account is made: $status $(head -c 300 "$work/body")" [ "$status" = 200 ]
check "then sign-ups end by themselves" ended
check "one account is there" [ "$(accounts)" = 1 ]
check "with an account they do not open again" not start_open
check "and it says why" grep -qF 'an account exists' "$work/out"

# Closed, with settings around it that would open it.
cd "$work/elsewhere" || exit 1
printf 'SIGNUPS_ALLOWED=true\nADMIN_TOKEN=made-up\n' >.env
printf '[default]\naddress = "0.0.0.0"\n[default.limits]\njson = 1\n' >Rocket.toml
export SIGNUPS_ALLOWED=true ADMIN_TOKEN=made-up SIGNUPS_DOMAINS_WHITELIST=example.com INVITATIONS_ALLOWED=true \
    ROCKET_ADDRESS=0.0.0.0 DISABLE_ADMIN_TOKEN=true CONFIG_FILE=/made-up
check "it starts closed" start
check "a sign-up is refused" [ "$(token_for third@example.com)" = 400 ]
check "also with a token from before" [ "$(sign_up second@example.com "$second")" = 400 ]
check "there is still one account" [ "$(accounts)" = 1 ]
check "/admin is off" gives 404 /admin
check "and offers no sign-in" not grep -qi '<form' "$work/body"
check "/alive answers" gives 200 /alive
check "the web page loads" gives 200 /
check "without the CA nothing is trusted" not curl -s -m 5 -o /dev/null "https://localhost:$port/alive"
check "plain http gets no answer" not curl -s -m 5 -o /dev/null "http://localhost:$port/alive"
check "it listens on this device alone" [ "$(ss -Hltn "sport = :$port" | awk '{ print $4 }')" = "127.0.0.1:$port" ]

# Sign-ins.
check "the right password signs in" [ "$(sign_in 198.51.100.9 first@example.com bWFkZSB1cA==)" = 200 ]
for try in 1 2 3 4 5; do
    check "wrong sign-in $try is answered" [ "$(sign_in 198.51.100.7 first@example.com made-up-wrong)" = 400 ]
done
check "the sixth is refused" [ "$(sign_in 198.51.100.7 first@example.com made-up-wrong)" = 429 ]
check "another address still gets an answer" [ "$(sign_in 198.51.100.8 'made up typed password' made-up-wrong)" = 400 ]
ask /identity/accounts/register/finish "${json[@]}" -d '{"masterPasswordHash":"made-up-in-a-body"' >/dev/null
sleep 1
check "the log shows the address" [ "$(grep -cF 'IP: 198.51.100.7. Username: (hidden)' "$log")" -eq 5 ]
check "and no mail address, name, password or body" not grep -E 'example\.com|made.up|bWFkZ' "$log"

# What a stranger could make the server fetch or keep. Of the routes that answer without a sign-in,
# only these two would connect out, and write what they get.
files() { find "$data" -type f | sort; }
before=$(files)
check "no icon is fetched" gives 404 /icons/example.com/icon.png
check "no other sign-in service is asked" gives 400 \
    '/identity/connect/authorize?client_id=web&redirect_uri=x&state=x&code_challenge=x&code_challenge_method=S256'
check "and nothing of it is kept" [ "$("$set/bin/sqlite3" "$data/db.sqlite3" 'SELECT count(*) FROM sso_auth')" = 0 ]
check "no file is left behind" [ "$(files)" = "$before" ]

# Plain http requests, each of which makes Vaultwarden panic.
before=$(stat -c %s "$log")
for _ in $(seq 100); do curl -s -m 5 -o /dev/null "http://localhost:$port/"; done
check "it still answers over TLS" gives 200 /alive
grown=$(($(stat -c %s "$log") - before))
check "the log grew by less than 100 KB: $grown" [ "$grown" -lt 100000 ]
check "a panic is in the log once" [ "$(grep -c 'unexpected polling after handshake' "$log")" -eq 1 ]

# The server key.
opened=$XDG_RUNTIME_DIR/strongbox-vaultwarden/tls.key
secret=$(sed -n 2p "$opened")
check "the key is there" [ ${#secret} -gt 20 ]
plain=$HOME/.config/strongbox-lapis/sealed/vaultwarden-tls-key.plain
[ ! -e "$plain" ] || echo '  this device cannot seal, so the key is in a plain file'
check "the key is in no other file" [ -z "$(grep -rlF -- "$secret" "$HOME" "$XDG_RUNTIME_DIR" | grep -vxF -e "$opened" -e "$plain")" ]
check "a stop ends well" stop
check "the opened key is gone after it" [ ! -e "$opened" ]

echo '  The log:'
sed 's/^/    /' "$log"
echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
