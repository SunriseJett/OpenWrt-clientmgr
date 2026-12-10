# luci-app-clientmgr Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 一个 OpenWrt 25.12 的 LuCI 插件，在一个页面里查看局域网设备（名称、实时网速、IP、MAC、连接方式），并能改备注、设静态 IP、彻底拉黑、按设备限速。

**Architecture:** 无常驻进程。LuCI JS 页面通过 rpcd ucode 后端（ubus 对象 `luci.clientmgr`）读写。所有"把配置变成运行时规则"的工作由一个幂等的 `clientmgr apply` 完成：在每个局域网网桥成员端口上挂 clsact，用两个共享 tc block 做按 MAC 的计数、拉黑丢包、以及把被限速设备的流量重定向到两个 IFB 上的 HTB；另有一个独立 nftables 表兜底拉黑；Wi-Fi 拉黑用 hostapd ubus 封禁。业务逻辑写成纯函数模块，所有系统调用集中在 `clientmgr.sys`，单元测试注入假的 sys。

**Tech Stack:** ucode（rpcd-mod-ucode、ucode-mod-uci/ubus/fs）、LuCI JS（`baseclass`/`rpc`/`ui`/`poll`）、tc（clsact + shared block + flower + mirred + skbedit + HTB + fq_codel）、IFB、nftables（fw4 之外的独立表）、hostapd ubus、OpenWrt 25.12.6 SDK（GitHub Actions）、QEMU armsr-armv8 虚拟机（本地集成测试）。

**Spec:** `docs/superpowers/specs/2026-12-10-client-manager-design.md`

## Global Constraints

- 目标：OpenWrt 25.12.x，fw4/nftables，`apk` 包管理，LuCI 新式 JS；不得依赖 `luci-compat` 或 Lua。
- 包：`luci-app-clientmgr`，`LUCI_PKGARCH:=all`，`PKG_VERSION:=0.1.0`，`PKG_RELEASE:=1`，许可证 Apache-2.0；翻译包 `luci-i18n-clientmgr-zh-cn`（源字符串英文，zh_Hans 完整翻译）。
- 菜单：网络 → 客户端管理（`admin/network/clientmgr`）。
- 无常驻进程；页面关闭后不再有任何周期性工作。
- 只改动插件自己的东西：nft 表 `inet clientmgr`、tc block `40211`（上传/入向）和 `40212`（下载/出向）、IFB 设备 `cm-ifb-ul` / `cm-ifb-dl`、插件自己添加的 clsact。不得修改 fw4 表、OpenClash 规则、已有的他人 qdisc。唯一写入的外部配置是 `/etc/config/dhcp` 的 `config host`。
- 所有 tc/nft 命令只拼接规范化后的 MAC、数字和由系统读出的 CIDR，绝不拼接用户输入的字符串（备注名）。
- 限速单位 Mbps，允许小数，范围 0.1–10000；空值表示不限速。备注名最长 64 个字符。
- "上网流量"= 设备与局域网（所有本机提供 DHCPv4 的网络）以外地址之间的流量；经过 OpenClash 等透明代理的流量也算。
- 每个 rpc 方法都返回 `{ ok: true, data, warnings? }` 或 `{ ok: false, code, detail? }`，绝不抛出到 rpcd。
- 开发机是 Apple Silicon Mac（无 Docker、无 `gh`）。包编译只在 GitHub Actions 进行。涉及联网的命令（brew、下载镜像、QEMU 用户网络）需要在沙箱外运行。
- 不使用 SSH 连作者的路由器；真机测试由作者按清单执行。

## Review Focus

1. **端口上已有别人的 clsact/ingress qdisc（SQM、其他 QoS 插件）**：跳过该端口、返回警告 `W_PORT_BUSY`、绝不删除别人的 qdisc；清除时只删自己挂的。→ Task 6 单元测试 + Task 8 集成测试。
2. **Wi-Fi 重启（`wifi reload`）导致 `phy*-ap*` 接口重建**：5 秒内规则自动重新挂上、被拉黑设备重新封禁。→ Task 9 集成测试。
3. **设备没有 DHCP 租约 / 只有 IPv6 / 多个 IPv4**：仍然列出；IPv4 取邻居表里最新的一个；没有名字显示"未知设备"。→ Task 4 单元测试。
4. **DHCP host 段一个段里有多个 MAC、MAC 大小写或分隔符不同、用 `list mac`**：能正确匹配；修改多 MAC 共用的段时拒绝（`E_STATIC_SHARED`），提示去 DHCP 页面改。→ Task 5 单元测试。
5. **apply 中途有一条 tc/nft 命令失败**：配置照样保存，返回 `E_APPLY_FAILED` + 失败命令和错误输出，页面显示提示且仍可用；下次 apply 会重试。→ Task 8 单元测试。

---

## 文件结构

```
luci-app-clientmgr/                         (git 仓库根)
├── applications/luci-app-clientmgr/        (OpenWrt 包目录，feed 里的包)
│   ├── Makefile
│   ├── htdocs/luci-static/resources/
│   │   ├── clientmgr/util.js               纯前端工具：格式化、校验、错误文案
│   │   └── view/clientmgr/overview.js      页面
│   ├── po/templates/clientmgr.pot
│   ├── po/zh_Hans/clientmgr.po
│   └── root/
│       ├── etc/config/clientmgr
│       ├── etc/init.d/clientmgr
│       ├── etc/hotplug.d/iface/50-clientmgr
│       ├── etc/hotplug.d/net/50-clientmgr
│       ├── etc/uci-defaults/80-clientmgr
│       ├── usr/sbin/clientmgr              sh 包装：flock + ucode cli
│       ├── usr/share/clientmgr/cli.uc      apply | clear | sync
│       ├── usr/share/ucode/clientmgr/
│       │   ├── sys.uc        唯一接触系统的模块（uci/ubus/fs/exec）
│       │   ├── validate.uc   MAC/IP/CIDR/备注/速率校验（纯）
│       │   ├── netinfo.uc    局域网网络、端口、路由器地址、卸载状态
│       │   ├── devices.uc    合并各数据源得到设备列表（纯）
│       │   ├── dhcp.uc       静态租约的增删改
│       │   ├── shaper.uc     tc 命令生成 + 统计解析（纯）
│       │   ├── firewall.uc   nft 脚本生成（纯）
│       │   ├── wifi.uc       hostapd：频段、客户端、踢人、封禁
│       │   └── apply.uc      编排 apply / sync / clear，维护状态文件
│       ├── usr/share/ucode/luci/controller/clientmgr.uc   whoami（REMOTE_ADDR）
│       ├── usr/share/rpcd/ucode/clientmgr.uc              rpc 方法
│       ├── usr/share/rpcd/acl.d/luci-app-clientmgr.json
│       └── usr/share/luci/menu.d/luci-app-clientmgr.json
├── tests/
│   ├── lib/t.uc                   断言工具
│   ├── lib/fakesys.uc             假 sys
│   ├── unit/test_*.uc
│   ├── fixtures/                  ip/bridge/tc/ubus/dhcp 输出样本
│   ├── js/util.test.mjs           node:test
│   ├── run-unit.sh
│   ├── integration/*.sh           在虚拟机内运行
│   └── vm/{fetch,up,down,provision,deploy,ssh,topo,run-integration}.sh
├── tools/                         (gitignore) 本机编译的 ucode
├── .vm/                           (gitignore) 虚拟机镜像和日志
├── docs/dev-notes.md              Task 1 的实测结论
├── docs/testing/tr3000-checklist.md
├── .github/workflows/build.yml
├── README.md / README.zh-CN.md / LICENSE
```

## 共用的数据结构（所有任务都按这个名字和形状）

