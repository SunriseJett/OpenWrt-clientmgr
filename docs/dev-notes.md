# Development Environment & OpenWrt 25.12.6 Platform Findings

Date: 2026-12-10  
Target tested: OpenWrt 25.12.6 (`armsr/armv8`, `openwrt-25.12.6-armsr-armv8-generic-ext4-combined-efi.img.gz`, Linux `6.12.112`, `iproute2-6.18.0`, `ucode` `2026.07.09~b885dd0f-r5`, LuCI `26.288.56989~75a306d`).

---

## 1. Local Toolchain & Global System Changes

### Self-contained repo-local toolchain (`tools/`, gitignored)
- **CMake**: Downloaded official macOS universal portable tarball `cmake-3.31.6-macos-universal.tar.gz` into `tools/cmake/` (no global Homebrew install).
- **json-c**: Built `json-c-0.18-20240915` as a static library (`libjson-c.a`) into `tools/json-c/` (no global install), exposed via a repo-local shim `tools/bin/pkg-config`.
- **ucode**: Cloned `https://github.com/jow-/ucode`, checked out commit `b885dd0f` (matching OpenWrt 25.12.6), compiled with `-DUBUS_SUPPORT=OFF -DUCI_SUPPORT=OFF -DULOOP_SUPPORT=OFF -DNL80211_SUPPORT=OFF -DRTNL_SUPPORT=OFF -DDIGEST_SUPPORT=OFF`, installed to `tools/ucode/`.
  - Verification: `tools/ucode/bin/ucode -e 'print(sprintf("%J", {a:1}), "\n")'` outputs `{ "a": 1 }`.
  - `otool -L tools/ucode/bin/ucode tools/ucode/lib/libucode.0.dylib` confirms zero external `/opt/homebrew` dependencies (`@rpath/libucode.0.dylib` + `/usr/lib/libSystem.B.dylib` only).

### Globally installed Homebrew packages (Apple Silicon HVF requirement)
QEMU on Apple Silicon requires the macOS Hypervisor.framework (`com.apple.security.hypervisor`) entitlement, so `qemu` was installed via `brew install qemu`:
- **Newly installed formulae (10)**:
  - `qemu` (11.1.4)
  - Dependencies: `capstone` (5.0.9), `dtc` (1.8.1), `libslirp` (4.9.8), `libssh` (0.12.2_1), `libyaml` (0.2.7), `ncurses` (6.6), `openssl@4` (4.1.1), `snappy` (1.3.1), `vde` (2.3.3)
- **Upgraded existing dependencies (9)**:
  - `ca-certificates` (2026-09-25 → 2026-12-03), `glib` (2.90.1 → 2.90.2), `gnutls` (3.8.13_2 → 3.8.14), `jpeg-turbo` (3.2.0 → 3.2.1), `libunistring` (1.4.2 → 1.5), `lz4` (1.10.0 → 1.11.1), `p11-kit` (0.26.5 → 0.26.6), `xz` (5.8.4 → 5.8.5), `zstd` (1.5.7_1 → 1.6.0)
- `cmake`, `json-c`, and `pkg-config` were **not** installed via Homebrew.

### Unit Test Runner
- `tests/lib/t.uc`: exports `eq(actual, expected, msg)`, `ok(cond, msg)`, `done()` (both named exports and default export), deep-comparing via `sprintf('%J', ...)`, printing `<N> passed, <M> failed`, exiting `1` if any assertion failed.
- `tests/run-unit.sh`: runs `tests/unit/test_*.uc` (or explicit file args) with `tools/ucode/bin/ucode -L '<repo>/applications/luci-app-clientmgr/root/usr/share/ucode/*.uc' -L '<repo>/tests/lib/*.uc'`.
- Verified with `tests/unit/test_smoke.uc`: exit `0` (`1 passed, 0 failed`), and exit `1` on a bad assertion.

### OpenWrt 25.12.6 QEMU VM (`tests/vm/`)
- Image: `openwrt-25.12.6-armsr-armv8-generic-ext4-combined-efi.img.gz` (verified SHA-256 `77a3802b583a6964ccb868c80f83a6ea0eb5847d3835350b5f0bcbf6f141d1d3`).
- Scripts: `fetch.sh`, `up.sh` (supports default background mode and `--foreground` for daemon supervisors), `down.sh`, `provision.sh`, `ssh.sh`, `deploy.sh`.
- Verified: `tests/vm/ssh.sh 'cat /etc/openwrt_release | grep RELEASE'` → `DISTRIB_RELEASE='25.12.6'`.
- Verified: `tests/vm/deploy.sh` syncs `root/` → `/`, `htdocs/` → `/www/`, clears LuCI caches, and restarts `rpcd` cleanly.

