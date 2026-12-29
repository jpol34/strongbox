#!/usr/bin/env bash
# Runs own-network under no_new_privs, as its unit does: what the program finds in there, how it
# ends, and what stops it from starting. pasta is a stand-in, and so is bwrap where it is not
# installed; both have the rights of the real ones and no more. own-network-real.sh runs the real ones.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1
own_network=$here/../../deploy/lapis/tunnel/own-network

if ! unshare --user --map-root-user --net --mount ip tuntap add dev own0 mode tap 2>/dev/null; then
    echo '  not ok: this machine lets nobody make namespaces (sysctl kernel.apparmor_restrict_unprivileged_userns)'
    exit 1
fi

# Files that this shell got from its own caller would go on to the program. The unit has none.
for number in $(ls "/proc/$$/fd"); do
    case $number in 0 | 1 | 2 | 255) ;; *) eval "exec $number>&-" ;; esac
done

work=$(mktemp -d) || exit 1
listener=''
clean_up() {
    [ -z "$listener" ] || kill "$listener" 2>/dev/null
    rm -rf "${work:?}"
}
trap clean_up EXIT
mkdir "$work/tools" "$work/shown" "$work/run" "$work/hidden"
real_path=$PATH
stand_in() { cp "$here/$1-stand-in.py" "$work/tools/$1" && chmod +x "$work/tools/$1"; }
stand_in pasta
PATH=$PATH:/usr/sbin:/sbin command -v bwrap >/dev/null || stand_in bwrap
export PATH=$work/tools:$PATH RUNTIME_DIRECTORY=$work/run PASTA_LOG=$work/pasta-arguments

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
line() { grep -qxF -- "$2" "$1" 2>/dev/null; }
soon() {
    for _ in $(seq 200); do
        if "$@"; then return 0; fi
        sleep 0.05
    done
    return 1
}
empty_run() { [ -z "$(ls -A "$work/run")" ]; }
# Every process of a run has a path below $work in its arguments: bwrap, pasta, own-network
# itself and the program.
nothing_runs() { ! pgrep -f "$work/(tools|shown|run)/" >/dev/null; }
run=(setpriv --no-new-privs "$own_network")

# What the program finds.

python3 - "$work/hidden/socket" <<'PY' &
import socket, sys, time
unix = socket.socket(socket.AF_UNIX)
unix.bind(sys.argv[1])
unix.listen()
time.sleep(600)
PY
listener=$!
soon [ -S "$work/hidden/socket" ]
cat >"$work/look" <<'PY'
#!/usr/bin/python3
import os
# What it was started with. ctypes opens a file of its own, so it is loaded after this.
def is_open(number):
    try:
        os.fstat(number)
        return True
    except OSError:
        return False
print("open files", [number for number in range(1000) if is_open(number)])
import ctypes, socket, subprocess, sys
socket_file, folder, file = sys.argv[1:4]
print("root", " ".join(sorted(os.listdir("/"))))
print("arguments", sys.argv[1:])
print("stdin", len(sys.stdin.read()))
print("place", os.getcwd(), "user", os.getuid(), "first", os.getpid() == 1)
print("resolvers", open("/etc/resolv.conf").read().split())
print("localhost", socket.gethostbyname("localhost"))
try:
    socket.socket(socket.AF_UNIX).connect(socket_file)
    print("socket file reached")
except OSError as error:
    print("socket file", type(error).__name__)
print("reads", open(file).read().strip(), open(folder + "/file").read().strip())
def tries(what, action):
    try:
        action()
        print("can", what)
    except OSError:
        print("cannot", what)
def write(path):
    os.close(os.open(path, os.O_WRONLY | os.O_APPEND))
for name, path in ("a shown file", file), ("a file in a shown folder", folder + "/file"), \
        ("itself", sys.argv[0]), ("/etc/hosts", "/etc/hosts"), ("/etc/resolv.conf", "/etc/resolv.conf"):
    tries("write " + name, lambda: write(path))
    tries("replace " + name, lambda: os.rename(path, path + ".old"))
    tries("remove " + name, lambda: os.unlink(path))
    tries("change the mode of " + name, lambda: os.chmod(path, 0o777))