```
Network  = { name, l3dev, ports: [ifname], ip4, prefix4, cidr4, ip6: [addr], cidr6: [cidr],
             pool: { start: int, limit: int } }          // pool 来自 dhcp 段 start/limit
Device   = { mac, name, remark, hostname, ip, ip6: [], network,
             conn: 'wired'|'wifi-2.4g'|'wifi-5g'|'wifi-6g'|'wifi',
             signal: int|null, online: bool, is_router: bool,
             static: { ip, owned: bool, shared: bool }|null,
             blocked: bool, dl_mbps: number|null, ul_mbps: number|null,
             dl_bytes: int|null, ul_bytes: int|null }
DevCfg   = { mac, remark, blocked: bool, dl_mbps: number|null, ul_mbps: number|null }
State    = { ports: [ifname], slots: { mac: int }, banned: [mac],
             features: { shaper: bool, flower: bool, ifb: bool, hostapd: bool },
             offload: { sw: bool, hw: bool }, warnings: [{code, detail}], applied_at: int }
           // 存于 /tmp/clientmgr/state.json
```

`/etc/config/clientmgr`：

```
config globals 'globals'
	option enabled '1'

config device 'd_aabbccddeeff'     # 段名 = 'd_' + 去掉冒号的小写 MAC
	option mac 'aa:bb:cc:dd:ee:ff'
	option remark '小明的iPad'
	option blocked '0'
	option dl_mbps '10'
	option ul_mbps ''
```

错误/警告码（前端按码翻译，后端 `detail` 只放技术细节）：
`E_INVALID_MAC E_INVALID_IP E_IP_OUT_OF_SUBNET E_IP_RESERVED E_IP_STATIC_CONFLICT E_STATIC_SHARED E_STATIC_FOREIGN E_DEVICE_NO_NETWORK E_INVALID_REMARK E_INVALID_RATE E_SELF_BLOCK E_ROUTER_BLOCK E_HW_OFFLOAD E_NO_SHAPER E_NOT_WIFI E_HOSTAPD E_APPLY_FAILED E_INTERNAL W_IP_IN_USE W_IP_OUTSIDE_POOL W_PORT_BUSY W_ALLOWLIST W_HW_OFFLOAD_STATS`

---

### Task 1: 开发环境与实测结论

先把会影响后面设计的事实在真实 OpenWrt 25.12.6 上确认，结果写进 `docs/dev-notes.md`。

**Files:**
- Create: `.gitignore`（`tools/`、`.vm/`）、`tests/vm/{fetch,up,down,provision,ssh,deploy}.sh`、`tests/lib/t.uc`、`tests/run-unit.sh`、`tests/unit/test_smoke.uc`、`docs/dev-notes.md`

**Interfaces:**
- Produces: `tests/run-unit.sh`（运行 `tests/unit/test_*.uc`，任一失败则退出码非 0）；`tests/lib/t.uc` 导出 `eq(actual, expected, msg)`、`ok(cond, msg)`、`done()`（按 `%J` 深比较，`done()` 打印汇总并在有失败时 `exit(1)`）；`tests/vm/ssh.sh <cmd>`；`tests/vm/deploy.sh`（把 `applications/luci-app-clientmgr/root/` 和 `htdocs/` 同步进虚拟机并 `service rpcd restart`）。

- [ ] **Step 1: 本机编译 ucode**（沙箱外）：`brew install cmake json-c`；克隆 `https://github.com/jow-/ucode` 并检出 `b885dd0f`（与 25.12.6 一致）；cmake 关闭 `UBUS_SUPPORT UCI_SUPPORT ULOOP_SUPPORT NL80211_SUPPORT RTNL_SUPPORT`，安装到 `tools/ucode/`。
  验证：`tools/ucode/bin/ucode -e 'print(sprintf("%J", {a:1}), "\n")'` 输出 `{ "a": 1 }`。
- [ ] **Step 2: 写 `t.uc`、`run-unit.sh`、`test_smoke.uc`**（`eq(1+1, 2)`），`run-unit.sh` 用 `-L 'applications/luci-app-clientmgr/root/usr/share/ucode/*.uc' -L 'tests/lib/*.uc'`。
  验证：`tests/run-unit.sh` 输出 `1 passed, 0 failed`，退出码 0；把断言改错后退出码 1。
- [ ] **Step 3: 虚拟机脚本**（沙箱外）。`fetch.sh` 下载 `https://downloads.openwrt.org/releases/25.12.6/targets/armsr/armv8/` 下的 `*-generic-ext4-combined-efi.img.gz` 并校验 sha256；`up.sh` 用 `qemu-system-aarch64 -M virt -accel hvf -cpu host -m 512 -smp 2 -bios /opt/homebrew/share/qemu/edk2-aarch64-code.fd`，第一块网卡 `-netdev user,id=lan,net=192.168.1.0/24,host=192.168.1.2,hostfwd=tcp:127.0.0.1:2222-192.168.1.1:22,hostfwd=tcp:127.0.0.1:8080-192.168.1.1:80`，第二块 `-netdev user,id=wan`，串口日志到 `.vm/console.log`，后台运行；`provision.sh` 等待 SSH 后 `apk update && apk add kmod-sched-core kmod-sched-flower kmod-ifb tc-tiny ip-bridge kmod-veth kmod-mac80211-hwsim wpad-basic-mbedtls wpa-supplicant-basic iw`（包名不存在时记录到 dev-notes 并换成实际名字）。
  验证：`tests/vm/ssh.sh 'cat /etc/openwrt_release | grep RELEASE'` 输出 `DISTRIB_RELEASE='25.12.6'`。
- [ ] **Step 4: 在虚拟机里逐项实测并记录到 `docs/dev-notes.md`**，每项写"命令 / 结果 / 结论"：
  1. `tc-tiny` 能否 `tc filter add block 40211 protocol all prio 300 flower src_mac 02:00:00:00:00:01 action gact ok` 和 `tc -s -j filter show block 40211`。不能则改用 `tc-full`，后面 Makefile 依赖跟着改。
  2. shared block：`tc qdisc add dev eth0 clsact ingress_block 40211 egress_block 40212` 是否可行；`skbedit priority 1:101 pipe mirred egress redirect dev cm-ifb-dl` 能否让 HTB 按 priority 入类。
  3. 开启 fw4 软件流量卸载（`uci set firewall.@defaults[0].flow_offloading=1`）后，转发流量是否仍经过网桥成员端口的 tc egress / ingress（看计数器增长）。
  4. hostapd（hwsim 起一个 AP）：`ubus call hostapd.<if> del_client '{"addr":"…","reason":5,"deauth":true,"ban_time":2000000000}'` 后站点能否重连；再用 `ban_time: 0` 能否解除封禁。
  5. LuCI ucode 控制器：`menu.d` 里 `action: {type: "function", module: "luci.controller.clientmgr", function: "whoami"}` 是否可用，函数里如何拿到 `REMOTE_ADDR` 并输出 JSON（`http.getenv`、`http.prepare_content`、`http.write_json` 的实际可用写法）。
  6. `bridge -j fdb show br br-lan` 的 JSON 字段名（判断有线设备在线用）。
  7. `ubus call network.interface dump` 和 `ip -j neigh show` 的字段，存一份到 `tests/fixtures/`。
  结论若与本计划的假设不同，在 dev-notes 里写明"计划改动"，后续任务按 dev-notes 执行。
- [ ] **Step 5: Commit** `git commit -m "chore: dev environment, VM and platform findings"`

---

### Task 2: 包骨架 + 校验模块

**Files:**
- Create: `applications/luci-app-clientmgr/Makefile`、`root/etc/config/clientmgr`、`root/usr/share/ucode/clientmgr/validate.uc`
- Test: `tests/unit/test_validate.uc`

**Interfaces:**
- Produces（`clientmgr.validate`）：
  - `normMac(s) -> string|null`：接受 `AA-BB-…`、`aabb.ccdd.eeff`、大小写，输出小写冒号格式；全零、组播（首字节最低位为 1）返回 null。
  - `parseIp4(s) -> int|null`，`ip4Str(n) -> string`
  - `cidr4(ip, prefix) -> { net: int, bcast: int, prefix: int, str: string }`
  - `inCidr4(ipStr, cidrStr) -> bool`
  - `checkRemark(s) -> { ok, value?, code? }`：去首尾空白；去掉控制字符；>64 字符 → `E_INVALID_REMARK`；空串合法（表示清除）。
  - `checkMbps(v) -> { ok, value?: number|null, code? }`：`null`/`''` → `value:null`；数字或数字字符串，0.1–10000；否则 `E_INVALID_RATE`。
  - `checkStaticIp(ipStr, net: Network, ctx) -> { ok, code?, warnings: [code] }`，`ctx = { mac, routerIps: [str], statics: [{mac, ip}], inUse: [{mac, ip}] }`。
  - `sectionName(mac) -> 'd_' + hex`