---

## 2. Plan Adjustments (计划改动)

The following items differ from the initial assumptions in `docs/superpowers/plans/2026-12-10-client-manager.md` and **must be followed by all subsequent tasks**:

1. **Add `+ip-tiny` to `Makefile` `LUCI_DEPENDS` (and `tests/vm/provision.sh`)**:
   - Stock OpenWrt 25.12.6 links `/sbin/ip -> ../bin/busybox`, which does **not** support `ip -j neigh show`, `ip link add ... type ifb`, or `ip netns`.
   - `ip-tiny` (`6.18.0-r2`, ~354 KB) replaces `/sbin/ip` via alternatives and provides full JSON (`ip -j neigh show`), `ifb`/`veth`, and `netns`.
   - `tc-tiny` (`6.18.0-r2`) **is sufficient**; no need to switch to `tc-full`.
2. **Fix `tc qdisc` argument order for `clsact` shared blocks (`shaper.uc`)**:
   - Plan wrote: `qdisc replace dev P clsact ingress_block 40211 egress_block 40212` → **fails** (`What is "ingress_block"?`).
   - **Use**: `qdisc replace dev P ingress_block 40211 egress_block 40212 clsact`.
3. **Use distinct `prio` values per `protocol` in `tc flower` (`shaper.uc`)**:
   - Linux 6.12 `cls_flower` forbids mixing different `protocol` values (`ip`, `ipv6`, `all`) under the same `prio` (`Error: Filter with specified priority/protocol not found.`).
   - **Use**:
     - `prio 100` `protocol all` — blocked MACs (`action drop`)
     - `prio 200` `protocol ip` — IPv4 LAN CIDRs (`action ok`)
     - `prio 201` `protocol ipv6` — IPv6 LAN CIDRs + `fe80::/10` (`action ok`)
     - `prio 202` `protocol all` — multicast/broadcast `dst_mac 01:00:00:00:00:00/01:00:00:00:00:00` (`action ok`)
     - `prio 300` `protocol all` — per-device counting/shaping (`handle <slot>`)
4. **LuCI ucode controller `whoami` must use CommonJS `return { ... };` (Task 10)**:
   - LuCI `dispatcher.uc` loads `type: "function"` controllers via `require(action.module)`, so ES6 `export default` causes a syntax error (`Exports may only appear at top level of a module`).
   - Use `return { whoami: function() { http.prepare_content('application/json; charset=UTF-8'); http.write_json({ ip: http.getenv('REMOTE_ADDR') }); } };`.
5. **Provisioning / hwsim Wi-Fi test notes (`provision.sh` & Task 9 `wifi-setup.sh`)**:
   - Do **not** install `wpa-supplicant-basic` alongside `wpad-basic-mbedtls`: `wpad-basic-mbedtls` already provides both `hostapd` and `wpa_supplicant` and conflicts with `wpa-supplicant-basic`.
   - After installing `wpad-basic-mbedtls` on a running VM, reload `ubusd` ACLs (`kill -HUP $(pidof ubusd)`), restart `wpad`, and restart `network` so `ubusd` picks up `/usr/share/acl.d/wpad_acl.json` and `netifd` loads `mac80211.sh`.
   - `mac80211_hwsim` + `wifi config` defaults to `band '6g'`, `htmode 'EHT80'`, `country '00'` (which `hostapd` rejects with `Invalid country_code '00'`). Explicitly set `band=2g`, `channel=6`, `htmode=HT20`, `country=US`, and pass `scan_freq=2437` in test `wpa_supplicant.conf` for 2 s association. Also note OpenWrt's `wpa_supplicant` does not support `-f <logfile>` (use `-s`).
6. **`network.interface dump` IPv6 prefixes (`netinfo.uc`)**:
   - LAN ULA/delegated prefixes appear in `ipv6-prefix-assignment` (`address` + `mask` + `local-address`), while `ipv6-address` and `ipv6-prefix` may be empty. `netinfo.uc` must collect prefixes from `ipv6-prefix-assignment`, `ipv6-prefix`, and `ipv6-address`.

---

## 3. Platform Verification Experiments (Task 1 Step 4)

### Experiment 1: `tc-tiny` capabilities & JSON output

