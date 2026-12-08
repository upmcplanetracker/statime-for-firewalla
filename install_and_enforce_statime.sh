#!/bin/bash
# =============================================================================
# install_and_enforce_statime.sh
#
# Installs Statime (the time daemon formerly known as ntpd-rs, renamed with its
# 2.x releases) on a Firewalla, syncs it to the NTS servers and NTS pools listed
# in ~/.firewalla/config/statime.env, serves NTP on every LAN interface and
# transparently intercepts LAN NTP traffic (UDP 123, IPv4 and IPv6) to that
# local server.
#
# A default run works from any starting point:
#   - ntpd-rs installed (e.g. by install_and_enforce_ntpd-rs.sh):
#       one-time switch-over. statime is installed and ntpd-rs removed in the
#       same apt transaction, ntpd-rs.env is migrated to statime.env, and the
#       old hook, rules, hosts pins, apt pin and unit override are retired.
#       If the statime package can't be installed, ntpd-rs is left untouched.
#   - neither installed: fresh install (a default statime.env is written if
#       there is none).
#   - statime installed: maintenance (upgrade if the configured version
#       changed, re-apply config, enforce intercept, health check).
#
# Meant to live in /home/pi/.firewalla/config/post_main.d/. Firewalla runs that
# directory at boot and every time its services restart, so every step below is
# idempotent: re-running only changes what is out of date.
#
# Modes:
#   (default)            install / switch over / maintain, apply config, enforce rules
#   --update-config      re-apply statime.env without touching the package
#   --verify-sources     check the configured NTS servers and pools [--fix]
#   --rollback           undo everything and hand time sync back to the OS
#   --print-default-env  print a default statime.env to stdout
# =============================================================================
set -euo pipefail

# ─────────────────── CONSTANTS ──────────────────────
SCRIPT_PATH="$(realpath "$0")"
SCRIPT_NAME="$(basename "$SCRIPT_PATH")"
CANONICAL_NAME="install_and_enforce_statime.sh"

# Firewalla reverts changes to the base OS (including /etc) at every reboot;
# only /home/pi and packages installed via apt-get.sh persist. Anything the
# script must still have at boot therefore lives under CONFIG_HOME.
CONFIG_HOME="/home/pi/.firewalla/config"
ENV_FILE="${CONFIG_HOME}/statime.env"
INSTALLED_URL_FILE="${CONFIG_HOME}/statime-installed-url"
POST_MAIN_DIR="${CONFIG_HOME}/post_main.d"
# ntpd-rs hooks disabled for a switch-over transaction that hasn't finished yet
# (see park_legacy_hooks). Under CONFIG_HOME so it survives a reboot.
PARKED_HOOKS_FILE="${CONFIG_HOME}/statime-parked-ntpd-rs-hooks"
FIREWALLA_HOME_DIR="/home/pi/firewalla"
APT_GET_WRAPPER="${FIREWALLA_HOME_DIR}/scripts/apt-get.sh"

HOSTS_FILE="/etc/hosts"
STATIME_CONFIG_DIR="/etc/statime"
STATIME_CONFIG="${STATIME_CONFIG_DIR}/statime.toml"
APT_PIN_FILE="/etc/apt/preferences.d/statime-block-ntp"
SYSTEMD_DIR="/etc/systemd/system"
# Not /var/lib/statime: that is the statime system user's home directory.
STATE_DIR="/var/lib/statime-installer"
RESTART_COUNTER_FILE="${STATE_DIR}/restart_counter"
# Exists while a config change has been written but statime not yet restarted
# on it, so a run that dies in between still restarts it next time.
PENDING_RESTART_FILE="${STATE_DIR}/restart_pending"
LOCK_FILE="${STATE_DIR}/installer.lock"
LOG_DIR="/log"
LOG_FILE="${LOG_DIR}/statime-installer.log"
# The log is moved to ${LOG_FILE}.1 once it grows past this, so it can't fill /log.
LOG_MAX_BYTES=1048576
TMP_BASE="/tmp"

STATIME_SERVICE="statime"
STATIME_PACKAGE="statime"

SYSTEMCTL="/usr/bin/systemctl"
IPTABLES="/sbin/iptables"
IP6TABLES="/sbin/ip6tables"
IPTABLES_RESTORE="/sbin/iptables-restore"
IP6TABLES_RESTORE="/sbin/ip6tables-restore"
IP="/sbin/ip"

# Firewalla rebuilds its firewall while its services restart -- exactly when
# post_main.d runs -- so wait for the xtables lock instead of failing at once.
IPT_WAIT_SECONDS=30
# How long a run waits for another run (of this or the ntpd-rs script) to finish.
LOCK_WAIT_SECONDS=900
# Upper bound for one package download, so a stalled transfer can't hang a run.
DOWNLOAD_MAX_TIME=300
# Upper bound for one `statime` CLI call (a hung daemon must not hang the script).
CTL_TIMEOUT=15

NAT_CHAIN="STATIME_INTERCEPT"
HOSTS_BEGIN="# BEGIN STATIME HOSTS"
HOSTS_END="# END STATIME HOSTS"
DEFAULT_STATIME_VERSION="2.0.0-alpha.20261204"
# Statime is still released from the ntpd-rs repository.
DEFAULT_RELEASE_BASE_URL="https://github.com/pendulum-project/ntpd-rs/releases/download"
DEFAULT_OBSERVATION_PATH="/run/statime/observe"
DEFAULT_VERIFY_RESOLVER="1.1.1.1"
MAX_RESTARTS=3
# Stratum 16 right after a (re)start is normal; only call it a failure after this long.
SYNC_GRACE_SECONDS=900
# Interactive runs only: how long to wait for the first sync before printing status.
STATUS_WAIT_SECONDS=120
STATUS_POLL_SECONDS=5
# --verify-sources: per-connection timeout and the exit code for "problems found".
VERIFY_TIMEOUT=8
NTS_KE_PORT=4460
EXIT_SOURCES_NEED_FIX=3
# NTS pools: servers statime keeps per pool when an entry gives no count (its
# own default), the largest count accepted, and how many SRV targets
# --verify-sources test-connects to per pool.
DEFAULT_POOL_COUNT=4
MAX_POOL_COUNT=16
POOL_PROBE_LIMIT=4
# Hostname as accepted in STATIME_NTS_SERVERS / STATIME_NTS_POOLS. These values
# are written into statime.toml and /etc/hosts, so they are kept strictly shaped.
HOSTNAME_RE='^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'
# Statime is ntpd-rs 2.x; prereleases look like 2.0.0-alpha.20261204.
STATIME_VERSION_RE='^2\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'

# Servers written into a brand-new statime.env (fresh install, no ntpd-rs.env).
DEFAULT_NTS_SERVERS=(
    "time.cloudflare.com:162.159.200.1"
    "ntppool1.time.nl:94.198.159.15"
    "ohio.time.system76.com:3.134.129.152"
    "time.cincura.net:85.163.168.227"
    "nts.teambelgium.net:62.235.216.66"
    "brazil.time.system76.com:18.228.202.30"
)

COMPETING_SERVICES=(ntpd-rs ntpd-rsd ntp ntpdate systemd-timesyncd ntp-systemd-netif chrony chronyd ntpsec)
PIN_PACKAGES=(ntpd-rs ntp ntpdate systemd-timesyncd chrony ntpsec)
PURGE_PACKAGES=(ntpd-rs chrony ntpsec ntp ntpdate)

# ─── What install_and_enforce_ntpd-rs.sh left behind (retired at switch-over) ───
LEGACY_PACKAGE="ntpd-rs"
LEGACY_ENV_FILES=("${CONFIG_HOME}/ntpd-rs.env" "/etc/ntpd-rs.env")
LEGACY_HOOK_GLOB="install_and_enforce_ntpd-rs*.sh"
LEGACY_NAT_CHAIN="NTPD_RS_INTERCEPT"
LEGACY_HOSTS_BEGIN="# BEGIN NTPD-RS HOSTS"
LEGACY_HOSTS_END="# END NTPD-RS HOSTS"
LEGACY_APT_PIN_FILE="/etc/apt/preferences.d/block-ntp"
LEGACY_APT_PIN_MARKER="Package: ntp ntpdate systemd-timesyncd chrony ntpsec"
LEGACY_STATE_DIR="/var/lib/ntpd-rs"
LEGACY_LOCK_FILE="${LEGACY_STATE_DIR}/installer.lock"
LEGACY_UNIT_NAMES=(ntpd-rs ntpd-rsd)
LEGACY_CONFIG_FILES=(
    "${CONFIG_HOME}/ntpd-rs-installed-url"
    "${LEGACY_STATE_DIR}/restart_counter"
    "${LEGACY_STATE_DIR}/last_health"
    "/etc/ntpd-rs-interface.conf"
)

# ─────────────────── RUNTIME STATE ──────────────────────
INTERACTIVE=0
[ -t 0 ] && INTERACTIVE=1
WORK_DIR=""
INSTALL_STATE=""          # switch-over | fresh | maintain (set by detect_install_state)
CONFIG_CHANGED=0          # set by apply_* when a file the daemon reads changed
WRITE_CHANGED=0           # set by write_if_changed
MARK_RESTART=0            # 1: write_if_changed records a pending restart first
PREV_STATIME_CONFIG=""    # copy of statime.toml from before this run changed it
TMP_FILES=()              # temp files next to their targets; removed on exit
LAN_IFACES=()             # interfaces we serve + intercept on
LAN_V4_ADDRS=()           # every IPv4 address on those interfaces
declare -A LAN_V6_TARGET  # iface -> IPv6 address we listen on / DNAT to

# ─────────────────── LOGGING / CLEANUP ──────────────────────
# Logs go to stderr (never stdout) so they can't leak into $(...) captures.
log() {
    local msg
    msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    printf '%s\n' "$msg" >&2
    printf '%s\n' "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

die() {
    log "ERROR: $*"
    exit 1
}

cleanup() {
    local exit_code=$? f
    for f in "${TMP_FILES[@]}"; do
        rm -f -- "$f"
    done
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR"
    fi
    if [ "$exit_code" -ne 0 ] && [ "$exit_code" -ne "$EXIT_SOURCES_NEED_FIX" ]; then
        log "Script exited with error code ${exit_code}."
    fi
}

# Keeps the log from growing without bound on Firewalla's small /log partition.
rotate_log() {
    local size
    size="$(stat -c '%s' "$LOG_FILE" 2>/dev/null || echo 0)"
    if [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -gt "$LOG_MAX_BYTES" ]; then
        mv -f "$LOG_FILE" "${LOG_FILE}.1" 2>/dev/null || true
    fi
}

usage() {
    cat <<EOF
Usage: sudo ${SCRIPT_PATH} [--update-config | --verify-sources [--fix] | --rollback | --print-default-env] [https-url-to-statime-deb]

  (no options)      Install Statime if needed, apply ${ENV_FILE}, enforce NTP intercept.
                    If ntpd-rs is installed, this is a one-time switch-over: statime is
                    installed and ntpd-rs removed in one apt transaction, ntpd-rs.env is
                    migrated to statime.env (if statime.env doesn't exist yet), and the old
                    install_and_enforce_ntpd-rs.sh hook is disabled. If the statime package
                    can't be installed, ntpd-rs is left exactly as it was.
                    The package comes from STATIME_VERSION / STATIME_DEB_URL in ${ENV_FILE};
                    a URL given on the command line overrides it for this run only.
  --update-config   Re-apply ${ENV_FILE} (hosts pins, statime.toml, intercept rules)
                    without touching the installed package; restarts statime only if
                    something changed.
  --verify-sources  Check every NTS server and pool in ${ENV_FILE}: look up names via
                    STATIME_VERIFY_RESOLVER and test an NTS key exchange (TLS + ntske/1,
                    certificate valid for the name) on the pinned IP (or the DNS addresses
                    if not pinned). Pools: check the _ntske._tcp SRV records, that this box's
                    resolver returns them DNSSEC-signed, and test up to ${POOL_PROBE_LIMIT} SRV targets.
                    Reports OK / STALE / DEAD / FAIL; exits ${EXIT_SOURCES_NEED_FIX} if anything needs
                    fixing. Changes nothing.
  --verify-sources --fix
                    Same check, then back up ${ENV_FILE}, replace stale IPs, comment out
                    dead servers, and apply the result (like --update-config). Only entries
                    in STATIME_NTS_SERVERS are edited, never pools; the file is left alone
                    if the edit doesn't come out as expected. Exits ${EXIT_SOURCES_NEED_FIX} if anything is
                    left to fix by hand.
  --rollback        Emergency revert: disable this script in post_main.d, remove intercept
                    rules, stop statime, remove hosts pins and apt pin, restore
                    systemd-timesyncd. Every step is tried; exits 1 if any failed.
  --print-default-env
                    Print a default statime.env to stdout (changes nothing).
  -h, --help        Show this help.

Only Statime 2.x packages (package name "statime") are accepted.

Place this script in ${POST_MAIN_DIR} so Firewalla re-runs it at boot and
whenever its services restart.
EOF
}

# ─────────────────── SMALL HELPERS ──────────────────────
mark_restart_pending() {
    : > "$PENDING_RESTART_FILE"
}

# Replaces $1 with the content of $2 (a temp file) if the content differs.
# Sets WRITE_CHANGED. The new content goes to a temp file in the target's own
# directory and is renamed over the target, so a kill, power loss or full disk
# never leaves a truncated /etc/hosts, statime.toml or env file behind. A
# symlinked target is resolved; the existing owner is kept. When MARK_RESTART
# is 1, the restart-pending marker is written before the target changes.
# Checks every step itself (no reliance on set -e, which is off when this runs
# inside an `if`) and returns 1, target untouched, on failure.
write_if_changed() {
    local target="$1" src="$2" mode="$3" dir new
    WRITE_CHANGED=0
    mkdir -p -- "$(dirname -- "$target")" || return 1
    target="$(readlink -f -- "$target")" || return 1
    if [ -f "$target" ] && cmp -s -- "$src" "$target"; then
        return 0
    fi
    dir="$(dirname -- "$target")"
    if ! new="$(mktemp "${dir}/.$(basename -- "$target").XXXXXX")"; then
        log "ERROR: cannot create a temp file in ${dir}."
        return 1
    fi
    TMP_FILES+=("$new")
    if ! cat -- "$src" > "$new" || ! chmod "$mode" "$new"; then
        rm -f -- "$new"
        log "ERROR: could not write ${target} (disk full?); it was left unchanged."
        return 1
    fi
    if [ -e "$target" ]; then
        chown --reference="$target" "$new" 2>/dev/null || true
    fi
    sync -- "$new" 2>/dev/null || true
    if [ "$MARK_RESTART" -eq 1 ]; then
        mark_restart_pending || return 1
    fi
    if ! mv -fT -- "$new" "$target"; then
        # rename(2) fails on a bind-mounted file; an in-place write is the only option.
        rm -f -- "$new"
        log "WARNING: could not replace ${target} atomically; writing it in place."
        cat -- "$src" > "$target" && chmod "$mode" "$target" || return 1
    fi
    WRITE_CHANGED=1
}

ensure_work_dir() {
    if [ -z "$WORK_DIR" ]; then
        WORK_DIR="$(mktemp -d "${TMP_BASE}/statime-installer.XXXXXX")" \
            || die "Cannot create a work directory in ${TMP_BASE}."
        # Readable by apt's _apt sandbox user when installing a local .deb.
        chmod 755 "$WORK_DIR"
    fi
}

# iptables/ip6tables with the xtables lock wait. Without -w a rule change fails
# immediately whenever Firewalla is rebuilding its own rules.
ipt() {
    local tool="$1"
    shift
    "$tool" -w "$IPT_WAIT_SECONDS" "$@"
}

is_ipv4() {
    local octet
    local -a octets
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a octets <<<"$1"
    for octet in "${octets[@]}"; do
        [ "$((10#$octet))" -le 255 ] || return 1
    done
}

is_ipv6() {
    local a="$1" group n=0
    local -a groups
    [[ "$a" =~ ^[0-9A-Fa-f:]+$ && "$a" == *:*:* ]] || return 1
    [[ "$a" != *:::* ]] || return 1
    [[ "$a" != :* || "$a" == ::* ]] || return 1
    [[ "$a" != *: || "$a" == *:: ]] || return 1
    IFS=: read -r -a groups <<<"$a"
    for group in "${groups[@]}"; do
        [ -n "$group" ] || continue
        [ "${#group}" -le 4 ] || return 1
        n=$((n + 1))
    done
    if [[ "$a" == *::* ]]; then
        [[ "${a/::/}" != *::* ]] && [ "$n" -le 7 ]   # "::" at most once
    else
        [ "$n" -eq 8 ]
    fi
}

is_ip() { is_ipv4 "$1" || is_ipv6 "$1"; }

# dpkg status of a package: "installed", "config-files" (removed, config left),
# or "" (not known to dpkg / anything else).
pkg_state() {
    local status
    status="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)"
    case "$status" in
        *" installed")    echo installed ;;
        *" config-files") echo config-files ;;
        *)                echo "" ;;
    esac
}