- [ ] **Step 1: 写失败的测试** `tests/unit/test_validate.uc`：

```
eq(normMac('AA-BB-CC-DD-EE-FF'), 'aa:bb:cc:dd:ee:ff');
eq(normMac('aabb.ccdd.eeff'), 'aa:bb:cc:dd:ee:ff');
eq(normMac('00:00:00:00:00:00'), null);
eq(normMac('01:00:5e:00:00:01'), null);
eq(normMac('zz:bb:cc:dd:ee:ff'), null);
eq(inCidr4('192.168.1.23', '192.168.1.0/24'), true);
eq(inCidr4('192.168.2.1', '192.168.1.0/24'), false);
eq(checkRemark('  客厅电视 ').value, '客厅电视');
eq(checkRemark("a\nb\u0007").value, 'ab');
eq(checkRemark(repeat('x', 65)).code, 'E_INVALID_REMARK');
eq(checkRemark("'; rm -rf / #").value, "'; rm -rf / #");   // 原样保存，绝不进命令
eq(checkMbps('').value, null);
eq(checkMbps('2.5').value, 2.5);
eq(checkMbps('0.05').code, 'E_INVALID_RATE');
eq(checkMbps('10001').code, 'E_INVALID_RATE');
eq(checkMbps('10abc').code, 'E_INVALID_RATE');
// net = { cidr4:'192.168.1.0/24', ip4:'192.168.1.1', prefix4:24, pool:{start:100, limit:150} }
eq(checkStaticIp('192.168.2.5', net, ctx).code, 'E_IP_OUT_OF_SUBNET');
eq(checkStaticIp('192.168.1.0', net, ctx).code, 'E_IP_RESERVED');
eq(checkStaticIp('192.168.1.255', net, ctx).code, 'E_IP_RESERVED');
eq(checkStaticIp('192.168.1.1', net, ctx).code, 'E_IP_RESERVED');
eq(checkStaticIp('192.168.1.30', net, {...ctx, statics:[{mac:'02:00:00:00:00:99', ip:'192.168.1.30'}]}).code, 'E_IP_STATIC_CONFLICT');
eq(checkStaticIp('192.168.1.30', net, {...ctx, statics:[{mac:ctx.mac, ip:'192.168.1.30'}]}).ok, true); // 自己的不算冲突
eq(checkStaticIp('192.168.1.40', net, {...ctx, inUse:[{mac:'02:00:00:00:00:98', ip:'192.168.1.40'}]}).warnings, ['W_IP_IN_USE','W_IP_OUTSIDE_POOL']);
eq(checkStaticIp('192.168.1.120', net, ctx).warnings, []);
eq(sectionName('aa:bb:cc:dd:ee:ff'), 'd_aabbccddeeff');
```

- [ ] **Step 2: 运行** `tests/run-unit.sh`，预期 FAIL（模块不存在）。
- [ ] **Step 3: 实现 `validate.uc`**；池范围 = `net + pool.start` 到 `net + pool.start + pool.limit - 1`。
- [ ] **Step 4: 写 Makefile 和默认配置。** Makefile：`LUCI_TITLE:=Client device manager`，`LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +ucode-mod-uci +ucode-mod-ubus +ucode-mod-fs +firewall4 +flock +ip-bridge +kmod-sched-core +kmod-sched-flower +kmod-ifb +tc-tiny`（按 dev-notes 结论替换 tc 包），`LUCI_PKGARCH:=all`，`include $(TOPDIR)/feeds/luci/luci.mk`；`define Package/luci-app-clientmgr/conffiles` 列 `/etc/config/clientmgr`；`prerm` 执行 `/etc/init.d/clientmgr stop; /etc/init.d/clientmgr disable`（`IPKG_INSTROOT` 非空时跳过）。
- [ ] **Step 5: 运行** `tests/run-unit.sh`，预期全部 PASS。
- [ ] **Step 6: Commit** `feat: package skeleton and validation module`

---

### Task 3: sys 与 netinfo

**Files:**
- Create: `root/usr/share/ucode/clientmgr/sys.uc`、`netinfo.uc`、`tests/lib/fakesys.uc`
- Test: `tests/unit/test_netinfo.uc`、fixtures：`ifdump.json`、`dhcp.uci.json`、`firewall.uci.json`、`brif_br-lan.txt`、`ip6addr.json`

**Interfaces:**
- Produces（`clientmgr.sys`，真实实现，单测不加载）：`sys = { uciGetAll(config) -> {section: {...}}, uciSet(config, section, opt, val), uciAdd(config, type, name?) -> name, uciDelete(config, section, opt?), uciCommit(config), ubus(obj, method, args) -> {res, err}, ubusList(pattern) -> [str], exec(argv: [str], stdin?) -> {code, stdout, stderr}, readFile(path) -> str|null, writeFile(path, str) -> bool, listDir(path) -> [str]|null, nowMs() -> int }`。`exec` 用 argv 数组，不经 shell。
- Produces（`tests/lib/fakesys.uc`）：`fakesys(fixtures: object) -> sys`，未定义的调用返回空结果并记录在 `sys.calls`（数组，元素 `[name, ...args]`），`exec` 的返回按 `fixtures.exec[argv.join(' ')]` 查表，缺省 `{code:0, stdout:'', stderr:''}`。
- Produces（`clientmgr.netinfo`）：
  - `lanNetworks(sys) -> [Network]`：`dhcp` 配置里 `type=='dhcp'`、`ignore!='1'`、`dhcpv4!='disabled'` 的段，用 `network.interface dump` 找到对应接口的 `l3_device`、IPv4、IPv6 地址；`ports` = `/sys/class/net/<l3dev>/brif/` 下的名字，不是网桥则 `[l3dev]`；`cidr6` 来自该接口的 IPv6 前缀（含 ULA 和下发前缀，去重）。没有 IPv4 的接口跳过。
  - `routerMacs(sys, nets) -> [mac]`：各 `l3dev` 和 `ports` 的 `/sys/class/net/*/address`。
  - `offloadState(sys) -> { sw: bool, hw: bool }`：`firewall` 配置 `defaults` 段 `flow_offloading`、`flow_offloading_hw`。
  - `localCidrs(nets) -> { v4: [cidr], v6: [cidr] }`：所有网络的 `cidr4`/`cidr6`，外加固定的 `fe80::/10`。

- [ ] **Step 1: 写失败测试**：两个网络（`lan` 网桥含 `lan1 phy0-ap0 phy1-ap0`；`guest` 非网桥 `br-guest` 无成员→`ports:['br-guest']`）、一个 `ignore=1` 的 `wan` 段被排除；断言：

```
eq(map(nets, n => n.name), ['lan', 'guest']);
eq(nets[0].ports, ['lan1', 'phy0-ap0', 'phy1-ap0']);
eq(nets[0].cidr4, '192.168.1.0/24');
eq(nets[0].pool, { start: 100, limit: 150 });
eq(nets[0].cidr6, ['fd12:3456:789a::/64', '2408:8000:1:2::/64']);
eq(offloadState(fs).sw, true); eq(offloadState(fs).hw, false);
eq(localCidrs(nets).v6[length(localCidrs(nets).v6) - 1], 'fe80::/10');
// dhcp 段 start/limit 缺省时用 OpenWrt 默认值 100/150
```

- [ ] **Step 2: 运行**，预期 FAIL。
- [ ] **Step 3: 实现** `netinfo.uc` 与 `fakesys.uc`；`sys.uc` 只写实现，不做单测（Task 8 集成测试覆盖）。
- [ ] **Step 4: 运行**，预期 PASS。
- [ ] **Step 5: Commit** `feat: network discovery`

---

### Task 4: 设备列表合并

**Files:**
- Create: `root/usr/share/ucode/clientmgr/devices.uc`
- Test: `tests/unit/test_devices.uc`、fixtures：`neigh.json`、`fdb.json`、`dhcp.leases`、`wifi_clients.json`

