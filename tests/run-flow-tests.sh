#!/bin/bash
# Tests override the installer's globals and functions after sourcing it, which
# the linter cannot see through, and use compact pass/fail one-liners.
# shellcheck disable=SC2034,SC2329,SC2015,SC1090,SC1091,SC2016,SC2012,SC2154,SC2086
# End-to-end tests of the default run (mode_enforce) for each starting state:
# switch-over from ntpd-rs (success and failed download), fresh install
# (success and failure) and maintenance.
#
# The installer is sourced and every system tool it drives (dpkg-query, apt,
# systemctl, iptables, ip, the download) is replaced by a stub that records
# calls and keeps package state in a temp dir. All file paths point into that
# temp dir, so nothing on the host is touched.
#
# Usage: tests/run-flow-tests.sh
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURES="${REPO_DIR}/tests/fixtures"
SCRIPT="${REPO_DIR}/install_and_enforce_statime.sh"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; [ $# -lt 2 ] || printf '%s\n' "$2" | sed 's/^/       /'; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
check_not() { local name="$1"; shift; if "$@"; then fail "$name"; else pass "$name"; fi; }

ROOT=""

# Builds a sandbox in ROOT. $1: which packages are installed ("ntpd-rs",
# "statime", or ""). $2: whether the download works ("ok" or "fail").
setup_sandbox() {
    ROOT="$(mktemp -d)"
    mkdir -p "$ROOT"/{config/post_main.d,etc/statime,etc/apt/preferences.d,systemd,state,legacy-state,tmp,log}
    printf '%s\n' $1 > "$ROOT/installed"
    echo "$2" > "$ROOT/download"
    : > "$ROOT/calls"
    printf '127.0.0.1 localhost\n' > "$ROOT/etc/hosts"
}

# Writes what install_and_enforce_ntpd-rs.sh leaves on a box.
add_ntpd_rs_leftovers() {
    cp "${FIXTURES}/ntpd-rs.env" "$ROOT/config/ntpd-rs.env"
    printf '#!/bin/bash\n' > "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh"
    cat >> "$ROOT/etc/hosts" <<'EOF'
# BEGIN NTPD-RS HOSTS
162.159.200.1    time.cloudflare.com
# END NTPD-RS HOSTS
EOF
    printf 'Package: ntp ntpdate systemd-timesyncd chrony ntpsec\nPin: release *\nPin-Priority: -1\n' \
        > "$ROOT/etc/apt/preferences.d/block-ntp"
    mkdir -p "$ROOT/systemd/ntpd-rs.service.d"
    echo "https://example/ntpd-rs_1.9.0-1_amd64.deb" > "$ROOT/config/ntpd-rs-installed-url"
    echo "NTPD_RS_INTERCEPT" > "$ROOT/legacy-chain"
}

# Runs mode_enforce in a subshell with everything stubbed. Prints its exit code.
run_enforce() {
    (
        # shellcheck source=../install_and_enforce_statime.sh
        source "$SCRIPT"
        set +e
        INTERACTIVE=0
        SCRIPT_NAME="install_and_enforce_statime.sh"
        CONFIG_HOME="$ROOT/config"
        ENV_FILE="$CONFIG_HOME/statime.env"
        INSTALLED_URL_FILE="$CONFIG_HOME/statime-installed-url"
        POST_MAIN_DIR="$CONFIG_HOME/post_main.d"
        HOSTS_FILE="$ROOT/etc/hosts"
        STATIME_CONFIG="$ROOT/etc/statime/statime.toml"
        APT_PIN_FILE="$ROOT/etc/apt/preferences.d/statime-block-ntp"
        SYSTEMD_DIR="$ROOT/systemd"
        STATE_DIR="$ROOT/state"
        RESTART_COUNTER_FILE="$ROOT/state/restart_counter"
        LOG_FILE="$ROOT/log/installer.log"
        TMP_BASE="$ROOT/tmp"
        LEGACY_ENV_FILES=("$CONFIG_HOME/ntpd-rs.env")
        LEGACY_APT_PIN_FILE="$ROOT/etc/apt/preferences.d/block-ntp"
        LEGACY_STATE_DIR="$ROOT/legacy-state"
        LEGACY_CONFIG_FILES=("$CONFIG_HOME/ntpd-rs-installed-url")
        trap cleanup EXIT

        check_root_owned_file() { :; }
        rec() { printf '%s\n' "$*" >> "$ROOT/calls"; }
        has_pkg() { grep -qx "$1" "$ROOT/installed"; }
        dpkg-query() {
            local pkg="${!#}"
            case "$*" in
                *'${Version}'*) has_pkg "$pkg" && printf '2.0.0~alpha.20261204-1' ;;
                *) has_pkg "$pkg" && printf 'install ok installed' ;;
            esac
            return 0
        }
        dpkg() { [ "$1" = "--print-architecture" ] && echo amd64; rec "dpkg $*"; }
        dpkg-deb() { echo "2.0.0~alpha.20261204-1"; }
        download_file() {
            rec "download $1"
            [ "$(cat "$ROOT/download")" = ok ] || return 1
            echo deb > "$2"
        }
        verify_package() { return 0; }
        sleep() { :; }
        run_apt() {
            rec "apt $*"
            local arg
            case " $* " in
                *" install "*)
                    for arg in "$@"; do
                        if [ "$arg" = "ntpd-rs-" ]; then
                            sed -i '/^ntpd-rs$/d' "$ROOT/installed"
                        fi
                    done
                    echo statime >> "$ROOT/installed"
                    ;;
            esac
        }
        fake_systemctl() { rec "systemctl $*"; [ "$1" != "is-active" ] || [ -f "$ROOT/active" ]; }
        fake_iptables() {
            rec "iptables $*"
            case "$*" in
                "-t nat -S NTPD_RS_INTERCEPT") [ -f "$ROOT/legacy-chain" ] ;;
                "-t nat -X NTPD_RS_INTERCEPT") rm -f "$ROOT/legacy-chain" ;;
                "-t nat -C "*) return 1 ;;
            esac
            return 0
        }
        SYSTEMCTL=fake_systemctl
        IPTABLES=fake_iptables
        IP6TABLES=fake_iptables
        discover_network() {
            LAN_IFACES=(br0); LAN_V4_ADDRS=(192.168.1.1); LAN_V6_TARGET=()
        }

        mode_enforce ""
    ) >/dev/null 2>&1
    echo $?
}

