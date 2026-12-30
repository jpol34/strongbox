#!/usr/bin/python3
# Stands in for bw 2026.11.2 and the Vaultwarden behind it. It lies in <work>/set/bin, and the server
# is the file <work>/server.json. The texts and exit codes are those that the real ones gave in the
# proof of T0.6. What bw must never be given is written to <work>/complaints. <work>/clock holds how many
# seconds the clock of this device is ahead. The server has it too, and a second account in "second".
import base64, fcntl, hashlib, json, os, pathlib, resource, sys, time

work = pathlib.Path(__file__).resolve().parents[2]
arguments, environment = sys.argv[1:], dict(os.environ)


def complain(text):
    with open(work / "complaints", "a") as file:
        file.write(text + "\n")


def end(code, out="", error=""):
    sys.stdout.write(out)
    sys.stderr.write(error)
    sys.exit(code)


with open(work / "calls", "a") as file:
    file.write(" ".join(arguments[:2] if arguments[:1] != ["get"] else arguments) + "\n")
running = open(work / "bw-running", "w")
try:
    fcntl.flock(running, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    complain("two at once")

command = arguments[0]
secrets = {"login" if arguments[1:] == ["--apikey"] else "": {"BW_CLIENTID", "BW_CLIENTSECRET"}, "unlock": {"BW_PASSWORD"},
           "list": {"BW_SESSION"}, "get": {"BW_SESSION"}}.get(command, set())
known = secrets | {"PATH", "HOME", "XDG_RUNTIME_DIR", "LC_ALL", "TMPDIR", "BITWARDENCLI_APPDATA_DIR", "FORCE_COLOR",
                   "NODE_EXTRA_CA_CERTS", "BW_NOINTERACTION", "PWD", "OLDPWD", "SHLVL", "_", "LC_CTYPE"}
for name in environment.keys() - known:
    complain(f"{command} was given {name}")
if environment.get("BW_NOINTERACTION") != "true":
    complain("bw may ask")
if not sys.stdin.read() == "":
    complain("bw got input")
folder = pathlib.Path(environment["BITWARDENCLI_APPDATA_DIR"])
if not folder.is_relative_to(environment["XDG_RUNTIME_DIR"]):
    complain("the data folder is outside of the run-time folder")
data_file = folder / "data.json"
server_file = work / "server.json"
server = json.loads(server_file.read_text())
now = time.time() + int((work / "clock").read_text())
if resource.getrlimit(resource.RLIMIT_CORE) != (0, 0):
    complain("a crash of bw would leave its memory in a file")
time.sleep(server.get("slow", 0))


def scramble(key, data):
    stream = b""
    while len(stream) < len(data):
        stream += hashlib.sha256(key.encode() + len(stream).to_bytes(4, "big")).digest()
    return bytes(a ^ b for a, b in zip(data, stream))


def lock_up(key, value):
    return base64.b64encode(scramble(key, json.dumps(value).encode())).decode()


def save():
    # As lowdb does it: the file is empty for a moment.
    with open(data_file, "w") as file:
        time.sleep(0.02)
        json.dump(data, file)
    os.chmod(data_file, 0o600)


def hashed(text):
    return hashlib.sha256(text.encode()).hexdigest()


try:
    data = json.loads(data_file.read_text())
except (OSError, ValueError):
    data = {}
    save()


def reach(path):
    """Ends when the server gives no answer to anything."""
    if server["state"] == "hangs":
        time.sleep(1000)
    down = server["state"] == "down" or server["state"] == "down after the sign-in" and "token" not in path
    if down or data.get("server") != server["address"]:
        address = data.get("server", "https://vault.bitwarden.com")
        failed = f"FetchError: request to {address}{path} failed, reason: \n"
        end(1, error=(f"Unable to fetch ServerConfig from {address}/api " + failed if "token" in path else "Syncing failed: ") + failed)
    if server["state"] == "certificate" or not os.access(environment.get("NODE_EXTRA_CA_CERTS", ""), os.R_OK):
        end(1, error=f"FetchError: request to {data['server']}{path} failed, reason: unable to verify the first certificate")


def account_of(client_id):
    second = server.get("second", {})
    return second if client_id == second.get("client_id") else server


def sign_in(client_id, client_secret, refresh=False):
    begin = "Error refreshing access token:  ErrorResponse {\n  statusCode: %d\n}\nSyncing failed: " if refresh else ""
    if server["state"] == "error":
        end(1, error=(begin % 500 if begin else "") + "An error has occurred.")
    if server["allowed"] < 1:
        end(1, error=(begin % 429 if begin else "") + "Rate limit exceeded. Try again later.")
    server["allowed"] -= 1
    server["signed_in"] = server.get("signed_in", 0) + 1
    server_file.write_text(json.dumps(server))
    if not client_id.startswith("user"):
        end(1, error="Invalid API Key; Organization API Key currently not supported")
    account = account_of(client_id)
    if client_id != account["client_id"] or client_secret != account["client_secret"]:
        end(1, error=(begin % 400 if begin else "") + "Incorrect client_secret")
    if server["state"] == "hangs after the sign-in":
        time.sleep(1000)


def fetch(account):
    data.update(last_sync=now, master=hashed(account["master"]), stamp=hashed(account["master"]),
                logins=lock_up(account["master"], account["logins"]))
    data["wrapped"] = None


def session_opens():
    """The decrypted logins, or None."""
    session = environment.get("BW_SESSION")
    if not session or not data.get("wrapped") or data.get("session") != hashed(session):
        return None
    master = json.loads(scramble(session, base64.b64decode(data["wrapped"])))
    return json.loads(scramble(master, base64.b64decode(data["logins"])))


def answer_signed_in():
    if "client_id" not in data:
        end(1, error="You are not logged in.")


if command == "config":
    if arguments[1] != "server" or len(arguments) != 3:
        end(1, error="error: missing required argument")
    if "client_id" in data:
        end(1, error="Logout required before server config update.")
    data["server"] = arguments[2]
    save()
    end(0, "Saved setting `config`.")
elif arguments == ["login", "--check"]:
    answer_signed_in()
    end(0, "You are logged in!")
elif arguments == ["login", "--apikey"]:
    if "client_id" in data:
        end(1, error="You are already logged in as made-up@example.com.")
    reach("/identity/connect/token")
    sign_in(environment["BW_CLIENTID"], environment["BW_CLIENTSECRET"])
    fetch(account_of(environment["BW_CLIENTID"]))
    data.update(client_id=environment["BW_CLIENTID"], client_secret=environment["BW_CLIENTSECRET"])
    if server["state"] == "brings no logins":
        data.update(last_sync=0, logins=lock_up(server["master"], []))
    save()
    end(0, "You are logged in!\n\nTo unlock your vault, use the `unlock` command. ex:\n$ bw unlock")
elif arguments in (["sync"], ["sync", "--force"]):
    answer_signed_in()
    reach("/api/accounts/revision-date")
    if server["state"] == "brings no logins":
        end(1, error="Syncing failed: An error has occurred.")
    account = account_of(data["client_id"])
    # bw compares the time of the last change with its own clock at the last sync.
    if account["changed"] > data["last_sync"] or "--force" in arguments:
        sign_in(data["client_id"], data["client_secret"], refresh=True)
        if data["stamp"] != hashed(account["master"]):
            data = {"server": data["server"]}
            save()
            end(1, error="Syncing failed: Error: " + server.get("signs_out_with", "Stamp has changed"))
        wrapped = data["wrapped"]
        fetch(account)
        data["wrapped"] = wrapped
    data["last_sync"] = now
    save()
    if server["state"] == "hangs after the sync":
        time.sleep(1000)
    end(0, "Syncing complete.")
elif arguments == ["unlock", "--passwordenv", "BW_PASSWORD", "--raw"]:
    answer_signed_in()
    if server["state"] == "broken":
        end(1, error="An unexpected error")
    if hashed(environment["BW_PASSWORD"]) != data["master"]:
        end(1, error="ERROR bitwarden_crypto::keys::master_key: error=The decryption operation failed\n"
                     "Cryptography error, The decryption operation failed")
    session = base64.b64encode(os.urandom(64)).decode()
    data["session"], data["wrapped"] = hashed(session), lock_up(session, environment["BW_PASSWORD"])
    save()
    with open(work / "sessions", "a") as file:
        file.write(session + "\n")
    end(0, session)
elif command in ("list", "get"):
    answer_signed_in()
    logins = session_opens()
    if logins is None:
        end(1, error="Vault is locked.")
    if arguments == ["list", "items"]:
        end(0, json.dumps([login for login in logins if not login.get("deletedDate")], ensure_ascii=False))
    if command == "get" and len(arguments) == 4 and arguments[1] == "totp" and arguments[3] == "--raw":
        for login in logins:
            if login["id"] == arguments[2]:
                if login["login"]["totp"] == "not a key":
                    end(1, error="Couldn't generate TOTP code.")
                end(0, server["code"])
        end(1, error="Not found.")
complain("unknown call: " + " ".join(arguments))
end(1, error="error: unknown command")
