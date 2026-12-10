#!/bin/sh
# Task 9 Wi-Fi integration test (runs inside OpenWrt 25.12.6 VM using mac80211_hwsim)
set -eu

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

cleanup() {
	cat >/etc/config/clientmgr <<'CFG'
config globals 'globals'
	option enabled '1'
CFG
	/usr/sbin/clientmgr clear >/dev/null 2>&1 || true
	for ns in w1 w2; do
		if [ -f "/tmp/cm-wpa-${ns}.pid" ]; then
			p="$(cat "/tmp/cm-wpa-${ns}.pid" 2>/dev/null || true)"
			[ -n "$p" ] && kill "$p" 2>/dev/null || true
			rm -f "/tmp/cm-wpa-${ns}.pid"
		fi
		ip netns del "$ns" 2>/dev/null || true
	done
	wifi down 2>/dev/null || true
	rm -f /etc/config/wireless
	rmmod mac80211_hwsim 2>/dev/null || true
}
trap cleanup EXIT

# Set up hwsim AP + 2 STA netns (w1, w2)
/tmp/cm-wifi-setup.sh
. /tmp/cm-wifi-env.sh

echo "Using AP=$AP_OBJ ($AP_IF), w1=$w1_MAC ($w1_IF), w2=$w2_MAC ($w2_IF)"

# Start clean with clientmgr applied
cat >/etc/config/clientmgr <<'CFG'
config globals 'globals'
	option enabled '1'
CFG
/usr/sbin/clientmgr apply >/dev/null

# 1. Device list shows w1 MAC with conn == 'wifi-2.4g'
echo "[1/5] Verify w1 conn == 'wifi-2.4g'..."
w1_conn="$(ucode -e "
	import sys from 'clientmgr.sys';
	import * as netinfo from 'clientmgr.netinfo';
	import * as wifi from 'clientmgr.wifi';
	import * as devices from 'clientmgr.devices';
	let nets = netinfo.lanNetworks(sys);
	let ifs = wifi.apIfaces(sys);
	let wcl = wifi.clients(sys, ifs);
	let list = devices.merge({
		nets, neigh: [], fdb: [], leases: [], wifi: wcl,
		statics: [], cfg: [], routerMacs: netinfo.routerMacs(sys, nets), counters: {}
	});
	let found = filter(list, d => d.mac == '${w1_MAC}');
	print(length(found) > 0 ? found[0].conn : 'NOT_FOUND', '\n');
")"
[ "$w1_conn" = "wifi-2.4g" ] || fail "expected w1 conn='wifi-2.4g', got '$w1_conn'"
echo "  PASS [1/5]"

# 2. Block w1 -> disconnects within 10s, stays disconnected for 60s, w2 unaffected
echo "[2/5] Block w1 and verify 60s ban persistence (w2 unaffected)..."
SEC_W1="d_$(echo "$w1_MAC" | tr -d ':')"
uci -q batch <<EOF
set clientmgr.${SEC_W1}=device
set clientmgr.${SEC_W1}.mac='${w1_MAC}'
set clientmgr.${SEC_W1}.blocked='1'
EOF
uci commit clientmgr
/usr/sbin/clientmgr apply >/dev/null

# Wait up to 10s for w1 disconnect
disc=0
i=0
while [ "$i" -lt 10 ]; do
	if ! iw dev "$AP_IF" station dump | grep -qi "$w1_MAC"; then
		disc=1
		break
	fi
	i=$((i + 1))
	sleep 1
done
[ "$disc" = "1" ] || fail "w1 did not disconnect within 10s after ban"

# Verify w1 stays blocked for 60s and w2 stays connected
t=0
while [ "$t" -lt 60 ]; do
	sleep 10
	t=$((t + 10))
	if iw dev "$AP_IF" station dump | grep -qi "$w1_MAC"; then
		fail "w1 re-associated at ${t}s while still blocked!"
	fi
	if ! ubus call "$AP_OBJ" get_clients | grep -qi "$w2_MAC"; then
		fail "w2 was unexpectedly disconnected at ${t}s when only w1 was blocked!"
	fi
	echo "  ... ${t}s/60s: w1 still blocked, w2 still connected"
done
echo "  PASS [2/5]"

# 3. Unblock w1 -> re-associates and gets IP within 60s
echo "[3/5] Unblock w1 and verify re-association + DHCP..."
uci set "clientmgr.${SEC_W1}.blocked=0"
uci commit clientmgr
/usr/sbin/clientmgr apply >/dev/null

reassoc=0
i=0
while [ "$i" -lt 60 ]; do
	if ubus call "$AP_OBJ" get_clients | grep -qi "$w1_MAC"; then
		reassoc=1
		break
	fi
	i=$((i + 1))
	sleep 1
done
[ "$reassoc" = "1" ] || fail "w1 failed to re-associate within 60s after unblock"

