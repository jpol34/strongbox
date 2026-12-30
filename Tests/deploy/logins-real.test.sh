#!/usr/bin/env bash
# needs: vaultwarden
# Runs `logins` with the real bw and Vaultwarden of the installed set, in a home folder and at a port
# of its own, with an account and 200 logins made up in the run. It touches neither the service of
# this device nor its data. No made-up value is printed.
set -u
unset INVOCATION_ID RUNTIME_DIRECTORY LOGINS_SERVER LOGINS_SESSION
source=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis" && pwd) || exit 1
set=$(readlink -e "$HOME/.local/state/strongbox-lapis/vaultwarden/current") ||
    { echo '  install.sh vaultwarden has not run here'; exit 1; }

work=$(mktemp -d) || exit 1
run=$(mktemp -d -p /dev/shm) || { rm -rf "${work:?}"; exit 1; }
trap 'rm -rf "${work:?}" "${run:?}"' EXIT
mkdir "$work/tools"
cp -r "$source" "$work/lapis"
export HOME=$work/home XDG_RUNTIME_DIR=$run
state=$HOME/.local/state/strongbox-lapis/vaultwarden
mkdir -p "$state" "$HOME/.config/strongbox-lapis"
ln -s "$set" "$state/current"
echo 'DOMAIN=https://vault.example' >"$HOME/.config/strongbox-lapis/config.env"
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
echo "$port" >"$work/lapis/vaultwarden/port"
# The user manager knows nothing of this run.
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    *is-active*) echo inactive ;;
    *InvocationID*) echo made-up-invocation ;;
esac
STUB
chmod +x "$work/tools/systemctl"

WORK=$work SET=$set PORT=$port python3 -I -u - <<'PY'
import atexit, base64, hashlib, hmac, json, os, pathlib, re, secrets, shutil, ssl, subprocess, sys, threading, time
import urllib.error, urllib.parse, urllib.request

WORK, SET, PORT = pathlib.Path(os.environ["WORK"]), os.environ["SET"], int(os.environ["PORT"])
HOME, RUNTIME = pathlib.Path(os.environ["HOME"]), pathlib.Path(os.environ["XDG_RUNTIME_DIR"])
CA = HOME / ".local/share/strongbox-lapis/tls/ca.pem"
SESSION = RUNTIME / "strongbox-logins"
LANE = WORK / "lapis/vaultwarden"
OPENSSL = SET + "/bin/openssl"
BEGAN = time.time()
EMAIL = "made-up-%s@example.com" % secrets.token_hex(4)
MASTER = "made-up-master-" + secrets.token_hex(12)
hidden = [EMAIL, MASTER]
servers = []
passed = failed = 0


@atexit.register
def end_servers():
    for process in servers:
        if process.poll() is None:
            process.terminate()
            process.wait(30)


def scrub(text):
    for value in sorted(hidden, key=len, reverse=True):
        text = text.replace(value.strip(), "<hidden>")
    return text


def check(name, good, detail=""):
    global passed, failed
    if good:
        passed += 1
        print("  ok: " + name, flush=True)
    else:
        failed += 1
        print("  not ok: %s %s" % (name, scrub(str(detail))), flush=True)


# ---- the server and its account, made as an app makes it ----

def context():
    return ssl.create_default_context(cafile=CA)


def start_server(open_signups=False):
    environment = dict(os.environ, PATH=f"{WORK}/tools:{os.environ['PATH']}")
    if open_signups:
        environment["INVOCATION_ID"] = "made-up-invocation"
    with open(WORK / "server-said", "ab") as said:
        process = subprocess.Popen([LANE / "start", "--open-signups" if open_signups else "--allow-plain-file"],
                                   env=environment, stdout=said, stderr=said, stdin=subprocess.DEVNULL)
    servers.append(process)
    port = 0 if open_signups else PORT
    for _ in range(300):
        try:
            port = port or int((RUNTIME / "strongbox-vaultwarden/open-port").read_text())
            urllib.request.urlopen(f"https://localhost:{port}/alive", context=context(), timeout=2).read()
            return process, port
        except (OSError, ValueError):
            pass
        if process.poll() is not None:
            break
        time.sleep(0.1)
    sys.exit("  the server does not start: " + scrub((WORK / "server-said").read_text(errors="replace")[-3000:]))