for name, path in ("a shown folder", folder), ("a folder below a shown one", folder + "/below"), \
        ("the folder of a shown file", os.path.dirname(file)), ("/", ""), ("/etc", "/etc"), ("/usr", "/usr"):
    tries("create in " + name, lambda: os.close(os.open(path + "/made", os.O_CREAT | os.O_WRONLY)))
    tries("link in " + name, lambda: os.symlink("/etc/passwd", path + "/link"))
    tries("make a folder in " + name, lambda: os.mkdir(path + "/new"))
for address in sys.argv[4:]:
    route = subprocess.run(["ip", "route", "get", address], capture_output=True)
    print("way to", address, route.returncode == 0)
for command in (["ip", "route", "add", "default", "via", "192.0.2.1"], ["ip", "link", "set", "own0", "down"],
                ["mount", "-t", "tmpfs", "x", "/usr"], ["mount", "-o", "remount,bind,rw", folder],
                ["unshare", "--user", "true"], ["unshare", "--user", "--map-root-user", "--mount", "true"],
                ["chroot", "/", "true"]):
    print("may", " ".join(command[:3]), subprocess.run(command, capture_output=True).returncode == 0)
libc = ctypes.CDLL(None)
header, data = (ctypes.c_uint32 * 2)(0x20080522, 0), (ctypes.c_uint32 * 6)()
libc.capget(header, data)
print("capabilities", sum(data), sum(libc.prctl(23, number, 0, 0, 0) for number in range(41)))
print("no new rights", libc.prctl(39, 0, 0, 0, 0))
print("error text", file=sys.stderr)
sys.exit(7)
PY
chmod +x "$work/look"
mkdir "$work/shown/below"
echo in-folder >"$work/shown/file"
echo alone >"$work/single"
own=$(ip -4 -o address show scope global | awk '{ sub("/.*", "", $4); print $4; exit }')
"${run[@]}" --port 20771 --port 20772 --metrics 127.0.0.1:20661 --show "$work/shown" --show "$work/single" -- \
    "$work/look" "$work/hidden/socket" "$work/shown" "$work/single" \
    198.41.192.7 198.41.219.10 1.1.1.1 1.0.0.1 "${own:-10.0.0.2}" 10.0.0.1 172.16.0.1 192.168.1.1 169.254.169.254 \
    100.64.0.1 203.0.113.1 8.8.8.8 162.159.1.1 2606:4700:a0::1 </dev/zero >"$work/out" 2>"$work/error"
code=$?
check "the exit code of the program comes out" [ "$code" -eq 7 ]
[ "$code" -eq 7 ] || cat "$work/error"
check "its output comes out" line "$work/out" 'stdin 0'
check "its errors come out" line "$work/error" 'error text'
check "its arguments go in" has "$work/out" "arguments ['$work/hidden/socket', '$work/shown'"
check "it sees no folder of the device but these" not grep -qE '^root .*\b(home|root|run|var|proc|sys|dev|mnt)\b' "$work/out"
check "it starts in / and is no first process" line "$work/out" 'place / user 0 first False'
check "it gets no other open file" line "$work/out" 'open files [0, 1, 2]'
check "a socket file of another service is out of reach" line "$work/out" 'socket file FileNotFoundError'
check "it reads what is shown" line "$work/out" 'reads alone in-folder'
check "it can write, create and link nowhere" not grep '^can ' "$work/out"
check "and each of these was tried" [ "$(grep -c '^cannot ' "$work/out")" -eq 38 ]
check "what is shown is as it was" [ "$(cat "$work/single" "$work/shown/file"; ls "$work/shown")" = $'alone\nin-folder\nbelow\nfile' ]
check "the resolvers are public" line "$work/out" "resolvers ['nameserver', '1.1.1.1', 'nameserver', '1.0.0.1']"
check "localhost has its address" line "$work/out" 'localhost 127.0.0.1'
for address in 198.41.192.7 198.41.219.10 1.1.1.1 1.0.0.1; do
    check "there is a way to $address" line "$work/out" "way to $address True"
done
for address in "${own:-10.0.0.2}" 10.0.0.1 172.16.0.1 192.168.1.1 169.254.169.254 100.64.0.1 203.0.113.1 8.8.8.8 162.159.1.1 2606:4700:a0::1; do
    check "there is no way to $address" line "$work/out" "way to $address False"