**Interfaces:**
- Consumes：`Network`（Task 3）、`normMac`（Task 2）。
- Produces（`clientmgr.devices`，纯函数）：
  - `parseLeases(text) -> [{mac, ip, hostname}]`（`*` 主机名视为空）
  - `merge(input) -> [Device]`，`input = { nets, neigh: [ip -j neigh 对象], fdb: [bridge -j fdb 对象], leases, wifi: {mac: {band, signal}}, statics: [{mac, ip, name, owned, shared}], cfg: [DevCfg], routerMacs: [mac], counters: {mac: {dl_bytes, ul_bytes}} }`
  - 规则：
    - 设备集合 = 在线设备 ∪ `cfg` 里的 MAC ∪ `statics` 里的 MAC；排除 `routerMacs`。
    - 在线：在 `wifi` 中；或邻居状态为 `REACHABLE|DELAY|PROBE`；或状态为 `STALE` 且 MAC 出现在 `fdb` 的非永久项中（网桥）/ 所在网络不是网桥。
    - `ip`：同一 MAC 有多个 IPv4 时，优先非 `STALE` 的，其次租约里的；`ip6` 收集非 `fe80::` 地址。离线设备 `ip` 取静态 IP 或租约 IP。
    - `network`：IPv4 所在网络名；离线且只有静态 IP 时按静态 IP 判断。
    - `name`：`remark` > 静态租约 `name` > 租约 `hostname` > `''`。
    - `conn`：在 `wifi` 中则 `'wifi-' + band`（band 未知为 `'wifi'`），否则 `'wired'`。
    - `dl_bytes/ul_bytes` 来自 `counters`，没有则 `null`。
    - 排序：在线优先，再按 IPv4 数值升序，无 IP 的按 MAC。

- [ ] **Step 1: 写失败测试**，覆盖：

```
// A: Wi-Fi 5G 在线，有租约有备注 → name=备注, conn='wifi-5g', signal=-55
// B: 有线 REACHABLE，无租约无备注（设备自设静态 IP）→ name='', ip 来自邻居表
// C: 有线 STALE 且不在 fdb → online=false
// D: 只有 IPv6 邻居项 → ip=null, ip6=['2408:8000:1:2::50'], 仍列出
// E: 同一 MAC 两个 IPv4，一个 STALE 一个 REACHABLE → 取 REACHABLE 的
// F: 只在 cfg 里（blocked=1）且离线 → online=false, blocked=true
// G: 路由器自己的 MAC 出现在邻居表 → 不出现在结果里
eq(byMac['A'].name, '小明的iPad'); eq(byMac['A'].conn, 'wifi-5g');
eq(byMac['B'].name, ''); eq(byMac['B'].ip, '192.168.1.50');
eq(byMac['C'].online, false);
eq(byMac['D'].ip, null); eq(byMac['D'].ip6, ['2408:8000:1:2::50']);
eq(byMac['E'].ip, '192.168.1.61');
eq(byMac['F'].blocked, true); eq(byMac['F'].online, false);
eq(byMac['G'], null);
eq(map(list, d => d.online), [true, true, true, true, false, false]); // 在线在前
```

- [ ] **Step 2: 运行**，预期 FAIL。
- [ ] **Step 3: 实现** `devices.uc`。
- [ ] **Step 4: 运行**，预期 PASS。
- [ ] **Step 5: Commit** `feat: device list merging`

---

### Task 5: 静态租约

**Files:**
- Create: `root/usr/share/ucode/clientmgr/dhcp.uc`
- Test: `tests/unit/test_dhcp.uc`

**Interfaces:**
- Consumes：`sys`、`fakesys`（Task 3），`normMac`、`checkStaticIp`（Task 2）。
- Produces（`clientmgr.dhcp`）：
  - `statics(sys) -> [{mac, ip, name, section, owned, shared}]`：遍历 `dhcp` 的 `host` 段，`mac` 可能是空格分隔字符串或数组，逐个规范化；一个段有多个 MAC 时每个都输出且 `shared=true`；`owned = (section.clientmgr == '1')`。
  - `setStatic(sys, mac, ip, name) -> { ok, code?, section? }`：已有该 MAC 的段 → 若 `shared` 返回 `E_STATIC_SHARED`，否则改 `ip`（`name` 为空时不动原名）；没有 → 新建 `host` 段，设 `mac ip name`，`clientmgr='1'`。之后 `uciCommit('dhcp')` 并 `exec(['/etc/init.d/dnsmasq','reload'])`。
  - `clearStatic(sys, mac, deleteForeign: bool) -> { ok, code?, foreign?: bool }`：插件的段直接删；他人段且 `deleteForeign` 为假 → 返回 `{ok:false, code:'E_STATIC_FOREIGN', foreign:true}`（前端据此询问）；为真则删。
  - `removeOwned(sys) -> int`：删除所有 `clientmgr='1'` 的段，返回个数。
  - `dnsmasq` hostname 写入前去掉不合法字符（只留字母数字和 `-`），备注名为中文时 `name` 留空。

- [ ] **Step 1: 写失败测试**：

```
// fixture: host1 mac='AA:BB:CC:00:00:01' ip=.20 (他人)；host2 mac='aa:bb:cc:00:00:02 aa:bb:cc:00:00:03' (共用)；
//          host3 list mac ['aa:bb:cc:00:00:04'] clientmgr='1'
eq(length(statics(fs)), 4);
eq(filter(statics(fs), s => s.mac == 'aa:bb:cc:00:00:02')[0].shared, true);
eq(setStatic(fs, 'aa:bb:cc:00:00:03', '192.168.1.33', '').code, 'E_STATIC_SHARED');
eq(setStatic(fs, 'AA-BB-CC-00-00-01', '192.168.1.21', '').ok, true);   // 改他人段的 ip，不新建
eq(fs.uci.dhcp.host1.ip, '192.168.1.21');
eq(setStatic(fs, 'aa:bb:cc:00:00:05', '192.168.1.55', 'TV-Living').ok, true); // 新建且 clientmgr=1
eq(clearStatic(fs, 'aa:bb:cc:00:00:01', false).code, 'E_STATIC_FOREIGN');
eq(clearStatic(fs, 'aa:bb:cc:00:00:04', false).ok, true);
ok(index(map(fs.calls, c => join(' ', c[1] ?? [])), '/etc/init.d/dnsmasq reload') >= 0);
eq(removeOwned(fs), 1);  // 只剩新建的 00:05
```

- [ ] **Step 2–4**：运行失败 → 实现 → 运行通过。
- [ ] **Step 5: Commit** `feat: static lease management`

---

### Task 6: tc 规则生成与统计解析

**Files:**
- Create: `root/usr/share/ucode/clientmgr/shaper.uc`
- Test: `tests/unit/test_shaper.uc`、fixtures：`tc_filter_block40211.json`、`tc_filter_block40212.json`、`tc_qdisc_show.json`