def stop_server():
    server.terminate()
    server.wait(30)


def restart_server():
    """A new process has counted no sign-ins."""
    global server
    stop_server()
    server = start_server()[0]


def b64(data):
    return base64.b64encode(data).decode()


def openssl(*arguments, given=None):
    return subprocess.run([OPENSSL, *arguments], input=given, capture_output=True, check=True).stdout


def encrypt(key, data):
    if data is None:
        return None
    data = data.encode() if isinstance(data, str) else data
    iv = os.urandom(16)
    text = openssl("enc", "-aes-256-cbc", "-K", key[:32].hex(), "-iv", iv.hex(), given=data)
    return "2.%s|%s|%s" % (b64(iv), b64(text), b64(hmac.new(key[32:], iv + text, hashlib.sha256).digest()))


def code_of(secret, step):
    digest = hmac.new(base64.b32decode(secret), step.to_bytes(8, "big"), hashlib.sha1).digest()
    start = digest[-1] & 15
    return "%06d" % ((int.from_bytes(digest[start:start + 4], "big") & 0x7FFFFFFF) % 1000000)


def api(path, body=None, token=None, form=None, method=None, port=PORT, address="198.51.100.9"):
    headers = {"Bitwarden-Client-Version": "2026.12.0"}
    if address:
        headers["CF-Connecting-IP"] = address
    data = None
    if body is not None:
        data, headers["Content-Type"] = json.dumps(body).encode(), "application/json"
    if form is not None:
        data, headers["Content-Type"] = urllib.parse.urlencode(form).encode(), "application/x-www-form-urlencoded"
    if token:
        headers["Authorization"] = "Bearer " + token
    request = urllib.request.Request(f"https://localhost:{port}{path}", data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(request, context=context(), timeout=30) as response:
            text = response.read().decode()
    except urllib.error.HTTPError as error:
        raise RuntimeError("%s gives %s: %s" % (path, error.code, scrub(error.read().decode()[:1000])))
    try:
        return json.loads(text) if text else None
    except ValueError:
        return text


def keys_from(master, email=EMAIL):
    """The hash that signs in, and the key that wraps the key of the vault."""
    key = hashlib.pbkdf2_hmac("sha256", master.encode(), email.encode(), 600000)
    stretched = b"".join(hmac.new(key, word + b"\x01", hashlib.sha256).digest() for word in (b"enc", b"mac"))
    return b64(hashlib.pbkdf2_hmac("sha256", key, master.encode(), 1)), stretched


def password_sign_in(master_hash, address="198.51.100.9", email=EMAIL, **more):
    return api("/identity/connect/token", address=address, form={
        "username": email, "password": master_hash, "grant_type": "password", "client_id": "web",
        "scope": "api offline_access", "device_identifier": "00000000-0000-4000-8000-000000000001",
        "device_name": "made-up", "device_type": "9", **more})["access_token"]


def body_of(login, key=None):
    key = key or user_key
    return {"type": 1, "name": encrypt(key, login["name"]), "notes": encrypt(key, login.get("notes")),
            "favorite": False, "reprompt": 0,
            "login": {part: encrypt(key, login.get(part)) for part in ("username", "password", "totp")}}


def register(email, master_hash, wrapping, key, port):
    private = openssl("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048")
    public_der = openssl("pkey", "-pubout", "-outform", "DER", given=private)
    private_der = openssl("pkcs8", "-topk8", "-nocrypt", "-outform", "DER", given=private)
    proof = api("/identity/accounts/register/send-verification-email", {"email": email, "name": "Made Up"}, port=port)
    api("/identity/accounts/register/finish", {
        "email": email, "emailVerificationToken": proof, "kdf": 0, "kdfIterations": 600000,
        "masterPasswordHash": master_hash, "key": encrypt(wrapping, key),
        "keys": {"publicKey": b64(public_der), "encryptedPrivateKey": encrypt(key, private_der)}}, port=port)


def change(login):
    login["password"] = "made-up-changed-" + secrets.token_hex(10)
    hidden.append(login["password"])
    api("/api/ciphers/" + login["id"], body_of(login), token, method="PUT")


def use_up_the_sign_ins():
    """From this device's own address, as bw signs in."""
    form = {"grant_type": "client_credentials", "client_id": client_id, "client_secret": client_secret, "scope": "api",
            "device_identifier": "00000000-0000-4000-8000-000000000002", "device_name": "made-up", "device_type": "9"}
    for count in range(100):
        try:
            api("/identity/connect/token", form=form, address=None)
        except RuntimeError as error:
            return count, " 429" in str(error)
    return 100, False


# The first start makes the certificate. The open one takes it over.
server = start_server()[0]
stop_server()
opened, open_port = start_server(open_signups=True)
master_hash, wrapping = keys_from(MASTER)
user_key = os.urandom(64)
register(EMAIL, master_hash, wrapping, user_key, open_port)
opened.wait(60)
server = start_server()[0]
token = password_sign_in(master_hash)

logins = []
for number in range(1, 201):
    login = {"name": "made-up-login-%04d" % number, "username": "made-up-user-" + secrets.token_hex(6),
             "password": "made-up-password-" + secrets.token_hex(10)}
    if number % 4 == 1:
        login["totp"] = base64.b32encode(os.urandom(20)).decode()
    logins.append(login)
target, longer, one_twin, other_twin, dashed, noted, bare, gone, odd, cut = logins[0], *logins[1:10]
longer["name"] = target["name"] + " old"
one_twin["name"] = other_twin["name"] = "made-up-twin"
dashed["name"] = "--field"
noted["notes"] = "made-up-ghost"
bare["password"] = bare["username"] = None
bare.pop("totp", None)
odd["name"] = "it's; a \"name\" \u00fc"
cut["password"] = "made-up\0" + secrets.token_hex(10)
odd["password"] += " \\n %s \"'$x` \u00fc\u20ac\U0001f511\t\n"
for login in logins:
    hidden += [login[part] for part in ("username", "password", "totp") if login.get(part)]
    login["id"] = api("/api/ciphers", body_of(login), token)["id"]
api(f"/api/ciphers/{gone['id']}/delete", token=token, method="PUT")
client_id = "user." + api("/api/accounts/profile", token=token)["id"]
client_secret = api("/api/accounts/api-key", {"masterPasswordHash": master_hash}, token)["apiKey"]
offered = api("/api/two-factor/get-authenticator", {"masterPasswordHash": master_hash}, token)
second = offered["authenticator"]["key"]
hidden += [client_id, client_secret, second]
api("/api/two-factor/authenticator", {"key": second, "token": code_of(second, int(time.time()) // 30),
                                      "userVerificationToken": offered["userVerificationToken"]}, token)
print("  an account with an authenticator code and %d logins" % len(logins), flush=True)


# ---- logins ----

def seal(name, value):
    subprocess.run([WORK / "lapis/shared/seal-secret", "--allow-plain-file", name], input=value.encode(), check=True)


ENVIRONMENT = {"HOME": str(HOME), "XDG_RUNTIME_DIR": str(RUNTIME), "PATH": os.environ["PATH"]}
times = []


class Answer:
    def __init__(self, *arguments, **more):
        began = time.monotonic()
        done = subprocess.run([LANE / "logins", *arguments], env={**ENVIRONMENT, **more}, stdin=subprocess.DEVNULL,
                              capture_output=True)
        self.ms = int((time.monotonic() - began) * 1000)
        self.code, self.out, self.said = done.returncode, done.stdout.decode(), done.stderr.decode()
        everything_said.append(self.said)

    def gives(self, value):
        return self.code == 0 and self.out == value and not self.said

    def old(self, value, reason):
        return self.code == 0 and self.out == value and "may be old, last read" in self.said and reason in self.said

    def ends(self, code, text):
        return self.code == code and not self.out and text in self.said

    def __str__(self):
        return "(exit %d, %d characters, %d ms, said: %s)" % (self.code, len(self.out), self.ms, self.said)


everything_said = []


def forget():
    shutil.rmtree(SESSION, ignore_errors=True)


def later():
    """As if the wait after a refusal were over."""
    file = SESSION / "refused"
    if file.exists():
        file.write_text("0 " + file.read_text().split(" ", 1)[1])


seal("bw-client-id", client_id)
seal("bw-client-secret", client_secret)
seal("bw-master-password", MASTER)

# Every process of this user, looked at while the first reads run.
seen, enough = set(), threading.Event()
watched = [value.encode() for value in (MASTER, client_secret, target["password"], target["username"], target["totp"])]


def watch():
    while not enough.is_set():
        for entry in os.listdir("/proc"):
            if not entry.isdigit() or int(entry) == os.getpid():
                continue
            for part in ("cmdline", "environ"):
                try:
                    text = pathlib.Path("/proc", entry, part).read_bytes()
                    line = pathlib.Path("/proc", entry, "cmdline").read_bytes().split(b"\0")
                except OSError:
                    continue
                if any(value in text for value in watched):
                    program = os.path.basename(line[0]).decode(errors="replace")
                    words = b" ".join(line)
                    is_bw = program != "timeout" and b"read -r -d" not in words and re.search(rb"/bw\b|bitwarden", words)
                    seen.add((part, "bw" if is_bw else program, b"unlock" in words or b"login" in words))


watcher = threading.Thread(target=watch)
watcher.start()
subprocess.run(["sleep", "1"], env={"PATH": os.environ["PATH"], "X": MASTER})
subprocess.run(["bash", "-c", "sleep 1; :", target["password"]])
check("the watcher finds a planted value in an environment and an argument",
      {("environ", "sleep"), ("cmdline", "bash")} <= {row[:2] for row in seen}, seen)
seen.clear()

first = Answer("get", target["name"])
check("the first read", first.gives(target["password"]), first)
second_read = Answer("get", target["name"])
check("a repeated read", second_read.gives(target["password"]), second_read)
print("  first read %d ms, repeated %d ms" % (first.ms, second_read.ms))
answer = Answer("get", "--field", "username", target["name"])
check("the user name", answer.gives(target["username"]), answer)
step = int(time.time()) // 30
answer = Answer("get", "--field", "totp", target["name"])
check("the code", answer.code == 0 and answer.out in [code_of(target["totp"], step + shift) for shift in range(3)], answer)
enough.set()
watcher.join()
check("bw alone has secrets, in its environment, as it signs in or unlocks", seen == {("environ", "bw", True)}, seen)

(SESSION / "key").unlink()
answer = Answer("get", "--fresh", target["name"])
check("without the session file", answer.gives(target["password"]), answer)
answer = Answer("get", odd["name"])
check("a value with signs, letters outside ASCII and a line break at its end", answer.gives(odd["password"]), answer)
answer = Answer("get", cut["name"])
check("a value with a zero byte is not cut off", answer.ends(1, "zero byte"), answer)
answer = Answer("get", target["id"].upper())
check("an ID", answer.gives(target["password"]), answer)
answer = Answer("get", "--", dashed["name"])
check("a name that begins with a dash", answer.gives(dashed["password"]), answer)
answer = Answer("get", "made-up-twin")
check("several", answer.ends(2, one_twin["id"]) and other_twin["id"] in answer.said, answer)
answer = Answer("get", "made-up-login-000")
check("a part of several names", answer.ends(2, longer["name"]), answer)
answer = Answer("get", longer["name"][:-1])
check("a part of one name", answer.ends(3, longer["id"]), answer)
for label, name in (("no match", "nothing"), ("a note is no match", "made-up-ghost"), ("a user name is no match", target["username"]),
                    ("a deleted login", gone["name"]), ("a deleted login by its ID", gone["id"])):
    answer = Answer("get", name)
    check(label, answer.ends(3, "no login has this name"), answer)
for part in ("password", "username", "totp"):
    answer = Answer("get", "--field", part, bare["name"])
    check("no " + part, answer.ends(1, "has no " + part), answer)
answer = Answer("list")
expected = sorted("%s\t%s" % (login["id"], login["name"]) for login in logins if login is not gone)
check("the list", answer.code == 0 and sorted(answer.out.splitlines()) == expected, answer)

forget()
restart_server()
answers = []
threads = [threading.Thread(target=lambda: answers.append(Answer("get", target["name"]))) for _ in range(10)]
for thread in threads:
    thread.start()
for thread in threads:
    thread.join()
right = sum(answer.gives(target["password"]) for answer in answers)
check("ten at once with nothing kept: %d right, the last after %d ms" % (right, max(a.ms for a in answers)), right == 10,
      next((a for a in answers if not a.gives(target["password"])), ""))
left, refused = use_up_the_sign_ins()
check("they left %d of 5 sign-ins" % left, refused and left >= 3)

change(target)
answer = Answer("get", target["name"])
check("a changed login at the limit: the old value and a warning", answer.old(first.out, "no more sign-ins"), answer)
answer = Answer("get", "--fresh", target["name"])
check("with --fresh nothing", answer.ends(4, "no more sign-ins"), answer)
restart_server()
later()
answer = Answer("get", target["name"])
check("without the limit the new value", answer.gives(target["password"]), answer)

stop_server()
answer = Answer("get", target["name"])
check("the server is stopped", answer.old(target["password"], "does not answer"), answer)
(SESSION / "key").unlink()
answer = Answer("get", target["name"])
check("also without the session file", answer.old(target["password"], "does not answer"), answer)
answer = Answer("get", "--fresh", target["name"])
check("and with --fresh", answer.ends(4, "does not answer"), answer)

# The same as a unit, whose stderr goes to the journal.
UNIT = "made-up-logins-%s" % secrets.token_hex(4)
real = {"PATH": os.environ["PATH"], "XDG_RUNTIME_DIR": "/run/user/%d" % os.getuid()}
unit = subprocess.run(["systemd-run", "--user", "--wait", "--collect", "--quiet", "--unit", UNIT,
                       # stderr goes where stdout goes, unless it is told otherwise.
                       "-p", "StandardOutput=null", "-p", "StandardError=journal", f"--setenv=HOME={HOME}", f"--setenv=XDG_RUNTIME_DIR={RUNTIME}", LANE / "logins", "get", target["name"]],
                      env=real, capture_output=True, text=True)
check("a unit reads too", unit.returncode == 0, unit.stderr)

kept = SESSION.with_name("kept")
SESSION.rename(kept)
answer = Answer("get", target["name"])
check("stopped and nothing kept", answer.ends(1, "does not answer"), answer)
server = start_server()[0]
forget()
kept.rename(SESSION)
answer = Answer("get", target["name"])
check("the server is back", answer.gives(target["password"]), answer)

elsewhere = {"LOGINS_SERVER": f"https://localhost:{PORT}", "LOGINS_SESSION": str(RUNTIME / "check")}
answer = Answer("get", "--fresh", target["name"], **elsewhere)
check("with a server and a folder that the caller names", answer.gives(target["password"]), answer)

forget()
restart_server()
seal("bw-client-secret", "made-up-wrong")
for turn in ("a wrong API key", "again"):
    answer = Answer("get", target["name"])
    check(turn, answer.ends(1, "refuses the API key"), answer)
left, refused = use_up_the_sign_ins()
check("a wrong API key was tried once: %d of 5 left" % left, refused and left == 4)
seal("bw-client-secret", client_secret)
restart_server()

answer = Answer("get", target["name"])
check("sealed again it reads", answer.gives(target["password"]), answer)

# The API key is changed on the server while a copy made with the old one is kept.
client_secret = api("/api/accounts/rotate-api-key", {"masterPasswordHash": master_hash}, token)["apiKey"]
hidden.append(client_secret)
before = target["password"]
change(target)
answer = Answer("get", target["name"])
check("a changed API key that is not sealed yet", answer.old(before, "refuses the API key"), answer)
seal("bw-client-secret", client_secret)
answer = Answer("get", target["name"])
check("sealed, it gives the new value with no other step", answer.gives(target["password"]), answer)
answer = Answer("get", "--fresh", target["name"])
check("also with --fresh", answer.gives(target["password"]), answer)
seal("bw-client-secret", "made-up-wrong")
answer = Answer("get", target["name"])
check("a wrong one in its place: the copy with a warning", answer.old(target["password"], "refuses the API key"), answer)
seal("bw-client-secret", client_secret)
restart_server()

# Another account, while the first one is still there.
other_email = "made-up-%s@example.com" % secrets.token_hex(4)
other_master = "made-up-master-" + secrets.token_hex(12)
other_hash, other_wrapping = keys_from(other_master, other_email)
other_key = os.urandom(64)
hidden += [other_email, other_master]
# Sign-ups open only where there is no account, so it is made in a data folder of its own.
stop_server()
DATA, first_data, other_data = [HOME / ".local/share/strongbox-lapis" / name for name in ("vaultwarden", "first", "other")]
DATA.rename(first_data)
opened, open_port = start_server(open_signups=True)
register(other_email, other_hash, other_wrapping, other_key, open_port)
opened.wait(60)
DATA.rename(other_data)
first_data.rename(DATA)
subprocess.run([SET + "/bin/sqlite3", "-batch", "-init", "/dev/null", DATA / "db.sqlite3", f"ATTACH '{other_data}/db.sqlite3' AS other",
                "INSERT INTO users SELECT * FROM other.users"], check=True)
shutil.rmtree(other_data)
server = start_server()[0]
other_token = password_sign_in(other_hash, email=other_email)
other_login = {"name": target["name"], "username": None, "password": "made-up-password-" + secrets.token_hex(10)}
api("/api/ciphers", body_of(other_login, other_key), other_token)
other_id = "user." + api("/api/accounts/profile", token=other_token)["id"]
other_secret = api("/api/accounts/api-key", {"masterPasswordHash": other_hash}, other_token)["apiKey"]
hidden += [other_login["password"], other_id, other_secret]
answer = Answer("get", target["name"])
check("the first account", answer.gives(target["password"]), answer)
seal("bw-client-id", other_id)
answer = Answer("get", target["name"])
check("half of another account: nothing of the first", answer.ends(1, "refuses the API key"), answer)
seal("bw-client-secret", other_secret)
seal("bw-master-password", other_master)
answer = Answer("get", target["name"])
check("another account gives its own value", answer.gives(other_login["password"]), answer)
seal("bw-client-id", client_id)
seal("bw-client-secret", client_secret)
seal("bw-master-password", MASTER)
restart_server()
answer = Answer("get", target["name"])
check("and back", answer.gives(target["password"]), answer)

# The state that a clock leaves which was an hour ahead at the last sync and is then set back. The
# clock of this machine stays as it is: the time that bw keeps is moved, and the mark of `logins`.
def move_last_sync():
    file = SESSION / "data/data.json"
    data = json.loads(file.read_text())
    keys = [key for key in data if key.endswith("_sync_lastSync") and data[key]]
    for key in keys:
        data[key] = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() + 3600))
    file.write_text(json.dumps(data))
    return len(keys)


