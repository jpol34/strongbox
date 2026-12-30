#!/usr/bin/env bash
# needs: nix
# Updates a real Vaultwarden 1.37.5 to 1.38.0 with `update-lane`, Nix and the real bw, in a home folder
# and at a port of its own, with an account and logins made up in the run. Before that it offers two
# versions made up from 1.38.0: one shows an empty vault, the other changes the data as the service and
# ends. Only systemctl and the backup are stand-ins. No made-up value is printed.
set -u
unset INVOCATION_ID RUNTIME_DIRECTORY LOGINS_SERVER LOGINS_SESSION LOGINS_PROGRAMS LD_LIBRARY_PATH
source=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis" && pwd) || exit 1

work=$(mktemp -d) || exit 1
run=$(mktemp -d -p /dev/shm) || { rm -rf "${work:?}"; exit 1; }
clean_up() {
    "$work/tools/systemctl" --user stop vaultwarden.service 2>/dev/null
    rm -rf "${work:?}" "${run:?}"
}
trap clean_up EXIT
mkdir "$work/tools" "$work/home"
cp -r "$source" "$work/lapis"
# What Nix has fetched in the steps before.
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$HOME/.cache}
export WORK=$work HOME=$work/home XDG_RUNTIME_DIR=$run
units=$HOME/.config/systemd/user
mkdir -p "$HOME/.local/state/strongbox-lapis/vaultwarden" "$HOME/.config/strongbox-lapis" "$units"
ln -s "$work/lapis/vaultwarden/units/vaultwarden.service" "$units/"
echo 'DOMAIN=https://vault.example' >"$HOME/.config/strongbox-lapis/config.env"
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
echo "$port" >"$work/lapis/vaultwarden/port"
sed -i 's/^get_well=.*/get_well=40/' "$work/lapis/shared/update-lane"

# The user manager knows nothing of this home folder.
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
file=$WORK/service-pid unit=${!#}
runs() { [ -s "$file" ] && kill -0 "$(cat "$file")" 2>/dev/null; }
state() { if [ "$unit" = vaultwarden.service ] && runs; then echo active; else echo inactive; fi; }
case "$2 $unit" in
    'show '*)
        case "$*" in
            *' ActiveState '*) state ;;
            *' ActiveEnterTimestampMonotonic '*) echo 0 ;;
            *' InvocationID '*) echo made-up-invocation ;;
            *) echo made-up ;;
        esac
        ;;
    'is-active '*) state ;;
    'stop vaultwarden.service')
        echo stop >>"$WORK/stops"
        ! runs || { kill "$(cat "$file")"; while runs; do sleep 0.1; done; }
        rm -f "$file"
        ;;
    'start vaultwarden.service')
        runs && exit
        # The service holds no lock of the lane.
        setsid bash -c 'for fd in /proc/$$/fd/*; do fd=${fd##*/}; [ "$fd" -le 2 ] || eval "exec $fd>&-"; done
            echo $$ >"$WORK/service-pid"; exec "$WORK/lapis/vaultwarden/start" --allow-plain-file' </dev/null >>"$WORK/service-said" 2>&1 &
        for _ in $(seq 100); do [ ! -s "$file" ] || break; sleep 0.05; done
        ;;
esac
STUB
chmod +x "$work/tools/systemctl"
export PATH=$work/tools:$PATH

PORT=$port python3 -I -u - <<'PY'
import base64, hashlib, hmac, json, os, pathlib, re, secrets, shutil, ssl, subprocess, sys, time
import urllib.error, urllib.parse, urllib.request

# Both were nixos-unstable, so that every program of them is built.
OLD, NEW = "23bf3288d87fd6d46b0f2ef6e7050b770839f5d6", "cdaea047fcab9e534ffff5011e32872ec500665d"
WORK, HOME, RUNTIME = (pathlib.Path(os.environ[name]) for name in ("WORK", "HOME", "XDG_RUNTIME_DIR"))
PORT = int(os.environ["PORT"])
LAPIS = WORK / "lapis"
STATE = HOME / ".local/state/strongbox-lapis/vaultwarden"
DATA = HOME / ".local/share/strongbox-lapis/vaultwarden"
CA = HOME / ".local/share/strongbox-lapis/tls/ca.pem"
EMAIL, MASTER = "made-up-%s@example.com" % secrets.token_hex(4), "made-up-master-" + secrets.token_hex(12)
hidden = [EMAIL, MASTER]
said = []
passed = failed = 0


