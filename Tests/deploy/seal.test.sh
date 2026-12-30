#!/usr/bin/env bash
# Runs from a copied folder too: it needs only itself and ../../deploy/lapis/shared.
# Where systemd-creds can seal, the sealing tests use it. Elsewhere a stand-in seals.
set -u
unset STRONGBOX_HOME
shared=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis/shared" && pwd) || exit 1
seal=$shared/seal-secret
open=$shared/open-secret

work=$(mktemp -d) || exit 1
trap 'rm -rf "${work:?}"' EXIT
mkdir "$work/tools" "$work/tmp"
mkfifo "$work/to" "$work/from"
export TMPDIR=$work/tmp
export WORK=$work

REAL=$(command -v systemd-creds || true)
if [ -n "$REAL" ] && [[ $("$REAL" --help 2>/dev/null) == *--user* ]]; then
    echo "  sealing: the real systemd-creds"
else
    REAL=
    echo "  sealing: a stand-in, because systemd-creds --user is not here"
fi
export REAL

# FAKE: none (cannot seal), broken (does not encrypt), wrong (seals something else), else seals.
cat >"$work/tools/systemd-creds" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = --help ]; then
    [ "${FAKE:-}" = none ] || echo '     --user   Select user-scoped credential encryption'
    exit 0
fi
[ "${FAKE:-}" != none ] || exit 1
printf '%s\n' "$*" >>"$WORK/arguments"
name=
for argument in "$@"; do
    case "$argument" in --name=*) name=${argument#--name=} ;; esac
done
if [ "$1" = encrypt ]; then
    [ "${FAKE:-}" != broken ] || exit 1
    if [ "${FAKE:-}" = wrong ]; then
        cat >/dev/null
        printf 'something else' | FAKE='' "$0" "$@"
        exit
    fi
    for process in /proc/[0-9]*; do
        tr '\0' ' ' <"$process/cmdline"
        echo
        tr '\0' '\n' <"$process/environ"
    done >"$WORK/processes" 2>/dev/null
    [ -z "${SIGNAL:-}" ] || kill -s "$SIGNAL" "$PPID"
fi
[ -z "$REAL" ] || exec "$REAL" "$@"
if [ "$1" = encrypt ]; then
    printf 'stand-in:%s:%s' "$name" "$(base64 -w0 | rev)"
else
    sealed=$(cat "${@: -2:1}")
    [[ $sealed == "stand-in:$name:"* ]] || { echo "detail of $name" >&2; exit 1; }
    printf '%s' "${sealed#"stand-in:$name:"}" | rev | base64 -d
fi
STUB
# seal-secret calls sync itself, right after the new file is written.
cat >"$work/tools/sync" <<'STUB'
#!/usr/bin/env bash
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
    HOME=$(mktemp -d "$work/home.XXXXXX") || exit 1
    export HOME
    : >"$work/arguments"
    : >"$work/processes"
    sealed=$HOME/.config/strongbox-lapis/sealed
}
# Runs a command, keeps its exit code in $code and its output in $work/out and $work/err.
run() {
    "$@" >"$work/out" 2>"$work/err"
    code=$?
}
exits() { [ "$code" -eq "$1" ]; }
gives() { "$open" "${@:2}" 2>/dev/null | cmp -s - "$1"; }
says() { grep -qF -- "$1" "$work/err"; }
mode() { [ "$(stat -c %a "$2")" = "$1" ]; }
is_empty() { [ -z "$(ls -A "$1" 2>/dev/null)" ]; }
only_file() { [ "$(ls -A "$sealed" 2>/dev/null)" = "$1" ]; }
quiet() { [ ! -s "$work/out" ] && not grep -qF "$marker" "$work/err"; }

marker='made-up "dummy"'
printf '%s '"'"'value'"'"' \\n $HOME `x` äöü 雪\nsecond line\n\n' "$marker" >"$work/value"
printf 'another made-up value' >"$work/other"
printf 'bytes\0\377\001' >"$work/bytes"
refusal='cannot be opened on this device; seal it again from the sheet'

