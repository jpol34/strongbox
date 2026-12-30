#!/usr/bin/env bash
# Runs `logins` from a copied checkout with a stand-in for bw and its server, and with made-up logins.
# The job nix runs it with the real ones (logins-real.test.sh).
set -u
source=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis" && pwd) || exit 1
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1

work=$(mktemp -d) || exit 1
run=$(mktemp -d -p /dev/shm) || { rm -rf "${work:?}"; exit 1; }
watcher=''
clean_up() {
    [ -z "$watcher" ] || kill "$watcher" 2>/dev/null
    rm -rf "${work:?}" "${run:?}"
}
trap clean_up EXIT
mkdir -p "$work/checkout" "$work/set/bin" "$work/found"
cp -r "$source" "$work/checkout/lapis"
lane=$work/checkout/lapis/vaultwarden
chmod +x "$lane/logins" "$lane/../shared/open-secret"
# Shorter waits, so that a server that hangs does not take minutes here.
sed -i 's/^wait_for_others=.*/wait_for_others=20/; s/^answers_within=.*/answers_within=3/' "$lane/logins"
# The clock of the device is <work>/clock seconds ahead, for bw and the server too.
echo 0 >"$work/clock"
sed -i "s|\$EPOCHREALTIME|\$((\${EPOCHREALTIME/./} + \$(<'$work/clock') * 1000000))|" "$lane/logins"
export HOME=$work/home XDG_RUNTIME_DIR=$run
sealed=$HOME/.config/strongbox-lapis/sealed
tls=$HOME/.local/share/strongbox-lapis/tls
session=$XDG_RUNTIME_DIR/strongbox-logins
mkdir -p "$HOME/.local/state/strongbox-lapis/vaultwarden" "$sealed" "$tls"
ln -s "$work/set" "$HOME/.local/state/strongbox-lapis/vaultwarden/current"
echo made-up >"$tls/ca.pem"
cp "$here/bw-stand-in.py" "$work/set/bin/bw"
if sqlite=$(command -v sqlite3); then
    echo '  sqlite3: the real one'
    ln -s "$sqlite" "$work/set/bin/sqlite3"
else
    echo '  sqlite3: a stand-in, because it is not here'
    cp "$here/sqlite3-stand-in.py" "$work/set/bin/sqlite3"
fi
chmod +x "$work/set/bin/"*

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

