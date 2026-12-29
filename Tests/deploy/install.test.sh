#!/usr/bin/env bash
# Runs install.sh from a made-up checkout, with stand-ins for nix, systemctl, df and pwsh.
# A made-up lock file has one line per program: <lane> <program> <version>.
set -u
installer=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/lapis" && pwd)/install.sh

work=$(mktemp -d) || exit 1
trap 'rm -rf "${work:?}"' EXIT
mkdir "$work/tools" "$work/tmp"
export WORK=$work TMPDIR=$work/tmp
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME

# FAKE_NIX=broken fails to build.
cat >"$work/tools/nix" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$WORK/nix.log"
command='' installable='' link='' dry=''
while [ $# -gt 0 ]; do
    case "$1" in
        --extra-experimental-features) shift ;;
        --out-link) link=$2; shift ;;
        --dry-run) dry=1 ;;
        --*) ;;
        *) if [ -z "$command" ]; then command=$1; else installable=$1; fi ;;
    esac
    shift
done
if [[ $installable == path:* ]]; then
    folder=${installable#path:} attribute=${installable#*#}
    folder=${folder%%#*} lane=${attribute%%.*}
    [ -f "$folder/flake.nix" ] || exit 1
    versions=$(sed -n "s/^$lane //p" "$folder/flake.lock") || exit 1
    path=$WORK/store/$(printf '%s' "$lane $versions" | sha256sum | cut -c1-12)-$lane
fi
case "$command $installable" in
    'eval '*.outPath) printf '%s' "$path" ;;
    'eval '*.versions) printf '%s\n' "$versions" ;;
    'build '*)
        [ -z "$dry" ] || exit 0
        [ "${FAKE_NIX:-}" != broken ] || { echo 'error: made-up build failure' >&2; exit 1; }
        if [[ $installable != path:* ]]; then
            path=$installable
            [ -d "$path" ] || exit 1
        elif [ ! -d "$path" ]; then
            mkdir -p "$path/bin" "$path/share/strongbox-lapis"
            printf '%s\n' "$versions" >"$path/share/strongbox-lapis/versions"
            cp "$WORK/tools/fake-pwsh" "$path/bin/pwsh"
        fi
        [ -z "$link" ] || ln -sfn "$path" "$link"
        ;;
    *) exit 1 ;;
esac
STUB

# FAKE_PWSH=broken installs nothing.
cat >"$work/tools/fake-pwsh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$WORK/pwsh.log"
[ "${FAKE_PWSH:-}" != broken ] || exit 1
[[ $* =~ -Name\ ([A-Za-z.]+)\ -Version\ \'\[([0-9.]+)\]\' ]] || exit 1
folder=$HOME/.local/share/powershell/Modules/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}
mkdir -p "$folder" && : >"$folder/${BASH_REMATCH[1]}.psd1"
STUB

# FAKE_SYSTEMCTL: absent answers nothing, no-start starts nothing.
cat >"$work/tools/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$WORK/systemctl.log"
[ "${FAKE_SYSTEMCTL:-}" != absent ] || { echo 'Failed to connect to bus' >&2; exit 1; }
[ "$1" = --user ] || exit 1
state=$HOME/systemd
command=$2 unit=${!#}
start() {
    [ "${FAKE_SYSTEMCTL:-}" != no-start ] || exit 1
    grep -q '^Type=oneshot' "$HOME/.config/systemd/user/$unit" || : >"$state/active-$unit"
}
case "$command" in
    show)
        case "$*" in
            *FragmentPath*)
                if [ -e "$state/fragment-$unit" ]; then cat "$state/fragment-$unit"
                elif [ -e "$HOME/.config/systemd/user/$unit" ]; then echo "$HOME/.config/systemd/user/$unit"
                else echo; fi
                ;;
            *NeedDaemonReload*) if [ -e "$state/changed-$unit" ]; then echo yes; else echo no; fi ;;
            *) exit 1 ;;
        esac
        ;;
    is-enabled) if [ -e "$state/enabled-$unit" ]; then echo enabled; else echo linked; exit 1; fi ;;
    is-active) if [ -e "$state/active-$unit" ]; then echo active; else echo inactive; exit 3; fi ;;
    daemon-reload) rm -f "$state"/changed-* ;;
    enable) : >"$state/enabled-$unit"; [[ $* != *--now* ]] || start ;;
    start) start ;;
    *) exit 1 ;;