for form in sealed plain; do
    if [ $form = plain ]; then
        export FAKE=none
        flag=--allow-plain-file end=.plain local_end=.plain
    else
        unset FAKE
        flag='' end='' local_end=.cred
    fi

    fresh
    run "$seal" $flag tunnel-token <"$work/value"
    check "$form: sealing succeeds" exits 0
    check "$form: sealing shows no value" quiet
    check "$form: the value comes back" gives "$work/value" tunnel-token
    check "$form: file mode" mode 600 "$sealed/tunnel-token$end"
    check "$form: folder mode" mode 700 "$sealed"
    check "$form: one file and nothing else" only_file "tunnel-token$end"
    check "$form: no temporary file" is_empty "$TMPDIR"

    run "$seal" $flag tunnel-token <"$work/bytes"
    check "$form: bytes of any kind come back" gives "$work/bytes" tunnel-token

    run "$seal" $flag tunnel-token </dev/null
    check "$form: an empty value is refused" exits 1
    check "$form: an empty value leaves the older one" gives "$work/bytes" tunnel-token

    for signal in INT TERM HUP KILL; do
        SYNC_SIGNAL=$signal run "$seal" $flag tunnel-token <"$work/value"
        check "$form: $signal ends it" [ "$code" -gt 128 ]
        check "$form: $signal leaves the older value" gives "$work/bytes" tunnel-token
        [ $signal = KILL ] || check "$form: $signal leaves no other file" only_file "tunnel-token$end"
        check "$form: $signal leaves no temporary file" is_empty "$TMPDIR"
    done
    run "$seal" $flag tunnel-token <"$work/value"
    check "$form: the next run clears what a killed one left" only_file "tunnel-token$end"
    check "$form: and its value opens" gives "$work/value" tunnel-token

    fresh
    mkdir -p "$HOME/.strongbox/local" "$HOME/else where/local"
    run "$seal" $flag sync-token <"$work/value"
    cp "$sealed/sync-token$end" "$HOME/.strongbox/local/sync-token$local_end"
    mv "$sealed/sync-token$end" "$HOME/else where/local/sync-token$local_end"
    check "$form: --local reads the local folder" gives "$work/value" --local sync-token
    rm "$HOME/.strongbox/local/sync-token$local_end"
    run "$open" --local sync-token
    check "$form: --local without a value fails" exits 1
    STRONGBOX_HOME="$HOME/else where" check "$form: --local follows STRONGBOX_HOME" \
        gives "$work/value" --local sync-token
    STRONGBOX_HOME='else where' run "$open" --local sync-token
    check "$form: a relative STRONGBOX_HOME is refused" exits 1
done
unset FAKE

fresh
first=x second=x value=x run "$seal" tunnel-token <"$work/value"
check "the listing saw the script" grep -qF seal-secret "$work/processes"
check "no process shows the value" not grep -qF "$marker" "$work/processes"
check "no process shows it encoded" not grep -qF "$(printf '%s' "$marker" | base64 | cut -c1-16)" "$work/processes"
check "no argument of the sealer holds it" not grep -qF "$marker" "$work/arguments"
check "the sealer is told the user and the name" grep -qxF 'encrypt --user --name=tunnel-token - -' "$work/arguments"
check "the sealed file does not show the value" not grep -qF "$marker" "$sealed/tunnel-token"
run bash -c 'export SHELLOPTS; set -x; "$0" tunnel-token <"$1"' "$seal" "$work/value"
check "tracing does not show the value" quiet
check "tracing does not show it encoded" not says "$(base64 -w0 "$work/value" | cut -c1-16)"

mv "$sealed/tunnel-token" "$sealed/bw-client-id"
run "$open" bw-client-id
check "a renamed sealed file does not open" exits 1
check "it says to seal it again" says "$refusal"
check "it gives no other detail" [ "$(wc -l <"$work/err")" -eq 1 ]
check "it gives no output" [ ! -s "$work/out" ]

fresh
run "$seal" tunnel-token <"$work/value"
FAKE=none run "$open" tunnel-token
check "a sealed file does not open where nothing can seal" exits 1
check "and the message says so" says "$refusal"
FAKE=none run "$seal" tunnel-token <"$work/other"
check "without sealing and without the flag it fails" exits 1
check "and writes nothing" only_file tunnel-token
check "and the sealed value stays" gives "$work/value" tunnel-token
for fault in broken wrong; do
    FAKE=$fault run "$seal" --allow-plain-file tunnel-token <"$work/other"
    check "$fault sealing fails, with the flag too" exits 1
    check "$fault sealing writes nothing plain" only_file tunnel-token
    check "$fault sealing leaves the older value" gives "$work/value" tunnel-token
done
for signal in INT TERM HUP; do
    SIGNAL=$signal run "$seal" tunnel-token <"$work/other"
    check "$signal while sealing ends it" [ "$code" -gt 128 ]
    check "$signal while sealing leaves one file" only_file tunnel-token
    check "$signal while sealing leaves the older value" gives "$work/value" tunnel-token
done