def scrub(text):
    for value in sorted(hidden, key=len, reverse=True):
        text = text.replace(value, "<hidden>")
    return text


def check(name, good, detail=""):
    global passed, failed
    passed, failed = passed + bool(good), failed + (not good)
    print("  ok: " + name if good else "  not ok: %s %s" % (name, scrub(str(detail))), flush=True)


# ---- the sets ----

def nix(*arguments):
    return subprocess.run(["nix", "--extra-experimental-features", "nix-command flakes", *arguments], check=True)


FLAKE = (LAPIS / "flake.nix").read_text()
URL = 'nixpkgs-vaultwarden.url = "github:NixOS/nixpkgs/'
PROGRAM = "            pkgs.vaultwarden\n"
assert FLAKE.count(URL + 'nixos-unstable"') == 1 and FLAKE.count(PROGRAM) == 1


def flake(revision, version=None, script=""):
    text = FLAKE.replace(URL + "nixos-unstable", URL + revision)
    if version:
        text = text.replace(PROGRAM, """            (pkgs.runCommand "vaultwarden-%s" { pname = "vaultwarden"; version = "%s"; } ''
              mkdir -p $out/bin
              cp ${pkgs.writeShellScript "made-up-server" ''
                real=${pkgs.vaultwarden}/bin/vaultwarden
                PATH=${pkgs.coreutils}/bin:${pkgs.lib.getBin pkgs.sqlite}/bin
%s
              ''} $out/bin/vaultwarden
            '')
""" % (version, version, script))
    return text


EMPTY = """
                [ $# -eq 0 ] || exec "$real" "$@"
                mkdir "$DATA_FOLDER/shown"
                cp "$DATA_FOLDER"/db.sqlite3* "$DATA_FOLDER"/rsa_key* "$DATA_FOLDER/shown/"
                sqlite3 "$DATA_FOLDER/shown/db.sqlite3" "DELETE FROM ciphers"
                export DATA_FOLDER="$DATA_FOLDER/shown"
                exec "$real"
"""
ENDS = """
                [ "$ROCKET_PORT" = %d ] || exec "$real" "$@"
                # It migrates the data, and nobody reaches it.
                ROCKET_ADDRESS=127.0.0.2 "$real" &
                server=$!
                end() { kill "$server"; wait "$server"; exit 1; }
                trap end TERM
                sleep 6 &
                wait $!
                end
""" % PORT


def build(text, link):
    folder = WORK / ("flake-" + secrets.token_hex(4))
    folder.mkdir()
    shutil.copy(LAPIS / "flake.lock", folder)
    (folder / "flake.nix").write_text(text)
    nix("flake", "update", "nixpkgs-vaultwarden", "--flake", "path:%s" % folder)
    nix("build", "--no-update-lock-file", "--out-link", str(link), "path:%s#vaultwarden" % folder)
    return folder


def version():
    return re.search(r"^vaultwarden (.+)$", (STATE / "current/share/strongbox-lapis/versions").read_text(), re.M)[1]


# ---- the account, made as an app makes it ----

def b64(data):
    return base64.b64encode(data).decode()


def openssl(*arguments, given=None):
    return subprocess.run([STATE / "current/bin/openssl", *arguments], input=given, capture_output=True, check=True).stdout


def encrypt(key, data):
    data, iv = data.encode() if isinstance(data, str) else data, os.urandom(16)
    text = openssl("enc", "-aes-256-cbc", "-K", key[:32].hex(), "-iv", iv.hex(), given=data)
    return "2.%s|%s|%s" % (b64(iv), b64(text), b64(hmac.new(key[32:], iv + text, hashlib.sha256).digest()))


def api(path, body=None, form=None, port=PORT):
    headers = {"Bitwarden-Client-Version": "2026.12.0", "CF-Connecting-IP": "198.51.100.9"}
    data = None
    if body is not None:
        data, headers["Content-Type"] = json.dumps(body).encode(), "application/json"
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
    if token:
        headers["Authorization"] = "Bearer " + token
    request = urllib.request.Request(f"https://localhost:{port}{path}", data=data, headers=headers)
    try:
        with urllib.request.urlopen(request, context=ssl.create_default_context(cafile=CA), timeout=30) as response:
            text = response.read().decode()
    except urllib.error.HTTPError as error:
        raise RuntimeError("%s gives %s: %s" % (path, error.code, scrub(error.read().decode()[:1000])))
    # The token of a sign-up comes as plain text.
    try:
        return json.loads(text) if text else None
    except ValueError:
        return text