called() { grep -q -- "$1" "$ROOT/calls"; }

echo "== switch-over from ntpd-rs"
setup_sandbox "ntpd-rs" ok
add_ntpd_rs_leftovers
rc="$(run_enforce)"
check "exits 0" [ "$rc" = 0 ]
check "statime installed and ntpd-rs removed in one apt call" \
    grep -qE '^apt .*install .*statime_2\.0\.0\.alpha\.20261204-1_amd64\.deb ntpd-rs-$' "$ROOT/calls"
check "statime is installed" grep -qx statime "$ROOT/installed"
check_not "ntpd-rs is gone" grep -qx ntpd-rs "$ROOT/installed"
check "old hook disabled" test -f "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh.disabled"
check_not "old hook no longer enabled" test -e "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh"
check "statime.env migrated from ntpd-rs.env" grep -q '^# Migrated from ' "$ROOT/config/statime.env"
check "ntpd-rs.env kept for rollback" test -f "$ROOT/config/ntpd-rs.env"
check_not "ntpd-rs hosts block removed" grep -q 'NTPD-RS HOSTS' "$ROOT/etc/hosts"
check "statime hosts block written" grep -q '^# BEGIN STATIME HOSTS$' "$ROOT/etc/hosts"
check "pinned IP from migrated env" grep -qE '^162\.159\.200\.1 +time\.cloudflare\.com$' "$ROOT/etc/hosts"
check_not "old apt pin removed" test -e "$ROOT/etc/apt/preferences.d/block-ntp"
check "new apt pin blocks ntpd-rs" grep -q '^Package: ntpd-rs ' "$ROOT/etc/apt/preferences.d/statime-block-ntp"
check_not "ntpd-rs unit override removed" test -e "$ROOT/systemd/ntpd-rs.service.d"
check "statime unit override written" grep -q '^Restart=on-failure$' "$ROOT/systemd/statime.service.d/override.conf"
check_not "legacy NAT chain removed" test -e "$ROOT/legacy-chain"
check "STATIME_INTERCEPT redirect added" called 'iptables -t nat -A STATIME_INTERCEPT -i br0 -p udp --dport 123 -j REDIRECT --to-ports 123'
check "ntpd-rs masked" called 'systemctl mask ntpd-rs.service'
check "statime (re)started" called 'systemctl restart statime'
check_not "ntpd-rs installed-url file removed" test -e "$ROOT/config/ntpd-rs-installed-url"
if out="$(python3 "${REPO_DIR}/tests/check_statime_toml.py" "$ROOT/etc/statime/statime.toml" 2>&1)"; then
    pass "statime.toml written and valid ($out)"