**Commands:**
```sh
tc -V
ip link add cm-v0 type veth peer name cm-v1 && ip link set cm-v0 up
ip link add cm-ifb-dl type ifb && ip link set cm-ifb-dl up
tc qdisc replace dev cm-v0 clsact ingress_block 40211 egress_block 40212        # tested plan order
tc qdisc replace dev cm-v0 ingress_block 40211 egress_block 40212 clsact        # tested corrected order
tc filter add block 40211 protocol all prio 300 handle 1 flower src_mac 02:00:00:00:00:01 action gact ok
tc filter add block 40212 protocol all prio 300 handle 1 flower dst_mac 02:00:00:00:00:01 action skbedit priority 1:101 pipe action mirred egress redirect dev cm-ifb-dl
tc -s -j filter show block 40211
tc -s -j filter show block 40212
tc -force -batch - <<EOF
filter del block 40211
filter add block 40211 protocol all prio 300 handle 1 flower src_mac 02:00:00:00:00:01 action gact ok
EOF
```

**Results:**
- `tc -V` → `tc utility, iproute2-6.18.0` (`tc-tiny-6.18.0-r2`).
- `qdisc replace dev cm-v0 clsact ingress_block 40211 egress_block 40212` → exit `1`: `What is "ingress_block"?`.
- `qdisc replace dev cm-v0 ingress_block 40211 egress_block 40212 clsact` → exit `0`.
- Mixing `protocol ip`, `protocol ipv6`, and `protocol all` at the same `prio 200` → exit `2`: `Error: Filter with specified priority/protocol not found.` Using `prio 200` (`ip`), `prio 201` (`ipv6`), `prio 202` (`all`) → all exit `0`.
- `flower`, `gact ok`, `drop`, `skbedit priority 1:101 pipe action mirred egress redirect dev cm-ifb-dl`, `htb`, `fq_codel`, `-s -j`, and `-force -batch -` all succeeded (exit `0`).
- Also discovered stock `/sbin/ip` is BusyBox (`ip -j neigh show` exits `1`); installing `ip-tiny` (`6.18.0-r2`) provides full iproute2 `ip` (`-j neigh show`, `ifb`, `veth`, `netns`).

**Conclusion:**
- Keep `+tc-tiny` in `Makefile` `LUCI_DEPENDS`; add `+ip-tiny`.
- In `shaper.uc`, put `ingress_block 40211 egress_block 40212` before `clsact`, and split LAN exclusion into `prio 200` (`ip`), `prio 201` (`ipv6`), and `prio 202` (`all`).
- JSON stats fields in `tc -s -j filter show block <N>`: header entries lack `options`; filter entries have `pref: 300`, `kind: "flower"`, `options.keys.src_mac` (block 40211) / `options.keys.dst_mac` (block 40212), and `options.actions[0].stats.bytes`.

---

### Experiment 2: Shared block + `skbedit priority` + `mirred` → IFB HTB classification

**Commands:**
- Created client netns `c1` (`veth` `c1h` in `br-lan`, MAC `02:00:00:00:00:c1`, IP `192.168.1.50/24`) and WAN server netns `srv` (`srvr` `203.0.113.1/24` in `wan` zone, server `203.0.113.2:8088` serving 3 MiB `test.bin`).
- Attached shared block `clsact` (`40211`/`40212`) to `c1h` and `eth0`; configured `cm-ifb-dl` HTB root `1:` (`default fff0`, `1:fff0` 10gbit, `1:101` `rate 8000kbit ceil 8000kbit` + `fq_codel`) and `cm-ifb-ul` (`1:101` 4000kbit).
- Added block `40212` `prio 300 handle 1 flower dst_mac 02:00:00:00:00:c1 action skbedit priority 1:101 pipe action mirred egress redirect dev cm-ifb-dl`.
- Downloaded 3 MiB from `c1`: `ip netns exec c1 wget -q -O /dev/null http://203.0.113.2:8088/test.bin`.

**Results:**
- Download took ~3–4 s (matching 8 Mbps = 1 MB/s ceiling).
- `tc -s class show dev cm-ifb-dl`:
  - `class htb 1:101`: `Sent 3290387 bytes 2188 pkt (dropped 0, overlimits 675 requeues 0)`
  - `class htb 1:fff0`: `Sent 0 bytes 0 pkt`
- `tc -s -j filter show block 40212` (`prio 300`, `dst_mac 02:00:00:00:00:c1`): `stats.bytes: 3511431`, `packets: 2334`.
- `tc -s -j filter show block 40211` (`prio 300`, `src_mac 02:00:00:00:00:c1`): `stats.bytes: 34845`, `packets: 636`.

