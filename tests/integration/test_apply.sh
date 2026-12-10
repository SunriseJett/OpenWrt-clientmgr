#!/usr/bin/env bash
# RUN_ON_HOST
# Integration test for Task 8 (apply, counters, HTB shaping, SW offload, block/unblock,
# Review Focus #1 SQM busy port, clearAll + fw4 hash preservation, and boot auto-apply).
set -euo pipefail

ROOT="${ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
SSH="${SSH:-$ROOT/tests/vm/ssh.sh}"

echo "--- Running steps 1..7 inside VM ---"
"$SSH" 'sh -eu' <<'VM_EOF'
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

now_ms() {
	ucode -e 'let t = clock(); print(t[0] * 1000 + int(t[1] / 1000000), "\n");'
}

get_c1_dl_bytes() {
	ucode -e '
		import sys from "clientmgr.sys";
		import * as apply from "clientmgr.apply";
		let c = apply.counters(sys);
		print(c["02:00:00:00:00:c1"]?.dl_bytes ?? 0, "\n");
	'
}

reset_clientmgr_cfg() {
	cat >/etc/config/clientmgr <<'CFG'
config globals 'globals'
	option enabled '1'
CFG
}

# Ensure clean start
reset_clientmgr_cfg
uci set firewall.@defaults[0].flow_offloading='0'
uci set firewall.@defaults[0].flow_offloading_hw='0'
uci commit firewall
fw4 reload >/dev/null 2>&1
/usr/sbin/clientmgr clear >/dev/null 2>&1 || true

# 1. clientmgr apply -> c1h has clsact, nft table inet clientmgr exists
echo "[1/8] clientmgr apply..."
out="$(/usr/sbin/clientmgr apply)"
echo "$out" | grep -q '"ok": true' || fail "apply failed: $out"
tc qdisc show dev c1h | grep -q 'clsact' || fail "c1h missing clsact"
nft list table inet clientmgr >/dev/null || fail "nft table inet clientmgr missing"
echo "  PASS [1/8]"

# 2. Unlimited download of 20MB big.bin -> dl_bytes >= 20000000
echo "[2/8] Unlimited 20MB download counter check..."
before_dl="$(get_c1_dl_bytes)"
ip netns exec c1 wget -q -O /dev/null http://203.0.113.2/big.bin
after_dl="$(get_c1_dl_bytes)"
delta_dl=$((after_dl - before_dl))
echo "  dl_bytes delta: $delta_dl"
[ "$delta_dl" -ge 20000000 ] || fail "expected dl_bytes >= 20000000, got $delta_dl"
echo "  PASS [2/8]"

# 3. 8 Mbps DL rate limit -> effective rate within 7.2 - 8.8 Mbps
echo "[3/8] 8 Mbps DL shaping (SW offload OFF)..."
uci -q batch <<'UCI'
set clientmgr.d_0200000000c1=device
set clientmgr.d_0200000000c1.mac='02:00:00:00:00:c1'
set clientmgr.d_0200000000c1.remark='c1'
set clientmgr.d_0200000000c1.blocked='0'
set clientmgr.d_0200000000c1.dl_mbps='8'
set clientmgr.d_0200000000c1.ul_mbps=''
UCI
uci commit clientmgr
out="$(/usr/sbin/clientmgr apply)"
echo "$out" | grep -q '"ok": true' || fail "apply with 8 Mbps limit failed: $out"

t0="$(now_ms)"
ip netns exec c1 wget -q -O /dev/null http://203.0.113.2/big.bin
t1="$(now_ms)"
elapsed_ms=$((t1 - t0))
rate_ok="$(ucode -e "
	let ms = ${elapsed_ms};
	let mbps = (20971520.0 * 8.0) / (ms * 1000.0);
	printf('%.2f %d\n', mbps, (mbps >= 7.2 && mbps <= 8.8) ? 1 : 0);
")"
echo "  elapsed=${elapsed_ms}ms, rate=$(echo "$rate_ok" | awk '{print $1}') Mbps"
[ "$(echo "$rate_ok" | awk '{print $2}')" = "1" ] || fail "rate out of 7.2-8.8 Mbps range: $rate_ok"
echo "  PASS [3/8]"

# 4. Enable SW flow offloading (flow_offloading=1, fw4 reload) -> still within 7.2 - 8.8 Mbps
echo "[4/8] 8 Mbps DL shaping (SW offload ON)..."
uci set firewall.@defaults[0].flow_offloading='1'
uci commit firewall
fw4 reload >/dev/null 2>&1
out="$(/usr/sbin/clientmgr apply)"
echo "$out" | grep -q '"ok": true' || fail "apply under SW offload failed: $out"

t0="$(now_ms)"
ip netns exec c1 wget -q -O /dev/null http://203.0.113.2/big.bin
t1="$(now_ms)"
elapsed_ms=$((t1 - t0))
rate_ok="$(ucode -e "
	let ms = ${elapsed_ms};
	let mbps = (20971520.0 * 8.0) / (ms * 1000.0);
	printf('%.2f %d\n', mbps, (mbps >= 7.2 && mbps <= 8.8) ? 1 : 0);
")"
echo "  elapsed=${elapsed_ms}ms, rate=$(echo "$rate_ok" | awk '{print $1}') Mbps"
[ "$(echo "$rate_ok" | awk '{print $2}')" = "1" ] || fail "SW offload rate out of 7.2-8.8 Mbps range: $rate_ok"
uci set firewall.@defaults[0].flow_offloading='0'
uci commit firewall
fw4 reload >/dev/null 2>&1
echo "  PASS [4/8]"

