#!/bin/bash
# Tests override the installer's globals and functions after sourcing it, which
# the linter cannot see through, and use compact pass/fail one-liners.
# shellcheck disable=SC2034,SC2329,SC2317,SC2015,SC1090,SC1091,SC2016,SC2012,SC2154,SC2086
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
# $3: the installed statime version (and that of the package on offer).
setup_sandbox() {
    ROOT="$(mktemp -d)"
    mkdir -p "$ROOT"/{config/post_main.d,etc/statime,etc/apt/preferences.d,systemd,state,legacy-state,tmp,log}
    printf '%s\n' $1 > "$ROOT/installed"
    echo "$2" > "$ROOT/download"
    : > "$ROOT/calls"
    printf '127.0.0.1 localhost\n' > "$ROOT/etc/hosts"
    printf '%s' "${3:-2.0.0~beta.20261224-1}" | tee "$ROOT/version" > "$ROOT/deb-version"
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
    printf '[Service]\nRestart=on-failure\n' > "$ROOT/systemd/ntpd-rs.service.d/override.conf"
    printf '[Service]\nNoNewPrivileges=yes\n' > "$ROOT/systemd/ntpd-rs.service.d/10-sandbox.conf"
    echo "fd12:3456:789a" > "$ROOT/config/ntpd-rs-ipv6-ula-prefix"
    echo "br0 fd12:3456:789a:1::123" > "$ROOT/legacy-state/static-ula"
    echo "*nat" > "$ROOT/legacy-state/intercept.v4"
    printf '5 5 * * * /home/pi/other.sh\n1 2 3 * * sudo x --verify-sources --notify # ntpd-rs-nts-for-firewalla\n' > "$ROOT/config/user_crontab"
    echo "https://example/ntpd-rs_1.9.0-1_amd64.deb" > "$ROOT/config/ntpd-rs-installed-url"
    echo "NTPD_RS_INTERCEPT" > "$ROOT/legacy-chain"
}