# <Python> Changes the server, which is `s`.
server() {
    python3 - "$work/server.json" "$1" <<'PY'
import json, os, pathlib, sys, time
path = sys.argv[1]
s = json.load(open(path)) if os.path.exists(path) else {}
def changed(account=s):
    account["changed"] = time.time() + int(pathlib.Path(path).with_name("clock").read_text())
def login(name):
    return next(one for one in s["logins"] if one["name"] == name)
exec(sys.argv[2])
json.dump(s, open(path, "w"))
PY
}
asked() { python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$work/server.json" "$1"; }
seal() { printf '%s\n' "$2" >"$sealed/.new" && mv "$sealed/.new" "$sealed/$1.plain"; }
new_server() {
    rm -f "$work/server.json"
    server '
def add(number, name, password=None, username=None, totp=None, **more):
    s["logins"].append({"object": "item", "id": "00000000-0000-4000-8000-%012d" % number, "type": 1, "name": name,
        "notes": None, "login": {"username": username, "password": password, "totp": totp}, "deletedDate": None, **more})
changed()
s.update(state="up", allowed=5, master="made-up master, \"quoted\" \u00fc", client_id="user.made-up-client",
    client_secret="made-up-client-secret", code="314159", logins=[])
s["address"] = "https://localhost:'"$(cat "$lane/port")"'"
add(1, "mail", "made-up-word-1", "made-up-user-1", "MADEUPKEY1")
add(2, "mail old", "made-up-word-2", "made-up-user-2")
add(3, "Bank", " made\\up %s \"3\" \u00fc\n", "made-up-user-3")
add(4, "twin", "made-up-word-4")
add(5, "twin", "made-up-word-5")
add(6, "--field", "made-up-word-6")
add(7, "it'"'"'s; a \"name\"", "made-up-word-7")
add(8, "empty", "", None, "not a key")
add(9, "holder", "made-up-word-9", notes="see ghost", username="ghost")
add(10, "gone", "made-up-word-10", deletedDate="2026-01-01T00:00:00.000Z")
add(11, "line\nbreak\t\u001b[31m", "made-up-word-11")
s["logins"].append({"object": "item", "id": "00000000-0000-4000-8000-000000000012", "type": 2, "name": "a note",
    "notes": "made-up-word-12", "deletedDate": None})
'
    seal bw-client-id user.made-up-client
    seal bw-client-secret made-up-client-secret
    seal bw-master-password 'made-up master, "quoted" ü'
}
id() { printf '00000000-0000-4000-8000-%012d' "$1"; }
# Runs logins, and keeps the exit code, what it wrote and what it said.
logins() {
    "$lane/logins" "$@" >"$work/out" 2>"$work/said"
    code=$?
    cat "$work/said" >>"$work/all-said"
    return "$code"
}
# <value> <argument>... It gives exactly this, and says nothing.
gives() {
    logins "${@:2}"
    [ "$code" -eq 0 ] && [ ! -s "$work/said" ] && printf '%s' "$1" | cmp -s - "$work/out" ||
        { echo "  $code: $(cat "$work/said")"; return 1; }
}
# <exit code> <text on stderr> <argument>... It writes nothing to stdout.
ends() {
    logins "${@:3}"
    [ "$code" -eq "$1" ] && grep -qF -- "$2" "$work/said" && [ ! -s "$work/out" ] ||
        { echo "  $code: $(cat "$work/said")"; return 1; }
}
# <value> <reason> <argument>... It gives the value with the warning.
old() {
    logins "${@:3}"
    [ "$code" -eq 0 ] && [ "$(cat "$work/out")" = "$1" ] && grep -qF -- "$2" "$work/said" &&
        [ "$(wc -l <"$work/said")" -eq 1 ] && ! grep -qF mail "$work/said" &&
        grep -qE 'may be old, last read from the server at 20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}[+-][0-9]{4}: ' "$work/said" ||
        { echo "  $code: $(cat "$work/said")"; return 1; }
}
calls() { grep -c "^$1" "$work/calls"; }
forget() { rm -rf "${session:?}"; : >"$work/calls"; }
# As if the wait after a refusal were over.
later() { sed -i 's/^[0-9]*/0/' "$session/refused"; }
# <seconds> <seconds> Whether the wait after the last refusal is between these two.
waits() {
    local until up
    read -r until _ <"$session/refused" && read -r up _ </proc/uptime || return
    up=$((until / 100 - ${up%.*}))
    [ "$up" -ge "$1" ] && [ "$up" -le "$2" ] || { echo "  $up seconds"; return 1; }
}

# How it is called.
new_server
for wrong in '' get 'get a b' 'get --field' 'get --field notes mail' 'get --other mail' 'list a' 'sync a' other; do
    # shellcheck disable=SC2086
    check "a wrong call: $wrong" ends 64 usage: $wrong
done
check "an empty name" ends 64 usage: get ''
check "none of them asked bw" [ ! -e "$work/calls" ]

# Before everything is there.
rm "$sealed/bw-client-secret.plain"
check "a value that is not sealed" ends 1 'no value named bw-client-secret' get mail
seal bw-client-secret made-up-client-secret
mv "$tls/ca.pem" "$tls/away"
check "no CA" ends 1 'ca.pem is missing' get mail
mv "$tls/away" "$tls/ca.pem"
XDG_RUNTIME_DIR=$work/none check "no run-time folder" ends 1 'no run-time folder' get mail
mkdir -m 700 "$work/on-disk"
case $(stat -f -c %T "$work/on-disk") in
    tmpfs) echo '  not tested: a run-time folder on a disk, because /tmp is in memory here' ;;
    *)
        XDG_RUNTIME_DIR=$work/on-disk check "a run-time folder on a disk" ends 1 'not in memory' get mail
        check "gets no file" [ -z "$(find "$work/on-disk" -type f)" ]
        ;;
esac
server 's["state"] = "down"'
check "the server is down and nothing is kept" ends 1 'does not answer' get mail
check "and no value that was opened stays" [ ! -e "$session/new" ]
server 's["state"] = "brings no logins"'
check "a sign-in that brought no logins is not taken for an empty vault" ends 1 'no logins are kept here yet' get mail
forget

