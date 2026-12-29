#!/usr/bin/env bash
# Runs own-network with a stand-in for pasta that makes real namespaces: what the program finds in
# there, how it ends, and what stops it from starting. own-network-real.sh covers what pasta does.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1
own_network=$here/../../deploy/lapis/tunnel/own-network

if ! unshare --user --map-root-user --net --mount ip tuntap add dev own0 mode tap 2>/dev/null; then
    echo '  not ok: this machine lets nobody make namespaces (sysctl kernel.apparmor_restrict_unprivileged_userns)'
    exit 1
fi

work=$(mktemp -d) || exit 1
listener=''
clean_up() {
    [ -z "$listener" ] || kill "$listener" 2>/dev/null
    rm -rf "${work:?}"
}
trap clean_up EXIT
mkdir "$work/tools" "$work/shown" "$work/run" "$work/hidden"
cp "$here/pasta-stand-in.sh" "$work/tools/pasta"
chmod +x "$work/tools/pasta"
real_path=$PATH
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
line() { grep -qxF -- "$2" "$1"; }
soon() {
    for _ in $(seq 200); do
        if "$@"; then return 0; fi
        sleep 0.05
    done
    return 1
}
empty_run() { [ -z "$(ls -A "$work/run")" ]; }
running() { pgrep -f "$work/shown/$1" >/dev/null; }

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
cat >"$work/shown/look" <<'PY'
#!/usr/bin/python3
import ctypes, os, socket, subprocess, sys
print("root", " ".join(sorted(os.listdir("/"))))
print("arguments", sys.argv[1:])
print("stdin", len(sys.stdin.read()))
print("resolvers", open("/etc/resolv.conf").read().split())
print("localhost", socket.gethostbyname("localhost"))
try:
    socket.socket(socket.AF_UNIX).connect(sys.argv[1])
    print("socket file reached")
except OSError as error:
    print("socket file", type(error).__name__)
for address in sys.argv[2:]:
    route = subprocess.run(["ip", "route", "get", address], capture_output=True)
    print("way to", address, route.returncode == 0)
for command in (["ip", "route", "add", "default", "via", "192.0.2.1"], ["ip", "link", "set", "own0", "down"],
                ["mount", "-t", "tmpfs", "x", "/usr"], ["unshare", "--user", "true"], ["chroot", "/", "true"]):
    print("may", command[0], command[1], subprocess.run(command, capture_output=True).returncode == 0)
libc = ctypes.CDLL(None)
header, data = (ctypes.c_uint32 * 2)(0x20080522, 0), (ctypes.c_uint32 * 6)()
libc.capget(header, data)
print("capabilities", sum(data), sum(libc.prctl(23, number, 0, 0, 0) for number in range(41)))
print("error text", file=sys.stderr)
sys.exit(7)
PY
chmod +x "$work/shown/look"
own=$(ip -4 -o address show scope global | awk '{ sub("/.*", "", $4); print $4; exit }')
"$own_network" --port 20771 --port 20772 --metrics 127.0.0.1:20661 -- "$work/shown/look" "$work/hidden/socket" \
    198.41.192.7 198.41.219.10 1.1.1.1 1.0.0.1 "${own:-10.0.0.2}" 10.0.0.1 172.16.0.1 192.168.1.1 169.254.169.254 \
    100.64.0.1 203.0.113.1 8.8.8.8 162.159.1.1 2606:4700:a0::1 </dev/zero >"$work/out" 2>"$work/error"
code=$?
check "the exit code of the program comes out" [ "$code" -eq 7 ]
check "its output comes out" line "$work/out" 'stdin 0'
check "its errors come out" line "$work/error" 'error text'
check "its arguments go in" has "$work/out" "arguments ['$work/hidden/socket', '198.41.192.7'"
check "it sees no folder of the device but these" not grep -qE '^root .*\b(home|root|run|var|proc|sys|dev|mnt)\b' "$work/out"
check "a socket file of another service is out of reach" line "$work/out" 'socket file FileNotFoundError'
check "the resolvers are public" line "$work/out" "resolvers ['nameserver', '1.1.1.1', 'nameserver', '1.0.0.1']"
check "localhost has its address" line "$work/out" 'localhost 127.0.0.1'
for address in 198.41.192.7 198.41.219.10 1.1.1.1 1.0.0.1; do
    check "there is a way to $address" line "$work/out" "way to $address True"
done
for address in "${own:-10.0.0.2}" 10.0.0.1 172.16.0.1 192.168.1.1 169.254.169.254 100.64.0.1 203.0.113.1 8.8.8.8 162.159.1.1 2606:4700:a0::1; do
    check "there is no way to $address" line "$work/out" "way to $address False"
