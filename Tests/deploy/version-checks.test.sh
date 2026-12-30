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
    is-active) [ ! -e "$WORK/active-$unit" ] || { echo active; exit; }; echo inactive; exit 3 ;;
    # A power cut at this moment.
    restart) [ ! -e "$WORK/power-cut" ] || { rm "${WORK:?}/power-cut"; kill -KILL "$PPID"; } ;;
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
# An update begins up to one minute late and has 40 minutes, and 10 more to stop. One that needs them all has
# 10 more for its --settle. The lock of update-lane keeps the next one apart from it, which then falls out.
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
    check "$lane: a failed one is bad" says $lane bad \
        "not updated: made up; see journalctl --user -u update-$lane, then run systemctl --user start update-$lane"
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

# An update that a power cut broke off, brought to its end a week later. Until then the check of the updates is
# bad, which says nothing about the new programs.
lane=$lapis/shared/update-lane
sed -i 's/^get_well=.*/get_well=3/; s/sleep 2$/sleep 0.1/' "$lane"
printf '[Service]\nRestart=always\n' >"$lapis/strongbox/units/made-up-server.service"
printf '#!/bin/sh\necho ok made up\n' >"$lapis/strongbox/checks/service"
chmod +x "$lapis/strongbox/checks/service"
ln -s "$lapis/strongbox/units/"{made-up-server.service,update-strongbox.timer} "$links/"
touch "$work/active-made-up-server.service" "$work/power-cut"
echo 'another 2.0' >>"$work/versions-strongbox"
"$lane" strongbox >"$work/said" 2>&1
check "strongbox: a power cut ends the update" [ $? -eq 137 ]
result strongbox bad $((7 * day)) $((7 * day)) 'the last run broke off'
check "strongbox: a week later its check is bad" says strongbox bad 'the last run broke off'
check "strongbox: --settle takes the update all the same" ends_well "$lane" --settle strongbox
check "strongbox: and says so" says strongbox ok 'updated: another 2.0'
check "strongbox: the new programs are there" grep -qx 'another 2.0' "$root/strongbox/current/share/strongbox-lapis/versions"
check "strongbox: and are not refused" [ ! -e "$root/strongbox/update-refused" ]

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
# <seconds> As if the timer had been linked so long ago.
timer_linked() { touch -h -d "@$((EPOCHSECONDS - $1))" "$links/update-vaultwarden.timer"; }
# Without a result of an update, and past the day in which the first one comes.
start_over() {
    installed 1.9.0
    nixpkgs 1.9.0
    releases '1.9.0 1000' '1.8.0 2000'
    rm -f "${work:?}/web/running" "${root:?}/vaultwarden/update"
    timer_linked $((2 * day))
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
for mark in alpha beta.2 rc1 pre dev; do
    releases "1.10.0-$mark 500" '1.9.0 1000'
    check "nor does one that only its name marks ($mark)" says vaultwarden ok 'no stable release is newer'
done
releases '1.10.0-1 500' '1.9.0 1000'
check "another name with a dash is not passed over" says vaultwarden bad 'list of its releases cannot be read'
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

# A release that nixpkgs has, before the nightly update has come round.
there() {
    start_over
    nixpkgs 1.10.0
    releases '1.10.0 60' '1.9.0 1000'
}
waits() { says vaultwarden note 'waiting for the nightly update: Vaultwarden 1.9.0 runs, and nixpkgs has 1.10.0, which came out 2 days ago'; }
is_behind() { says vaultwarden bad 'Vaultwarden is behind: 1.9.0 runs, 1.10.0 came out 2 days ago and nixpkgs has it'; }
# <level> <seconds since> <text>
night() { result vaultwarden "$1" "$2" "$2" "$3"; }
hour=3600
there
while IFS='|' read -r level text; do
    night "$level" $((26 * hour - 60)) "$text"
    check "for 26 hours after '$level $text' it is a note" waits
    night "$level" $((26 * hour + 60)) "$text"
    check "and then bad" is_behind
done <<'CASES'
ok|the programs are the newest
note|not updated: waiting until nixpkgs has built vaultwarden-1.10.0
ok|updated: openssl 3.6.1
note|updated: openssl 3.6.1; no login was read, because bw-client-id is not sealed
CASES
while IFS='|' read -r level text; do
    night "$level" $hour "$text"
    check "after '$level $text' it is bad" is_behind
done <<'CASES'
bad|not updated: these versions failed in the service or were taken back, and are not tried again
bad|not updated: the newest programs cannot be looked up. The network may be away
bad|not updated: less than 4 GB of disk space is free
bad|not updated: the new version does not start
bad|the new programs stay although it does not get well as the service
note|not updated: the newest bitwarden-cli 2026.9.0 is older than the running 2026.11.2
note|not updated: sign-ups for the first account were open
note|went back on request to: vaultwarden 1.9.0
ok|made up
bad|the programs are the newest
note|the programs are the newest
bad|updated: made up
bad|not updated: waiting until nixpkgs has built made-up
CASES
night ok -60 'the programs are the newest'
check "after a run in the future it is bad" is_behind
timer_linked 60
for damaged in '' 'ok' "ok $EPOCHSECONDS" $'ok x 1\nthe programs are the newest' $'ok 08 1\nthe programs are the newest' \
    "ok $EPOCHSECONDS x"$'\nthe programs are the newest'; do
    echo "$damaged" >"$root/vaultwarden/update"
    check "a damaged result is no reason to wait, nor is a new timer beside it ('$damaged')" is_behind
done

# While the update runs.
night bad 60 'the last run broke off'
check "after a run that broke off it is bad" is_behind
exec {held}<"$root" && flock -s "$held"
check "also beside another check that looks at the lock" is_behind
flock "$held"
check "while the run is at work it is a note" waits
night bad 7300 'the last run broke off'
check "for two hours" is_behind
night bad 60 'not updated: made up'
check "beside another lane that is at work it is bad" is_behind
exec {held}<&-

# The first day.
there
timer_linked $((26 * hour - 60))
check "before the first night it is a note" waits
timer_linked $((26 * hour + 60))
check "and then bad" is_behind
timer_linked -60
check "a timer from the future is no reason to wait" is_behind
rm "${links:?}/update-vaultwarden.timer"
check "nor is none" is_behind
ln -s "$work/away/update-vaultwarden.timer" "$links/"
check "nor one that leads nowhere" is_behind
rm "${links:?}/update-vaultwarden.timer"
ln -s "$lapis/vaultwarden/units/update-vaultwarden.timer" "$links/"

# What the nightly update does not mend.
newest_every_night() { night ok 60 'the programs are the newest'; }
there
newest_every_night
installed 1.10.0
printf '200\n"1.9.0"' >"$work/web/running"
check "an older version that runs is bad on any day" says vaultwarden bad 'although 1.10.0 is installed'
nixpkgs 1.11.0
releases '1.11.0 60' '1.10.0 100' '1.9.0 1000'
check "also when there is one that is newer than both" says vaultwarden bad '1.9.0 runs, 1.11.0 came out 2 days ago and nixpkgs has it'
there
newest_every_night
releases '1.11.0 422' '1.10.0 60' '1.9.0 1000'
check "beside a release without a package it is a note" waits
releases '1.11.0 423' '1.10.0 60' '1.9.0 1000'
check "for 17.6 days" says vaultwarden bad '1.11.0 came out 17 days ago and nixpkgs still has no package'
releases '1.10.0 422' '1.9.0 1000'
check "a run that finds nothing every night is believed" says vaultwarden note '1.10.0, which came out 17 days ago'
releases '1.10.0 423' '1.9.0 1000'
check "for 17.6 days too" says vaultwarden bad '1.10.0 came out 17 days ago and nixpkgs has it'
nixpkgs 1.10.1
for order in '1.10.1 60,1.10.0 423' '1.10.0 423,1.10.1 60'; do
    releases "${order%,*}" "${order#*,}" '1.9.0 1000'
    check "a later release does not begin that anew ($order)" says vaultwarden bad '1.10.1 came out 2 days ago and nixpkgs has it'
done

# Lists that cannot be read.
start_over
for name in releases package; do
    echo 403 >"$work/web/$name"
    check "$name: GitHub's limit is named" says vaultwarden bad "or GitHub's limit for this address is used up"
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
