# Plan: statime-for-firewalla

## Goal

Port `ntpd-rs-nts-for-firewalla` to **Statime** (ntpd-rs 2.x was renamed Statime
upstream) as a single `post_main.d` script that handles every starting state:

| State on the box                         | Default run does                                                              |
|------------------------------------------|-------------------------------------------------------------------------------|
| ntpd-rs installed (old script's install) | **Switch over**: install statime, remove ntpd-rs in the same apt transaction, migrate `ntpd-rs.env` to `statime.env`, retire the old hook, rules, pins and overrides |
| Neither installed                        | **Fresh install**: write a default `statime.env` if none exists, install statime, enforce |
| statime installed                        | **Maintain**: upgrade if the configured version changed, re-apply config, enforce intercept, health-check |

## Upstream facts this is built on (checked 2026-12-31, 2.0.0-beta.20261224)

- Repository and releases: `trifectatechfoundation/statime` (the old
  `pendulum-project/ntpd-rs` address redirects there).
- Package `statime` (needs libc6 >= 2.34); binaries `/usr/bin/statime` and
  `/usr/bin/statime-metrics`. The daemon is `statime run`; `statime-daemon` and
  `statime list` of the alpha are gone. CLI: `status`, `validate`,
  `source list|add|remove`, `server list`, `force-sync`.
- `statime status` prints `NTP Stratum:` (the alpha: `Stratum:`) and no sources.
- Config `/etc/statime/statime.toml`; unit `statime.service` (Type=notify,
  Restart=no, RuntimeDirectory=statime, User=statime); observe socket
  `/var/run/statime/observe`.
- Package `Provides/Conflicts/Replaces: time-daemon`, same as ntpd-rs 1.x, so apt
  can swap them in one transaction.
- Config format: `[[source]] type = "ntp" | "ntp-pool"`, `nts` (mandatory since
  the beta), `enable-srv-resolution`, `count`; `[[server]] type = "ntp"`,
  `listen`. `minimum-agreeing-sources` is min(3, sources) by default.
- `[hardening] seccomp` is documented but not in the released binaries
  ("unknown field"), so it is not used.
- First poll interval is 64 s (16 s in the alpha): about 200 s to the first sync.
- Release assets: GitHub rewrites `~` to `.` in asset names
  (`statime_2.0.0.beta.X-1_amd64.deb`), while `SHA256SUMS` lists the real
  name (`statime_2.0.0~beta.X-1_amd64.deb`).

## Design decisions

1. **One apt transaction for the switch-over**: `apt-get install ./statime.deb ntpd-rs-`.
   If it fails, nothing is removed.
2. **Old hook is retired only after statime is installed** (renamed to
   `*.disabled`), so a failed download never leaves the box without its NTP
   enforcement at next boot. The old hook would otherwise reinstall ntpd-rs
   (which conflicts with statime) on the next boot.
3. **Env migration is one-time and non-destructive**: if `statime.env` does
   not exist, it is generated from `ntpd-rs.env` (servers, pools, verify
   resolver). `ntpd-rs.env` is left in place for a possible rollback.
4. **Own namespaces**: NAT chain `STATIME_INTERCEPT`, hosts markers
   `# BEGIN/END STATIME HOSTS`, apt pin `/etc/apt/preferences.d/statime-block-ntp`,
   state `/var/lib/statime-installer` (statime's own home is `/var/lib/statime`).
   Legacy ntpd-rs equivalents are removed during the switch-over.
5. **ntpd-rs is pinned and masked** after the switch so nothing can bring it back
   behind statime's back; `--rollback` undoes that.
6. **Single source of truth for the env template**: the script renders
   `statime.env` (`--print-default-env`); the repo copy is checked against it in CI.
7. **Testable**: the script only runs `main` when executed, so tests can source
   it and exercise the pure functions; CI runs shellcheck and the tests.

## Boundary hardening (2026-12-08)

Audit of every external boundary (env files, `/etc/hosts`, `statime.toml`,
systemd drop-ins, apt/dpkg, downloads, iptables, `statime` CLI, lock/state
files, `post_main.d` hooks) for unexpected input, partial writes and
interrupted runs. Same fixes as ntpd-rs-nts-for-firewalla PR #9, plus the
switch-over specifics:

8. **Every package change goes through Firewalla's `apt-get.sh`**, never plain
   `apt-get`/`dpkg` (the wrapper also installs into the underlay on RAM-overlay
   boxes and runs `dpkg --configure -a` first). `FIREWALLA_HOME` is passed
   explicitly because `sudo` clears it; no plain-apt fallback. Read-only
   `dpkg-query`/`dpkg-deb` stay.
9. **Atomic writes** (temp file + rename) for every file; **restart-pending
   marker** and `NeedDaemonReload` so a run that dies after writing config still
   restarts statime; previous `statime.toml` restored if a new one won't start.
10. **Parked hooks**: the ntpd-rs hook is disabled right before the switch-over
    transaction (recorded in `statime-parked-ntpd-rs-hooks`) and put back if
    statime ends up not installed -- so a transaction cut off by power loss
    can't make the old hook reinstall ntpd-rs (removing statime), and a failed
    one leaves ntpd-rs enforced.
11. **Strict parsing**: hosts markers must pair up (else the file is left
    alone); IPs validated; duplicates refused (dropped during migration);
    CRLF refused (tolerated during migration).
12. **`--fix`** edits only inside `STATIME_NTS_SERVERS=( )`, cuts a dead entry
    out of a shared line, and verifies the result by re-sourcing it.
13. **Intercept chain** replaced in one `iptables-restore --noflush`; all
    iptables calls use `-w`. **Rollback** runs every step (hook first, rules
    before the daemon stops) and reports failures; only our drop-in is removed.
14. Timeouts on downloads and `statime` CLI; locks held only while changing
    things; queued runs exit after a rollback; log rotation.

## Parity with ntpd-rs-nts-for-firewalla 2.4.1 (2026-12-31, 0.1.0)

`ntpd-rs-nts-for-firewalla` is the canonical script; everything that is not about
Statime or the switch-over follows it function by function, so later fixes there
can be carried over with a rename and a diff.

15. **Carried over**: fail-open intercept (only while the daemon runs), sandbox
    drop-in, intercept exemptions, fixed IPv6 address, `--refresh`, scheduled
    check with alerts, `--self-update`, JSON interface (`--status`, `--validate`,
    `--install-env`), `--lock-wait`, `--version`, env file read in a child shell,
    backup rotation, and the later boundary fixes (package under `/log`, retries
    without `apt-get update`, DNS and clock failures not taken for dead servers).
16. **Statime version follows the script**: `STATIME_VERSION=""` installs
    `DEFAULT_STATIME_VERSION`, so 2.0 final arrives by raising that constant (or by
    naming `2.0.0` in the env file, without a new script).
17. **Preflight**: the new package's own `statime validate` must accept the
    configuration before apt is called. A changed format then postpones the
    switch-over or upgrade instead of breaking the running time service.
18. **Switch-over takes along** what 2.4.1 added: exemptions, IPv6 setting, prefix
    and address record, scheduled check, alert settings; and removes its sandbox
    drop-in and state files. Nothing on the box changes before statime is installed.
19. **Self-update differs from the canonical script in two places**: this repo uses
    git's SHA-256 object format (64-digit file checksums), and all its releases are
    pre-releases, which GitHub's `releases/latest` leaves out.
20. **CI** runs the real ntpd-rs 1.9.0 -> Statime swap under systemd on Ubuntu 22.04
    (`tests/service-smoke.sh`); this replaces the Python schema check.

## Out of scope

- Building statime from source on the Firewalla.
- Changing clock-steering thresholds (statime defaults are used).
- PTP / CSPTP: Statime supports them, this script configures NTS and NTP only.
- Changing sources at run time (`control-path`, `statime source add`): later, with
  firewalla-nts-top support once Statime 2.0 is stable.
