Firewalla NTS: Encrypted Time & Transparent Intercept Using Statime
===================================================================

Secure your network time with authenticated **NTS (Network Time Security)** via **Statime** (the time daemon formerly known as **ntpd-rs**) and force all devices on your LAN to use it via the script's own NTP intercept rules.

This is the successor to [ntpd-rs-nts-for-firewalla](https://github.com/upmcplanetracker/ntpd-rs-nts-for-firewalla). Upstream renamed ntpd-rs to **Statime** with its 2.x releases and changed the configuration format, so this repo ships a new installer, `install_and_enforce_statime.sh`. It handles every starting point with a **single default run**:

| What's on the box | What a default run does |
|---|---|
| **ntpd-rs** (installed by the ntpd-rs script, or by hand) | **One-time switch-over.** Installs statime and removes ntpd-rs in the same apt transaction, migrates `ntpd-rs.env` to `statime.env`, disables the old `install_and_enforce_ntpd-rs.sh` hook, and removes the old rules, hosts pins, apt pin and unit override. If the statime package can't be installed, **nothing is changed** and ntpd-rs keeps running. |
| **Nothing** (stock Firewalla) | **Fresh install.** Writes a default `statime.env` (if you haven't provided one), installs statime, and enforces it. |
| **statime** | **Maintenance.** Upgrades if you changed the configured version, re-applies the config, re-applies the intercept rules, and health-checks the daemon. |

* * *

BIG DISCLAIMER (READ THIS FIRST)
--------------------------------

> **I AM NOT AFFILIATED WITH FIREWALLA.** This is a **community contribution** and is **NOT supported** by Firewalla.
>
> **USE AT YOUR OWN RISK.** Modifying your router always carries risks. Know how to **reflash** your Firewalla and have a recovery drive ready **before** proceeding.
>
> **STATIME 2.x IS ALPHA SOFTWARE.** Statime releases are currently upstream **pre-releases** (`2.0.0-alpha.*`). Upstream calls NTS pools, NTPv5 and several tuning options experimental. If you want a stable release, stay on [ntpd-rs 1.9.0](https://github.com/upmcplanetracker/ntpd-rs-nts-for-firewalla) for now.
>
> **AS OF 2026-12-06 THE FIRST STATIME-NAMED RELEASE IS NOT PUBLISHED YET.** The rename lands in upstream's `2.0.0-alpha.20261204` release (branch prepared on Dec 4, 2026), but its packages are not on the [releases page](https://github.com/pendulum-project/ntpd-rs/releases) yet. Until they are, a default run on a box with ntpd-rs logs `Switch-over postponed` and changes nothing; on a box without ntpd-rs it stops with a download error. You can also point `STATIME_DEB_URL` at your own build (see [Configuration](#configuration-statimeenv)).
>
> **NEVER RUN `APT UPGRADE`.** This script only installs `statime` from its official pre-built `.deb` (checksum-verified); it does **not** upgrade system packages. Firewalla uses a custom Ubuntu OS; upgrading generic Ubuntu packages will probably **destabilize or brick** your box.
>
> **WRITTEN FOR FIREWALLA GOLD PLUS** running **Ubuntu 22.04**. It should work on other modern models (amd64 and arm64 packages are published upstream), but is **not guaranteed**.
>
> **NTP INTERCEPT STILL APPLIES.** Clients on your LAN behind NTP intercept must use **plain NTP** (not NTS), because only plain NTP is redirected to the Firewalla. NTS-capable clients on the LAN (like Chrony with NTS) will fail to sync unless you reconfigure them to plain NTP pointed at the Firewalla, or turn interception off (see [Rollback](#rollback-emergency-revert)).
>
> **The "NTP Intercept" slider in the Firewalla app does not control this.** The script applies its own `iptables`/`ip6tables` rules every time it runs.

* * *

Installation
------------

The script lives in Firewalla's `post_main.d` hook directory, which Firewalla runs at boot and every time its services restart.

    sudo mkdir -p /home/pi/.firewalla/config/post_main.d
    cd /home/pi/.firewalla/config/post_main.d
    sudo wget https://raw.githubusercontent.com/upmcplanetracker/statime-for-firewalla/main/install_and_enforce_statime.sh
    sudo chmod +x ./install_and_enforce_statime.sh
    sudo ./install_and_enforce_statime.sh

That's the whole procedure for **both** a fresh install and a switch-over from ntpd-rs. Run it by hand the first time so you can watch the output; after that, Firewalla re-runs it at every boot.

**You don't need to download `statime.env`.** If `/home/pi/.firewalla/config/statime.env` doesn't exist, the first run creates it:

*   **Switching from ntpd-rs:** it is generated from your `ntpd-rs.env`. Your NTS servers (pinned or not), NTS pools and `NTPD_RS_VERIFY_RESOLVER` carry over. Commented-out and malformed entries are skipped (malformed ones are logged). `ntpd-rs.env` itself is left in place.
*   **Fresh install:** it is written with the six default NTS servers.

If you'd rather start from your own file, create it **before** the first run (the script never overwrites an existing `statime.env`):

    sudo wget -O /home/pi/.firewalla/config/statime.env https://raw.githubusercontent.com/upmcplanetracker/statime-for-firewalla/main/statime.env
    sudo chmod 644 /home/pi/.firewalla/config/statime.env

Or print the default with `./install_and_enforce_statime.sh --print-default-env`.

> **Why not `/etc`?** Firewalla resets changes outside `/home/pi` (including everything under `/etc`) at every reboot; only packages installed through Firewalla's `apt-get.sh` persist. That's why the env file lives in `~/.firewalla/config`, and why the script regenerates `statime.toml`, the `/etc/hosts` block, the apt pin, the unit override and the service masks on every run.

### Switching over from ntpd-rs: what happens, in order

1.  `statime.env` is created from `ntpd-rs.env` if it doesn't exist yet.
2.  The statime `.deb` for your architecture is downloaded and checked against the release's `SHA256SUMS`.
3.  **One apt transaction** installs statime and removes ntpd-rs (`apt-get install ./statime_….deb ntpd-rs-`). The two packages conflict (both provide `time-daemon`), so this is the only clean way to swap them. If the download, the checksum or the install fails, the run ends here with `Switch-over postponed` and **nothing** has changed: ntpd-rs, its hook and its rules keep working, and the next boot tries again.
4.  `install_and_enforce_ntpd-rs.sh` in `post_main.d` is renamed to `install_and_enforce_ntpd-rs.sh.disabled`. This must happen now: at the next boot the old script would reinstall ntpd-rs, which would remove statime.
5.  ntpd-rs leftovers are removed: the `NTPD_RS_INTERCEPT` nat chain, the `# BEGIN NTPD-RS HOSTS` block, `/etc/apt/preferences.d/block-ntp` (only if it's the one the ntpd-rs script wrote), the `ntpd-rs.service.d` override, `ntpd-rs-installed-url`, and the leftover `/etc/ntpd-rs` config.
6.  ntpd-rs joins the list of masked and apt-pinned competing services, so nothing brings it back behind statime's back.
7.  `statime.toml` is generated and validated, statime is started, and the `STATIME_INTERCEPT` rules are applied.

The two scripts never change the box at the same time: the new one also takes the old one's lock file. If the switch-over happens at a boot rather than by hand, the old hook may still run once that boot (it just re-applies ntpd-rs); the new script then switches over and disables it. Running the new script by hand the first time avoids that.

### What the script sets up

*   **Auto discovery** of your LAN interfaces: bridges with an IPv4 address (falling back to physical `eth*`/`en*`/`wl*` interfaces), excluding the WAN (the default route's interface), names containing `wan`, `ppp`, `tun`, `wg`, `vpn`, and container bridges.
*   **`/etc/statime/statime.toml`**: one NTS source per server, one NTS pool source per pool, and an NTP server on every LAN IPv4 address and on each LAN interface's IPv6 ULA (or global) address. The generated file is checked with `statime validate` before it replaces the running config.
*   **Package**: `statime` 2.x from the official release, checksum-verified. If a later upgrade fails (e.g. WAN not up yet at boot), the installed version is kept and enforcement continues.
*   **Competing services** (`ntpd-rs`, `chrony`, `ntp`, `ntpdate`, `ntpsec`, `systemd-timesyncd`) are stopped and masked, pinned off in `/etc/apt/preferences.d/statime-block-ntp`, and purged if installed (`systemd-timesyncd` is only masked, so [Rollback](#rollback-emergency-revert) works offline).
*   **Hosts pins**: a `# BEGIN STATIME HOSTS` block in `/etc/hosts` for every `hostname:ip` server, so the NTS handshake doesn't depend on local DNS early in boot.
*   **Intercept**: `iptables` REDIRECT and `ip6tables` DNAT rules for UDP 123 in a dedicated `STATIME_INTERCEPT` nat chain, rebuilt on every run.
*   **Crash recovery**: a systemd override adds `Restart=on-failure` (upstream ships `Restart=no`) and `Conflicts=` with every other time daemon.
*   **Health check**: on each run that doesn't restart statime anyway, if it isn't running, or is still at stratum 16 after 15 minutes, it is restarted, at most 3 times in a row.

Every step is idempotent: re-running only rewrites files whose content changed, and only restarts statime when its configuration changed or it isn't running.

Manual runs also check every NTS source (see [`--verify-sources`](#checking-your-nts-servers---verify-sources)) and print warnings without changing anything, then wait up to 2 minutes for statime to synchronize before printing `statime status`.

* * *

Configuration (`statime.env`)
-----------------------------

All editable settings live in **`/home/pi/.firewalla/config/statime.env`**, not in the script.

    STATIME_NTS_SERVERS=(
      "time.cloudflare.com:162.159.200.1"
      "ntppool1.time.nl:94.198.159.15"
      "ohio.time.system76.com:3.134.129.152"
      "time.cincura.net:85.163.168.227"
      "nts.teambelgium.net:62.235.216.66"
      "brazil.time.system76.com:18.228.202.30"
    )

    STATIME_NTS_POOLS=(
    )

    STATIME_OBSERVATION_PATH="/run/statime/observe"
    STATIME_VERIFY_RESOLVER="1.1.1.1"

    STATIME_VERSION="2.0.0-alpha.20261204"
    STATIME_DEB_URL=""
    STATIME_DEB_SHA256=""
    STATIME_RELEASE_BASE_URL="https://github.com/pendulum-project/ntpd-rs/releases/download"

| Setting | Meaning |
|---|---|
| `STATIME_NTS_SERVERS` | `hostname:ip` (pinned in `/etc/hosts`) or just `hostname` (resolved through DNS; use this for geo-DNS names such as `0.ke.sectime.org`). |
| `STATIME_NTS_POOLS` | NTS pools, `address[:count[:srv\|nosrv]]`. See [NTS Pools](#nts-pools-experimental). |
| `STATIME_OBSERVATION_PATH` | Socket `statime status` reads. Keep it under `/run/statime/` (systemd creates that directory for the daemon). |
| `STATIME_VERIFY_RESOLVER` | DNS server `--verify-sources` asks for current addresses. Must be an IP. |
| `STATIME_VERSION` | Official Statime release (2.x), e.g. `2.0.0-alpha.20261204`. |
| `STATIME_DEB_URL` | Optional `https://` URL to your own `.deb`; overrides `STATIME_VERSION`. |
| `STATIME_DEB_SHA256` | Optional exact package hash. Needed to verify a custom URL; also checked for official releases if set. |
| `STATIME_RELEASE_BASE_URL` | Where official releases are downloaded from. Statime is still released from the ntpd-rs repository; change this only if upstream moves. |

At least one server **or** pool is required. Malformed entries are rejected. Keep the file `root:root` and not group/world-writable (`chmod 644`); the script refuses to source it otherwise.

After changing servers, pools or the observation path:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --update-config

That regenerates the hosts block, `statime.toml` and the intercept rules, and restarts statime only if something changed. It never touches the package. Package settings (`STATIME_VERSION`, `STATIME_DEB_URL`, `STATIME_DEB_SHA256`) are applied by a normal run (or the next reboot):

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh

### How release downloads are found

For `STATIME_VERSION="2.0.0-alpha.20261204"` on amd64 the script downloads

    <STATIME_RELEASE_BASE_URL>/v2.0.0-alpha.20261204/statime_2.0.0.alpha.20261204-1_amd64.deb

and looks it up in that release's `SHA256SUMS`. Debian versions use `~` for pre-releases (`2.0.0~alpha.20261204-1`), and GitHub serves assets with `~` replaced by `.`, while `SHA256SUMS` keeps the `~`. The script accepts both forms. It refuses anything whose package name isn't `statime` or whose version isn't 2.x.

### NTS Pools (experimental)

    STATIME_NTS_POOLS=(
      "srv.sectime.org.:4"
    )

| Field | Meaning |
|---|---|
| `address` | Pool name. A trailing `.` is allowed and recommended for SRV pools. |
| `count` | Servers to use from the pool, 1-16 (default `4`). |
| `srv` (default) | Find servers via DNS SRV records at `_ntske._tcp.<address>`. |
| `nosrv` | Connect to `<address>` itself as a pool key-exchange server. |

That entry becomes:

    [[source]]
    type = "ntp-pool"
    nts = true
    enable-srv-resolution = true
    address = "srv.sectime.org."
    count = 4

**DNSSEC is required** for SRV pools: statime only accepts DNSSEC-validated SRV answers from the Firewalla's own resolver (`/etc/resolv.conf`). `--verify-sources` checks this. Pool members are never pinned in `/etc/hosts`, so keep some pinned servers alongside a pool. `--fix` never edits pools. [sectime.org](https://sectime.org/) is an experimental NTS pool run by the Statime developers; read its [terms](https://sectime.org/terms) first.

* * *

Checking Your NTS Servers (`--verify-sources`)
----------------------------------------------

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --verify-sources

For each pinned server, the script looks up the hostname's current addresses through `STATIME_VERIFY_RESOLVER` (bypassing the `/etc/hosts` pins), then runs a real NTS key exchange on the pinned IP, port 4460. To pass, the certificate must be valid for that hostname and the server must agree to `ntske/1`.

| Result | Meaning |
|---|---|
| `OK` | Pinned IP passes. |
| `STALE` | Pinned IP fails, but a current DNS address passes. `--fix` replaces the IP. |
| `DEAD` | Nothing passes (or the name no longer resolves). `--fix` comments the line out with a dated reason. |
| `FAIL` | A pool problem: no SRV records, no target answers NTS-KE, or the local resolver doesn't return DNSSEC-signed SRV records. Reported only. |

It changes nothing and exits `3` if anything needs attention. To apply the fixes (with a backup `statime.env.bak-YYYYMMDD-HHMMSS`):

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --verify-sources --fix

If **every** source fails, `--fix` refuses to change anything: that usually means the Firewalla's internet or DNS is down.

* * *

How to Verify
-------------

    sudo statime status                     # Stratum below 16 = synchronized; sources and LAN server counters
    sudo statime validate                   # "Config looks good"
    sudo systemctl status statime
    sudo journalctl -u statime --no-pager | tail -40
    sudo iptables  -t nat -L STATIME_INTERCEPT -v -n
    sudo ip6tables -t nat -L STATIME_INTERCEPT -v -n
    sed -n '/# BEGIN STATIME HOSTS/,/# END STATIME HOSTS/p' /etc/hosts
    tail -50 /log/statime-installer.log

After a switch-over you can confirm ntpd-rs is gone:

    dpkg -l ntpd-rs                         # not installed (or no entry)
    ls /home/pi/.firewalla/config/post_main.d/   # install_and_enforce_ntpd-rs.sh.disabled
    sudo iptables -t nat -L NTPD_RS_INTERCEPT -n # "No chain/target/match by that name"

Stratum 16 right after a start is normal; give it a few minutes.

* * *

Troubleshooting
---------------

**The run says `Switch-over postponed`.** The statime package couldn't be downloaded, verified or installed, so ntpd-rs was left as it was. Check `/log/statime-installer.log` for the cause. Usually the release isn't published yet for `STATIME_VERSION` (look for it on the [releases page](https://github.com/pendulum-project/ntpd-rs/releases)), or the WAN was down. The next boot (or a manual run) tries again.

**`Generated statime.toml failed 'statime validate'`.** The running config is left unchanged. The validation error is printed above the message. This most likely means a newer Statime alpha changed the config format again; please open an issue with the output.

**Health check `CRITICAL` and no more restarts.** After three consecutive failed checks the script stops restarting statime. Investigate with `journalctl -u statime`, then delete `/var/lib/statime-installer/restart_counter`.

**Temporarily disable interception:**

    sudo iptables  -t nat -F STATIME_INTERCEPT
    sudo ip6tables -t nat -F STATIME_INTERCEPT

Never flush the whole `PREROUTING` chain: Firewalla hooks its own NAT rules there. The rules come back on the next run.

* * *

Rollback (Emergency Revert)
---------------------------

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --rollback

Without needing internet access, this stops and disables statime, removes its unit override, intercept rules (including any leftover `NTPD_RS_INTERCEPT` chain), hosts block and apt pin, unmasks the competing services, restarts `systemd-timesyncd`, and renames this script to `install_and_enforce_statime.sh.disabled` so it doesn't run at the next boot. statime stays installed but stopped.

### Going back to ntpd-rs instead

1.  Run `--rollback` as above.
2.  Re-enable and run the old hook (your `ntpd-rs.env` was kept):

        cd /home/pi/.firewalla/config/post_main.d
        sudo mv install_and_enforce_ntpd-rs.sh.disabled install_and_enforce_ntpd-rs.sh
        sudo ./install_and_enforce_ntpd-rs.sh

    It installs ntpd-rs 1.x, which replaces statime (the packages conflict).

### Uninstall statime completely

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --rollback
    sudo /home/pi/firewalla/scripts/apt-get.sh purge -y statime
    sudo rm -f /home/pi/.firewalla/config/statime-installed-url
    sudo rm -rf /var/lib/statime-installer
    # Optionally: sudo rm /home/pi/.firewalla/config/statime.env

* * *

Development
-----------

    shellcheck -x install_and_enforce_statime.sh
    tests/run-tests.sh        # unit tests: parsing, env migration, statime.toml, asset names/checksums
    tests/run-flow-tests.sh   # default-run flows with stubbed apt/systemctl/iptables

The tests source the installer (it only runs `main` when executed) and redirect every path into a temp dir, so they change nothing on the host. `tests/check_statime_toml.py` checks the generated `statime.toml` against the Statime 2.0.0-alpha.20261204 configuration reference. On a Firewalla, `statime validate` remains the real authority. `statime.env` must equal `--print-default-env` (CI enforces this). After changing the template in the script, regenerate it with:

    ./install_and_enforce_statime.sh --print-default-env > statime.env

See `plan.md` for the design and `tasks.md` for what's left.

License: MIT (see `LICENSE`).