**Conclusion:**
- Shared blocks `40211`/`40212` and `action skbedit priority 1:101 pipe action mirred egress redirect dev cm-ifb-dl` accurately classify traffic into HTB class `1:101` (zero leakage to `1:fff0`) and throttle download speed as configured.
- Real JSON captures saved to:
  - `tests/fixtures/vm_tc_filter_block40211.json`
  - `tests/fixtures/vm_tc_filter_block40212.json`
  - `tests/fixtures/vm_tc_qdisc_show.json`

---

### Experiment 3: fw4 Software Flow Offloading (`flow_offloading=1`)

**Commands:**
```sh
uci set firewall.@defaults[0].flow_offloading=1 && uci commit firewall && fw4 reload
nft list table inet fw4 | grep -A 8 flowtable
ip netns exec c1 wget -q -O /dev/null http://203.0.113.2:8088/test.bin &
sleep 1 && grep -E "203\.0\.113\.2|OFFLOAD" /proc/net/nf_conntrack
wait
tc -s class show dev cm-ifb-dl
tc -s filter show block 40212 prio 300
tc -s filter show block 40211 prio 300
```

**Results:**
- `nft list table inet fw4` confirmed `flowtable ft { hook ingress priority filter; devices = { "br-lan", "eth1", "srvr" }; counter }`.
- `/proc/net/nf_conntrack` confirmed active offload during transfer:
  `ipv4 2 tcp 6 src=192.168.1.50 dst=203.0.113.2 sport=49214 dport=8088 ... [OFFLOAD]`
- Transfer still took ~3 s at 8 Mbps.
- `class htb 1:101` increased from `3,290,387` to `6,580,708` bytes (+3,290,321 bytes); `1:fff0` remained `0`.
- Block `40212` counter increased from `3,511,431` to `7,024,376` bytes (+3,512,945 bytes); block `40211` increased to `71,586` bytes (`1311 pkt`).

**Conclusion:**
- Placing `clsact` on bridge member ports (`c1h`, `eth0`, `phy*-ap*`) remains 100% effective for **both** byte counting and HTB rate limiting when fw4 software flow offloading is enabled.

---

### Experiment 4: `hostapd` ubus `del_client` Ban & Unban (`mac80211_hwsim`)

**Commands:**
- Loaded `modprobe mac80211_hwsim radios=2`, configured `radio0` as 2.4 GHz AP (`band=2g`, `channel=6`, `htmode=HT20`, `country=US`, SSID `cm-test`, `psk2`), moved second phy into netns `w1`, associated with `wpa_supplicant -B -i sta0 -c /tmp/wpa_w1.conf -s` (`scan_freq=2437`, STA MAC `02:00:00:00:01:00`).
- Inspected `ubus call hostapd.phy4-ap0 get_status` and `get_clients`.
- Banned: `ubus call hostapd.phy4-ap0 del_client '{"addr":"02:00:00:00:01:00","reason":5,"deauth":true,"ban_time":2000000000}'` and checked `list_bans` and `get_clients` over 10 s.
- Unbanned: `ubus call hostapd.phy4-ap0 del_client '{"addr":"02:00:00:00:01:00","reason":5,"deauth":true,"ban_time":0}'` and checked `list_bans` and reconnection time.

**Results:**
- Initial association succeeded in 2 s.
- `get_status` returns `{"driver":"nl80211","status":"ENABLED","bssid":"02:00:00:00:00:00","ssid":"cm-test","freq":2437,"channel":6,"phy":"phy4",...}`.
- `get_clients` returns `{"freq":2437,"clients":{"02:00:00:00:01:00":{"auth":true,"assoc":true,"authorized":true,"signal":-20,...}}}`.
- After `del_client` with `ban_time: 2000000000`:
  - `list_bans` → `{"clients":["02:00:00:00:01:00"]}`.
  - `get_clients` immediately and 10 s later → `{"freq":2437,"clients":{}}` (reconnection blocked).
- After `del_client` with `ban_time: 0`:
  - `list_bans` → `{"clients":[]}` (ban immediately cleared).
  - STA reconnected automatically in 3 s.

**Conclusion:**
- `del_client` with `ban_time: 2000000000` cleanly disconnects and prevents reconnection without touching other clients or reloading Wi-Fi.
- `del_client` with `ban_time: 0` immediately clears the ban entry and allows reconnection. No workaround (`ban_time: 1`) is needed.

---

### Experiment 5: LuCI ucode Controller (`whoami`)

**Commands:**
- Inspected `/usr/share/ucode/luci/dispatcher.uc` lines 817–829 and `/usr/share/ucode/luci/controller/admin/uci.uc`.
- Installed temporary `/usr/share/ucode/luci/controller/clientmgr_test.uc` and `/usr/share/luci/menu.d/clientmgr-test.json` with `action: { "type": "function", "module": "luci.controller.clientmgr_test", "function": "whoami" }`.
- Logged in to LuCI (`POST http://127.0.0.1:8080/cgi-bin/luci/`) and fetched `GET http://127.0.0.1:8080/cgi-bin/luci/admin/network/clientmgr_test` with the `sysauth_http` cookie.

