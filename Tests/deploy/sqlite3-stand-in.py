#!/usr/bin/python3
# Stands in for sqlite3 where it is not installed: [-batch] [-init <file>] [-cmd '.timeout <ms>']
# <database> <SQL>... The engine is the real one, which Python brings, and an error ends with its code, as
# in sqlite3. An argument in place of SQL can be `.import --ascii /dev/stdin <table>`, for a table with one
# column.
import hashlib, pathlib, sqlite3, sys

arguments = sys.argv[1:]
wait = 0
while arguments and arguments[0].startswith("-"):
    if arguments[0] == "-cmd":
        name, wait = arguments[1].split()
        assert name == ".timeout"
    del arguments[: 2 if arguments[0] in ("-init", "-cmd") else 1]
database = sqlite3.connect(arguments[0], timeout=int(wait) / 1000, isolation_level=None)
database.create_function("readfile", 1, lambda name: pathlib.Path(name).read_bytes())
database.create_function("sha3", 1, lambda text: hashlib.sha3_256(text.encode()).digest())
try:
    for argument in arguments[1:]:
        if argument.startswith(".import --ascii /dev/stdin "):
            rows = sys.stdin.buffer.read().decode().split("\x1e")
            database.executemany(f"INSERT INTO {argument.split()[3]} VALUES (?)", [(row,) for row in rows if row])
            continue
        statement = ""
        for piece in argument.split(";"):
            statement += piece + ";"
            if not sqlite3.complete_statement(statement):
                continue
            for row in database.execute(statement):
                print("|".join("" if value is None else str(value) for value in row))
            statement = ""
except sqlite3.Error as error:
    print("Error:", error, file=sys.stderr)
    sys.exit(getattr(error, "sqlite_errorcode", 1) & 255 or 1)
finally:
    database.close()