# True if a package's files are on disk (installed, or marked for removal but
# not yet removed). Packages with only leftover config files don't count.
pkg_present() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *" installed" ]]
}

statime_installed() {
    [ "$(dpkg-query -W -f='${Status}' "$STATIME_PACKAGE" 2>/dev/null || true)" = "install ok installed" ]
}

installed_version() {
    dpkg-query -W -f='${Version}' "$STATIME_PACKAGE" 2>/dev/null || true
}

statime_ctl_bin() {
    local bin
    bin="$(command -v statime 2>/dev/null || true)"
    if [ -z "$bin" ]; then
        bin="$(dpkg -L "$STATIME_PACKAGE" 2>/dev/null | grep '/bin/statime$' | head -n1 || true)"
    fi
    if [ -n "$bin" ] && [ -x "$bin" ]; then
        echo "$bin"
    fi
}

# Every package change goes through Firewalla's apt-get.sh, never plain
# apt-get or dpkg: on boxes whose root is a RAM overlay, the wrapper also
# applies the change to the underlying disk (overlayroot-chroot), and it
# repairs an interrupted dpkg run (`dpkg --configure -a`) before each call.
# It finds out which kind of box this is from ${FIREWALLA_HOME}/platform, and
# `sudo` (this script re-runs itself with it) clears FIREWALLA_HOME -- without
# it, a package would land only in the overlay and vanish at reboot. Plain
# apt-get is never used as a fallback for the same reason. Read-only queries
# (dpkg-query, dpkg-deb, dpkg --print-architecture) don't need the wrapper.
run_apt() {
    if [ ! -x "$APT_GET_WRAPPER" ]; then
        log "ERROR: ${APT_GET_WRAPPER} not found; refusing to change packages with plain apt-get (changes would not survive a reboot)."
        return 1
    fi
    FIREWALLA_HOME="${FIREWALLA_HOME:-$FIREWALLA_HOME_DIR}" DEBIAN_FRONTEND=noninteractive \
        "$APT_GET_WRAPPER" "$@"
}

# ─────────────────── ENV FILE: PARSING ──────────────────────
# Makes sure the named variable is an indexed array: an unset one becomes an
# empty array (so "${name[@]}" is safe under set -u); a plain string is refused,
# because a missing "( )" would otherwise silently turn into a single entry.
ensure_array_var() {
    local name="$1" file="$2" decl
    if ! decl="$(declare -p "$name" 2>/dev/null)"; then
        declare -ga "$name=()"
        return 0
    fi
    [[ "$decl" == "declare -a"* ]] \
        || die "$name in $file must be an array: $name=( \"...\" \"...\" )"
}

# Parses a server entry, "hostname:ip" or just "hostname".
# Sets SERVER_HOST and SERVER_IP (empty when the entry has no pinned IP).
# Returns 1 if the entry is malformed.
parse_server_entry() {
    local entry="$1"
    SERVER_HOST="${entry%%:*}"
    SERVER_IP=""
    [[ "$entry" == *:* ]] && SERVER_IP="${entry#*:}"
    [[ "$SERVER_HOST" =~ $HOSTNAME_RE ]] || return 1
    if [[ "$entry" == *:* ]]; then
        # glibc silently skips a bad address in /etc/hosts, which would quietly
        # turn the pin into a DNS lookup; reject it here instead.
        is_ip "$SERVER_IP" || return 1
    fi
    return 0
}

# Parses a pool entry, "address[:count[:srv|nosrv]]".
# Sets POOL_ADDR, POOL_COUNT and POOL_SRV ("true"/"false", as written to
# statime.toml). The address may end in "." (a fully qualified name, so the
# resolver never appends a search domain). Returns 1 if malformed.
parse_pool_entry() {
    local entry="$1" extra
    IFS=':' read -r POOL_ADDR POOL_COUNT POOL_SRV extra <<<"$entry"
    [ -z "$extra" ] || return 1
    : "${POOL_COUNT:=$DEFAULT_POOL_COUNT}"
    case "${POOL_SRV:-srv}" in
        srv)   POOL_SRV="true" ;;
        nosrv) POOL_SRV="false" ;;
        *)     return 1 ;;
    esac
    [[ "${POOL_ADDR%.}" =~ $HOSTNAME_RE ]] || return 1
    [[ "$POOL_COUNT" =~ ^[1-9][0-9]*$ ]] && [ "$POOL_COUNT" -le "$MAX_POOL_COUNT" ] || return 1
    return 0
}

# Human summary of what the env file configures, e.g. "6 NTS servers and 1 NTS pool".
sources_summary() {
    local s="${#STATIME_NTS_SERVERS[@]}" p="${#STATIME_NTS_POOLS[@]}" out=""
    [ "$s" -gt 0 ] && out="${s} NTS server$([ "$s" -eq 1 ] || echo s)"
    if [ "$p" -gt 0 ]; then
        [ -n "$out" ] && out="${out} and "
        out="${out}${p} NTS pool$([ "$p" -eq 1 ] || echo s)"
    fi
    printf '%s' "$out"
}

