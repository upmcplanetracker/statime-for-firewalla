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
2.  The statime `.deb` for your architecture is downloaded and checked against the release's `SHA256SUMS`. If the download or the checksum fails, the run ends here with `Switch-over postponed` and **nothing** has changed.
3.  `install_and_enforce_ntpd-rs.sh` in `post_main.d` is "parked": renamed to `install_and_enforce_ntpd-rs.sh.disabled`, and recorded in `~/.firewalla/config/statime-parked-ntpd-rs-hooks`. This happens right before the apt transaction, so that if the box loses power in the middle of it, the old hook can't reinstall ntpd-rs (and remove statime) at the next boot.
4.  **One apt transaction**, through Firewalla's `apt-get.sh`, installs statime and removes ntpd-rs (`install ./statime_….deb ntpd-rs-`). The two packages conflict (both provide `time-daemon`), so this is the only clean way to swap them. If it fails, the parked hook is renamed back and the run ends with `Switch-over postponed`: ntpd-rs, its hook and its rules keep working, and the next boot tries again. If statime got installed, the hook stays disabled for good (and the record is deleted). A run that finds a record but no statime (an earlier run was cut off) renames the hooks back the same way.
5.  ntpd-rs leftovers are removed: the `NTPD_RS_INTERCEPT` nat chain, the `# BEGIN NTPD-RS HOSTS` block, `/etc/apt/preferences.d/block-ntp` (only if it's the one the ntpd-rs script wrote), the `ntpd-rs.service.d` override, `ntpd-rs-installed-url`, and the leftover `/etc/ntpd-rs` config.
6.  ntpd-rs joins the list of masked and apt-pinned competing services, so nothing brings it back behind statime's back.
7.  `statime.toml` is generated and validated, statime is started, and the `STATIME_INTERCEPT` rules are applied.

The two scripts never change the box at the same time: the new one also takes the old one's lock file (waiting up to 15 minutes for it). If the switch-over happens at a boot rather than by hand, the old hook may still run once that boot (it just re-applies ntpd-rs); the new script then switches over and disables it. Running the new script by hand the first time avoids that.

### What the script sets up

*   **Auto discovery** of your LAN interfaces: bridges with an IPv4 address (falling back to physical `eth*`/`en*`/`wl*` interfaces), excluding the WAN (the default route's interface), names containing `wan`, `ppp`, `tun`, `wg`, `vpn`, and container bridges.
*   **`/etc/statime/statime.toml`**: one NTS source per server, one NTS pool source per pool, and an NTP server on every LAN IPv4 address and on each LAN interface's IPv6 ULA (or global) address. The generated file is checked with `statime validate` before it replaces the running config.
*   **Package**: `statime` 2.x from the official release, checksum-verified and checked to be complete. Downloads are https-only and capped at 5 minutes. If a later upgrade fails (e.g. WAN not up yet at boot), the installed version is kept and enforcement continues.
*   **Firewalla's `apt-get.sh` for every package change**, never plain `apt-get` or `dpkg`: on boxes whose root filesystem is a RAM overlay, the wrapper also applies the change to the underlying disk so it survives a reboot, and it repairs an install cut off by power loss (`dpkg --configure -a`) before each call. The script passes `FIREWALLA_HOME` to the wrapper itself, because `sudo` clears it and the wrapper needs it to detect the overlay. If the wrapper is missing, the script refuses to touch packages.
*   **Competing services** (`ntpd-rs`, `chrony`, `ntp`, `ntpdate`, `ntpsec`, `systemd-timesyncd`) are stopped and masked, pinned off in `/etc/apt/preferences.d/statime-block-ntp`, and purged if installed (`systemd-timesyncd` is only masked, so [Rollback](#rollback-emergency-revert) works offline). The purge is dry-run first (`apt-get.sh -s`) and skipped with a warning if it would also remove any other package.
*   **Hosts pins**: a `# BEGIN STATIME HOSTS` block in `/etc/hosts` for every `hostname:ip` server, so the NTS handshake doesn't depend on local DNS early in boot. If the markers don't form a clean pair (one was deleted by hand), the file is left alone with a warning rather than guessing where the block ends.
*   **Intercept**: `iptables` REDIRECT and `ip6tables` DNAT rules for UDP 123 in a dedicated `STATIME_INTERCEPT` nat chain, replaced on every run in one `iptables-restore --noflush` transaction (never half-built). All `iptables` calls wait up to 30 s for the firewall lock Firewalla holds while it rebuilds its own rules.
*   **Crash recovery**: a systemd override adds `Restart=on-failure` (upstream ships `Restart=no`) and `Conflicts=` with every other time daemon.
*   **Health check**: on each run that doesn't restart statime anyway, if it isn't running, or is still at stratum 16 after 15 minutes, it is restarted, at most 3 times in a row.

Every step is idempotent: re-running only rewrites files whose content changed, and only restarts statime when its configuration changed or it isn't running.

### Interrupted runs

Firewalla runs the script at boot and whenever its services restart, so a run can be cut off by a reboot, a power loss or a full disk. That never loses data or leaves time sync broken:

*   Every file the script writes (`/etc/hosts`, `statime.toml`, the unit override, `statime.env` on creation and during `--fix`, its state files) goes to a temporary file next to it and is renamed into place, so it is either the old version or the new one.
*   Before changing a file statime reads, the script records a pending restart (`/var/lib/statime-installer/restart_pending`). If the run dies before restarting statime, the next run restarts it instead of finding the files "unchanged". The same goes for a unit override written but never reloaded.
*   A new `statime.toml` that passes `statime validate` but won't start (e.g. it can't bind an address) is replaced by the previous one, statime is restarted on that, and the run ends with an error; the next run tries the new config again.
*   `statime` CLI calls and downloads have time limits, so a hung daemon or a stalled download can't keep a run (and the runs queued behind it) waiting forever. Runs wait up to 15 minutes for each other; a manual run stops blocking the others once the system changes are done, before it checks servers and waits for sync. A run still waiting when `--rollback` disables the script exits without changing anything.
*   The log is moved to `/log/statime-installer.log.1` once it passes 1 MB, so it can't fill `/log`.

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

At least one server **or** pool is required. Malformed entries are rejected, including pinned IPs that aren't valid IPv4/IPv6 addresses (e.g. `999.1.1.1`) and a hostname or pool listed twice. Keep the file `root:root` and not group/world-writable (`chmod 644`), with Unix (LF) line endings; the script refuses to source it otherwise (a symlink is checked at its target). The one-time migration from `ntpd-rs.env` tolerates Windows line endings and drops duplicate entries with a warning.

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

It changes nothing and exits `3` if anything needs attention. The check doesn't block other runs of the script; `--fix` waits for them before changing anything. To apply the fixes (with a backup `statime.env.bak-YYYYMMDD-HHMMSS`):

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --verify-sources --fix

Only entries inside `STATIME_NTS_SERVERS=( ... )` are edited. A dead server sharing its line with other entries (e.g. a one-line `STATIME_NTS_SERVERS=("a:1.2.3.4" "b:5.6.7.8")`) is cut out of the line and recorded in a comment at its end, so the others keep working. Before the file is replaced (in one step), the edited copy is loaded the way the script loads it and must list exactly the expected servers and pools; otherwise it is left untouched and you're told to make the change by hand. `--fix` exits `3` if any fix couldn't be applied or a pool still fails.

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

**Health check `CRITICAL` and no more restarts.** After three consecutive failed checks the script stops restarting statime. Investigate with `journalctl -u statime`, then delete `/var/lib/statime-installer/restart_counter` (an unreadable counter file counts as 0).

**`statime failed to start on the new configuration`.** The new `statime.toml` passed validation but statime wouldn't start with it. The previous config was put back and statime restarted on it; check `journalctl -u statime` for the reason.

**`/etc/hosts has an unmatched ... marker`.** A `# BEGIN`/`# END` marker line was deleted or duplicated by hand, so the script leaves `/etc/hosts` alone rather than guess. Remove the stray marker (and any old pins after it), then run `--update-config`. Firewalla also restores `/etc/hosts` at reboot.

**`apt-get.sh not found; refusing to change packages`.** The script only changes packages through `/home/pi/firewalla/scripts/apt-get.sh`; plain `apt-get` changes wouldn't survive a reboot on a Firewalla.

**Temporarily disable interception:**

    sudo iptables  -t nat -F STATIME_INTERCEPT
    sudo ip6tables -t nat -F STATIME_INTERCEPT

Never flush the whole `PREROUTING` chain: Firewalla hooks its own NAT rules there. The rules come back on the next run.

* * *

Rollback (Emergency Revert)
---------------------------

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --rollback

Without needing internet access, and in this order, this renames this script in `post_main.d` (and any other copy of it there) to `*.disabled` so Firewalla stops running it, removes the intercept rules (including any leftover `NTPD_RS_INTERCEPT` chain) *before* statime stops so LAN clients are never redirected to a stopped server, stops and disables statime and removes the override this script added (other drop-ins are kept), removes the hosts block and apt pin, unmasks the competing services, and restarts `systemd-timesyncd`. Every step is tried even if an earlier one fails; if any fails, the rollback ends with an error naming those steps. statime stays installed but stopped.

### Going back to ntpd-rs instead

1.  Run `--rollback` as above.
2.  Re-enable and run the old hook (your `ntpd-rs.env` was kept):

        cd /home/pi/.firewalla/config/post_main.d
        sudo mv install_and_enforce_ntpd-rs.sh.disabled install_and_enforce_ntpd-rs.sh
        sudo ./install_and_enforce_ntpd-rs.sh

    It installs ntpd-rs 1.x, which replaces statime (the packages conflict).

### Uninstall statime completely

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --rollback
    sudo FIREWALLA_HOME=/home/pi/firewalla /home/pi/firewalla/scripts/apt-get.sh purge -y statime
    sudo rm -f /home/pi/.firewalla/config/statime-installed-url \
               /home/pi/.firewalla/config/statime-parked-ntpd-rs-hooks \
               /log/statime-installer.log /log/statime-installer.log.1
    sudo rm -rf /var/lib/statime-installer
    # Optionally: sudo rm /home/pi/.firewalla/config/statime.env /home/pi/.firewalla/config/statime.env.bak-*

* * *

Development
-----------

    shellcheck -x install_and_enforce_statime.sh
    tests/run-tests.sh        # unit tests: parsing, env migration, statime.toml, asset names/checksums,
                              # safe writes, hosts markers, --fix edits, apt-get.sh-only, rollback
    tests/run-flow-tests.sh   # default-run flows with stubbed apt/systemctl/iptables, incl. failed and
                              # interrupted switch-overs, pending restarts and config restore

The tests source the installer (it only runs `main` when executed) and redirect every path into a temp dir, so they change nothing on the host. `tests/check_statime_toml.py` checks the generated `statime.toml` against the Statime 2.0.0-alpha.20261204 configuration reference. On a Firewalla, `statime validate` remains the real authority. `statime.env` must equal `--print-default-env` (CI enforces this). After changing the template in the script, regenerate it with:

    ./install_and_enforce_statime.sh --print-default-env > statime.env

See `plan.md` for the design and `tasks.md` for what's left.

License: MIT (see `LICENSE`).

## Hobby project

I'm a hobbyist. This isn't meant for sale, and I never intend to make money from this repository. No thanks needed: I'm not doing this for attention.