moved = move_last_sync()
check("bw keeps the time of its last sync", moved == 1, moved)
before = target["password"]
change(target)
answer = Answer("get", target["name"])
check("bw alone does not see a change after the clock was set back", answer.gives(before), answer)
move_last_sync()
mark = SESSION / "clock"
mark.write_text("%d\n" % (int(mark.read_text()) + 360000))
answer = Answer("get", target["name"])
check("logins sees it and gives the new value", answer.gives(target["password"]), answer)

# A new master password. The server ends every sign-in with it.
restart_server()
new_master = "made-up-second-" + secrets.token_hex(12)
new_hash, new_wrapping = keys_from(new_master)
hidden.append(new_master)
api("/api/accounts/password", {"masterPasswordHash": master_hash, "newMasterPasswordHash": new_hash,
                               "key": encrypt(new_wrapping, user_key)}, token)
for turn in ("a changed master password", "again"):
    answer = Answer("get", target["name"])
    check(turn, answer.ends(1, "the master password must be sealed again"), answer)
left, refused = use_up_the_sign_ins()
check("it did not use up the sign-ins: %d of 5 left" % left, refused and left >= 1)
seal("bw-master-password", new_master)
later()
answer = Answer("get", target["name"])
check("sealed again it reads", answer.code == 0 and answer.out == target["password"], answer)

