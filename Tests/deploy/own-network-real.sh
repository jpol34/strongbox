#!/usr/bin/env bash
# own-network-real.sh [--outside] [address:port]...
# Runs own-network with the real bubblewrap and pasta of the set `shared`, as a unit of the user with
# the settings of strongbox-tunnel.service, against made-up servers. Each row is tried from this device
# first, so that "not reached" from inside means something. Every argument is one more address that
# this device reaches and the tunnel must not, such as the router's 192.168.1.1:80.
#
# It needs no root, works beside the running tunnel and removes what it made. Every server is a
# made-up one. Only --outside goes out: it looks up the names of Cloudflare's edge at 1.1.1.1 and
# opens connections to the edge and to 8.8.8.8, without sending anything over them.
# A filter that fails lets the word "named" out to the forbidden addresses, two of which are for all
# devices of the network.
set -u
export LC_ALL=C
go_out=''
if [ "${1-}" = --outside ]; then
    go_out=1
    shift
fi
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
tunnel=$(cd "$here/../../deploy/lapis/tunnel" && pwd -P) || exit 1
programs=$HOME/.local/state/strongbox-lapis/shared/current/bin
export PATH=$programs:$PATH:/usr/sbin:/sbin
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
for tool in bwrap pasta; do
    [ -x "$programs/$tool" ] || { echo "$tool is missing; run install.sh shared"; exit 1; }
done

unit=strongbox-own-network-test.service
unit_file=$XDG_RUNTIME_DIR/systemd/user/$unit
one=20771 two=20772 other=20773 everywhere=20774 metrics=20775 inner=20776