FAKE=none run "$seal" --allow-plain-file tunnel-token <"$work/other"
check "a plain file takes the place of a sealed one" only_file tunnel-token.plain
check "and is the one that opens" gives "$work/other" tunnel-token
run "$seal" --allow-plain-file tunnel-token <"$work/value"
check "where sealing works the flag still seals" only_file tunnel-token
check "and the sealed value opens" gives "$work/value" tunnel-token

fresh
for arguments in '' '../outside' '--unknown' 'Upper' 'a.plain' 'tunnel-token made-up-by-mistake'; do
    # shellcheck disable=SC2086
    run "$seal" $arguments <"$work/value"
    check "seal-secret refuses '$arguments'" exits 2
    check "seal-secret does not repeat a mistaken value" not says made-up-by-mistake
    # shellcheck disable=SC2086
    run "$open" $arguments
    check "open-secret refuses '$arguments'" exits 2
    check "open-secret does not repeat a mistaken value" not says made-up-by-mistake
done
check "a refused name writes nothing" is_empty "$HOME"
run "$open" tunnel-token
check "a missing value fails" exits 1

# A terminal: `script` gives the command one, and what it shows lands in $shown.
terminal() {
    script -qec "$1" /dev/null <"$work/to" >"$work/from" 2>&1 &
    tty_pid=$!
    exec {to}>"$work/to" {from}<"$work/from"
    shown=''
}
wait_for() {
    local char
    until [[ $shown == *"$1"* ]]; do
        IFS= read -r -N 1 -t 10 -u "$from" char || return 1
        shown+=$char
    done
}
type_in() { printf '%s' "$1" >&"$to"; }
finish() {
    local char
    while IFS= read -r -N 1 -t 10 -u "$from" char; do shown+=$char; done
    exec {to}>&- {from}<&-
    wait "$tty_pid"
    code=$?
}
shows() { [[ $shown == *"$1"* ]]; }
echo_state="stty -a | grep -o ' -\\?echo '"
typed="typed 'made-up' \"value\" \\ ü "
printf '%s' "$typed" >"$work/typed"

fresh
terminal "'$seal' tunnel-token"
check "the terminal asks" wait_for 'Value: '
type_in "$typed"$'\n'
check "the terminal asks again" wait_for 'again: '
type_in "$typed"$'\n'
finish
check "typed twice, it is sealed" exits 0
check "the typed value comes back" gives "$work/typed" tunnel-token
check "the terminal does not show it" not shows made-up

terminal "'$seal' tunnel-token"
wait_for 'Value: '
type_in $'one-made-up\n'
wait_for 'again: '
type_in $'two-made-up\n'
finish
check "two different values fail" exits 1
check "two different values are not shown" not shows made-up
check "two different values leave the older one" gives "$work/typed" tunnel-token

# What is pasted past the second line must not reach the shell that comes next.
terminal "'$seal' tunnel-token; echo \"code:\$?.\"; $echo_state; bash -c 'IFS= read -r -t 1 rest; echo \"left:\$rest.\"'"
wait_for 'Value: '
type_in $'same-made-up\nsame-made-up\nthird-made-up\nfourth-made-up'
finish
check "a pasted value of several lines is refused" shows 'code:1.'
check "and leaves the older value" gives "$work/typed" tunnel-token
check "the rest of it is not shown" not shows made-up
check "the rest of it does not reach the shell" shows 'left:.'
check "the terminal shows typing again" shows ' echo '

for key in $'\003' $'\004'; do
    terminal "'$seal' tunnel-token; echo \"code:\$?.\"; $echo_state"
    wait_for 'Value: '
    type_in "$key"
    finish
    check "Ctrl-C or Ctrl-D at the prompt does not succeed" not shows 'code:0.'
    check "Ctrl-C or Ctrl-D leaves the older value" gives "$work/typed" tunnel-token
done

terminal "bash -c 'echo \$\$ >\"\$WORK/pid\"; exec \"\$0\" tunnel-token' '$seal'; echo \"code:\$?.\"; $echo_state"
wait_for 'Value: '
kill -s TERM "$(cat "$work/pid")"
finish
check "TERM at the prompt ends it" shows 'code:143.'
check "TERM at the prompt gives the terminal back" shows ' echo '

long=$(printf 'x%.0s' {1..4095})yyy
terminal "'$seal' tunnel-token"
wait_for 'Value: '
type_in "$long"$'\n'
wait_for 'again: '
type_in "$long"$'\n'
finish
check "a line the terminal cuts off is refused" exits 1
check "and the older value stays" gives "$work/typed" tunnel-token

terminal "'$open' tunnel-token"
finish
check "open-secret does not write to a terminal" exits 1
check "and shows nothing of the value" not shows made-up

check "no temporary file at the end" is_empty "$TMPDIR"
echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