done
check "it has no capability and gets none back" line "$work/out" 'capabilities 0 0'
check "it can change nothing" not grep -q '^may .*True' "$work/out"
check "nothing is left behind" empty_run
check "pasta gets the two ports" grep -qzP -- '--tcp-ns\n20771,20772\n' "$PASTA_LOG"
check "pasta opens the metrics port on this device only" grep -qzP -- '--tcp-ports\n127.0.0.1/20661\n' "$PASTA_LOG"
for option in --udp-ports --udp-ns; do
    check "pasta gets none for $option" grep -qzP -- "$option\nnone\n" "$PASTA_LOG"
done
for option in --no-map-gw --ipv4-only --no-icmp; do
    check "pasta gets $option" line "$PASTA_LOG" "$option"
done

# How it ends. The program tells what happens to it in the folder that is shown.

cat >"$work/shown/stay" <<'SH'
#!/usr/bin/env bash
folder=${0%/*}
trap 'sleep "$1"; echo asked >"$folder/ended"; exit 5' TERM
echo hidden >"$folder/started"
while :; do sleep 0.05; done
SH
chmod +x "$work/shown/stay"
begin() {
    rm -f "$work/shown/started" "$work/shown/ended"
    "$own_network" --port 20771 --show "$work/shown" -- "$work/shown/stay" "$1" >"$work/out" 2>&1 &
    outer=$!
    soon [ -e "$work/shown/started" ]
}
for signal in TERM HUP; do
    begin 0.5
    kill -"$signal" "$outer"
    wait "$outer"
    code=$?
    check "$signal: the program is asked to end and gets its time" has "$work/shown/ended" asked
    check "$signal: its exit code comes out" [ "$code" -eq 5 ]
    check "$signal: nothing is left behind" empty_run
done

begin 0
pasta=$(pgrep -P "$outer")
kill -KILL "$pasta"
wait "$outer"
code=$?
check "pasta is killed: that is an error" [ "$code" -eq 137 ]
check "pasta is killed: the program is asked to end" soon has "$work/shown/ended" asked
check "pasta is killed: the program is gone" soon not running stay

begin 0
kill -KILL "$outer"
wait "$outer" 2>/dev/null
check "own-network is killed: the program is asked to end" soon has "$work/shown/ended" asked
check "own-network is killed: the program is gone" soon not running stay
rm -f "$work/run"/*/order "$work/run"/*/started
rmdir "$work/run"/*/view "$work/run"/*

printf '#!/usr/bin/env bash\nkill -KILL $$\n' >"$work/shown/crash"
chmod +x "$work/shown/crash"
"$own_network" --port 20771 -- "$work/shown/crash" >"$work/out" 2>&1
check "the program is killed: that is an error" [ $? -eq 137 ]

# What stops it from starting.

refuses() {
    local text=$1 name=$2
    shift 2
    rm -f "$work/shown/started"
    "$own_network" "$@" >"$work/out" 2>&1
    check "$name: it ends with an error" [ $? -ne 0 ]
    check "$name: the reason is named" grep -q "^own-network: .*$text" "$work/out"
    check "$name: the program does not start" [ ! -e "$work/shown/started" ]
    check "$name: nothing is left behind" empty_run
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

rm "$work/tools/pasta"
PATH=$real_path
if ! command -v pasta >/dev/null; then refuses 'pasta is missing' 'no pasta' --port 20771 "${stay[@]}"; fi
PATH=$work/tools:$real_path
printf '#!/usr/bin/env bash\necho "Failed to open() /dev/net/tun" >&2\nexit 1\n' >"$work/tools/pasta"
chmod +x "$work/tools/pasta"
refuses 'cannot make a network of its own (code 1)' 'pasta fails' --port 20771 "${stay[@]}"
check "pasta fails: its own message is there" has "$work/out" '/dev/net/tun'
cp "$here/pasta-stand-in.sh" "$work/tools/pasta"
for tool in ip mount chroot setpriv; do
    # The stand-in for pasta needs ip and mount itself, before the program's half does.
    case $tool in
        ip) printf '#!/bin/sh\n[ "$1" != route ] || exit 1\nexec %s "$@"\n' "$(PATH=$real_path command -v ip)" ;;
        mount) printf '#!/bin/sh\nexit 1\n' ;;
        *) continue ;;
    esac >"$work/tools/$tool"
    chmod +x "$work/tools/$tool"
    refuses 'cannot be' "$tool fails inside" --port 20771 "${stay[@]}"
    rm "$work/tools/$tool"
done

echo "  $passed passed, $failed failed"
[ "$failed" -eq 0 ]