# Runs mode_enforce in a subshell with everything stubbed. Prints its exit code.
run_enforce() {
    (
        # shellcheck source=../install_and_enforce_statime.sh
        source "$SCRIPT"    # leaves set -euo pipefail on, as in a real run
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
        SCRIPT_PATH="$POST_MAIN_DIR/install_and_enforce_statime.sh"
        USER_CRONTAB="$CONFIG_HOME/user_crontab"
        ULA_PREFIX_FILE="$CONFIG_HOME/statime-ipv6-ula-prefix"
        LAST_GOOD_CONFIG="$STATE_DIR/statime.toml.last-good"
        INTERCEPT_V4_FILE="$STATE_DIR/intercept.v4"
        INTERCEPT_V6_FILE="$STATE_DIR/intercept.v6"
        PURGE_MEMO_FILE="$STATE_DIR/purge-skipped"
        SANDBOX_MEMO_FILE="$STATE_DIR/sandbox-skipped"
        STATIC_ULA_FILE="$STATE_DIR/static-ula"
        APPLIED_ENV_FILE="$STATE_DIR/applied-env.sha256"
        RESTART_COUNTER_FILE="$ROOT/state/restart_counter"
        PENDING_RESTART_FILE="$ROOT/state/restart_pending"
        PARKED_HOOKS_FILE="$CONFIG_HOME/statime-parked-ntpd-rs-hooks"
        LOG_FILE="$ROOT/log/installer.log"
        DEB_BASE="$ROOT/log"
        TMP_BASE="$ROOT/tmp"
        LEGACY_ENV_FILES=("$CONFIG_HOME/ntpd-rs.env")
        LEGACY_APT_PIN_FILE="$ROOT/etc/apt/preferences.d/block-ntp"
        LEGACY_STATE_DIR="$ROOT/legacy-state"
        LEGACY_ULA_PREFIX_FILE="$CONFIG_HOME/ntpd-rs-ipv6-ula-prefix"
        LEGACY_CONFIG_FILES=("$CONFIG_HOME/ntpd-rs-installed-url")
        trap cleanup EXIT

        check_root_owned_file() { :; }
        rec() { printf '%s\n' "$*" >> "$ROOT/calls"; }
        has_pkg() { grep -qx "$1" "$ROOT/installed"; }
        dpkg-query() {
            local pkg="${!#}"
            case "$*" in
                *'${Version}'*) has_pkg "$pkg" && cat "$ROOT/version" ;;
                *) has_pkg "$pkg" && printf 'install ok installed' ;;
            esac
            return 0
        }
        dpkg() { [ "$1" = "--print-architecture" ] && echo amd64; rec "dpkg $*"; }
        dpkg-deb() { cat "$ROOT/deb-version"; }
        config_accepted_by() { [ ! -f "$ROOT/config-refused" ]; }
        crontab() { [ "$3" != -l ] || { echo "no crontab for pi" >&2; return 1; }; }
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
                    [ ! -f "$ROOT/aptfail" ] || return 1
                    # Power loss mid-transaction: ntpd-rs already removed,
                    # statime not configured yet.
                    if [ -f "$ROOT/aptcut" ]; then
                        sed -i '/^ntpd-rs$/d' "$ROOT/installed"
                        return 1
                    fi
                    for arg in "$@"; do
                        if [ "$arg" = "ntpd-rs-" ]; then
                            sed -i '/^ntpd-rs$/d' "$ROOT/installed"
                        fi
                    done
                    has_pkg statime || echo statime >> "$ROOT/installed"
                    cp "$ROOT/deb-version" "$ROOT/version"
                    ;;
            esac
        }
        fake_systemctl() {
            rec "systemctl $*"
            case "$1" in
                is-active)
                    case "${!#}" in
                        ntpd-rs) has_pkg ntpd-rs ;;
                        statime) [ -f "$ROOT/active" ] ;;
                        *) return 1 ;;
                    esac ;;
                restart) [ ! -f "$ROOT/fail-restart" ] && touch "$ROOT/active" ;;
                is-enabled) [ "${!#}" != systemd-timesyncd.service ] || echo masked ;;
                *) return 0 ;;
            esac
        }
        fake_iptables() {
            [ "$1" != "-w" ] || shift 2   # the xtables lock wait
            rec "iptables $*"
            case "$*" in
                "-t nat -S NTPD_RS_INTERCEPT") [ -f "$ROOT/legacy-chain" ] ;;
                "-t nat -X NTPD_RS_INTERCEPT") rm -f "$ROOT/legacy-chain" ;;
                "-t nat -C "*) return 1 ;;
            esac
            return 0
        }
        # Records the rules a chain is rebuilt with, one call line per rule.
        printf '#!/bin/bash\nsed "s/^/iptables-restore /" >> "%s/calls"\n' "$ROOT" > "$ROOT/tmp/restore"
        chmod +x "$ROOT/tmp/restore"
        SYSTEMCTL=fake_systemctl
        IPTABLES=fake_iptables
        IP6TABLES=fake_iptables
        IPTABLES_RESTORE="$ROOT/tmp/restore"
        IP6TABLES_RESTORE="$ROOT/tmp/restore"
        # A LAN bridge with an ISP address only, plus what the script adds itself.
        fake_ip() {
            case "$*" in
                "-4 route show default table "*) echo "default via 203.0.113.1 dev eth0" ;;
                "-o link show type bridge") echo "5: br0: <UP> mtu 1500" ;;
                "-4 -o addr show dev br0") echo "5: br0    inet 192.168.1.1/24 scope global br0" ;;
                "-6 -o addr show dev br0 scope global"*)
                    echo "5: br0    inet6 2600:4041:1d8:fa00::1/64 scope global"
                    sed 's/^/5: br0    inet6 /; s/$/ scope global/' "$ROOT/ula" 2>/dev/null ;;
                "-6 addr replace "*) rec "ip $*"; grep -qxF "$4" "$ROOT/ula" 2>/dev/null || echo "$4" >> "$ROOT/ula" ;;
                "-6 addr del "*) rec "ip $*"; sed -i "\#^$4\$#d" "$ROOT/ula" ;;
            esac
            return 0
        }
        IP=fake_ip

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
    grep -qE '^apt .*install .*statime\.deb ntpd-rs-$' "$ROOT/calls"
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
check_not "ntpd-rs unit drop-ins removed (override and sandbox)" test -e "$ROOT/systemd/ntpd-rs.service.d"
check "downloaded from the Statime repository" called '^download https://github.com/trifectatechfoundation/statime/releases/download/v2\.0\.0-beta\.20261224/statime_2\.0\.0\.beta\.20261224-1_amd64\.deb$'
check "statime sandboxed" grep -qx 'NoNewPrivileges=yes' "$ROOT/systemd/statime.service.d/10-sandbox.conf"
check "fixed IPv6 address carried over" grep -qx 'listen = "\[fd12:3456:789a:1::123\]:123"' "$ROOT/etc/statime/statime.toml"
check "and its record" grep -qx 'br0 fd12:3456:789a:1::123' "$ROOT/state/static-ula"
check_not "ntpd-rs's saved intercept removed" test -e "$ROOT/legacy-state/intercept.v4"
check "scheduled check carried over, other jobs kept" eval \
    '[ "$(cut -d" " -f1-7 "$ROOT/config/user_crontab" | xargs)" = "5 5 * * * /home/pi/other.sh 1 2 3 * * sudo $ROOT/config/post_main.d/install_and_enforce_statime.sh" ]'
