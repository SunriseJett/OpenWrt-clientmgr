# Cudy TR3000 真机测试清单（OpenWrt 25.12.6 + OpenClash）

适用版本：`luci-app-clientmgr` `0.1.2-r1`  
测试设备：Cudy TR3000（主路由模式，原生 OpenWrt 25.12.6，同时运行 OpenClash）  
测试方式：由作者在真机按顺序逐项操作；每项请核对"预期"并把"需要贴回的输出"复制反馈，便于快速定位问题。

---

## 0. 测试前基线记录（安装前）

**操作：**
在 TR3000 终端执行：
```sh
cat /etc/openwrt_release
uname -a
free -m
uci show firewall.@defaults[0]
nft list tables
tc qdisc show
```

**预期：**
记录安装前内存占用、软件/硬件流量卸载状态、已有 `nft` 表（`fw4`、OpenClash 表）与 `tc` 结构，作为对照基线。

**需要贴回的输出：**
上述 6 条命令的完整输出。

---

## 1. 安装 `.apk`

**操作：**
从 GitHub Actions Artifact 或 Release 下载 `luci-app-clientmgr-*.apk` 与 `luci-i18n-clientmgr-zh-cn-*.apk` 上传到 TR3000 `/tmp/`，执行：
```sh
apk update
apk add --allow-untrusted /tmp/luci-app-clientmgr-*.apk /tmp/luci-i18n-clientmgr-zh-cn-*.apk
/etc/init.d/clientmgr status || true
nft list table inet clientmgr
tc qdisc show
tc -s filter show block 40211 | head -n 40
```

**预期：**
- `apk add` 无报错，自动装齐依赖（`ip`（兼容 OpenClash 已安装的 `ip-full`，未安装时自动拉取 `ip-tiny`）、`ip-bridge`、`tc`（`tc-tiny` 或 `tc-full`）、`kmod-sched-core`、`kmod-sched-flower`、`kmod-ifb`、`flock` 等）。
- `nft list table inet clientmgr` 存在，`tc qdisc show` 显示局域网网桥成员口（如 `lan1`、`phy0-ap0`、`phy1-ap0`）已挂 `clsact`（block `40211`/`40212`）。
- OpenClash 和网络未中断。

**需要贴回的输出：**
`apk add` 输出、`nft list table inet clientmgr` 与 `tc qdisc show` 输出。

---

## 2. 页面加载与本机识别

**操作：**
1. 浏览器刷新 LuCI，进入 **网络 → 客户端管理**。
2. 打开浏览器开发者工具（F12 → Console & Network），停留观察 10 秒。

**预期：**
- 页面加载完整，中文翻译无缺失英文或乱码，Console 无 JS 报错。
- 当前操作页面的电脑/手机标注"本机"，其 **拉黑** 按钮处于置灰不可点状态。
- 在线设备数量与实际相符，无路由器自身 MAC 出现在列表中。

**需要贴回的输出：**
页面截图（或文字确认），以及如有任何控制台报错/顶部警告条的内容。

---

## 3. Wi-Fi 2.4G / 5G 与有线设备识别

**操作：**
在列表中核对至少 1 台 2.4G 设备、1 台 5G 设备和 1 台有线设备（如有），并在路由器终端执行：
```sh
ubus call luci.clientmgr devices | head -n 80
```

**预期：**
- 2.4G 设备显示 `2.4G`（含信号强度）、5G 设备显示 `5G`（含信号强度）、有线设备显示 `有线`。
- 备注/主机名/IP/MAC 与实际一致。

**需要贴回的输出：**
确认三类连接方式是否准确；如有误判，贴出 `ubus call luci.clientmgr devices` 中对应设备片段及 `ubus list hostapd.*`。

---

## 4. 实时网速精度（对比 Speedtest）

**操作：**
1. 选一台在线设备（未限速），将页面刷新间隔设为 `2s`。
2. 在该设备上跑一次 Speedtest（或下载大文件，持续至少 10 秒），观察客户端管理页面该设备的 `↓下载` / `↑上传` 数值与 Speedtest 实时速率的对比。
3. 下载停止后继续观察 6 秒。

**预期：**
- 持续下载/上传期间，页面显示速率与实测速率误差在约 **±10%** 以内（注意单位换算：`1 MB/s = 8 Mbps`）。
- 连接关闭/传输结束后网速平滑回落到 0，不出现负数或异常尖峰。

**需要贴回的输出：**
Speedtest 测速值 vs 页面显示速率（下载/上传各一组），以及是否有尖峰/负数。

---

## 5. OpenClash 共存：代理流量统计与限速

