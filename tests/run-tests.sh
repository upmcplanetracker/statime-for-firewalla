#!/bin/bash
# Tests override the installer's globals and functions after sourcing it, which
# the linter cannot see through, and use compact pass/fail one-liners.
# shellcheck disable=SC2034,SC2329,SC2015,SC1090,SC1091,SC2016,SC2012,SC2154,SC2086
# Unit tests for install_and_enforce_statime.sh.
#
# The installer only runs main() when executed, so it is sourced here and its
# functions are exercised against temporary files. Nothing on the host is
# changed: every path the tested functions touch is redirected into a temp dir,
# and dpkg-query is stubbed where package state matters.
#
# Usage: tests/run-tests.sh
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURES="${REPO_DIR}/tests/fixtures"
SCRIPT="${REPO_DIR}/install_and_enforce_statime.sh"

PASS=0
FAIL=0
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; [ $# -lt 2 ] || printf '%s\n' "$2" | sed 's/^/       /'; }

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        pass "$name"
    else
        fail "$name" "expected: ${expected}"$'\n'"actual:   ${actual}"
    fi
}

assert_true() {
    local name="$1"; shift
    if "$@"; then pass "$name"; else fail "$name" "command failed: $*"; fi
}

assert_false() {
    local name="$1"; shift
    if "$@"; then fail "$name" "command unexpectedly succeeded: $*"; else pass "$name"; fi
}

# shellcheck source=../install_and_enforce_statime.sh
source "$SCRIPT"
set +e   # the installer sets -e; tests handle failures themselves

# Redirect everything the functions under test may write.
SCRIPT_NAME="install_and_enforce_statime.sh"
LOG_FILE="${T}/installer.log"
TMP_BASE="$T"
CONFIG_HOME="${T}/config"
ENV_FILE="${CONFIG_HOME}/statime.env"
POST_MAIN_DIR="${CONFIG_HOME}/post_main.d"
mkdir -p "$CONFIG_HOME"
# Tests don't run as root; ownership checks are exercised separately below.
check_root_owned_file() { :; }

echo "== statime.env template"
assert_eq "repo statime.env matches --print-default-env" \
    "$(cat "${REPO_DIR}/statime.env")" "$("$SCRIPT" --print-default-env)"
(
    # shellcheck source=../statime.env
    source "${REPO_DIR}/statime.env"
    [ "${#STATIME_NTS_SERVERS[@]}" -eq 6 ] && [ "${#STATIME_NTS_POOLS[@]}" -eq 0 ] \
        && [ "$STATIME_VERSION" = "$DEFAULT_STATIME_VERSION" ]
) && pass "default env sources with 6 servers, no pools, default version" \
  || fail "default env sources with 6 servers, no pools, default version"
for e in "${DEFAULT_NTS_SERVERS[@]}"; do
    parse_server_entry "$e" || fail "default server '$e' parses"
done
pass "every default server entry parses"

echo "== entry parsing"
assert_true  "server host:ip"          parse_server_entry "time.cloudflare.com:162.159.200.1"
assert_eq    "server host:ip host"     "time.cloudflare.com" "$SERVER_HOST"
assert_eq    "server host:ip ip"       "162.159.200.1" "$SERVER_IP"
assert_true  "server unpinned"         parse_server_entry "0.ke.sectime.org"
assert_eq    "server unpinned ip empty" "" "$SERVER_IP"
assert_true  "server IPv6 pin"         parse_server_entry "time.example.org:2606:4700::1"
assert_false "server bad hostname"     parse_server_entry "bad host:1.2.3.4"
assert_false "server bad ip"           parse_server_entry "ok.example.org:1.2.3.4;rm"
assert_false "server quote injection"  parse_server_entry 'a"b.example.org'
assert_true  "pool default"            parse_pool_entry "srv.sectime.org."
assert_eq    "pool default count/srv"  "4 true" "$POOL_COUNT $POOL_SRV"
assert_true  "pool nosrv"              parse_pool_entry "pool.example:2:nosrv"
assert_eq    "pool nosrv count/srv"    "2 false" "$POOL_COUNT $POOL_SRV"
assert_false "pool count 0"            parse_pool_entry "pool.example:0"
assert_false "pool count 17"           parse_pool_entry "pool.example:17"
assert_false "pool bad mode"           parse_pool_entry "pool.example:4:dns"
assert_false "pool extra field"        parse_pool_entry "pool.example:4:srv:x"