esac
STUB
cat >"$work/tools/df" <<'STUB'
#!/usr/bin/env bash
printf ' Avail\n%s\n' "${FREE:-9000000000}"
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
unit() { printf '%s\n' "$2" >"$repo/$lane/units/$1"; }
fresh() {
    HOME=$(mktemp -d "$work/home.XXXXXX") || exit 1
    export HOME
    checkout=$(mktemp -d "$work/a checkout.XXXXXX") || exit 1
    repo=$checkout/deploy/lapis
    mkdir -p "$repo/shared/units" "$repo/vaultwarden/units" "$repo/tunnel/units"
    cp "$installer" "$repo/install.sh"
    echo '{ }' >"$repo/flake.nix"
    lock "$repo/flake.lock" 1.10.0
    echo DOMAIN >"$repo/vaultwarden/settings"
    lane=shared
    unit made-up-health.service $'[Service]\nType=oneshot\nExecStart=/bin/true'
    unit made-up-health.timer $'[Timer]\nOnCalendar=daily\n[Install]\nWantedBy=timers.target'
    lane=vaultwarden
    unit made-up-server.service $'[Service]\nExecStart=/bin/true\n[Install]\nWantedBy=default.target'
    unit made-up-once.service $'[Service]\nType=oneshot\nExecStart=/bin/true\n[Install]\nWantedBy=default.target'
    unit made-up-copy@.service $'[Service]\nExecStart=/bin/true\n[Install]\nWantedBy=default.target'
    lane=tunnel
    unit made-up-tunnel.service $'[Service]\nExecStart=/bin/true\n[Install]\nWantedBy=default.target'
    state=$HOME/.local/state/strongbox-lapis
    links=$HOME/.config/systemd/user
    modules=$HOME/.local/share/powershell/Modules
    mkdir -p "$HOME/.config/strongbox-lapis" "$HOME/systemd"
    config=$HOME/.config/strongbox-lapis/config.env
    echo 'DOMAIN=https://vault.example' >"$config"
    forget
}
forget() { : >"$work/nix.log"; : >"$work/systemctl.log"; : >"$work/pwsh.log"; }
# lock <file> <version of vaultwarden>
lock() { printf '%s\n' 'shared powershell 7.7.1' 'shared age 1.4.0' "vaultwarden vaultwarden $2" 'vaultwarden sqlite 3.54.1' >"$1"; }
run() {
    "$@" >"$work/out" 2>"$work/err"
    code=$?
}
install() { run bash "$repo/install.sh" "$@"; }
exits() { [ "$code" -eq "$1" ]; }
says() { grep -qF -- "$1" "$work/err"; }
prints() { grep -qF -- "$1" "$work/out"; }
called() { grep -qF -- "$2" "$work/$1.log"; }
tree() { find "$HOME" "$checkout" -printf '%p %y %m %T@ %l\n' | sort; }
same_tree() { [ "$(tree)" = "$before" ]; }
only_asked() { not grep -qvE '^--user (show|is-enabled|is-active) ' "$work/systemctl.log"; }
built_nothing() { [ -z "$(grep ' build ' "$work/nix.log" | grep -v -- '--dry-run')" ]; }
has_version() { grep -qxF "$2" "$state/$1/current/share/strongbox-lapis/versions"; }
links_to() { [ "$(readlink "$links/$1")" = "$repo/$2/units/$1" ]; }
enabled() { [ -e "$HOME/systemd/enabled-$1" ]; }
active() { [ -e "$HOME/systemd/active-$1" ]; }
no_leftover() { [ -z "$(ls -A "$TMPDIR")" ] && [ -z "$(find "$HOME" -name next)" ]; }
refused_untouched() {
    check "$1: it fails" exits 1
    check "$1: it says why" says "$2"
    check "$1: nothing changes" same_tree
    check "$1: systemctl is only asked" only_asked
    check "$1: nothing is built" built_nothing
}