# Reading.
new_server
check "the first read" gives made-up-word-1 get mail
check "signs in once" [ "$(asked signed_in)" = 1 ]
check "a repeated read" gives made-up-word-1 get mail
check "the user name" gives made-up-user-1 get --field username mail
check "the code" gives 314159 get --field totp mail
check "with --fresh" gives made-up-word-1 get --fresh --field password mail
check "all with one sign-in" [ "$(asked signed_in)" = 1 ]
check "and one unlock" [ "$(calls unlock)" = 1 ]
rm "$session/key"
check "without the session file" gives made-up-word-1 get mail
echo made-up-old-key >"$session/key"
check "with a session that has ended" gives made-up-word-1 get mail
check "still one sign-in" [ "$(asked signed_in)" = 1 ]
check "a value keeps its spaces, signs and last line break" gives $' made\\up %s "3" ü\n' get Bank
check "the whole name counts, not a part" gives made-up-word-1 get mail
check "small and capital letters are the same" gives made-up-word-1 get MAIL
check "an ID" gives made-up-word-5 get "$(id 5)"
check "a name that begins with a dash" gives made-up-word-6 get -- --field
check "a name with quotes" gives made-up-word-7 get "it's; a \"name\""
check "it needs only the home folder around it" [ "$(env -i HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" "$lane/logins" get mail)" = made-up-word-1 ]
export BW_SESSION=x BW_CLEANEXIT=true BW_QUIET=true BITWARDENCLI_DEBUG=true NODE_OPTIONS=--x \
    NODE_TLS_REJECT_UNAUTHORIZED=0 HTTPS_PROXY=http://x BW_PASSWORD=x answer=x stale=x files=x settings=x
check "settings of the caller change nothing" gives made-up-word-1 get mail
unset BW_SESSION BW_CLEANEXIT BW_QUIET BITWARDENCLI_DEBUG NODE_OPTIONS NODE_TLS_REJECT_UNAUTHORIZED HTTPS_PROXY \
    BW_PASSWORD answer stale files settings

# What has no value.
check "several with this name" ends 2 "$(id 4)" get twin
check "both are listed" grep -qF "$(id 5)" "$work/said"
check "without their values" not grep -qiE 'made-up|6D6164652D7570' "$work/said"
check "a part of several names" ends 2 'mail old' get mai
check "a part of one name gives its name, not its value" ends 3 "$(id 2)" get 'mail o'
check "a name that is there nowhere" ends 3 'no login has this name' get nothing
check "text in a note or a user name is no match" ends 3 'no login has this name' get ghost
check "a deleted login" ends 3 'no login has this name' get gone
check "a deleted login by its ID" ends 3 'no login has this name' get "$(id 10)"
check "an item that is no login" ends 3 'no login has this name' get 'a note'
check "no password" ends 1 'has no password' get empty
check "no user name" ends 1 'has no username' get --field username empty
check "no code" ends 1 'has no totp' get --field totp Bank
check "a key that gives no code" ends 1 'no code' get --field totp empty
check "the list" logins list
check "has ten lines" [ "$(wc -l <"$work/out")" = 10 ]
check "with ID and name" grep -qxF "$(id 1)"$'\tmail' "$work/out"
check "without control characters in a name" grep -qxF "$(id 11)"$'\tline break  [31m' "$work/out"
check "and without a value" not grep -q made-up "$work/out"

# Changes on the server.
server 'changed(); login("mail")["login"]["password"] = "made-up-word-new"'
check "a changed login gives the new value" gives made-up-word-new get mail
server 'changed(); login("mail")["login"]["password"] = "made-up-word-newer"; s["allowed"] = 0'
signed_in=$(asked signed_in)
check "at the limit it gives the old one and says so" old made-up-word-new 'no more sign-ins' get mail
: >"$work/calls"
check "again" old made-up-word-new 'no more sign-ins' get mail
check "without asking the server again" [ "$(calls sync)" = 0 ]
check "--fresh gives nothing then" ends 4 'no more sign-ins' get --fresh mail
check "sync says it too" ends 4 'no more sign-ins' sync
check "the list says it" old "$("$lane/logins" list 2>/dev/null)" 'no more sign-ins' list
check "a login that is not there: the warning comes first" ends 3 'may be old' get nothing
server 's["allowed"] = 1'
later
check "after the wait it gives the new one" gives made-up-word-newer get mail
check "with one sign-in" [ "$(asked signed_in)" = $((signed_in + 1)) ]
check "sync alone" gives '' sync

