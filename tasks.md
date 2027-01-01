# Tasks

- [x] Research Statime 2.x packaging, config format, CLI and release asset naming
- [x] Write plan.md
- [x] `install_and_enforce_statime.sh`
  - [x] Install-state detection (switch-over / fresh / maintain)
  - [x] One-time `ntpd-rs.env` -> `statime.env` migration; default env for fresh installs
  - [x] Package resolve/download/verify (SHA256SUMS with `~`/`.` asset naming)
  - [x] Atomic install + ntpd-rs removal; fail-safe when the package is unavailable
  - [x] Retire old hook, NAT chain, hosts block, apt pin, unit override, state files
  - [x] Render `statime.toml` (NTS servers, NTS pools with/without SRV, LAN servers) and validate with `statime validate`
  - [x] systemd override (Restart=on-failure, Conflicts incl. ntpd-rs)
  - [x] IPv4/IPv6 intercept in `STATIME_INTERCEPT`
  - [x] Health check via `statime status`
  - [x] `--update-config`, `--verify-sources [--fix]`, `--rollback`, `--print-default-env`
- [x] `statime.env` generated from the script
- [x] Tests (`tests/run-tests.sh`) + shellcheck + GitHub Actions CI
- [x] README: install, switch-over, maintenance, rollback (to OS or back to ntpd-rs)
- [x] Boundary hardening (plan.md items 8-14): apt-get.sh-only package changes, atomic writes,
      restart tracking, config restore, parked hooks, strict parsing, safe `--fix`, atomic
      intercept chain, best-effort rollback, timeouts, lock scope; tests for each
- [x] Update to Statime 2.0.0-beta.20261224 and the new upstream repository
- [x] Parity with ntpd-rs-nts-for-firewalla 2.4.1 (plan.md items 15-19); tests ported
- [x] Real-daemon smoke test in CI
- [x] `NOTIFY_NAME` in alerts (0.2.0, as in ntpd-rs-nts-for-firewalla 2.5.0); tests
- [x] `STATIME_DEB_SHA256` reference hashes in `statime.env` comments
- [x] Short README, everything else in docs/CONFIGURATION.md; beta / not extensively tested warning
- [ ] On the Firewalla: run interactively, check `statime status`, `statime source list`, intercept
      rules, `--rollback` and the way back to ntpd-rs, reboot test
- [ ] When Statime 2.0 is final: raise `DEFAULT_STATIME_VERSION`, refresh the hashes and the fixture,
      drop the beta warnings
- [x] Statime support in firewalla-nts-top (its v1.4.0)