fresh
before=$(tree)
for arguments in '' 'other' 'shared tunnel' '--unknown shared' '../shared'; do
    # shellcheck disable=SC2086
    install $arguments
    check "'$arguments' is refused" exits 2
done
check "a wrong call changes nothing" same_tree

install --dry-run shared
check "dry run: it succeeds" exits 0
check "dry run: nothing changes" same_tree
check "dry run: systemctl is only asked" only_asked
check "dry run: nothing is built" built_nothing
check "dry run: no PowerShell runs" [ ! -s "$work/pwsh.log" ]
check "dry run: it names the set" prints 'would build the set shared'
check "dry run: it names a program with its version" prints 'powershell 7.7.1'
check "dry run: it names a module" prints 'would install the PowerShell module Pode'
check "dry run: it names a link" prints "would link $links/made-up-health.timer"
check "dry run: it names what starts" prints 'would enable and start made-up-health.timer'
check "dry run: no temporary file" no_leftover

install shared
check "shared: it succeeds" exits 0
check "shared: the set is in place" has_version shared 'powershell 7.7.1'
check "shared: current is made by nix, so clean-up spares it" called nix "--out-link $state/shared/current"
check "shared: the units are linked" links_to made-up-health.service shared
check "shared: the timer is linked" links_to made-up-health.timer shared
check "shared: systemd reads them again" called systemctl 'daemon-reload'
check "shared: the timer is enabled" enabled made-up-health.timer
check "shared: the timer runs" active made-up-health.timer
check "shared: a unit without [Install] is not enabled" not enabled made-up-health.service
check "shared: SecretManagement" [ -e "$modules/Microsoft.PowerShell.SecretManagement/1.1.2" ]
check "shared: SecretStore" [ -e "$modules/Microsoft.PowerShell.SecretStore/1.0.6" ]
check "shared: Pode" [ -e "$modules/Pode/2.14.1" ]
check "shared: no temporary file" no_leftover
check "shared: the checkout stays as it is" [ -z "$(find "$checkout" -newer "$work/pwsh.log" -type f)" ]

forget
before=$(tree)
install shared
check "twice: it succeeds" exits 0
check "twice: nothing changes" same_tree
check "twice: systemctl is only asked" only_asked
check "twice: nothing is built" built_nothing
check "twice: it says so" prints 'nothing to change'

install vaultwarden
check "vaultwarden: it succeeds" exits 0
check "vaultwarden: the server runs" active made-up-server.service
check "vaultwarden: a template is linked" links_to made-up-copy@.service vaultwarden
check "vaultwarden: a template is not enabled" not enabled made-up-copy@.service
check "vaultwarden: the modules belong to shared" not called pwsh Install
forget
before=$(tree)
install vaultwarden
check "a oneshot that has ended is not started again" only_asked
check "and nothing changes" same_tree

rm "$HOME/systemd/active-made-up-server.service"
install vaultwarden
check "a stopped service is started again" active made-up-server.service
: >"$HOME/systemd/changed-made-up-server.service"
forget
install vaultwarden
check "a changed unit is read again" called systemctl daemon-reload

lock "$state/vaultwarden/flake.lock" 1.11.0
install vaultwarden
check "a newer device lock wins" has_version vaultwarden 'vaultwarden 1.11.0'
check "a running service is not restarted behind its data" not called systemctl restart
check "and the message names it" prints 'made-up-server.service still runs the older programs'
install vaultwarden
check "a second install keeps the newer version" has_version vaultwarden 'vaultwarden 1.11.0'
lock "$state/vaultwarden/flake.lock" 1.9.0
forget
before=$(tree)
install vaultwarden
refused_untouched "an older device lock" 'vaultwarden 1.9.0 is older than the running 1.11.0'
install --dry-run vaultwarden
refused_untouched "an older device lock, dry run" 'vaultwarden 1.9.0 is older than the running 1.11.0'
rm "$state/vaultwarden/flake.lock"
before=$(tree)
install vaultwarden
refused_untouched "an older lock in the checkout" 'vaultwarden 1.10.0 is older than the running 1.11.0'

