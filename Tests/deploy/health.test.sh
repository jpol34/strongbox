#!/usr/bin/env bash
# Runs write-health from a made-up checkout, with stand-ins for systemctl, df, free, sync and
# systemd-creds, and with a limit of 1 second for a check.
set -u
unset STRONGBOX_HOME
shared=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis/shared" && pwd) || exit 1

work=$(mktemp -d) || exit 1
trap 'rm -rf "${work:?}"' EXIT
mkdir "$work/tools" "$work/tmp"
export WORK=$work TMPDIR=$work/tmp
lapis=$work/checkout/deploy/lapis
writer=$lapis/shared/write-health

cat >"$work/tools/df" <<'STUB'
#!/usr/bin/env bash
[ "${DISK:-}" != broken ] || exit 1
printf ' Avail\n%s\n' "${DISK:-9000000000}"
STUB
cat >"$work/tools/free" <<'STUB'
#!/usr/bin/env bash
[ "${MEMORY:-}" != broken ] || exit 1
printf '               total        used        free      shared  buff/cache   available\nMem: 1 2 3 4 5 %s\nSwap: 0 0 0\n' "${MEMORY:-4000000000}"
STUB
# UNITS holds "<unit> <state>" lines. Prints those that a name asks for, or all without a name.
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
[ "${UNITS:-}" != broken ] || exit 1
[ "${UNITS:-}" != hangs ] || exec sleep 60
patterns=()
for argument in "${@:3}"; do
    case "$argument" in
        --state=*) states=,${argument#--state=}, ;;
        --*) ;;
        *) patterns+=("$argument") ;;
    esac
done
while read -r unit state; do
    [[ -n $unit && $states == *",$state,"* ]] || continue
    for pattern in "${patterns[@]-*}"; do
        # shellcheck disable=SC2053
        [[ $unit != $pattern ]] || echo "$unit loaded $state $state Made up"
    done
done <<<"${UNITS:-}"
STUB
# SEAL: yes, no, or broken.
cat >"$work/tools/systemd-creds" <<'STUB'
#!/usr/bin/env bash
case "${SEAL:-yes}" in
    yes) echo '   --user   Select user-scoped credential encryption' ;;
    no) echo '   --help' ;;
    *) exit 1 ;;
esac
STUB
# write-health calls sync itself, between the new file and its place.
cat >"$work/tools/sync" <<'STUB'
#!/usr/bin/env bash
cp "$HOME/.local/state/strongbox-lapis/health.json" "$WORK/seen" 2>/dev/null
cp "$1" "$WORK/new"
[ -z "${SYNC_SIGNAL:-}" ] || kill -s "$SYNC_SIGNAL" "$PPID"
STUB
chmod +x "$work/tools/"*
export PATH=$work/tools:$PATH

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
fresh() {
    rm -rf "${work:?}/checkout"
    mkdir -p "$lapis/shared" "$lapis/made-up/checks" "$lapis/tunnel/units"
    sed 's/^limit=30 /limit=1 /' "$shared/write-health" >"$writer"
    chmod +x "$writer"
    HOME=$(mktemp -d "$work/made-up-login.XXXXXX") || exit 1
    export HOME
    health=$HOME/.local/state/strongbox-lapis/health.json
    links=$HOME/.config/systemd/user
    mkdir -p "$links"
    unit made-up.service
}
unit() {
    : >"$lapis/tunnel/units/$1"
    ln -s "$lapis/tunnel/units/$1" "$links/$1"
}
make() {
    { echo '#!/usr/bin/env bash'; cat; } >"$lapis/made-up/checks/$1"
    chmod +x "$lapis/made-up/checks/$1"
}
run() {
    # The braces keep bash's own word about a killed run off the screen.
    { "$writer" "$@" >"$work/out" 2>"$work/err"; } 2>/dev/null
    code=$?
}
exits() { [ "$code" -eq "$1" ]; }
get() { jq -r --arg name "$1" ".checks[] | select(.name == \$name) | .$2" "$health"; }
level() { [ "$(get "$2" level)" = "$1" ]; }
text() { [[ $(get "$1" text) == *"$2"* ]]; }
says() { grep -qF -- "$1" "$work/out"; }
# The shape under "Data shapes" and nothing else.
whole() {
    jq -se 'length == 1 and (.[0] |
        (keys == ["at", "checks"]) and (.at | fromdateiso8601 > 0) and (.checks | length > 0) and
        all(.checks[]; (keys == ["level", "name", "since", "text"]) and (.since | fromdateiso8601 > 0) and
            (.level | IN("ok", "note", "bad")) and (.text | length > 0 and length <= 200)))' "$1" >/dev/null 2>&1
}
nothing_left() { ! pgrep -f "$work/checkout|made-up-child" >/dev/null; }

