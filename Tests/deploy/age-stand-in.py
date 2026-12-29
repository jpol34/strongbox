#!/usr/bin/python3
# Stands in for age 1.4.0 where it is not installed: `-r <recipient> -o <new> <file>` and
# `-d -i - -o <new> <file>`. Like age, it finds any changed or missing byte, by 64 KB at a time, says
# the same about it, and has then written what came before. It protects nothing: a recipient is only
# a hash of the key, and `age-stand-in.py recipient` prints the one of the key on stdin.
import hashlib, hmac, os, sys

INTRO, CHUNK, MAC = b"age-encryption.org/v1\n", 65536, 32

def stop(text):
    print("age: error:", text, file=sys.stderr)
    print("age: report unexpected or unhelpful errors at https://filippo.io/age/report", file=sys.stderr)
    sys.exit(1)

def mac(key, *parts):
    return hmac.new(key, b"|".join(parts), "sha256").digest()

def hide(key, number, data):
    return bytes(a ^ b for a, b in zip(data, hashlib.shake_256(key + number).digest(len(data))))

def recipient_of(key):
    return b"age1" + hashlib.sha256(key).hexdigest().encode()

def write(path, chunks):
    with open(path, "wb") as new:
        for chunk in chunks:
            new.write(chunk)

def sealed(data, recipient):
    salt = os.urandom(16)
    header = INTRO + b"-> made-up " + salt.hex().encode() + b" " + mac(recipient, salt).hex().encode() + b"\n"
    yield header + b"--- " + mac(recipient, header).hex().encode() + b"\n"
    for start in range(0, max(len(data), 1), CHUNK):
        number = b"%d %d" % (start, start + CHUNK >= len(data))
        hidden = hide(recipient + salt, number, data[start:start + CHUNK])
        yield hidden + mac(recipient, salt, number, hidden)

def opened(data, recipient):
    lines = data.split(b"\n", 3)
    if not data.startswith(INTRO) or len(lines) < 4 or not lines[2].startswith(b"--- "):
        stop("failed to read header: failed to parse header: failed to read line: EOF")
    header = b"\n".join(lines[:2]) + b"\n"
    fields = lines[1].split(b" ")
    try:
        salt, check = bytes.fromhex(fields[2].decode()), fields[3]
    except (IndexError, ValueError):
        stop("failed to read header: malformed stanza")
    if check != mac(recipient, salt).hex().encode():
        stop("no identity matched any of the recipients")
    if lines[2][4:] != mac(recipient, header).hex().encode():
        stop("bad header MAC")
    body = lines[3]
    for start in range(0, max(len(body), 1), CHUNK + MAC):
        part = body[start:start + CHUNK + MAC]
        number = b"%d %d" % (start // (CHUNK + MAC) * CHUNK, start + CHUNK + MAC >= len(body))
        if not hmac.compare_digest(part[-MAC:], mac(recipient, salt, number, part[:-MAC])):
            stop("failed to decrypt and authenticate payload chunk, file may be corrupted or tampered with")
        yield hide(recipient + salt, number, part[:-MAC])

arguments = sys.argv[1:]
if arguments == ["--version"]:
    print("v1.4.0")
elif arguments == ["recipient"]:
    print(recipient_of(sys.stdin.buffer.readline().strip()).decode())
elif len(arguments) == 5 and arguments[0] == "-r" and arguments[2] == "-o":
    with open(arguments[4], "rb") as file:
        write(arguments[3], sealed(file.read(), arguments[1].encode()))
elif len(arguments) == 6 and arguments[:4] == ["-d", "-i", "-", "-o"]:
    key = sys.stdin.buffer.read().strip()
    if len(key) != 74 or not key.startswith(b"AGE-SECRET-KEY-1"):
        stop('reading "-": failed to read "-": unknown identity type')
    with open(arguments[5], "rb") as file:
        write(arguments[4], opened(file.read(), recipient_of(key)))
else:
    stop("the stand-in does not know these arguments")
