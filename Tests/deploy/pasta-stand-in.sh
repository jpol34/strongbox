#!/usr/bin/env bash
# Stands in for pasta: namespaces and a tap device of the same kind from unshare, with nobody at
# the other end of it. PASTA_LOG names a file for the arguments.
[ -z "${PASTA_LOG-}" ] || printf '%s\n' "$@" >"$PASTA_LOG"
while [ "$1" != -- ]; do shift; done
shift
exec unshare --user --map-root-user --net --mount --pid --uts --ipc --fork --mount-proc \
    bash -c 'ip link set lo up && ip tuntap add dev own0 mode tap && exec "$@"' bash "$@"
