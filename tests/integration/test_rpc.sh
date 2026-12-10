#!/bin/sh
# Integration test for Task 10: luci.clientmgr rpcd backend & whoami controller
# Runs inside OpenWrt 25.12.6 VM (invoked via tests/vm/run-integration.sh test_rpc)
set -eu

C1_MAC="02:00:00:00:00:c1"
C1_SEC="d_0200000000c1"
PASS=0
FAIL=0

pass() {
	PASS=$((PASS + 1))
	echo "PASS: $1"
}

fail() {
	FAIL=$((FAIL + 1))
	echo "FAIL: $1" >&2
}

assert_json() {
	desc="$1"
	payload="$2"
	expr="$3"
	if ucode -e "let d = json(ARGV[0]); if (!($expr)) exit(1);" "$payload"; then
		pass "$desc"
	else
		fail "$desc (payload=$payload)"
	fi
}

cleanup_uci() {
	uci -q delete "clientmgr.${C1_SEC}" || true
	uci commit clientmgr >/dev/null 2>&1 || true
	# Remove any leftover clientmgr-owned dhcp host for C1_MAC
	for sec in $(uci show dhcp 2>/dev/null | sed -n "s/^dhcp\.\([^.=]*\)\.mac='${C1_MAC}'$/\1/p"); do
		if [ "$(uci -q get "dhcp.${sec}.clientmgr" || true)" = "1" ]; then
			uci -q delete "dhcp.${sec}" || true
		fi
	done
	uci commit dhcp >/dev/null 2>&1 || true
	/etc/init.d/dnsmasq reload >/dev/null 2>&1 || true
}

cleanup_uci
/usr/sbin/clientmgr apply >/dev/null 2>&1 || true

# Get c1's current DHCP IP and ensure ARP/FDB is fresh
C1_IP="$(ip netns exec c1 ip -4 addr show dev c1p | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)"
if [ -z "$C1_IP" ]; then
	fail "c1 has IPv4 address"
	exit 1
fi
ip netns exec c1 ping -c 1 -W 2 192.168.1.1 >/dev/null 2>&1 || true

# 1. Verify ubus object is registered
if ubus list luci.clientmgr >/dev/null 2>&1; then
	pass "ubus object luci.clientmgr is registered"
else
	fail "ubus object luci.clientmgr not found"
	exit 1
fi

# 2. status
OUT="$(ubus call luci.clientmgr status)"
assert_json "status returns ok and lan network" "$OUT" \
	"d.ok === true && type(d.data.networks) == 'array' && length(filter(d.data.networks, n => n.name == 'lan' && n.cidr4 == '192.168.1.0/24')) == 1 && type(d.data.now_ms) == 'int'"

# 3. devices sees c1 online
OUT="$(ubus call luci.clientmgr devices)"
assert_json "devices lists c1 (02:00:00:00:00:c1) online with IP" "$OUT" \
	"d.ok === true && length(filter(d.data.devices, x => x.mac == '${C1_MAC}' && x.online === true && x.ip == '${C1_IP}')) == 1"

# 4. set_remark -> checks UCI + devices name
OUT="$(ubus call luci.clientmgr set_remark "{\"mac\":\"${C1_MAC}\",\"remark\":\"TestBox\"}")"
assert_json "set_remark succeeds" "$OUT" "d.ok === true"
if [ "$(uci -q get "clientmgr.${C1_SEC}.remark" || true)" = "TestBox" ]; then
	pass "set_remark persisted to UCI"
else
	fail "set_remark not persisted to UCI"
fi
OUT="$(ubus call luci.clientmgr devices)"
assert_json "devices reflects updated remark" "$OUT" \
	"d.ok === true && length(filter(d.data.devices, x => x.mac == '${C1_MAC}' && x.name == 'TestBox' && x.remark == 'TestBox')) == 1"

# 5. set_static & clear_static -> checks UCI dhcp host
OUT="$(ubus call luci.clientmgr set_static "{\"mac\":\"${C1_MAC}\",\"ip\":\"192.168.1.77\",\"force\":false}")"
assert_json "set_static succeeds" "$OUT" "d.ok === true"
if uci show dhcp | grep -q "ip='192.168.1.77'"; then
	pass "set_static wrote dhcp host section"
else
	fail "set_static did not write dhcp host section"
fi

OUT="$(ubus call luci.clientmgr clear_static "{\"mac\":\"${C1_MAC}\",\"delete_foreign\":false}")"
assert_json "clear_static removes owned static lease" "$OUT" "d.ok === true"
if ! uci show dhcp | grep -q "ip='192.168.1.77'"; then
	pass "clear_static removed dhcp host section"
else
	fail "clear_static left dhcp host section behind"
fi

# 6. set_limit -> checks UCI + tc HTB class on cm-ifb-dl / cm-ifb-ul
OUT="$(ubus call luci.clientmgr set_limit "{\"mac\":\"${C1_MAC}\",\"dl_mbps\":\"8\",\"ul_mbps\":\"4\"}")"
assert_json "set_limit succeeds" "$OUT" "d.ok === true"
if [ "$(uci -q get "clientmgr.${C1_SEC}.dl_mbps" || true)" = "8" ] && [ "$(uci -q get "clientmgr.${C1_SEC}.ul_mbps" || true)" = "4" ]; then
	pass "set_limit persisted dl_mbps/ul_mbps to UCI"