# The file is sourced by a root script: it must be root-owned and not
# group/world-writable, or editing it would be a root escalation.
check_root_owned_file() {
    local file="$1" owner perms
    owner="$(stat -c '%u' "$file")"
    perms="$(stat -c '%a' "$file")"
    [ "$owner" = "0" ] || die "$file is not owned by root. Refusing to source it."
    if (( (8#$perms & 8#022) != 0 )); then
        die "$file is group/world-writable (mode $perms). Run: chmod 644 $file"
    fi
}

load_env() {
    ensure_env_file
    # Check (and later rewrite) the real file, not a symlink pointing at it.
    ENV_FILE="$(readlink -f -- "$ENV_FILE")"
    check_root_owned_file "$ENV_FILE"
    # A file saved with Windows line endings puts a carriage return into every
    # value, which fails below with a confusing "malformed entry" message.
    if grep -q $'\r' "$ENV_FILE"; then
        die "$ENV_FILE has Windows (CRLF) line endings. Fix with: sudo sed -i 's/\\r\$//' $ENV_FILE"
    fi

    # shellcheck source=statime.env
    source "$ENV_FILE"

    # Both lists are optional on their own, but together need at least one source.
    ensure_array_var STATIME_NTS_SERVERS "$ENV_FILE"
    ensure_array_var STATIME_NTS_POOLS "$ENV_FILE"
    if [ "${#STATIME_NTS_SERVERS[@]}" -eq 0 ] && [ "${#STATIME_NTS_POOLS[@]}" -eq 0 ]; then
        die "No time sources in $ENV_FILE: STATIME_NTS_SERVERS and STATIME_NTS_POOLS are both empty."
    fi

    local entry
    local -A seen_hosts=() seen_pools=()
    for entry in "${STATIME_NTS_SERVERS[@]}"; do
        parse_server_entry "$entry" \
            || die "Malformed STATIME_NTS_SERVERS entry '$entry' (expected hostname:ip or hostname, with a valid IPv4/IPv6 address)."
        # Two entries for one name would pin conflicting addresses and count
        # the same server twice.
        [ -z "${seen_hosts[$SERVER_HOST]:-}" ] \
            || die "STATIME_NTS_SERVERS lists ${SERVER_HOST} more than once; keep one entry."
        seen_hosts[$SERVER_HOST]=1
    done
    for entry in "${STATIME_NTS_POOLS[@]}"; do
        parse_pool_entry "$entry" \
            || die "Malformed STATIME_NTS_POOLS entry '$entry' (expected address[:count[:srv|nosrv]], count 1-${MAX_POOL_COUNT})."
        [ -z "${seen_pools[${POOL_ADDR%.}]:-}" ] \
            || die "STATIME_NTS_POOLS lists ${POOL_ADDR%.} more than once; keep one entry."
        seen_pools[${POOL_ADDR%.}]=1
    done

    : "${STATIME_OBSERVATION_PATH:=$DEFAULT_OBSERVATION_PATH}"
    [[ "$STATIME_OBSERVATION_PATH" =~ ^/[A-Za-z0-9._/-]+$ ]] \
        || die "STATIME_OBSERVATION_PATH must be an absolute path (got '$STATIME_OBSERVATION_PATH')."

    : "${STATIME_VERSION:=}"
    : "${STATIME_DEB_URL:=}"
    : "${STATIME_DEB_SHA256:=}"
    : "${STATIME_RELEASE_BASE_URL:=$DEFAULT_RELEASE_BASE_URL}"
    : "${STATIME_VERIFY_RESOLVER:=$DEFAULT_VERIFY_RESOLVER}"
    is_ip "$STATIME_VERIFY_RESOLVER" \
        || die "STATIME_VERIFY_RESOLVER must be an IP address (got '$STATIME_VERIFY_RESOLVER')."
    [[ "$STATIME_RELEASE_BASE_URL" =~ ^https://[^[:space:]]+[^/]$ ]] \
        || die "STATIME_RELEASE_BASE_URL must be an https:// URL without a trailing slash (got '$STATIME_RELEASE_BASE_URL')."
    if [ -n "$STATIME_DEB_SHA256" ] && [[ ! "$STATIME_DEB_SHA256" =~ ^[0-9A-Fa-f]{64}$ ]]; then
        die "STATIME_DEB_SHA256 is not a 64-character hex SHA256."
    fi
}

# ─────────────────── ENV FILE: CREATION / MIGRATION ──────────────────────
# Renders a complete, commented statime.env from ENV_OUT_SERVERS,
# ENV_OUT_POOLS, ENV_OUT_RESOLVER and ENV_OUT_VERSION. Used for the default
# file (--print-default-env, fresh installs) and for the ntpd-rs.env migration,
# so the repo's statime.env and generated files never drift apart.
ENV_OUT_SERVERS=()
ENV_OUT_POOLS=()
ENV_OUT_RESOLVER="$DEFAULT_VERIFY_RESOLVER"
ENV_OUT_VERSION="$DEFAULT_STATIME_VERSION"
ENV_OUT_ORIGIN=""

render_env_file() {
    local entry
    cat <<'EOF'
# =============================================================================
# Statime NTS Configuration — EDIT THIS FILE, not the installer script.
#
# Location: /home/pi/.firewalla/config/statime.env
# (Not /etc: Firewalla reverts changes under /etc at every reboot.)
#
# After changing anything below, apply it with:
#   sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --update-config
# (Package settings are applied by the next normal run or reboot, not by --update-config.)
#
# This file is sourced directly by a root-running script, so it must be owned
# by root and must not be group- or world-writable (chmod 644 or 600), and use
# Unix (LF) line endings. The script refuses to run otherwise.
#
# --update-config regenerates /etc/hosts (the pinned IP block),
# /etc/statime/statime.toml and the NTP intercept rules from what's defined
# here, and restarts statime only if something changed. It does NOT
# re-download or reinstall the statime package.
EOF
    if [ -n "$ENV_OUT_ORIGIN" ]; then
        echo "#"
        echo "# ${ENV_OUT_ORIGIN}"
    fi
    cat <<'EOF'
# =============================================================================

# -----------------------------------------------------------------------------
# NTS time servers
#
# One entry per server, format:  "hostname:ip_address"  or just  "hostname"
#
#   hostname   -> used as the NTS source address in statime.toml, and as the
#                 hostname side of the /etc/hosts pin.
#   ip_address -> used as the IP side of the /etc/hosts pin, so the NTS
#                 handshake connects to a known-good IP instead of depending
#                 on the box's own DNS resolver. Must be a valid IPv4 or IPv6
#                 address.
#
# Leave off ":ip_address" for names that should NOT be pinned -- e.g. names
# that hand out a different, nearby server per lookup (geo-DNS), such as
# "0.ke.sectime.org". Those are resolved through normal DNS.
#
# To add a server: add a new "hostname:ip" line inside the parentheses.
# To remove a server: delete its line.
# To change a server's IP (e.g. it moved): edit the ip_address part.
# List each hostname only once.
# This list may be empty only if STATIME_NTS_POOLS below has an entry.
# --verify-sources --fix edits only the entries inside these parentheses.
# -----------------------------------------------------------------------------
EOF
    echo "STATIME_NTS_SERVERS=("
    for entry in "${ENV_OUT_SERVERS[@]}"; do
        printf '  "%s"\n' "$entry"
    done
    echo ")"
    cat <<'EOF'

# -----------------------------------------------------------------------------
# NTS pools (experimental in Statime)
#
# A pool is one entry that gives statime several servers, the way pool.ntp.org
# does for plain NTP. One entry per pool, format:
#
#   "address[:count[:srv|nosrv]]"
#
#   address -> pool name. A trailing "." is allowed (fully qualified, so no
#              local search domain is ever appended).
#   count   -> how many servers to use from this pool, 1-16 (default 4). Each
#              one counts as a separate time source.
#   srv     -> (default) find servers through DNS SRV records at
#              _ntske._tcp.<address>. The name itself needs no A/AAAA record.
#              Statime only accepts these SRV answers if they validate with
#              DNSSEC through this box's own resolver (/etc/resolv.conf);
#              --verify-sources checks that.
#   nosrv   -> connect to <address> as a pool key-exchange server instead.
#
# Pool servers are discovered at run time, so they are never pinned in
# /etc/hosts. Generates, for "srv.sectime.org.":
#
#   [[source]]
#   type = "ntp-pool"
#   nts = true
#   enable-srv-resolution = true
#   address = "srv.sectime.org."
#   count = 4
#
# Example (sectime.org, an experimental NTS pool -- read https://sectime.org/terms
# before enabling it):
#   STATIME_NTS_POOLS=(
#     "srv.sectime.org.:4"
#   )
# -----------------------------------------------------------------------------
EOF
    echo "STATIME_NTS_POOLS=("
    for entry in "${ENV_OUT_POOLS[@]}"; do
        printf '  "%s"\n' "$entry"
    done
    echo ")"
    cat <<EOF

# -----------------------------------------------------------------------------
# Observability socket path
#
# Used by \`statime status\` to query the daemon. Keep it under /run/statime/:
# that directory is created for the daemon by systemd (RuntimeDirectory).
# -----------------------------------------------------------------------------
STATIME_OBSERVATION_PATH="${DEFAULT_OBSERVATION_PATH}"

# -----------------------------------------------------------------------------
# Server check (--verify-sources)
#
# DNS server used to look up each hostname's current address. It is queried
# directly so the answer isn't just the /etc/hosts pin. Must be an IP address.
# -----------------------------------------------------------------------------
STATIME_VERIFY_RESOLVER="${ENV_OUT_RESOLVER}"

# -----------------------------------------------------------------------------
# Statime package
#
# STATIME_VERSION   Official Statime release to install (2.x; prereleases look
#                   like 2.0.0-alpha.20261204). The script builds the download
#                   URL for this box's architecture (amd64 on Gold series,
#                   arm64 on Purple/Gold SE, ...) and checks it against the
#                   release's SHA256SUMS.
#
# STATIME_DEB_URL   Optional. A full https:// URL to a .deb that overrides
#                   STATIME_VERSION (e.g. your own build).
#
# STATIME_DEB_SHA256  Optional. Pin the exact package hash. Required for a
#                   custom STATIME_DEB_URL to be verified; if set it is also
#                   checked for official releases.
#
# STATIME_RELEASE_BASE_URL  Optional. Where official releases are downloaded
#                   from (<base>/v<version>/<asset>). Statime is still released
#                   from the ntpd-rs repository; change this only if upstream
#                   moves its releases.
#
# Changing these takes effect on the next normal run (or reboot).
# -----------------------------------------------------------------------------
STATIME_VERSION="${ENV_OUT_VERSION}"
STATIME_DEB_URL=""
STATIME_DEB_SHA256=""
STATIME_RELEASE_BASE_URL="${DEFAULT_RELEASE_BASE_URL}"
EOF
}

# Prints the first ntpd-rs env file that exists, or nothing.
find_legacy_env() {
    local f
    for f in "${LEGACY_ENV_FILES[@]}"; do
        if [ -f "$f" ]; then
            printf '%s' "$f"
            return 0
        fi
    done
}

# Reads servers, pools and the verify resolver from an ntpd-rs.env into
# ENV_OUT_SERVERS / ENV_OUT_POOLS / ENV_OUT_RESOLVER. The file is sourced in a
# subshell so none of its variables leak into this script; malformed entries
# are skipped with a warning rather than carried over.
read_legacy_env() {
    local file="$1" kind value copy
    local -A seen_hosts=() seen_pools=()
    check_root_owned_file "$file"
    # Sourced from a copy without carriage returns: a file saved with Windows
    # line endings doesn't parse otherwise.
    ensure_work_dir
    copy="${WORK_DIR}/legacy.env"
    tr -d '\r' < "$file" > "$copy"
    ENV_OUT_SERVERS=()
    ENV_OUT_POOLS=()
    ENV_OUT_RESOLVER="$DEFAULT_VERIFY_RESOLVER"
    while IFS=$'\t' read -r kind value; do
        case "$kind" in
            S)
                if ! parse_server_entry "$value"; then
                    log "WARNING: skipping malformed server '$value' from $file."
                elif [ -n "${seen_hosts[$SERVER_HOST]:-}" ]; then
                    # statime.env refuses duplicates; carrying one over would
                    # stop every run after the migration.
                    log "WARNING: skipping duplicate server '$value' from $file (kept the first ${SERVER_HOST} entry)."
                else
                    seen_hosts[$SERVER_HOST]=1
                    ENV_OUT_SERVERS+=("$value")
                fi
                ;;
            P)
                if ! parse_pool_entry "$value"; then
                    log "WARNING: skipping malformed pool '$value' from $file."
                elif [ -n "${seen_pools[${POOL_ADDR%.}]:-}" ]; then
                    log "WARNING: skipping duplicate pool '$value' from $file."
                else
                    seen_pools[${POOL_ADDR%.}]=1
                    ENV_OUT_POOLS+=("$value")
                fi
                ;;
            R)
                if is_ip "$value"; then
                    ENV_OUT_RESOLVER="$value"
                fi
                ;;
        esac
    done < <(
        # shellcheck disable=SC1090
        source "$copy" >/dev/null 2>&1 || exit 1
        for value in "${NTPD_RS_NTS_SERVERS[@]+"${NTPD_RS_NTS_SERVERS[@]}"}"; do
            printf 'S\t%s\n' "$value"
        done
        for value in "${NTPD_RS_NTS_POOLS[@]+"${NTPD_RS_NTS_POOLS[@]}"}"; do
            printf 'P\t%s\n' "$value"
        done
        printf 'R\t%s\n' "${NTPD_RS_VERIFY_RESOLVER:-}"
    )
}

# Makes sure ENV_FILE exists. On the first run it is created once, either
# migrated from ntpd-rs.env (switch-over) or with the default servers (fresh
# install). An existing statime.env is never touched.
ensure_env_file() {
    local legacy tmp
    [ -f "$ENV_FILE" ] && return 0
    ensure_work_dir
    tmp="${WORK_DIR}/statime.env"
    legacy="$(find_legacy_env)"
    ENV_OUT_VERSION="$DEFAULT_STATIME_VERSION"
    if [ -n "$legacy" ]; then
        read_legacy_env "$legacy"
        if [ "${#ENV_OUT_SERVERS[@]}" -eq 0 ] && [ "${#ENV_OUT_POOLS[@]}" -eq 0 ]; then
            die "$legacy has no usable NTPD_RS_NTS_SERVERS or NTPD_RS_NTS_POOLS; create $ENV_FILE by hand (see --print-default-env)."
        fi
        ENV_OUT_ORIGIN="Migrated from ${legacy} on $(date +%F) by ${SCRIPT_NAME}."
        render_env_file > "$tmp"
        log "Migrated ${#ENV_OUT_SERVERS[@]} servers and ${#ENV_OUT_POOLS[@]} pools from $legacy to $ENV_FILE (the old file is kept)."
    else
        ENV_OUT_SERVERS=("${DEFAULT_NTS_SERVERS[@]}")
        ENV_OUT_POOLS=()
        ENV_OUT_RESOLVER="$DEFAULT_VERIFY_RESOLVER"
        ENV_OUT_ORIGIN=""
        render_env_file > "$tmp"
        log "Created $ENV_FILE with the default NTS servers; edit it and run --update-config to change them."
    fi
    # Runs as root, so the new file is root-owned, as load_env requires. Written
    # atomically: a half-written file would exist from then on and never be
    # regenerated.
    write_if_changed "$ENV_FILE" "$tmp" 644 || die "Could not write $ENV_FILE."
}

print_default_env() {
    ENV_OUT_SERVERS=("${DEFAULT_NTS_SERVERS[@]}")
    ENV_OUT_POOLS=()
    ENV_OUT_RESOLVER="$DEFAULT_VERIFY_RESOLVER"
    ENV_OUT_VERSION="$DEFAULT_STATIME_VERSION"
    ENV_OUT_ORIGIN=""
    render_env_file
}

# ─────────────────── NETWORK DISCOVERY ──────────────────────
is_excluded_iface() {
    local iface="$1" wan_ifaces="$2"
    case "$iface" in
        docker*|br-*|virbr*|lxc*|lxdbr*|cni*|podman*|veth*) return 0 ;;
    esac
    [[ "$iface" =~ (wan|ppp|tun|wg|vpn) ]] && return 0
    [[ " $wan_ifaces " == *" $iface "* ]] && return 0
    return 1
}

has_ipv4() {
    $IP -4 -o addr show dev "$1" 2>/dev/null | grep -q ' inet '
}

# Populates LAN_IFACES, LAN_V4_ADDRS and LAN_V6_TARGET.
discover_network() {
    local wan_ifaces iface addr v6
    wan_ifaces="$($IP -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u | tr '\n' ' ')"

    LAN_IFACES=()
    for iface in $($IP -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1); do
        if ! is_excluded_iface "$iface" "$wan_ifaces" && has_ipv4 "$iface"; then
            LAN_IFACES+=("$iface")
        fi
    done
    if [ "${#LAN_IFACES[@]}" -eq 0 ]; then
        for iface in $($IP -o link show 2>/dev/null | awk -F': ' '$2 ~ /^(eth|en|wl)/ {print $2}' | cut -d'@' -f1); do
            if ! is_excluded_iface "$iface" "$wan_ifaces" && has_ipv4 "$iface"; then
                LAN_IFACES+=("$iface")
            fi
        done
    fi
    [ "${#LAN_IFACES[@]}" -gt 0 ] || die "No LAN interfaces detected. Cannot configure statime."

    LAN_V4_ADDRS=()
    LAN_V6_TARGET=()
    for iface in "${LAN_IFACES[@]}"; do
        while read -r addr; do
            [ -n "$addr" ] && LAN_V4_ADDRS+=("$addr")
        done < <($IP -4 -o addr show dev "$iface" | awk '{print $4}' | cut -d'/' -f1)

        # Prefer a stable ULA (fc00::/7) over a delegated global prefix.
        v6="$($IP -6 -o addr show dev "$iface" scope global -tentative -deprecated 2>/dev/null \
              | awk '{print $4}' | cut -d'/' -f1 \
              | awk 'tolower($0) ~ /^f[cd]/ {ula = ula ? ula : $0} !first {first = $0} END {print (ula ? ula : first)}')"
        if [ -n "$v6" ]; then
            LAN_V6_TARGET["$iface"]="$v6"
        fi
    done

    log "LAN interfaces: ${LAN_IFACES[*]}"
    log "IPv4 listen addresses: ${LAN_V4_ADDRS[*]}"
    for iface in "${LAN_IFACES[@]}"; do
        if [ -n "${LAN_V6_TARGET[$iface]:-}" ]; then
            log "IPv6 listen address on ${iface}: ${LAN_V6_TARGET[$iface]}"
        fi
    done
}

# ─────────────────── INSTALL STATE ──────────────────────
# Sets INSTALL_STATE:
#   maintain     statime is installed (any ntpd-rs leftovers are still cleaned up)
#   switch-over  ntpd-rs is installed and statime is not
#   fresh        neither is installed
detect_install_state() {
    if statime_installed; then
        INSTALL_STATE="maintain"
    elif pkg_present "$LEGACY_PACKAGE"; then
        INSTALL_STATE="switch-over"
    else
        INSTALL_STATE="fresh"
    fi
}

# ─────────────────── PACKAGE ──────────────────────
# Debian version of a release: cargo-deb turns the semver prerelease dash into
# "~" (sorts before the final release) and appends revision "-1".
deb_version_for() {
    local version="$1" tilde="~"
    printf '%s-1' "${version/-/$tilde}"
}

# File name of the .deb as listed in SHA256SUMS (with "~").
deb_file_name() {
    printf '%s_%s_%s.deb' "$STATIME_PACKAGE" "$(deb_version_for "$1")" "$2"
}

# File name of the same .deb as a GitHub release asset: GitHub replaces "~"
# with "." in asset names.
deb_asset_name() {
    local name
    name="$(deb_file_name "$1" "$2")"
    printf '%s' "${name//\~/.}"
}

official_package_url() {
    local version="$1" arch
    [[ "$version" =~ $STATIME_VERSION_RE ]] \
        || die "STATIME_VERSION='$version' is not a Statime 2.x release (e.g. ${DEFAULT_STATIME_VERSION})."
    arch="$(dpkg --print-architecture)"
    echo "${STATIME_RELEASE_BASE_URL}/v${version}/$(deb_asset_name "$version" "$arch")"
}

# Precedence: command-line URL > STATIME_DEB_URL > STATIME_VERSION > built-in default version.
resolve_package_url() {
    local cli_url="$1"
    if [ -n "$cli_url" ]; then
        echo "$cli_url"
    elif [ -n "$STATIME_DEB_URL" ]; then
        echo "$STATIME_DEB_URL"
    elif [ -n "$STATIME_VERSION" ]; then
        official_package_url "$STATIME_VERSION"
    else
        official_package_url "$DEFAULT_STATIME_VERSION"
    fi
}

validate_url() {
    [[ "$1" =~ ^https://[^[:space:]]+\.deb$ ]] || die "Package URL must be an https:// link to a .deb (got '$1')."
}

# Bounded in total time (a stalled transfer would otherwise hold the run lock
# forever) and https-only, redirects included.
download_file() {
    local url="$1" dest="$2"
    rm -f -- "$dest"
    if command -v curl &>/dev/null; then
        curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 5 \
            --connect-timeout 15 --max-time "$DOWNLOAD_MAX_TIME" -o "$dest" "$url"
    elif command -v wget &>/dev/null; then
        timeout "$DOWNLOAD_MAX_TIME" wget -q --https-only --tries=3 --timeout=15 -O "$dest" "$url"
    else
        log "ERROR: Neither curl nor wget is available."
        return 1
    fi
}

# Expected SHA256 for an asset from a SHA256SUMS file. Accepts the name with
# "~" (as cargo-deb wrote it) or with "." (as GitHub serves it), with or
# without sha256sum's binary-mode "*" prefix. Prints nothing if not listed.
sha256_from_sums() {
    local sums="$1" asset="$2" real
    # Undo GitHub's "~" -> "." for the version part only: <pkg>_<ver>-<rev>_<arch>.deb
    real="$(sed -E 's/^([^_]+_[0-9]+\.[0-9]+\.[0-9]+)\.([^_]*-[0-9]+_[^_]+\.deb)$/\1~\2/' <<<"$asset")"
    awk -v a="$asset" -v r="$real" '
        { n = $2; sub(/^\*/, "", n) }
        n == a || n == r { print tolower($1); exit }
    ' "$sums"
}

# Checks package name, 2.x version and SHA256. Returns non-zero on any failure.
verify_package() {
    local deb="$1" url="$2" pkg version actual expected=""
    pkg="$(dpkg-deb -f "$deb" Package 2>/dev/null || true)"
    version="$(dpkg-deb -f "$deb" Version 2>/dev/null || true)"
    if [ "$pkg" != "$STATIME_PACKAGE" ]; then
        log "ERROR: downloaded file is not the statime package (Package: '${pkg}')."
        return 1
    fi
    if [[ "$version" != 2.* ]]; then
        log "ERROR: statime ${version} is not 2.x."
        return 1
    fi
    # The control fields above sit at the start of the archive, so a truncated
    # download still passes them. Read the whole payload: without a SHA256 to
    # check (custom URL) this is the only thing that catches it.
    if ! dpkg-deb --fsys-tarfile "$deb" >/dev/null 2>&1; then
        log "ERROR: the downloaded package is incomplete or corrupt."
        return 1
    fi

    actual="$(sha256sum "$deb" | awk '{print $1}')"
    if [ -n "$STATIME_DEB_SHA256" ]; then
        expected="${STATIME_DEB_SHA256,,}"
    elif [[ "$url" == "${STATIME_RELEASE_BASE_URL}/"* ]]; then
        local sums="${WORK_DIR}/SHA256SUMS" name
        name="$(basename "$url")"
        if ! download_file "$(dirname "$url")/SHA256SUMS" "$sums"; then
            log "ERROR: could not download SHA256SUMS for this release."
            return 1
        fi
        expected="$(sha256_from_sums "$sums" "$name")"
        if [ -z "$expected" ]; then
            log "ERROR: $name is not listed in the release SHA256SUMS."
            return 1
        fi
    else
        log "WARNING: custom package URL and no STATIME_DEB_SHA256 set; integrity not verified."
        return 0
    fi

    if [ "$actual" != "$expected" ]; then
        log "ERROR: SHA256 mismatch (expected ${expected}, got ${actual})."
        return 1
    fi
    log "Verified statime ${version} (sha256 ${actual})."
}

# Records which URL and version were installed, so later runs skip the download.
# Line 1: URL, line 2: package version.
record_installed() {
    local url="$1" version="$2"
    printf '%s\n%s\n' "$url" "$version" > "${WORK_DIR}/installed-url" \
        && write_if_changed "$INSTALLED_URL_FILE" "${WORK_DIR}/installed-url" 644
}

# Downloads, verifies and installs. When ntpd-rs is installed it is removed in
# the same apt transaction ("ntpd-rs-"), so a failed install leaves it running.
# Returns non-zero (never exits) on failure. Runs inside an `if`, where set -e
# is off, so every step is checked explicitly.
install_package() {
    local url="$1" deb attempt want_version
    local -a extra=()
    ensure_work_dir
    deb="${WORK_DIR}/$(basename "$url")"

    log "Downloading statime from: ${url}"
    if ! download_file "$url" "$deb"; then
        log "ERROR: download failed (is this release published for $(dpkg --print-architecture)?)."
        return 1
    fi
    chmod 644 "$deb" || return 1
    verify_package "$deb" "$url" || return 1
    want_version="$(dpkg-deb -f "$deb" Version)" || return 1

    if pkg_present "$LEGACY_PACKAGE"; then
        log "ntpd-rs is installed; it will be removed in the same transaction."
        extra=("${LEGACY_PACKAGE}-")
        # From here on ntpd-rs may be removed at any moment; its hook must not
        # reinstall it at the next boot if this run is cut off mid-transaction.
        park_legacy_hooks || return 1
    fi

    # An install cut off by power loss leaves dpkg half-done; apt-get.sh runs
    # `dpkg --configure -a` before each attempt, which repairs it.
    for attempt in 1 2 3; do
        log "Install attempt ${attempt}/3..."
        # apt-get.sh can exit non-zero even when apt succeeded, so judge the
        # result by what dpkg reports afterwards, not by the exit code.
        run_apt -y -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confold \
            --allow-downgrades install "$deb" "${extra[@]}" || true
        if statime_installed && [ "$(installed_version)" = "$want_version" ]; then
            log "statime ${want_version} installed."
            # Without the record the next run downloads and reinstalls again.
            record_installed "$url" "$want_version" \
                || log "WARNING: could not write ${INSTALLED_URL_FILE}; the next run will reinstall the package."
            return 0
        fi
        [ "$attempt" -lt 3 ] && sleep 10
    done
    log "ERROR: failed to install statime."
    return 1
}

# True if statime 2.x is installed from $1 and is still the version that was
# installed from it (a package changed by hand since then is reinstalled).
installed_from_url() {
    local url="$1" current rec_url="" rec_version=""
    current="$(installed_version)"
    statime_installed && [[ "$current" == 2.* ]] || return 1
    if [ -f "$INSTALLED_URL_FILE" ]; then
        { IFS= read -r rec_url; IFS= read -r rec_version; } < "$INSTALLED_URL_FILE" || true
    fi
    [ "$rec_url" = "$url" ] || return 1
    # Files written by older versions of this script hold only the URL.
    [ -z "$rec_version" ] || [ "$rec_version" = "$current" ]
}

# Returns 0 when statime is installed (freshly or already), 1 when it could not
# be installed but an existing ntpd-rs setup was left in place. Exits when
# there is no working time daemon to fall back on.
ensure_package() {
    local url="$1"
    ensure_work_dir
    if installed_from_url "$url"; then
        log "statime $(installed_version) already installed from the configured URL."
        return 0
    fi
    if install_package "$url"; then
        return 0
    fi
    # A failed upgrade (e.g. WAN not up yet at boot) must not stop enforcement.
    if statime_installed && [[ "$(installed_version)" == 2.* ]]; then
        log "WARNING: keeping installed statime $(installed_version); will retry the package on the next run."
        return 0
    fi
    # No statime: put back the ntpd-rs hooks this or an earlier, interrupted
    # switch-over attempt parked, so ntpd-rs stays in charge (and, if the
    # transaction removed it, reinstalls itself at the next boot).
    unpark_legacy_hooks
    if pkg_present "$LEGACY_PACKAGE"; then
        log "Switch-over postponed: statime could not be installed, so ntpd-rs and its hook were left untouched. Will retry on the next run."
        return 1
    fi
    die "statime is not installed and the package could not be installed."
}

# ─────────────────── SWITCH-OVER: RETIRE NTPD-RS ──────────────────────
# Prints file $1 without the block(s) marked by lines $2 / $3. Returns 1 and
# prints nothing if the markers don't form clean BEGIN/END pairs (a BEGIN
# without an END, an END without a BEGIN, or nested BEGINs): guessing where
# such a block ends could delete unrelated lines, so the caller must leave the
# file alone.
strip_marked_block() {
    local file="$1" begin="$2" end="$3"
    awk -v b="$begin" -v e="$end" '
        $0 == b { if (inblk) { bad = 1; exit } inblk = 1; next }
        $0 == e { if (!inblk) { bad = 1; exit } inblk = 0; next }
        inblk   { next }
                { out = out $0 ORS }
        END     { if (bad || inblk) exit 1; printf "%s", out }
    ' "$file"
}

hosts_marker_warning() {
    log "WARNING: ${HOSTS_FILE} has an unmatched '$1' / '$2' marker, so it was left unchanged. Remove the stray marker line by hand${3:+; $3}."
}

# Renames every enabled install_and_enforce_ntpd-rs*.sh hook to *.disabled, so
# Firewalla no longer re-runs it: it would reinstall ntpd-rs, which conflicts
# with statime. Returns 1 if a hook could not be renamed.
disable_legacy_hooks() {
    local hook
    [ -d "$POST_MAIN_DIR" ] || return 0
    for hook in "$POST_MAIN_DIR"/$LEGACY_HOOK_GLOB; do
        [ -f "$hook" ] || continue
        mv -f -- "$hook" "${hook}.disabled" || return 1
        log "Disabled the ntpd-rs hook: renamed $(basename "$hook") to $(basename "$hook").disabled."
    done
}

# True if $1 is an ntpd-rs hook path inside POST_MAIN_DIR. PARKED_HOOKS_FILE
# lives in a pi-owned directory, so its lines are checked before root acts on them.
is_legacy_hook_path() {
    local hook="$1"
    # shellcheck disable=SC2053  # LEGACY_HOOK_GLOB is a glob on purpose
    [ "$(dirname -- "$hook")" = "$POST_MAIN_DIR" ] && [[ "$(basename -- "$hook")" == $LEGACY_HOOK_GLOB ]]
}

# Disables the ntpd-rs hooks right before the switch-over transaction and
# records which ones, first: if the run is cut off mid-transaction, the hook
# must not reinstall ntpd-rs at the next boot (removing statime again), and if
# the transaction fails, unpark_legacy_hooks puts them back.
park_legacy_hooks() {
    local hook list=""
    [ -d "$POST_MAIN_DIR" ] || return 0
    for hook in "$POST_MAIN_DIR"/$LEGACY_HOOK_GLOB; do
        [ -f "$hook" ] && list+="${hook}"$'\n'
    done
    [ -n "$list" ] || return 0
    ensure_work_dir
    printf '%s' "$list" > "${WORK_DIR}/parked-hooks" \
        && write_if_changed "$PARKED_HOOKS_FILE" "${WORK_DIR}/parked-hooks" 644 \
        && disable_legacy_hooks
}

# Re-enables the hooks park_legacy_hooks disabled (switch-over failed, statime
# not installed), so ntpd-rs keeps being enforced. Only hooks still disabled
# and not replaced in the meantime are renamed back.
unpark_legacy_hooks() {
    local hook
    [ -f "$PARKED_HOOKS_FILE" ] || return 0
    while IFS= read -r hook; do
        is_legacy_hook_path "$hook" || continue
        if [ -f "${hook}.disabled" ] && [ ! -e "$hook" ]; then
            mv -- "${hook}.disabled" "$hook" \
                && log "Re-enabled $(basename "$hook"): ntpd-rs stays in charge until the switch-over succeeds."
        fi
    done < "$PARKED_HOOKS_FILE"
    rm -f -- "$PARKED_HOOKS_FILE"
}

# Removes the rules a script left in its own nat chain and the PREROUTING jump.
# Bounded: a delete that keeps failing must not loop forever. Returns 1 if the
# jump is still there afterwards.
remove_nat_chain() {
    local tool="$1" chain="$2"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        ipt "$tool" -t nat -C PREROUTING -j "$chain" >/dev/null 2>&1 || break
        ipt "$tool" -t nat -D PREROUTING -j "$chain" >/dev/null 2>&1 || true
    done
    ipt "$tool" -t nat -F "$chain" >/dev/null 2>&1 || true
    ipt "$tool" -t nat -X "$chain" >/dev/null 2>&1 || true
    if ipt "$tool" -t nat -C PREROUTING -j "$chain" >/dev/null 2>&1; then
        log "ERROR: $(basename "$tool") still jumps to ${chain}; remove it by hand: $(basename "$tool") -t nat -D PREROUTING -j ${chain}"
        return 1
    fi
}

# Removes only the drop-in the given script wrote (override.conf), keeping any
# others in the same directory. Returns 1 if there was no drop-in directory.
remove_unit_override() {
    local dir="${SYSTEMD_DIR}/${1}.service.d"
    [ -d "$dir" ] || return 1
    rm -f -- "${dir}/override.conf"
    rmdir -- "$dir" 2>/dev/null || true   # only if now empty
}

# Removes everything install_and_enforce_ntpd-rs.sh set up that statime does
# not reuse. Safe to run on every pass: each step is a no-op once done.
retire_ntpd_rs() {
    local tool unit file tmp changed=0

    for unit in "${LEGACY_UNIT_NAMES[@]}"; do
        if remove_unit_override "$unit"; then
            log "Removed the ${unit}.service override."
            changed=1
        fi
    done
    [ "$changed" -eq 0 ] || $SYSTEMCTL daemon-reload

    for tool in "$IPTABLES" "$IP6TABLES"; do
        if ipt "$tool" -t nat -S "$LEGACY_NAT_CHAIN" >/dev/null 2>&1; then
            remove_nat_chain "$tool" "$LEGACY_NAT_CHAIN" \
                && log "Removed the ${LEGACY_NAT_CHAIN} chain ($(basename "$tool"))."
        fi
    done

    if [ -f "$HOSTS_FILE" ] && grep -qxF "$LEGACY_HOSTS_BEGIN" "$HOSTS_FILE"; then
        ensure_work_dir
        tmp="${WORK_DIR}/hosts.legacy"
        if strip_marked_block "$HOSTS_FILE" "$LEGACY_HOSTS_BEGIN" "$LEGACY_HOSTS_END" > "$tmp"; then
            write_if_changed "$HOSTS_FILE" "$tmp" 644
            [ "$WRITE_CHANGED" -eq 0 ] || log "Removed the ntpd-rs block from $HOSTS_FILE."
        else
            hosts_marker_warning "$LEGACY_HOSTS_BEGIN" "$LEGACY_HOSTS_END"
        fi
    fi

    # Only the pin the ntpd-rs script wrote: same name could be someone else's.
    if [ -f "$LEGACY_APT_PIN_FILE" ] && grep -qxF "$LEGACY_APT_PIN_MARKER" "$LEGACY_APT_PIN_FILE"; then
        rm -f "$LEGACY_APT_PIN_FILE"
        log "Removed the ntpd-rs apt pin $LEGACY_APT_PIN_FILE."
    fi

    for file in "${LEGACY_CONFIG_FILES[@]}"; do
        rm -f "$file"
    done

    # Leftover /etc/ntpd-rs config from the apt removal. Through apt-get.sh like
    # every package change (-nu: no apt-get update needed to purge).
    if [ "$(pkg_state "$LEGACY_PACKAGE")" = "config-files" ]; then
        run_apt -nu purge -y "$LEGACY_PACKAGE" >/dev/null 2>&1 || true
        if [ "$(pkg_state "$LEGACY_PACKAGE")" = "config-files" ]; then
            log "WARNING: could not purge leftover ntpd-rs configuration."
        else
            log "Purged leftover ntpd-rs configuration."
        fi
    fi
}

# ─────────────────── COMPETING SERVICES ──────────────────────
neutralize_conflicts() {
    log "Neutralizing competing NTP services..."
    ensure_work_dir
    {
        echo "Package: ${PIN_PACKAGES[*]}"
        echo "Pin: release *"
        echo "Pin-Priority: -1"
    } > "${WORK_DIR}/pin"
    write_if_changed "$APT_PIN_FILE" "${WORK_DIR}/pin" 644

    # Masking (plus the apt pin above) is what actually keeps these services
    # off; purging below is cleanup on top of it.
    local svc pkg
    for svc in "${COMPETING_SERVICES[@]}"; do
        $SYSTEMCTL stop "${svc}.service" 2>/dev/null || true
        $SYSTEMCTL disable "${svc}.service" 2>/dev/null || true
        $SYSTEMCTL mask "${svc}.service" 2>/dev/null || true
    done

    # Only packages that are really installed: leftover config files
    # ("rc" state) can't run anything. One call for all of them, because
    # Firewalla's apt-get.sh runs `apt-get update` on every invocation.
    local -a to_purge=()
    for pkg in "${PURGE_PACKAGES[@]}"; do
        if pkg_present "$pkg"; then
            to_purge+=("$pkg")
        fi
    done
    [ "${#to_purge[@]}" -gt 0 ] || return 0

    # `apt-get purge -y` also removes every package that depends on these,
    # without asking. Dry-run it (through apt-get.sh, -s) first and only purge
    # if nothing else would go.
    local sim extra
    if ! sim="$(run_apt -nu -s purge "${to_purge[@]}" 2>&1)"; then
        log "WARNING: apt cannot plan purging ${to_purge[*]}; skipping it (the services stay masked and apt-pinned)."
        return 0
    fi
    extra="$(awk '$1 == "Purg" || $1 == "Remv" { sub(/:.*/, "", $2); print $2 }' <<<"$sim" \
        | grep -vxF -f <(printf '%s\n' "${to_purge[@]}") | sort -u | tr '\n' ' ' || true)"
    if [ -n "$extra" ]; then
        log "WARNING: purging ${to_purge[*]} would also remove: ${extra% }. Skipping the purge (the services stay masked and apt-pinned)."
        return 0
    fi

    log "Purging: ${to_purge[*]}..."
    # apt-get.sh can exit non-zero even when apt succeeded, so judge the
    # result by what dpkg reports afterwards, not by the exit code.
    run_apt -nu purge -y "${to_purge[@]}" || true
    for pkg in "${to_purge[@]}"; do
        if pkg_present "$pkg"; then
            log "WARNING: $pkg is still installed (its service stays masked and apt-pinned)."
        else
            log "Purged $pkg."
        fi
    done
}

# ─────────────────── CONFIG FILES ──────────────────────
apply_hosts_block() {
    local tmp="${WORK_DIR}/hosts" base="${WORK_DIR}/hosts.base" entry
    if [ ! -f "$HOSTS_FILE" ]; then
        : > "$base"
    elif ! strip_marked_block "$HOSTS_FILE" "$HOSTS_BEGIN" "$HOSTS_END" > "$base"; then
        hosts_marker_warning "$HOSTS_BEGIN" "$HOSTS_END" "until then the pinned addresses there are not updated"
        return 0
    fi
    {
        cat "$base"
        echo "$HOSTS_BEGIN"
        # Only servers with a pinned IP. Unpinned servers and pools are left to
        # DNS: pool members are discovered at run time and can't be pinned.
        for entry in "${STATIME_NTS_SERVERS[@]}"; do
            parse_server_entry "$entry"
            [ -n "$SERVER_IP" ] || continue
            printf '%-16s %s\n' "$SERVER_IP" "$SERVER_HOST"
        done
        echo "$HOSTS_END"
    } > "$tmp"
    write_if_changed "$HOSTS_FILE" "$tmp" 644
    if [ "$WRITE_CHANGED" -eq 1 ]; then
        log "Updated pinned NTS server addresses in $HOSTS_FILE."
        CONFIG_CHANGED=1
    fi
}

# Prints statime.toml for the loaded env file and the discovered network.
render_statime_config() {
    local entry addr iface
    echo "# Statime NTS configuration for Firewalla."
    echo "# Generated by ${SCRIPT_NAME} from ${ENV_FILE} -- edit that file, not this one."
    echo ""
    echo "[observability]"
    echo "log-level = \"info\""
    echo "observation-path = \"${STATIME_OBSERVATION_PATH}\""
    echo ""
    for entry in "${STATIME_NTS_SERVERS[@]}"; do
        parse_server_entry "$entry"
        echo "[[source]]"
        echo "type = \"ntp\""
        echo "nts = true"
        echo "address = \"${SERVER_HOST}\""
        echo ""
    done
    # Each pool counts as POOL_COUNT sources. With SRV resolution statime looks
    # up _ntske._tcp.<address> and only accepts DNSSEC-validated answers.
    for entry in "${STATIME_NTS_POOLS[@]}"; do
        parse_pool_entry "$entry"
        echo "[[source]]"
        echo "type = \"ntp-pool\""
        echo "nts = true"
        echo "enable-srv-resolution = ${POOL_SRV}"
        echo "address = \"${POOL_ADDR}\""
        echo "count = ${POOL_COUNT}"
        echo ""
    done
    echo "# Serve NTP on every LAN address that intercepted traffic is sent to."
    for addr in "${LAN_V4_ADDRS[@]}"; do
        echo "[[server]]"
        echo "type = \"ntp\""
        echo "listen = \"${addr}:123\""
        echo ""
    done
    # Iterate LAN_IFACES (not the map's keys) so the output order is stable.
    for iface in "${LAN_IFACES[@]}"; do
        [ -n "${LAN_V6_TARGET[$iface]:-}" ] || continue
        echo "[[server]]"
        echo "type = \"ntp\""
        echo "listen = \"[${LAN_V6_TARGET[$iface]}]:123\""
        echo ""
    done
}

apply_statime_config() {
    local tmp="${WORK_DIR}/statime.toml" ctl
    render_statime_config > "$tmp"
    chmod 644 "$tmp"
    ctl="$(statime_ctl_bin)"
    if [ -n "$ctl" ] && ! timeout "$CTL_TIMEOUT" "$ctl" validate --config "$tmp" >/dev/null 2>&1; then
        timeout "$CTL_TIMEOUT" "$ctl" validate --config "$tmp" >&2 || true
        die "Generated statime.toml failed 'statime validate'; leaving $STATIME_CONFIG unchanged."
    fi
    # Keep the running config so a new one that validates but won't start can
    # be backed out (see restore_previous_config).
    PREV_STATIME_CONFIG=""
    if [ -f "$STATIME_CONFIG" ] && ! cmp -s "$tmp" "$STATIME_CONFIG"; then
        PREV_STATIME_CONFIG="${WORK_DIR}/statime.toml.prev"
        cp -- "$STATIME_CONFIG" "$PREV_STATIME_CONFIG"
    fi
    write_if_changed "$STATIME_CONFIG" "$tmp" 644
    if [ "$WRITE_CHANGED" -eq 1 ]; then
        log "Wrote $STATIME_CONFIG."
        CONFIG_CHANGED=1
    fi
}

apply_unit_override() {
    local dir="${SYSTEMD_DIR}/${STATIME_SERVICE}.service.d" tmp="${WORK_DIR}/override.conf"
    cat > "$tmp" <<'EOF'
[Unit]
Conflicts=ntpd-rs.service ntpd-rsd.service chrony.service chronyd.service ntp.service ntpsec.service systemd-timesyncd.service

[Service]
# The upstream unit ships Restart=no; this script only runs at boot and on
# Firewalla service restarts, so let systemd recover crashes in between.
Restart=on-failure
RestartSec=10s
EOF
    write_if_changed "${dir}/override.conf" "$tmp" 644
    if [ "$WRITE_CHANGED" -eq 1 ]; then
        log "Updated ${dir}/override.conf."
    fi
    # Also catches a run that wrote the file but died before the reload: the
    # file is unchanged now, but systemd still runs the old unit definition.
    if [ "$WRITE_CHANGED" -eq 1 ] \
       || [ "$($SYSTEMCTL show -p NeedDaemonReload --value "${STATIME_SERVICE}.service" 2>/dev/null || true)" = "yes" ]; then
        [ "$MARK_RESTART" -eq 0 ] || mark_restart_pending
        $SYSTEMCTL daemon-reload
        CONFIG_CHANGED=1
    fi
}

# ─────────────────── INTERCEPT RULES ──────────────────────
# All rules live in our own nat chain, rebuilt on every run, so interface or
# address changes never leave stale rules behind.
LEGACY_RULE_RE='^-A PREROUTING -i [^ ]+ -p udp -m udp --dport 123 -j REDIRECT --to-ports 123$'

remove_legacy_prerouting_rules() {
    local tool="$1" line
    local -a args
    # Plain REDIRECT rules that very old ntpd-rs script versions added directly in PREROUTING.
    while read -r line; do
        read -r -a args <<< "${line/#-A /-D }"
        ipt "$tool" -t nat "${args[@]}" >/dev/null 2>&1 || true
    done < <(ipt "$tool" -t nat -S PREROUTING 2>/dev/null | grep -E "$LEGACY_RULE_RE" || true)
}

# Replaces the contents of our nat chain with the given rules (one rule spec
# per argument, without "-A CHAIN") in one iptables-restore transaction, so a
# failure or an interrupted run never leaves the chain half-built. "--noflush"
# keeps the rest of the table; the ":CHAIN" line creates or empties our chain.
# Falls back to flush + append where iptables-restore can't be used.
fill_nat_chain() {
    local tool="$1" restore="$2" spec rules=""
    local -a args
    shift 2
    for spec in "$@"; do
        rules+="-A ${NAT_CHAIN} ${spec}"$'\n'
    done
    if command -v "$restore" >/dev/null 2>&1 \
       && printf '*nat\n:%s - [0:0]\n%sCOMMIT\n' "$NAT_CHAIN" "$rules" \
          | "$restore" -w "$IPT_WAIT_SECONDS" --noflush >/dev/null; then
        return 0
    fi
    log "NOTE: $(basename "$restore") unavailable or failed; rebuilding ${NAT_CHAIN} rule by rule."
    # Some iptables builds (Firewalla's included) echo the rule on stdout for
    # -C/-A/-N; discard it so it doesn't clutter the run output.
    ipt "$tool" -t nat -N "$NAT_CHAIN" >/dev/null 2>&1 || true
    ipt "$tool" -t nat -F "$NAT_CHAIN" >/dev/null
    for spec in "$@"; do
        read -r -a args <<<"$spec"
        ipt "$tool" -t nat -A "$NAT_CHAIN" "${args[@]}" >/dev/null
    done
}

# Fills the chain first (a jump to a missing chain is an error), then makes
# sure PREROUTING jumps to it exactly once.
install_nat_chain() {
    local tool="$1" restore="$2"
    shift 2
    remove_legacy_prerouting_rules "$tool"
    fill_nat_chain "$tool" "$restore" "$@"
    ipt "$tool" -t nat -C PREROUTING -j "$NAT_CHAIN" >/dev/null 2>&1 \
        || ipt "$tool" -t nat -A PREROUTING -j "$NAT_CHAIN" >/dev/null
}

apply_intercept_rules() {
    local iface
    local -a specs=()
    for iface in "${LAN_IFACES[@]}"; do
        log "IPv4 intercept on ${iface} -> local statime"
        specs+=("-i ${iface} -p udp --dport 123 -j REDIRECT --to-ports 123")
    done
    install_nat_chain "$IPTABLES" "$IPTABLES_RESTORE" "${specs[@]}"

    if ! ipt "$IP6TABLES" -t nat -S PREROUTING &>/dev/null; then
        log "WARNING: ip6tables nat table unavailable; IPv6 NTP is not intercepted."
        return 0
    fi
    # IPv6 uses DNAT to the exact address statime listens on: REDIRECT would
    # pick the interface's first address, which may not be one we bind.
    specs=()
    for iface in "${LAN_IFACES[@]}"; do
        [ -n "${LAN_V6_TARGET[$iface]:-}" ] || continue
        log "IPv6 intercept on ${iface} -> [${LAN_V6_TARGET[$iface]}]:123"
        specs+=("-i ${iface} -p udp --dport 123 -j DNAT --to-destination [${LAN_V6_TARGET[$iface]}]:123")
    done
    install_nat_chain "$IP6TABLES" "$IP6TABLES_RESTORE" "${specs[@]}"
}

# Removes every intercept rule (ours and the ntpd-rs script's). Best effort;
# returns 1 if any is still there afterwards, so --rollback can say so.
remove_intercept_rules() {
    local tool left=0
    for tool in "$IPTABLES" "$IP6TABLES"; do
        ipt "$tool" -t nat -S PREROUTING &>/dev/null || continue   # no nat table (IPv6)
        remove_legacy_prerouting_rules "$tool"
        remove_nat_chain "$tool" "$NAT_CHAIN" || left=1
        remove_nat_chain "$tool" "$LEGACY_NAT_CHAIN" || left=1
        if ipt "$tool" -t nat -S PREROUTING 2>/dev/null | grep -qE "$LEGACY_RULE_RE"; then
            log "ERROR: $(basename "$tool") still has old NTP REDIRECT rules in PREROUTING; remove them by hand."
            left=1
        fi
    done
    return "$left"
}

# ─────────────────── HEALTH ──────────────────────
current_stratum() {
    local ctl
    ctl="$(statime_ctl_bin)"
    [ -n "$ctl" ] || return 0
    timeout "$CTL_TIMEOUT" "$ctl" status --config "$STATIME_CONFIG" 2>/dev/null \
        | awk '$1 == "Stratum:" {print $2; exit}' || true
}

# Seconds since the service last entered the active state (0 if unknown).
service_age_seconds() {
    local since_us now
    since_us="$($SYSTEMCTL show -p ActiveEnterTimestampMonotonic --value "$STATIME_SERVICE" 2>/dev/null || echo 0)"
    now="$(awk '{print int($1)}' /proc/uptime)"
    if [[ "$since_us" =~ ^[0-9]+$ ]] && [ "$since_us" -gt 0 ]; then
        echo $(( now - since_us / 1000000 ))
    else
        echo 0
    fi
}

# The counter file is read defensively: an empty or garbled file (a write cut
# off by power loss) counts as 0 instead of crashing the arithmetic under set -u.
restart_counter() {
    local value
    case "$1" in
        get)
            value="$(head -c 16 "$RESTART_COUNTER_FILE" 2>/dev/null | tr -d '[:space:]' || true)"
            [[ "$value" =~ ^[0-9]{1,6}$ ]] || value=0
            echo "$((10#$value))"
            ;;
        increment)
            ensure_work_dir
            echo $(( $(restart_counter get) + 1 )) > "${WORK_DIR}/restart_counter"
            write_if_changed "$RESTART_COUNTER_FILE" "${WORK_DIR}/restart_counter" 644
            ;;
        reset) rm -f "$RESTART_COUNTER_FILE" ;;
    esac
}

