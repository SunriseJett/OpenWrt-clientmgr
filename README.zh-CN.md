# luci-app-clientmgr（OpenWrt 客户端管理）

[English](README.md)

一个轻量、无常驻进程的 **OpenWrt 25.12+** 主路由 LuCI 客户端管理插件（基于 `fw4`/nftables、`apk` 包管理、新式 LuCI JS + `ucode` rpcd 后端，不依赖 Lua / `luci-compat`，安装包不分 CPU 架构 `noarch`）。

在 LuCI 的 **网络 → 客户端管理** 一个页面内集中管理所有局域网设备：查看实时下载/上传网速、修改设备备注名、绑定静态 IPv4、彻底拉黑设备以及按设备独立限速。

---

## 功能特性

- **统一设备列表**：自动覆盖所有由本机 dnsmasq 提供 IPv4 DHCP 的局域网（如 `lan`、访客网络、IoT 网络），展示：
  - 设备名称（优先级：自定义备注 > DHCP 静态租约名 > DHCP 上报主机名 > 未知设备）
  - 连接方式（有线 / 2.4G / 5G / 6G / 离线）与 Wi-Fi 信号强度
  - IPv4 地址（标注静态租约 📌）、IPv6 地址与 MAC 地址
  - 实时上网下载 / 上传网速（支持 1s / 2s / 5s 刷新间隔或暂停；关闭页面后无任何后台轮询）
  - 支持按名称 / IP / MAC 搜索，按名称 / IP / 下载 / 上传排序
- **改备注名**：独立保存在 `/etc/config/clientmgr`，不修改 DHCP 配置
- **静态 IPv4 绑定**：写入 `/etc/config/dhcp` 的 `config host` 并重载 dnsmasq；带完整校验（网段检查、保留地址/路由器地址保护、静态租约冲突检测、在线占用确认、Wi-Fi 设备一键重连）
- **彻底拉黑**：
  - 网络层：通过 tc 共享 block + 独立 nftables 表 `table inet clientmgr` 按 MAC 丢弃该设备的全部 IPv4/IPv6 上网与路由器访问流量（含 DNS、DHCP、LuCI 及 OpenClash 透明代理流量），并阻断经 CPU 转发的局域网互访
  - Wi-Fi 层：通过 `hostapd` ubus（`del_client`）踢下线并禁止重连，**不重启整个 Wi-Fi、不影响其他已连接设备**；检测到 SSID 启用"仅允许列表" MAC 过滤时会给出冲突提示
  - 防锁死保护：自动识别当前访问页面的设备（标注"本机"）并禁止拉黑，同时禁止拉黑路由器自身地址
- **按设备限速**（下载/上传独立设置，单位 Mbps，支持小数 `0.1–10000`，留空表示不限速）：
  - 在局域网网桥成员端口挂 `clsact` 共享 block（`40211`/`40212`）+ IFB（`cm-ifb-ul`/`cm-ifb-dl`）+ HTB + `fq_codel`
  - **支持软件流量卸载（`flow_offloading=1`）**，无需关闭软件卸载即可正常限速与统计
  - **兼容 OpenClash 等透明代理（tproxy / redirect / tun）**，代理流量照常统计与限速
  - 仅针对上网流量限速，局域网内部互传与访问路由器服务不限速
  - 绝不修改 `fw4` 主表、OpenClash 规则或其他插件（如 SQM）已有的 qdisc
- **自动恢复与干净卸载**：
  - 开机自动应用规则，接口变更或 `wifi reload` 后自动重新挂载规则与封禁
  - 页面提供"清除所有规则"按钮（保留备注名，可选是否同时删除插件创建的静态租约）
  - 卸载包时自动清除全部运行时规则，网络恢复原样

---

## 界面截图

> 在 OpenWrt 25.12.6 环境下的实测截图保存在 [`docs/testing/screenshots/`](docs/testing/screenshots/)。

---

## 环境要求

- OpenWrt **25.12.x**（`fw4` / nftables、`apk` 包管理、LuCI `luci-base`）
- 主路由模式（由本机负责网关与 DHCPv4 服务）
- 架构：`noarch`（通用，适用于 `aarch64`、`x86_64`、`mipsel` 等）

安装时由 `apk` 自动拉取的依赖：
`luci-base`、`rpcd-mod-ucode`、`ucode-mod-uci`、`ucode-mod-ubus`、`ucode-mod-fs`、`firewall4`、`flock`、`ip`（`ip-tiny` 或 `ip-full`）、`ip-bridge`、`kmod-sched-core`、`kmod-sched-flower`、`kmod-ifb`、`tc`（`tc-tiny` 或 `tc-full`）。

---

## 安装

从 [Releases](../../releases) 页面下载 `.apk` 安装包（主包与简体中文语言包），上传至路由器（如 `/tmp`）后执行：

```sh
apk update
apk add --allow-untrusted ./luci-app-clientmgr-*.apk ./luci-i18n-clientmgr-zh-cn-*.apk
```