# The server is away, as in an update or a restart.
server 's["state"] = "down"; changed(); login("mail")["login"]["password"] = "made-up-word-4th"; s["allowed"] = 5'
check "a server that is down" old made-up-word-newer 'does not answer' get mail
check "with --fresh" ends 4 'does not answer' get --fresh mail
rm "$session/key"
check "without the session file" old made-up-word-newer 'does not answer' get mail
server 's["state"] = "hangs"'
check "a server that hangs" old made-up-word-newer 'does not answer' get mail
: >"$work/calls"
check "again" old made-up-word-newer 'does not answer' get mail
check "is not asked within a minute, because a sign-in may have counted" [ "$(calls sync)" = 0 ]
check "but after it" waits 50 60
later
began=$SECONDS
pids=()
for number in 1 2 3 4 5; do
    "$lane/logins" get mail >"$work/hang-$number" 2>/dev/null &
    pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done
check "five at once share one wait: $((SECONDS - began)) s" [ $((SECONDS - began)) -le 9 ]
check "and all have the value" [ "$(cat "$work"/hang-* | grep -o made-up-word-newer | wc -l)" = 5 ]
later
server 's["state"] = "certificate"'
check "a certificate that does not fit" old made-up-word-newer 'certificate of the password server' get mail
check "has nothing to wait for" not waits 1 99999
server 's["state"] = "error"'
check "a server with an error" old made-up-word-newer 'gives an error' get mail
later
server 's["state"] = "up"'
check "once it is back, at once the new value" gives made-up-word-4th get mail

# A new master password, API key and copy.
server 'changed(); s["master"] = "made-up master 2"; s["allowed"] = 5; s["signed_in"] = 0'
check "a new master password" ends 1 'must be sealed again (bw-master-password)' get mail
check "one new sign-in, after the sync that found it" [ "$(asked signed_in)" = 2 ]
for _ in 1 2 3 4 5; do check "again" ends 1 'must be sealed again (bw-master-password)' get mail; done
check "no call after it signs in" [ "$(asked signed_in)" = 2 ]
seal bw-master-password 'made-up master 2'
check "sealed again, it reads at once" gives made-up-word-4th get mail
check "without a sign-in" [ "$(asked signed_in)" = 2 ]

server 's["master"] = "made-up master 3"; changed(); s["signs_out_with"] = "something else"; s["allowed"] = 5'
seal bw-master-password 'made-up master 3'
check "changed on both sides, it reads, whatever bw says as it signs out" gives made-up-word-4th get mail
server 's["master"] = "made-up master 2"; changed()'
seal bw-master-password 'made-up master 2'

forget
seal bw-client-secret made-up-wrong
server 's["allowed"] = 5; s["signed_in"] = 0'
for _ in 1 2 3; do check "a wrong API key" ends 1 'refuses the API key' get mail; done
check "is tried once" [ "$(asked signed_in)" = 1 ]
check "in two hours" waits 7100 7200
seal bw-client-secret made-up-client-secret
check "sealed again, it signs in at once" gives made-up-word-4th get mail
server 's["client_secret"] = "made-up-client-secret-2"; changed(); s["signed_in"] = 0'
for _ in 1 2 3; do check "an API key that was changed" old made-up-word-4th 'refuses the API key' get mail; done
check "is tried once too" [ "$(asked signed_in)" = 1 ]
seal bw-client-secret made-up-client-secret-2
server 's["allowed"] = 5; changed(); login("mail")["login"]["password"] = "made-up-word-5th"'
check "sealed again, it reads the new value with no other step" gives made-up-word-5th get mail
check "with --fresh too" gives made-up-word-5th get --fresh mail
server 's["signed_in"] = 0'
seal bw-client-secret made-up-wrong
for _ in 1 2 3; do check "a wrong secret for the same account" old made-up-word-5th 'refuses the API key' get mail; done
check "is tried once as well" [ "$(asked signed_in)" = 1 ]
check "in two hours too" waits 7100 7200
check "and --fresh gives nothing" ends 4 'refuses the API key' get --fresh mail
check "nor sync" ends 4 'refuses the API key' sync
rm "$session/key"
check "also without the session file" old made-up-word-5th 'refuses the API key' get mail
echo made-up-old-key >"$session/key"
check "and with a session that has ended" old made-up-word-5th 'refuses the API key' get mail
check "still one try" [ "$(asked signed_in)" = 1 ]
server 's["state"] = "down"'
seal bw-client-id user.made-up-client
seal bw-client-secret made-up-client-secret-2
check "both sealed again while the server is down" old made-up-word-5th 'does not answer' get mail
server 's["state"] = "up"; s["allowed"] = 0'
check "and at the limit" old made-up-word-5th 'no more sign-ins' get mail
later
server 's["allowed"] = 5; s["signed_in"] = 0; changed(); login("mail")["login"]["password"] = "made-up-word-4th"'
check "and then" gives made-up-word-4th get mail
check "with one sign-in" [ "$(asked signed_in)" = 1 ]