**操作：**
1. 确认 OpenClash 正在运行（记录当前模式：Redir-Host / Fake-IP，tproxy / tun）。
2. 为测试设备设置 **下载上限 `10` Mbps、上传上限 `5` Mbps** 并保存。
3. 在该设备上访问**走 OpenClash 代理的测速/大文件下载**（例如 YouTube / Cloudflare / Fast.com）以及国内直连测速。
4. 检查 OpenClash 规则与 `fw4` 表未被破坏：
   ```sh
   tc -s class show dev cm-ifb-dl
   tc -s class show dev cm-ifb-ul
   nft list tables
   ```

**预期：**
- 无论走 OpenClash 代理还是直连，该设备的实时网速均准确统计，且下载速率稳定在 ~9–10.5 Mbps（约 1.1–1.3 MB/s）、上传稳定在 ~4.5–5.3 Mbps。
- 其他未限速设备上网速度不受影响；OpenClash 代理功能完全正常。

**需要贴回的输出：**
OpenClash 模式、代理下载/上传实测速率、页面显示速率，以及 `tc -s class show dev cm-ifb-dl` 输出。

---

## 6. 软件流量卸载（`flow_offloading=1`）下限速与统计

**操作：**
1. 在 LuCI（网络 → 防火墙）或终端开启软件流量卸载（关闭硬件卸载）：
   ```sh
   uci set firewall.@defaults[0].flow_offloading='1'
   uci set firewall.@defaults[0].flow_offloading_hw='0'
   uci commit firewall
   fw4 reload
   ```
2. 保持测试设备限速 `10 / 5` Mbps，重复第 5 项下载测速，并在下载中途查看：
   ```sh
   grep OFFLOAD /proc/net/nf_conntrack | head -n 5
   ```

**预期：**
- 顶部无硬件卸载错误条，限速输入框可用。
- 下载过程中 conntrack 可见 `[OFFLOAD]`，同时下载速率仍准确受限于 ~10 Mbps，实时网速显示准确。

**需要贴回的输出：**
开启软件卸载后的实测限速值、页面显示网速，以及 `grep OFFLOAD /proc/net/nf_conntrack | head -n 5` 输出。

---

## 7. 硬件流量卸载（`flow_offloading_hw=1`）提示与降级

**操作：**
1. 临时开启硬件流量卸载：
   ```sh
   uci set firewall.@defaults[0].flow_offloading='1'
   uci set firewall.@defaults[0].flow_offloading_hw='1'
   uci commit firewall
   fw4 reload
   /usr/sbin/clientmgr apply
   ```
2. 刷新 **网络 → 客户端管理** 页面，观察顶部提示与编辑弹窗中的限速输入框；顺便测试高速下载时网速统计是否能读到字节增长（确认 MT7981 硬件计数回传情况）。
3. 测完后恢复你日常的卸载设置（如关闭 `flow_offloading_hw`）。

**预期：**
- 页面顶部显示硬件流量卸载提示条；编辑弹窗中限速输入框置灰并显示原因（仍允许清空已有限速）。
- 页面无报错崩溃；其他功能（改备注、静态 IP、拉黑）照常可用。

**需要贴回的输出：**
硬件卸载下页面提示截图/确认，以及 MT7981 硬件卸载开启时页面显示的网速与真实速率对比（用于确认后续是否需要保留"统计可能偏低"提示）。

---

## 8. 改备注名与静态 IP 生效

**操作：**
1. 点击某台测试 Wi-Fi 设备的 **编辑**：
   - 输入中文备注名（如 `测试手机`），输入一个不在网段内的 IP（如 `10.99.99.99`）确认输入框下出现校验提示且无法保存。
   - 改为合法的局域网静态 IP（如 `192.168.1.88`），点击保存。
2. 保存成功后观察是否提示"设备重新连接或租约到期后生效"及 **立即重连** 按钮，点击 **立即重连**。
3. 等待 10 秒后刷新页面并检查 `/etc/config/dhcp`：
   ```sh
   uci show clientmgr
   uci show dhcp | grep -A 4 clientmgr
   ```

**预期：**
- 备注名立即生效，且不修改原有其他静态租约。
- 点击"立即重连"仅该设备短暂重连并获取到新 IP `192.168.1.88`，其他 Wi-Fi 设备不掉线。

**需要贴回的输出：**
设备重连后是否拿到目标静态 IP，以及上述 `uci show` 输出。

---

## 9. 拉黑 Wi-Fi 设备（踢下线 + 禁止重连 + 不影响他人）

**操作：**
1. 准备两台连在同一 5G（或 2.4G）SSID 下的 Wi-Fi 设备：设备 A（待拉黑）和设备 B（对照组，持续 `ping 192.168.1.1` 或播放视频）。
2. 在页面上点击设备 A 的 **拉黑**。
3. 观察 30 秒，在设备 A 上手动尝试重新连接 Wi-Fi。
4. 在路由器终端检查：
   ```sh
   for obj in $(ubus list "hostapd.*"); do echo "=== $obj ==="; ubus call "$obj" list_bans; done
   nft list table inet clientmgr
   ```
