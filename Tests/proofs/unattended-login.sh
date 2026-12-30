#!/usr/bin/env bash
# unattended-login.sh <set vaultwarden>
# Proof T0.6: what a program with nobody present can read with bw from our own server. It starts the
# server as Tests/deploy/vaultwarden-real.test.sh does, in a home folder and at a port of its own,
# with an account and logins made up in the run. Every answer is a line that starts with PROOF. No
# made-up value is printed. It needs no secret.
set -u
unset INVOCATION_ID RUNTIME_DIRECTORY
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || exit 1
set=$(readlink -e "${1:?usage: unattended-login.sh <set vaultwarden>}") || exit 1

work=$(mktemp -d) || exit 1
trap 'rm -rf "${work:?}"' EXIT
mkdir "$work/tools" "$work/run"
cp -r "$root/deploy/lapis" "$work/lapis"
rev=$(jq -er '.nodes["nixpkgs-vaultwarden"].locked.rev' "$work/lapis/flake.lock") || exit 1
export HOME=$work/home XDG_RUNTIME_DIR=$work/run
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
export PATH=$work/tools:$PATH

WORK=$work SET=$set PORT=$port REV=$rev python3 -I -u - <<'PY'
import base64, hashlib, hmac, http.client, json, os, re, secrets, signal, socket, ssl, stat
import subprocess, sys, threading, time, traceback, urllib.error, urllib.parse, urllib.request

WORK, SET, PORT, REV = os.environ["WORK"], os.environ["SET"], int(os.environ["PORT"]), os.environ["REV"]
HOME, RUNTIME = os.environ["HOME"], os.environ["XDG_RUNTIME_DIR"]
CA = HOME + "/.local/share/strongbox-lapis/tls/ca.pem"
START = WORK + "/lapis/vaultwarden/start"
BASE = "https://localhost:%d" % PORT

# Everything made up here. None of it is printed: scrub() takes it out of every text.
EMAIL = "proof-%s@example.com" % secrets.token_hex(4)
MASTER = "made-up-master-" + secrets.token_hex(12)
values = {"email": [EMAIL], "master password": [MASTER], "client id": [], "client secret": [],
          "session key": [], "master key": [], "password hash": [], "user key": [],
          "login password": [], "login user name": [], "login name": [], "authenticator secret": []}
crashed = []
servers = []
serves = []


def scrub(text):
    text = re.sub(r"\x1b\[[0-9;]*m", "", text or "")
    for group in values.values():
        for value in sorted(group, key=len, reverse=True):
            text = text.replace(value, "<hidden>")
    text = re.sub(r"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_.-]+", "<token>", text)
    text = re.sub(r"[A-Za-z0-9+/]{60,}={0,2}", "<long>", text)
    return " | ".join(line.strip() for line in text.splitlines() if line.strip())


def mark(part, name, answer):
    print("PROOF %s %s: %s" % (part, name, scrub(str(answer))), flush=True)


def yes(flag):
    return "yes" if flag else "no"


def part(number, title):
    def run(function):
        print("\n===== PART %s: %s" % (number, title), flush=True)
        try:
            function()
        except Exception:
            crashed.append(number)
            mark(number, "PART-BROKE-OFF", traceback.format_exc())
        return function
    return run


class Answer:
    def __init__(self, code, ms, mb, out, err):
        self.code, self.ms, self.mb, self.out, self.err = code, ms, mb, out, err

    def ok(self):
        return self.code == 0

    def took(self):
        return "%d ms, peak %d MB" % (self.ms, self.mb)

    def said(self):
        """What was refused. Never the output of a command that ended well."""
        return "exit %s, stdout [%s], stderr [%s]" % (self.code, scrub(self.out), scrub(self.err))