# 5. Block c1 -> cannot reach 203.0.113.2 or 192.168.1.1; unblock -> recovers
echo "[5/8] Block and unblock c1..."
uci set clientmgr.d_0200000000c1.blocked='1'
uci set clientmgr.d_0200000000c1.dl_mbps=''
uci commit clientmgr
out="$(/usr/sbin/clientmgr apply)"
echo "$out" | grep -q '"ok": true' || fail "apply block failed: $out"

if ip netns exec c1 wget -T 3 -q -O /dev/null http://203.0.113.2/; then
	fail "blocked c1 was still able to reach 203.0.113.2"
fi
if ip netns exec c1 wget -T 3 -q -O /dev/null http://192.168.1.1/; then
	fail "blocked c1 was still able to reach 192.168.1.1"
fi

uci set clientmgr.d_0200000000c1.blocked='0'
uci commit clientmgr
out="$(/usr/sbin/clientmgr apply)"
echo "$out" | grep -q '"ok": true' || fail "apply unblock failed: $out"

ip netns exec c1 wget -T 5 -q -O /dev/null http://203.0.113.2/ || fail "unblocked c1 failed to reach 203.0.113.2"
ip netns exec c1 ping -c 1 -W 3 192.168.1.1 >/dev/null || fail "unblocked c1 failed to reach 192.168.1.1"
echo "  PASS [5/8]"

# 6. Review Focus #1: Pre-existing SQM ingress qdisc on c1h -> W_PORT_BUSY, foreign qdisc preserved; delete -> recovers
echo "[6/8] Review Focus #1: SQM busy port protection..."
tc qdisc del dev c1h clsact 2>/dev/null || true
tc qdisc add dev c1h ingress
out="$(/usr/sbin/clientmgr apply)"
echo "$out" | grep -q '"W_PORT_BUSY"' || fail "expected W_PORT_BUSY warning, got: $out"
echo "$out" | grep -q '"c1h"' || fail "expected c1h in W_PORT_BUSY detail, got: $out"
tc qdisc show dev c1h | grep -q 'qdisc ingress' || fail "foreign ingress qdisc on c1h was deleted!"

tc qdisc del dev c1h ingress
out="$(/usr/sbin/clientmgr apply)"
echo "$out" | grep -q '"ok": true' || fail "apply recovery after removing SQM failed: $out"
tc qdisc show dev c1h | grep -q 'ingress_block 40211' || fail "c1h did not recover clsact block 40211"
echo "  PASS [6/8]"

# 7. clientmgr clear -> no block 40211, no IFB, no nft clientmgr table, fw4 table hash unchanged
echo "[7/8] clientmgr clear + fw4 preservation..."
fw4_before="$(nft list table inet fw4 | sha256sum | awk '{print $1}')"
out="$(/usr/sbin/clientmgr clear)"
echo "$out" | grep -q '"ok": true' || fail "clear failed: $out"
if tc qdisc show | grep -q '40211'; then
	fail "block 40211 still present after clear"
fi
if ip link show cm-ifb-ul >/dev/null 2>&1; then
	fail "cm-ifb-ul still exists after clear"
fi
if ip link show cm-ifb-dl >/dev/null 2>&1; then
	fail "cm-ifb-dl still exists after clear"
fi
if nft list table inet clientmgr >/dev/null 2>&1; then
	fail "nft table inet clientmgr still exists after clear"
fi
fw4_after="$(nft list table inet fw4 | sha256sum | awk '{print $1}')"
[ "$fw4_before" = "$fw4_after" ] || fail "fw4 table changed during clear ($fw4_before != $fw4_after)"

# Clean test device config and enable init.d service for Step 8 reboot test
reset_clientmgr_cfg
/etc/init.d/clientmgr enable
echo "  PASS [7/8]"
VM_EOF

# 8. Reboot VM and verify clientmgr auto-applies on boot
echo "[8/8] Rebooting VM to verify boot auto-apply..."
"$SSH" 'reboot' || true
sleep 5

# Wait for SSH to come back after reboot (up to 90s)
up=0
for i in $(seq 1 45); do
	if "$SSH" 'true' >/dev/null 2>&1; then
		up=1
		break
	fi
	sleep 2
done
if [[ "$up" != "1" ]]; then
	echo "FAIL: VM did not come back up after reboot" >&2
	exit 1
fi

# Wait a few seconds for START=99 init.d/clientmgr to complete boot apply
boot_ok=0
for i in $(seq 1 15); do
	if "$SSH" 'tc qdisc show | grep -q "ingress_block 40211" && nft list table inet clientmgr >/dev/null 2>&1'; then
		boot_ok=1
		break
	fi
	sleep 2
done
if [[ "$boot_ok" != "1" ]]; then
	echo "FAIL: clientmgr rules were not auto-applied on boot" >&2
	"$SSH" 'tc qdisc show; nft list tables; ls -la /etc/rc.d/*clientmgr* /tmp/clientmgr/' || true
	exit 1
fi
echo "  PASS [8/8]"

# Restore topology so VM is ready for subsequent tests
"$SSH" 'cat >/tmp/cm-topo.sh && chmod +x /tmp/cm-topo.sh && /tmp/cm-topo.sh' < "$ROOT/tests/vm/topo.sh"

echo "ALL PASSED"
