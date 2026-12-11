# luci-app-clientmgr

[简体中文](README.zh-CN.md)

A lightweight, daemon-free **Client Manager** LuCI application for **OpenWrt 25.12+** main routers (fw4 / nftables, `apk`, modern LuCI JS + `ucode` rpcd backend, zero Lua/`luci-compat` dependency, architecture-independent `noarch` package).

Manage all LAN clients from a single page under **Network → Client Manager**: view live download/upload speeds, set custom remarks, bind static IPv4 leases, completely block devices, and enforce per-device internet speed limits.

---

## Features

- **Unified client list** across all LAN networks served by local DHCPv4 (e.g. `lan`, `guest`, `iot`), showing:
  - Device name (priority: custom remark > static lease name > DHCP hostname > `Unknown device`)
  - Connection type (`Wired`, `2.4G`, `5G`, `6G`, or `Offline`) & Wi-Fi signal
  - IPv4 address (with static lease indicator), IPv6 addresses, and MAC address
  - Real-time internet download / upload speeds (configurable 1s / 2s / 5s polling or pause; zero background polling once the page is closed)
  - Search by name / IP / MAC and sort by name / IP / download / upload
- **Custom device remarks** stored cleanly in `/etc/config/clientmgr` without modifying DHCP configs
- **Static IPv4 lease binding** directly in `/etc/config/dhcp` with full validation (subnet check, reserved/router address protection, static conflict detection, in-use IP confirmation, optional one-click Wi-Fi reconnect)
- **Full device blocking**:
  - Network layer: drops all traffic (IPv4 & IPv6, including DNS/DHCP/LuCI and transparent proxy traffic) via tc shared blocks + dedicated `table inet clientmgr` nftables fallback, plus CPU-forwarded LAN-to-LAN isolation
  - Wi-Fi layer: kicks and bans the client via `hostapd` ubus (`del_client`) without reloading Wi-Fi or disconnecting other clients; warns if an SSID uses allowlist MAC filtering
  - Built-in self-lockout protection prevents blocking your current browser device or the router itself
- **Per-device internet rate limiting** (`0.1–10000 Mbps`, decimals supported, independent download & upload caps):
  - Enforced on LAN bridge member ports via `clsact` shared blocks (`40211`/`40212`) + IFB (`cm-ifb-ul`/`cm-ifb-dl`) + HTB + `fq_codel`
  - Works with **software flow offloading** (`flow_offloading=1`) enabled
  - Works alongside **OpenClash** and other transparent proxies (tproxy / redirect / tun) — proxied internet traffic is counted and shaped accurately
  - Excludes LAN-to-LAN and device-to-router local traffic
  - Never overwrites `fw4`, OpenClash rules, or existing foreign qdiscs (e.g. SQM)
- **Clean recovery & hotplug**:
  - Automatically reapplies rules on boot, interface changes, and Wi-Fi restarts (`wifi reload`)
  - One-click **Clear all rules** button (keeps device remarks; optionally deletes static leases created by Client Manager)
  - Uninstalling the package automatically tears down all runtime tc/nft/Wi-Fi rules

---

## Screenshots

> Screenshots captured on OpenWrt 25.12.6 are stored under [`docs/testing/screenshots/`](docs/testing/screenshots/).

---

## Requirements

- OpenWrt **25.12.x** with `fw4` (nftables), `apk`, and LuCI (`luci-base`)
- Main router mode (router acts as LAN gateway and DHCPv4 server)
- Architecture: `noarch` (works on `aarch64`, `x86_64`, `mipsel`, etc.)

Package dependencies installed automatically by `apk`:
`luci-base`, `rpcd-mod-ucode`, `ucode-mod-uci`, `ucode-mod-ubus`, `ucode-mod-fs`, `firewall4`, `flock`, `ip` (`ip-tiny` or `ip-full`), `ip-bridge`, `kmod-sched-core`, `kmod-sched-flower`, `kmod-ifb`, `tc` (`tc-tiny` or `tc-full`).

---

## Installation

Download the `.apk` files from the [Releases](../../releases) page (both the main package and optional Simplified Chinese translation) and copy them to your router (e.g. `/tmp`):

```sh
apk update
apk add --allow-untrusted ./luci-app-clientmgr-*.apk ./luci-i18n-clientmgr-zh-cn-*.apk
```

Then refresh your LuCI browser tab and open **Network → Client Manager**.