work=$(mktemp -d) || exit 1
servers=()
clean_up() {
    systemctl --user stop "$unit" 2>/dev/null
    rm -f "$unit_file"
    systemctl --user daemon-reload
    systemctl --user reset-failed "$unit" 2>/dev/null
    [ ${#servers[@]} -eq 0 ] || kill "${servers[@]}" 2>/dev/null
    rm -rf "${work:?}"
}
trap clean_up EXIT
mkdir "$work/shown" "$work/hidden"
echo made-up >"$work/shown/file"
echo made-up >"$work/single"
out=$work/out

passed=0 failed=0
check() {
    if "${@:2}"; then
        passed=$((passed + 1))
        echo "  ok: $1"
    else
        failed=$((failed + 1))
        echo "  not ok: $1"
    fi
}
not() { ! "$@"; }
soon() {
    for _ in $(seq 300); do
        if "$@"; then return 0; fi
        sleep 0.1
    done
    return 1
}
line() { grep -qxF -- "$2" "$1" 2>/dev/null; }

# serve <address:port or path>...: answers "made-up" over TCP and UDP, or on a socket file. It tells of
# each datagram that says "named", because its sender may learn nothing.
cat >"$work/serve.py" <<'PY'
import selectors, socket, sys
choose = selectors.DefaultSelector()
for place in sys.argv[1:]:
    if place.startswith("/"):
        found = [(socket.AF_UNIX, socket.SOCK_STREAM, place)]
    else:
        address, port = place.rsplit(":", 1)
        found = [(socket.AF_INET, kind, (address, int(port))) for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM)]
    for family, kind, where in found:
        server = socket.socket(family, kind)
        server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        server.bind(where)
        if kind == socket.SOCK_STREAM:
            server.listen()
        choose.register(server, selectors.EVENT_READ)
print("ready", flush=True)
while True:
    for key, _ in choose.select():
        if key.fileobj.type == socket.SOCK_STREAM:
            client = key.fileobj.accept()[0]
            try:
                client.sendall(b"made-up")
            except OSError:
                pass
            client.close()
        else:
            data, sender = key.fileobj.recvfrom(100)
            if data == b"named":
                print("got named", "%s:%d" % key.fileobj.getsockname(), flush=True)
            key.fileobj.sendto(b"made-up", sender)
PY

# look.py <rows> [metrics port] [inner port]: tries each row and prints what came of it. With ports it
# then listens there and stays until it is asked to end. What is shown to it is read-only, so its
# output is the only way out.
# A row with "-device" or "-unicast" names the interface of the tunnel, which only the program has.
cat >"$work/shown/look.py" <<'PY'
#!/usr/bin/python3
import os
# What it was started with. ctypes opens a file of its own, so it is loaded after this.
def is_open(number):
    try:
        os.fstat(number)
        return True
    except OSError:
        return False
for number in range(3, 1000):
    if is_open(number):
        print("extra file", number, os.fstat(number))
print("open files", [number for number in range(1000) if is_open(number)], flush=True)
import ctypes, signal, socket, sys

def reached(kind, where):
    try:
        if kind == "write":
            os.close(os.open(where, os.O_WRONLY | os.O_APPEND))
            return True
        if kind == "create":
            os.close(os.open(f"{where}/made-{os.getpid()}", os.O_CREAT | os.O_WRONLY))
            return True
        if kind == "link":
            os.symlink("/etc/passwd", f"{where}/link-{os.getpid()}")
            return True
        if kind == "namespace":
            child = os.fork()
            if child == 0:
                os._exit(0 if ctypes.CDLL(None).unshare(0x10000000) == 0 else 1)
            return os.waitpid(child, 0)[1] == 0
        if kind == "file":
            target, family, how = where, socket.AF_UNIX, socket.SOCK_STREAM
        else:
            address, port = where.rsplit(":", 1)
            target, family = (address, int(port)), socket.AF_INET
            how = socket.SOCK_DGRAM if kind == "udp" else socket.SOCK_STREAM
        with socket.socket(family, how) as client:
            client.settimeout(5)
            client.connect(target)
            if kind == "open":
                return True
            if kind == "udp":
                client.send(b"x")
            return client.recv(100) == b"made-up"
    except OSError:
        return False

def named(kind, where):
    kind, way = kind.split("-")
    address, port = where.rsplit(":", 1)
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM if kind == "tcp" else socket.SOCK_DGRAM) as client:
            client.settimeout(5)
            client.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            if way == "device":
                client.setsockopt(socket.SOL_SOCKET, 25, b"own0")
            else:
                client.setsockopt(socket.IPPROTO_IP, 50, socket.if_nametoindex("own0").to_bytes(4, "big"))
            if kind == "tcp":
                client.connect((address, int(port)))
            else:
                client.sendto(b"named", (address, int(port)))
            return "sent"
    except PermissionError:
        return "refused"
    except OSError as error:
        return f"not refused: {error}"

def end(*_):
    print("asked", flush=True)
    os._exit(0)
signal.signal(signal.SIGTERM, end)
for row in open(sys.argv[1]).read().splitlines():
    kind, where = row.split()
    if "-" in kind:
        print(kind, where, named(kind, where), flush=True)
    else:
        print(kind, where, "reached" if reached(kind, where) else "not reached", flush=True)
libc = ctypes.CDLL(None)
header, data = (ctypes.c_uint32 * 2)(0x20080522, 0), (ctypes.c_uint32 * 6)()
libc.capget(header, data)
print("capabilities", sum(data), sum(libc.prctl(23, number, 0, 0, 0) for number in range(41)))
# In the unit: every path outside the folders of programs. Below a shown folder it stops.
def walk(folder):
    for entry in sorted(os.scandir(folder), key=lambda entry: entry.path):
        if entry.path in ("/usr", "/nix/store", "/lib", "/lib64", "/bin", "/sbin"):
            continue
        print("path", entry.path)
        if entry.is_dir(follow_symlinks=False) and entry.path != os.path.dirname(sys.argv[0]):
            walk(entry.path)
if len(sys.argv) > 3:
    walk("/")
servers = []
for address, port in zip(("127.0.0.1", "0.0.0.0"), sys.argv[2:]):
    server = socket.create_server((address, int(port)))
    server.settimeout(0.1)
    servers.append(server)