check "the real limit is 30 seconds" grep -q '^limit=30 ' "$shared/write-health"

# Every way a check can end.
fresh
make good <<<'echo "ok all is well"'
make noted <<<'echo "note \"quoted\" \\ text"'
make failing <<<'echo "bad it is down"'
make failing-with-code <<<'echo "bad it is down"; exit 3'
make crashes <<<'echo "ok all is well"; exit 7'
make killed <<<'echo "ok all is well"; kill -KILL $$'
make hangs <<<'echo "ok all is well"; exec sleep 60'
make hangs-on <<<'trap "" TERM INT HUP; echo "ok all is well"; while :; do sleep 0.2; done'
make hangs-with-children <<<'(trap "" TERM; exec -a made-up-child sleep 60) & sleep 60'
make leaves-child <<<'(exec -a made-up-child sleep 60) & echo "ok all is well"'
make child-got-away <<<'setsid sleep 7 & sleep 0.3; echo "ok all is well"'
make prints-much <<<'yes "ok all is well"'
make prints-one-long-line <<<'printf "ok "; head -c 100000 /dev/zero | tr "\0" x'
make prints-nothing <<<':'
make prints-empty-lines <<<'echo; echo'
make prints-lines <<<'echo "ok all is well"; echo "ok made-up-value"'
make prints-bytes <<<'printf "ok \377\001made-up-value\n"'
make prints-zero <<<'printf "ok all\0 is well\n"'
make prints-control <<<'printf "ok all\033[2J is well\n"'
make other-level <<<'echo "fine made-up-value"'
make level-only <<<'echo "ok"'
make level-and-spaces <<<'echo "ok   "'
make close-to-level <<<'echo "okay all is well"'
make long <<<'printf "ok %0400d\n" 0'
make errors <<<'echo made-up-value >&2; echo "ok all is well"'
make asks <<<'read -r answer && echo "bad it has an answer" || echo "ok it has no input"'
make "odd \"name\"" <<<'echo "ok all is well"'
echo 'echo "ok all is well"' >"$lapis/made-up/checks/not-executable"
printf '#!/made-up/shell\necho "ok all is well"\n' >"$lapis/made-up/checks/no-shell"
chmod +x "$lapis/made-up/checks/no-shell"
ln -s /made-up/target "$lapis/made-up/checks/gone"
mkdir "$lapis/made-up/checks/folder"
run
check "it ends well when checks are bad" exits 0
check "it is silent" [ ! -s "$work/out" -a ! -s "$work/err" ]
check "the file has the agreed shape" whole "$health"
check "every check is in it" [ "$(jq '.checks | length' "$health")" -eq $((4 + $(ls "$lapis/made-up/checks" | wc -l))) ]
check "good" level ok made-up/good
check "the text is kept" text made-up/good 'all is well'
check "a note" level note made-up/noted
check "quotes come through" [ "$(get made-up/noted text)" = '"quoted" \ text' ]
for name in failing failing-with-code; do
    check "$name is bad" level bad "made-up/$name"
    check "$name keeps its text" [ "$(get "made-up/$name" text)" = 'it is down' ]