> Note: `--allow-untrusted` is required because GitHub Release `.apk` files are unsigned.

---

## Uninstallation

```sh
apk del luci-app-clientmgr luci-i18n-clientmgr-zh-cn
```

- All runtime rules (`table inet clientmgr`, tc blocks `40211`/`40212`, `cm-ifb-ul`/`cm-ifb-dl`, plugin-added `clsact` qdiscs, and hostapd bans) are automatically removed during `prerm`.
- `/etc/config/clientmgr` is preserved per OpenWrt convention (`conffiles`).
- Static DHCP leases in `/etc/config/dhcp` are preserved (you can view/manage them under **Network → DHCP and DNS**, or remove plugin-created ones via **Clear all rules** before uninstalling).

---

## Known Limitations

1. **Hardware flow offloading (`flow_offloading_hw=1`)**:
   - Traffic offloaded to hardware bypasses Linux tc/IFB, so **rate limiting is disabled** (inputs are greyed out with a banner explaining why).
   - **Real-time speed stats** remain available, though counters may under-report hardware-offloaded flows.
   - **Software flow offloading (`flow_offloading=1`)** is fully supported for both speed stats and rate limiting.
2. **Wired port-to-port traffic on the same hardware switch**:
   - Direct L2 frames switched between two wired ports inside the hardware switch chip do not traverse the router CPU, so blocking a wired device cannot block direct same-switch LAN-to-LAN traffic between those ports. Internet access, router access, and CPU-forwarded traffic (e.g. wired ↔ Wi-Fi) are fully blocked.
3. **Wi-Fi ban duration (~23 days)**:
   - `hostapd` `del_client` accepts a 32-bit millisecond `ban_time` (`2000000000` ms ≈ 23.1 days). Client Manager automatically renews active Wi-Fi bans every time the Client Manager page is opened and on every router reboot / Wi-Fi reload. Even if a ban were to expire while the page is never opened, the network-layer tc/nftables block continues dropping all packets from that MAC.
4. **LAN-to-LAN traffic is not rate-limited**:
   - Speed limits and live speed stats intentionally apply only to **internet traffic** (traffic to/from addresses outside your LAN subnets). Local transfers (e.g. client ↔ NAS or client ↔ router Samba/LuCI) are excluded.
5. **Ports with existing QoS/SQM qdiscs**:
   - If a LAN bridge port already has another `clsact` or `ingress` qdisc (e.g. from SQM), Client Manager skips that port and shows a `W_PORT_BUSY` warning instead of overwriting your existing qdisc.

---

## FAQ

**Q: Does it run a background daemon or use RAM when I'm not looking at LuCI?**  
A: No. There is no resident daemon. Rules are applied once by `/usr/sbin/clientmgr apply` (at boot, on config save, or on interface/Wi-Fi hotplug), and live stats are read on-demand only while the browser page is open.

**Q: Does it conflict with OpenClash or `fw4`?**  
A: No. Client Manager only touches its own nftables table (`inet clientmgr`), its own tc shared blocks (`40211`/`40212`), and its own IFB devices (`cm-ifb-ul`/`cm-ifb-dl`). It never modifies `table inet fw4` or OpenClash rules.

**Q: Why didn't a newly assigned static IP take effect immediately?**  
A: DHCP static leases take effect when the client reconnects or renews its DHCP lease. For online Wi-Fi devices, Client Manager offers a one-click **Reconnect now** button to trigger immediate re-association.

**Q: Can I accidentally block myself out of LuCI?**  
A: Client Manager detects your browser's client IP via `whoami`, marks that row as **This device**, and disables its **Block** button. It also refuses to block any of the router's own MAC addresses.

---

## Development & Testing

```sh
# Run ucode unit tests (requires tools/ucode built via Task 1)
./tests/run-unit.sh

# Run frontend JS unit tests (Node.js 22+)
node --test 'tests/js/*.test.mjs'
```

See [`docs/dev-notes.md`](docs/dev-notes.md) for OpenWrt 25.12.6 QEMU VM setup and platform verification notes, and [`docs/testing/tr3000-checklist.md`](docs/testing/tr3000-checklist.md) for the real-hardware verification checklist.

---

## Contributors

- **SunriseJett** — Project owner & hardware testing
- **Google Gemini** (`gemini-code-assist[bot]`) — Co-authored architecture, implementation, and tests

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