else
    fail "statime.toml written and valid" "$out"
fi
check "statime.toml has the migrated pool" grep -q '^address = "srv.sectime.org."$' "$ROOT/etc/statime/statime.toml"
hook_line="$(grep -n 'install_and_enforce_ntpd-rs' "$ROOT/log/installer.log" | head -n1 | cut -d: -f1)"
apt_line="$(grep -n 'statime 2.0.0~alpha.20261204-1 installed' "$ROOT/log/installer.log" | head -n1 | cut -d: -f1)"
check "hook disabled only after statime was installed" [ -n "$hook_line" ] && [ -n "$apt_line" ] && [ "$apt_line" -lt "$hook_line" ]
rm -rf "$ROOT"

echo "== switch-over postponed when the statime package is unavailable"
setup_sandbox "ntpd-rs" fail
add_ntpd_rs_leftovers
rc="$(run_enforce)"
check "exits 0 (boot must not fail)" [ "$rc" = 0 ]
check_not "no apt call" called '^apt '
check "ntpd-rs still installed" grep -qx ntpd-rs "$ROOT/installed"
check "old hook still enabled" test -f "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh"
check "ntpd-rs hosts block untouched" grep -q '^# BEGIN NTPD-RS HOSTS$' "$ROOT/etc/hosts"
check "old apt pin untouched" test -f "$ROOT/etc/apt/preferences.d/block-ntp"
check "ntpd-rs unit override untouched" test -d "$ROOT/systemd/ntpd-rs.service.d"
check "legacy NAT chain untouched" test -e "$ROOT/legacy-chain"
check_not "no services masked" called 'systemctl mask'
check_not "no statime.toml written" test -e "$ROOT/etc/statime/statime.toml"
check "postponement logged" grep -q 'Switch-over postponed' "$ROOT/log/installer.log"
rm -rf "$ROOT"

echo "== fresh install"
setup_sandbox "" ok
rc="$(run_enforce)"
check "exits 0" [ "$rc" = 0 ]
check "default statime.env created" cmp -s "$ROOT/config/statime.env" <("$SCRIPT" --print-default-env)
check "apt install without ntpd-rs removal" grep -qE '^apt .*install .*statime_.*_amd64\.deb$' "$ROOT/calls"
check "statime.toml has the 6 default servers" [ "$(grep -c '^type = "ntp"$' "$ROOT/etc/statime/statime.toml")" = 7 ]
rm -rf "$ROOT"

echo "== fresh install with no package available"
setup_sandbox "" fail
rc="$(run_enforce)"
check "exits non-zero (nothing to fall back on)" [ "$rc" != 0 ]
check_not "no services masked" called 'systemctl mask'
rm -rf "$ROOT"

echo "== maintenance"
setup_sandbox "statime" ok
"$SCRIPT" --print-default-env > "$ROOT/config/statime.env"
echo "https://github.com/pendulum-project/ntpd-rs/releases/download/v2.0.0-alpha.20261204/statime_2.0.0.alpha.20261204-1_amd64.deb" \
    > "$ROOT/config/statime-installed-url"
touch "$ROOT/active"
rc="$(run_enforce)"
check "exits 0" [ "$rc" = 0 ]
check_not "no download when the configured package is installed" called '^download '
check_not "no apt install" grep -q '^apt .*install' "$ROOT/calls"
check "config applied" test -f "$ROOT/etc/statime/statime.toml"
: > "$ROOT/calls"
rc="$(run_enforce)"
check "second run exits 0" [ "$rc" = 0 ]
check_not "unchanged config does not restart statime" called 'systemctl restart statime'
check "intercept rules re-applied" called 'iptables -t nat -A STATIME_INTERCEPT'
rm -rf "$ROOT"

echo "== stray ntpd-rs hook re-enabled while statime is installed"
setup_sandbox "statime" ok
"$SCRIPT" --print-default-env > "$ROOT/config/statime.env"
printf '#!/bin/bash\n' > "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh"
rc="$(run_enforce)"
check "exits 0" [ "$rc" = 0 ]
check "hook disabled again" test -f "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh.disabled"
rm -rf "$ROOT"

echo
echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