done
expect_bad() {
    check "$1 is bad" level bad "made-up/$1"
    check "$1 is named in its text" text "made-up/$1" "made-up/$1 "
    check "$1 says why" text "made-up/$1" "$2"
}
expect_bad crashes 'code 7'
expect_bad killed 'code 137'
for name in hangs hangs-on hangs-with-children; do expect_bad $name 'did not end within 1 seconds'; done
expect_bad child-got-away 'left a program running'
expect_bad prints-much 'prints too much'
expect_bad prints-one-long-line 'prints too much'
for name in prints-nothing prints-empty-lines; do expect_bad $name 'prints nothing'; done
for name in prints-lines prints-bytes prints-zero prints-control other-level level-only level-and-spaces close-to-level; do
    expect_bad $name 'does not print one line'
done
for name in not-executable no-shell gone folder; do expect_bad $name 'cannot be started'; done
check "a child left behind does not spoil an answer" level ok made-up/leaves-child
check "a long text is cut" [ "$(get made-up/long text | wc -c)" -eq 201 ]
check "error output is no harm" level ok made-up/errors
check "a check has no input" level ok made-up/asks
check "an odd file name is made plain" level ok 'made-up/odd??name?'
check "nothing that was refused is shown" not grep -q made-up-value "$health"
check "the login name is not shown" not grep -q made-up-login "$health"
check "only its own user reads the file" [ "$(stat -c %a "$health")" = 600 ]
check "nothing is left running" nothing_left
check "no temporary file" [ -z "$(ls -A "$TMPDIR")" ]

# More hanging checks than there is time for.
fresh
for number in $(seq 14); do make "hangs-$number" <<<'exec sleep 60'; done
make z-good <<<'echo "ok all is well"'
sed -i 's/^last_start=180 /last_start=2 /' "$writer"
began=$SECONDS
run
check "the run ends in its time" [ $((SECONDS - began)) -le 10 ]
check "a check that got no turn is bad" text made-up/z-good 'was not run'
check "and its level says so" level bad made-up/z-good
check "the file is whole" whole "$health"
unit_file=$shared/units/write-health.service
seconds() { sed -n "s/^$1=\([0-9]*\) .*/\1/p" "$shared/write-health"; }
check "the unit gives a whole run its time" [ $(($(seconds last_start) + $(seconds limit) + 5)) -lt 240 ]
check "and ends it before the next one" grep -qx TimeoutStartSec=4min "$unit_file"

# since
fresh
make state <<<'cat "$HOME/state"'
echo 'bad first text' >"$HOME/state"
stamp() { sed -i "s/\"since\": \"[^\"]*\"/\"since\": \"$1\"/" "$health"; }
since() { [ "$(get made-up/state since)" = "$1" ]; }
since_now() { [ "$(get made-up/state since)" = "$(jq -r .at "$health")" ]; }
run
check "a first run starts since" since_now
stamp 2020-02-03T04:05:06Z
echo 'bad second text' >"$HOME/state"
run
check "since stays while a check stays bad" since 2020-02-03T04:05:06Z
check "and the text is new" text made-up/state 'second text'
echo 'ok fine' >"$HOME/state"
run
check "since is new when the level changes" since_now
for damaged in 2999-01-01T00:00:00Z 2020-02-31T04:05:06Z 2020-99-99T99:99:99Z yesterday; do
    stamp $damaged
    run
    check "a since of $damaged starts again" since_now
done
stamp 2020-02-03T04:05:06Z
cp "$health" "$work/good-file"
for damage in 'half' 'bytes' 'empty' 'other'; do
    case $damage in
        half) head -c 60 "$work/good-file" >"$health" ;;
        bytes) head -c 3000 /dev/urandom >"$health" ;;
        empty) : >"$health" ;;
        other) echo '{ "checks": 5 }' >"$health" ;;
    esac
    run
    check "$damage: a damaged file is replaced" whole "$health"
    check "$damage: since starts again" since_now
    check "$damage: without a word" [ ! -s "$work/err" ]
done
rm "$health"
run
check "a missing file is written again" whole "$health"

# Half a file.
cp "$health" "$work/before"
run
check "the older file is whole until the new one is" cmp -s "$work/seen" "$work/before"
check "the new one is whole before it takes its place" cmp -s "$work/new" "$health"
echo 'bad new text' >"$HOME/state"
cp "$health" "$work/before"
for signal in TERM KILL; do
    SYNC_SIGNAL=$signal run
    check "$signal ends it" [ "$code" -gt 128 ]
    check "$signal leaves the older file" cmp -s "$health" "$work/before"