**Results:**
- Using ES6 `export default { ... }`: HTTP 500 `Syntax error: Exports may only appear at top level of a module` (because `dispatcher.uc` calls `require(action.module)`).
- Using CommonJS `return { ... };`:
  ```uc
  return {
  	whoami: function() {
  		http.prepare_content("application/json; charset=UTF-8");
  		http.write_json({ ip: http.getenv("REMOTE_ADDR") });
  	}
  };
  ```
  Returned `HTTP/1.1 200 OK`, `content-type: application/json; charset=UTF-8`, body:
  ```json
  {
  	"ip": "192.168.1.2"
  }
  ```

**Conclusion:**
- `menu.d` `action: { "type": "function", "module": "luci.controller.clientmgr", "function": "whoami" }` works natively in OpenWrt 25.12.6 LuCI.
- Controller file **must** return an object via `return { whoami: function() { ... } };` (not `export default`), and `http` is already in scope via `runtime.env`.

---

### Experiment 6: `bridge -j fdb show br br-lan`

**Command:** `bridge -j fdb show br br-lan` (captured to `tests/fixtures/vm_fdb.json`).

**Result (excerpt):**
```json
{"mac":"02:00:00:00:00:c1","ifname":"c1h","flags":[],"master":"br-lan","state":""}
{"mac":"26:3d:06:95:4a:af","ifname":"c1h","flags":[],"master":"br-lan","state":"permanent"}
{"mac":"33:33:00:00:00:01","ifname":"c1h","flags":["self"],"state":"permanent"}
```

**Conclusion:**
- Dynamic learned client MACs have `state == ""` (non-permanent) and `flags` without `"self"`.
- Filter out entries where `state == "permanent"` or `flags` contains `"self"`/`"permanent"` when checking whether a wired `STALE` neighbor is still online.

---

### Experiment 7: `ubus call network.interface dump` & `ip -j neigh show`

**Commands:**
- `ubus call network.interface dump` → saved to `tests/fixtures/vm_ifdump.json`
- `ip -j neigh show` → saved to `tests/fixtures/vm_neigh.json`

**Results:**
- `network.interface dump` wraps interfaces under top-level `"interface": [...]`. Each object has `"interface"`, `"up"`, `"l3_device"`, `"ipv4-address": [{"address", "mask"}]`, `"ipv6-address": [...]`, `"ipv6-prefix": [...]`, and `"ipv6-prefix-assignment": [{"address", "mask", "local-address": {"address", "mask"}}]`. On `lan`, the ULA prefix (`fdc2:9cdb:a88d::/60`) appears in `ipv6-prefix-assignment` while `ipv6-address` and `ipv6-prefix` are empty.
- `ip -j neigh show` returns an array of `{"dst": "<ip>", "dev": "<ifname>", "lladdr": "<mac>", "state": ["REACHABLE"|"STALE"|"DELAY"|...]}` (note `state` is an array of strings; some router entries also have `"router": null`).

**Conclusion:**
- `netinfo.uc` should extract IPv6 CIDRs from `ipv6-prefix-assignment`, `ipv6-prefix`, and `ipv6-address` (deduplicated).
- `devices.uc` should read neighbor state from the `state` array (checking membership for `REACHABLE`, `DELAY`, `PROBE`, `STALE`).

---

## 4. Captured Real VM Fixtures (`tests/fixtures/`)

- `tests/fixtures/vm_tc_filter_block40211.json` — real `tc -s -j filter show block 40211` (UL, with active counters on `02:00:00:00:00:c1`)
- `tests/fixtures/vm_tc_filter_block40212.json` — real `tc -s -j filter show block 40212` (DL, with active counters on `02:00:00:00:00:c1`)
- `tests/fixtures/vm_tc_qdisc_show.json` — real `tc -j qdisc show` (with `clsact` blocks `40211`/`40212` on `eth0`/`c1h` and `htb`+`fq_codel` on `cm-ifb-ul`/`cm-ifb-dl`)
- `tests/fixtures/vm_ifdump.json` — real `ubus call network.interface dump`
- `tests/fixtures/vm_neigh.json` — real `ip -j neigh show` (IPv4 + IPv6 entries)
- `tests/fixtures/vm_fdb.json` — real `bridge -j fdb show br br-lan` (dynamic + permanent entries)