**Interfaces:**
- Produces（`clientmgr.shaper`，纯函数）：
  - 常量：`BLOCK_UL = 40211`、`BLOCK_DL = 40212`、`IFB_UL = 'cm-ifb-ul'`、`IFB_DL = 'cm-ifb-dl'`
  - `assignSlots(prev: {mac:int}, macs: [mac]) -> {mac:int}`：保留已有编号，新 MAC 取最小未用编号，从 1 开始；不在 `macs` 里的删除。上限 4000，超出的 MAC 不分配（返回中缺席，调用方产生警告）。
  - `portsUsable(qdiscJson, ports) -> { usable: [ifname], busy: [ifname] }`：端口已有 `clsact`/`ingress` qdisc 且其 `ingress_block`/`egress_block` 不是我们的 → busy。
  - `buildAll(input) -> [string]`（`tc -batch` 行），`input = { ports, cidrs: {v4, v6}, devices: [{mac, slot, blocked, dl_mbps, ul_mbps}], shaping: bool }`：
    - 每个 usable 端口：`qdisc replace dev P clsact ingress_block 40211 egress_block 40212`（端口已挂我们的就不重复）。
    - 两个 block 先 `filter del block N`（全清）再加：
      - prio 100：被拉黑设备 → ingress block `flower src_mac M action drop`；egress block `flower dst_mac M action drop`（同时在 L2 阻断经 CPU 转发的局域网互访，无需额外的 bridge nft 表）。
      - prio 200：局域网排除 → ingress block `protocol ip flower dst_ip C action ok`、`protocol ipv6 flower dst_ip C action ok`；egress block 同样用 `src_ip`；外加 egress `flower dst_mac 01:00:00:00:00:00/01:00:00:00:00:00 action ok`，ingress 同样匹配 `dst_mac` 组播/广播。
      - prio 300：每个有编号的设备，`handle <slot>`：未限速 → `flower src_mac M action gact ok`（ingress）/ `dst_mac M`（egress）；限速且 `shaping` 为真 → `action skbedit priority 1:<hex(0x100+slot)> pipe action mirred egress redirect dev cm-ifb-ul|dl`。
    - `shaping` 为真且有限速设备时：IFB 两个设备上 `qdisc replace root handle 1: htb default fff0`、`class 1:fff0 htb rate 10gbit`、每个限速设备 `class 1:<hex(0x100+slot)> htb rate <kbit>kbit ceil <kbit>kbit` + 叶子 `fq_codel`。`kbit = round(mbps * 1000)`。IFB 设备本身的创建/启用由 apply 用 `ip link` 完成，不在 batch 里。
  - `buildSync(devices) -> [string]`：只为新编号的设备加 prio 300 的计数 filter（不清空 block）。
  - `teardown(ports) -> [string]`：对 `ports` 执行 `qdisc del dev P clsact`；删除两个 IFB 的 root qdisc。
  - `parseStats(jsonUl, jsonDl) -> { mac: { ul_bytes, dl_bytes } }`：取 prio 300 的 flower filter，按 `keys.src_mac`/`keys.dst_mac` 汇总第一个 action 的 `stats.bytes`。

- [ ] **Step 1: 写失败测试**：

```
eq(assignSlots({ 'a': 1, 'b': 2 }, ['b', 'c']), { 'b': 2, 'c': 1 });
let pu = portsUsable(qdiscFixture, ['lan1', 'phy0-ap0', 'eth9']);  // eth9 上挂着 SQM 的 ingress
eq(pu.busy, ['eth9']); eq(pu.usable, ['lan1', 'phy0-ap0']);
let lines = buildAll({ ports:['lan1'], cidrs:{ v4:['192.168.1.0/24'], v6:['fe80::/10'] },
  devices:[ {mac:'02:00:00:00:00:01', slot:1, blocked:false, dl_mbps:10, ul_mbps:2.5},
            {mac:'02:00:00:00:00:02', slot:2, blocked:true, dl_mbps:null, ul_mbps:null} ], shaping:true });
ok(index(lines, 'qdisc replace dev lan1 clsact ingress_block 40211 egress_block 40212') >= 0);
ok(index(lines, 'filter add block 40211 protocol all prio 100 flower src_mac 02:00:00:00:00:02 action drop') >= 0);
ok(index(lines, 'filter add block 40212 protocol ip prio 200 flower src_ip 192.168.1.0/24 action ok') >= 0);
ok(index(lines, 'filter add block 40212 protocol all prio 300 handle 1 flower dst_mac 02:00:00:00:00:01 action skbedit priority 1:101 pipe action mirred egress redirect dev cm-ifb-dl') >= 0);
ok(index(lines, 'class replace dev cm-ifb-dl parent 1: classid 1:101 htb rate 10000kbit ceil 10000kbit') >= 0);
ok(index(lines, 'class replace dev cm-ifb-ul parent 1: classid 1:101 htb rate 2500kbit ceil 2500kbit') >= 0);
// shaping=false 时限速设备退化为计数 filter，且没有任何 htb 行
eq(length(filter(buildAll({...input, shaping:false}), l => index(l, 'htb') >= 0)), 0);
eq(teardown(['lan1']), ['qdisc del dev lan1 clsact', 'qdisc del dev cm-ifb-ul root', 'qdisc del dev cm-ifb-dl root']);
eq(parseStats(ulFix, dlFix)['02:00:00:00:00:01'], { ul_bytes: 12345, dl_bytes: 67890 });
```

  （fixture 用 Task 1 在虚拟机里抓的真实 `tc -s -j` 输出。）
- [ ] **Step 2–4**：运行失败 → 实现 → 运行通过。
- [ ] **Step 5: Commit** `feat: tc rule generation and stats parsing`

---

### Task 7: nft 兜底规则与 Wi-Fi 操作

**Files:**
- Create: `root/usr/share/ucode/clientmgr/firewall.uc`、`wifi.uc`
- Test: `tests/unit/test_firewall.uc`、`tests/unit/test_wifi.uc`、fixtures：`ubus_list_hostapd.txt`、`hostapd_get_status_*.json`、`hostapd_get_clients_*.json`、`wireless.uci.json`

**Interfaces:**
- Produces（`clientmgr.firewall`）：
  - `ruleset(blockedMacs: [mac]) -> string`：可直接 `nft -f -` 执行、幂等：先 `table inet clientmgr {}` 再 `delete table inet clientmgr`，再定义表：`set blocked { type ether_addr; elements = {…} }`（空集合时省略 elements），`chain pre { type filter hook prerouting priority -300; policy accept; ether saddr @blocked drop }`。
  - `teardown() -> string`：`table inet clientmgr {}\ndelete table inet clientmgr\n`。
- Produces（`clientmgr.wifi`）：
  - `BAN_MS = 2000000000`
  - `apIfaces(sys) -> [{ obj: 'hostapd.phy0-ap0', ifname, band: '2.4g'|'5g'|'6g'|null, ssid, macfilter: 'allow'|'deny'|'disable', maclist: [mac] }]`：`ubusList('hostapd.*')`，`get_status` 的 `freq` 换算频段（<3000 → 2.4g，<5950 → 5g，否则 6g），`wireless` 配置按 `ifname` 或 `device+ssid` 对上 `macfilter/maclist`，对不上则 `disable`。
  - `clients(sys, ifaces) -> { mac: { band, signal, obj } }`：`get_clients`。
  - `ban(sys, ifaces, mac) -> { ok, failed: [obj] }`：每个接口 `del_client {addr, reason:5, deauth:true, ban_time:BAN_MS}`。
  - `unban(sys, ifaces, mac)`：同上 `ban_time: 0`（以 dev-notes 实测为准）。
  - `kick(sys, ifaces, mac) -> { ok, code? }`：仅在该设备已关联的接口上 `del_client {addr, reason:5, deauth:true, ban_time:0}`；不在任何接口上 → `E_NOT_WIFI`。
  - `allowListConflicts(ifaces, mac) -> [ssid]`：`macfilter=='allow'` 且 `maclist` 含该 MAC 的接口 SSID。

- [ ] **Step 1: 写失败测试**：

```
eq(ruleset([]), "table inet clientmgr {}\ndelete table inet clientmgr\ntable inet clientmgr {\n\tset blocked {\n\t\ttype ether_addr\n\t}\n\tchain pre {\n\t\ttype filter hook prerouting priority -300; policy accept;\n\t\tether saddr @blocked drop\n\t}\n}\n");
ok(index(ruleset(['02:00:00:00:00:02']), 'elements = { 02:00:00:00:00:02 }') >= 0);
let ifs = apIfaces(fs);
eq(map(ifs, i => i.band), ['2.4g', '5g']);
eq(ifs[1].macfilter, 'allow');
eq(clients(fs, ifs)['02:00:00:00:00:0a'], { band: '5g', signal: -55, obj: 'hostapd.phy1-ap0' });
ban(fs, ifs, '02:00:00:00:00:0a');
eq(length(filter(fs.calls, c => c[0] == 'ubus' && c[2] == 'del_client' && c[3].ban_time == 2000000000)), 2); // 两个接口都封
eq(kick(fs, ifs, '02:00:00:00:00:77').code, 'E_NOT_WIFI');
eq(allowListConflicts(ifs, '02:00:00:00:00:0a'), ['Home-5G']);
// ubus 调用失败的接口出现在 failed 里，其余接口照常执行
```

- [ ] **Step 2–4**：运行失败 → 实现 → 运行通过。
- [ ] **Step 5: Commit** `feat: nft fallback rules and hostapd operations`