restart_unhealthy_service() {
    local count
    count="$(restart_counter get)"
    if [ "$count" -ge "$MAX_RESTARTS" ]; then
        log "CRITICAL: $STATIME_SERVICE failed ${count} consecutive health checks; not restarting again." \
            "Investigate with 'journalctl -u $STATIME_SERVICE', then delete $RESTART_COUNTER_FILE."
        return 0
    fi
    restart_counter increment
    log "Restarting $STATIME_SERVICE (attempt $((count + 1))/${MAX_RESTARTS})..."
    $SYSTEMCTL restart "$STATIME_SERVICE" || log "ERROR: restart of $STATIME_SERVICE failed."
}

run_health_check() {
    local stratum age
    if ! $SYSTEMCTL is-active --quiet "$STATIME_SERVICE"; then
        log "WARNING: $STATIME_SERVICE is not running."
        restart_unhealthy_service
        return 0
    fi
    stratum="$(current_stratum)"
    if [[ ! "$stratum" =~ ^[0-9]+$ ]]; then
        log "WARNING: could not read stratum from 'statime status'; skipping health check."
        return 0
    fi
    if [ "$stratum" -lt 16 ]; then
        log "Health check passed (stratum ${stratum})."
        restart_counter reset
        return 0
    fi
    age="$(service_age_seconds)"
    if [ "$age" -lt "$SYNC_GRACE_SECONDS" ]; then
        log "$STATIME_SERVICE is still synchronizing (stratum 16, running ${age}s)."
        return 0
    fi
    log "WARNING: $STATIME_SERVICE unsynchronized (stratum 16) after ${age}s."
    restart_unhealthy_service
}

