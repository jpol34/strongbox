#!/usr/bin/env bash
# Runs every *.test.sh beside this file. Exits 1 when one fails.
# A test names what it needs in its second line, as "# needs: nix".
set -u
shopt -s nullglob
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

has() {
    case "$1" in
        nix | pwsh) command -v "$1" >/dev/null ;;
        user-systemd) systemctl --user show-environment >/dev/null 2>&1 ;;
        vaultwarden)
            command -v vaultwarden >/dev/null ||
                [ -x "$HOME/.local/state/strongbox-lapis/vaultwarden/current/bin/vaultwarden" ]
            ;;
        *) return 2 ;;
    esac
}

passed=0 failed=0 skipped=0
for test in *.test.sh; do
    need=$(sed -n '2s/^# needs:[[:space:]]*//p' "$test")
    if [ -n "$need" ]; then
        has "$need"
        case $? in
            0) ;;
            2)
                echo "FAIL $test: unknown need '$need'"
                failed=$((failed + 1))
                continue
                ;;
            *)
                echo "SKIP $test: needs $need, which is not here"
                skipped=$((skipped + 1))
                continue
                ;;
        esac
    fi
    if bash "$test"; then
        echo "PASS $test"
        passed=$((passed + 1))
    else
        echo "FAIL $test"
        failed=$((failed + 1))
    fi
done

echo "Shell tests: $passed passed, $failed failed, $skipped skipped"
[ "$failed" -eq 0 ]