else
	fail "set_limit UCI values mismatch"
fi
if tc class show dev cm-ifb-dl | grep -qi "8Mbit\|8000Kbit" && tc class show dev cm-ifb-ul | grep -qi "4Mbit\|4000Kbit"; then
	pass "set_limit created HTB classes on cm-ifb-dl and cm-ifb-ul"
else
	fail "set_limit HTB classes missing on IFB devices"
fi

# 7. set_block (self-block rejected, then block & verify nft + tc, then unblock)
OUT="$(ubus call luci.clientmgr set_block "{\"mac\":\"${C1_MAC}\",\"blocked\":true,\"self_mac\":\"${C1_MAC}\"}")"
assert_json "set_block rejects self_mac with E_SELF_BLOCK" "$OUT" "d.ok === false && d.code == 'E_SELF_BLOCK'"

OUT="$(ubus call luci.clientmgr set_block "{\"mac\":\"${C1_MAC}\",\"blocked\":true,\"self_mac\":\"\"}")"
assert_json "set_block blocks c1" "$OUT" "d.ok === true"
if [ "$(uci -q get "clientmgr.${C1_SEC}.blocked" || true)" = "1" ] && \
   nft list set inet clientmgr blocked | grep -qi "${C1_MAC}" && \
   tc filter show block 40211 prio 100 | grep -qi "${C1_MAC}"; then
	pass "set_block updated UCI, nft set blocked, and tc block 40211 prio 100"
else
	fail "set_block missing in UCI/nft/tc"
fi

OUT="$(ubus call luci.clientmgr set_block "{\"mac\":\"${C1_MAC}\",\"blocked\":false,\"self_mac\":\"\"}")"
assert_json "set_block unblocks c1" "$OUT" "d.ok === true"
if [ "$(uci -q get "clientmgr.${C1_SEC}.blocked" || true)" = "0" ] && \
   ! nft list set inet clientmgr blocked | grep -qi "${C1_MAC}"; then
	pass "set_block unblock cleared UCI and nft set"
else
	fail "set_block unblock left stale state"
fi

# 8. reconnect on wired device returns E_NOT_WIFI cleanly
OUT="$(ubus call luci.clientmgr reconnect "{\"mac\":\"${C1_MAC}\"}")"
assert_json "reconnect on wired c1 returns E_NOT_WIFI" "$OUT" "d.ok === false && d.code == 'E_NOT_WIFI'"

# 9. whoami endpoint from inside c1 netns returns c1's IP
ip netns exec c1 ping -c 1 -W 2 192.168.1.1 >/dev/null 2>&1 || true
COOKIE="$( (printf 'POST /cgi-bin/luci/ HTTP/1.0\r\nHost: 192.168.1.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 33\r\n\r\nluci_username=root&luci_password='; sleep 1) | ip netns exec c1 nc 192.168.1.1 80 | tr -d '\r' | sed -n 's/^[Ss]et-[Cc]ookie: *\(sysauth_http=[^;]*\).*/\1/p' | head -n1)"
if [ -z "$COOKIE" ]; then
	fail "failed to obtain LuCI login cookie from c1 netns"
else
	WHOAMI_BODY="$(ip netns exec c1 uclient-fetch -q -O - --header="Cookie: ${COOKIE}" "http://192.168.1.1/cgi-bin/luci/admin/network/clientmgr/whoami" 2>/dev/null || true)"
	assert_json "whoami from c1 netns returns c1 IP (${C1_IP})" "$WHOAMI_BODY" "d?.ip == '${C1_IP}'"
fi

# 10. clear_all: resets blocked/limits, keeps remark, removes owned statics, tears down nft/tc
ubus call luci.clientmgr set_static "{\"mac\":\"${C1_MAC}\",\"ip\":\"192.168.1.78\",\"force\":false}" >/dev/null
ubus call luci.clientmgr set_block "{\"mac\":\"${C1_MAC}\",\"blocked\":true,\"self_mac\":\"\"}" >/dev/null
OUT="$(ubus call luci.clientmgr clear_all '{"remove_static":true}')"
assert_json "clear_all succeeds and removes owned static" "$OUT" "d.ok === true && d.data.removed_static >= 1"

if [ "$(uci -q get "clientmgr.${C1_SEC}.remark" || true)" = "TestBox" ] && \
   [ "$(uci -q get "clientmgr.${C1_SEC}.blocked" || true)" = "0" ] && \
   [ -z "$(uci -q get "clientmgr.${C1_SEC}.dl_mbps" || true)" ] && \
   [ -z "$(uci -q get "clientmgr.${C1_SEC}.ul_mbps" || true)" ]; then
	pass "clear_all preserved remark and reset blocked/limits in UCI"
else
	fail "clear_all did not properly reset UCI config"
fi

if ! nft list table inet clientmgr >/dev/null 2>&1 && ! tc qdisc show | grep -q "40211"; then
	pass "clear_all removed nft table and tc block 40211"
else
	fail "clear_all left nft or tc rules behind"
fi

# Clean up test section and re-apply clean baseline
cleanup_uci
/usr/sbin/clientmgr apply >/dev/null 2>&1 || true

echo "SUMMARY: ${PASS} passed, ${FAIL} failed"
if [ "$FAIL" -ne 0 ]; then
	exit 1
fi
echo "ALL PASSED"