check "exempted clients skip the redirect" called 'iptables-restore -A STATIME_INTERCEPT -s 192.168.1.50 -p udp --dport 123 -j RETURN'
check "applied env file recorded" test -s "$ROOT/state/applied-env.sha256"
start_line="$(grep -n 'systemctl restart statime' "$ROOT/calls" | head -n1 | cut -d: -f1)"
mask_line="$(grep -n 'systemctl mask systemd-timesyncd' "$ROOT/calls" | head -n1 | cut -d: -f1)"
check "other time services masked only once statime runs" [ "$start_line" -lt "$mask_line" ]
rm -rf "$ROOT"

echo "== switch-over keeps a user's own ntpd-rs drop-in"
setup_sandbox "ntpd-rs" ok
add_ntpd_rs_leftovers
printf '[Service]\nNice=5\n' > "$ROOT/systemd/ntpd-rs.service.d/local.conf"
rc="$(run_enforce)"
check_not "script's override.conf removed" test -e "$ROOT/systemd/ntpd-rs.service.d/override.conf"
check "user's local.conf kept" test -f "$ROOT/systemd/ntpd-rs.service.d/local.conf"
check "statime unit override written" grep -q '^Restart=on-failure$' "$ROOT/systemd/statime.service.d/override.conf"
check_not "legacy NAT chain removed" test -e "$ROOT/legacy-chain"
check "STATIME_INTERCEPT rebuilt in one iptables-restore transaction" called 'iptables-restore -A STATIME_INTERCEPT -i br0 -p udp --dport 123 -j REDIRECT --to-ports 123'
check "ntpd-rs masked" called 'systemctl mask ntpd-rs.service'
check "statime (re)started" called 'systemctl restart statime'
check_not "ntpd-rs installed-url file removed" test -e "$ROOT/config/ntpd-rs-installed-url"
check "statime.toml has the migrated pool" grep -q '^address = "srv.sectime.org."$' "$ROOT/etc/statime/statime.toml"
hook_line="$(grep -n 'Disabled the ntpd-rs hook' "$ROOT/log/installer.log" | head -n1 | cut -d: -f1)"
dl_line="$(grep -n 'Downloading statime' "$ROOT/log/installer.log" | head -n1 | cut -d: -f1)"
apt_line="$(grep -n 'Install attempt 1/3' "$ROOT/log/installer.log" | head -n1 | cut -d: -f1)"
check "hook parked after the download, before the apt transaction" \
    eval '[ -n "$hook_line" ] && [ "$dl_line" -lt "$hook_line" ] && [ "$hook_line" -lt "$apt_line" ]'
check_not "parked-hooks record cleared once statime is installed" test -e "$ROOT/config/statime-parked-ntpd-rs-hooks"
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
check "ntpd-rs's scheduled check untouched" grep -q 'ntpd-rs-nts-for-firewalla' "$ROOT/config/user_crontab"
check_not "no IPv6 address added or removed" called '^ip '
check_not "ntpd-rs's intercept not flushed" called 'iptables -t nat -F'
rm -rf "$ROOT"

echo "== switch-over to a release that refuses the configuration"
setup_sandbox "ntpd-rs" ok
add_ntpd_rs_leftovers
touch "$ROOT/config-refused"
rc="$(run_enforce)"
check "exits 0" [ "$rc" = 0 ]
check_not "no apt call" called '^apt '
check "ntpd-rs still installed" grep -qx ntpd-rs "$ROOT/installed"
check "old hook still enabled" test -f "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh"
rm -rf "$ROOT"