# Where a value may be left. The database of the server holds the API key in plain text.
patterns = [value.strip().encode() for value in hidden if value != EMAIL]
patterns += [(SESSION / "key").read_bytes()]


def search():
    found = []
    allowed = (HOME / ".local/share/strongbox-lapis/vaultwarden", HOME / ".config/strongbox-lapis/sealed", RUNTIME)
    for root in (WORK, pathlib.Path("/tmp"), pathlib.Path("/var/tmp"), pathlib.Path("/dev/shm")):
        for folder, folders, files in os.walk(root):
            if pathlib.Path(folder).is_relative_to(WORK) and root != WORK or any(
                    pathlib.Path(folder).is_relative_to(one) for one in allowed):
                folders[:] = []
                continue
            for name in files:
                path = pathlib.Path(folder, name)
                try:
                    if path.is_file() and path.stat().st_mtime >= BEGAN:
                        text = path.read_bytes()
                        if any(value in text for value in patterns):
                            found.append(str(path))
                except OSError:
                    pass
    return found


planted = HOME / "planted"
planted.write_text(target["password"])
check("the search finds a planted value", search() == [str(planted)], search())
planted.unlink()
check("no value is in a file outside of the run-time folder", search() == [], search())
in_session = [str(path) for path in SESSION.rglob("*") if path.is_file()
              and any(login["password"].encode() in path.read_bytes() for login in logins if login["password"])]
check("no password of a login is in the run-time folder", in_session == [], in_session)
check("what it said holds no value", not any(value in text.encode() for text in everything_said for value in patterns))
if subprocess.run(["sudo", "-n", "journalctl", "--sync"], capture_output=True).returncode == 0:
    journal = subprocess.run(["sudo", "-n", "journalctl", "-a", "--no-pager", f"--since=@{int(BEGAN)}"],
                             capture_output=True).stdout
    of_unit = subprocess.run(["sudo", "-n", "journalctl", "-a", "--no-pager", f"_SYSTEMD_USER_UNIT={UNIT}.service", "+",
                              f"USER_UNIT={UNIT}.service"], capture_output=True, text=True, errors="replace")
    check("the journal has the warning of the unit", b"may be old, last read" in journal
          and "may be old, last read" in of_unit.stdout, "; it has: " + of_unit.stdout[-2000:] + of_unit.stderr[-500:])
    check("and no value", not any(value in journal for value in patterns))
else:
    print("  the journal was not searched: this user may not read all of it")

stop_server()
print("  %d checks passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
