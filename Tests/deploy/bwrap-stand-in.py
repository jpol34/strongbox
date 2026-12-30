#!/usr/bin/python3
# Stands in for bubblewrap 0.13.1 where it is not installed. It knows only the options that
# own-network gives and does what bubblewrap's source does for them, in the same order and with the
# same limits: no_new_privs, one user namespace, every bind read-only, no capability left, and a
# --block-fd whose end counts as a byte. BWRAP_LOG names a file for the arguments.
import ctypes, os, platform, re, signal, subprocess, sys

libc = ctypes.CDLL(None, use_errno=True)
NEW = {"user": 0x10000000, "mnt": 0x00020000, "pid": 0x20000000, "net": 0x40000000, "ipc": 0x08000000, "uts": 0x04000000}
NOSUID, NODEV, NOEXEC, RDONLY, REMOUNT, BIND, REC, SLAVE, PRIVATE = 2, 4, 8, 1, 32, 4096, 16384, 1 << 19, 1 << 18

def die(text):
    print("bwrap:", text, file=sys.stderr, flush=True)
    os._exit(1)

def must(result, what):
    if result == -1:
        die(f"{what}: {os.strerror(ctypes.get_errno())}")
    return result

def mount(source, target, kind, flags, what):
    must(libc.mount(source.encode(), target.encode(), kind.encode() if kind else None, ctypes.c_ulong(flags), None), what)

def read_only(target):
    was = os.statvfs(target).f_flag
    flags = was & (NOSUID | NODEV | NOEXEC) | (1 << 10 if was & 1024 else 0) | (1 << 11 if was & 2048 else 0) | (1 << 21 if was & 4096 else 0)
    mount("none", target, None, REMOUNT | BIND | RDONLY | NOSUID | NODEV | flags, f"cannot remount {target}")

arguments = sys.argv[1:]
if "BWRAP_LOG" in os.environ:
    with open(os.environ["BWRAP_LOG"], "w") as log:
        log.write("\n".join(arguments) + "\n")
flags, tree, value, given = signal.SIGCHLD | NEW["mnt"], [], {}, set()
while arguments and arguments[0].startswith("--"):
    option = arguments.pop(0)
    if option == "--":
        break
    if option.startswith("--unshare-") and option[10:] in NEW:
        flags |= NEW[option[10:]]
    elif option in ("--die-with-parent", "--new-session"):
        given.add(option)
    elif option in ("--ro-bind", "--symlink", "--file"):
        tree.append((option, arguments.pop(0), arguments.pop(0)))
    elif option == "--remount-ro":
        tree.append((option, "", arguments.pop(0)))
    elif option in ("--uid", "--gid", "--cap-drop", "--chdir", "--info-fd", "--block-fd"):
        value[option] = arguments.pop(0)
    else:
        die(f"Unknown option {option}")
if not arguments or not flags & NEW["user"]:
    die("the stand-in needs a program and --unshare-user")

uid, gid = os.getuid(), os.getgid()
info, block = int(value["--info-fd"]), int(value["--block-fd"])
must(libc.prctl(38, 1, 0, 0, 0), "no_new_privs")
go_read, go_write = os.pipe()
clone = {"x86_64": 56, "aarch64": 220}[platform.machine()]
child = must(libc.syscall(clone, ctypes.c_ulong(flags), None, None, None, None), "Creating new namespace failed")

if child:
    if "--die-with-parent" in given:
        libc.prctl(1, signal.SIGKILL, 0, 0, 0)
    network = os.stat(f"/proc/{child}/ns/net").st_ino
    os.write(info, f'{{\n    "child-pid": {child},\n    "net-namespace": {network}\n}}\n'.encode())
    os.close(info)
    os.write(go_write, b"x")
    _, status = os.waitpid(child, 0)
    os._exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))

os.close(info)
os.read(go_read, 1)
os.close(go_read)
os.close(go_write)
for name, text in ("uid_map", f"{value['--uid']} {uid} 1"), ("setgroups", "deny"), ("gid_map", f"{value['--gid']} {gid} 1"):
    with open(f"/proc/self/{name}", "w") as file:
        file.write(text)
