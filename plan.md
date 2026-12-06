# Plan: statime-for-firewalla

## Goal

Port `ntpd-rs-nts-for-firewalla` to **Statime** (ntpd-rs 2.x was renamed Statime
upstream) as a single `post_main.d` script that handles every starting state:

| State on the box                         | Default run does                                                              |
|------------------------------------------|-------------------------------------------------------------------------------|
| ntpd-rs installed (old script's install) | **Switch over**: install statime, remove ntpd-rs in the same apt transaction, migrate `ntpd-rs.env` to `statime.env`, retire the old hook, rules, pins and overrides |
| Neither installed                        | **Fresh install**: write a default `statime.env` if none exists, install statime, enforce |
| statime installed                        | **Maintain**: upgrade if the configured version changed, re-apply config, enforce intercept, health-check |

## Upstream facts this is built on (checked 2026-12-06)

- Rename happens in `pendulum-project/ntpd-rs` branch `release/2.0.0-alpha.20261204`
  (CHANGELOG: "Breaking - Renamed to Statime"). Still released from the ntpd-rs repo.
- Package `statime`; binaries `/usr/bin/statime-daemon`, `/usr/bin/statime`
  (`status`, `validate`, `list`, `force-sync`), `/usr/bin/statime-metrics`.
- Config `/etc/statime/statime.toml`; unit `statime.service` (Type=notify,
  Restart=no, RuntimeDirectory=statime, User=statime); observe socket
  `/var/run/statime/observe`.
- Package `Provides/Conflicts/Replaces: time-daemon`, same as ntpd-rs 1.x, so apt
  can swap them in one transaction.
- Config format: `[[source]] type = "ntp" | "ntp-pool"`, `nts = true`,
  `enable-srv-resolution`, `count`; `[[server]] type = "ntp"`, `listen`.
- Release assets: GitHub rewrites `~` to `.` in asset names
  (`statime_2.0.0.alpha.X-1_amd64.deb`), while `SHA256SUMS` lists the real
  name (`statime_2.0.0~alpha.X-1_amd64.deb`).
- **As of 2026-12-06 the 2.0.0-alpha.20261204 release is NOT published yet**
  (branch exists, no tag/assets). The script must therefore fail safe: if the
  statime package can't be fetched, an existing ntpd-rs setup is left
  untouched and keeps running.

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

## Out of scope

- Building statime from source on the Firewalla.
- Changing clock-steering thresholds (statime defaults are used).