echo "== switch-over: statime does not start"
setup_sandbox "ntpd-rs" ok
add_ntpd_rs_leftovers
touch "$ROOT/fail-restart"
rc="$(run_enforce)"
check "exits non-zero" [ "$rc" != 0 ]
check "the box is not left without time sync: timesyncd unmasked" called 'systemctl unmask systemd-timesyncd.service'
check "and no intercept" called 'iptables -t nat -F STATIME_INTERCEPT'
check_not "none installed" called 'iptables-restore'
rm -rf "$ROOT"

echo "== fresh install"
setup_sandbox "" ok
rc="$(run_enforce)"
check "exits 0" [ "$rc" = 0 ]
check "IPv6 prefix generated for the fixed address" test -s "$ROOT/config/statime-ipv6-ula-prefix"
check "default statime.env created" cmp -s "$ROOT/config/statime.env" <("$SCRIPT" --print-default-env)
check "apt install without ntpd-rs removal" grep -qE '^apt .*install .*statime\.deb$' "$ROOT/calls"
check "statime.toml has the 6 default servers" [ "$(grep -c '^nts = true$' "$ROOT/etc/statime/statime.toml")" = 6 ]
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
echo "https://github.com/trifectatechfoundation/statime/releases/download/v2.0.0-beta.20261224/statime_2.0.0.beta.20261224-1_amd64.deb" \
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
check "intercept rules re-applied" called 'iptables-restore -A STATIME_INTERCEPT'
rm -rf "$ROOT"

echo "== upgrades of an existing statime"
# A box set up by 0.0.x: its env file names the old alpha and the old repository.
setup_sandbox "statime" ok "2.0.0~alpha.20261204-1"
"$SCRIPT" --print-default-env | sed -e 's/^STATIME_VERSION=.*/STATIME_VERSION="2.0.0-alpha.20261204"/' \
    -e 's#^STATIME_RELEASE_BASE_URL=.*#STATIME_RELEASE_BASE_URL="https://github.com/pendulum-project/ntpd-rs/releases/download"#' \
    -e '/^STATIME_INTERCEPT_EXEMPT=(/,/^)/d' -e '/^STATIME_IPV6_ULA_PREFIX=/d' > "$ROOT/config/statime.env"
echo "https://github.com/pendulum-project/ntpd-rs/releases/download/v2.0.0-alpha.20261204/statime_2.0.0.alpha.20261204-1_amd64.deb" \
    > "$ROOT/config/statime-installed-url"
touch "$ROOT/active"
rc="$(run_enforce)"
check "old env file still works" [ "$rc" = 0 ]
check_not "the version named there is kept" called '^download '
check "with a note in the log" grep -q 'tested with the newer 2.0.0-beta.20261224' "$ROOT/log/installer.log"
sed -i 's/^STATIME_VERSION=.*/STATIME_VERSION=""/; /^STATIME_RELEASE_BASE_URL=/d' "$ROOT/config/statime.env"
printf '2.0.0~beta.20261224-1' > "$ROOT/deb-version"
rc="$(run_enforce)"
check "emptied version: upgraded to the one of the script" [ "$rc:$(cat "$ROOT/version")" = "0:2.0.0~beta.20261224-1" ]
# Statime 2.0 final, by changing nothing but the version.
sed -i 's/^STATIME_VERSION=.*/STATIME_VERSION="2.0.0"/' "$ROOT/config/statime.env"
printf '2.0.0-1' > "$ROOT/deb-version"
rc="$(run_enforce)"
check "stable 2.0.0 drops in" [ "$rc:$(cat "$ROOT/version")" = "0:2.0.0-1" ]
check "from its own release" called '^download .*/statime/releases/download/v2\.0\.0/statime_2\.0\.0-1_amd64\.deb$'
: > "$ROOT/calls"
rc="$(run_enforce)"
check_not "and is not downloaded again" called '^download '
# A later release that wants another configuration format.
sed -i 's/^STATIME_VERSION=.*/STATIME_VERSION="2.1.0"/' "$ROOT/config/statime.env"
touch "$ROOT/config-refused"
rc="$(run_enforce)"
check "refused upgrade: the working version stays" [ "$rc:$(cat "$ROOT/version")" = "0:2.0.0-1" ]
check_not "without a package change" called '^apt .*install'
rm -rf "$ROOT"