for command in ["address", "add", "127.0.0.1/8", "dev", "lo"], ["link", "set", "lo", "up"]:
    if subprocess.run(["ip", *command]).returncode:
        die("loopback: Failed RTM_NEWADDR or RTM_NEWLINK")

os.umask(0)
mount("none", "/", None, SLAVE | REC, "Failed to make / slave")
mount("tmpfs", "/tmp", "tmpfs", NODEV | NOSUID, "Failed to mount tmpfs")
os.chdir("/tmp")
os.mkdir("newroot", 0o755)
mount("newroot", "newroot", None, BIND | REC, "setting up newroot bind")
os.mkdir("oldroot", 0o755)
pivot = {"x86_64": 155, "aarch64": 41}[platform.machine()]
must(libc.syscall(pivot, b"/tmp", b"oldroot"), "pivot_root")
os.chdir("/")

def inside(root, path):
    # Follows links as if `root` were /.
    done = root
    parts = [part for part in path.split("/") if part]
    while parts:
        part = parts.pop(0)
        if part == "..":
            done = os.path.dirname(done) if done != root else root
        elif os.path.islink(f"{done}/{part}"):
            target = os.readlink(f"{done}/{part}")
            done = root if target.startswith("/") else done
            parts = [part for part in target.split("/") if part and part != "."] + parts
        elif part != ".":
            done += "/" + part
    return done

for option, source, name in tree:
    target = "/newroot" + name.rstrip("/")
    os.makedirs(os.path.dirname(target), 0o755, exist_ok=True)
    if option == "--symlink":
        os.symlink(source, target)
    elif option == "--remount-ro":
        read_only(target)
    elif option == "--file":
        with open(int(source), "rb") as data, open(target, "wb") as file:
            file.write(data.read())
    else:
        source = inside("/oldroot", source)
        if os.path.islink(target):
            die(f"Can't mount on symlink destination {name}")
        if os.path.isdir(source):
            os.makedirs(target, 0o755, exist_ok=True)
        elif not os.path.exists(target):
            os.close(os.open(target, os.O_CREAT | os.O_WRONLY, 0o444))
        mount(source, target, None, BIND | REC, f"Can't bind mount {source}")
        with open("/oldroot/proc/self/mountinfo") as file:
            points = [re.sub(r"\\(\d{3})", lambda code: chr(int(code[1], 8)), line.split()[4]) for line in file]
        for point in points:
            if point == target or point.startswith(target + "/"):
                read_only(point)

mount("none", "/oldroot", None, REC | PRIVATE, "Failed to make old root rprivate")
must(libc.umount2(b"/oldroot", 2), "unmount old root")
old = os.open("/", os.O_DIRECTORY | os.O_RDONLY)
os.chdir("/newroot")
must(libc.syscall(pivot, b".", b"."), "pivot_root(/newroot)")
os.fchdir(old)
must(libc.umount2(b".", 2), "umount old root")
os.close(old)
os.chdir("/")

if value.get("--cap-drop") == "ALL" or uid:
    for number in range(64):
        libc.prctl(24, number, 0, 0, 0)
    must(libc.syscall({"x86_64": 126, "aarch64": 91}[platform.machine()], (ctypes.c_uint32 * 2)(0x20080522, 0),
                      (ctypes.c_uint32 * 6)()), "capset")
libc.prctl(4, 1, 0, 0, 0)
os.read(block, 1)
os.close(block)
os.umask(0o077)
os.chdir(value["--chdir"])
if "--new-session" in given:
    os.setsid()

program = os.fork()
if "--die-with-parent" in given:
    libc.prctl(1, signal.SIGKILL, 0, 0, 0)
if program:
    os.closerange(3, 1000)
    while True:
        ended, status = os.wait()
        if ended == program:
            os._exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))
signal.signal(signal.SIGPIPE, signal.SIG_DFL)
try:
    os.execvp(arguments[0], arguments)
except OSError as error:
    die(f"execvp {arguments[0]}: {error.strerror}")