# A sealed master password alone. The session key opens the copy until the server changes too.
server 's["signed_in"] = 0; s["allowed"] = 5'
seal bw-master-password made-up-other
check "a new master password alone changes nothing while the session is good" gives made-up-word-4th get mail
check "and needs no sign-in" [ "$(asked signed_in)" = 0 ]
rm "$session/key"
for _ in 1 2 3; do check "without the session file it must fit" ends 1 'must be sealed again (bw-master-password)' get mail; done
check "with one sign-in for all" [ "$(asked signed_in)" = 1 ]
check "the next in two hours" waits 7100 7200
seal bw-master-password 'made-up master 2'
check "sealed right, it reads" gives made-up-word-4th get mail

# Another account, while the first one is still there and its API key still works.
server 's["allowed"] = 5
s["second"] = {"client_id": "user.made-up-second", "client_secret": "made-up-second-secret", "master": "made-up second master",
    "logins": [dict(login("mail"), login={"username": None, "password": "made-up-word-second", "totp": None})]}
changed(s["second"])'
seal bw-client-id user.made-up-second
check "half of the sealing: nothing from the first account" ends 1 'refuses the API key' get mail
check "its copy is gone" [ ! -e "$session/data" ]
seal bw-client-secret made-up-second-secret
check "another account whose master password is not sealed yet" ends 1 'must be sealed again (bw-master-password)' get mail
seal bw-master-password 'made-up second master'
check "another account gives its own value" gives made-up-word-second get mail
check "and has only its own logins" ends 3 'no login has this name' get Bank
seal bw-client-id user.made-up-client
server 's["state"] = "down"; s["allowed"] = 5'
check "back while the server is down: no value of the other account" ends 1 'does not answer' get mail
check "nor with a second call" ends 1 'does not answer' get mail
server 's["state"] = "up"'
seal bw-client-secret made-up-client-secret-2
seal bw-master-password 'made-up master 2'
check "back" gives made-up-word-4th get mail
rm "$sealed/bw-client-id.plain"
check "without a sealed value nothing is read" ends 1 'no value named bw-client-id' get mail
seal bw-client-id user.made-up-client
check "sealed again" gives made-up-word-4th get mail

# The API key is sealed again just after a call has opened the old one.
mv "$lane/../shared/open-secret" "$lane/../shared/open-secret-itself"
cat >"$lane/../shared/open-secret" <<STUB
#!/usr/bin/env bash
"\$(dirname "\$0")/open-secret-itself" "\$@" || exit
[ "\$1" != bw-client-secret ] || [ ! -e "$work/next" ] || mv "$work/next" "$sealed/bw-client-secret.plain"
STUB
chmod +x "$lane/../shared/open-secret"
server 's["allowed"] = 5'
seal bw-client-secret made-up-client-secret-2
echo made-up-client-secret-3 >"$work/next"
check "a call reads with the key it has opened" gives made-up-word-4th get mail
check "while another one is sealed" [ ! -e "$work/next" ]
mv "$lane/../shared/open-secret-itself" "$lane/../shared/open-secret"
server 's["client_secret"] = "made-up-client-secret-3"; changed(); login("mail")["login"]["password"] = "made-up-word-9th"'
check "the next call takes the new one" gives made-up-word-9th get mail
server 's["client_secret"] = "made-up-client-secret-2"; changed(); login("mail")["login"]["password"] = "made-up-word-4th"'
seal bw-client-secret made-up-client-secret-2
check "and back" gives made-up-word-4th get mail