done
check "it has no capability" line "$work/out" 'capabilities 0 0'
check "it gets none back" line "$work/out" 'no new rights 1'
check "it can change nothing and make no namespace" not grep '^may .*True' "$work/out"
check "and each of these was tried" [ "$(grep -c '^may .*False' "$work/out")" -eq 7 ]
check "nothing is left behind" empty_run
check "no process is left" soon nothing_runs
check "pasta gets the two ports" grep -qzP -- '--tcp-ns\n20771,20772\n' "$PASTA_LOG"
check "pasta opens the metrics port on this device only" grep -qzP -- '--tcp-ports\n127.0.0.1/20661\n' "$PASTA_LOG"
for option in --udp-ports --udp-ns; do
    check "pasta gets none for $option" grep -qzP -- "$option\nnone\n" "$PASTA_LOG"
done
for option in --no-map-gw --ipv4-only --no-icmp; do
    check "pasta gets $option" line "$PASTA_LOG" "$option"
done
# What leaves when the program names the interface itself. pasta's stand-in notes each packet that it
# gets, because the sender of a datagram learns nothing.
cat >"$work/leave" <<'PY'
#!/usr/bin/python3
import socket, struct, subprocess, sys, time
index = socket.if_nametoindex("own0")
# The kernel gives own0 an IPv6 address of its own, which can be used a moment later.
for _ in range(100):
    found = subprocess.run(["ip", "-6", "-o", "address", "show", "dev", "own0"], capture_output=True, text=True).stdout
    if not found or "tentative" not in found:
        break
    time.sleep(0.1)
print("IPv6", "ready" if found else "absent")
def attempt(way, kind, address):
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    where = (address, 9, 0, index if address.startswith(("fe80", "ff")) else 0) if family == socket.AF_INET6 else (address, 9)
    extra = []
    with socket.socket(family, socket.SOCK_STREAM if kind == "tcp" else socket.SOCK_DGRAM) as client:
        client.setblocking(False)
        client.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        if way == "device":
            client.setsockopt(socket.SOL_SOCKET, 25, b"own0")
        elif way == "unicast" and family == socket.AF_INET:
            client.setsockopt(socket.IPPROTO_IP, 50, struct.pack("!I", index))
        elif way == "unicast":
            client.setsockopt(socket.IPPROTO_IPV6, 76, struct.pack("!I", index))
        elif way == "message":
            extra = [(socket.IPPROTO_IP, 8, struct.pack("=i4s4s", index, bytes(4), bytes(4)))]
        elif way == "multicast":
            client.setsockopt(socket.IPPROTO_IP, 32, struct.pack("=4s4si", bytes(4), bytes(4), index))
        elif way == "source":
            client.bind(("192.0.2.2", 0))
        if kind == "tcp":
            try:
                client.connect(where)
            except BlockingIOError:
                pass
        else:
            client.sendmsg([b"x"], extra, 0, where)
for address in sys.argv[1:]:
    for way, kind in ("plain", "tcp"), ("plain", "udp"), ("device", "tcp"), ("device", "udp"), ("unicast", "udp"), \
            ("message", "udp"), ("multicast", "udp"), ("source", "tcp"), ("source", "udp"):
        if ":" in address and way in ("message", "multicast", "source"):
            continue
        try:
            attempt(way, kind, address)
            print(address, way, kind, "sent")
        except OSError as error:
            print(address, way, kind, error.strerror)
for name, arguments in ("raw", (socket.AF_INET, socket.SOCK_RAW, 255)), ("packet", (socket.AF_PACKET, socket.SOCK_RAW, 768)):
    try:
        socket.socket(*arguments).close()
        print("socket", name, "made")
    except OSError:
        print("socket", name, "refused")
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
    try:
        client.setsockopt(socket.IPPROTO_IP, 17, bytes(168))
        print("a policy of its own is taken")
    except OSError as error:
        print("a policy of its own:", error.strerror)
# lo stays usable.
with socket.create_server(("127.0.0.1", 0)) as server:
    socket.create_connection(server.getsockname()[:2], 5).close()
    print("lo works")