def until_it_answers(port_of):
    for _ in range(300):
        try:
            port = port_of()
            urllib.request.urlopen(f"https://localhost:{port}/alive", context=ssl.create_default_context(cafile=CA), timeout=2).read()
            return port
        except (OSError, ValueError):
            time.sleep(0.1)
    sys.exit("  the server does not answer: " + scrub((WORK / "service-said").read_text(errors="replace")[-3000:]))


def service(command):
    subprocess.run(["systemctl", "--user", command, "vaultwarden.service"], check=True)
    if command == "start":
        until_it_answers(lambda: PORT)


def save(name):
    value = "made-up-password-" + secrets.token_hex(10)
    hidden.append(value)
    saved[name] = value
    api("/api/ciphers", {"encryptedFor": user_id, "type": 1, "name": encrypt(user_key, name), "notes": None, "favorite": False, "reprompt": 0,
                         "login": {"username": encrypt(user_key, "made-up-user"), "password": encrypt(user_key, value), "totp": None}})


def all_there():
    """Every login that was saved, as the program of the device reads it from the service."""
    until_it_answers(lambda: PORT)
    for name, value in saved.items():
        fresh = ["--fresh"] if name == list(saved)[-1] else []
        answer = subprocess.run([LAPIS / "vaultwarden/logins", "get", *fresh, name], capture_output=True, text=True)
        if answer.returncode or answer.stdout != value:
            print("  %s: exit %d, %s" % (name, answer.returncode, scrub(answer.stderr)))
            return False
    return True


