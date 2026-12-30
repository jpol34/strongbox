#!/usr/bin/env bash
# install.sh [--dry-run] <shared|strongbox|vaultwarden|tunnel>
# Builds the lane's programs and links and starts its units, for this user only. `shared` goes
# first. --dry-run says what would change; Nix may still download package descriptions into its
# own store and cache. A service that needs a restart is named and never restarted.
#
# <lane>/settings names the lines that config.env must have, one per line.
set -uo pipefail
export LC_ALL=C

modules='Microsoft.PowerShell.SecretManagement 1.1.2
Microsoft.PowerShell.SecretStore 1.0.6
Pode 2.14.1'

fail() {
    echo "install.sh: $1" >&2
    exit "${2:-1}"
}
usage() { fail 'usage: install.sh [--dry-run] <shared|strongbox|vaultwarden|tunnel>' 2; }

dry='' lane=''
for argument in "$@"; do
    case "$argument" in
        --dry-run) dry=1 ;;
        shared | strongbox | vaultwarden | tunnel)
            [ -z "$lane" ] || usage
            lane=$argument
            ;;
        *) usage ;;
    esac
done
[ -n "$lane" ] || usage

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
root=$HOME/.local/state/strongbox-lapis
state=$root/$lane
config=$HOME/.config/strongbox-lapis/config.env
links=$HOME/.config/systemd/user

changes=0
# Says one change. Succeeds when it is to be made.
change() {
    changes=$((changes + 1))
    if [ -n "$dry" ]; then
        echo "would $1"
        return 1
    fi
    echo "$1"
}

# Checks that need nothing but this device.

[ -f "$config" ] || fail "$config is missing. Nothing was changed"
if [ -f "$here/$lane/settings" ]; then
    while read -r setting; do
        [ -n "$setting" ] || continue
        grep -qE "^$setting=[\"']?[^\"'[:space:]]" "$config" ||
            fail "$config does not set $setting. Nothing was changed"
    done <"$here/$lane/settings"
fi

if [ "$lane" != shared ] && [ ! -e "$root/shared/current/bin" ]; then
    fail "the programs of shared are not here. Run install.sh shared first. Nothing was changed"
fi

if [ "$lane" != tunnel ]; then
    lock=$state/flake.lock
    [ -e "$lock" ] || lock=$here/flake.lock
    [ -f "$lock" ] || fail "$lock is missing. Nothing was changed"
fi

no_open_update() {
    ! grep -qs '^open ' "$HOME/.local/share/strongbox-lapis/$lane.updates/"*/state ||
        fail "an update of $lane runs or broke off. Wait for its end, or run $here/shared/update-lane --settle $lane. Nothing was changed"
}
no_open_update

places=("$HOME")
[ ! -d /nix/store ] || places+=(/nix/store)
free=$(df --output=avail -B1 "${places[@]}" | tail -n +2 | sort -n | head -n 1)
[ "${free:-0}" -ge $((3 * 1024 ** 3)) ] ||
    fail "less than 3 GB is free. Nothing was changed"