ip netns exec w1 udhcpc -q -n -f -t 10 -T 2 -i "$w1_IF" -s /tmp/cm-udhcpc.script >/dev/null 2>&1
w1_ip="$(ip netns exec w1 ip -4 addr show dev "$w1_IF" | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)"
[ -n "$w1_ip" ] || fail "w1 failed to acquire IP after unblock"
echo "  w1 re-associated in ${i}s with IP $w1_ip"
echo "  PASS [3/5]"

# 4. Review Focus #2: Keep w1 blocked, tear down & recreate AP (`wifi up`),
#    verify ifindex changes (interface truly recreated) and hotplug restores clsact + Wi-Fi ban within 10s
echo "[4/5] Review Focus #2: wifi restart recreates AP and hotplug restores clsact + Wi-Fi ban..."
uci set "clientmgr.${SEC_W1}.blocked=1"
uci commit clientmgr
/usr/sbin/clientmgr apply >/dev/null
sleep 2
if iw dev "$AP_IF" station dump | grep -qi "$w1_MAC"; then
	fail "w1 still associated before wifi reload test"
fi

old_ifindex="$(cat "/sys/class/net/${AP_IF}/ifindex")"
wifi up

# Wait up to 12s for recreated AP iface (new ifindex) + hotplug apply
ok_reload=0
NEW_AP_OBJ=""
NEW_AP_IF=""
new_ifindex=""
i=0
while [ "$i" -lt 12 ]; do
	NEW_AP_OBJ="$(ubus list 2>/dev/null | grep '^hostapd\.' | head -n1 || true)"
	if [ -n "$NEW_AP_OBJ" ]; then
		NEW_AP_IF="${NEW_AP_OBJ#hostapd.}"
		new_ifindex="$(cat "/sys/class/net/${NEW_AP_IF}/ifindex" 2>/dev/null || echo "")"
		if [ -n "$new_ifindex" ] && [ "$new_ifindex" != "$old_ifindex" ] && \
		   tc qdisc show dev "$NEW_AP_IF" 2>/dev/null | grep -q 'ingress_block 40211' && \
		   ubus call "$NEW_AP_OBJ" list_bans 2>/dev/null | grep -qi "$w1_MAC"; then
			ok_reload=1
			break
		fi
	fi
	i=$((i + 1))
	sleep 1
done
[ "$ok_reload" = "1" ] || fail "after wifi restart (${i}s), AP '$NEW_AP_IF' (ifindex $old_ifindex->$new_ifindex) missing clsact block 40211 or w1 ban"
AP_OBJ="$NEW_AP_OBJ"
AP_IF="$NEW_AP_IF"
sleep 5
if iw dev "$AP_IF" station dump | grep -qi "$w1_MAC"; then
	fail "w1 associated after wifi restart despite remaining blocked"
fi
echo "  AP recreated ($AP_IF ifindex $old_ifindex->$new_ifindex), clsact + ban restored by hotplug in ${i}s; w1 remains blocked"
echo "  PASS [4/5]"

# Unblock w1 and wait for both w1 and w2 to be associated for Step 5
uci set "clientmgr.${SEC_W1}.blocked=0"
uci commit clientmgr
/usr/sbin/clientmgr apply >/dev/null
i=0
while [ "$i" -lt 30 ]; do
	cl_out="$(ubus call "$AP_OBJ" get_clients 2>/dev/null || true)"
	if echo "$cl_out" | grep -qi "$w1_MAC" && echo "$cl_out" | grep -qi "$w2_MAC"; then
		break
	fi
	i=$((i + 1))
	sleep 1
done

# 5. kick(w1) disconnects only w1, does NOT affect w2
echo "[5/5] Kick w1 without disturbing w2..."
w2_conn_before="$(iw dev "$AP_IF" station get "$w2_MAC" | awk '/connected time:/{print $3}')"
sleep 2
kick_res="$(ucode -e "
	import sys from 'clientmgr.sys';
	import * as wifi from 'clientmgr.wifi';
	let ifs = wifi.apIfaces(sys);
	let r = wifi.kick(sys, ifs, '${w1_MAC}');
	print(sprintf('%J\n', r));
")"
echo "$kick_res" | grep -q '"ok": true' || fail "wifi.kick failed: $kick_res"
sleep 1
if ! ubus call "$AP_OBJ" get_clients | grep -qi "$w2_MAC"; then
	fail "w2 was disconnected by kicking w1!"
fi
w2_conn_after="$(iw dev "$AP_IF" station get "$w2_MAC" | awk '/connected time:/{print $3}')"
echo "  w2 connected time: before=${w2_conn_before}s, after=${w2_conn_after}s"
[ "$w2_conn_after" -ge "$w2_conn_before" ] || fail "w2 connected time reset after kicking w1 ($w2_conn_before -> $w2_conn_after)"
echo "  PASS [5/5]"

echo "ALL PASSED"