---

### Task 8: apply 编排、CLI、开机与热插拔

**Files:**
- Create: `root/usr/share/ucode/clientmgr/apply.uc`、`root/usr/share/clientmgr/cli.uc`、`root/usr/sbin/clientmgr`、`root/etc/init.d/clientmgr`、`root/etc/hotplug.d/iface/50-clientmgr`、`root/etc/hotplug.d/net/50-clientmgr`、`root/etc/uci-defaults/80-clientmgr`
- Test: `tests/unit/test_apply.uc`、`tests/vm/topo.sh`、`tests/integration/test_apply.sh`、`tests/vm/run-integration.sh`

**Interfaces:**
- Consumes：Task 2–7 全部导出。
- Produces（`clientmgr.apply`）：
  - `readCfg(sys) -> [DevCfg]`
  - `loadState(sys) -> State`（文件不存在返回空 State）、`saveState(sys, State)`
  - `applyAll(sys) -> { ok, code?, detail?, warnings: [{code, detail}], state }`：
    1. 网络、卸载状态、端口；`portsUsable` 的 busy → `W_PORT_BUSY`（detail=端口名）。
    2. 功能探测：`tc` 可执行；`ip link add cm-ifb-ul type ifb`（已存在视为成功）并 `ip link set … up`，失败 → `features.ifb=false`。
    3. 需要编号的 MAC = 在线设备 ∪ cfg 中拉黑或限速的设备；`assignSlots`。
    4. `shaping = features.ifb && features.flower && !offload.hw`；`offload.hw` 为真时警告 `W_HW_OFFLOAD_STATS`。
    5. 执行：上次 `state.ports` 中已不存在或已不可用的端口先 teardown；`exec(['tc','-force','-batch','-'], lines)`；`exec(['nft','-f','-'], ruleset)`；Wi-Fi：拉黑的 `ban`，`state.banned` 中已不再拉黑的 `unban`。
    6. 任一步失败：继续执行其余步骤，最后返回 `{ok:false, code:'E_APPLY_FAILED', detail:'<命令>: <stderr 前 500 字>'}`；状态照样保存。
    7. 第一次 flower 命令失败（`stderr` 含 `flower`/`Unknown filter`）时 `features.flower=false`，用不含 flower 的路径重跑：只保留 nft 拉黑。
  - `syncOnline(sys, onlineMacs) -> State`：新 MAC 分配编号并执行 `buildSync`，不清空计数器。
  - `counters(sys) -> { mac: { ul_bytes, dl_bytes } }`
  - `clearAll(sys, removeStatic: bool) -> { ok, removed_static: int }`：teardown（`state.ports` ∪ 当前所有挂着 block 40211 的端口）、删除两个 IFB、`nft` teardown、对 `state.banned` 全部 `unban`、删除状态文件；`removeStatic` 为真时 `dhcp.removeOwned`。
- Produces（CLI）：`/usr/sbin/clientmgr apply|sync|clear [--remove-static]`，sh 包装 `exec flock /var/lock/clientmgr.lock ucode /usr/share/clientmgr/cli.uc "$@"`；退出码 0 成功，1 有错误（错误 JSON 打印到 stdout）。
- `init.d`：`START=99`、`USE_PROCD=1`；`start_service` → `clientmgr apply`；`stop_service` → `clientmgr clear`；`reload_service` → `clientmgr apply`；`service_triggers` 加 `procd_add_reload_trigger clientmgr`。
- hotplug：`iface` 里 `ifup`/`ifupdate` 且接口是局域网网络之一；`net` 里 `add` 且设备名匹配 `phy*-ap*|wlan*` 或属于局域网网桥 → `(sleep 3; /usr/sbin/clientmgr apply) >/dev/null 2>&1 &`。
- `uci-defaults/80-clientmgr`：`/etc/init.d/clientmgr enable`，清 LuCI 缓存，`exit 0`。

- [ ] **Step 1: 单元测试（fakesys）**：

```
// 正常：两个端口、一台限速、一台拉黑
let r = applyAll(fs);
eq(r.ok, true);
ok(length(filter(fs.calls, c => c[0]=='exec' && c[1][0]=='tc')) == 1);           // 一次 batch
ok(length(filter(fs.calls, c => c[0]=='exec' && c[1][0]=='nft')) == 1);
// 硬件卸载开启：没有 htb，警告 W_HW_OFFLOAD_STATS，计数 filter 仍在
eq(map(applyAll(fsHw).warnings, w => w.code), ['W_HW_OFFLOAD_STATS']);
// tc batch 失败：ok=false, code=E_APPLY_FAILED，nft 仍被执行，state 文件仍被写
let rf = applyAll(fsTcFail);
eq(rf.code, 'E_APPLY_FAILED'); ok(index(rf.detail, 'tc') == 0);
ok(length(filter(fsTcFail.calls, c => c[0]=='exec' && c[1][0]=='nft')) == 1);
ok(fsTcFail.files['/tmp/clientmgr/state.json'] != null);
// 端口被 SQM 占用：W_PORT_BUSY，且没有任何针对该端口的 qdisc del
// 之前拉黑现已解除：对该 MAC 调用 unban
// clearAll：只对 state.ports 和挂着 40211 的端口 del clsact
```

- [ ] **Step 2–4**：运行失败 → 实现 `apply.uc` → 通过。
- [ ] **Step 5: 写 CLI、init.d、hotplug、uci-defaults。**
- [ ] **Step 6: 虚拟机拓扑 `tests/vm/topo.sh`**（在虚拟机里执行，幂等）：netns `c1`（veth `c1h` 加入 `br-lan`，netns 端 MAC `02:00:00:00:00:c1`，`udhcpc` 拿地址）；netns `srv`（veth `srvr` 作为新接口 `srvnet`，`203.0.113.1/24`，加入 `wan` 区域；netns 端 `203.0.113.2`，用 `uhttpd -p 203.0.113.2:80 -h /tmp/www` 提供 20MB 的 `big.bin`）。
- [ ] **Step 7: 集成测试 `tests/integration/test_apply.sh`**（通过 `run-integration.sh` = deploy + topo + 逐个执行），断言：
  1. `clientmgr apply` 后 `tc qdisc show dev c1h` 含 `clsact`，`nft list table inet clientmgr` 成功。
  2. 不限速时 `c1` 下载 `big.bin` 后，计数器 `dl_bytes` ≥ 20000000。
  3. 设下载 8 Mbps：下载耗时对应的速率在 7.2–8.8 Mbps。
  4. 打开软件流量卸载（`flow_offloading=1`，`fw4 reload`）后重复 3，结果仍在区间内。
  5. 拉黑 `c1`：`c1` 访问 `203.0.113.2` 和 `192.168.1.1` 都超时；解除后恢复。
  6. 在 `c1h` 上预先挂一个 `ingress` qdisc 模拟 SQM → apply 返回 `W_PORT_BUSY`，该 qdisc 仍在；删除后再 apply 恢复。
  7. `clientmgr clear` 后：`tc qdisc show` 里没有 block 40211，`ip link show cm-ifb-ul` 失败，`nft list table inet clientmgr` 失败，fw4 表不变（比较 clear 前后 `nft list table inet fw4` 的哈希）。
  8. 重启虚拟机，`clientmgr` 开机自动 apply（规则在）。
  运行：`tests/vm/run-integration.sh test_apply`，预期最后一行 `ALL PASSED`。
- [ ] **Step 8: Commit** `feat: apply engine, CLI, boot and hotplug integration`

---

### Task 9: Wi-Fi 集成测试（hwsim）

**Files:**
- Create: `tests/integration/test_wifi.sh`、`tests/vm/wifi-setup.sh`

**Interfaces:**
- Consumes：`clientmgr` CLI、`wifi.uc`。

