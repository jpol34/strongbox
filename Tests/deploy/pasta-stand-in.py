#!/usr/bin/python3
# Stands in for pasta (passt 2026_07_16) that joins namespaces by path: the same rights at the same
# steps and a device of the same kind, with nobody at the other end of it. PASTA_LOG names a file
# for the arguments.
import ctypes, fcntl, os, platform, signal, struct, sys, time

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
while os.path.exists(value["--netns"]):
    time.sleep(1)
print("Namespace is gone, exiting", file=sys.stderr)