done
run_full() { (trap '' XFSZ; ulimit -f 0; exec "$writer") >/dev/null 2>&1; }
check "it fails when nothing can be written" not run_full
check "and leaves the older file" cmp -s "$health" "$work/before"
run
check "the next run writes" text made-up/state 'new text'
check "and clears what was left" [ "$(ls -A "${health%/*}" | sort | tr '\n' ' ')" = '.health.lock health.json ' ]
: >"$work/reading"
(
    halves=0 reads=0
    while [ -e "$work/reading" ]; do
        content=$(<"$health")
        reads=$((reads + 1))
        [[ $content == '{'*'}' ]] || halves=$((halves + 1))
    done
    echo "$reads $halves" >"$work/read"
) &
reader=$!
for _ in 1 2 3 4 5; do run & done
wait $(jobs -p | grep -vx "$reader")
rm "$work/reading"
wait "$reader"
read -r reads halves <"$work/read"
check "a reader during five runs at once sees whole files" [ "$reads" -gt 10 -a "$halves" -eq 0 ]
check "and the last is whole" whole "$health"

# A program that got away from a check keeps no later run waiting.
fresh
make got-away <<<'setsid sleep 5 >/dev/null & sleep 0.3; echo "ok all is well"'
run
check "a program that got away does not hold the lock" flock -n "${health%/*}/.health.lock" true

# No checks.
fresh
run
check "no checks is bad" level bad checks
check "and only one more line" [ "$(jq '.checks | length' "$health")" -eq 5 ]
make good <<<'echo "ok all is well"'
run
check "with a check it goes" not grep -q '"name": "checks"' "$health"

# A check that is gone.
other() { make "$1" <<<'echo "bad it is down"'; }
gone() { level bad "made-up/$1" && [ "$(get "made-up/$1" text)" = "the check made-up/$1 is gone from the checkout" ]; }
count() { [ "$(jq '.checks | length' "$health")" -eq "$1" ]; }
fresh
other lost
make state <<<'echo "ok all is well"'
run
rm "$lapis/made-up/checks/lost" "$lapis/made-up/checks/state"
make stays <<<'echo "ok all is well"'
stamp 2020-02-03T04:05:06Z
run
check "a bad check that is gone stays bad" gone lost
check "with its since" [ "$(get made-up/lost since)" = 2020-02-03T04:05:06Z ]
check "a good check that is gone is bad" gone state
check "from now on" since_now
check "without a word" [ "$code" -eq 0 -a ! -s "$work/err" ]
run
check "it stays bad in the next run" gone lost
check "the others are not gone" level ok made-up/stays
check "each has one line" count 7
rm "$lapis/made-up/checks/stays"
run
check "the last one that goes is bad" gone stays
check "and no checks is said as well" text checks 'there are no checks'
make stays <<<'echo "ok all is well"'
make lost <<<'echo "ok all is well"'
run
check "a check that is back says its own" level ok made-up/lost
check "the line about no checks goes" not grep -q '"name": "checks"' "$health"
rm "$health"
run
check "without the file a check is retired" count 6
rm -r "$lapis/made-up"
run
check "a lane that is gone keeps its checks" gone stays

# Names from a damaged file.
fresh
other here
mkdir -p "${health%/*}"
{
    echo '{'
    for name in 'made-up/no-time", "level": "bad", "since": "yesterday' 'made-up/no-date", "level": "bad", "since": "2020-02-31T04:05:06Z' \
        'made-up/half", "lev' 'disk", "level": "bad' 'checks", "level": "bad' 'other", "level": "bad' '../up", "level": "bad' 'made-up/../up", "level": "bad' \
        'a/b/c", "level": "bad' '/a", "level": "bad' 'a/", "level": "bad' 'a/$(touch $WORK/ran)", "level": "bad' 'a/`touch $WORK/ran`", "level": "bad' \
        'a/x[$(touch $WORK/ran)]", "level": "bad' 'a/b\", "level": "bad' 'made-up/here", "level": "bad'; do
        printf '    { "name": "%s", "text": "x" },\n' "$name"
    done
    printf '    { "name": "a/%0600d", "level": "bad" },\n' 0
    printf '    { "name": "made-up/cut'
} >"$health"
run
check "names of a damaged file: the file is whole" whole "$health"
for name in no-time no-date half; do check "$name is not forgotten" gone $name; done
check "other names are passed over" count 8
check "nothing from the file has run" [ ! -e "$work/ran" ]
for number in $(seq 3000); do printf '    { "name": "a/%s", "level": "bad", "since": "2020-02-03T04:05:06Z", "text": "x" },\n' "$number"; done >"$health"
run
check "a file with too many names: the file is whole" whole "$health"
check "and their number is bounded" count 505

# Folders that cannot be read. Root reads them all.
if [ "$(id -u)" -ne 0 ]; then
    for closed in checks lane; do
        fresh
        other lost
        mkdir -p "$lapis/other-lane/checks"
        cp "$lapis/made-up/checks/lost" "$lapis/other-lane/checks/good"
        folder=$lapis/made-up
        [ $closed = lane ] || folder+=/checks
        chmod 000 "$folder"
        run
        check "$closed closed: a first run is bad" level bad checks
        check "$closed closed: the folder is named" text checks 'cannot be read: made-up/checks'
        check "$closed closed: the rest runs" level bad other-lane/good
        chmod 755 "$folder"
        run
        check "$closed open again: the line goes" not grep -q '"name": "checks"' "$health"
        chmod 000 "$folder"
        run
        check "$closed closed later: its check is bad" gone lost
        check "$closed closed later: and the folder" level bad checks
        chmod 755 "$folder"
    done
fi
fresh
rmdir "$lapis/made-up/checks"
ln -s /made-up/target "$lapis/made-up/checks"
run
check "a checks folder that is a dangling link is bad" text checks 'cannot be read: made-up/checks'

# Its own checks.
fresh
make good <<<'echo "ok all is well"'
run
for name in disk memory units plain-secrets; do check "$name is good" level ok $name; done
DISK=3221225472 run disk
check "3 GB of disk space is too little" says 'bad only 3.0 GB'
DISK=3300000000 run disk
check "more is enough" says 'ok 3.0 GB'
DISK=broken run disk
check "disk space that cannot be read is bad" says 'bad '
MEMORY=524288000 run memory
check "500 MB of memory is too little" says 'bad only 500 MB'
MEMORY=530000000 run memory
check "more is enough" says 'ok 505 MB'
MEMORY=broken run memory
check "memory that cannot be read is bad" says 'bad '

unit made-up-copy@.service
echo >"$links/foreign.service"
ln -s /made-up/elsewhere/foreign-link.service "$links/foreign-link.service"
UNITS=$'foreign.service failed\nforeign-link.service failed\nmade-up.service running' run units
check "units of others do not count" says 'ok none of our 2 units'
UNITS=$'made-up.service failed\nmade-up-copy@made-up-login.service failed\nmade-up-copy@b.service auto-restart\nforeign.service failed' run units
check "our failed units are named" grep -qx 'bad failed: made-up-copy@.service, made-up.service' "$work/out"
mkdir "$work/broken"
printf '#!/bin/sh\nexit 1\n' >"$work/broken/awk"
chmod +x "$work/broken/awk"
UNITS='made-up.service failed' PATH=$work/broken:$PATH run units
check "a failed unit whose name cannot be read is bad" says 'bad a unit of ours has failed'
UNITS=broken run units
check "no answer from systemd is bad" says 'bad '
UNITS=hangs run
check "a systemd that hangs is bad" level bad units
check "and the rest is still written" level ok made-up/good
rm "$lapis/tunnel/units/made-up.service"
run units
check "a unit whose file is gone is bad" says 'bad the unit file is gone: made-up.service'
rm "$links/made-up.service" "$links/made-up-copy@.service"
run units
check "no unit of ours is bad" says 'bad no unit is linked'

sealed=$HOME/.config/strongbox-lapis/sealed
mkdir -p "$sealed" "$HOME/.strongbox/local" "$HOME/else where/local"
echo made-up-value >"$sealed/tunnel-token"
echo made-up-value >"$HOME/.strongbox/local/sync-token.cred"
run plain-secrets
check "sealed ones are good" says 'ok '
echo made-up-value >"$sealed/bw-client-id.plain"
echo made-up-value >"$HOME/.strongbox/local/change-key.plain"
echo made-up-value >"$HOME/.strongbox/local/sync-keys.plain.0123abcd.tmp"
echo made-up-value >"$HOME/.strongbox/local/Made Up Value.plain"
named='bw-client-id, one with an unknown name, change-key, sync-keys'
run plain-secrets
check "a plain file is bad where the device can seal" grep -qx "bad .*: $named" "$work/out"
SEAL=broken run plain-secrets
check "and where sealing does not work" says 'bad '
SEAL=no run plain-secrets
check "it is a note where the device cannot" grep -qx "note .*: $named" "$work/out"
check "no value is shown" not grep -qi 'made.up' "$work/out"
echo made-up-value >"$HOME/else where/local/sync-device-key.plain"
STRONGBOX_HOME="$HOME/else where" run plain-secrets
check "it follows STRONGBOX_HOME" grep -qx 'bad .*: bw-client-id, sync-device-key' "$work/out"
STRONGBOX_HOME='else where' run plain-secrets
check "a relative STRONGBOX_HOME is bad" says 'bad '
STRONGBOX_HOME='' run plain-secrets
check "an empty STRONGBOX_HOME is bad" says 'bad STRONGBOX_HOME'
if [ "$(id -u)" -ne 0 ]; then
    for folder in "$HOME/.strongbox/local" "$HOME/.strongbox" "$sealed" "${sealed%/*}"; do
        chmod 000 "$folder"
        run plain-secrets
        chmod 755 "$folder"
        check "a closed ${folder##*/} is bad" says 'bad a folder of secrets cannot be read'
    done
fi
rm -r "$HOME/.strongbox" "$HOME/.config/strongbox-lapis"
run plain-secrets
check "no folder of secrets is good" says 'ok '
run made-up
check "another word is refused" exits 2

# Messages, which end up in the journal.
quiet_failure() {
    check "$1: it fails" exits 1
    check "$1: one line" [ "$(wc -l <"$work/err")" -eq 1 ]
    check "$1: the place is named" grep -qF '~/.local/state/strongbox-lapis' "$work/err"
    check "$1: no login name" not grep -q made-up-login "$work/err"
}
fresh
mkdir -p "$health/in-the-way"
run
quiet_failure "a folder in place of the file"
fresh
: >"$HOME/.local"
run
quiet_failure "a file in place of the folder"
fresh
mkdir -p "${health%/*}/.health.lock"
run
quiet_failure "a lock that cannot be opened"
fresh
mkdir -p "${health%/*}/.health.json.new"
run
quiet_failure "a new file that cannot be opened"

# The units, through a link as install.sh makes it.
if command -v systemd-analyze >/dev/null; then
    fresh
    mkdir "$work/units" "$lapis/shared/units"
    cp "$shared/units/"* "$lapis/shared/units"
    # A checkout on a Windows disk marks every file executable, and systemd warns about that.
    chmod 644 "$lapis/shared/units/"*
    for file in "$lapis/shared/units/"*; do ln -s "$file" "$work/units/${file##*/}"; done
    verify() { XDG_RUNTIME_DIR=$work/tmp SYSTEMD_UNIT_PATH=$work/units: systemd-analyze --user verify --man=no "$work/units/write-health.timer" "$work/units/write-health.service" >"$work/out" 2>&1; }
    verify
    check "systemd accepts the units" [ $? -eq 0 -a ! -s "$work/out" ]
    mv "$writer" "$writer.away"
    verify
    check "and it finds write-health through the link" grep -qF "$lapis/shared/units/../write-health is not" "$work/out"
fi
check "only the timer is started by install.sh" [ "$(grep -l '^\[Install\]' "$shared/units/"write-health.*)" = "$shared/units/write-health.timer" ]

echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