# Interactive runs only. Right after a (re)start statime reports stratum 16 with
# no sources for a while, so wait until it has synchronized (or give up after
# STATUS_WAIT_SECONDS) before printing the status.
wait_for_sync() {
    local waited=0 stratum
    while [ "$waited" -lt "$STATUS_WAIT_SECONDS" ]; do
        stratum="$(current_stratum)"
        if [[ "$stratum" =~ ^[0-9]+$ ]] && [ "$stratum" -lt 16 ]; then
            log "Synchronized (stratum ${stratum}) after ${waited}s."
            return 0
        fi
        if [ "$waited" -eq 0 ]; then
            log "Waiting up to ${STATUS_WAIT_SECONDS}s for statime to synchronize..."
        fi
        sleep "$STATUS_POLL_SECONDS"
        waited=$(( waited + STATUS_POLL_SECONDS ))
    done
    log "Not synchronized yet after ${STATUS_WAIT_SECONDS}s; this can be normal. Re-check with: sudo statime status"
}

show_status() {
    local ctl
    ctl="$(statime_ctl_bin)"
    if [ -n "$ctl" ]; then
        timeout "$CTL_TIMEOUT" "$ctl" status --config "$STATIME_CONFIG" \
            || log "Unable to fetch status (the daemon may still be starting)."
    fi
}