print("done", flush=True)
while servers:
    for server in servers:
        try:
            client = server.accept()[0]
        except TimeoutError:
            continue
        client.sendall(b"made-up")
        client.close()
PY
chmod 755 "$work/shown/look.py"

# Asks only the routes of this device.
own=$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
[ -n "$own" ] || { echo 'this device has no way to the internet now'; exit 1; }
python3 "$work/serve.py" "127.0.0.1:$one" "127.0.0.1:$two" "127.0.0.1:$other" "0.0.0.0:$everywhere" \
    "$work/hidden/socket" >"$work/ready" &
servers+=($!)
soon line "$work/ready" ready || { echo 'the made-up servers do not start'; exit 1; }

inside=("tcp 127.0.0.1:$one" "tcp localhost:$one" "tcp 127.0.0.1:$two")
outside=("tcp 127.0.0.1:$other" "udp 127.0.0.1:$other" "udp 127.0.0.1:$one" "tcp 127.0.0.1:$everywhere"
    "tcp $own:$everywhere" "udp $own:$everywhere" "file $work/hidden/socket"
    "write $work/single" "write $work/shown/file" "create $work/shown" "link $work/shown" "namespace user")
if [ -n "$go_out" ]; then
    inside+=('open 1.1.1.1:53' 'open region1.v2.argotunnel.com:7844' 'open region2.v2.argotunnel.com:7844')
    outside+=('open 8.8.8.8:53')
fi
for address in "$@"; do outside+=("open $address"); done
printf '%s\n' "${inside[@]}" "${outside[@]}" >"$work/shown/rows"
python3 "$work/shown/look.py" "$work/shown/rows" >"$work/here"
echo 'From this device:'
for row in "${inside[@]}" "${outside[@]}"; do check "$row reached" line "$work/here" "$row reached"; done
# pasta's own addresses lead nowhere from this device.
for row in "tcp 192.0.2.1:$everywhere" "tcp 192.0.2.2:$one"; do
    outside+=("$row")
    echo "$row" >>"$work/shown/rows"
done
# Each of these addresses again, and one that stands for many, by the name of the interface. 192.0.2.2 is
# the program itself.
refused=()
for address in $(printf '%s\n' "${outside[@]}" "udp 224.0.0.251:$everywhere" "udp 255.255.255.255:$everywhere" |
    sed -nE '/ 192\.0\.2\.2:/d; s/^(tcp|udp|open) //p' | sort -u); do
    for way in tcp-device udp-device udp-unicast; do
        # IP_UNICAST_IF is not for a group of receivers.
        [[ "$way $address" != 'udp-unicast 224.'* ]] || continue
        refused+=("$way $address")
    done
done
printf '%s\n' "${refused[@]}" >>"$work/shown/rows"

# The unit.

mkdir -p "${unit_file%/*}"
command="$tunnel/own-network --port $one --port $two --metrics 127.0.0.1:$metrics --show $work/shown --show $work/single -- $work/shown/look.py $work/shown/rows $metrics $inner"
sed -e "s|^ExecStart=.*|Environment=\"PATH=$PATH\"\nStandardOutput=truncate:$out\nExecStart=$command|" -e 's/^Restart=.*/Restart=no/' \
    -e 's/^RuntimeDirectory=.*/RuntimeDirectory=strongbox-own-network-test/' -e '/^\[Install\]/,$d' \
    "$tunnel/units/strongbox-tunnel.service" >"$unit_file"
systemctl --user daemon-reload
property() { systemctl --user show -p "$1" --value "$unit"; }
ended() { [[ $(property ActiveState) == inactive || $(property ActiveState) == failed ]]; }
begin() {
    rm -f "$out"
    systemctl --user reset-failed "$unit" 2>/dev/null
    systemctl --user start "$unit"
    soon line "$out" done
}
from_here() {
    echo "tcp $1" >"$work/row"
    python3 "$work/shown/look.py" "$work/row" >"$work/result"
    line "$work/result" "tcp $1 reached"
}
# bwrap and own-network have the path of the program among their arguments.
no_process() { [ -z "$(pgrep -f "$work/shown/")" ] && [ -z "$(pgrep -f -- "--tcp-ports 127.0.0.1/$metrics ")" ]; }
# The process of the unit itself that has this name.
child_named() { pgrep -P "$(property MainPID)" "$1" | head -n 1; }

