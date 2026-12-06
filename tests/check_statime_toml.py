#!/usr/bin/env python3
"""Structural check of a generated statime.toml.

Statime itself (`statime validate`) is the authority, but it can't run in CI
without building the daemon. This check parses the file as TOML and verifies
every table and key against the Statime 2.0.0-alpha.20261204 configuration
reference (docs/man/statime.toml.5.md upstream), limited to what the installer
generates.

Usage: check_statime_toml.py <statime.toml>
"""

import ipaddress
import sys
import tomllib

ALLOWED_TOP = {"observability", "source", "server"}
OBSERVABILITY_KEYS = {"log-level", "observation-path"}
SOURCE_KEYS = {
    "ntp": {"type", "nts", "address"},
    "ntp-pool": {"type", "nts", "enable-srv-resolution", "address", "count"},
}
SERVER_KEYS = {"ntp": {"type", "listen"}}


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def check_listen(listen: str) -> None:
    """A socket address: 'a.b.c.d:port' or '[v6]:port'."""
    if listen.startswith("["):
        host, _, port = listen[1:].partition("]:")
        ipaddress.IPv6Address(host)
    else:
        host, _, port = listen.rpartition(":")
        ipaddress.IPv4Address(host)
    if not port.isdigit() or not 0 < int(port) < 65536:
        fail(f"bad port in listen address {listen!r}")


def main(path: str) -> None:
    with open(path, "rb") as fh:
        cfg = tomllib.load(fh)

    unknown = set(cfg) - ALLOWED_TOP
    if unknown:
        fail(f"unexpected top-level keys: {sorted(unknown)}")

    obs = cfg.get("observability", {})
    if set(obs) - OBSERVABILITY_KEYS:
        fail(f"unexpected [observability] keys: {sorted(set(obs) - OBSERVABILITY_KEYS)}")
    if obs.get("log-level") not in ("trace", "debug", "info", "warn", "error"):
        fail("log-level missing or invalid")
    if not str(obs.get("observation-path", "")).startswith("/"):
        fail("observation-path must be absolute")

    sources = cfg.get("source", [])
    if not sources:
        fail("no [[source]] entries")
    for src in sources:
        kind = src.get("type")
        if kind not in SOURCE_KEYS:
            fail(f"unknown source type {kind!r}")
        extra = set(src) - SOURCE_KEYS[kind]
        if extra:
            fail(f"unexpected keys in {kind} source: {sorted(extra)}")
        if src.get("nts") is not True:
            fail(f"source {src.get('address')!r} is not NTS")
        if not isinstance(src.get("address"), str) or not src["address"]:
            fail("source without address")
        if kind == "ntp-pool":
            if not isinstance(src.get("enable-srv-resolution"), bool):
                fail("enable-srv-resolution must be a bool")
            if not isinstance(src.get("count"), int) or not 1 <= src["count"] <= 16:
                fail("count must be an int in 1..16")

    for srv in cfg.get("server", []):
        kind = srv.get("type")
        if kind not in SERVER_KEYS:
            fail(f"unknown server type {kind!r}")
        extra = set(srv) - SERVER_KEYS[kind]
        if extra:
            fail(f"unexpected keys in server: {sorted(extra)}")
        check_listen(srv["listen"])

    print(f"OK: {len(sources)} sources, {len(cfg.get('server', []))} servers")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        fail("usage: check_statime_toml.py <statime.toml>")
    main(sys.argv[1])