- [ ] **Step 1: `wifi-setup.sh`**：加载 `mac80211_hwsim radios=2`，`radio0` 配成 AP（SSID `cm-test`，WPA2，加入 `lan`），`radio1` 的 phy 移入 netns `w1`，在其中用 `wpa_supplicant` 连接 `cm-test` 并 `udhcpc`。
- [ ] **Step 2: 写测试并运行**，断言：
  1. 设备列表里 `w1` 的 MAC `conn` 为 `wifi-2.4g`。
  2. 拉黑后 10 秒内 `w1` 断开，60 秒内没有重新关联（`iw dev … station dump` 为空）。
  3. 解除拉黑后 60 秒内重新关联并拿到 IP。
  4. **Review Focus 2**：保持拉黑状态执行 `wifi reload`，10 秒后：`phy0-ap0` 上有 clsact 且 block 为 40211；`w1` 仍不能关联。
  5. `kick`（重连）只断开 `w1`，不影响另一台站点（第三个 hwsim radio 或第二个 netns 站点）。
  预期：`ALL PASSED`。
- [ ] **Step 3: Commit** `test: wifi block/unblock and wifi reload integration`

---

### Task 10: rpc 后端与 whoami

**Files:**
- Create: `root/usr/share/rpcd/ucode/clientmgr.uc`、`root/usr/share/rpcd/acl.d/luci-app-clientmgr.json`、`root/usr/share/ucode/luci/controller/clientmgr.uc`、`root/usr/share/luci/menu.d/luci-app-clientmgr.json`
- Test: `tests/unit/test_rpc.uc`、`tests/integration/test_rpc.sh`

**Interfaces:**
- Consumes：Task 2–8。
- Produces（ubus `luci.clientmgr`，参数与返回的 `data`）：

| 方法 | 参数 | data |
|---|---|---|
| `status` | — | `{ features, offload, warnings, networks: [{name, cidr4}], macfilter_allow: [ssid], now_ms }` |
| `devices` | — | `{ now_ms, devices: [Device] }`；内部顺序：收集数据 → `syncOnline` → `counters` → `merge`；对拉黑设备顺带 `ban`（续期） |
| `set_remark` | `{mac, remark}` | `{}` |
| `set_static` | `{mac, ip, force: bool}` | `{ warnings }`；有 `W_IP_IN_USE` 且 `force` 不为真时返回 `{ok:false, code:'W_IP_IN_USE'}` 且不保存 |
| `clear_static` | `{mac, delete_foreign: bool}` | `{}` |
| `set_block` | `{mac, blocked: bool, self_mac}` | `{ warnings }`（含 `W_ALLOWLIST`） |
| `set_limit` | `{mac, dl_mbps, ul_mbps}` | `{ warnings }` |
| `reconnect` | `{mac}` | `{}` |
| `clear_all` | `{remove_static: bool}` | `{ removed_static }`；先把所有 `device` 段的 `blocked` 置 `0`、`dl_mbps`/`ul_mbps` 清空并 commit（保留备注），再调用 `clearAll`，确保重启后不会恢复规则 |

  - 拉黑校验：`mac == self_mac` → `E_SELF_BLOCK`；在 `routerMacs` 中 → `E_ROUTER_BLOCK`。
  - 限速校验：硬件卸载开启 → `E_HW_OFFLOAD`；`features.ifb` 或 `features.flower` 为假 → `E_NO_SHAPER`。两项都为空 = 取消限速，总是允许。
  - 设静态 IP：设备当前不在任何局域网且未提供可判断网段的 IP → `E_DEVICE_NO_NETWORK`；网段按目标 IP 落在哪个 `Network` 判断。
  - 修改类方法：写 uci → commit → `exec(['/usr/sbin/clientmgr','apply'])` → 解析其 stdout JSON，把 warnings 合并返回；apply 失败返回 `E_APPLY_FAILED`（配置已保存）。
  - 每个方法外层 `try`，异常 → `{ok:false, code:'E_INTERNAL', detail: 异常信息}`。
  - 后端模块的核心逻辑放在可测函数 `handle(sys, method, args)` 里（同文件导出），rpcd 包装只做转发，以便单测。
  - ACL：读组 `luci.clientmgr: [status, devices]`；写组其余方法；`uci: [clientmgr, dhcp]`。
  - whoami：按 dev-notes 第 5 项的写法，`GET admin/network/clientmgr/whoami` 返回 `{"ip":"<REMOTE_ADDR>"}`。

- [ ] **Step 1: 单元测试 `test_rpc.uc`**（`handle` + fakesys）：

```
eq(handle(fs, 'set_block', {mac:'02:00:00:00:00:c1', blocked:true, self_mac:'02:00:00:00:00:c1'}).code, 'E_SELF_BLOCK');
eq(handle(fs, 'set_block', {mac: routerMac, blocked:true}).code, 'E_ROUTER_BLOCK');
eq(handle(fsHw, 'set_limit', {mac:'02:00:00:00:00:c1', dl_mbps:'10'}).code, 'E_HW_OFFLOAD');
eq(handle(fsHw, 'set_limit', {mac:'02:00:00:00:00:c1', dl_mbps:'', ul_mbps:''}).ok, true);   // 取消限速总可以
eq(handle(fs, 'set_limit', {mac:'02:00:00:00:00:c1', dl_mbps:'abc'}).code, 'E_INVALID_RATE');
eq(handle(fs, 'set_static', {mac:'02:00:00:00:00:c1', ip:'192.168.1.40'}).code, 'W_IP_IN_USE');
eq(handle(fs, 'set_static', {mac:'02:00:00:00:00:c1', ip:'192.168.1.40', force:true}).ok, true);
eq(handle(fs, 'set_remark', {mac:'bad', remark:'x'}).code, 'E_INVALID_MAC');
eq(handle(fsApplyFail, 'set_remark', {mac:'02:00:00:00:00:c1', remark:'x'}).code, 'E_APPLY_FAILED');
eq(fsApplyFail.uci.clientmgr.d_0200000000c1.remark, 'x');       // 配置已保存
eq(handle(fsThrows, 'devices', {}).code, 'E_INTERNAL');
eq(handle(fs, 'nope', {}).code, 'E_INTERNAL');
```

- [ ] **Step 2–4**：运行失败 → 实现 → 通过。
- [ ] **Step 5: 集成测试 `test_rpc.sh`**：在虚拟机里 `ubus call luci.clientmgr devices` 能看到 `02:00:00:00:00:c1`；依次调用每个修改方法并检查 uci 和规则；`curl -s -b <登录 cookie> http://192.168.1.1/cgi-bin/luci/admin/network/clientmgr/whoami` 返回 `c1` 的 IP（从 `c1` netns 里请求）。预期 `ALL PASSED`。
- [ ] **Step 6: Commit** `feat: rpc backend and whoami endpoint`

---

### Task 11: 前端工具模块

**Files:**
- Create: `htdocs/luci-static/resources/clientmgr/util.js`
- Test: `tests/js/util.test.mjs`（`node --test tests/js`；用 `new Function('baseclass','_', body)` 加载，`baseclass = { extend: o => o }`，`_ = s => s`）

**Interfaces:**
- Produces（`'require clientmgr.util as util'`）：
  - `formatRate(bytesPerSec: number|null) -> string`：null → `'-'`；<1024 → `'N B/s'`；<1048576 → 一位小数 `KB/s`；否则一位小数 `MB/s`。
  - `rate(prev: {bytes, t}|null, cur: {bytes, t}) -> number|null`：无 prev、`cur.t <= prev.t`、或 `cur.bytes < prev.bytes`（计数器被重置）→ null。
  - `checkMbps(str) -> true|string`、`checkIp4(str) -> true|string`、`inCidr4(ip, cidr) -> bool`（与后端同规则，用于即时提示；后端仍是最终校验）。
  - `displayName(dev) -> string`：`dev.name || _('Unknown device')`。
  - `connLabel(conn) -> string`：`wired → _('Wired')`，`wifi-2.4g → '2.4G'`，`wifi-5g → '5G'`，`wifi-6g → '6G'`，`wifi → 'Wi-Fi'`。
  - `errorText(code, detail?) -> string`：上面错误码表里每个码一句英文（`_()` 包裹），未知码 → `_('Unexpected error') + ': ' + code`；有 `detail` 时附在后面。

- [ ] **Step 1: 写失败测试**：