5. 点击 **解除拉黑**，在设备 A 上重连 Wi-Fi 并测试上网。

**预期：**
- 点击拉黑后设备 A 在数秒内断开 Wi-Fi，手动重连被拒绝；设备 B 全程无掉线、ping 无丢包。
- `list_bans` 与 `nft list table inet clientmgr` 均包含设备 A 的 MAC。
- 解除拉黑后设备 A 可立刻重新连上 Wi-Fi 并恢复上网。

**需要贴回的输出：**
设备 B 是否掉线、设备 A 封禁/解封耗时，以及 `list_bans` 输出。

---

## 10. 拉黑有线设备

**操作：**
1. 选一台非本机的有线设备（如有；若无可跳过并注明），点击 **拉黑**。
2. 在该有线设备上测试访问外网和访问路由器后台（`192.168.1.1`）。
3. 点击 **解除拉黑** 并再次测试。

**预期：**
- 拉黑后该有线设备既无法上网，也无法访问路由器（DNS/DHCP/LuCI 均被丢弃）。
- 解除拉黑后立即恢复。

**需要贴回的输出：**
有线设备拉黑/解除是否生效（若无备用有线设备请注明跳过）。

---

## 11. `wifi reload` 后规则与封禁自动恢复

**操作：**
1. 保持设备 A 处于 **已拉黑** 状态（及任意一台设备保持限速）。
2. 在 TR3000 终端执行：
   ```sh
   wifi reload
   sleep 10
   tc qdisc show | grep -E "clsact|40211|40212"
   for obj in $(ubus list "hostapd.*"); do echo "=== $obj ==="; ubus call "$obj" list_bans; done
   ```
3. 尝试用设备 A 重连 Wi-Fi。

**预期：**
- `wifi reload` 后 10 秒内，重建后的 `phy*-ap*` 接口自动重新挂上 `clsact`（block `40211`/`40212`）。
- `list_bans` 中重新出现设备 A 的 MAC，设备 A 仍无法关联。

**需要贴回的输出：**
上述命令输出及设备 A 是否仍被拒绝重连。

---

## 12. 清除所有规则

**操作：**
1. 在页面顶部点击 **清除所有规则**，先不勾选"同时删除插件建立的静态租约"，确认执行。
2. 在终端检查：
   ```sh
   nft list table inet clientmgr 2>&1 || true
   tc qdisc show | grep -E "40211|40212|cm-ifb" || echo "NO_TC_RESIDUE"
   ip link show cm-ifb-ul 2>&1 || true
   ip link show cm-ifb-dl 2>&1 || true
   uci show clientmgr
   ```

**预期：**
- `table inet clientmgr`、block `40211`/`40212`、`cm-ifb-ul`/`cm-ifb-dl` 全部清除，无残留。
- `/etc/config/clientmgr` 中设备备注保留，`blocked` 清零，`dl_mbps`/`ul_mbps` 清空。
- OpenClash 和网络完全正常。

**需要贴回的输出：**
上述检查命令的输出。

---

## 13. 开机自启与内存占用对比

**操作：**
1. 重新给一台设备设置备注和限速（确认配置生效后），重启 TR3000（`reboot`）。
2. 重启完成 1 分钟后（**暂不打开**客户端管理页面），在终端执行：
   ```sh
   free -m
   ps w | grep clientmgr || true
   nft list table inet clientmgr
   tc qdisc show | grep -E "clsact|40211|40212"
   ```

**预期：**
- 开机自动恢复了 nft 与 tc 规则。
- `ps w | grep clientmgr` 无常驻后台进程。
- `free -m` 内存占用与第 0 项安装前基线基本持平（无明显增长）。

**需要贴回的输出：**
`free -m` 与 `tc qdisc show` 输出，以及与第 0 项基线的对比。

---

## 14. 卸载与零残留验证

**操作：**
（如想继续使用可留到最后或测完再装回）执行：
```sh
apk del luci-app-clientmgr luci-i18n-clientmgr-zh-cn
nft list tables
tc qdisc show
ip link show cm-ifb-ul 2>&1 || true
ip link show cm-ifb-dl 2>&1 || true
ls -la /etc/config/clientmgr
```

**预期：**
- `nft list tables` 中无 `inet clientmgr`，原有 `fw4` / OpenClash 表完好无损。
- `tc qdisc show` 中无 block `40211`/`40212` 或插件添加的 `clsact`。
- `cm-ifb-ul` / `cm-ifb-dl` 不存在。
- `/etc/config/clientmgr` 配置文件按 OpenWrt 惯例保留。

**需要贴回的输出：**
上述命令输出。