echo "== stray ntpd-rs hook re-enabled while statime is installed"
setup_sandbox "statime" ok
"$SCRIPT" --print-default-env > "$ROOT/config/statime.env"
printf '#!/bin/bash\n' > "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh"
rc="$(run_enforce)"
check "exits 0" [ "$rc" = 0 ]
check "hook disabled again" test -f "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh.disabled"
rm -rf "$ROOT"

echo "== switch-over: apt transaction fails"
setup_sandbox "ntpd-rs" ok
add_ntpd_rs_leftovers
touch "$ROOT/aptfail"
rc="$(run_enforce)"
check "exits 0 (boot must not fail)" [ "$rc" = 0 ]
check "ntpd-rs still installed" grep -qx ntpd-rs "$ROOT/installed"
check "old hook re-enabled after the failed transaction" test -f "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh"
check_not "no .disabled copy left" test -e "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh.disabled"
check_not "parked-hooks record cleared" test -e "$ROOT/config/statime-parked-ntpd-rs-hooks"
check "ntpd-rs hosts block untouched" grep -q '^# BEGIN NTPD-RS HOSTS$' "$ROOT/etc/hosts"
rm -rf "$ROOT"

echo "== switch-over cut off mid-transaction (ntpd-rs removed, statime not installed)"
setup_sandbox "ntpd-rs" ok
add_ntpd_rs_leftovers
touch "$ROOT/aptcut"
rc="$(run_enforce)"
check "exits non-zero (no time daemon left)" [ "$rc" != 0 ]
check "old hook re-enabled, so ntpd-rs reinstalls itself at the next boot" \
    test -f "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh"
rm -f "$ROOT/aptcut"
rc="$(run_enforce)"
check "next run (fresh state) installs statime" grep -qx statime "$ROOT/installed"
check "and disables the hook for good" test -f "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh.disabled"
rm -rf "$ROOT"

echo "== hooks parked by an interrupted run, download fails on the next run"
setup_sandbox "ntpd-rs" fail
add_ntpd_rs_leftovers
mv "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh" "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh.disabled"
mkdir -p "$ROOT/elsewhere"
touch "$ROOT/elsewhere/install_and_enforce_ntpd-rs.sh.disabled"
printf '%s\n%s\n' "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh" \
    "$ROOT/elsewhere/install_and_enforce_ntpd-rs.sh" > "$ROOT/config/statime-parked-ntpd-rs-hooks"
rc="$(run_enforce)"
check "exits 0" [ "$rc" = 0 ]
check "parked hook re-enabled" test -f "$ROOT/config/post_main.d/install_and_enforce_ntpd-rs.sh"
check "record line outside post_main.d ignored" test -f "$ROOT/elsewhere/install_and_enforce_ntpd-rs.sh.disabled"
check_not "record cleared" test -e "$ROOT/config/statime-parked-ntpd-rs-hooks"
rm -rf "$ROOT"

echo "== restart pending from an interrupted run"
setup_sandbox "statime" ok
"$SCRIPT" --print-default-env > "$ROOT/config/statime.env"
touch "$ROOT/active"
rc="$(run_enforce)"
: > "$ROOT/calls"
touch "$ROOT/state/restart_pending"
rc="$(run_enforce)"
check "marker forces a restart although nothing changed" called 'systemctl restart statime'
check_not "marker cleared after the restart" test -e "$ROOT/state/restart_pending"
: > "$ROOT/calls"
rc="$(run_enforce)"
check_not "no marker, no change: no restart" called 'systemctl restart statime'
rm -rf "$ROOT"

echo "== new config that won't start"
setup_sandbox "statime" ok
"$SCRIPT" --print-default-env > "$ROOT/config/statime.env"
touch "$ROOT/active"
rc="$(run_enforce)"
good="$(cat "$ROOT/etc/statime/statime.toml")"
sed -i 's/"time.cloudflare.com:162.159.200.1"/"time.cloudflare.com:162.159.200.2"/' "$ROOT/config/statime.env"
sed -i 's/^\(  "ntppool1.time.nl:94.198.159.15"\)$/\1\n  "extra.example.org"/' "$ROOT/config/statime.env"
touch "$ROOT/fail-restart"
rc="$(run_enforce)"
check "exits non-zero" [ "$rc" != 0 ]
check "previous statime.toml restored" eval '[ "$good" = "$(cat "$ROOT/etc/statime/statime.toml")" ]'
rm -rf "$ROOT"

echo
echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