PY
chmod +x "$work/leave"
allowed=(198.41.192.7 198.41.219.10 1.1.1.1 1.0.0.1)
refused=("${own:-10.0.0.2}" 10.0.0.1 172.16.0.1 192.168.1.1 169.254.169.254 100.64.0.1 203.0.113.1 8.8.8.8 162.159.1.1
    192.0.2.1 192.0.2.3 198.41.224.1 224.0.0.251 239.255.255.250 255.255.255.255 fe80::1 ff02::fb 2606:4700:a0::1)
: >"$work/frames"
PASTA_FRAMES=$work/frames "${run[@]}" --port 20771 -- "$work/leave" "${allowed[@]}" "${refused[@]}" 127.0.0.1 >"$work/out" 2>&1
check "the program that names the interface ran to its end" line "$work/out" 'lo works'
for address in "${allowed[@]}"; do
    for way in 'plain tcp' 'plain udp' 'device tcp' 'device udp' 'unicast udp'; do
        check "$address, $way: it is sent" line "$work/out" "$address $way sent"
    done
    for number in 6 17; do check "$address: protocol $number leaves" soon line "$work/frames" "$number $address 9"; done
done
for address in "${refused[@]}"; do
    case $address in
        224.* | 239.*) ways=('device tcp' 'device udp' 'message udp' 'multicast udp' 'source udp') ;;
        # Without a route IPv6 refuses an address even when the interface is named.
        2606:*) ways=() ;;
        *:*) if has "$work/out" 'IPv6 ready'; then ways=('device udp' 'unicast udp'); else ways=(); fi ;;
        *) ways=('device tcp' 'device udp' 'unicast udp' 'message udp') ;;
    esac
    for way in ${ways[@]+"${ways[@]}"}; do
        check "$address, $way: it is refused" line "$work/out" "$address $way Operation not permitted"
    done
    check "$address: it was tried" line <(cut -d ' ' -f 1-3 "$work/out") "$address device udp"
    check "$address: nothing is sent" not grep -q "^$address .* sent$" "$work/out"
    check "$address: nothing leaves" not grep -qF " $address " "$work/frames"
done
check "127.0.0.1 with the interface named is refused" line "$work/out" '127.0.0.1 device udp Operation not permitted'
only_allowed() { ! grep -vE '^(6|17) (198\.41\.192\.7|198\.41\.219\.10|1\.1\.1\.1|1\.0\.0\.1) 9$' "$work/frames"; }
check "nothing else leaves" only_allowed
for name in raw packet; do check "it makes no $name socket" line "$work/out" "socket $name refused"; done
check "it can give a socket no policy of its own" line "$work/out" 'a policy of its own: Operation not permitted'

printf '#!/usr/bin/env bash\nexit 0\n' >"$work/look-well"
chmod +x "$work/look-well"
"${run[@]}" --port 20771 -- "$work/look-well" >"$work/out" 2>&1
check "a good end comes out, and nothing is said" [ "$?$(cat "$work/out")" = 0 ]

# How it ends.

cat >"$work/shown/stay" <<'SH'
#!/usr/bin/env bash
trap 'sleep "$1"; echo asked; exit 5' TERM
echo started
while :; do sleep 0.05; done
SH
chmod +x "$work/shown/stay"
begin() {
    "${run[@]}" --port 20771 --show "$work/shown" -- "$work/shown/stay" "$1" >"$work/out" 2>&1 &
    outer=$!
    soon line "$work/out" started
}
child_named() { pgrep -P "$outer" -f "$work/tools/$1|(^|/)$1 "; }
for signal in TERM HUP; do
    begin 0.5
    check "$signal: nothing stays in the run-time folder while it runs" empty_run
    kill -"$signal" "$outer"
    wait "$outer"
    code=$?
    check "$signal: the program is asked to end and gets its time" line "$work/out" asked
    check "$signal: its exit code comes out" [ "$code" -eq 5 ]
    check "$signal: nothing is left behind" empty_run
    check "$signal: no process is left" soon nothing_runs
done

for victim in pasta bwrap; do
    begin 60
    kill -KILL "$(child_named "$victim")"
    wait "$outer"
    code=$?
    check "$victim is killed: that is an error" [ "$code" -eq 137 ]
    check "$victim is killed: no process is left, though the program would not end" soon nothing_runs
    check "$victim is killed: nothing is left behind" empty_run
    [ "$victim" != pasta ] || check "pasta is killed: that is said" line "$work/out" 'own-network: pasta ended by itself, so the program was killed'