shopt -s nullglob
units=("$here/$lane/units/"*)
shopt -u nullglob
ask() { systemctl --user "$@" 2>/dev/null; }
# The units that systemd answers for: a template itself has no state, only its instances do.
instances() {
    case "$1" in
        *@.*) ask list-units --plain --no-legend --full --state=active,reloading "${1/@./@*.}" | awk '{ print $1 }' ;;
        *) echo "$1" ;;
    esac
}
for unit in ${units[@]+"${units[@]}"}; do
    name=${unit##*/}
    link=$links/$name
    if [ -e "$link" ] || [ -L "$link" ]; then
        # A link into another checkout of this repo is ours too.
        [[ -L $link && $(readlink "$link") == */deploy/lapis/$lane/units/$name ]] ||
            fail "$link is not from this repo. Nothing was changed"
    fi
    loaded=$(ask show -p FragmentPath --value "${name/@./@x.}") ||
        fail 'systemctl --user does not answer. Nothing was changed'
    [[ -z $loaded || $loaded == "$link" || $loaded == */deploy/lapis/$lane/units/$name ]] ||
        fail "this device has another $name, $loaded. Nothing was changed"
done

# One run at a time for all lanes.
if [ -z "$dry" ]; then
    mkdir -p "$root" && exec {running}<"$root" && flock "$running" || fail "cannot write in $root"
    # One may have begun while this waited, and been killed.
    no_open_update
fi

# The programs.

stage=''
clean_up() {
    [ -z "$stage" ] || rm -rf "${stage:?}"
    [ -n "$dry" ] || rm -f "$state/next"
}
trap clean_up EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

flakes() { nix --extra-experimental-features 'nix-command flakes' "$@"; }

# A pre-release, as 1.2-rc1, comes before its release. sort does so only with a tilde.
older_programs() {
    local name version next
    while read -r name version; do
        next=$(awk -v name="$name" '$1 == name { print $2 }' <<<"$2")
        [ -n "$next" ] || continue
        [ "$(printf '%s\n' "$version" "$next" | tr - '~' | sort -V | tail -n 1)" = "$(tr - '~' <<<"$next")" ] ||
            echo "$name $next is older than the running $version"
    done <<<"$1"
}

new_set=''
if [ "$lane" != tunnel ]; then
    stage=$(mktemp -d) && cp "$here/flake.nix" "$stage/flake.nix" && cp "$lock" "$stage/flake.lock" ||
        fail 'cannot write a temporary folder. Nothing was changed'
    flake=path:$stage#$lane
    path=$(flakes eval --raw --no-update-lock-file "$flake.outPath") && [ -n "$path" ] &&
        versions=$(flakes eval --raw --no-update-lock-file "$flake.versions") ||
        fail "Nix cannot read the set $lane from $lock. Nothing was changed"

    current=$(readlink -f "$state/current") || current=''
    if [ -e "$state/current" ]; then
        running_versions=$(cat "$state/current/share/strongbox-lapis/versions") ||
            fail "$state/current does not say its versions. Nothing was changed"
        older=$(older_programs "$running_versions" "$versions")
        [ -z "$older" ] || fail "$older. Nothing was changed"
    fi

    if [ "$current" != "$path" ] || [ ! -e "$state/current" ]; then
        new_set=1
        if change "build the set $lane into $state/current:"; then
            mkdir -p "$state" &&
                flakes build --no-update-lock-file --out-link "$state/next" "$flake" ||
                fail "the set $lane was not built. The running set and the units stay as they were"
        else
            flakes build --no-update-lock-file --no-link --dry-run "$flake" ||
                fail "the set $lane cannot be built"
        fi
        sed 's/^/    /' <<<"$versions"
    fi
fi

if [ "$lane" = shared ]; then
    while read -r name version; do
        manifest=${XDG_DATA_HOME:-$HOME/.local/share}/powershell/Modules/$name/$version/$name.psd1
        [ ! -f "$manifest" ] || continue
        change "install the PowerShell module $name $version" || continue
        "$path/bin/pwsh" -NoProfile -NonInteractive -Command "\$ErrorActionPreference = 'Stop'; \$ProgressPreference = 'SilentlyContinue'; Install-PSResource -Name $name -Version '[$version]' -Repository PSGallery -Scope CurrentUser -TrustRepository -SkipDependencyCheck" </dev/null &&
            [ -f "$manifest" ] ||
            fail "the PowerShell module $name was not installed. The running set and the units stay as they were"
    done <<<"$modules"
fi

# The link is made by Nix itself, because its clean-up spares only links that Nix has recorded.
if [ -n "$new_set" ] && [ -z "$dry" ]; then
    flakes build --out-link "$state/current" "$path" ||
        fail "$state/current cannot be put in place"
fi

# The units.

new=() replaced=()
reload=''
for unit in ${units[@]+"${units[@]}"}; do
    name=${unit##*/}
    if [ "$(readlink "$links/$name")" != "$unit" ]; then
        new+=("$name")
        [ ! -L "$links/$name" ] || replaced+=("$name")
        reload=1
        change "link $links/$name to $unit" || continue
        mkdir -p "$links" && ln -sfn "$unit" "$links/$name" || fail "cannot link $links/$name"
        continue
    fi
    for instance in $(instances "$name"); do
        [ "$(ask show -p NeedDaemonReload --value "$instance")" != yes ] || reload=1
    done
done
if [ -n "$reload" ] && change 'let systemd read the units again'; then
    systemctl --user daemon-reload || fail 'systemd did not read the units again'
fi

failed=()
in_list() { [[ " ${*:2} " == *" $1 "* ]]; }
for unit in ${units[@]+"${units[@]}"}; do
    name=${unit##*/}
    # Others are started by the units that name them. A template has no instance to start.
    [[ $name != *@.* ]] && grep -qs '^\[Install\]' "$unit" || continue
    if in_list "$name" ${new[@]+"${new[@]}"} || [ "$(ask is-enabled "$name")" != enabled ]; then
        change "enable and start $name" || continue
        # Without --force, systemd refuses to replace what it linked for another checkout.
        force=''
        ! in_list "$name" ${replaced[@]+"${replaced[@]}"} || force=--force
        systemctl --user enable $force --now "$name" || failed+=("$name")
        continue
    fi
    case $(ask is-active "$name") in
        active | activating | reloading) ;;
        *)
            # A oneshot that has ended is not active.
            grep -q '^Type=oneshot' "$unit" && [ "$(ask is-active "$name")" != failed ] && continue
            change "start $name" || continue
            systemctl --user start "$name" || failed+=("$name")
            ;;
    esac
done
# The services that started before their programs or their unit file came. Start scripts take
# programs from their own lane and from shared, so a run for shared looks at every lane.
micros() { stat -c %.6Y "$@" 2>/dev/null | tr -d . ; }
# %6N is wrong in the date of Ubuntu 26.04 (uutils), which drops the leading zeros.
started_micros() {
    local text nanos
    text=$(ask show --timestamp=us+utc -p ExecMainStartTimestamp --value "$1") && [ -n "$text" ] &&
        nanos=$(date -d "$text" +%s%N 2>/dev/null) && [[ $nanos =~ ^[0-9]{19}$ ]] && echo "${nanos%???}"
}
due=''
restart_due() {
    due=1
    echo "restart due: $1"
}
service_files=("$here/$lane/units/"*.service)
[ "$lane" != shared ] || service_files=("$here"/*/units/*.service)
for unit in "${service_files[@]}"; do
    [ -e "$unit" ] || continue
    name=${unit##*/}
    of_lane=${unit%/units/*}
    of_lane=${of_lane##*/}
    [ "$(readlink "$links/$name")" = "$unit" ] || in_list "$name" ${replaced[@]+"${replaced[@]}"} || continue
    newest=$(micros "$unit" "$links/$name" "$root/shared/current" "$root/$of_lane/current" | sort -n | tail -n 1)
    found=$(instances "$name") || {
        restart_due "$name may run older programs or an older unit file, systemd does not say which instances run"
        continue
    }
    for instance in $found; do
        case $(ask is-active "$instance") in
            active | reloading | refreshing) ;;
            inactive | failed | activating | deactivating | maintenance) continue ;;
            *)
                restart_due "$instance may run older programs or an older unit file, systemd does not say whether it runs"
                continue
                ;;
        esac
        started=$(started_micros "$instance") || {
            restart_due "$instance may run older programs or an older unit file, systemd does not say when it started"
            continue
        }
        # In a dry run the new set and the new links have no time yet.
        if [ "$started" -lt "$newest" ] ||
            { [ -n "$dry" ] && { [ -n "$new_set" ] || in_list "$name" ${replaced[@]+"${replaced[@]}"}; }; }; then
            restart_due "$instance runs older programs or an older unit file until it is restarted"
        fi
    done
done

[ ${#failed[@]} -eq 0 ] || fail "not started: ${failed[*]}. See journalctl --user -u <name>"

[ "$changes" -gt 0 ] || [ -n "$due" ] || echo "$lane: nothing to change"