# ─────────────────── NTS SERVER CHECK ──────────────────────
PROBE_REASON=""     # set by nts_ke_probe on failure
VERIFY_ACTIONS=()   # "replace|host|old_ip|new_ip" or "disable|host|ip|reason" (ip empty if unpinned)
VERIFY_USABLE=0     # servers/pools that work as-is or after an IP replacement
VERIFY_POOL_PROBLEMS=0  # failing pools; reported only, never edited by --fix

# NTS key exchange on ip:4460 with the hostname as SNI. Passes only if the
# certificate verifies for that hostname AND the server agrees to ntske/1 --
# a plain TLS endpoint (or the wrong host) is not enough. Sets PROBE_REASON.
nts_ke_probe() {
    local ip="$1" host="$2" target out
    if [[ "$ip" == *:* ]]; then
        target="[${ip}]:${NTS_KE_PORT}"
    else
        target="${ip}:${NTS_KE_PORT}"
    fi
    out="$(timeout "$VERIFY_TIMEOUT" openssl s_client -connect "$target" -servername "$host" \
            -verify_hostname "$host" -alpn ntske/1 </dev/null 2>&1 || true)"
    if grep -q '^ALPN protocol: ntske/1$' <<<"$out" && grep -q 'Verify return code: 0 (ok)' <<<"$out"; then
        PROBE_REASON=""
        return 0
    fi
    if grep -qE 'Verify return code: [1-9]' <<<"$out"; then
        PROBE_REASON="certificate not valid for ${host} ($(grep -oE 'Verify return code: [0-9]+ \([^)]*\)' <<<"$out" | head -n1 | sed -E 's/.*\((.*)\)$/\1/'))"
    elif grep -q 'No ALPN negotiated' <<<"$out"; then
        PROBE_REASON="TLS answers on ${NTS_KE_PORT} but it is not NTS-KE"
    elif grep -qiE 'refused' <<<"$out"; then
        PROBE_REASON="connection refused on ${NTS_KE_PORT}"
    else
        PROBE_REASON="no response on ${NTS_KE_PORT}"
    fi
    return 1
}

# Current A/AAAA addresses for a name from STATIME_VERIFY_RESOLVER (one per line).
# Asking a public resolver directly bypasses this box's DNS, which would just
# return the /etc/hosts pins.
resolve_host() {
    local host="$1" type addr
    command -v dig &>/dev/null || return 0
    for type in A AAAA; do
        # +short also prints CNAME targets; keep the addresses only.
        while read -r addr; do
            is_ip "$addr" && printf '%s\n' "$addr"
        done < <(dig +short +time=3 +tries=1 "$host" "$type" "@${STATIME_VERIFY_RESOLVER}" 2>/dev/null || true)
    done
    return 0
}

have_dig() { command -v dig &>/dev/null; }

# First nameserver in /etc/resolv.conf: the resolver statime itself uses for
# SRV lookups. Empty if none can be found.
system_resolver() {
    local ns
    ns="$(awk '$1 == "nameserver" { print $2; exit }' /etc/resolv.conf 2>/dev/null || true)"
    ns="${ns%%%*}"   # drop an IPv6 zone index such as %eth0
    is_ip "$ns" && printf '%s' "$ns"
    return 0
}

# Target hostnames of the _ntske._tcp SRV records for a pool, one per line,
# from the given resolver. The SRV port is ignored (4460 is always used for
# SRV targets).
srv_targets() {
    local name="$1" resolver="$2"
    dig +short +time=3 +tries=1 "_ntske._tcp.${name}." SRV "@${resolver}" 2>/dev/null \
        | awk 'NF == 4 && $1 ~ /^[0-9]+$/ { sub(/\.$/, "", $4); print $4 }' \
        | grep -E "$HOSTNAME_RE" | awk '!seen[$0]++' || true
}

# How a resolver answers the pool's SRV query with DNSSEC requested:
#   signed   -> SRV records with their RRSIG (what statime needs)
#   unsigned -> SRV records but no RRSIG (stripped or unsigned zone)
#   none     -> no SRV records at all
srv_dnssec_status() {
    local name="$1" resolver="$2" out
    out="$(dig +noall +answer +dnssec +time=3 +tries=1 "_ntske._tcp.${name}." SRV "@${resolver}" 2>/dev/null || true)"
    if ! awk '$4 == "SRV" { f = 1 } END { exit !f }' <<<"$out"; then
        echo none
    elif awk '$4 == "RRSIG" && $5 == "SRV" { f = 1 } END { exit !f }' <<<"$out"; then
        echo signed
    else
        echo unsigned
    fi
}

pool_problem() {
    VERIFY_POOL_PROBLEMS=$((VERIFY_POOL_PROBLEMS + 1))
    log "  FAIL   $1 ($2)"
}