```js
assert.equal(util.formatRate(null), '-');
assert.equal(util.formatRate(512), '512 B/s');
assert.equal(util.formatRate(1536), '1.5 KB/s');
assert.equal(util.formatRate(3355443), '3.2 MB/s');
assert.equal(util.rate(null, {bytes: 10, t: 1000}), null);
assert.equal(util.rate({bytes: 0, t: 0}, {bytes: 2000, t: 2000}), 1000);
assert.equal(util.rate({bytes: 5000, t: 0}, {bytes: 100, t: 2000}), null);   // 计数器重置
assert.equal(util.checkMbps(''), true);
assert.notEqual(util.checkMbps('0.05'), true);
assert.equal(util.inCidr4('192.168.1.9', '192.168.1.0/24'), true);
assert.equal(util.displayName({name: ''}), 'Unknown device');
assert.equal(util.connLabel('wifi-5g'), '5G');
assert.match(util.errorText('E_FOO'), /E_FOO/);
for (const c of ALL_CODES) assert.doesNotMatch(util.errorText(c), /Unexpected/);  // 每个码都有文案
```

- [ ] **Step 2–4**：运行失败 → 实现 → 通过（`node --test tests/js`）。
- [ ] **Step 5: Commit** `feat: frontend utilities`

---

### Task 12: 页面与中文翻译

**Files:**
- Create: `htdocs/luci-static/resources/view/clientmgr/overview.js`、`po/templates/clientmgr.pot`、`po/zh_Hans/clientmgr.po`

**Interfaces:**
- Consumes：Task 10 的 rpc 方法与 whoami、Task 11 的 `util`。

页面行为（对照 spec 7.2）：
- 顶部提示条：`status.warnings` 与 `offload.hw`；"在线 N 台 · 已拉黑 M 台"；刷新间隔下拉（1/2/5 秒/暂停，存 `localStorage['clientmgr.interval']`，默认 2）；"清除所有规则"按钮（确认框里带"同时删除插件建立的静态租约"勾选）。
- 搜索框（名称/IP/MAC），点表头按名称/IP/下载/上传排序。
- 表格列：名称（✎ 编辑）、连接、IP（📌 静态）、MAC、下载、上传、状态（"本机"、"已拉黑"、"限速 下/上"）、操作（编辑 / 拉黑或解除 / 重连）。只有一个网络时不显示"网络"列。离线行灰色。
- 编辑对话框：备注、静态 IP 开关 + 地址（即时校验，网段内提示池外）、下载/上传上限；保存按顺序调用 `set_remark` → `set_static|clear_static` → `set_limit`，任一步失败停在对话框并显示 `errorText`；`W_IP_IN_USE` 弹确认后带 `force:true` 重试；`E_STATIC_FOREIGN` 弹确认后带 `delete_foreign:true` 重试；静态 IP 保存成功后提示"设备重新连接或租约到期后生效"，若为在线 Wi-Fi 设备则附带"立即重连"按钮。
- 限速输入在 `E_HW_OFFLOAD`/`E_NO_SHAPER` 条件下置灰并显示原因（来自 `status`）。
- 拉黑按钮：本机行置灰（tooltip"不能拉黑正在使用的设备"）；whoami 失败时允许拉黑但弹确认"无法识别本机，请确认这不是你正在使用的设备"。
- 重连按钮只在 Wi-Fi 在线设备上可用。
- 轮询：`poll.add` 调 `devices`，用 `util.rate` 计算速率；任何 rpc 失败只在顶部显示一条可关闭的提示，不清空表格；连续失败时不重复弹提示。
- 所有用户可见字符串用 `_()`；`.pot` 用 LuCI 的 `i18n-scan.pl` 生成（CI 里），`zh_Hans/clientmgr.po` 全部翻译。

- [ ] **Step 1: 实现页面**，`tests/vm/deploy.sh` 部署到虚拟机。
- [ ] **Step 2: 浏览器冒烟测试**（用 browser 子代理打开 `http://127.0.0.1:8080/cgi-bin/luci/admin/network/clientmgr`，root 空密码登录），逐项确认并截图存到 `docs/testing/screenshots/`：
  1. 页面加载无控制台报错，`c1` 和 `w1` 出现在列表，网速每 2 秒变化。
  2. 改备注后列表名称变化；刷新后仍在。
  3. 静态 IP 填网段外地址 → 输入框下提示，保存按钮不可用。
  4. 静态 IP 填被占用地址 → 弹确认。
  5. 在 VM 里 `uci set firewall.@defaults[0].flow_offloading_hw=1; uci commit firewall` 后刷新 → 顶部提示，限速输入置灰。
  6. 在 VM 里停止 rpcd 5 秒 → 页面出现一条提示、表格保留；rpcd 恢复后提示可关闭、数据继续刷新。
  7. 拉黑"本机"（从 `c1` 打开页面不便时，把 whoami 改为返回 `c1` 的 IP 来模拟）按钮置灰。
- [ ] **Step 3: 生成 `po/templates/clientmgr.pot` 并写 `po/zh_Hans/clientmgr.po`**，覆盖所有 `_()` 字符串。
- [ ] **Step 4: Commit** `feat: client manager page and zh_Hans translation`

---

### Task 13: 构建、发布与文档

**Files:**
- Create: `.github/workflows/build.yml`、`README.md`、`README.zh-CN.md`、`LICENSE`、`docs/testing/tr3000-checklist.md`

**Interfaces:**
- Consumes：整个包目录、`tests/run-unit.sh`、`tests/js`。

- [ ] **Step 1: `build.yml`**，三个 job：
  1. `test`（ubuntu-latest）：编译 ucode（同 Task 1 的 commit 与开关），`tests/run-unit.sh`，`node --test tests/js`。
  2. `build`（needs test）：下载 `https://downloads.openwrt.org/releases/25.12.6/targets/mediatek/filogic/` 中的 SDK（从 `sha256sums` 里 grep `openwrt-sdk-` 取文件名并校验）；`feeds.conf.default` 只保留 `base` 和 `luci`，追加 `src-link clientmgr $GITHUB_WORKSPACE/applications`；`./scripts/feeds update -a && ./scripts/feeds install -a -p clientmgr && ./scripts/feeds install luci-base`；`make defconfig`；`make package/luci-app-clientmgr/compile V=s`；用 `feeds/luci/build/i18n-scan.pl` 校验 `.pot` 与源码一致（不一致则失败）；上传 `bin/packages/*/clientmgr/*.apk` 为 artifact。
  3. `release`（`if: startsWith(github.ref, 'refs/tags/v')`，needs build）：用 `softprops/action-gh-release` 把 `.apk` 附到 Release。
  验证：作者把仓库推到 GitHub 后，Actions 页面三个 job 绿色；artifact 里有 `luci-app-clientmgr-0.1.0-r1.apk` 和 `luci-i18n-clientmgr-zh-cn-*.apk`。
- [ ] **Step 2: README（中英文）**：功能、截图、安装（`apk add --allow-untrusted ./luci-app-clientmgr-*.apk ./luci-i18n-clientmgr-zh-cn-*.apk`）、卸载、限制（硬件流量卸载下不能限速、统计可能偏低；同一交换芯片两个网口之间的直连无法拉黑；Wi-Fi 封禁约 23 天后需重新应用——插件每次打开页面和每次重启都会续期，期间网络层仍然拦截；局域网内互传不限速）、常见问题、许可证。
- [ ] **Step 3: `tr3000-checklist.md`**：作者在 TR3000 上的逐项测试，每项写"操作 / 预期 / 需要贴回的输出"：安装、页面加载、Wi-Fi 2.4G 与 5G 设备识别、有线设备识别、网速与 speedtest 对比（误差 ≤10%）、开着 OpenClash 时限速和统计、软件卸载下限速、硬件卸载提示、拉黑 Wi-Fi 设备（断开且不能重连、其他设备不掉线）、拉黑有线设备、静态 IP 生效、清除所有规则、卸载后 `nft list tables`/`tc qdisc show` 无残留、开机内存（`free` 对比安装前后）、`wifi reload` 后规则恢复。
- [ ] **Step 4: Commit** `ci: build and release workflow; docs`

---

## 执行后

1. 作者在 GitHub 建仓库并推送（或安装 `gh` 后由我推送），确认 Actions 通过。
2. 作者按 `tr3000-checklist.md` 在 TR3000 上测试，贴回输出；我修问题，发 `v0.1.0`。