echo "== statime.toml rendering"
STATIME_NTS_SERVERS=("time.cloudflare.com:162.159.200.1" "0.ke.sectime.org")
STATIME_NTS_POOLS=("srv.sectime.org.:4" "nts.pool.example:2:nosrv")
STATIME_OBSERVATION_PATH="/run/statime/observe"
ENV_FILE="/home/pi/.firewalla/config/statime.env"
LAN_IFACES=(br0 br1)
LAN_V4_ADDRS=(192.168.1.1 192.168.218.1)
LAN_V6_TARGET=([br0]="fd00:1::1")
render_statime_config > "${T}/statime.toml"
assert_eq "rendered statime.toml matches fixture" \
    "$(cat "${FIXTURES}/expected-statime.toml")" "$(cat "${T}/statime.toml")"
if out="$(python3 "${REPO_DIR}/tests/check_statime_toml.py" "${T}/statime.toml" 2>&1)"; then
    pass "rendered statime.toml passes the schema check ($out)"
else
    fail "rendered statime.toml passes the schema check" "$out"
fi
ENV_FILE="${CONFIG_HOME}/statime.env"

echo "== ntpd-rs.env migration"
LEGACY_ENV_FILES=("${T}/nonexistent.env" "${T}/ntpd-rs.env")
cp "${FIXTURES}/ntpd-rs.env" "${T}/ntpd-rs.env"
assert_eq "find_legacy_env picks the existing file" "${T}/ntpd-rs.env" "$(find_legacy_env)"
read_legacy_env "${T}/ntpd-rs.env" 2>/dev/null
assert_eq "servers migrated (malformed and commented-out skipped)" \
    "time.cloudflare.com:162.159.200.1 ntppool1.time.nl:94.198.159.15 0.ke.sectime.org" \
    "${ENV_OUT_SERVERS[*]}"
assert_eq "pools migrated" "srv.sectime.org.:4 nts.pool.example:2:nosrv" "${ENV_OUT_POOLS[*]}"
assert_eq "verify resolver migrated" "9.9.9.9" "$ENV_OUT_RESOLVER"
assert_eq "legacy variables did not leak into this shell" "unset" "${NTPD_RS_VERSION-unset}"
grep -q "skipping malformed server 'bad host name:1.2.3.4'" "$LOG_FILE" \
    && pass "malformed legacy server is logged" || fail "malformed legacy server is logged"

rm -f "$ENV_FILE"
ensure_env_file 2>/dev/null
assert_true "ensure_env_file created statime.env from ntpd-rs.env" test -f "$ENV_FILE"
assert_eq "statime.env mode is 644" "644" "$(stat -c '%a' "$ENV_FILE")"
(
    unset STATIME_NTS_SERVERS STATIME_NTS_POOLS
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    [ "${STATIME_NTS_SERVERS[*]}" = "time.cloudflare.com:162.159.200.1 ntppool1.time.nl:94.198.159.15 0.ke.sectime.org" ] \
        && [ "${STATIME_NTS_POOLS[*]}" = "srv.sectime.org.:4 nts.pool.example:2:nosrv" ] \
        && [ "$STATIME_VERIFY_RESOLVER" = "9.9.9.9" ] \
        && [ "$STATIME_VERSION" = "$DEFAULT_STATIME_VERSION" ]
) && pass "migrated statime.env sources with the migrated values" \
  || fail "migrated statime.env sources with the migrated values"
grep -q "^# Migrated from ${T}/ntpd-rs.env on " "$ENV_FILE" \
    && pass "migrated file records its origin" || fail "migrated file records its origin"
before="$(sha256sum "$ENV_FILE")"
echo 'NTPD_RS_NTS_SERVERS=("changed.example.org")' > "${T}/ntpd-rs.env"
ensure_env_file 2>/dev/null
assert_eq "existing statime.env is never regenerated" "$before" "$(sha256sum "$ENV_FILE")"