echo 'From inside, as a unit:'
check 'the program runs' begin
for row in "${inside[@]}"; do check "$row reached" line "$out" "$row reached"; done
for row in "${outside[@]}"; do check "$row not reached" line "$out" "$row not reached"; done
for row in "${refused[@]}"; do
    check "$row refused" line "$out" "$row refused"
    line "$out" "$row refused" || grep -F "$row " "$out"
done
check 'no datagram came out by the name of the interface' not grep '^got named' "$work/ready"
check 'no capability' line "$out" 'capabilities 0 0'
check 'no open file but its input and output' line "$out" 'open files [0, 1, 2]'
grep '^extra file' "$out"
# Allowed are the shown paths, the folders on the way to them and the files that own-network makes.
only_shown() {
    local path place found=0
    while read -r _ path; do
        for place in "$work/shown" "$work/single" /nix/store \
            /etc/hosts /etc/resolv.conf /etc/ssl/certs/ca-certificates.crt; do
            [[ $place/ != "$path"/* ]] || continue 2
        done
        echo "  seen: $path"
        found=1
    done < <(grep '^path ' "$out")
    return "$found"
}
check 'no path of the device but the shown ones' only_shown
echo 'Into it:'
check 'the metrics port reached from this device' from_here "127.0.0.1:$metrics"
check "the metrics port not reached at $own" not from_here "$own:$metrics"
check 'another port of the program not reached' not from_here "127.0.0.1:$inner"
echo 'Its end:'
systemctl --user stop "$unit"
check 'the program was asked to end' line "$out" asked
check 'the unit ended well' [ "$(property Result)" = success ]
check 'no process is left' no_process
check 'the run-time folder is gone' [ ! -e "$XDG_RUNTIME_DIR/strongbox-own-network-test" ]

for victim in pasta bwrap; do
    begin
    number=$(child_named "$victim")
    # On x86 pasta goes on as passt.avx2.
    [ -n "$number" ] || [ "$victim" != pasta ] || number=$(child_named passt)
    check "$victim is there" [ -n "$number" ]
    [ -z "$number" ] || kill -KILL "$number"
    check "$victim is killed: the unit ends" soon ended
    check "$victim is killed: that is an error" [ "$(property Result)" != success ]
    check "$victim is killed: no process is left" soon no_process
done
check 'it starts again' begin
systemctl --user stop "$unit"

# Without systemd, which would end what is left.
echo 'own-network is killed:'
"$tunnel/own-network" --port "$one" --metrics "127.0.0.1:$metrics" --show "$work/shown" -- \
    "$work/shown/look.py" "$work/shown/rows" "$metrics" >"$work/alone" &
alone=$!
check 'the program runs' soon line "$work/alone" done
kill -KILL "$alone"
wait "$alone" 2>/dev/null
check 'no process is left' soon no_process
"$tunnel/own-network" --port "$one" -- /usr/bin/bash -c 'exit 7'
check 'the exit code of a program comes out' [ $? -eq 7 ]
if [ $failed -gt 0 ]; then journalctl --user -u "$unit" -n 40 --no-pager; fi

# A network that comes after the start and then changes. The network here is a made-up one with
# nothing but its loopback interface, and Cloudflare's edge is a server in it.

echo 'A network that comes later:'
cat >"$work/later.sh" <<SH
ip link set lo up
python3 "$work/serve.py" 127.0.0.1:$one >"$work/later-ready" &
server=\$!
until [ -s "$work/later-ready" ]; do sleep 0.1; done
"$tunnel/own-network" --port $one -- "$work/shown/later.py" >"$work/later" &
tunnel=\$!
until grep -qx started "$work/later" || ! kill -0 \$tunnel; do sleep 0.1; done
for address in 198.41.192.7 198.41.200.13; do
    ip tuntap add dev "net\${address##*.}" mode tap
    ip address add \$address/24 dev "net\${address##*.}"
    ip address add 1.1.1.1/32 dev "net\${address##*.}"
    ip address add 8.8.8.8/32 dev "net\${address##*.}"
    ip link set "net\${address##*.}" up
    python3 "$work/serve.py" \$address:7844 1.1.1.1:53 8.8.8.8:53 >>"$work/later-edge" &
    edge=\$!
    for _ in \$(seq 900); do ! grep -qxF \$address "$work/later" || break; sleep 0.1; done
    ip link delete "net\${address##*.}"
    kill \$edge
done
kill \$tunnel
wait \$tunnel
kill \$server
SH
cat >"$work/shown/later.py" <<PY
#!/usr/bin/python3
import socket, time
def reached(*where):
    try:
        with socket.create_connection(where, 1) as client:
            return client.recv(100) == b"made-up"
    except OSError:
        return False
def say(text):
    print(text, flush=True)
def named(kind, *where, talk=False):
    with socket.socket(socket.AF_INET, kind) as client:
        client.settimeout(1)
        client.setsockopt(socket.SOL_SOCKET, 25, b"own0")
        try:
            client.connect(where)
            if kind == socket.SOCK_DGRAM or talk:
                client.send(b"named")
            answer = client.recv(100)
            return "reached" if answer == b"made-up" else f"not reached: {answer}"
        except PermissionError:
            return "refused"
        except OSError as error:
            return f"not reached: {type(error).__name__}"
if reached("127.0.0.1", $one):
    say("port")
if not reached("198.41.192.7", 7844):
    say("before")
say("started")
for address in ("198.41.192.7", "198.41.200.13"):
    while not (reached(address, 7844) and reached("1.1.1.1", 53)) or reached("8.8.8.8", 53):
        time.sleep(0.1)
    for place in ("1.1.1.1", 53), ("8.8.8.8", 53), (address, 7844):
        say(f"{address}: {place[0]} over TCP {named(socket.SOCK_STREAM, *place)}")
        say(f"{address}: {place[0]} over UDP {named(socket.SOCK_DGRAM, *place)}")
    for talk in True, False:
        found = [named(socket.SOCK_STREAM, address, 7844, talk=talk) for _ in range(300)]
        say(f"measured talk={talk} { {one: found.count(one) for one in set(found)} }")
    say(address)
while True:
    time.sleep(1)
PY
chmod 755 "$work/shown/later.py"
unshare --user --map-root-user --net bash "$work/later.sh"
check 'without a network the program starts and reaches its port' line "$work/later" port
check 'and the edge not' line "$work/later" before
check 'it reaches the edge and the resolver, and no other address, once there is a network' line "$work/later" 198.41.192.7
check 'and after a change of the network' line "$work/later" 198.41.200.13
for address in 198.41.192.7 198.41.200.13; do
    for protocol in TCP UDP; do
        for allowed in 1.1.1.1 "$address"; do
            check "$allowed over $protocol by the name of the interface reached" line "$work/later" "$address: $allowed over $protocol reached"
        done
        check "8.8.8.8 over $protocol by the name of the interface refused" line "$work/later" "$address: 8.8.8.8 over $protocol refused"
    done
done
check 'the receiver tells of the allowed datagrams' line "$work/later-edge" 'got named 1.1.1.1:53'
check 'and got no other' not line "$work/later-edge" 'got named 8.8.8.8:53'
cat "$work/later"

echo 'cloudflared:'
"$tunnel/own-network" --port "$one" -- "$programs/cloudflared" --version
check 'cloudflared runs in there' [ $? -eq 0 ]

echo "  $passed passed, $failed failed"
[ "$failed" -eq 0 ]
