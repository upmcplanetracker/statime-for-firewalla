# Firewalla NTS: Encrypted Time & Transparent Intercept Using Statime

Secure your network time with authenticated **NTS (Network Time Security)** via [Statime](https://github.com/trifectatechfoundation/statime) (the time daemon formerly known as ntpd-rs), and force every device on your LAN to use it with the script's own NTP intercept rules.

This is the successor to [ntpd-rs-nts-for-firewalla](https://github.com/upmcplanetracker/ntpd-rs-nts-for-firewalla). One script installs Statime on a stock Firewalla, or switches a box over from ntpd-rs and keeps its settings.

> Thanks to the [Statime](https://github.com/trifectatechfoundation/statime) developers (Trifecta Tech Foundation) for the daemon this script installs and configures.

> [!CAUTION]
> **Beta, and not extensively tested.**
>
> - **Statime 2.0 is still a beta** (this script installs `2.0.0-beta.20261224`). It may be missing features, change between releases, or not be stable.
> - **This script has automated tests but no long-term use on a Firewalla yet.** For something proven, stay on [ntpd-rs-nts-for-firewalla](https://github.com/upmcplanetracker/ntpd-rs-nts-for-firewalla) for now; you can switch over later.
> - **Not affiliated with Firewalla, and not supported by them. Use at your own risk.** Know how to **reflash** your Firewalla and have a recovery drive ready first.
> - **Never run `apt upgrade`** on a Firewalla. This script doesn't, and generic Ubuntu upgrades can brick the box.
> - **Interception stays on** even if the Firewalla app's "NTP Intercept" slider is off, and LAN clients behind it must use plain NTP, not NTS. It is switched off automatically whenever Statime isn't running.
>
> Read the [full disclaimer](docs/CONFIGURATION.md#full-disclaimer) and the [known gaps in the beta](docs/CONFIGURATION.md#known-gaps-in-the-beta) before installing.

> [!WARNING]
> **AI-assisted code.** I relied heavily on Claude to write this script and iron out bugs. It runs as root on your router, so read it before you run it, and know how to [roll back](docs/CONFIGURATION.md#rollback-emergency-revert).

## Quick start

Run on the Firewalla (written for a Gold Plus with Ubuntu 22.04):

```bash
sudo mkdir -p /home/pi/.firewalla/config/post_main.d
cd /home/pi/.firewalla/config/post_main.d
# To a temp name first: a download cut short must not replace the script that runs at boot.
sudo wget -O statime.new https://raw.githubusercontent.com/upmcplanetracker/statime-for-firewalla/main/install_and_enforce_statime.sh \
  && sudo chmod +x statime.new && sudo mv statime.new install_and_enforce_statime.sh

sudo ./install_and_enforce_statime.sh
```

If ntpd-rs is installed, this [switches over](docs/CONFIGURATION.md#switching-over-from-ntpd-rs) and takes your `ntpd-rs.env` settings along; if Statime can't be installed, ntpd-rs is left as it was.

The first sync takes 3 to 4 minutes. Then check it with `sudo statime status` (NTP Stratum below 16) and `sudo statime source list`. Edit the NTS server list in `/home/pi/.firewalla/config/statime.env`, and apply it with `--update-config`.

- Undo everything at once: `--rollback`. [Going back to ntpd-rs](docs/CONFIGURATION.md#going-back-to-ntpd-rs) is possible too.
- Update the script, and Statime with it: `--self-update`, then run the script again. That is also how [Statime 2.0 stable](docs/CONFIGURATION.md#when-statime-20-is-released) will arrive.
- Be told when a time server is gone: `--install-cron`, with [an ntfy topic for the alerts](docs/CONFIGURATION.md#a-monthly-check-with-an-alert).

## Documentation

Everything else is in **[docs/CONFIGURATION.md](docs/CONFIGURATION.md)**:

- [What the installer does](docs/CONFIGURATION.md#installation) and [switching over from ntpd-rs](docs/CONFIGURATION.md#switching-over-from-ntpd-rs)
- [`statime.env` settings](docs/CONFIGURATION.md#configuration-statimeenv), [NTS pools](docs/CONFIGURATION.md#nts-pools-experimental) and [letting NTS-using devices (chrony, Ubuntu 25.10+) skip the intercept](docs/CONFIGURATION.md#letting-nts-clients-use-nts-statime_intercept_exempt)
- [Checking your NTS servers and updating their IPs (`--verify-sources`, `--fix`, `--refresh`)](docs/CONFIGURATION.md#checking-your-nts-servers---verify-sources)
- [How to verify it works](docs/CONFIGURATION.md#how-to-verify), [reading Statime's output](docs/CONFIGURATION.md#understanding-statimes-output) and the [troubleshooting FAQ](docs/CONFIGURATION.md#troubleshooting-faq)
- [Updates and boot persistence](docs/CONFIGURATION.md#what-about-updates--boot-persistence), [IPv6](docs/CONFIGURATION.md#ipv6) and [technical details](docs/CONFIGURATION.md#technical-details--caveats)
- [JSON interface for other tools](docs/CONFIGURATION.md#machine-interface---status---validate---install-env)
- [Rollback](docs/CONFIGURATION.md#rollback-emergency-revert), [uninstall](docs/CONFIGURATION.md#uninstall--revert-to-stock) and [running the tests](docs/CONFIGURATION.md#running-the-tests)

License: MIT (see [LICENSE](LICENSE)).

## Hobby project

I'm a hobbyist. This isn't meant for sale, and I never intend to make money from this repository. No thanks needed: I'm not doing this for attention.
