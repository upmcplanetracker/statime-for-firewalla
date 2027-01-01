# Statime NTS for Firewalla: configuration and reference

Everything beyond the quick start. [Back to the README](../README.md).

## Full disclaimer

> **BETA SOFTWARE, NOT EXTENSIVELY TESTED.** [Statime](https://github.com/trifectatechfoundation/statime) 2.0 is still a **beta**: it can have bugs, features can be missing or change from one release to the next, and it may not be stable. This script has had automated tests, including runs of the real Statime beta on a throwaway Ubuntu 22.04 machine, but **no long-term use on a Firewalla**. If you want something proven, use [ntpd-rs-nts-for-firewalla](https://github.com/upmcplanetracker/ntpd-rs-nts-for-firewalla) with the stable ntpd-rs 1.9.0, and switch over later: this script takes over from it. See [Known gaps in the beta](#known-gaps-in-the-beta).
> 
> **I AM NOT AFFILIATED WITH FIREWALLA.** This is a **community contribution** and is **NOT supported** by Firewalla.
> 
> **USE AT YOUR OWN RISK.** Modifying your router always carries risks. I am not responsible if your device malfunctions. Know how to **reflash** your Firewalla and have a recovery drive ready **before** proceeding.
> 
> **NEVER RUN `APT UPGRADE`.** This script only installs `statime` from its official pre-built `.deb` (checksum-verified); it does **not** upgrade system packages. Firewalla uses a custom Ubuntu OS; upgrading generic Ubuntu packages will probably **destabilize or brick** your box. The script uses Firewalla's safe `apt-get.sh` wrapper where possible and installs Statime in a contained manner.
> 
> **WRITTEN FOR FIREWALLA GOLD PLUS** running **Ubuntu 22.04**. It should work on other modern models (amd64 and arm64 packages are published upstream), but is **not guaranteed**, and won't work on older OS versions (18.04, 20.04): the package needs glibc 2.34 or newer.
> 
> **STATIME 2.x ONLY.** Statime is the new name of ntpd-rs since its 2.x releases, with another configuration format. This script installs only packages called `statime` with a 2.x version. It sets up NTS and NTP; Statime's PTP and CSPTP features are not used.
> 
> **PLEASE READ THIS ENTIRE PAGE** to understand what you're getting into **and how to revert** if needed.
> 
> **NTP INTERCEPT STILL APPLIES.** Clients on your LAN behind NTP intercept must still use **plain NTP** (not NTS) because only plain NTP is redirected to the Firewalla. If you have devices with NTS-capable clients (like Chrony with NTS enabled) behind NTP intercept on your LAN, they will fail to sync unless you either:
> 
> *   Reconfigure them to use plain NTP, **or**
> *   [Exempt them from the intercept](#letting-nts-clients-use-nts-statime_intercept_exempt) (by MAC or IP address), so their NTS requests reach the internet directly while everything else stays intercepted, **or**
> *   Turn off interception entirely (see [Rollback](#rollback-emergency-revert)).
> 
> **Important:** Because this script applies its own firewall rules (`iptables`/`ip6tables`) every time it runs, the **"NTP Intercept" slider in the Firewalla App does not control it**. Even if you turn the slider **OFF**, the script re-applies interception at boot and whenever Firewalla restarts its services, by design.

### Known gaps in the beta

What you will notice in 2.0.0-beta.20261224 compared with ntpd-rs 1.x:

*   **The first sync takes longer.** Statime polls each server every 64 seconds at first and wants several measurements, so it stays at stratum 16 for about 3 to 4 minutes after every start (200 seconds in a test with ideal servers). A manual run waits up to 5 minutes for it.
*   **`statime status` shows less.** It no longer lists the sources (`statime source list` does) or missed polls and NTS cookies per server.
*   **The configuration format can still change.** Before it installs a Statime release, the script asks the new `statime` whether it accepts the configuration the script writes. If not, nothing is installed and what is running stays, until there is a newer version of this script.
*   Upstream calls NTS pools, NTPv5 and the tuning options experimental.

* * *

## Why Replace the Default NTP?

Default NTP sends time data in **unencrypted, unauthenticated plain text**. Anyone on the path -- hacker, ISP, government -- can inspect or spoof your time responses (Man-in-the-Middle).

This project replaces the default time service with **[Statime](https://github.com/trifectatechfoundation/statime)**, configured to use **NTS (Network Time Security)**.

### The Benefits

*   **Encryption & Authentication** -- statime uses **TLS** (NTS key exchange) to verify the time server's identity and ensure the time has not been altered.
*   **The "Force Field" (Intercept)** -- Many IoT devices have hardcoded, insecure NTP servers. This script transparently intercepts **all** NTP traffic on your LAN (IPv4 and IPv6) and redirects it to your secure statime instance -- devices never know.
*   **Robustness** -- The script runs from Firewalla's `post_main.d` hook directory, which Firewalla executes at boot and every time its services restart or reload. Each run re-applies the intercept rules, checks daemon health, and restarts the daemon if needed. Between runs, systemd restarts statime automatically if it crashes.

* * *

## Installation

Place the script in Firewalla's `post_main.d` hook directory. This is the native way Firewalla runs custom scripts after boot.

    sudo mkdir -p /home/pi/.firewalla/config/post_main.d
    cd /home/pi/.firewalla/config/post_main.d
    # To a temp name first: a download cut short must not replace the script that runs at boot.
    sudo wget -O statime.new https://raw.githubusercontent.com/upmcplanetracker/statime-for-firewalla/main/install_and_enforce_statime.sh \
      && sudo chmod +x statime.new && sudo mv statime.new install_and_enforce_statime.sh

    sudo ./install_and_enforce_statime.sh

That's the whole procedure for a fresh install **and** for a [switch-over from ntpd-rs](#switching-over-from-ntpd-rs). Run it by hand the first time so you can watch the output; after that, Firewalla re-runs it at every boot.

| What's on the box | What a default run does |
|---|---|
| **ntpd-rs** (installed by the ntpd-rs script, or by hand) | **One-time switch-over**, see [below](#switching-over-from-ntpd-rs). If the statime package can't be installed, nothing is changed and ntpd-rs keeps running. |
| **Nothing** (stock Firewalla) | **Fresh install.** Writes a default `statime.env` if there is none, installs Statime, and enforces it. |
| **Statime** | **Maintenance.** Upgrades if the wanted version changed, re-applies the configuration and the intercept rules, and checks the daemon's health. |

No package URL is needed: the script downloads the Statime release it was tested with (now 2.0.0-beta.20261224), or the one named by `STATIME_VERSION` in the env file, for your box's architecture (`amd64` on the Gold series, `arm64` on Purple / Gold SE), and checks it against the release's published `SHA256SUMS`. To install your own build instead, set `STATIME_DEB_URL` (and `STATIME_DEB_SHA256`) in the env file, or pass an `https://` URL on the command line for a one-off run.

**You don't need to download `statime.env`.** The first run creates `/home/pi/.firewalla/config/statime.env`, from your `ntpd-rs.env` if there is one, otherwise with six default NTS servers. It is never overwritten afterwards. To start from your own file, create it before the first run (`./install_and_enforce_statime.sh --print-default-env` prints the default one). The script refuses to run if the file is not owned by root or is group/world-writable.

> **Why not `/etc`?** Firewalla locks its base OS: changes outside `/home/pi` (including everything under `/etc`) are reverted at every reboot, and only packages installed through Firewalla's `apt-get.sh` persist. That's why the env file lives in `~/.firewalla/config`, and why the script regenerates `statime.toml`, the `/etc/hosts` block, the apt pin and the service masks on every run.

The script will:

*   **Auto discover** your LAN interfaces: bridges with an IPv4 address (falling back to physical `eth*`/`en*`/`wl*` interfaces if there are none), excluding the WAN (the interface holding the default route), names containing `wan`, `ppp`, `tun`, `wg`, `vpn`, and container bridges (`docker*`, `br-*`, `virbr*`, `lxc*`, `cni*`, `podman*`).
*   **Auto detect** each LAN interface's IPv4 addresses and its IPv6 ULA (or, if none, global) address, and configure them as listen addresses in `/etc/statime/statime.toml`. The generated config is checked with `statime validate` before it is installed.
*   **Install** `statime` 2.x from the official pre-built `.deb`, checksum-verified (and checked to be complete). Downloads are https-only and capped at 5 minutes. If a later download fails (for example, the WAN isn't up yet at boot), the already-installed version is kept and enforcement continues.
*   **Use Firewalla's `apt-get.sh` for every package change** -- never plain `apt-get` or `dpkg`. On boxes whose root filesystem is a RAM overlay, the wrapper also applies the change to the underlying disk, so it survives a reboot; it also repairs an install that was cut off (power loss) by running `dpkg --configure -a` first. The script passes `FIREWALLA_HOME` to the wrapper itself, because `sudo` clears it and the wrapper needs it to detect the overlay. If the wrapper is missing, the script refuses to touch packages rather than fall back to plain `apt-get`.
*   **Mask & Lock** competing NTP services (`ntpd-rs`, `chrony`, `ntp`, `ntpdate`, `ntpsec`, `systemd-timesyncd`) via an apt preferences pin, once statime is installed.
*   **Pin** the NTS server IPs in a marked block in `/etc/hosts` (read from `/home/pi/.firewalla/config/statime.env`) so statime can resolve hostnames without depending on local DNS early in boot.
*   **Apply** `iptables` and `ip6tables` redirect rules in a dedicated `STATIME_INTERCEPT` nat chain, rebuilt on every run, so NTP traffic on all LAN interfaces reaches the local statime.
*   **Add** a systemd override so statime restarts automatically if it crashes (the upstream unit ships with `Restart=no`), and a [sandbox](#sandbox) that limits what it can do.
*   **Use** six working (as of December 2026) NTS servers, defined in `/home/pi/.firewalla/config/statime.env`.

Every step is idempotent: re-running only rewrites files whose content changed, and only restarts statime when its configuration changed or it isn't running. An interrupted run is safe too -- see [Interrupted Runs](#interrupted-runs--safe-writes).

When you run the script by hand, it also checks every NTS server in the env file (see [Checking Your NTS Servers](#checking-your-nts-servers---verify-sources)) and prints warnings for any that are stale or dead, without changing anything. It then waits (up to 5 minutes) for statime to synchronize before printing `statime status` and `statime source list`, so you see real sources instead of an all-zero, stratum-16 snapshot. Boot-time runs from `post_main.d` don't wait.

### Switching over from ntpd-rs

What happens, in order:

1.  `statime.env` is created from `ntpd-rs.env` if it doesn't exist yet. Your NTS servers (pinned or not), NTS pools, intercept exemptions (`NTPD_RS_INTERCEPT_EXEMPT`), `NTPD_RS_VERIFY_RESOLVER` and `NTPD_RS_IPV6_ULA_PREFIX` carry over. Commented-out entries are skipped, and so are malformed and duplicate ones, with a line in the log. `ntpd-rs.env` stays where it is.
2.  The statime `.deb` is downloaded, checked against the release's `SHA256SUMS`, and asked whether it accepts the configuration. If any of that fails, the run ends here with `Switch-over postponed`, and **nothing** has changed.
3.  `install_and_enforce_ntpd-rs.sh` in `post_main.d` is "parked": renamed to `install_and_enforce_ntpd-rs.sh.disabled`, and recorded in `~/.firewalla/config/statime-parked-ntpd-rs-hooks`. This happens right before the apt transaction, so that if the box loses power in the middle of it, the old hook can't reinstall ntpd-rs (and remove statime) at the next boot.
4.  **One apt transaction**, through Firewalla's `apt-get.sh`, installs statime and removes ntpd-rs (`install ./statime.deb ntpd-rs-`). The two packages conflict (both provide `time-daemon`), so this is the only clean way to swap them. If it fails, the parked hook is renamed back and the run ends with `Switch-over postponed`; the next boot tries again. If statime got installed, the hook stays disabled for good.
5.  ntpd-rs leftovers are removed: the `NTPD_RS_INTERCEPT` nat chain, the `# BEGIN NTPD-RS HOSTS` block, `/etc/apt/preferences.d/block-ntp` (only if the ntpd-rs script wrote it), its two systemd drop-ins, its state files, and the leftover `/etc/ntpd-rs` configuration.
6.  The [fixed IPv6 address](#ipv6) and the [monthly check](#a-monthly-check-with-an-alert), if you use them, move to this script unchanged. `ntpd-rs-notify.conf` keeps working for the alerts.
7.  `statime.toml` is generated and validated, statime is started, and the `STATIME_INTERCEPT` rules are applied. If statime doesn't start, the intercept stays off and `systemd-timesyncd` is started, so neither the Firewalla nor the LAN is left without time.

The two scripts never change the box at the same time: this one also takes the old one's lock (waiting up to 15 minutes for it). If the switch-over happens at a boot rather than by hand, the old hook may still run once that boot.

To check that ntpd-rs is gone:

    dpkg -l ntpd-rs                              # not installed (or no entry)
    ls /home/pi/.firewalla/config/post_main.d/   # install_and_enforce_ntpd-rs.sh.disabled
    sudo iptables -t nat -L NTPD_RS_INTERCEPT -n # "No chain/target/match by that name"

[firewalla-nts-top](https://github.com/upmcplanetracker/firewalla-nts-top) works with this script and the ntpd-rs one from v1.4.0. It notices the switch by itself, so there is nothing to change in it. Save or discard unsaved changes there before you switch.

* * *

## Configuration (`statime.env`)

All editable settings live in **`/home/pi/.firewalla/config/statime.env`**, not in the script itself. You never need to open `install_and_enforce_statime.sh` to change servers.

The file is read in a separate shell and only the `STATIME_*` settings below are taken from it, so nothing else in it can change how the script runs. It must only assign variables: a file that fails to load (a syntax error, a failing command, an `exit`) stops the run with the error in the log. Pinned IPv4 addresses must be written without leading zeros (`1.2.3.10`, not `1.2.3.010`): Linux ignores such a line in `/etc/hosts`, which would silently turn the pin into a DNS lookup.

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

    STATIME_INTERCEPT_EXEMPT=(
    )
    STATIME_VERIFY_RESOLVER="1.1.1.1"
    STATIME_IPV6_ULA_PREFIX="auto"

    STATIME_VERSION=""
    STATIME_DEB_URL=""
    STATIME_DEB_SHA256=""

*   Each server entry is `hostname:ip`. The hostname becomes the NTS source address in `statime.toml`; the IP is pinned in `/etc/hosts` (see [Hosts File Fix](#hosts-file-fix)) so the handshake doesn't depend on local DNS being ready this early in boot.
*   A server entry can also be just `hostname`, with no IP. It is then **not** pinned and is resolved through normal DNS -- use this for names that hand out a different nearby server on each lookup (geo-DNS), such as `0.ke.sectime.org`, where pinning one address would defeat the point.
*   `STATIME_NTS_POOLS` lists NTS pools -- see [NTS Pools](#nts-pools-experimental) below. It's optional and empty by default.
*   Add, remove, or edit entries as needed -- at least one server **or** pool is required, or the script exits with an error. Malformed entries are rejected, including pinned IPs that aren't valid IPv4/IPv6 addresses (e.g. `999.1.1.1`) and a hostname or pool listed twice.
*   `STATIME_OBSERVATION_PATH` sets the socket `statime status` reads (defaults to `/run/statime/observe`). Keep it under `/run/statime/`, which systemd creates for the daemon.
*   `STATIME_VERIFY_RESOLVER` is the DNS server `--verify-sources` asks for each hostname's current address (default `1.1.1.1`).
*   `STATIME_VERSION` empty (the default) means the Statime release this version of the script was tested with, so [updating the script](#what-about-updates--boot-persistence) also updates Statime. Or name an official 2.x release to stay on it, e.g. `"2.0.0-beta.20261224"`. `STATIME_DEB_URL` overrides it with your own `https://` `.deb`; `STATIME_DEB_SHA256` pins the exact package hash (needed to verify a custom URL; for official releases set `STATIME_VERSION` with it). The file lists the 2.0.0-beta.20261224 hashes for reference.
*   `STATIME_RELEASE_BASE_URL` is where official releases come from. Change it only if upstream moves them.
*   Keep this file owned by `root:root` and not group/world-writable (`chmod 644` or `600`), since it's sourced directly into a root-running script. The script refuses to run otherwise. If the path is a symlink, these checks apply to the file it points to.
*   Save it with Unix (LF) line endings. A file edited on Windows (CRLF) is refused with the `sed` command that fixes it.

After changing the server or pool lists or the observation path, apply it with:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --update-config

This regenerates the `/etc/hosts` pin block, `/etc/statime/statime.toml` and the intercept rules from the file, and restarts `statime` only if something changed -- it does **not** touch the installed package, so it's safe to run as often as you like.

Package settings (`STATIME_VERSION`, `STATIME_DEB_URL`, `STATIME_DEB_SHA256`) are applied by a normal run instead:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh

### Letting NTS clients use NTS (`STATIME_INTERCEPT_EXEMPT`)

Many current systems (for example Ubuntu 25.10 and later with chrony or ntpd-rs using NTS) talk NTS to public servers by default. Behind the intercept their NTS packets are redirected to the Firewalla, which can't validate another server's cookies, so it refuses them (`NTS NAK` in `statime server list`) and those sources stay unusable while the device is on your LAN. The device still keeps time from any plain source it has, so this is mostly cosmetic, but you can fix it per device:

    STATIME_INTERCEPT_EXEMPT=(
      "aa:bb:cc:dd:ee:ff"
      "192.168.1.50"
    )

| Entry | Use for |
|-------|---------|
| `aa:bb:cc:dd:ee:ff` | A MAC address. Best choice, especially for IPv6, because phones and laptops rotate their IPv6 privacy addresses. Applied to both IPv4 and IPv6. |
| `192.168.1.50` or `192.168.1.48/28` | An IPv4 address or range. |
| `fd12:3456:789a::5` or `2001:db8:1::/64` | An IPv6 address or range. |

Then run `--update-config`. Exempted devices' NTP traffic skips the redirect and goes to whichever server they chose (their NTS key exchange on TCP 4460 is never intercepted). Everything else stays intercepted. Notes:

*   Find a device's MAC with `ip neigh` on the Firewalla, or the Firewalla app. To see who is sending NTS traffic: `sudo tcpdump -ni br0 'udp dst port 123'` (packets of 200+ bytes are NTS; plain NTP is 48).
*   MAC entries need the iptables `mac` match. If the Firewalla's kernel lacks it, the script logs a warning and ignores MAC entries (use IP addresses instead).
*   A MAC entry only works for devices on the same network segment as the Firewalla. A device behind another router (or a mesh system in router mode) reaches the Firewalla with that router's MAC: exempt it by IP address, or put the mesh in access-point/bridge mode.
*   Keep the Firewalla app's own **NTP Intercept** slider off. Firewalla's built-in intercept runs before this script's rules, so with it on, exempted devices are still redirected.
*   An entry ending in `/0` exempts everyone of that address family; the script accepts it but logs a warning that the intercept is effectively off.
*   An exempted device is no longer forced onto your Firewalla's time: it will use whatever its own configuration says, including servers you may have wanted blocked.
*   The rules are saved with the rest of the intercept, so they follow statime stopping and starting like the redirect itself.

### NTS Pools (experimental)

An NTS pool is a single entry that gives Statime several NTS servers, the way `pool.ntp.org` does for plain NTP. [sectime.org](https://sectime.org/) (run by the Trifecta Tech Foundation, the Statime developers) is an experimental NTS pool; read its [terms](https://sectime.org/terms) before using it. Each entry is `address[:count[:srv|nosrv]]`:

    STATIME_NTS_POOLS=(
      "srv.sectime.org.:4"
    )

| Field | Meaning |
|-------|---------|
| `address` | The pool name. A trailing `.` is allowed and recommended for SRV pools: it's fully qualified, so the resolver never appends a local search domain. |
| `count` | How many servers to use from the pool, 1-16 (default `4`). Each counts as its own time source. |
| `srv` (default) | Find servers through DNS SRV records at `_ntske._tcp.<address>`. The pool name itself needs no A/AAAA record -- `srv.sectime.org` not resolving is expected. |
| `nosrv` | Connect to `<address>` itself as a pool key-exchange server instead. |

That entry becomes:

    [[source]]
    type = "ntp-pool"
    nts = true
    enable-srv-resolution = true
    address = "srv.sectime.org."
    count = 4

Things to know:

*   **DNSSEC is required.** statime only accepts the SRV answer if it validates with DNSSEC, and it asks the resolver in the Firewalla's own `/etc/resolv.conf`. If that resolver strips DNSSEC signatures, the pool silently finds no servers. `--verify-sources` checks exactly this (see below).
*   Pool members are discovered at run time, so they are **never** pinned in `/etc/hosts`; pools depend on the Firewalla's DNS working. Keep a few pinned `STATIME_NTS_SERVERS` alongside a pool so time sync doesn't hinge on DNS.
*   `--verify-sources --fix` never edits pool entries; fix them by hand.

> **Upgrading from version 0.0.x of this script?** Your `statime.env` still names the alpha it was written for (`STATIME_VERSION="2.0.0-alpha.20261204"`), and the script keeps that version, with a note in the log. Set `STATIME_VERSION=""` and run the script to get the beta. Settings your file doesn't have (`STATIME_INTERCEPT_EXEMPT`, `STATIME_IPV6_ULA_PREFIX`) are off until you add them; `--print-default-env` shows them with their explanations. The old download address (the ntpd-rs repository) still works.

* * *

## Checking Your NTS Servers (`--verify-sources`)

Public NTS servers move and disappear. To check the servers and pools in your env file:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --verify-sources

For each `hostname:ip` server entry the script:

1.  looks up the hostname's current addresses by asking `STATIME_VERIFY_RESOLVER` directly (the Firewalla's own DNS would just return the `/etc/hosts` pins), and
2.  tests a real NTS key exchange on the pinned IP, port 4460: the TLS certificate must be valid **for that hostname**, and the server must agree to NTS-KE (`ntske/1`). An open port, a plain TLS server, or the wrong host doesn't pass. A ping wouldn't tell you any of this, since many NTS servers block ICMP.

Each server is reported as:

| Result | Meaning |
|--------|---------|
| `OK` | The pinned IP passes. If DNS no longer lists it, the current addresses are shown as a note. Nothing needs changing yet; see [`--refresh`](#refreshing-ips-that-still-work). |
| `STALE` | The pinned IP fails, but one of the hostname's current addresses passes. The fix replaces the IP. |
| `DEAD` | Neither the pinned IP nor any current address passes (or the name no longer resolves). The fix comments the line out. |

Unpinned `hostname` entries are tested on the addresses DNS currently returns: `OK` if any of them passes, otherwise `DEAD`.

Network hiccups are not mistaken for dead servers: a key exchange that gets no answer at all is tried a second time, and if `STATIME_VERIFY_RESOLVER` doesn't answer (or a single lookup times out or comes back as `SERVFAIL` or `REFUSED`), names aren't judged -- unpinned servers and pools are reported as `SKIP` instead of `DEAD`, and a pinned server is never reported as "name does not resolve" on the strength of a lookup that got no usable reply. A certificate that is expired or not valid yet only counts against a server while statime reports a synchronized clock; otherwise the Firewalla's own clock may be what is wrong, and the server is a `SKIP`. `--fix` never changes a skipped entry.

For each pool the script:

1.  looks up the `_ntske._tcp.<pool>` SRV records via `STATIME_VERIFY_RESOLVER`,
2.  asks the Firewalla's **own** resolver (the first `nameserver` in `/etc/resolv.conf`, which is what statime uses) for the same records with DNSSEC, and checks that they come back signed (with an `RRSIG`), and
3.  tests an NTS key exchange on up to 4 of the SRV targets, using each target's own name for the certificate check.

A pool is `OK` only if at least one target passes **and** the local answer is signed; otherwise it is reported as `FAIL` with the reason. `nosrv` pools are tested like an unpinned server. Pools are never changed by `--fix`.

Example:

    Checking 6 NTS servers and 1 NTS pool (DNS via 1.1.1.1, NTS-KE on port 4460)...
      OK     time.cloudflare.com 162.159.200.1
      STALE  ohio.time.system76.com 3.134.129.152 -> 3.134.200.200 (pinned IP: no response on 4460)
      DEAD   time.example.net 203.0.113.7 (TLS answers on 4460 but it is not NTS-KE)
      OK     pool srv.sectime.org (SRV _ntske._tcp.srv.sectime.org): 12 SRV targets, 4 of 4 tested answer NTS-KE, DNSSEC-signed via 127.0.0.1
    2 of 7 sources need attention; 6 usable.
    Nothing changed. Run with --verify-sources --fix to apply the server fixes.

On its own, `--verify-sources` changes nothing and exits with code `3` if anything needs attention (`0` if all are OK), so you can also use it from a script.

To apply the fixes:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --verify-sources --fix

This saves a backup next to the file (`statime.env.bak-YYYYMMDD-HHMMSS`; only the newest 7 are kept, see `ENV_BACKUP_KEEP` at the top of the script), replaces stale IPs, and comments out dead servers with a dated reason (for example `# "time.example.net:203.0.113.7"  # disabled 2026-12-05 by --verify-sources: TLS answers on 4460 but it is not NTS-KE`). To bring a server back, remove the `# ` in front of its line. The new list is then applied like `--update-config`.

#### Refreshing IPs that still work

`--fix` leaves a pinned IP alone as long as it works. When DNS no longer lists it, the operator has probably moved the server, and the old address may stop one day. To pin the current address now:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --verify-sources --refresh

This does everything `--fix` does and also replaces such IPs, which show up as `MOVED`. The new IP is one that DNS lists, of the same kind (IPv4 or IPv6), and that passes the NTS check. If none does, the old one stays and the line says why, for example `no response on 4460`. The plain check doesn't test the new addresses, so it goes on listing such a server; you can leave it as it is until it fails. Some operators rotate which addresses DNS returns, so the same server can come up again another day. That does no harm, but each change restarts statime.

Only entries inside `STATIME_NTS_SERVERS=( ... )` are edited; pools, comments and everything else in the file stay exactly as they were. If a dead server shares its line with other entries (for example a one-line `STATIME_NTS_SERVERS=("a:1.2.3.4" "b:5.6.7.8")`), only that entry is cut out and recorded in a comment at the end of the line, so the other servers keep working. Before the file is replaced, the edited copy is loaded the same way the script loads it and must list exactly the expected servers and pools; if it doesn't (an unusual layout, such as entries built from variables), the file is not touched and the script tells you to make the change by hand. The new file replaces the old one in a single step, so an interrupted `--fix` can't leave a half-written env file.

`--fix` exits with code `3` if any fix couldn't be applied (an entry it couldn't find) or a pool still fails, and `0` once everything it found has been fixed.

If **every** server and pool fails, `--fix` refuses to change anything: that almost always means the Firewalla's internet or DNS is down, not that all the servers died at once.

The check never runs at boot and never rewrites the file on its own; manual install runs only print warnings, and the [scheduled check](#a-monthly-check-with-an-alert) only sends an alert. The check itself doesn't block other runs of the script (it only reads); `--fix` waits for any other run to finish before it changes anything.

### A monthly check with an alert

statime keeps going as long as three servers agree, so you don't notice when one after another disappears. This checks them on the 3rd of every month at 05:23 and tells you:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --install-cron

Alerts go to an [ntfy](https://ntfy.sh/) topic or a webhook. If you already use alerts in [firewalla-huge-blocklists](https://github.com/upmcplanetracker/firewalla-huge-blocklists), or in the ntpd-rs script, its `blocklists-notify.conf` or `ntpd-rs-notify.conf` is used and there is nothing to set up. Otherwise create `/home/pi/.firewalla/config/statime-notify.conf` (`chmod 600`, an ntfy topic works like a password):

    NOTIFY_URL=https://ntfy.sh/your-topic

`NOTIFY_KIND=webhook` sends JSON instead, and `NOTIFY_TOKEN` is sent as `Authorization: Bearer ...`. With several Firewallas, `NOTIFY_NAME=Office` puts a name in the title (up to 32 letters, digits, spaces and `. _ ' ( ) -`): `Firewalla (Office): ...`. Try it with `--test-notify`.

*   A server that fails is tested again 30 minutes later. Only what fails both times is reported (`STALE`, `DEAD` or a pool that `FAIL`s), as well as a check that could not run at all.
*   It changes nothing. Fix it yourself with `--verify-sources --fix`.
*   Another time: `--install-cron "23 5 * * 1"` (every Monday; minute, hour, day, month, weekday, in numbers). `--remove-cron` turns it off, and so does `--rollback`.
*   The entry is in `/home/pi/.firewalla/config/user_crontab`, which survives reboots and Firewalla updates. Your other entries there stay as they are.
*   `--verify-sources --notify` runs the same check now.

* * *

## How to Verify

### 1\. Check Time Sources & Status

Run:

    sudo statime status
    sudo statime source list

Example output from a healthy system (addresses and numbers made up):

    Synchronization status:
    Offset:         +132.166us±2.938ms
    Delay:           6.730ms
    NTP Stratum:     2

    Sources:                                                        age of
                                                                 last mea-     poll
    used id    name                            offset      delay  surement interval
    ===============================================================================
         1     time.cloudflare.com:4460 (NTP (with NTS))
     X   1/0   162.159.200.1:123             +220.946us    6.667ms    34.9s     1.1m
    -------------------------------------------------------------------------------
         2     ntppool1.time.nl:4460 (NTP (with NTS))
     X   2/1   94.198.159.15:123               -1.071ms   82.597ms    34.0s     1.1m
    -------------------------------------------------------------------------------

Look for:

*   **NTP Stratum** below 16 -- the clock is synchronized. 16 is normal for the first 3 to 4 minutes after a start.
*   **(NTP (with NTS))** and an address under each server -- the NTS key exchange worked. A server without a line under it has not been reached yet.
*   An **X** under `used` -- Statime is using this server for the time right now.
*   **age of last measurement** not much higher than **poll interval** -- the server is answering.

### 2\. Verify NTS Encryption

The script only ever configures NTS sources, and Statime doesn't fall back to plain NTP for them. So every server that has an address in `statime source list` is using NTS.

You can also check the journal:

    sudo journalctl -u statime --no-pager | tail -40

Warnings like `error while attempting key exchange` mean a handshake failed; the daemon keeps trying.

### 3\. Validate Configuration

    sudo statime validate

If the syntax is correct, you'll see `Config looks good`.

### 4\. Confirm Firewall Rules

    sudo iptables -t nat -L STATIME_INTERCEPT -v -n
    sudo ip6tables -t nat -L STATIME_INTERCEPT -v -n

You should see a `REDIRECT` (IPv4) or `DNAT` (IPv6) rule for UDP port 123 on each LAN interface, with packet counters increasing as clients sync.

* * *

## Understanding Statime's Output

### `statime status`: your clock

*   **Offset** -- the estimated difference between your clock and the time sources, and how sure Statime is of it (`±`).
*   **Delay** -- network delay to the most precise source. A few tens of milliseconds is typical for an internet connection.
*   **NTP Stratum** -- distance from a reference clock (atomic clock, GPS). Stratum 2 means your Firewalla syncs from stratum-1 servers, which is perfect for a home router. 16 means "not synchronized".

`statime status --json` prints the same for scripts.

### `statime source list`: the servers you sync from

| Column | Meaning |
|--------|---------|
| **used** | `X` if Statime uses this server right now. It leaves out servers that disagree with the others or are too uncertain. |
| **offset** | Difference between your clock and the server's. |
| **delay** | Network delay to that server. |
| **age of last measurement** | When the server last answered. |
| **poll interval** | How often it is asked. Statime adapts this between 64 seconds and a bit over an hour. |

A pool shows how many of its servers are connected, e.g. `(NTP pool (with NTS) 4/4)`.

### `sudo statime server list`: the time service for your LAN

*   **Received / Accepted** -- NTP requests received and answered. They should be about equal.
*   **Ignored / Denied / Rate limited** -- requests dropped. Zero is healthy.
*   **NTS NAK** -- NTS requests this server refused. Normally 0; a count that keeps growing means a LAN device is using NTS and its packets are being intercepted (see [Letting NTS clients use NTS](#letting-nts-clients-use-nts-statime_intercept_exempt)).
*   **NTS Received / Accepted** -- stay 0 in an intercept-only setup.

* * *

## Troubleshooting FAQ

### Q: The run says `Switch-over postponed`.

The statime package couldn't be downloaded, verified or installed, or it didn't accept the configuration, so ntpd-rs was left as it was. The reason is just above that line in `/log/statime-installer.log`. The next boot (or a manual run) tries again.

### Q: The log says a Statime release "does not accept the configuration this script writes".

That release changed its configuration format. Nothing was installed; what was running still is. Look for a newer version of this script (`--self-update`), or set `STATIME_VERSION` back to the version you had. Please open an issue with the output.

### Q: One of my servers has no `X` in `statime source list`, or no address under it. What does that mean?

Without an address, the NTS key exchange hasn't succeeded: the server is unreachable or has stopped speaking NTS. Without an `X`, Statime hears from it but doesn't use it, because it disagrees with the others or is too uncertain. Neither matters while enough other servers are used. If it lasts, run `--verify-sources` to see whether the server has moved.

### Q: No server is used. What's wrong?

In the first few minutes after a start, nothing. After that, it usually means statime cannot resolve hostnames (DNS blocked) or cannot reach the internet on TCP 4460 (NTS key exchange) or UDP 123 (NTP). Steps:

1.  Check that statime is running: `sudo systemctl status statime`
2.  Look at the daemon log: `sudo journalctl -u statime --no-pager | tail -40`
3.  Ensure the script added correct IPs to `/etc/hosts`: `sed -n '/# BEGIN STATIME HOSTS/,/# END STATIME HOSTS/p' /etc/hosts`
4.  Look at the installer log: `tail -50 /log/statime-installer.log`
5.  Verify WAN outbound rules -- temporarily disable any NTP-related app rules to test.

### Q: I changed the server list, but the new servers don't work.

*   Did you edit `/home/pi/.firewalla/config/statime.env` (not the script)? That's the only place the server list lives -- see [Configuration](#configuration-statimeenv).
*   Did you use the `hostname:ip` (or `hostname`) format for each server entry, and `address[:count[:srv|nosrv]]` for pools?
*   After editing, apply the change: `sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --update-config`
*   Run `--verify-sources` to check that each server answers NTS on its pinned IP (see [Checking Your NTS Servers](#checking-your-nts-servers---verify-sources)).
*   Verify the server actually supports NTS. Check the community list at [https://github.com/jauderho/nts-servers](https://github.com/jauderho/nts-servers).

### Q: The script says statime failed health checks and it stopped restarting it.

After three consecutive failed health checks (not running, or stuck at stratum 16 for more than 15 minutes), the script logs `CRITICAL` and stops restarting statime, so it doesn't loop. If statime isn't running at that point, the intercept is turned off until it is (see [Updates & Boot Persistence](#what-about-updates--boot-persistence)). Investigate with `sudo journalctl -u statime`, fix the cause, then delete `/var/lib/statime-installer/restart_counter`. (An unreadable or empty counter file counts as 0.)

### Q: `NTS NAK` keeps growing in the server statistics.

A device on your LAN is sending NTS-protected NTP (typically chrony or ntpd-rs with NTS sources, the default on recent Ubuntu) and the intercept redirects it to this Firewalla, which refuses it. The device is not harmed: it uses its other sources. Find it with `sudo tcpdump -ni br0 'udp dst port 123'` (NTS packets are 200+ bytes, plain NTP is 48), then either switch it to plain NTP or [exempt it from the intercept](#letting-nts-clients-use-nts-statime_intercept_exempt).

### Q: The log says statime "failed to start on the new configuration".

A new `statime.toml` passed `statime validate` but statime wouldn't start with it (for example, it couldn't bind one of the listen addresses). The script puts the previous `statime.toml` back and restarts statime on it, so time sync keeps running, and leaves the intercept rules as they were (if statime won't run on the previous one either, the intercept is turned off). Check `sudo journalctl -u statime` for the reason; the next run tries the new configuration again.

### Q: The log warns that `/etc/hosts` has an unmatched marker.

The `# BEGIN STATIME HOSTS` / `# END STATIME HOSTS` lines no longer form a pair (one was deleted or duplicated by hand). The script then leaves `/etc/hosts` alone rather than guess which lines belong to the block. Remove the stray marker line (and any old pins after it) with `sudo nano /etc/hosts`, then run `--update-config`. Firewalla also restores `/etc/hosts` at reboot.

### Q: The "NTP Intercept" slider in the Firewalla app shows OFF, but clients still can't use their own NTP servers.

That's expected. The script enforces interception independently via its own `iptables`/`ip6tables` rules every time it runs. The app slider only controls Firewalla's built-in intercept, not these rules. To turn interception off for good, use [Rollback](#rollback-emergency-revert) or [uninstall](#uninstall--revert-to-stock).

### Q: How can I temporarily disable interception for testing?

    sudo iptables -t nat -F STATIME_INTERCEPT
    sudo ip6tables -t nat -F STATIME_INTERCEPT

This empties only this script's chain. **Do not** flush the whole `PREROUTING` chain (`iptables -t nat -F PREROUTING`): Firewalla hooks its own NAT rules there, and flushing it can break port forwards and other Firewalla features until its services restart.

The rules come back on the next run of the script (reboot, Firewalla service restart, or `--update-config`).

* * *

## What About Updates & Boot Persistence?

The script lives in **/home/pi/.firewalla/config/post_main.d/**, Firewalla's native hook directory. Firewalla runs every `*.sh` file there at boot and again whenever its services restart or reload (for example after a Firewalla software update). This is more robust than cron or custom systemd services because:

*   It runs **after** Firewalla's main services are up.
*   It re-runs automatically when Firewalla reloads its stack, which can rebuild firewall rules.
*   It is **native to Firewalla** -- no custom boot units to maintain.
*   It **self-heals** on every invocation: re-applies the intercept rules, checks daemon health, and restarts statime if needed.

The script does **not** run on a timer, apart from the [monthly check](#a-monthly-check-with-an-alert) if you turn it on. Between runs, the systemd override (`Restart=on-failure`) restarts statime if it crashes.

LAN NTP is only redirected while statime is actually running. The same override empties the intercept chain whenever statime stops (a crash included) and reloads it from `/var/lib/statime-installer/intercept.v4` / `intercept.v6` (saved by the last run) when it starts again. A run that ends with statime not running -- it won't start, the restart limit was reached, an upgrade failed halfway -- turns the intercept off and exits with an error, so LAN clients fall back to their own time servers instead of being sent to a dead daemon. On a fresh install that fails this way, `systemd-timesyncd` is started again so the Firewalla keeps its own time.

Firewalla can start the script several times in a row (for example during an update). Runs take turns: a run waits up to 15 minutes for the previous one to finish, then gives up and logs an error. A manual run stops blocking the others once the system changes are done, before it checks your servers and waits for sync. If `--rollback` disables the script while another run is waiting its turn, that run exits without changing anything.

To update this script itself:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --self-update
    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh

The first command replaces it with the newest [release](https://github.com/upmcplanetracker/statime-for-firewalla/releases), if there is one (pre-releases count, as there are no others while Statime itself is a beta): the download has to match GitHub's checksum for that release, be valid bash and carry the right version. The old version stays next to it as `install_and_enforce_statime.sh.previous`. The second one applies it. Nothing updates by itself. (Versions before 0.1.0 don't have `--self-update`; use the commands under [Installation](#installation).)

With `STATIME_VERSION=""`, that second run also moves Statime to the release the new script was tested with.

### When Statime 2.0 is released

The stable release is meant to drop in through this script, with your `statime.env` as it is. Either

*   update the script as above, once it has a version tested with Statime 2.0, or
*   don't wait for that: set `STATIME_VERSION="2.0.0"` in `statime.env` and run the script. If 2.0.0 doesn't accept the configuration this version writes, it says so and keeps the beta running.

* * *

## Technical Details & Caveats

### Interrupted Runs & Safe Writes

Firewalla runs the script at boot and whenever its services restart, so a run can be cut off by a reboot, a power loss or a full disk. The script is written so that this never loses data or leaves time sync broken:

*   Every file it writes (`/etc/hosts`, `statime.toml`, the systemd override, `statime.env` during `--fix`, its own state files) is written to a temporary file next to it and then renamed into place, so it is either the old version or the new one, never half-written.
*   Before it changes a file statime reads, it records that a restart is pending (`/var/lib/statime-installer/restart_pending`). If the run dies before restarting statime, the next run sees the marker and restarts it, instead of finding the files "unchanged" and leaving statime on the old configuration. The same goes for a systemd override that was written but never reloaded.
*   If statime won't start on a new configuration, the previous `statime.toml` is put back. When the run has no copy of its own (an earlier run wrote the file and died before the restart), the last configuration statime started on is used (`/var/lib/statime-installer/statime.toml.last-good`).
*   The intercept chain is replaced in one `iptables-restore --noflush` transaction, so it is never half-built. All `iptables` calls wait (up to 30 s) for the firewall lock that Firewalla holds while it rebuilds its own rules, instead of failing straight away.
*   Env file backups get their name only once the copy is complete, and the backup just made is never the one rotation deletes, even if the clock is still behind at boot.
*   The env file must not change while it is being read (the script retries, then stops), and the hash recorded as "applied" is that of the version it read. An edit you save during an apply shows up as pending in `--status`.
*   What a killed run left behind (the download directory in `/log`, temp files in `~/.firewalla/config`) is removed by the next run.
*   `statime` calls and downloads have time limits, and those limits include retries, so a hung daemon or a stalled download can't keep a run (and the runs queued behind it) waiting forever.
*   If no LAN interface has an IPv4 address yet (a boot where the network is still coming up), the script waits for up to a minute instead of giving up until the next run.
*   The installer log (`/log/statime-installer.log`) is moved to `statime-installer.log.1` once it passes 1 MB, so it can't fill Firewalla's `/log` partition. Log times include the UTC offset, since statime may step the clock during a run.

### Package Changes (`apt-get.sh`)

Every package change goes through Firewalla's own `/home/pi/firewalla/scripts/apt-get.sh` (its output is in `/home/pi/logs/apt-get.log`), never plain `apt-get` or `dpkg`. What the script relies on:

*   `apt-get.sh` runs `apt-get update` (capped at 60 s) before every call unless given `-nu`, and stops without installing if that fails. The first install attempt keeps the update; the retries skip it, since a local `.deb` doesn't need fresh package lists, so a boot without WAN yet or one broken repository doesn't block the install.
*   It kills each `apt-get` after 60 s, so the script waits at most 30 s for the dpkg lock and apt fails cleanly instead of being killed mid-install.
*   On boxes whose root filesystem is a RAM overlay, it repeats the install inside `overlayroot-chroot` so the package is still there after a reboot. That chroot sees `/log` but not `/tmp`, so the package is downloaded to `/log/statime-installer.*` (removed at the end of the run). If `apt-get.sh` still fails while the new version is running, the script logs a warning and doesn't record the install, so the next run installs it again.
*   It passes its arguments to `apt-get` unquoted, so the downloaded file always gets the fixed name `statime.deb`.

### Competing Services Neutralization

Once statime is installed **and running**, the script stops and masks `ntpd-rs`, `chrony`, `ntp`, `ntpdate`, `ntpsec` and `systemd-timesyncd`, then purges whichever of `chrony`, `ntp`, `ntpdate` and `ntpsec` are actually installed, in a single `apt-get.sh` call (leftover config files are left alone). It first asks apt, through `apt-get.sh` (a dry run, `-s`), what that purge would remove; if it would also remove any other package (something that depends on one of them), the purge is skipped with a warning naming those packages. Masking is what keeps these services off; the purge is cleanup, so if a package won't purge the script just logs a warning. A purge that was skipped or failed is remembered (`/var/lib/statime-installer/purge-skipped`) and not retried -- along with the `apt-get update` that `apt-get.sh` runs first -- until those packages' versions change. It also places an apt preferences pin (`/etc/apt/preferences.d/statime-block-ntp`) to block those packages from being reinstalled by future updates. `systemd-timesyncd` is only masked, never purged, so [Rollback](#rollback-emergency-revert) can restore it without network access.

### Sandbox

statime answers packets from your whole LAN and from servers on the internet. The packaged service already runs as an unprivileged user; the script adds a second drop-in, `10-sandbox.conf`, so that a flaw in statime would give an intruder a process that can set the clock and use port 123, but not gain privileges, write to `/usr`, `/boot` or `/etc`, see `/home` or other processes, load kernel modules or open raw sockets. The settings follow the hardened unit in the [Statime repository](https://github.com/trifectatechfoundation/statime/blob/main/docs/examples/conf/statime.strict.service), which the package doesn't use.

*   Look at it with `systemd-analyze security statime`.
*   To change a setting, put it in your own drop-in, e.g. `/etc/systemd/system/statime.service.d/local.conf`; it is read later and wins. (`/etc` is reset at reboot on a Firewalla, so write it from a script in `post_main.d`.)
*   If statime doesn't start with the sandbox on your box but does without, the script removes it, logs a warning and doesn't try the same one again (`/var/lib/statime-installer/sandbox-skipped`).

### Hosts File Fix

Firewalla's sandbox may block statime (which runs as the unprivileged `statime` user) from accessing local DNS early in boot. To bypass this, the script inserts a marked block in `/etc/hosts`, generated from the `hostname:ip` server entries in `/home/pi/.firewalla/config/statime.env` (unpinned `hostname` entries and pools are left out):

    # BEGIN STATIME HOSTS
    162.159.200.1    time.cloudflare.com
    94.198.159.15    ntppool1.time.nl
    3.134.129.152    ohio.time.system76.com
    85.163.168.227   time.cincura.net
    62.235.216.66    nts.teambelgium.net
    18.228.202.30    brazil.time.system76.com
    # END STATIME HOSTS

Only the lines between the markers are ever replaced. If the markers don't form a clean pair (a `BEGIN` without an `END`, or the other way round), the script leaves the file alone and logs a warning rather than guess where the block ends -- see the [FAQ](#q-the-log-warns-that-etchosts-has-an-unmatched-marker).

Note that `/etc/hosts` is system-wide: if the Firewalla's DNS service reads it, LAN clients looking up these names may also get the pinned addresses.

### IPv6

If a LAN interface has an IPv6 ULA (`fc00::/7`) or global address, statime listens on it and `ip6tables` DNATs that interface's NTP traffic to it. A ULA is preferred because it doesn't change when your ISP's delegated prefix does. If only a global address exists and the prefix changes, IPv6 NTP from that interface goes nowhere until the script runs again (boot or a Firewalla service restart).

To avoid that, the script can give the LAN interface a fixed address of its own, set with `STATIME_IPV6_ULA_PREFIX` in the env file:

| Value | Meaning |
|-------|---------|
| `"auto"` (default in the shipped file) | For LAN interfaces without a private (`fc`/`fd`) IPv6 address of their own, where IPv6 isn't disabled. A random ULA /48 is generated once, the first time an interface has an ISP (global) IPv6 address, and kept in `/home/pi/.firewalla/config/statime-ipv6-ula-prefix`. After that the address is added even while the ISP address is missing (for example at boot, before the ISP has delegated the prefix), so the IPv6 intercept is in place from the start. |
| `"off"` | Add nothing; use the interface's own IPv6 address, as before this option existed. Also what an env file without the variable does. |
| `"fd12:3456:789a"` | Your own ULA /48 (three groups starting with `fd`), used on every LAN interface. |

The script adds `<prefix>:1::123/128`, `<prefix>:2::123/128`, ... (in the order it found the interfaces) and uses those as the IPv6 targets. The addresses carry no route and are not advertised: clients never see them, the DNAT just has a target that never changes. They are re-added on every run, removed when an interface no longer needs one, and removed by `--rollback`.

**If it seems to cause trouble, turn it off:** set `STATIME_IPV6_ULA_PREFIX="off"` in `/home/pi/.firewalla/config/statime.env` and run `sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --update-config`. The added addresses are removed and IPv6 NTP is redirected to the interface's own address again. To see what it added: `ip -6 addr show | grep '::123/128'`. Interfaces without such an address get no IPv6 rule, so IPv6 NTP from them goes out unintercepted rather than being dropped.

### Why 6 Servers?

The NTP community often recommends at least **four to five** NTS servers for robust time keeping. However, many public NTS servers are run by individuals or small groups and can be less reliable than traditional NTP servers. After testing, we found **six** servers that were consistently reachable and delivered correct time (as of December 2026; `time.web-clock.ca` was dropped because its port 4460 no longer speaks NTS-KE). We included all six in the default configuration, but you are free to trim the list to five (or even fewer) by editing `/home/pi/.firewalla/config/statime.env` and running `--update-config`. Keep at least **four**: statime only sets the clock while three sources agree, so with exactly three, one that is down stops synchronization. With fewer than three configured (a pool counts as its count) Statime lowers that requirement (`minimum-agreeing-sources`) to the number you have, and the script prints a warning: a single server with the wrong time is then believed. The chosen servers are:

*   **Cloudflare** -- Global anycast, highly reliable.
*   **TimeNL** -- Run by SIDN Labs (the operator of the `.nl` domain), stable European time.
*   **System76** (Ohio & Brazil) -- US and South American redundancy.
*   **Cincura.net, TeamBelgium** -- Community-maintained, geographically diverse.

**Limitation:** If any of these IPs change, `--verify-sources` reports them as `STALE`, and `--verify-sources --fix` updates them for you (see [Checking Your NTS Servers](#checking-your-nts-servers---verify-sources)).

### Auto Detection of Interfaces & IPs

The script automatically discovers your LAN bridges (or, if there are none, physical interfaces -- skipping any that holds a default route in any routing table, so a WAN is never served or intercepted) and their IPv4 and IPv6 addresses, and writes corresponding `[[server]]` stanzas into `statime.toml`. No manual subnet configuration is needed.

### Customizing Your Time Servers

To add or remove servers or pools, edit **`/home/pi/.firewalla/config/statime.env`** (see [Configuration](#configuration-statimeenv) above) -- not the script -- then run:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --update-config

This regenerates the `/etc/hosts` block, `statime.toml` and the intercept rules from `/home/pi/.firewalla/config/statime.env` and restarts statime in seconds if anything changed. It does not re-download or reinstall the `statime` package.

* * *

## Machine Interface (`--status`, `--validate`, `--install-env`)

For tools that manage the box over SSH. The output has the same shape as that of the ntpd-rs script, so that [firewalla-nts-top](https://github.com/upmcplanetracker/firewalla-nts-top) (v1.4.0 or newer) works with both. Output is JSON on stdout; log lines stay on stderr. You don't need any of this for normal use.

| Command | What it does |
|---------|--------------|
| `sudo SCRIPT --status --json` | Prints the state of the setup: package and service, the env file (path, sha256, whether it loads, errors and the parsed settings), whether the live env file is the one last applied, the intercept chains with their packet counts, the hosts block and any competing time service that is running. Changes nothing, takes no lock, writes no log line. |
| `sudo SCRIPT --validate --env FILE --json` | Runs the normal env-file checks on a copy of `FILE` and prints `{"ok": ..., "errors": [...], "warnings": [...], "config": {...}}`. `FILE` must be an absolute path to a regular file (not a symlink) of at most 256 KiB. Changes nothing. |
| `sudo SCRIPT --install-env FILE --expect-sha SHA [--apply]` | Validates `FILE`, then replaces `statime.env` with it only if the live file still has the sha256 `SHA` (`none` if there is no live file). A backup `statime.env.bak-YYYYMMDD-HHMMSS` is kept next to it, as with `--verify-sources --fix` (newest 7 kept). With `--apply` it then applies the file like `--update-config`. Prints `{"installed": true, "changed": ..., "backup": ...}` before the apply starts. |
| `--lock-wait SECONDS` | With any mode that changes something (`--verify-sources` only together with `--fix` or `--refresh`): wait at most this long (0-3600, `0` = not at all) for another run of the script instead of the default 15 minutes. |

`--status` and `--validate` exit 0 whenever they printed the JSON; read `ok` and `errors` in it. The `api` field is `1` and only changes when a JSON shape changes incompatibly. New keys are only added: `daemon.kind` is `"statime"`, `script_version` is the version of the script (also `--version`), `features` lists optional extras (`lock-wait`, `last-install`, `protect-output`, `self-update`), `env.legacy` is always `false`, and `last_install` is the saved outcome of the last `--install-env` (or `null`).

`--install-env` writes its outcome to `/var/lib/statime-installer/last-install.json` however it ends -- refused (also when it gave up waiting for another run), installed, or installed with a failed apply -- with `installed`, `changed`, `backup`, `apply`, `rc` and the live file's `env_sha256`. A tool that lost its connection can read it back through `--status`.

Runs started without a terminal (Firewalla's boot hook, a tool over SSH) keep going when whoever reads their output goes away. On a terminal, a hang-up still ends the run.

None of this is needed for normal use: the script works on its own exactly as described above.

A successful apply records the sha256 of the env file it used in `/var/lib/statime-installer/applied-env.sha256`. `--status` compares it with the live file (`applied.pending`), so a change that was saved but not applied yet is visible. `--rollback` removes the marker.

If the apply after `--install-env` fails, the new env file stays installed and statime keeps running on the previous `statime.toml` (see [the FAQ](#q-the-log-says-statime-failed-to-start-on-the-new-configuration)). Go back with `--install-env BACKUP --expect-sha <current sha> --apply`, or fix the file and run `--update-config`.

* * *

## Rollback (Emergency Revert)

If time sync breaks and you need the stock behaviour back immediately:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --rollback

This, without needing internet access and in this order:

*   renames the script in `post_main.d` to `install_and_enforce_statime.sh.disabled` (and any other copy of it there) so Firewalla stops running it, and removes the monthly check,
*   removes all NTP intercept rules (IPv4 and IPv6, also any left over from the ntpd-rs script) and the saved copies that statime reloads on start -- before statime stops, so LAN clients are never redirected to a server that isn't running,
*   stops and disables statime and removes the two systemd drop-ins this script added (other drop-ins in that directory are kept),
*   removes the `/etc/hosts` block and the apt pin, and unmasks the competing services,
*   re-enables and starts `systemd-timesyncd`.

Every step is attempted even if an earlier one fails. If any fails, the rollback ends with an error naming the steps that need a look; otherwise it reports success.

statime stays installed. To turn everything back on, rename the script back to `.sh` and run it.

### Going back to ntpd-rs

1.  Run `--rollback` as above.
2.  Re-enable and run the old hook (your `ntpd-rs.env` was kept):

        cd /home/pi/.firewalla/config/post_main.d
        sudo mv install_and_enforce_ntpd-rs.sh.disabled install_and_enforce_ntpd-rs.sh
        sudo ./install_and_enforce_ntpd-rs.sh

    It installs ntpd-rs 1.x, which replaces statime (the packages conflict). Changes you made in `statime.env` since the switch-over don't go back with it, and the monthly check has to be turned on again (`--install-cron`).

* * *

## Uninstall / Revert to Stock

To remove statime completely, first run the rollback (it removes the rules, hosts block and apt pin, and restores `systemd-timesyncd`), then delete the package and the remaining files:

    # 1. Roll back (skip if you already did)
    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh --rollback

    # 2. Purge the package
    sudo FIREWALLA_HOME=/home/pi/firewalla /home/pi/firewalla/scripts/apt-get.sh purge -y statime

    # 3. Delete the remaining files and directories
    #    (the rollback already removed the systemd drop-ins)
    sudo rm -rf /etc/statime \
                /var/lib/statime-installer
    sudo rm -f /home/pi/.firewalla/config/statime.env \
               /home/pi/.firewalla/config/statime.env.bak-* \
               /home/pi/.firewalla/config/statime-installed-url \
               /home/pi/.firewalla/config/statime-ipv6-ula-prefix \
               /home/pi/.firewalla/config/statime-notify.conf \
               /home/pi/.firewalla/config/statime-parked-ntpd-rs-hooks \
               /log/statime-installer.log \
               /log/statime-installer.log.1 \
               /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh.disabled \
               /home/pi/.firewalla/config/post_main.d/install_and_enforce_statime.sh.previous
    sudo systemctl daemon-reload

    # 4. Confirm stock time sync is running
    timedatectl status

No reboot is needed: the rollback removes the intercept rules immediately.

Note: this removes `/home/pi/.firewalla/config/statime.env` (and the `--fix` backups next to it) along with everything else. If you've customized your server list and might reinstall later, back that file up first: `sudo cp /home/pi/.firewalla/config/statime.env ~/statime.env.bak`.

* * *

## Running the Tests

`tests/run-tests.sh` checks the parts of the script that touch files, packages and firewall rules -- `/etc/hosts` handling, safe writes, `--fix` edits, restart tracking, package checks, rollback hooks and the intercept chain -- against a scratch directory and stub commands. It needs root and changes the `nat` table, so run it in a throwaway container or VM, **not on the Firewalla**:

    sudo tests/run-tests.sh

`tests/run-flow-tests.sh` plays through whole default runs -- switch-over from ntpd-rs (also failed and interrupted ones), fresh install, maintenance and upgrades, up to a stand-in for a stable 2.0.0 -- with every system tool replaced by a stub. It changes nothing on the host and needs no root.

GitHub Actions runs `shellcheck` and these tests on Ubuntu 22.04 (Firewalla's base) and 24.04 for every pull request. It also runs `tests/service-smoke.sh`, which swaps the real ntpd-rs 1.9.0 for the real Statime on an Ubuntu 22.04 VM and checks that Statime accepts the configuration, starts in its sandbox, answers clients and can still set the clock.

`statime.env` must equal what `--print-default-env` prints (checked too). After changing the template in the script: `./install_and_enforce_statime.sh --print-default-env > statime.env`. `plan.md` has the design, `tasks.md` what is left.

A separate workflow runs [Trivy](https://github.com/aquasecurity/trivy) on every pull request, every push to `main` and weekly, looking for committed secrets and vulnerable dependencies.

The `iptables` tests are skipped where the `nat` table isn't available.

* * *

## Final Notes

*   The script is designed to be completely revertible: `--rollback` undoes every system change it makes, and the uninstall steps above remove every file it creates. It tracks its own health in `/var/lib/statime-installer` and logs to `/log/statime-installer.log`.
*   The `post_main.d` hook ensures the script runs at boot and whenever Firewalla restarts its services, keeping your NTP interception and NTS encryption active.