# Checks one STATIME_NTS_POOLS entry. Pools are never edited by --fix, so a
# failure is only reported (VERIFY_POOL_PROBLEMS).
verify_pool() {
    parse_pool_entry "$1"
    local name="${POOL_ADDR%.}" label tgt ip ok=0 tried=0 ns status dnssec_note="" last_reason=""
    local -a targets ips

    if [ "$POOL_SRV" = "false" ]; then
        label="pool ${name} (no SRV)"
        if ! have_dig; then log "  SKIP   ${label} (needs dig)"; return 0; fi
        mapfile -t ips < <(resolve_host "$name")
        if [ "${#ips[@]}" -eq 0 ]; then
            pool_problem "$label" "name does not resolve"
            return 0
        fi
        for ip in "${ips[@]}"; do
            if nts_ke_probe "$ip" "$name"; then
                VERIFY_USABLE=$((VERIFY_USABLE + 1))
                log "  OK     ${label} ${ip}"
                return 0
            fi
        done
        pool_problem "$label" "${PROBE_REASON} at ${ips[*]}"
        return 0
    fi

    label="pool ${name} (SRV _ntske._tcp.${name})"
    if ! have_dig; then log "  SKIP   ${label} (needs dig)"; return 0; fi
    mapfile -t targets < <(srv_targets "$name" "$STATIME_VERIFY_RESOLVER")
    if [ "${#targets[@]}" -eq 0 ]; then
        pool_problem "$label" "no SRV records via ${STATIME_VERIFY_RESOLVER}"
        return 0
    fi

    for tgt in "${targets[@]}"; do
        [ "$tried" -lt "$POOL_PROBE_LIMIT" ] || break
        tried=$((tried + 1))
        mapfile -t ips < <(resolve_host "$tgt")
        last_reason="${tgt}: does not resolve"
        for ip in "${ips[@]}"; do
            if nts_ke_probe "$ip" "$tgt"; then
                ok=$((ok + 1))
                last_reason=""
                break
            fi
            last_reason="${tgt}: ${PROBE_REASON}"
        done
    done

    # Statime only accepts the SRV answer if it validates with DNSSEC through
    # this box's own resolver; a resolver that strips signatures leaves the
    # pool with zero servers even though every target works.
    ns="$(system_resolver)"
    if [ -z "$ns" ]; then
        dnssec_note="no nameserver in /etc/resolv.conf to check DNSSEC against"
    else
        status="$(srv_dnssec_status "$name" "$ns")"
        case "$status" in
            unsigned) dnssec_note="this box's resolver ${ns} returns the SRV records without DNSSEC signatures; statime rejects unsigned SRV answers and will find no pool servers" ;;
            none)     dnssec_note="this box's resolver ${ns} returns no SRV records for it" ;;
        esac
    fi

    if [ "$ok" -eq 0 ]; then
        pool_problem "$label" "none of the ${tried} SRV targets tested answered NTS-KE (last: ${last_reason})${dnssec_note:+; ${dnssec_note}}"
    elif [ -n "$dnssec_note" ]; then
        pool_problem "$label" "$dnssec_note"
    else
        VERIFY_USABLE=$((VERIFY_USABLE + 1))
        log "  OK     ${label}: ${#targets[@]} SRV targets, ${ok} of ${tried} tested answer NTS-KE, DNSSEC-signed via ${ns}"
    fi
}

# Checks every server and pool. Fills VERIFY_ACTIONS / VERIFY_USABLE /
# VERIFY_POOL_PROBLEMS.
# Returns 0 if all are fine, EXIT_SOURCES_NEED_FIX if any is stale, dead or a
# failing pool, 2 if the check can't run (openssl missing).
verify_sources() {
    local entry host ip addr found note pinned_reason total problems
    local -a dns_ips
    VERIFY_ACTIONS=()
    VERIFY_USABLE=0
    VERIFY_POOL_PROBLEMS=0
    if ! command -v openssl &>/dev/null; then
        log "Cannot check NTS servers: openssl is not installed."
        return 2
    fi
    have_dig \
        || log "NOTE: dig not found; only pinned IPs are tested, stale IPs can't be replaced, and unpinned servers and pools are skipped."

    log "Checking $(sources_summary) (DNS via ${STATIME_VERIFY_RESOLVER}, NTS-KE on port ${NTS_KE_PORT})..."
    for entry in "${STATIME_NTS_SERVERS[@]}"; do
        parse_server_entry "$entry"
        host="$SERVER_HOST"
        ip="$SERVER_IP"
        mapfile -t dns_ips < <(resolve_host "$host")

        # Unpinned: statime uses whatever DNS returns, so test exactly that.
        if [ -z "$ip" ]; then
            if ! have_dig; then
                log "  SKIP   ${host} (not pinned; needs dig)"
                continue
            fi
            found=""
            for addr in "${dns_ips[@]}"; do
                if nts_ke_probe "$addr" "$host"; then
                    found="$addr"
                    break
                fi
            done
            if [ -n "$found" ]; then
                VERIFY_USABLE=$((VERIFY_USABLE + 1))
                log "  OK     ${host} (not pinned; ${found} answers)"
            else
                if [ "${#dns_ips[@]}" -eq 0 ]; then
                    pinned_reason="name does not resolve"
                else
                    pinned_reason="${PROBE_REASON} at ${dns_ips[*]}"
                fi
                VERIFY_ACTIONS+=("disable|${host}||${pinned_reason}")
                log "  DEAD   ${host} (not pinned; ${pinned_reason})"
            fi
            continue
        fi

        if nts_ke_probe "$ip" "$host"; then
            VERIFY_USABLE=$((VERIFY_USABLE + 1))
            note=""
            if [ "${#dns_ips[@]}" -gt 0 ] && [[ " ${dns_ips[*]} " != *" ${ip} "* ]]; then
                note=" (works; DNS now lists ${dns_ips[*]})"
            fi
            log "  OK     ${host} ${ip}${note}"
            continue
        fi

        pinned_reason="$PROBE_REASON"
        found=""
        for addr in "${dns_ips[@]}"; do
            [ "$addr" = "$ip" ] && continue
            if nts_ke_probe "$addr" "$host"; then
                found="$addr"
                break
            fi
        done

        if [ -n "$found" ]; then
            VERIFY_USABLE=$((VERIFY_USABLE + 1))
            VERIFY_ACTIONS+=("replace|${host}|${ip}|${found}")
            log "  STALE  ${host} ${ip} -> ${found} (pinned IP: ${pinned_reason})"
        else
            if [ "${#dns_ips[@]}" -eq 0 ]; then
                pinned_reason="${pinned_reason}; name does not resolve"
            elif [ "${#dns_ips[@]}" -gt 1 ] || [ "${dns_ips[0]}" != "$ip" ]; then
                pinned_reason="${pinned_reason}; DNS addresses ${dns_ips[*]} fail too"
            fi
            VERIFY_ACTIONS+=("disable|${host}|${ip}|${pinned_reason}")
            log "  DEAD   ${host} ${ip} (${pinned_reason})"
        fi
    done

    for entry in "${STATIME_NTS_POOLS[@]}"; do
        verify_pool "$entry"
    done

    total=$(( ${#STATIME_NTS_SERVERS[@]} + ${#STATIME_NTS_POOLS[@]} ))
    problems=$(( ${#VERIFY_ACTIONS[@]} + VERIFY_POOL_PROBLEMS ))
    if [ "$problems" -eq 0 ]; then
        log "All checked sources are OK ($(sources_summary))."
        return 0
    fi
    log "${problems} of ${total} sources need attention; ${VERIFY_USABLE} usable."
    return "$EXIT_SOURCES_NEED_FIX"
}

# Prints the server and pool entries that env file $1 defines, one per line as
# "S<entry>" / "P<entry>", by sourcing it in a child shell the way load_env
# does. Fails if the file doesn't source cleanly.
env_file_entries() {
    # shellcheck disable=SC2016  # $1 and the arrays expand in the child shell
    bash -c '
        source "$1" >/dev/null 2>&1 || exit 1
        for e in ${STATIME_NTS_SERVERS[@]+"${STATIME_NTS_SERVERS[@]}"}; do printf "S%s\n" "$e"; done
        for e in ${STATIME_NTS_POOLS[@]+"${STATIME_NTS_POOLS[@]}"}; do printf "P%s\n" "$e"; done
    ' _ "$1"
}

# awk program for one --fix edit. Only looks inside the STATIME_NTS_SERVERS=( )
# array (never pools, comments or other variables) and edits the first entry
# that is exactly TOK, delimited by quotes, spaces or parentheses.
#   replace: TOK becomes REPL.
#   disable: a line holding only that entry is commented out with NOTE
#            appended; an entry sharing its line with others (or with the
#            "STATIME_NTS_SERVERS=(" / ")" parts) is cut out of the line and
#            recorded in a comment at its end, so the array still parses.
# Inputs come from the environment (not awk -v, which mangles backslashes).
# shellcheck disable=SC2016  # awk program, not shell
FIX_AWK='
function region_end(s, from,   i, c, q) {
    # First ")" or comment "#" outside quotes at/after from, else length+1.
    CLOSED = 0; q = ""
    for (i = from; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q != "") { if (c == q) q = ""; continue }
        if (c == "\"" || c == "\047") { q = c; continue }
        if (c == ")") { CLOSED = 1; return i }
        if (c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[ \t(]/)) return i
    }
    return length(s) + 1
}
function find_tok(s, t, from, to,   off, i, a, b) {
    for (off = from; off < to; off = i + 1) {
        i = index(substr(s, off, to - off), t)
        if (!i) return 0
        i += off - 1
        if (i + length(t) > to) return 0
        a = (i > 1) ? substr(s, i - 1, 1) : ""
        b = substr(s, i + length(t), 1)
        if ((a == "" || a ~ /["\047 \t(]/) && (i + length(t) == to || b ~ /["\047 \t)]/)) return i
    }
    return 0
}
function edit(s, i,   qs, qe, q, before, after, rest) {
    if (KIND == "replace")
        return substr(s, 1, i - 1) REPL substr(s, i + length(TOK))
    qs = i; qe = i + length(TOK) - 1
    q = (i > 1) ? substr(s, i - 1, 1) : ""
    if ((q == "\"" || q == "\047") && substr(s, qe + 1, 1) == q) { qs--; qe++ }
    before = substr(s, 1, qs - 1); after = substr(s, qe + 1)
    rest = before after
    if (rest ~ /^[ \t]*$/ || rest ~ /^[ \t]*#/) {
        match(s, /^[ \t]*/)
        return substr(s, 1, RLENGTH) "# " substr(s, RLENGTH + 1) "  # " NOTE
    }
    if (after ~ /^[ \t]/) after = substr(after, 2)
    else if (before ~ /[ \t]$/) before = substr(before, 1, length(before) - 1)
    return before after "  # " substr(s, qs, qe - qs + 1) " " NOTE
}
BEGIN {
    TOK = ENVIRON["FIX_TOK"]; KIND = ENVIRON["FIX_KIND"]
    REPL = ENVIRON["FIX_REPL"]; NOTE = ENVIRON["FIX_NOTE"]
    opener = "^[ \t]*STATIME_NTS_SERVERS[+]?=[(]"
}
{
    s = $0
    if (s ~ /^[ \t]*#/) { print; next }
    if (!inarr) {
        if (!match(s, opener)) { print; next }
        inarr = 1; start = RSTART + RLENGTH
    } else {
        start = 1
    }
    end = region_end(s, start)
    if (!done && (i = find_tok(s, TOK, start, end))) { s = edit(s, i); done = 1 }
    if (CLOSED) inarr = 0
    print s
}
'

# Writes env file $1 to $2 with VERIFY_ACTIONS applied: stale IPs are
# replaced, dead entries are commented out with a dated reason (see FIX_AWK).
# Sets FIX_APPLIED (the actions that matched an entry), FIX_MISSED (how many
# didn't) and FIX_EXPECTED (STATIME_NTS_SERVERS as the new file must define it).
rewrite_env_for_fixes() {
    local action kind host old new today tok i src="$1" dst="$2"
    today="$(date +%F)"
    cp -- "$src" "$dst"
    FIX_APPLIED=()
    FIX_MISSED=0
    FIX_EXPECTED=("${STATIME_NTS_SERVERS[@]}")
    for action in "${VERIFY_ACTIONS[@]}"; do
        IFS='|' read -r kind host old new <<<"$action"
        tok="$host"
        [ -n "$old" ] && tok="${host}:${old}"
        FIX_TOK="$tok" FIX_KIND="$kind" FIX_REPL="${host}:${new}" \
        FIX_NOTE="disabled ${today} by --verify-sources: ${new}" \
            awk "$FIX_AWK" "$dst" > "${dst}.next"
        if cmp -s -- "$dst" "${dst}.next"; then
            FIX_MISSED=$((FIX_MISSED + 1))
            log "  could not find \"${tok}\" in STATIME_NTS_SERVERS; change it by hand."
            rm -f -- "${dst}.next"
            continue
        fi
        mv -f -- "${dst}.next" "$dst"
        FIX_APPLIED+=("$action")
        # Mirror the edit on the list the file must define afterwards.
        for i in "${!FIX_EXPECTED[@]}"; do
            [ "${FIX_EXPECTED[$i]}" = "$tok" ] || continue
            if [ "$kind" = "replace" ]; then
                FIX_EXPECTED[i]="${host}:${new}"
            else
                unset 'FIX_EXPECTED[i]'
            fi
            break
        done
    done
}

# Rewrites ENV_FILE from VERIFY_ACTIONS. The edited copy is re-sourced and must
# define exactly the expected server and pool lists before it replaces ENV_FILE
# (atomically, after a backup); otherwise nothing is changed. Sets FIX_CHANGED
# (1 if ENV_FILE was rewritten) and FIX_RC (EXIT_SOURCES_NEED_FIX if some fix
# could not be applied).
apply_source_fixes() {
    local action kind host old new tmp backup e want got
    FIX_CHANGED=0
    FIX_RC=0
    if [ "$VERIFY_USABLE" -eq 0 ]; then
        die "Every NTS source failed the check -- that looks like a network or DNS problem, not dead servers. ${ENV_FILE} was not changed."
    fi
    ensure_work_dir
    tmp="${WORK_DIR}/statime.env.new"
    rewrite_env_for_fixes "$ENV_FILE" "$tmp"

    if [ "${#FIX_APPLIED[@]}" -eq 0 ]; then
        log "No matching entries found to change in ${ENV_FILE}; edit it by hand."
        FIX_RC="$EXIT_SOURCES_NEED_FIX"
        return 0
    fi
    want="$(
        for e in "${FIX_EXPECTED[@]}"; do printf 'S%s\n' "$e"; done
        for e in "${STATIME_NTS_POOLS[@]}"; do printf 'P%s\n' "$e"; done
    )"
    if ! got="$(env_file_entries "$tmp")" || [ "$got" != "$want" ]; then
        die "Editing ${ENV_FILE} did not produce the expected server list (unusual layout?); it was NOT changed. Apply the changes listed above by hand."
    fi

    backup="${ENV_FILE}.bak-$(date +%Y%m%d-%H%M%S)"
    [ ! -e "$backup" ] || backup="${backup}-$$"
    cp -p -- "$ENV_FILE" "$backup"
    write_if_changed "$ENV_FILE" "$tmp" "$(stat -c '%a' "$ENV_FILE")"
    FIX_CHANGED=1
    log "Updated ${ENV_FILE} (backup: ${backup}):"
    for action in "${FIX_APPLIED[@]}"; do
        IFS='|' read -r kind host old new <<<"$action"
        if [ "$kind" = "replace" ]; then
            log "  replaced ${host} ${old} -> ${new}"
        else
            log "  commented out ${host} (${old:-not pinned})"
        fi
    done
    [ "$FIX_MISSED" -eq 0 ] || FIX_RC="$EXIT_SOURCES_NEED_FIX"
}

# ─────────────────── MODES ──────────────────────
# A config that passes `statime validate` can still fail at start (an address
# it can't bind, say). Put the previous statime.toml back so the box keeps a
# working time service; the next run tries the new config again.
restore_previous_config() {
    if [ -z "$PREV_STATIME_CONFIG" ] || [ ! -f "$PREV_STATIME_CONFIG" ]; then
        return 0
    fi
    log "Restoring the previous ${STATIME_CONFIG}..."
    if write_if_changed "$STATIME_CONFIG" "$PREV_STATIME_CONFIG" 644 && $SYSTEMCTL restart "$STATIME_SERVICE"; then
        log "$STATIME_SERVICE is running on the previous configuration."
        rm -f "$PENDING_RESTART_FILE"
    else
        log "ERROR: $STATIME_SERVICE does not start on the previous configuration either."
    fi
}

# Shared by the default mode, --update-config and --verify-sources --fix.
apply_and_enforce() {
    ensure_work_dir
    # Config written by an earlier run that died before restarting statime
    # looks unchanged now; the marker is what still triggers the restart.
    if [ -e "$PENDING_RESTART_FILE" ]; then
        log "An earlier run changed the configuration but did not restart ${STATIME_SERVICE}; restarting it now."
        CONFIG_CHANGED=1
    fi
    MARK_RESTART=1
    apply_hosts_block
    apply_statime_config
    apply_unit_override
    MARK_RESTART=0

    $SYSTEMCTL unmask "$STATIME_SERVICE" 2>/dev/null || true
    $SYSTEMCTL is-enabled --quiet "$STATIME_SERVICE" 2>/dev/null || $SYSTEMCTL enable "$STATIME_SERVICE"

    if [ "$CONFIG_CHANGED" -eq 1 ] || ! $SYSTEMCTL is-active --quiet "$STATIME_SERVICE"; then
        log "Starting/restarting $STATIME_SERVICE..."
        if ! $SYSTEMCTL restart "$STATIME_SERVICE"; then
            restore_previous_config
            die "$STATIME_SERVICE failed to start on the new configuration; intercept rules not changed. See 'journalctl -u $STATIME_SERVICE'."
        fi
        rm -f "$PENDING_RESTART_FILE"
    else
        run_health_check
    fi

    apply_intercept_rules
}

# Serializes runs of this script, and with the old ntpd-rs installer's lock
# (if that installer was ever used) so the two never change the box at the
# same time during the switch-over. A run that waited while --rollback
# disabled this script (Firewalla can queue several) must not re-install
# everything afterwards.
acquire_lock() {
    local mode="$1"
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        log "Another run of ${SCRIPT_NAME} is active; waiting up to ${LOCK_WAIT_SECONDS}s..."
        flock -w "$LOCK_WAIT_SECONDS" 9 \
            || die "Another run of ${SCRIPT_NAME} is still active after ${LOCK_WAIT_SECONDS}s; giving up."
    fi
    if [ -d "$LEGACY_STATE_DIR" ]; then
        exec 8>"$LEGACY_LOCK_FILE"
        flock -w "$LOCK_WAIT_SECONDS" 8 \
            || die "install_and_enforce_ntpd-rs.sh is still running after ${LOCK_WAIT_SECONDS}s; try again later."
    fi
    if [ "$mode" != "rollback" ] && [ ! -e "$SCRIPT_PATH" ]; then
        log "${SCRIPT_PATH} was disabled or removed (e.g. by --rollback) while this run waited; exiting without changes."
        exit 0
    fi
}

# The slow, read-only parts of interactive runs (server checks, waiting for
# sync) don't need the locks, and holding them would stall boot-time runs.
release_lock() {
    flock -u 9 2>/dev/null || true
    flock -u 8 2>/dev/null || true
}

mode_enforce() {
    local cli_url="$1" url
    detect_install_state
    case "$INSTALL_STATE" in
        switch-over) log "ntpd-rs is installed: switching over to statime." ;;
        fresh)       log "No statime or ntpd-rs found: fresh statime install." ;;
        maintain)    log "statime $(installed_version) is installed: maintaining it." ;;
    esac

    load_env
    discover_network
    url="$(resolve_package_url "$cli_url")"
    validate_url "$url"
    # Install first: if that fails, the current time service keeps running.
    if ! ensure_package "$url"; then
        log "Done (nothing changed)."
        return 0
    fi

    # From here on statime is installed. The ntpd-rs hook must go before
    # anything else: at the next boot it would reinstall ntpd-rs, which
    # conflicts with (and would remove) statime. Hooks parked for the
    # transaction stay disabled for good.
    disable_legacy_hooks
    rm -f -- "$PARKED_HOOKS_FILE"
    retire_ntpd_rs
    neutralize_conflicts
    apply_and_enforce
    release_lock
    [ "$INSTALL_STATE" != "switch-over" ] \
        || log "Switch-over complete. ntpd-rs.env was kept; statime reads ${ENV_FILE} from now on."
    if [ "$INTERACTIVE" -eq 1 ]; then
        # Warnings only: never rewrite the env file during an install.
        local rc=0
        verify_sources || rc=$?
        if [ "$rc" -eq "$EXIT_SOURCES_NEED_FIX" ]; then
            log "Review with --verify-sources; apply the fixes with --verify-sources --fix."
        fi
        wait_for_sync
        show_status
    fi
    log "Done."
}

# The check itself runs without the lock (it only reads); --fix takes the lock
# before it changes anything.
mode_verify_sources() {
    local fix="$1" rc=0
    load_env
    verify_sources || rc=$?
    case "$rc" in
        0) return 0 ;;
        2) exit 1 ;;
    esac
    local pool_note="Failing pools are never changed by --fix; edit STATIME_NTS_POOLS in ${ENV_FILE} by hand."
    if [ "${#VERIFY_ACTIONS[@]}" -eq 0 ]; then
        # Only pool problems: there is nothing --fix could change.
        log "$pool_note"
        exit "$EXIT_SOURCES_NEED_FIX"
    fi
    if [ "$fix" -eq 0 ]; then
        log "Nothing changed. Run with --verify-sources --fix to apply the server fixes."
        [ "$VERIFY_POOL_PROBLEMS" -eq 0 ] || log "$pool_note"
        exit "$EXIT_SOURCES_NEED_FIX"
    fi
    acquire_lock verify
    apply_source_fixes
    if [ "$FIX_CHANGED" -eq 1 ]; then
        load_env
        if statime_installed; then
            discover_network
            apply_and_enforce
            log "Applied the updated server list."
        else
            log "statime is not installed yet; the new server list will be used by the next install run."
        fi
    fi
    [ "$VERIFY_POOL_PROBLEMS" -eq 0 ] || log "$pool_note"
    if [ "$FIX_RC" -ne 0 ] || [ "$VERIFY_POOL_PROBLEMS" -gt 0 ]; then
        exit "$EXIT_SOURCES_NEED_FIX"
    fi
}