安装完成后刷新浏览器，进入 **网络 → 客户端管理**。

> 说明：由于 GitHub Releases 发布的 `.apk` 未经官方密钥签名，需添加 `--allow-untrusted` 参数。

---

## 卸载

```sh
apk del luci-app-clientmgr luci-i18n-clientmgr-zh-cn
```

- 卸载脚本（`prerm`）会自动清理全部运行时规则（`table inet clientmgr`、tc block `40211`/`40212`、`cm-ifb-ul`/`cm-ifb-dl`、插件添加的 `clsact` 以及 hostapd 封禁）。
- 按 OpenWrt 惯例，配置文件 `/etc/config/clientmgr` 会保留。
- 插件创建的 DHCP 静态租约会保留在 `/etc/config/dhcp`（可在 **网络 → DHCP/DNS** 查看管理，或在卸载前通过页面"清除所有规则"一并删除）。

---

## 已知限制

1. **硬件流量卸载（`flow_offloading_hw=1`）**：
   - 硬件卸载的数据包会绕过 Linux tc/IFB，因此开启硬件卸载时**无法限速**（页面顶部会给出提示，限速输入框自动置灰）。
   - **实时网速统计**仍可显示，但被硬件卸载的流量可能统计偏低。
   - **软件流量卸载（`flow_offloading=1`）**下限速与网速统计均完全正常。
2. **同一硬件交换芯片上两个有线口之间的直连流量**：
   - 同一交换芯片内部两个有线口之间的二层直接转发不经过路由器 CPU，因此拉黑有线设备时无法阻断同交换机有线口之间的直接互访；上网流量、访问路由器以及经过 CPU 转发的流量（如有线 ↔ Wi-Fi）均会被完全阻断。
3. **Wi-Fi 封禁时长（约 23 天）**：
   - `hostapd` 的 `del_client` 封禁时间参数为 32 位毫秒整数（`2000000000` ms ≈ 23.1 天）。每次打开客户端管理页面、路由器重启或 Wi-Fi 重载时，插件都会自动为已拉黑设备续期。即使长时间未打开页面导致 Wi-Fi 封禁到期，网络层 tc / nftables 仍会持续丢弃该 MAC 的所有数据包。
4. **局域网内部互传不限速**：
   - 限速和网速统计仅针对**上网流量**（设备与局域网网段以外地址之间的流量）。设备之间互传（如访问 NAS）以及访问路由器自身服务（LuCI / Samba / DNS）不受限。
5. **端口已被其他 QoS / SQM 插件占用**：
   - 若某个局域网端口已挂有其他 `clsact` 或 `ingress` qdisc（如 SQM），插件会跳过该端口并提示 `W_PORT_BUSY`，绝不覆盖或删除已有的 qdisc。

---

## 常见问题（FAQ）

**问：不开页面的时候会占内存或 CPU 吗？**  
答：不会。插件没有任何常驻后台进程，仅在开机、保存配置或网络/无线热插拔时执行一次 `clientmgr apply`，实时网速只在浏览器打开页面时按需读取内核计数器。

**问：会和 OpenClash 或 `fw4` 冲突吗？**  
答：不会。插件只操作自己的 nftables 表（`inet clientmgr`）、自己的 tc 共享 block（`40211`/`40212`）和自己的 IFB 设备（`cm-ifb-ul`/`cm-ifb-dl`），不会改动 `fw4` 主表和 OpenClash 规则。

**问：设置静态 IP 后为什么设备 IP 没有立刻变化？**  
答：DHCP 静态租约在设备重新连接或租约到期续租后生效。对于在线的 Wi-Fi 设备，保存后会提示并提供一键"立即重连"按钮，仅断开该设备促使其立即重新获取新 IP。

**问：会不会不小心把正在操作的电脑/手机拉黑导致进不去后台？**  
答：插件通过 `whoami` 接口识别当前浏览器来源，将本机行标注为"本机"并禁用其拉黑按钮；后端同样会拒绝拉黑当前操作设备与路由器自身 MAC。

---

## 开发与测试

```sh
# 运行 ucode 单元测试（需先构建 tools/ucode）
./tests/run-unit.sh

# 运行前端 JS 单元测试（需 Node.js 22+）
node --test 'tests/js/*.test.mjs'
```

更多 OpenWrt 25.12.6 QEMU 虚拟机搭建与平台实测结论见 [`docs/dev-notes.md`](docs/dev-notes.md)，Cudy TR3000 真机测试清单见 [`docs/testing/tr3000-checklist.md`](docs/testing/tr3000-checklist.md)。

---

## 贡献者

- **SunriseJett** — 项目发起人与真机测试
- **Google Gemini** (`gemini-code-assist[bot]`) — 协同设计与代码/测试实现

---

## 许可证

本项目采用 [Apache-2.0](LICENSE) 许可证开源。