done
begin 60
kill -TERM "$(child_named pasta)"
wait "$outer"
check "pasta ends well by itself: that is an error" [ $? -eq 137 ]
check "pasta ends well by itself: no process is left" soon nothing_runs

begin 60
kill -KILL "$outer"
wait "$outer" 2>/dev/null
check "own-network is killed: no process is left, though the program would not end" soon nothing_runs
check "own-network is killed: nothing is left behind" empty_run

printf '#!/usr/bin/env bash\nkill -KILL $$\n' >"$work/shown/crash"
chmod +x "$work/shown/crash"
"${run[@]}" --port 20771 -- "$work/shown/crash" >"$work/out" 2>&1
check "the program is killed: that is an error" [ $? -eq 137 ]
check "the program is killed: pasta gets no blame" not has "$work/out" own-network

# The end of one of them while the program is still held back: pasta takes its time here.

cat >"$work/tools/slow" <<SH
#!/usr/bin/env bash
echo \$\$ >"$work/slow"
exec sleep 60 "$work/tools/"
SH
sed -i 's/^exec .*/exec -a "'"${work//\//\\/}"'\/tools\/pasta" sleep 60/' "$work/tools/slow"
mv "$work/tools/pasta" "$work/pasta"
mv "$work/tools/slow" "$work/tools/pasta"
chmod +x "$work/tools/pasta"
for case in 'TERM own-network' 'KILL own-network' 'KILL bwrap' 'KILL pasta'; do
    read -r signal victim <<<"$case"
    rm -f "$work/slow"
    "${run[@]}" --port 20771 --show "$work/shown" -- "$work/shown/stay" 0 >"$work/out" 2>&1 &
    outer=$!
    soon [ -s "$work/slow" ]
    if [ "$victim" = own-network ]; then number=$outer; else number=$(child_named "$victim"); fi
    kill -"$signal" "$number"
    # Only pasta can tell that bwrap is gone, so this one ends when pasta does.
    [ "$case" != 'KILL bwrap' ] || kill "$(cat "$work/slow")"
    wait "$outer" 2>/dev/null
    check "$case before the start: that is an error" [ $? -ne 0 ]
    if [ "$case" = 'KILL own-network' ]; then
        check "$case before the start: the held sandbox goes without help of pasta" soon not pgrep -f "$work/tools/bwrap|(^|/)bwrap .*$work/shown/"
        kill "$(cat "$work/slow")"
    fi
    check "$case before the start: no process is left" soon nothing_runs
    check "$case before the start: the program did not start" not has "$work/out" started
    [ "$case" = 'KILL own-network' ] || check "$case before the start: nothing is left behind" empty_run
    rm -rf "$work/run"/*
done
mv "$work/pasta" "$work/tools/pasta"

# What stops it from starting.

refuses() {
    local text=$1 name=$2
    shift 2
    # A program that starts after all would stay.
    timeout -k 5 20 "${run[@]}" "$@" >"$work/out" 2>&1
    check "$name: it ends with an error" [ $? -ne 0 ]
    check "$name: the reason is named" grep -q "^own-network: .*$text" "$work/out"
    check "$name: in one line" [ "$(grep -c '^own-network: ' "$work/out")" -eq 1 ]
    check "$name: the program does not start" not line "$work/out" started
    check "$name: nothing is left behind" empty_run
    check "$name: no process is left" soon nothing_runs
}
stay=(--show "$work/shown" -- "$work/shown/stay" 0)
refuses 'no port is named' 'no port' "${stay[@]}"
for port in '' 0 65536 1-9000 all 20771,20772; do
    refuses 'needs a port number' "the port '$port'" --port "$port" "${stay[@]}"
done
for address in 0.0.0.0:20661 20661 127.0.0.1:0x5; do
    refuses 'needs 127.0.0.1' "the metrics address $address" --port 20771 --metrics "$address" "${stay[@]}"
done
refuses 'is not there to be shown' 'a path that is not there' --port 20771 --show "$work/nothing" "${stay[@]}"
refuses 'is not a program' 'no such program' --port 20771 -- "$work/nothing"
refuses 'usage' 'an unknown option' --ports 20771 "${stay[@]}"

# A folder with every tool that own-network needs but one.
mkdir "$work/few"
for tool in bwrap pasta nsenter ip pkill; do
    for other in bash env readlink cat; do ln -sf "$(command -v $other)" "$work/few/"; done
    rm -f "$work/few/"{bwrap,pasta,nsenter,ip,pkill}
    for other in bwrap pasta nsenter ip pkill; do
        [ "$other" = "$tool" ] || printf '#!/bin/sh\nexit 1\n' >"$work/few/$other"
    done
    chmod +x "$work/few/"{bwrap,pasta,nsenter,ip,pkill} 2>/dev/null
    # own-network adds the folders of the system to PATH, so this looks at a copy that does not.
    sed 's|^export LC_ALL=C PATH=.*|export LC_ALL=C|' "$own_network" >"$work/copy"
    PATH=$work/few bash "$work/copy" --port 20771 "${stay[@]}" >"$work/out" 2>&1
    check "no $tool: that is said" line "$work/out" "own-network: $tool is missing on this device"
done

# broken <tool> <name of the case> <reason> <line of sh>...: a tool that fails.
broken() {
    local tool=$1 name=$2 text=$3
    [ ! -e "$work/tools/$tool" ] || mv "$work/tools/$tool" "$work/kept"
    { echo '#!/bin/bash'; printf '%s\n' "${@:4}"; } >"$work/tools/$tool"
    chmod +x "$work/tools/$tool"
    refuses "$text" "$name" --port 20771 "${stay[@]}"
    rm "$work/tools/$tool"
    [ ! -e "$work/kept" ] || mv "$work/kept" "$work/tools/$tool"
}
real() { PATH=$real_path:/usr/sbin:/sbin command -v "$1"; }
broken pasta 'pasta fails' 'pasta cannot make a network of its own (code 1)' 'echo "Failed to open() /dev/net/tun" >&2' 'exit 1'
check "pasta fails: its own message is there" has "$work/out" '/dev/net/tun'
broken pasta 'pasta ends well too early' 'pasta cannot make a network of its own (code 0)' 'exit 0'
broken bwrap 'bwrap fails' 'bwrap cannot make a file tree of its own (code 1)' 'echo "bwrap: No permissions" >&2' 'exit 1'
check "bwrap fails: its own message is there" has "$work/out" 'bwrap: No permissions'
broken nsenter 'nsenter fails' 'nsenter cannot join' 'exit 1'
broken ip 'no address' 'the network cannot be set up' '[ "$2 $5" != "add own0" ] || exit 1' "exec $(real ip) \"\$@\""
broken ip 'no route' 'the routes cannot be set' '[ "$1" != route ] || exit 1' "exec $(real ip) \"\$@\""
broken ip 'no filter' 'the filter for addresses cannot be set' '[ "$1 $3" != "xfrm add" ] || exit 1' "exec $(real ip) \"\$@\""
broken ip 'no filter that lets through' 'the filter for addresses cannot be set' '[[ $* != "xfrm policy add"*allow* ]] || exit 1' "exec $(real ip) \"\$@\""
broken ip 'a filter that is not there' 'the filter for addresses is not there' '[[ $* != "xfrm policy add"*block* ]] || exit 0' "exec $(real ip) \"\$@\""
# The network of the program is ready, and bwrap's outer process is gone.
broken nsenter 'bwrap is killed at the last step' 'bwrap ended before the program was started' \
    "$(real nsenter) \"\$@\" || exit" 'pkill -KILL --parent "$PPID" -x bwrap'

# bwrap itself fails when a path cannot be shown, after it has reported.
mkdir "$work/shown/closed"
echo x >"$work/shown/closed/file"
if [ ! -e "$work/tools/bwrap" ]; then
    echo '  the real bwrap is used'
else
    sed 's/^    if option == "--symlink":/    if "single" in name: die("made-up failure")\n&/' "$here/bwrap-stand-in.py" >"$work/tools/bwrap"
    refuses 'bwrap cannot make a file tree' 'bwrap fails late' --port 20771 --show "$work/single" "${stay[@]}"
fi

echo "  $passed passed, $failed failed"
[ "$failed" -eq 0 ]