# The clock was ahead at the last sync and is set back. bw then sees nothing new.
server 's["allowed"] = 5; s["signed_in"] = 0'
echo 3600 >"$work/clock"
check "a clock that is ahead" gives made-up-word-4th get mail
echo 0 >"$work/clock"
server 'changed(); login("mail")["login"]["password"] = "made-up-word-6th"; s["allowed"] = 0'
check "set back, at the limit: the old value with the warning" old made-up-word-4th 'no more sign-ins' get mail
later
server 's["allowed"] = 5'
check "set back, it still gives the new value" gives made-up-word-6th get mail
check "with one sign-in" [ "$(asked signed_in)" = 1 ]
check "and later calls need none" gives made-up-word-6th get --fresh mail
check "none" [ "$(asked signed_in)" = 1 ]
echo 3600 >"$work/clock"
server 's["signed_in"] = 0; s["allowed"] = 5'
: >"$session/data/data.json"
server 's["state"] = "down after the sign-in"'
check "a sign-in with a clock that is ahead, and no sync after it" ends 1 'no logins are kept here yet' get mail
echo 0 >"$work/clock"
server 's["state"] = "up"; changed(); login("mail")["login"]["password"] = "made-up-word-4th"'
check "set back before the first sync" gives made-up-word-4th get mail
echo 2 >"$work/clock"
check "two seconds ahead" gives made-up-word-4th get mail
echo 0 >"$work/clock"
server 'changed(); login("mail")["login"]["password"] = "made-up-word-7th"; s["allowed"] = 5'
check "two seconds back" gives made-up-word-7th get mail
echo 3600 >"$work/clock"
: >"$work/calls"
check "a clock that is set forward needs no sign-in" gives made-up-word-7th get mail
check "none" not grep -q force "$work/calls"
echo 0 >"$work/clock"
server 'changed(); login("mail")["login"]["password"] = "made-up-word-4th"; s["allowed"] = 5'
check "back again" gives made-up-word-4th get mail

echo 3600 >"$work/clock"
server 's["state"] = "hangs after the sync"'
check "a sync that is cut off with a clock that is ahead" old made-up-word-4th 'does not answer' get mail
later
echo 0 >"$work/clock"
server 's["state"] = "up"; changed(); login("mail")["login"]["password"] = "made-up-word-10th"'
check "set back after it" gives made-up-word-10th get mail
server 'changed(); login("mail")["login"]["password"] = "made-up-word-4th"; s["allowed"] = 5'
check "and the next change" gives made-up-word-4th get mail

# Marks of a run-time folder that outlived a restart lie in the future of the new uptime.
server 'changed(); login("mail")["login"]["password"] = "made-up-word-8th"'
echo "99999999999 1" >"$session/synced"
echo "99999999999 away" >"$session/failed"
check "a sync before a restart does not count" gives made-up-word-8th get mail
server 'changed(); login("mail")["login"]["password"] = "made-up-word-4th"; s["allowed"] = 5'
check "and the next one" gives made-up-word-4th get mail

# bw fails for a reason that no sealing repairs.
server 's["state"] = "broken"; s["allowed"] = 5'
rm "$session/key"
check "bw fails twice" ends 1 'gives an error' get mail
check "it waits a minute, not two hours" waits 50 60
later
server 's["state"] = "up"; s["allowed"] = 5'
check "then it reads" gives made-up-word-4th get mail

# A zero byte cannot stand in what a program gets as text.
server 'changed(); login("mail old")["login"].update(password="made-up\0cut", totp="A\0B"); login("mail old")["name"] = "mail\0old"'
check "a value with a zero byte is not cut off" ends 1 'zero byte' get "$(id 2)"
check "nor a key of codes" ends 1 'zero byte' get --field totp "$(id 2)"
check "a list with such a name" logins list
check "shows all of it" grep -qxF "$(id 2)"$'\tmail old' "$work/out"
server 'changed(); s["allowed"] = 5
s["logins"][1].update(name="mail old", login={"username": "made-up-user-2", "password": "made-up-word-2", "totp": None})'

