#!/usr/bin/python3
# Stands in for pasta (passt 2026_07_16) that joins namespaces by path: the same rights at the same
# steps and a device of the same kind. Nothing is passed on. PASTA_LOG names a file for the arguments.
# PASTA_FRAMES names one for what the device gets, a line "<protocol> <address> <port>" for each
# packet; ARP is answered for every address, as pasta does.
import ctypes, fcntl, os, platform, select, signal, socket, struct, sys

libc = ctypes.CDLL(None, use_errno=True)

def die(text):
    print(text, file=sys.stderr, flush=True)
    os._exit(1)

def must(result, what):
    if result == -1:
        die(f"{what}: {os.strerror(ctypes.get_errno())}")

def keep(*numbers):
    mask = sum(1 << number for number in numbers)
    must(libc.syscall({"x86_64": 126, "aarch64": 91}[platform.machine()], (ctypes.c_uint32 * 2)(0x20080522, 0),
                      (ctypes.c_uint32 * 6)(mask, mask)), "Couldn't drop capabilities")

arguments = sys.argv[1:]
if "PASTA_LOG" in os.environ:
    with open(os.environ["PASTA_LOG"], "w") as log:
        log.write("\n".join(arguments) + "\n")
os.closerange(3, 1000)
frames = open(os.environ["PASTA_FRAMES"], "a", buffering=1) if "PASTA_FRAMES" in os.environ else None
alone = {"--foreground", "--quiet", "--ipv4-only", "--no-map-gw", "--no-dhcp", "--no-icmp", "--host-lo-to-ns-lo"}
valued = {"--address", "--gateway", "--dns", "--search", "--ns-ifname", "--tcp-ports", "--udp-ports", "--udp-ns",
          "--tcp-ns", "--pid", "--userns", "--netns"}
value = {}
while arguments:
    option = arguments.pop(0)
    if option in valued:
        value[option] = arguments.pop(0)
    elif option not in alone:
        die(f"unexpected argument {option}")

signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
must(libc.prctl(38, 1, 0, 0, 0), "no_new_privs")
pid_file = os.open(value["--pid"], os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
user = os.open(value["--userns"], os.O_RDONLY)
must(libc.setns(user, 0x10000000), "Couldn't enter user namespace")
keep(10, 12, 19, 21)
try:
    network = os.open(value["--netns"], os.O_RDONLY)
except OSError as error:
    die(f"Couldn't open network namespace: {error.strerror}")
must(libc.setns(network, 0x40000000), "Couldn't switch to pasta namespaces")
tap = os.open("/dev/net/tun", os.O_RDWR)
# TUNSETIFF with IFF_TAP | IFF_NO_PI. The device is gone when this process is.
fcntl.ioctl(tap, 0x400454CA, struct.pack("16sH22x", value["--ns-ifname"].encode(), 0x1002))
if os.system("ip link set lo up"):
    die("Couldn't bring up loopback interface in namespace")
keep(10, 21)
os.write(pid_file, f"{os.getpid()}\n".encode())
os.close(pid_file)
own_mac = b"\x02\0\0\0\0\1"
while os.path.exists(value["--netns"]):
    if not select.select([tap], [], [], 1)[0]:
        continue
    try:
        frame = os.read(tap, 65535)
    except OSError:
        continue
    kind, packet = frame[12:14], frame[14:]
    if kind == b"\x08\x06" and packet[6:8] == b"\0\1" and packet[24:28] != socket.inet_aton(value["--address"].split("/")[0]):
        os.write(tap, frame[6:12] + own_mac + kind + packet[:6] + b"\0\2" + own_mac + packet[24:28] + packet[8:18])
    elif kind == b"\x08\0" and frames:
        rest = packet[(packet[0] & 15) * 4:]
        port = struct.unpack("!H", rest[2:4])[0] if packet[9] in (6, 17) else 0
        print(packet[9], socket.inet_ntoa(packet[16:20]), port, file=frames)
    elif kind == b"\x86\xdd" and frames:
        port = struct.unpack("!H", packet[42:44])[0] if packet[6] in (6, 17) else 0
        print(packet[6], socket.inet_ntop(socket.AF_INET6, packet[24:40]), port, file=frames)
print("Namespace is gone, exiting", file=sys.stderr)
