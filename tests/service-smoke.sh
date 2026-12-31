#!/bin/bash
# =============================================================================
# tests/service-smoke.sh -- the real Statime under a real systemd, with the
# configuration and drop-ins install_and_enforce_statime.sh writes.
#
# The other tests use stubs. This one shows that the package swaps places with
# ntpd-rs in one apt transaction, that Statime accepts the configuration, starts
# in the sandbox, serves NTP, can still set the clock, and that the intercept
# commands of the unit (which run outside the sandbox) work.
#
# Usage: sudo tests/service-smoke.sh --modify-this-system
# Installs Statime and stops this machine's time sync: only for a throwaway VM.
# =============================================================================
# shellcheck disable=SC2016,SC2034
set -uo pipefail

[ "${1:-}" = "--modify-this-system" ] || { sed -n '3,15s/^# \{0,1\}//p' "$0"; exit 2; }

# Uses plain apt, which must never happen on a Firewalla (see run_apt in the installer).
if [ -e /home/pi/.firewalla ] || [ -e /home/pi/firewalla ]; then
    echo "This is a Firewalla: not running here." >&2
    exit 2
fi

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FAILED=0
check() {  # check "name" command...
    local name="$1"
    shift
    if "$@"; then printf '  ok    %s\n' "$name"; else printf '  FAIL  %s\n' "$name"; FAILED=1; fi
}

# shellcheck source=install_and_enforce_statime.sh
source "${REPO_DIR}/install_and_enforce_statime.sh"
set +e
CONFIG_HOME="$(mktemp -d)"
ENV_FILE="${CONFIG_HOME}/statime.env"
INSTALLED_URL_FILE="${CONFIG_HOME}/statime-installed-url"
POST_MAIN_DIR="${CONFIG_HOME}/post_main.d"
LEGACY_ENV_FILES=()
LOG_FILE="${CONFIG_HOME}/service-smoke.log"
DEB_BASE="$CONFIG_HOME"
chmod 755 "$CONFIG_HOME"
mkdir -p "$STATE_DIR"
ensure_work_dir
trap 'rm -rf -- "$WORK_DIR" "$CONFIG_HOME"' EXIT
run_apt() {  # stands in for Firewalla's apt-get.sh
    [ "$1" != "-nu" ] || shift
    DEBIAN_FRONTEND=noninteractive apt-get -qq "$@" >/dev/null
}

echo "== ntpd-rs 1.9.0 makes way for Statime"
old="${CONFIG_HOME}/ntpd-rs.deb"
download_file https://github.com/pendulum-project/ntpd-rs/releases/download/v1.9.0/ntpd-rs_1.9.0-1_amd64.deb "$old" \
    && echo "bfb1cb83bdc3705ef6a945ed81b00d8da2443057e57dfb8e7f4b61f695317a4d  $old" | sha256sum -c --quiet - \
    && run_apt install -y "$old" || exit 1
detect_install_state
check "ntpd-rs is there: switch-over" [ "$INSTALL_STATE" = switch-over ]
load_env    # writes the default statime.env first
load_env_ok=$?
check "default env file loads" [ "$load_env_ok" -eq 0 ]
url="$(resolve_package_url "")"
check "Statime installed from ${url##*/}" install_package "$url"
statime_installed || exit 1
check "ntpd-rs removed in the same transaction" eval '! pkg_present ntpd-rs'

echo "== configuration"
ctl="$(statime_ctl_bin)"
LAN_IFACES=(lo); LAN_V4_ADDRS=(127.0.0.1); LAN_V6_TARGET=()
check "Statime accepts what the script writes for the default env file" eval 'apply_statime_config'
check "and the fixture of the unit tests (pools, IPv6)" eval \
    'validate_config "$ctl" "${REPO_DIR}/tests/fixtures/expected-statime.toml" >/dev/null'
STATIME_NTS_SERVERS=("time.cloudflare.com")
check "and a single source" eval 'render_statime_config > "${WORK_DIR}/one.toml"; validate_config "$ctl" "${WORK_DIR}/one.toml" >/dev/null'

nat_payload "-i nosuchif0 -p udp --dport 123 -j REDIRECT --to-ports 123" > "$INTERCEPT_V4_FILE"
cp "$INTERCEPT_V4_FILE" "$INTERCEPT_V6_FILE"

chain_rules() { "$IPTABLES" -w 5 -t nat -S "$NAT_CHAIN" 2>/dev/null | grep -c '^-A'; }
main_pid() { $SYSTEMCTL show -p MainPID --value "$STATIME_SERVICE"; }
proc_status() { awk -v k="$1:" '$1 == k { print $2 }' "/proc/$(main_pid)/status"; }
# Asks 127.0.0.1:123 the time; true if a well-formed NTP server answer comes back.
ntp_answers() {
    python3 - <<'PY'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(5)
s.sendto(b'\x23' + bytes(47), ('127.0.0.1', 123))
sys.exit(0 if len(a := s.recv(512)) >= 48 and a[0] & 7 == 4 else 1)
PY
}

echo "== service"
apply_unit_override
check "sandbox drop-in written" [ -f "${SYSTEMD_DIR}/${STATIME_SERVICE}.service.d/10-sandbox.conf" ]
check "systemd knows every setting in it" \
    eval '! systemd-analyze verify "${STATIME_SERVICE}.service" 2>&1 | grep -i "sandbox.conf"'
$SYSTEMCTL restart "$STATIME_SERVICE"
sleep 3
check "statime runs in the sandbox" $SYSTEMCTL is-active --quiet "$STATIME_SERVICE"
check "it can't gain privileges" [ "$(proc_status NoNewPrivs)" = 1 ]
# CAP_NET_BIND_SERVICE (10) and CAP_SYS_TIME (25)
check "it can set the clock and use port 123, nothing else" [ "$(proc_status CapBnd)" = 0000000002000400 ]
check "it still holds both" [ "$(proc_status CapEff)" = 0000000002000400 ]
check "the script reads its stratum" eval '[[ "$(current_stratum)" =~ ^[0-9]+$ ]]'
check "it answers NTP clients" ntp_answers
check "the unit turned the intercept on" [ "$(chain_rules)" = 1 ]

# Same sandbox, a call that needs CAP_SYS_TIME: sets the clock to what it is.
mapfile -t props < <(render_sandbox | grep -E '^[A-Z][A-Za-z]+=')
check "the clock can be set from inside it" systemd-run --quiet --wait --pipe -p User=statime \
    -p "AmbientCapabilities=CAP_SYS_TIME CAP_NET_BIND_SERVICE" "${props[@]/#/--property=}" \
    python3 -c 'import time; time.clock_settime(time.CLOCK_REALTIME, time.time())'

echo "--- first sync (needs UDP 123 to the internet; not a failure without) ---"
wait_for_sync
show_status

$SYSTEMCTL stop "$STATIME_SERVICE"
check "the intercept is off once statime stops" [ "$(chain_rules)" = 0 ]

[ "$FAILED" -eq 0 ] || { journalctl -u "$STATIME_SERVICE" --no-pager | tail -n 40; exit 1; }
echo "all checks passed"