# A copy that is damaged.
: >"$session/data/data.json"
check "a copy that a killed bw left empty is made anew" gives made-up-word-4th get mail
echo '{"server": "x"}' >"$session/data/data.json"
check "and one that is signed out" gives made-up-word-4th get mail
forget
server 's["allowed"] = 0'
check "the limit at the first sign-in" ends 1 'Try again in five minutes' get mail
check "is not asked for again" ends 1 'Try again in five minutes' get mail
check "before it is over" [ "$(calls login)" = 1 ]
check "which takes five minutes" waits 290 300
forget
server 's["allowed"] = 5; s["signed_in"] = 0; s["state"] = "hangs after the sign-in"'
for _ in 1 2 3; do check "a sign-in that is cut off" ends 1 'does not answer' get mail; done
check "counts, so it is sent once" [ "$(asked signed_in)" = 1 ]
check "in a minute" waits 45 60
server 's["state"] = "up"'
server 's["allowed"] = 5; s["signed_in"] = 0'

# Many at once, as after a restart of the device.
forget
pids=() right=0
for number in $(seq 10); do
    "$lane/logins" get mail >"$work/many-$number" 2>&1 &
    pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done
for number in $(seq 10); do [ "$(cat "$work/many-$number")" != made-up-word-4th ] || right=$((right + 1)); done
check "ten at once give ten answers: $right" [ "$right" = 10 ]
check "with one sign-in" [ "$(asked signed_in)" = 1 ]

# A call that is killed while it holds the lock.
server 's["slow"] = 1'
"$lane/logins" get mail >/dev/null 2>&1 &
killed=$!
sleep 0.5
{ kill -KILL "$killed" && wait "$killed"; } 2>/dev/null
check "after a killed call the next one reads" gives made-up-word-4th get mail
server 's["slow"] = 0'
sed 's/^wait_for_others=.*/wait_for_others=1/' "$lane/logins" >"$lane/impatient"
chmod +x "$lane/impatient"
flock "$session/lock" sleep 30 &
holder=$!
sleep 0.3
"$lane/impatient" get mail >"$work/out" 2>"$work/said"
check "a wait for the lock has an end" [ "$?" = 1 ]
check "and says so" grep -qF 'another call is still at work' "$work/said"
pkill -P "$holder"
wait "$holder" 2>/dev/null

# Another server, for the check of an update.
export LOGINS_SERVER=https://localhost:20999
check "another server needs a folder of its own" ends 64 LOGINS_SESSION get mail
LOGINS_SESSION=$work/outside check "in the run-time folder" ends 64 'in the run-time folder' get mail
LOGINS_SESSION=$XDG_RUNTIME_DIR/../outside check "also behind dots" ends 64 'in the run-time folder' get mail
export LOGINS_SESSION=$XDG_RUNTIME_DIR/check
cp "$work/server.json" "$work/kept.json"
server 's["address"] = "https://localhost:20999"; login("mail")["login"]["password"] = "made-up-word-copy"'
check "it reads the other server" gives made-up-word-copy get mail
# The same folder for two addresses.
cp "$work/server.json" "$work/copy.json"
cp "$work/kept.json" "$work/server.json"
server 's["address"] = "https://localhost:20998"; s["allowed"] = 5'
LOGINS_SERVER=https://localhost:20998 check "a second address in the same folder gives its own value" gives made-up-word-4th get mail
server 's["state"] = "down"'
check "and nothing of it for the first" ends 1 'does not answer' get mail
cp "$work/copy.json" "$work/server.json"
server 's["logins"] = []; changed(); s["allowed"] = 5'
check "a server with an empty vault has no such login" ends 3 'no login has this name' get --fresh mail
mkdir -p "$work/other-set/bin"
cp -P "$work/set/bin/sqlite3" "$work/other-set/bin/"
printf '#!/bin/bash\ntouch %q\nexec %q "$@"\n' "$work/other-bw" "$work/set/bin/bw" >"$work/other-set/bin/bw"
chmod +x "$work/other-set/bin/bw"
LOGINS_PROGRAMS=$work/other-set check "with the programs of another set" ends 3 'no login has this name' get --fresh mail
check "it runs those" [ -e "$work/other-bw" ]
LOGINS_PROGRAMS=$work/none check "a set that is not there" ends 1 'programs are not here' get mail
LOGINS_SERVER='' LOGINS_PROGRAMS=$work/other-set check "another set only for another server" ends 64 LOGINS_SERVER get mail
LOGINS_SERVER=https://example.com check "no server outside of this device" ends 64 LOGINS_SERVER get mail
unset LOGINS_SERVER LOGINS_SESSION
cp "$work/kept.json" "$work/server.json"
check "the copy of the service is another one" gives made-up-word-4th get mail

