#!/usr/bin/env bash
# Runs the version checks and the units of the update timers from a copied checkout, with made-up lists of
# releases and packages. nix, systemctl and curl are stand-ins, and update-lane and install.sh are the real
# ones. The job nix looks at the units with the real systemd.
set -u
unset XDG_DATA_HOME XDG_CONFIG_HOME
tests=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1
source=$tests/../../deploy/lapis

work=$(mktemp -d) || exit 1
trap 'rm -rf "${work:?}"' EXIT
mkdir -p "$work/tools" "$work/web" "$work/run" "$work/tmp" "$work/home/.config/strongbox-lapis" "$work/checkout/deploy"
export WORK=$work HOME=$work/home XDG_RUNTIME_DIR=$work/run TMPDIR=$work/tmp
cp -r "$source" "$work/checkout/deploy/lapis"
lapis=$work/checkout/deploy/lapis
chmod +x "$lapis/install.sh" "$lapis/shared/update-lane" "$lapis/shared/last-update" "$lapis/"*/checks/*
root=$HOME/.local/state/strongbox-lapis
links=$HOME/.config/systemd/user
printf '%s=https://name.example\n' DOMAIN SYNC_DOMAIN >"$HOME/.config/strongbox-lapis/config.env"

# Answers with $work/web/<name>: a status, then the body. `hang` waits for as long as it may.
cat >"$work/tools/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$WORK/requests"
for argument in "$@"; do
    case "$argument" in
        https://api.github.com/repos/dani-garcia/vaultwarden/releases*) name=releases ;;
        https://raw.githubusercontent.com/NixOS/nixpkgs/*/vaultwarden/package.nix) name=package ;;
        https://localhost:*/api/version) name=running ;;
        https://*) exit 6 ;;
    esac
    [ "${last-}" != --max-time ] || most=$argument
    last=$argument
done
[ -e "$WORK/web/$name" ] || exit 7
if [ -e "$WORK/web/$name.lost" ]; then rm "${WORK:?}/web/${name:?}.lost"; exit 56; fi
{ read -r status; [ "$status" != hang ] || { sleep "$most"; exit 28; }; [ "$status" = 200 ] || exit 22; cat; } <"$WORK/web/$name"
STUB
# A set is named after its versions, which $work/versions-<lane> holds.
cat >"$work/tools/nix" <<'STUB'
#!/usr/bin/env bash
[ "$1" = --extra-experimental-features ] && shift 2
command=$1 installable=${!#} link=''
while [ $# -gt 0 ]; do [ "$1" != --out-link ] || link=$2; shift; done
if [ "$command" = flake ]; then [ ! -e "$WORK/no-network" ]; exit; fi
path=$installable
if [[ $installable == path:* ]]; then
    lane=${installable#*#}
    lane=${lane%%.*}
    path=$WORK/store/$lane-$(cksum <"$WORK/versions-$lane" | cut -d ' ' -f 1)
fi
case "$command $installable" in
    'eval '*.outPath) printf %s "$path" ;;
    'eval '*.versions) cat "$WORK/versions-$lane" ;;
    'build '*)
        [ -d "$path" ] || {
            mkdir -p "$path/bin" "$path/share/strongbox-lapis" && cp "$WORK/versions-$lane" "$path/share/strongbox-lapis/versions"
            for program in pwsh sqlite3 age age-keygen rclone cloudflared pasta bwrap ssh; do
                printf '#!/bin/sh\nexit 0\n' >"$path/bin/$program"
            done
            chmod +x "$path/bin/"*
        }
        [ -z "$link" ] || ln -sfn "$path" "$link"
        ;;
esac
STUB
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
unit=${!#}
case "$2" in
    show) [[ $* != *NeedDaemonReload* ]] || echo no ;;
    enable) echo "$*" >"$WORK/enabled-$unit" ;;
    is-enabled) [ ! -e "$WORK/enabled-$unit" ] || echo enabled ;;
    is-active) echo inactive; exit 3 ;;