def update(*arguments):
    began = time.monotonic()
    done = subprocess.run([LAPIS / "shared/update-lane", *arguments, "vaultwarden"], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    said.append(done.stdout)
    result = (STATE / "update").read_text()
    said.append(result)
    print("  after %d s, exit %d: %s" % (time.monotonic() - began, done.returncode, scrub(result.split("\n", 1)[1].strip())), flush=True)
    return done.returncode, result


def explain():
    """What the last run said, first the tables and columns that it found changed."""
    columns = [line for line in said[-2].splitlines() if re.search("other values in |the new version writes ", line)]
    return "\n".join([*columns, said[-2][-3000:], (WORK / "service-said").read_text(errors="replace")[-2000:]])


def left():
    """What a run should have removed, and each run that is open or tells of lost rows."""
    names = [file.name for folder in (STATE, DATA.parent, RUNTIME) for file in folder.iterdir()]
    states = [file.read_text() for file in DATA.parent.glob("vaultwarden.updates/*/state")]
    return [name for name in names if re.search(r"mark|update-check|put-back|\.new$|strongbox-update|vaultwarden-check", name)] + \
        [state for state in states if not re.fullmatch(r"(taken|undone) \d+\s*", state)]


def kept():
    """How many runs have their folder, each with the data from before it."""
    folders = list((DATA.parent / "vaultwarden.updates").glob("*"))
    return len(folders) if all((folder / "data/db.sqlite3").exists() for folder in folders) else -1


def stops():
    file = WORK / "stops"
    return len(file.read_text().splitlines()) if file.exists() else 0


def sign_in():
    return api("/identity/connect/token", form={
        "username": EMAIL, "password": master_hash, "grant_type": "password", "client_id": "web", "scope": "api offline_access",
        "device_identifier": "00000000-0000-4000-8000-000000000001", "device_name": "made-up", "device_type": "9"})["access_token"]


token, saved = None, {}
old = build(flake(OLD), STATE / "current")
shutil.copy(old / "flake.lock", STATE / "flake.lock")
check("it begins with 1.37.5", version() == "1.37.5", version())
# The first start makes the certificate.
service("start")
service("stop")
with open(WORK / "service-said", "ab") as file:
    opened = subprocess.Popen([LAPIS / "vaultwarden/start", "--open-signups"], stdin=subprocess.DEVNULL, stdout=file, stderr=file,
                              env=dict(os.environ, INVOCATION_ID="made-up-invocation"))
open_port = until_it_answers(lambda: int((RUNTIME / "strongbox-vaultwarden/open-port").read_text()))
key = hashlib.pbkdf2_hmac("sha256", MASTER.encode(), EMAIL.encode(), 600000)
wrapping = b"".join(hmac.new(key, word + b"\x01", hashlib.sha256).digest() for word in (b"enc", b"mac"))
master_hash, user_key = b64(hashlib.pbkdf2_hmac("sha256", key, MASTER.encode(), 1)), os.urandom(64)
private = openssl("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048")
proof = api("/identity/accounts/register/send-verification-email", {"email": EMAIL, "name": "Made Up"}, port=open_port)
api("/identity/accounts/register/finish", {
    "email": EMAIL, "emailVerificationToken": proof, "kdf": 0, "kdfIterations": 600000,
    "masterPasswordHash": master_hash, "key": encrypt(wrapping, user_key),
    "keys": {"publicKey": b64(openssl("pkey", "-pubout", "-outform", "DER", given=private)),
             "encryptedPrivateKey": encrypt(user_key, openssl("pkcs8", "-topk8", "-nocrypt", "-outform", "DER", given=private))}},
    port=open_port)
opened.wait(60)
service("start")
token = sign_in()
user_id = api("/api/accounts/profile")["id"]
for name in ("update-check", "made-up-login-1", "made-up-login-2"):
    save(name)
client = {"bw-client-id": "user." + user_id,
          "bw-client-secret": api("/api/accounts/api-key", {"masterPasswordHash": master_hash})["apiKey"],
          "bw-master-password": MASTER}
hidden += client.values()
for name, value in client.items():
    subprocess.run([LAPIS / "shared/seal-secret", "--allow-plain-file", name], input=value.encode(), check=True)
check("the logins can be read", all_there())

# A version that shows an empty vault, and leaves the database as it was.
offered = flake(NEW, "99.1", EMPTY)
(LAPIS / "flake.nix").write_text(offered)
before = stops()
code, result = update()
check("a version that has to be built here is left for later", code == 0 and "waiting until nixpkgs has built" in result, explain())
build(offered, WORK / "built-1")
code, result = update()
check("an empty vault is refused", code == 1 and "the new version shows other logins" in result, explain())
check("the old version stays", version() == "1.37.5", version())
check("the service was never stopped", stops() == before)
check("nothing is left", not left() and kept() == 0, left())
check("every login is there", all_there())

# A version that passes on the copy. As the service it changes the data and ends.
offered = flake(NEW, "99.2", ENDS)
(LAPIS / "flake.nix").write_text(offered)
build(offered, WORK / "built-2")
save("made-up-saved-before-the-update")
code, result = update()
check("a version that fails as the service is undone", code == 1 and "does not get well as the service" in result, explain())
check("it had passed on the copy", stops() > before)
check("the old version is back", version() == "1.37.5", explain())
check("the data from before is kept, and nothing else is left", not left() and kept() == 1, left())
check("every login is there, also the one from just before", all_there(), explain())
save("made-up-saved-after-the-return")
check("and a new one is kept", all_there())
code, result = update()
check("that version is not tried again", code == 1 and "not tried again" in result, explain())

# The real one.
(LAPIS / "flake.nix").write_text(flake(NEW))
code, result = update()
check("1.38.0 is taken", code == 0 and "updated: " in result and "vaultwarden 1.38.0" in result, explain())
check("and a login was read with it", result.startswith("ok "), result)
check("it runs", version() == "1.38.0", version())
check("nothing is left", not left(), left())
check("every login is there", all_there(), explain())
# A sign-in changes nothing that --back would lose.
token = sign_in()
code, result = update("--back")
check("the way back after a sign-in", code == 0 and "went back on request to: vaultwarden 1.37.5" in result, explain())
check("1.37.5 runs", version() == "1.37.5", version())
check("nothing is left but the data from before each run", not left() and kept() == 3, left())
check("every login is there", all_there(), explain())
code, result = update()
check("the version that was taken back is not taken again", code == 1 and "not tried again" in result, explain())
(STATE / "update-refused").unlink()
code, result = update()
check("until somebody allows it", code == 0 and version() == "1.38.0", explain())
check("every login is there", all_there(), explain())
save("made-up-saved-after-the-update")
code, result = update()
check("then there is nothing newer", code == 0 and "are the newest" in result, explain())
code, result = update("--back")
check("no way back that would lose the login saved since", code == 1 and "logins were changed since the update" in result, explain())
check("the new version runs on", version() == "1.38.0", version())
check("with every login", all_there(), explain())

# The texts themselves name the login update-check.
names = [name for name in saved if name != "update-check"]
check("no output holds a login, a secret or an address", not any(value in text for text in said for value in [*hidden, *names, "vault.example"]))
print("  %d checks passed, %d failed" % (passed, failed))
sys.exit(failed > 0)
PY