# Where secrets can be seen. The watcher looks at every process of this user, also at itself being
# shown a made-up value on purpose.
cat >"$work/watch.py" <<'PY'
import os, pathlib, sys
work = pathlib.Path(sys.argv[1])
secrets = [line.encode() for line in (work / "secrets").read_text().splitlines()]
seen = set()
while not (work / "enough").exists():
    for entry in os.listdir("/proc"):
        if not entry.isdigit() or int(entry) == os.getpid():
            continue
        for part in ("cmdline", "environ"):
            try:
                text = pathlib.Path("/proc", entry, part).read_bytes()
                line = pathlib.Path("/proc", entry, "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace")
            except OSError:
                continue
            for number, secret in enumerate(secrets):
                if secret in text:
                    seen.add(f"{part} {number} {line[:200]}")
        (work / "looked").touch()
(work / "seen").write_text("".join(sorted(line + "\n" for line in seen)))
PY
printf '%s\n' made-up-client-secret-2 'made-up master 2' made-up-word-4th made-up-user-1 MADEUPKEY1 >"$work/secrets"
watch() {
    rm -f "$work/enough" "$work/looked" "$work/seen"
    python3 "$work/watch.py" "$work" &
    watcher=$!
    until [ -e "$work/looked" ]; do sleep 0.05; done
}
enough() {
    touch "$work/enough"
    wait "$watcher"
    watcher=''
}
watch
bash -c 'sleep 1; :' made-up-word-4th &
planted=$!
X='made-up master 2' sleep 1
wait "$planted"
enough
check "the watcher finds a value in an argument" grep -q '^cmdline 2 ' "$work/seen"
check "and one in an environment" grep -q '^environ 1 .*sleep' "$work/seen"
forget
server 's["slow"] = 0.3; s["allowed"] = 5'
watch
check "a read under watch" gives made-up-word-4th get mail
check "and a code" gives 314159 get --field totp mail
enough
check "bw alone has the master password and the API key" [ "$(grep -c '^environ [01] .*set/bin/bw \(unlock\|login\)' "$work/seen")" = 2 ]
check "nothing else has a secret: $(grep -v '^environ [01] .*set/bin/bw' "$work/seen")" \
    not grep -qv '^environ [01] .*set/bin/bw \(unlock\|login\)' "$work/seen"

cp "$work/sessions" "$work/patterns"
cat "$work/secrets" >>"$work/patterns"
printf '%s\n' made-up-word made-up-user >>"$work/patterns"
search() { grep -rlFf "$work/patterns" "$HOME" "$work/checkout" "$work/on-disk" "$work/all-said" "$work/calls" /tmp/logins* 2>/dev/null | grep -v '/sealed/bw-[a-z-]*\.plain$'; }
echo made-up-word-1 >"$HOME/planted"
check "the search finds a value in a file" [ "$(search)" = "$HOME/planted" ]
rm "$HOME/planted"
check "no secret is in a file outside of the run-time folder: $(search)" [ -z "$(search)" ]
check "the run-time folder is closed to others" [ "$(stat -c %a "$session")" = 700 ]
check "so are its files" [ -z "$(find "$session" -type f -perm /077)" ]
check "no value of a login is in the run-time folder" not grep -rqF -e made-up-word -e 'made-up master' "$session"
check "bw was never called wrongly: $(sort -u "$work/complaints" 2>/dev/null)" [ ! -e "$work/complaints" ]

echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