esac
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
# <program> [argument]...
ends_well() { "$@" >"$work/said" 2>&1 || { cat "$work/said"; return 1; }; }
# <lane> <level> [text]
says() {
    local answer code
    answer=$("$lapis/$1/checks/version" 2>"$work/errors")
    code=$?
    echo "$answer" >>"$work/all-answers"
    [[ $code -eq 0 && $answer == "$2 "* && $answer == *"${3-}"* && $answer != *$'\n'* && ${#answer} -le 204 &&
        $answer != *[!\ -~]* && ! -s $work/errors ]] ||
        { echo "  $1 ends with $code and says: $answer $(cat "$work/errors")"; return 1; }
}

# The timers.
printf '%s\n' 'powershell 7.7.1' 'age 1.4.0' >"$work/versions-shared"
printf '%s\n' 'powershell 7.7.1' 'sqlite 3.54.1' >"$work/versions-strongbox"
printf '%s\n' 'vaultwarden 1.9.0' 'sqlite 3.54.1' >"$work/versions-vaultwarden"
for module in Microsoft.PowerShell.SecretManagement/1.1.2 Microsoft.PowerShell.SecretStore/1.0.6 Pode/2.14.1; do
    folder=$HOME/.local/share/powershell/Modules/$module
    mkdir -p "$folder" && : >"$folder/${module%/*}.psd1"
done
for lane in shared strongbox vaultwarden; do
    check "$lane: a device without it is no alarm" says $lane note 'on this device'
done
check "and nothing is asked for it" [ ! -e "$work/requests" ]
for lane in shared strongbox vaultwarden; do
    check "$lane: install.sh ends well" ends_well "$lapis/install.sh" $lane
    check "$lane: its timer is enabled and started" grep -qs -- --now "$work/enabled-update-$lane.timer"
    for line in "ExecStart=\"%Y/../../shared/update-lane\" $lane" \
        "ExecStopPost=-\"%Y/../../shared/update-lane\" --settle $lane" TimeoutStartSec=40min TimeoutStopSec=10min; do
        check "$lane: $line" grep -qxF -- "$line" "$links/update-$lane.service"
    done
done
# <timer> Prints the minute of the day at which it starts.
starts() { sed -nE 's/^OnCalendar=.* ([0-9]{2}):([0-9]{2}):00 America\/Chicago$/\1 \2/p' "$links/$1" | awk '{ print $1 * 60 + $2 }'; }
# An update has 40 minutes, 10 more for its end, and begins up to one minute late.
free_from=$((3 * 60 + 45)) longest=51
for lane in vaultwarden shared strongbox; do
    began=$(starts update-$lane.timer)
    check "$lane: its update begins after everything before it has ended" [ "${began:-0}" -ge "$free_from" ]
    check "$lane: and after the backup of the hour has begun" [ $((began % 60)) -gt 18 ]
    free_from=$((began + longest))
    check "$lane: and ends before the next one" [ $((free_from % 60)) -le 17 ]
    check "$lane: a missed night is not made up for by day" eval '! grep -q Persistent "$links/update-$lane.timer"'
done
for lane in shared strongbox; do
    check "$lane: once a week" grep -q '^OnCalendar=Sun ' "$links/update-$lane.timer"
done

# How the last run ended. <lane> <level> <seconds since> <seconds since the last good one> <text>
result() { printf '%s %s %s\n%s\n' "$2" $((EPOCHSECONDS - $3)) $((EPOCHSECONDS - $4)) "$5" >"$root/$1/update"; }
day=86400
for lane in shared strongbox; do
    check "$lane: before the first run it waits" says $lane note 'not updated yet'
    touch -h -d "@$((EPOCHSECONDS - 14 * day + 60))" "$links/update-$lane.timer"
    check "$lane: for 14 days" says $lane note 'not updated yet'
    touch -h -d "@$((EPOCHSECONDS - 14 * day - 60))" "$links/update-$lane.timer"
    check "$lane: and not longer" says $lane bad 'ran for 14 days'

    check "$lane: a real run ends well" ends_well "$lapis/shared/update-lane" $lane
    check "$lane: and is good" says $lane ok 'the programs are the newest'
    touch "$work/no-network"
    check "$lane: a real run without a network fails" eval '! "$lapis/shared/update-lane" $lane >/dev/null 2>&1'
    check "$lane: and is bad" says $lane bad 'cannot be looked up'
    rm "${work:?}/no-network"
    echo 'made-up 1.0' >>"$work/versions-$lane"
    check "$lane: a real update ends well" ends_well "$lapis/shared/update-lane" $lane
    check "$lane: and makes it good again" says $lane ok 'updated: made-up 1.0'

    result $lane ok $((14 * day - 60)) $((14 * day - 60)) 'made up'
    check "$lane: a run of 14 days ago is good" says $lane ok 'made up'
    result $lane ok $((14 * day + 60)) $((14 * day + 60)) 'made up'
    check "$lane: an older one is bad" says $lane bad 'ran for 14 days'
    result $lane bad 60 60 'not updated: made up'
    check "$lane: a failed one is bad" says $lane bad "not updated: made up; see journalctl --user -u update-$lane"
    result $lane note 60 $((8 * day)) 'made up'
    check "$lane: a note is a note" says $lane note 'made up'
    result $lane note 60 $((15 * day)) 'made up'
    check "$lane: not for longer than 14 days" says $lane bad 'no newer programs for 15 days: made up'
    result $lane bad 60 60 'the last run broke off'
    check "$lane: a run that broke off is bad" says $lane bad 'broke off'
    exec {held}<"$root" && flock "$held"
    check "$lane: one that is at work is not" says $lane note 'is being looked for'
    result $lane bad 7300 7300 'the last run broke off'
    check "$lane: for two hours" says $lane bad 'broke off'
    exec {held}<&-
    result $lane ok -7200 60 'made up'
    check "$lane: a time ahead is bad" says $lane bad 'the clock'
    for damaged in '' ok 'ok 1' $'ok 1 1\n' $'fine 1 1\nmade up' $'ok x 1\nmade up' $'ok 08 1\nmade up'; do
        echo "$damaged" >"$root/$lane/update"
        check "$lane: a damaged result is bad ('$damaged')" says $lane bad 'is damaged'
    done
    rm "${root:?}/${lane:?}/update"
    # As on a device whose units came before the timer did.
    rm "${links:?}/update-${lane:?}.timer"
    check "$lane: units without the timer are bad" says $lane bad "run install.sh $lane"
    ln -s "$work/away/deploy/lapis/$lane/units/update-$lane.timer" "$links/"
    check "$lane: a timer that leads nowhere too" says $lane bad "run install.sh $lane"
    rm "${links:?}/update-${lane:?}.timer" "${links:?}/update-${lane:?}.service"
done
check "strongbox: programs without any unit are no alarm" says strongbox note 'no unit of strongbox'
ln -s "$lapis/strongbox/units/made-up-server.service" "$links/"
check "strongbox: once its service comes, a missing timer is one" says strongbox bad 'run install.sh strongbox'
rm "${links:?}/made-up-server.service"

# The releases of Vaultwarden.
rm "${root:?}/vaultwarden/current"
mkdir -p "$work/set/bin" "$work/set/share/strongbox-lapis"
cp "$tests/sqlite3-stand-in.py" "$work/set/bin/sqlite3"
chmod +x "$work/set/bin/sqlite3"
ln -s "$work/set" "$root/vaultwarden/current"
installed() { printf '%s\n' "vaultwarden $1" 'sqlite 3.54.1' >"$work/set/share/strongbox-lapis/versions"; }
# <version> <hours since> [draft|prerelease]
release() {
    local time=null draft=false prerelease=false
    if [ "${3-}" = draft ]; then draft=true; else time=\"$(date -u -d "@$((EPOCHSECONDS - $2 * 3600))" +%FT%TZ)\"; fi
    [ "${3-}" != prerelease ] || prerelease=true
    printf '{"tag_name":"%s","draft":%s,"prerelease":%s,"published_at":%s,"body":"it%ss; a \\"made-up\\"\\ntext \\u001e"}' \
        "$1" "$draft" "$prerelease" "$time" "'"
}
# <release>... Each is "<version> <hours> [kind]".
releases() {
    local text='' one
    for one in "$@"; do text+=${text:+,}$(release $one); done
    printf '200\n[%s]\n' "$text" >"$work/web/releases"
}
nixpkgs() { printf '200\n{ lib }:\nrustPlatform.buildRustPackage (finalAttrs: {\n  pname = "vaultwarden";\n  version = "%s";\n  env.VW_VERSION = finalAttrs.version;\n})\n' "$1" >"$work/web/package"; }
start_over() {
    installed 1.9.0
    nixpkgs 1.9.0
    releases '1.9.0 1000' '1.8.0 2000'
    rm -f "${work:?}/web/running"
}
start_over
check "the newest release is good" says vaultwarden ok 'no stable release is newer'
releases '1.10.0 47' '1.9.0 1000'
nixpkgs 1.10.0
check "a newer one is no matter for 48 hours" says vaultwarden ok '1.10.0 came out less than 48 hours ago'
releases '1.10.0 49' '1.9.0 1000'
check "then it is bad when nixpkgs has it, and 1.10 is newer than 1.9" says vaultwarden bad '1.10.0 came out 2 days ago and nixpkgs has it'
nixpkgs 1.9.0
check "without a package it is a note" says vaultwarden note 'waiting for nixpkgs: Vaultwarden 1.9.0 runs, and 1.10.0 came out 2 days ago'
releases '1.10.0 422' '1.9.0 1000'
check "for 17.6 days" says vaultwarden note 'waiting for nixpkgs'
releases '1.10.0 423' '1.9.0 1000'
check "and then bad" says vaultwarden bad '1.10.0 came out 17 days ago and nixpkgs still has no package'
installed 1.10.0
check "and good after the update" says vaultwarden ok 'no stable release is newer'
installed 1.9.0
releases '1.10.0 430' '1.10.2 60' '1.10.1 300' '1.9.0 1000'
check "a later release does not begin the wait anew" says vaultwarden bad '1.10.0 came out 17 days ago'
nixpkgs 1.10.1
check "a package of a release in between is enough" says vaultwarden bad '1.10.1 came out 12 days ago and nixpkgs has it'
installed 1.10.1
check "with it, the wait is for the next one" says vaultwarden note '1.10.2 came out 2 days ago'
start_over
releases '1.10.2 10' '1.10.0 430'
check "a young release does not hide an older one" says vaultwarden bad '1.10.0 came out 17 days ago'
releases '2.0.0 500 prerelease' '2.0.0 500 draft' '1.10.0-rc1 500' '1.9.0 1000'
check "pre-releases and drafts do not count" says vaultwarden ok 'no stable release is newer'
releases '1.8.9 72' '1.9.0 1000'
check "nor does a later release of an older line" says vaultwarden ok 'no stable release is newer'
releases 'v1.9 1000'
check "1.9 is 1.9.0" says vaultwarden ok 'no stable release is newer'
releases '1.10.0 100' '1.9.0 1000'
installed 1.10.0
printf '200\n"1.9.0"' >"$work/web/running"
check "a service that was not restarted is behind" says vaultwarden bad 'although 1.10.0 is installed; run systemctl --user restart'
printf '200\n"1.10.0"' >"$work/web/running"
check "until it is" says vaultwarden ok 'Vaultwarden 1.10.0 runs'
printf '500\n' >"$work/web/running"
check "one that does not answer is for another check" says vaultwarden ok 'Vaultwarden 1.10.0 runs'

# Lists that cannot be read.
start_over
for name in releases package; do
    for wrong in 404 403 200 $'200\n{"message":"made up"}' $'200\n[]' $'200\n[{"tag_name":' $'200\n<html>'; do
        printf '%s\n' "$wrong" >"$work/web/$name"
        check "$name: '$wrong' is bad" says vaultwarden bad 'it cannot be told whether Vaultwarden 1.9.0 is behind'
    done
    rm "${work:?}/web/${name:?}"
    check "$name: no network is bad" says vaultwarden bad 'The network may be away'
    start_over
    touch "$work/web/$name.lost"
    check "$name: one lost request is not" says vaultwarden ok
done
releases 'made-up 1000' '1.9.0 1000'
check "a release without a number is bad" says vaultwarden bad 'list of its releases cannot be read'
releases '1.10.0 -5' '1.9.0 1000'
check "one of a time to come too" says vaultwarden bad 'the clock is wrong'
releases '1.9.0 1000 draft'
check "a list without a stable release too" says vaultwarden bad 'list of its releases cannot be read'
start_over
nixpkgs 1.9.0-made-up
check "a package without a number too" says vaultwarden bad 'package in nixpkgs cannot be read'
start_over
: >"$work/set/share/strongbox-lapis/versions"
check "an installed version that cannot be read too" says vaultwarden bad 'installed version'
start_over
rm "${work:?}/set/bin/sqlite3"
check "without sqlite3 it is bad" says vaultwarden bad 'list of its releases cannot be read'
cp "$tests/sqlite3-stand-in.py" "$work/set/bin/sqlite3"
chmod +x "$work/set/bin/sqlite3"
check "and good again" says vaultwarden ok
# The slowest case: the first list comes at the second try, and nothing else answers.
touch "$work/web/releases.lost"
echo hang | tee "$work/web/package" >"$work/web/running"
SECONDS=0
check "servers that hang are bad" says vaultwarden bad 'The network may be away'
check "within the 30 seconds of write-health" [ "$SECONDS" -lt 25 ]

# As a whole.
branch=$(sed -nE 's|.*nixpkgs-vaultwarden\.url = "github:NixOS/nixpkgs/([^"]+)".*|\1|p' "$source/flake.nix")
check "the package is that of the branch in flake.nix" grep -qF "/nixpkgs/${branch:-none}/pkgs/" "$work/requests"
outside() { grep -v ' https://localhost:' "$work/requests"; }
check "each request to the outside is the same plain one" [ "$(outside | sed 's| https://.*||' | sort -u)" = \
    '-q -s -f --proto =https --compressed --user-agent curl --max-time 5' ]
check "and goes to one of two addresses" [ "$(outside | sed 's|.* https://||' | sort -u | wc -l)" = 2 ]
for program in shared/last-update {shared,strongbox,vaultwarden}/checks/version; do
    check "$program can be started" [ -x "$source/$program" ]
done
check "no text holds the home folder" eval '! grep -F -- "$HOME" "$work/all-answers"'

echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
