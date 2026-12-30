#!/usr/bin/python3
# type-at-prompt.py <file> <program> [argument]...
# Runs a program at a terminal of its own, as a person would. Each time its output ends with a colon
# and a blank, the next line of the file is typed. Prints what the terminal shows, which holds the
# typed line too unless the program hides it, and ends with the program's exit code. The end of the
# file is a Ctrl-D.
# TYPE_AHEAD names a file that is typed as it is, without a prompt, once it is there. Then it is removed.
import os, pty, select, sys

with open(sys.argv[1], "rb") as file:
    lines = file.read().splitlines()
ahead = os.environ.pop("TYPE_AHEAD", "")
child, terminal = pty.fork()
if child == 0:
    os.execvp(sys.argv[2], sys.argv[2:])

def is_asked():
    # The output has to stand still for a moment, or a colon in the middle of a text would count.
    return shown.endswith(b": ") and not select.select([terminal], [], [], 0.3)[0]

shown = b""
while True:
    if is_asked():
        os.write(terminal, lines.pop(0) + b"\n" if lines else b"\x04")
        shown = b""
    if ahead and os.path.exists(ahead):
        with open(ahead, "rb") as file:
            os.write(terminal, file.read())
        os.remove(ahead)
    if not select.select([terminal], [], [], 0.1)[0]:
        continue
    try:
        data = os.read(terminal, 65536)
    except OSError:
        break
    if not data:
        break
    os.write(1, data.replace(b"\r\n", b"\n"))
    shown = (shown + data)[-2:]
status = os.waitpid(child, 0)[1]
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))