def run(args, env, stdin=None, limit=90):
    """One program with no terminal in a session of its own, timed, with its peak memory."""
    out_path, err_path = WORK + "/out.%s" % secrets.token_hex(4), WORK + "/err.%s" % secrets.token_hex(4)
    with open(out_path, "wb") as out, open(err_path, "wb") as err:
        began = time.monotonic()
        child = subprocess.Popen(args, env=env, stdout=out, stderr=err, start_new_session=True,
                                 stdin=subprocess.DEVNULL if stdin is None else subprocess.PIPE)
        if stdin is not None:
            child.stdin.write(stdin.encode())
            child.stdin.close()
        late = False
        while True:
            pid, status, usage = os.wait4(child.pid, os.WNOHANG)
            if pid:
                break
            if time.monotonic() - began > limit and not late:
                late = True
                os.killpg(child.pid, signal.SIGKILL)
            time.sleep(0.005)
        ms = (time.monotonic() - began) * 1000
    child.returncode = os.waitstatus_to_exitcode(status)
    with open(out_path, "rb") as out, open(err_path, "rb") as err:
        texts = out.read().decode(errors="replace"), err.read().decode(errors="replace")
    os.remove(out_path)
    os.remove(err_path)
    code = "none after %d s, killed" % limit if late else child.returncode
    return Answer(code, ms, usage.ru_maxrss // 1024, *texts)


# ---- the server ----

def context():
    return ssl.create_default_context(cafile=CA)


def alive(port):
    try:
        urllib.request.urlopen("https://localhost:%d/alive" % port, context=context(), timeout=2).read()
        return True
    except Exception:
        return False


def start_server(open_signups=False):
    env = dict(os.environ)
    if open_signups:
        env["INVOCATION_ID"] = "made-up-invocation"
    said = open(WORK + "/server-said", "ab")
    args = [START, "--open-signups" if open_signups else "--allow-plain-file"]
    server = subprocess.Popen(args, env=env, stdout=said, stderr=said, stdin=subprocess.DEVNULL)
    servers.append(server)
    port = 0 if open_signups else PORT
    for _ in range(300):
        if not port:
            try:
                with open(RUNTIME + "/strongbox-vaultwarden/open-port") as file:
                    port = int(file.read())
            except (OSError, ValueError):
                pass
        if port and os.path.exists(CA) and alive(port):
            return server, port
        if server.poll() is not None:
            break
        time.sleep(0.1)
    with open(WORK + "/server-said", errors="replace") as file:
        raise RuntimeError("the server does not start: " + scrub(file.read()[-3000:]))


def stop_server(server):
    server.terminate()
    server.wait(30)


# ---- the account, made as an app makes it ----

def aes(key, iv, data):
    return subprocess.run([SET + "/bin/openssl", "enc", "-aes-256-cbc", "-K", key.hex(), "-iv", iv.hex()],
                          input=data, capture_output=True, check=True).stdout


def b64(data):
    return base64.b64encode(data).decode()


def encrypt(key, data):
    if isinstance(data, str):
        data = data.encode()
    iv = os.urandom(16)
    text = aes(key[:32], iv, data)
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
    request = urllib.request.Request("https://localhost:%d%s" % (port, path), data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(request, context=context(), timeout=30) as response:
            text = response.read().decode()
    except urllib.error.HTTPError as error:
        raise RuntimeError("%s gives %s: %s" % (path, error.code, scrub(error.read().decode()[:1000])))
    # The token for a sign-up comes as plain text.
    try:
        return json.loads(text) if text else None
    except ValueError:
        return text


account = {}
logins = {}
TARGET = 117
NAME = "proof-login-0117"


def login_body(number):
    entry = logins[number]
    key = account["user key"]
    login = {"username": encrypt(key, entry["username"]), "password": encrypt(key, entry["password"])}
    if entry.get("totp"):
        login["totp"] = encrypt(key, entry["totp"])
    return {"type": 1, "name": encrypt(key, entry["name"]), "favorite": False, "reprompt": 0, "login": login}


@part(1, "an account with an authenticator code, and 200 made-up logins")
def make_account():
    global server
    # The first start makes the certificate. The open one takes it over.
    stop_server(start_server()[0])
    opened, port = start_server(open_signups=True)
    master_key = hashlib.pbkdf2_hmac("sha256", MASTER.encode(), EMAIL.encode(), 600000)
    master_hash = b64(hashlib.pbkdf2_hmac("sha256", master_key, MASTER.encode(), 1))
    stretched = b"".join(hmac.new(master_key, word + b"\x01", hashlib.sha256).digest() for word in (b"enc", b"mac"))
    user_key = os.urandom(64)
    account.update({"user key": user_key, "hash": master_hash})
    values["master key"] += [b64(master_key), master_key.hex()]
    values["password hash"].append(master_hash)
    values["user key"] += [b64(user_key), user_key.hex()]
    openssl = SET + "/bin/openssl"
    private = subprocess.run([openssl, "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048"],
                             capture_output=True, check=True).stdout
    public_der = subprocess.run([openssl, "pkey", "-pubout", "-outform", "DER"], input=private,
                                capture_output=True, check=True).stdout
    private_der = subprocess.run([openssl, "pkcs8", "-topk8", "-nocrypt", "-outform", "DER"], input=private,
                                 capture_output=True, check=True).stdout
    token = api("/identity/accounts/register/send-verification-email", {"email": EMAIL, "name": "Made Up"}, port=port)
    api("/identity/accounts/register/finish", {
        "email": EMAIL, "emailVerificationToken": token, "kdf": 0, "kdfIterations": 600000,
        "masterPasswordHash": master_hash, "key": encrypt(stretched, user_key),
        "keys": {"publicKey": b64(public_der), "encryptedPrivateKey": encrypt(user_key, private_der)}}, port=port)
    opened.wait(60)
    server = start_server()[0]
    token = api("/identity/connect/token", form={
        "username": EMAIL, "password": master_hash, "grant_type": "password", "client_id": "web",
        "scope": "api offline_access", "device_identifier": "00000000-0000-4000-8000-000000000001",
        "device_name": "made-up", "device_type": "9"})["access_token"]
    account["token"] = token
    for number in range(1, 201):
        entry = {"name": "proof-login-%04d" % number, "username": "made-up-user-%s" % secrets.token_hex(6),
                 "password": "made-up-password-%s" % secrets.token_hex(10)}
        if number % 4 == 1:
            entry["totp"] = base64.b32encode(os.urandom(20)).decode()
            values["authenticator secret"].append(entry["totp"])
        logins[number] = entry
        values["login name"].append(entry["name"])
        values["login user name"].append(entry["username"])
        values["login password"].append(entry["password"])
        entry["id"] = api("/api/ciphers", login_body(number), token)["id"]
    mark(1, "logins-on-the-server", len(api("/api/ciphers", token=token)["data"]))
    mark(1, "logins-with-an-authenticator-secret", len(values["authenticator secret"]))
    client_id = "user." + api("/api/accounts/profile", token=token)["id"]
    client_secret = api("/api/accounts/api-key", {"masterPasswordHash": master_hash}, token)["apiKey"]
    account.update({"client id": client_id, "client secret": client_secret})
    values["client id"].append(client_id)
    values["client secret"] += [client_secret, b64(client_secret.encode())]
    offered = api("/api/two-factor/get-authenticator", {"masterPasswordHash": master_hash}, token)
    second = offered["authenticator"]["key"]
    values["authenticator secret"].append(second)
    account["second"] = second
    api("/api/two-factor/authenticator", {"key": second, "token": code_of(second, int(time.time()) // 30),
                                         "userVerificationToken": offered["userVerificationToken"]}, token)
    providers = api("/api/two-factor", token=token)["data"]
    mark(1, "authenticator-code-turned-on", yes(any(p["type"] == 0 and p["enabled"] for p in providers)))


# ---- bw ----

BW = SET + "/bin/bw"
DATA = WORK + "/bw-data"
session = {"key": None}


def bw_env(folder=DATA, key=None, **more):
    env = {"PATH": "/usr/bin:/bin", "HOME": WORK + "/bw-home", "BITWARDENCLI_APPDATA_DIR": folder,
           "NODE_EXTRA_CA_CERTS": CA, "NO_COLOR": "1", "FORCE_COLOR": "0"}
    if key:
        env["BW_SESSION"] = key
    env.update(more)
    return env


def credentials(folder=DATA, secret=None):
    return bw_env(folder, BW_CLIENTID=account["client id"], BW_CLIENTSECRET=secret or account["client secret"])


def bw(*args, env=None, limit=90):
    return run([BW, *args], env or bw_env(key=session["key"]), limit=limit)


def unlock(folder=DATA, password=None):
    answer = bw("unlock", "--passwordenv", "BW_PASSWORD", "--raw",
                env=bw_env(folder, BW_PASSWORD=password or MASTER))
    if answer.ok():
        session["key"] = answer.out.strip()
        values["session key"].append(session["key"])
    return answer


def right(kind, text, number=TARGET):
    entry = logins[number]
    text = text.strip()
    if kind == "totp":
        step = int(time.time()) // 30
        return text in [code_of(entry["totp"], step + shift) for shift in (-1, 0, 1)]
    return text == entry[kind]


def other(kind, text):
    """What kind of text came in place of the value, never the text."""
    text = text.strip()
    old = logins[TARGET].get("old", []) if kind == "password" else []
    if not text:
        return "nothing"
    if old and text == old[-1]:
        return "stale, the value before the last change"
    if text in old:
        return "stale, an older value"
    if "master password" in text.lower():
        return "the prompt for the master password"
    if text in values["session key"]:
        return "a session key"
    return "something else, %d characters in %d lines" % (len(text), len(text.splitlines()))


def read(part_number, label, kind="password", env=None):
    answer = bw("get", kind, NAME, "--raw", env=env or bw_env(key=session["key"]))
    good = answer.ok() and right(kind, answer.out)
    if good:
        mark(part_number, label, "yes, the right value (%s)" % answer.took())
    elif answer.ok():
        mark(part_number, label, "no, exit 0 and %s; stderr asks for the master password: %s (%s)" % (
            other(kind, answer.out), yes("master password" in answer.err.lower()), answer.took()))
    else:
        mark(part_number, label, "no (%s): %s" % (answer.took(), answer.said()))
    return good, answer


state = {"works": False, "first": 0}


@part(2, "sign in by API key with the authenticator code on, with no terminal")
def sign_in():
    version = bw("--version", env=bw_env())
    mark(2, "bw-version", version.out.strip())
    mark(2, "vaultwarden-version", run([SET + "/bin/vaultwarden", "--version"], {"PATH": "/usr/bin:/bin"}).out)
    untrusted = dict(credentials(WORK + "/bw-no-ca"))
    del untrusted["NODE_EXTRA_CA_CERTS"]
    bw("config", "server", BASE, env=untrusted)
    refused = bw("login", "--apikey", env=untrusted)
    mark(2, "without-the-CA-bw-signs-in", "%s: %s" % (yes(refused.ok()), "" if refused.ok() else refused.said()))

    configured = bw("config", "server", BASE, env=bw_env())
    mark(2, "bw-config-server", "%s (%s)%s" % (yes(configured.ok()), configured.took(),
                                               "" if configured.ok() else " " + configured.said()))
    signed = bw("login", "--apikey", env=credentials())
    mark(2, "bw-login-apikey-with-the-code-on", "%s (%s)%s" % (yes(signed.ok()), signed.took(),
                                                               "" if signed.ok() else " " + signed.said()))
    asked = re.search(r"(?i)two-step|code is required|new device", signed.out + signed.err)
    mark(2, "bw-login-apikey-asks-for-a-code", yes(asked))
    synced = bw("sync", env=bw_env())
    mark(2, "bw-sync-while-locked", "%s (%s)%s" % (yes(synced.ok()), synced.took(),
                                                   "" if synced.ok() else " " + synced.said()))
    opened = unlock()
    mark(2, "bw-unlock-passwordenv", "%s (%s)%s" % (yes(opened.ok()), opened.took(),
                                                    "" if opened.ok() else " " + opened.said()))
    good, got = read(2, "bw-get-password-after-it")
    state["works"] = good
    total = configured.ms + signed.ms + synced.ms + opened.ms + got.ms
    mark(3, "first-read-in-all (config, login, sync, unlock, get)", "%d ms, peak %d MB" % (
        total, max(a.mb for a in (configured, signed, synced, opened, got))))

    # What is refused, in bw's words.
    bw("config", "server", BASE, env=bw_env(WORK + "/bw-wrong"))
    wrong = bw("login", "--apikey", env=credentials(WORK + "/bw-wrong", "made-up-wrong-secret"))
    mark(2, "wrong-client-secret", wrong.said() if not wrong.ok() else "ACCEPTED")
    bw("config", "server", BASE, env=bw_env(WORK + "/bw-password"))
    control = bw("login", EMAIL, "--passwordenv", "BW_PASSWORD",
                 env=bw_env(WORK + "/bw-password", BW_PASSWORD=MASTER, BW_NOINTERACTION="true"))
    mark(2, "control, sign-in with the master password needs a code", control.said() if not control.ok()
         else "no, it signed in")
    bad = bw("unlock", "--passwordenv", "BW_PASSWORD", "--raw",
             env=bw_env(BW_PASSWORD="made-up-wrong-password"))
    mark(2, "wrong-master-password-at-unlock", bad.said() if not bad.ok() else "ACCEPTED")
    read(2, "the-kept-session-still-reads-after-the-wrong-unlock")


@part(3, "reads with bw")
def reads():
    for kind in ("password", "username", "totp"):
        read(3, "first-get-" + kind, kind)
    for kind in ("password", "username", "totp"):
        read(3, "repeated-get-" + kind, kind)
    began = time.monotonic()
    answers = [bw("get", "password", NAME, "--raw") for _ in range(10)]
    total = (time.monotonic() - began) * 1000
    mark(3, "ten-in-a-row", "%d of 10 right, %d ms in all, each %d to %d ms, peak %d MB" % (
        sum(a.ok() and right("password", a.out) for a in answers), total,
        min(a.ms for a in answers), max(a.ms for a in answers), max(a.mb for a in answers)))
    found = []
    env = bw_env(key=session["key"])
    threads = [threading.Thread(target=lambda: found.append(run([BW, "get", "password", NAME, "--raw"], env)))
               for _ in range(10)]
    began = time.monotonic()
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    total = (time.monotonic() - began) * 1000
    failed = [a for a in found if not (a.ok() and right("password", a.out))]
    mark(3, "ten-at-once", "%d of 10 right, %d ms in all%s" % (
        10 - len(failed), total, ", one failure: " + failed[0].said() if failed else ""))
    mark(3, "name-that-matches-nothing", bw("get", "password", "no-such-login", "--raw").said())
    several = bw("get", "password", "proof-login-01", "--raw")
    mark(3, "name-that-matches-several", "exit %s, %s" % (
        several.code, scrub(re.sub(r"[0-9a-f-]{36}", "<id>", several.err))[:200]))
    old = session["key"]
    unlock()
    read(3, "a-session-from-before-a-second-unlock-still-reads (nointeraction)",
         env=bw_env(key=old, BW_NOINTERACTION="true"))
    read(3, "the same without nointeraction", env=bw_env(key=old))
    read(3, "the-new-session-reads")


# ---- bw serve ----

class Unix(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=90)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(90)
        self.sock.connect(self.path)


class Serve:
    def __init__(self, label, args, connect, host, key=None):
        self.label, self.connect, self.host = label, connect, host
        self.path = WORK + "/serve-%d" % len(serves)
        self.said = open(self.path, "wb")
        began = time.monotonic()
        self.process = subprocess.Popen([BW, "serve", *args], env=bw_env(key=key), stdin=subprocess.DEVNULL,
                                        stdout=self.said, stderr=self.said, start_new_session=True)
        serves.append(self.process)
        for _ in range(600):
            try:
                self.ask("GET", "/status")
                self.started = (time.monotonic() - began) * 1000
                return
            except (OSError, http.client.HTTPException):
                if self.process.poll() is not None:
                    break
                time.sleep(0.05)
        raise RuntimeError("bw serve does not answer: " + self.state(0))

    def ask(self, method, path, body=None):
        connection = self.connect()
        headers = {"Host": self.host}
        if body is not None:
            headers["Content-Type"] = "application/json"
        began = time.monotonic()
        connection.request(method, path, None if body is None else json.dumps(body), headers)
        response = connection.getresponse()
        text = response.read().decode()
        connection.close()
        return response.status, text, (time.monotonic() - began) * 1000

    def state(self, wait=1):
        """Whether the process is there, and if not how it ended."""
        try:
            code = self.process.wait(wait)
        except subprocess.TimeoutExpired:
            return "running"
        with open(self.path, errors="replace") as file:
            lines = [line[:300] for line in file.read().splitlines() if line.strip()]
        return "ended with exit %s, it wrote [%s]" % (code, scrub("\n".join(lines[-40:])))

    def call(self, method, path, body=None):
        began = time.monotonic()
        try:
            return self.ask(method, path, body)
        except (OSError, http.client.HTTPException) as error:
            return None, "no answer, " + type(error).__name__, (time.monotonic() - began) * 1000

    def row(self, part_number, label, answer, status, ms):
        # A read that was answered is looked at without a wait.
        state = self.state(0 if status is not None and label.find("get") >= 0 else 1)
        mark(part_number, "%s %s" % (self.label, label), "%s (%d ms); serve is %s" % (answer, ms, state))

    def read(self, part_number, label, kind="password"):
        status, text, ms = self.call("GET", "/object/%s/%s" % (kind, NAME))
        value = json.loads(text)["data"]["data"] if status == 200 else None
        if value is not None and right(kind, value):
            answer = "yes, the right value"
        elif value is not None:
            answer = "no, " + other(kind, value)
        else:
            answer = "no: %s %s" % (status, scrub(text))
        self.row(part_number, label if "get" in label else "get, " + label, answer, status, ms)
        return value

    def unlock(self, part_number, label):
        status, text, ms = self.call("POST", "/unlock", {"password": MASTER})
        if status == 200:
            key = json.loads(text)["data"].get("raw")
            if key:
                values["session key"].append(key)
        self.row(part_number, label, "yes" if status == 200 else "no: %s %s" % (status, scrub(text)), status, ms)

    def sync(self, part_number, label):
        status, text, ms = self.call("POST", "/sync")
        self.row(part_number, label, "yes" if status == 200 else "no: %s %s" % (status, scrub(text)), None, ms)

    def memory(self, part_number):
        with open("/proc/%d/status" % self.process.pid) as file:
            text = file.read()
        now, peak = (int(re.search(name + r":\s+(\d+)", text).group(1)) // 1024 for name in ("VmRSS", "VmHWM"))
        mark(part_number, self.label + " memory", "%d MB now, %d MB at its peak" % (now, peak))

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
            self.process.wait(30)


kept = {}


@part(4, "bw serve")
def serve():
    listing = bw("serve", "--help", env=bw_env())
    mark(4, "bw-has-serve", yes(listing.ok()))
    socket_path = WORK + "/bw.sock"
    ways = [("tcp", ["--hostname", "127.0.0.1", "--port", "8087"],
             lambda: http.client.HTTPConnection("127.0.0.1", 8087, timeout=90), "127.0.0.1:8087"),
            ("unix", ["--hostname", "unix://" + socket_path], lambda: Unix(socket_path), "localhost:8087")]
    for label, args, connect, host in ways:
        try:
            server_of_bw = Serve(label, args, connect, host)
            mark(4, label + " answers", "yes, %d ms after its start" % server_of_bw.started)
            server_of_bw.read(4, "read-before-unlock")
            server_of_bw.unlock(4, "unlock")
            for kind in ("password", "username", "totp"):
                server_of_bw.read(4, "first-get-" + kind, kind)
            for kind in ("password", "username", "totp"):
                server_of_bw.read(4, "repeated-get-" + kind, kind)
            began = time.monotonic()
            for _ in range(10):
                server_of_bw.ask("GET", "/object/password/" + NAME)
            mark(4, label + " ten-in-a-row", "%d ms in all" % ((time.monotonic() - began) * 1000))
            server_of_bw.memory(4)
            if label == "unix":
                mark(4, "unix socket mode", oct(stat.S_IMODE(os.stat(socket_path).st_mode)))
                kept["serve"] = server_of_bw
            else:
                mark(4, "any program of this device can read from the port with no key",
                     yes(server_of_bw.ask("GET", "/object/password/" + NAME)[0] == 200))
                server_of_bw.stop()
        except Exception:
            mark(4, label + " broke-off", traceback.format_exc())
    read(4, "the-command-line-session-still-reads-after-serve-unlocked",
         env=bw_env(key=session["key"], BW_NOINTERACTION="true"))
    unlock()
    try:
        with_key = Serve("tcp-started-with-BW_SESSION", ["--hostname", "127.0.0.1", "--port", "8088"],
                         lambda: http.client.HTTPConnection("127.0.0.1", 8088, timeout=90), "127.0.0.1:8088",
                         key=session["key"])
        with_key.read(4, "read-with-no-unlock-call")
        with_key.stop()
    except Exception:
        mark(4, "serve with BW_SESSION broke-off", traceback.format_exc())


def cli_sync(part_number, label):
    synced = bw("sync")
    mark(part_number, label, "%s (%s)%s" % (yes(synced.ok()), synced.took(), "" if synced.ok() else " " + synced.said()))


def restart_server():
    """A new server process has counted no sign-ins."""
    global server
    stop_server(server)
    server = start_server()[0]


def live_serve(part_number):
    """The bw serve of the run, or a new and unlocked one when that one has ended."""
    served = kept.get("serve")
    if served and served.process.poll() is None:
        return served
    path = WORK + "/bw-%d.sock" % len(serves)
    try:
        served = Serve("unix", ["--hostname", "unix://" + path], lambda: Unix(path), "localhost:8087")
    except Exception:
        mark(part_number, "a new bw serve does not start", traceback.format_exc())
        return None
    mark(part_number, "bw serve had ended, a new one was started", "yes")
    served.unlock(part_number, "unlock of the new one")
    unlock()
    kept["serve"] = served
    return served


def change_password():
    logins[TARGET].setdefault("old", []).append(logins[TARGET]["password"])
    logins[TARGET]["password"] = "made-up-changed-%s" % secrets.token_hex(10)
    values["login password"].append(logins[TARGET]["password"])
    api("/api/ciphers/" + logins[TARGET]["id"], login_body(TARGET), account["token"], method="PUT")


@part(6, "a login changed on the server")
def changed():
    restart_server()
    served = live_serve(6)
    change_password()
    mark(6, "below, yes means the new value", "without and with a sync")
    read(6, "cli-sees-it-without-sync")
    if served:
        served.read(6, "sees-it-without-sync")
        served.sync(6, "sync")
        served.read(6, "sees-it-after-its-own-sync")
        read(6, "cli-sees-it-after-the-sync-of-serve")
    cli_sync(6, "bw-sync")
    read(6, "cli-sees-it-after-bw-sync")
    change_password()
    cli_sync(6, "changed again, bw-sync")
    read(6, "cli-sees-the-second-change")
    served = live_serve(6)
    if served:
        served.read(6, "sees-the-second-change-after-the-sync-of-the-cli")
        served.sync(6, "sync after that")
        served.read(6, "sees-the-second-change-after-its-own-sync")


def sign_ins_until_refused():
    """Sign-ins by API key from this device's own address, as bw makes one for a sync."""
    form = {"grant_type": "client_credentials", "client_id": account["client id"],
            "client_secret": account["client secret"], "scope": "api",
            "device_identifier": "00000000-0000-4000-8000-000000000002", "device_name": "made-up", "device_type": "9"}
    for count in range(100):
        try:
            api("/identity/connect/token", form=form, address=None)
        except RuntimeError as error:
            return "%d, then: %s" % (count, error)
    return "100 and no refusal"


@part("6b", "the limit of sign-ins is reached")
def limited():
    restart_server()
    served = live_serve("6b")
    if served:
        served.sync("6b", "sync before the limit")
    mark("6b", "sign-ins allowed at once after a server start", sign_ins_until_refused())
    time.sleep(61)
    mark("6b", "sign-ins allowed 61 s later", sign_ins_until_refused())
    if served:
        served.sync("6b", "limit reached, sync with nothing new")
    cli_sync("6b", "limit reached, bw-sync with nothing new")
    change_password()
    if served:
        served.sync("6b", "limit reached, refused-sync with a change")
        served.read("6b", "get-password after the refused sync")
        served.read("6b", "get-username after the refused sync", "username")
        served = live_serve("6b")
    if served:
        served.sync("6b", "limit reached, a second sync")
        served.read("6b", "get-password after the second sync")
    cli_sync("6b", "limit reached, bw-sync with a change")
    read("6b", "cli-get-password after the refused bw-sync")
    read("6b", "cli-get-username after the refused bw-sync", "username")
    restart_server()
    cli_sync("6b", "limit gone, bw-sync")
    read("6b", "limit gone, cli-get-password")


def serve_rows(when):
    served = live_serve(5)
    if served:
        for kind in ("password", "username", "totp"):
            served.read(5, when + ", get-" + kind, kind)
        served.unlock(5, when + ", unlock")
        served.read(5, when + ", get-after-the-unlock")
        served.sync(5, when + ", sync")
        served.read(5, when + ", get-after-the-sync")


@part(5, "the server stopped, and back")
def server_stopped():
    global server
    served = live_serve(5)
    if served:
        served.sync(5, "before the stop, sync")
    cli_sync(5, "before the stop, bw-sync")
    unlock()
    stop_server(server)
    mark(5, "the-server-is-stopped", yes(not alive(PORT)))
    # Those of bw serve come first: a lock or unlock of the command line could change them.
    serve_rows("stopped")
    unlock()
    for kind in ("password", "username", "totp"):
        read(5, "stopped, kept-session get-" + kind, kind)
    cli_sync(5, "stopped, bw-sync")
    read(5, "stopped, get-after-the-failed-sync")
    locked = bw("lock")
    mark(5, "stopped, bw-lock", "%s (%s)%s" % (yes(locked.ok()), locked.took(),
                                               "" if locked.ok() else " " + locked.said()))
    opened = unlock()
    mark(5, "stopped, a-new-unlock", "%s (%s)%s" % (yes(opened.ok()), opened.took(),
                                                    "" if opened.ok() else " " + opened.said()))
    read(5, "stopped, get-after-the-new-unlock")
    bw("config", "server", BASE, env=bw_env(WORK + "/bw-offline"))
    fresh = bw("login", "--apikey", env=credentials(WORK + "/bw-offline"))
    mark(5, "stopped, a-new-sign-in-in-an-empty-folder", "%s (%s)%s" % (
        yes(fresh.ok()), fresh.took(), "" if fresh.ok() else " " + fresh.said()))
    server = start_server()[0]
    mark(5, "the-server-is-back", yes(alive(PORT)))
    read(5, "back, get-with-the-session-from-before (nointeraction)",
         env=bw_env(key=session["key"], BW_NOINTERACTION="true"))
    serve_rows("back")
    cli_sync(5, "back, bw-sync")
    opened = unlock()
    mark(5, "back, a-new-unlock", "%s (%s)" % (yes(opened.ok()), opened.took()))
    read(5, "back, get-after-them")

    # No client asks the server between its stop and the change.
    restart_server()
    change_password()
    served = live_serve(5)
    read(5, "changed while away, cli-get before a sync")
    if served:
        served.read(5, "changed while away, get before a sync")
        served.sync(5, "changed while away, sync")
        served.read(5, "changed while away, get after its sync")
    cli_sync(5, "changed while away, bw-sync")
    read(5, "changed while away, cli-get after it")


def scan(label):
    contents = {}
    for folder, folders, files in os.walk(DATA):
        for name in [""] + folders + files:
            path = os.path.join(folder, name) if name else folder
            info = os.lstat(path)
            shown = re.sub(r"[0-9a-f-]{36}", "<id>", os.path.relpath(path, DATA))
            if name or folder == DATA:
                mark(7, "%s mode" % label, "%s %s %d bytes" % (
                    oct(stat.S_IMODE(info.st_mode)), shown, info.st_size))
            if name and stat.S_ISREG(info.st_mode):
                with open(path, "rb") as file:
                    contents[path] = file.read()
    everything = b"\n".join(contents.values())
    for kind, group in values.items():
        found = sum(value.encode() in everything for value in set(group))
        mark(7, "%s %s in plain text" % (label, kind), "%s (%d of %d values looked for)" % (
            yes(found), found, len(set(group))))
    mark(7, label + " a sign-in token (JWT) in plain text", yes(re.search(rb"eyJ[A-Za-z0-9_-]{8,}\.eyJ", everything)))
    for path, data in contents.items():
        if path.endswith("data.json") and data:
            names = sorted({re.sub(r"[0-9a-f-]{36}", "<id>", key) for key in json.loads(data)})
            mark(7, label + " data.json holds", ", ".join(names))


@part(7, "what bw wrote into its data folder")
def written():
    for server_of_bw in serves:
        if server_of_bw.poll() is None:
            server_of_bw.terminate()
            server_of_bw.wait(30)
    scan("unlocked")
    locked = bw("lock")
    mark(7, "bw-lock", yes(locked.ok()))
    scan("locked")


# ---- rbw, only when bw cannot do it ----

def rbw_proof():
    built = subprocess.run(["nix", "build", "--no-link", "--print-out-paths", "github:NixOS/nixpkgs/%s#rbw" % REV],
                           capture_output=True, text=True, env=dict(os.environ, HOME=WORK + "/nix-home"))
    if built.returncode != 0:
        raise RuntimeError("rbw cannot be fetched: " + built.stderr[-2000:])
    folder = built.stdout.split()[0] + "/bin"
    base = WORK + "/rbw"
    for name in ("config", "cache", "data", "run", "home"):
        os.makedirs("%s/%s" % (base, name), mode=0o700, exist_ok=True)
    pinentry, asked = base + "/pinentry", base + "/asked"
    with open(pinentry, "w") as file:
        file.write("""#!%s
import os, sys
print("OK", flush=True)
prompt = ""
for line in sys.stdin:
    word, _, rest = line.rstrip("\\n").partition(" ")
    if word == "SETPROMPT":
        prompt = rest
    if word == "GETPIN":
        with open(%r, "a") as log:
            log.write(prompt + "\\n")
        value = os.environ.get("PROOF_PASSWORD") if prompt == "Master Password" else None
        print("D %%s\\nOK" %% value if value else "ERR 83886179 Operation cancelled", flush=True)
        continue
    print("OK", flush=True)
    if word == "BYE":
        break
""" % (sys.executable, asked))
    os.chmod(pinentry, 0o700)
    env = {"PATH": folder + ":/usr/bin:/bin", "HOME": base + "/home", "XDG_CONFIG_HOME": base + "/config",
           "XDG_CACHE_HOME": base + "/cache", "XDG_DATA_HOME": base + "/data", "XDG_RUNTIME_DIR": base + "/run",
           "SSL_CERT_FILE": CA, "PROOF_PASSWORD": MASTER, "RBW_CLIENT_ID": account["client id"],
           "RBW_CLIENT_SECRET": account["client secret"]}

    def rbw(label, *args, stdin=None, show=True):
        answer = run([folder + "/rbw", *args], env, stdin=stdin)
        if show:
            mark(8, label, "%s (%s)%s" % (yes(answer.ok()), answer.took(), "" if answer.ok() else " " + answer.said()))
        return answer

    def got(label, kind, *args):
        answer = rbw(label, *args, show=False)
        mark(8, label, "%s (%s)%s" % (yes(answer.ok() and right(kind, answer.out)), answer.took(),
                                      "" if answer.ok() else " " + answer.said()))

    global server
    try:
        rbw("version", "--version")
        for key, value in (("email", EMAIL), ("base_url", BASE), ("pinentry", pinentry)):
            rbw("config " + key, "config", "set", key, value)
        # The server counts the sign-ins of this address, bw's too, over a minute.
        time.sleep(65)
        rbw("register-with-the-API-key", "register", "--api-key-env")
        rbw("login-with-no-code", "login", "--password-stdin", stdin=MASTER + "\n")
        if os.path.exists(asked):
            with open(asked) as file:
                mark(8, "pinentry-was-asked-for", ", ".join(file.read().split("\n")))
        rbw("unlock", "unlock")
        rbw("sync", "sync")
        for turn in ("first", "repeated"):
            got(turn + "-get-password", "password", "get", NAME)
            got(turn + "-get-username", "username", "get", "--field", "username", NAME)
            got(turn + "-get-totp", "totp", "code", NAME)
        began = time.monotonic()
        count = sum(rbw("", "get", NAME, show=False).ok() for _ in range(10))
        mark(8, "ten-in-a-row", "%d of 10, %d ms in all" % (count, (time.monotonic() - began) * 1000))
        for entry in os.listdir("/proc"):
            try:
                with open("/proc/%s/comm" % entry) as file:
                    if not file.read().startswith("rbw-agent"):
                        continue
                with open("/proc/%s/status" % entry) as file:
                    peak = int(re.search(r"VmHWM:\s+(\d+)", file.read()).group(1)) // 1024
                mark(8, "rbw-agent peak memory", "%d MB" % peak)
            except OSError:
                pass
        stop_server(server)
        got("server stopped, get-password", "password", "get", NAME)
        rbw("server stopped, sync", "sync")
        rbw("server stopped, stop-agent", "stop-agent")
        rbw("server stopped, a new unlock", "unlock")
        got("server stopped, get-after-it", "password", "get", NAME)
        server = start_server()[0]
        change_password()
        got("changed on the server, the new value without sync", "password", "get", NAME)
        rbw("sync", "sync")
        got("the new value after sync", "password", "get", NAME)
        everything = b""
        for root_folder, _, files in os.walk(base):
            for name in files:
                path = os.path.join(root_folder, name)
                if path in (pinentry, asked) or not os.path.isfile(path):
                    continue
                mark(8, "mode", "%s %s" % (oct(stat.S_IMODE(os.stat(path).st_mode)), os.path.basename(path).split(":")[0][:40]))
                with open(path, "rb") as file:
                    everything += file.read()
        for kind, group in values.items():
            mark(8, "%s in plain text" % kind, yes(any(value.encode() in everything for value in group)))
    finally:
        rbw("", "stop-agent", show=False)


try:
    print("\n===== PART 8: the same with rbw from nixpkgs, only when bw fails in part 2", flush=True)
    if state["works"]:
        mark(8, "rbw-was-needed", "no, bw signed in and read the login")
    elif "client secret" in account:
        try:
            rbw_proof()
        except Exception:
            crashed.append(8)
            mark(8, "PART-BROKE-OFF", traceback.format_exc())
    else:
        mark(8, "rbw-was-needed", "not run, there is no account")
finally:
    for process in serves + servers:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(30)
            except subprocess.TimeoutExpired:
                process.kill()

print("\nPROOF END parts-that-broke-off: %s" % (", ".join(map(str, crashed)) or "none"), flush=True)
sys.exit(1 if crashed else 0)
PY