install tunnel
check "tunnel: it succeeds" exits 0
check "tunnel: it runs" active made-up-tunnel.service
check "tunnel: it has no set of its own" [ ! -e "$state/tunnel" ]

fresh
before=$(tree)
for lane in strongbox vaultwarden tunnel; do
    install $lane
    refused_untouched "$lane before shared" 'install.sh shared'
done

fresh
FAKE_NIX=broken install shared
check "a failed build fails" exits 1
check "a failed build links nothing" [ ! -e "$links" ]
check "a failed build leaves no set" [ ! -e "$state/shared/current" ]
check "after a failed build systemctl is only asked" only_asked
check "a failed build leaves no temporary file" no_leftover
FAKE_PWSH=broken install shared
check "a module that does not install fails" exits 1
check "it is named" says 'Microsoft.PowerShell.SecretManagement'
check "and links nothing" [ ! -e "$links" ]
check "and leaves no set" [ ! -e "$state/shared/current" ]
FAKE_SYSTEMCTL=no-start install shared
check "a unit that does not start fails" exits 1
check "it is named" says 'made-up-health.timer'
install shared
check "the next run finishes it" active made-up-health.timer
lock "$repo/flake.lock" 1.10.0
sed -i 's/age 1.4.0/age 1.5.0/' "$repo/flake.lock"
FAKE_NIX=broken install shared
check "a failed build leaves the running set" has_version shared 'age 1.4.0'
install shared
check "a newer lock in the checkout is taken" has_version shared 'age 1.5.0'

fresh
install shared
forget
before=$(tree)
FREE=3000000000 install vaultwarden
refused_untouched "too little space" 'free'
FAKE_SYSTEMCTL=absent install vaultwarden
refused_untouched "systemd does not answer" 'systemctl --user'
echo "/usr/lib/systemd/user/made-up-server.service" >"$HOME/systemd/fragment-made-up-server.service"
before=$(tree)
install vaultwarden
refused_untouched "a unit of that name from elsewhere" 'made-up-server.service'
rm "$HOME/systemd/fragment-made-up-server.service"
echo "somebody else's" >"$links/made-up-server.service"
before=$(tree)
install vaultwarden
refused_untouched "somebody else's file" 'made-up-server.service'
ln -sfn /somewhere/else.service "$links/made-up-server.service"
before=$(tree)
install vaultwarden
refused_untouched "somebody else's link" 'made-up-server.service'
rm "$links/made-up-server.service"

for wrong in '' 'OTHER=x' 'DOMAIN=' 'DOMAIN=""' '#DOMAIN=x' 'NOT_DOMAIN=x'; do
    echo "$wrong" >"$config"
    before=$(tree)
    install vaultwarden
    refused_untouched "config.env with '$wrong'" 'DOMAIN'
done
rm "$config"
before=$(tree)
install vaultwarden
refused_untouched "no config.env" "config.env"
install shared
refused_untouched "no config.env for shared" "config.env"

fresh
rm "$repo/flake.lock"
before=$(tree)
install shared
refused_untouched "no lock file" 'flake.lock'

fresh
install shared
mv "$checkout" "$checkout moved"
checkout="$checkout moved"
repo=$checkout/deploy/lapis
install shared
check "a moved checkout is linked again" links_to made-up-health.timer shared
check "and its units are enabled from there" called systemctl 'enable --force'

check "Nix's clean-up is never run" not grep -qE 'collect-garbage|store gc|profile' "$work/nix.log" "$installer"
echo "  $passed checks passed, $failed failed"
[ "$failed" -eq 0 ]