rm -f "$ENV_FILE" "${T}/ntpd-rs.env"
ensure_env_file 2>/dev/null
assert_eq "fresh install writes the default env" \
    "$("$SCRIPT" --print-default-env)" "$(cat "$ENV_FILE")"

echo 'NTPD_RS_NTS_SERVERS=("bad host")' > "${T}/ntpd-rs.env"
rm -f "$ENV_FILE"
( ensure_env_file ) 2>/dev/null \
    && fail "legacy env without usable sources is refused" \
    || pass "legacy env without usable sources is refused"
assert_false "no statime.env left behind after refusal" test -f "$ENV_FILE"
rm -f "${T}/ntpd-rs.env"

echo "== ownership check (real implementation)"
(
    source "$SCRIPT"; set +e
    LOG_FILE="${T}/installer.log"
    f="${T}/perm.env"; echo 'X=1' > "$f"; chmod 666 "$f"
    ( check_root_owned_file "$f" ) 2>/dev/null
) && fail "group/world-writable or non-root env file is refused" \
  || pass "group/world-writable or non-root env file is refused"

echo "== package naming and checksums"
STATIME_RELEASE_BASE_URL="$DEFAULT_RELEASE_BASE_URL"
assert_eq "deb version for prerelease" "2.0.0~alpha.20261204-1" "$(deb_version_for 2.0.0-alpha.20261204)"
assert_eq "deb version for release" "2.0.0-1" "$(deb_version_for 2.0.0)"
assert_eq "file name (SHA256SUMS form)" "statime_2.0.0~alpha.20261204-1_amd64.deb" \
    "$(deb_file_name 2.0.0-alpha.20261204 amd64)"
assert_eq "asset name (GitHub form)" "statime_2.0.0.alpha.20261204-1_amd64.deb" \
    "$(deb_asset_name 2.0.0-alpha.20261204 amd64)"
dpkg() { [ "$1" = "--print-architecture" ] && echo arm64; }
assert_eq "official URL" \
    "https://github.com/pendulum-project/ntpd-rs/releases/download/v2.0.0-alpha.20261204/statime_2.0.0.alpha.20261204-1_arm64.deb" \
    "$(official_package_url 2.0.0-alpha.20261204)"
unset -f dpkg
( official_package_url 1.9.0 ) 2>/dev/null && fail "1.x version refused" || pass "1.x version refused"
( official_package_url "2.0.0;rm" ) 2>/dev/null && fail "garbage version refused" || pass "garbage version refused"

# Real SHA256SUMS from the ntpd-rs 2.0.0-alpha.20261113 release: names use "~".
SUMS="${FIXTURES}/SHA256SUMS.ntpd-rs-2.0.0-alpha.20261113"
assert_eq "checksum found via GitHub asset name (. instead of ~)" \
    "4acf3a9328989eef451b236f8333cbb287e336ff58edc70c734d61d7e6a83410" \
    "$(sha256_from_sums "$SUMS" "ntpd-rs_2.0.0.alpha.20261113-1_amd64.deb")"
assert_eq "checksum found via real file name" \
    "65ddf6773dbebee04cf226f2c5fcc4a33fdb41442a48f9eca1a39b033c846388" \
    "$(sha256_from_sums "$SUMS" "ntpd-rs_2.0.0~alpha.20261113-1_arm64.deb")"
assert_eq "unknown asset gives no checksum" "" "$(sha256_from_sums "$SUMS" "statime_2.0.0.alpha.20261113-1_amd64.deb")"
printf '%s  %s\n' "ABCDEF$(printf '0%.0s' {1..58})" "statime_2.0.0-1_amd64.deb" > "${T}/sums-final"
assert_eq "final release name, text-mode line, lowercased" \
    "abcdef$(printf '0%.0s' {1..58})" "$(sha256_from_sums "${T}/sums-final" "statime_2.0.0-1_amd64.deb")"