mode_update_config() {
    load_env
    statime_installed || die "statime is not installed; run without --update-config first."
    discover_network
    apply_and_enforce
    log "Configuration applied."
}

# --rollback steps. Each returns non-zero on failure; mode_rollback runs all
# of them regardless (set -e is off inside a function called with ||).

# Renames this script's copies in post_main.d to *.disabled so Firewalla stops
# running them: the one with this script's name, the canonical name, and any
# other .sh there with exactly this script's content.
disable_hooks() {
    local f name found=0
    for f in "${POST_MAIN_DIR}"/*.sh; do
        [ -f "$f" ] || continue
        name="$(basename "$f")"
        if [ "$name" = "$SCRIPT_NAME" ] || [ "$name" = "$CANONICAL_NAME" ] || cmp -s "$f" "$SCRIPT_PATH"; then
            mv -f -- "$f" "${f}.disabled" || return 1
            log "Disabled hook: renamed ${f} to ${f}.disabled (rename back to re-enable)."
            found=1
        fi
    done
    [ "$found" -eq 1 ] || log "NOTE: no copy of this script in ${POST_MAIN_DIR}; nothing to disable there."
    return 0
}

# Stops statime and removes only the drop-in this script wrote.
stop_statime_service() {
    $SYSTEMCTL stop "${STATIME_SERVICE}.service" 2>/dev/null || true
    $SYSTEMCTL disable "${STATIME_SERVICE}.service" 2>/dev/null || true
    remove_unit_override "$STATIME_SERVICE" || true
    if $SYSTEMCTL is-active --quiet "${STATIME_SERVICE}.service" 2>/dev/null; then
        log "ERROR: ${STATIME_SERVICE}.service is still running."
        return 1
    fi
}

remove_hosts_block() {
    [ -f "$HOSTS_FILE" ] || return 0
    ensure_work_dir
    if ! strip_marked_block "$HOSTS_FILE" "$HOSTS_BEGIN" "$HOSTS_END" > "${WORK_DIR}/hosts"; then
        hosts_marker_warning "$HOSTS_BEGIN" "$HOSTS_END" "then delete the block between the markers"
        return 1
    fi
    write_if_changed "$HOSTS_FILE" "${WORK_DIR}/hosts" 644
}

unmask_competing_services() {
    local svc
    rm -f -- "$APT_PIN_FILE" || return 1
    for svc in "${COMPETING_SERVICES[@]}"; do
        $SYSTEMCTL unmask "${svc}.service" 2>/dev/null || true
    done
    $SYSTEMCTL daemon-reload
}

restore_timesyncd() {
    # Ubuntu 22.04 (Firewalla's base) uses systemd-timesyncd. It is masked,
    # never purged, so this normally works without network access.
    if ! $SYSTEMCTL cat systemd-timesyncd.service &>/dev/null; then
        run_apt install -y systemd-timesyncd || log "WARNING: could not install systemd-timesyncd."
    fi
    if $SYSTEMCTL enable --now systemd-timesyncd.service 2>/dev/null; then
        log "systemd-timesyncd restored."
    else
        log "ERROR: could not start systemd-timesyncd. Time sync is NOT running; fix manually."
        return 1
    fi
}

mode_rollback() {
    log "===== ROLLBACK MODE ====="
    local step failed=()
    # Order matters: the hook goes first so a boot or Firewalla service restart
    # can't re-install mid-rollback, and the intercept rules go before statime
    # stops so LAN NTP is never redirected to a daemon that isn't running.
    for step in disable_hooks remove_intercept_rules stop_statime_service \
                remove_hosts_block unmask_competing_services restore_timesyncd; do
        "$step" || failed+=("$step")
    done
    rm -f -- "$PENDING_RESTART_FILE" "$RESTART_COUNTER_FILE" "$PARKED_HOOKS_FILE"
    if [ "${#failed[@]}" -gt 0 ]; then
        die "Rollback finished with errors in: ${failed[*]}. See the messages above."
    fi
    log "Rollback complete. statime is still installed but stopped; see README to uninstall."
    log "To go back to ntpd-rs instead, rename install_and_enforce_ntpd-rs.sh.disabled in ${POST_MAIN_DIR} back and run it: it reinstalls ntpd-rs, which replaces statime."
}

main() {
    local mode="enforce" cli_url="" fix=0 arg
    for arg in "$@"; do
        case "$arg" in
            -h|--help)           usage; exit 0 ;;
            --print-default-env) mode="print-env" ;;
            --update-config)     mode="update" ;;
            --verify-sources)    mode="verify" ;;
            --fix)               fix=1 ;;
            --rollback)          mode="rollback" ;;
            -*)                  usage >&2; echo "Unknown option: $arg" >&2; exit 1 ;;
            *)
                [ -z "$cli_url" ] || { echo "Only one package URL may be given." >&2; exit 1; }
                cli_url="$arg"
                ;;
        esac
    done
    if [ "$mode" = "print-env" ]; then
        print_default_env
        exit 0
    fi

    if [ "${EUID}" -ne 0 ]; then
        exec sudo "$0" "$@"
    fi
    mkdir -p "$LOG_DIR" "$STATE_DIR"
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    rotate_log

    if [ "$mode" != "enforce" ] && [ -n "$cli_url" ]; then
        die "A package URL is only accepted in the default (install) mode."
    fi
    if [ "$fix" -eq 1 ] && [ "$mode" != "verify" ]; then
        die "--fix is only valid together with --verify-sources."
    fi

    log "===== statime enforcement (${mode}) started: ${SCRIPT_PATH}, interactive=${INTERACTIVE} ====="
    [ "$mode" = "verify" ] || acquire_lock "$mode"
    case "$mode" in
        enforce)  mode_enforce "$cli_url" ;;
        update)   mode_update_config ;;
        verify)   mode_verify_sources "$fix" ;;
        rollback) mode_rollback ;;
    esac
}

# Run only when executed, so tests can source this file for its functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