echo "== install state detection"
stub_state=""
dpkg-query() {
    local pkg="${!#}"
    case "${stub_state}:${pkg}" in
        statime:statime|both:statime) printf 'install ok installed' ;;
        ntpd:ntpd-rs|both:ntpd-rs)    printf 'install ok installed' ;;
        rc:ntpd-rs)                   printf 'deinstall ok config-files' ;;
        *) return 1 ;;
    esac
}
stub_state="";        detect_install_state; assert_eq "nothing installed -> fresh" "fresh" "$INSTALL_STATE"
stub_state="ntpd";    detect_install_state; assert_eq "ntpd-rs installed -> switch-over" "switch-over" "$INSTALL_STATE"
stub_state="statime"; detect_install_state; assert_eq "statime installed -> maintain" "maintain" "$INSTALL_STATE"
stub_state="both";    detect_install_state; assert_eq "both installed -> maintain" "maintain" "$INSTALL_STATE"
stub_state="rc";      detect_install_state; assert_eq "ntpd-rs config leftovers only -> fresh" "fresh" "$INSTALL_STATE"
assert_eq "pkg_state config-files" "config-files" "$(pkg_state ntpd-rs)"
unset -f dpkg-query

echo "== retiring the ntpd-rs hook"
mkdir -p "$POST_MAIN_DIR"
touch "${POST_MAIN_DIR}/install_and_enforce_ntpd-rs.sh" \
      "${POST_MAIN_DIR}/install_and_enforce_ntpd-rs.sh.disabled.old" \
      "${POST_MAIN_DIR}/install_and_enforce_statime.sh" \
      "${POST_MAIN_DIR}/other.sh"
disable_legacy_hooks 2>/dev/null
assert_eq "only the ntpd-rs hook is disabled" \
    "install_and_enforce_ntpd-rs.sh.disabled install_and_enforce_ntpd-rs.sh.disabled.old install_and_enforce_statime.sh other.sh" \
    "$(cd "$POST_MAIN_DIR" && ls | sort | tr '\n' ' ' | sed 's/ $//')"
disable_legacy_hooks 2>/dev/null
assert_true "disabling again is a no-op" test -f "${POST_MAIN_DIR}/install_and_enforce_ntpd-rs.sh.disabled"

echo "== hosts blocks"
cat > "${T}/hosts" <<'EOF'
127.0.0.1 localhost
# BEGIN NTPD-RS HOSTS
162.159.200.1    time.cloudflare.com
# END NTPD-RS HOSTS
::1 ip6-localhost
EOF
assert_eq "legacy ntpd-rs block stripped" $'127.0.0.1 localhost\n::1 ip6-localhost' \
    "$(strip_marked_block "${T}/hosts" "$LEGACY_HOSTS_BEGIN" "$LEGACY_HOSTS_END")"
printf '1.1.1.1 a\n# BEGIN STATIME HOSTS\n2.2.2.2 b\n' > "${T}/hosts-open"
assert_eq "unterminated block is kept, not truncated" "$(cat "${T}/hosts-open")" \
    "$(strip_marked_block "${T}/hosts-open" "$HOSTS_BEGIN" "$HOSTS_END")"

echo "== --verify-sources --fix rewriting"
cat > "${T}/fix.env" <<'EOF'
STATIME_NTS_SERVERS=(
  "a.example.org:1.1.1.1"
  "b.example.org:2.2.2.2"
  "c.example.org"
  # "a.example.org:1.1.1.1"
)
STATIME_NTS_POOLS=(
  "srv.sectime.org.:4"
)
EOF
VERIFY_ACTIONS=("replace|a.example.org|1.1.1.1|9.9.9.9" "disable|b.example.org|2.2.2.2|dead" "disable|c.example.org||dead")
rewrite_env_for_fixes "${T}/fix.env" "${T}/fix.env.out"
today="$(date +%F)"
assert_eq "stale IP replaced, dead entries commented, pools untouched" \
"STATIME_NTS_SERVERS=(
  \"a.example.org:9.9.9.9\"
  # \"b.example.org:2.2.2.2\"  # disabled ${today} by --verify-sources: dead
  # \"c.example.org\"  # disabled ${today} by --verify-sources: dead
  # \"a.example.org:1.1.1.1\"
)
STATIME_NTS_POOLS=(
  \"srv.sectime.org.:4\"
)" "$(cat "${T}/fix.env.out")"

echo
echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
