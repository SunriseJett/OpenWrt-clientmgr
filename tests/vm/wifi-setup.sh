#!/bin/sh
# Idempotent mac80211_hwsim Wi-Fi topology setup (runs inside OpenWrt 25.12.6 VM):
# - radio0: AP SSID 'cm-test' (WPA2 psk2, band=2g, channel=6, HT20, country=US, lan)
# - radio1 -> netns w1: wpa_supplicant + udhcpc
# - radio2 -> netns w2: wpa_supplicant + udhcpc (second STA for kick isolation check)
set -eu

cat >/tmp/cm-udhcpc.script <<'EOF'
#!/bin/sh
case "$1" in
	deconfig)
		ip addr flush dev "$interface" 2>/dev/null || true
		;;
	bound|renew)
		ip addr flush dev "$interface" 2>/dev/null || true
		ip addr add "$ip/${mask:-24}" dev "$interface"
		if [ -n "${router:-}" ]; then
			gw="${router%% *}"
			ip route replace default via "$gw" dev "$interface"
		fi
		;;
esac
EOF
chmod +x /tmp/cm-udhcpc.script

# Clean up any previous wpa_supplicant processes and netns
for ns in w1 w2; do
	if [ -f "/tmp/cm-wpa-${ns}.pid" ]; then
		p="$(cat "/tmp/cm-wpa-${ns}.pid" 2>/dev/null || true)"
		[ -n "$p" ] && kill "$p" 2>/dev/null || true
		rm -f "/tmp/cm-wpa-${ns}.pid"
	fi
	ip netns del "$ns" 2>/dev/null || true
done

# Stop wireless and reload clean mac80211_hwsim with 3 radios
wifi down 2>/dev/null || true
sleep 1
rmmod mac80211_hwsim 2>/dev/null || true
insmod mac80211_hwsim radios=3
sleep 1

# Discover the 3 hwsim phys sorted numerically
PHYS="$(ls -1 /sys/class/ieee80211 | grep '^phy' | sed 's/^phy//' | sort -n | sed 's/^/phy/')"
PHY0="$(echo "$PHYS" | sed -n '1p')"
PHY1="$(echo "$PHYS" | sed -n '2p')"
PHY2="$(echo "$PHYS" | sed -n '3p')"

if [ -z "$PHY0" ] || [ -z "$PHY1" ] || [ -z "$PHY2" ]; then
	echo "ERROR: expected 3 hwsim phys, got: $PHYS" >&2
	exit 1
fi

# Generate clean /etc/config/wireless for radio0 only; disable radio1/radio2 so netifd leaves them for STAs
rm -f /etc/config/wireless
wifi config

uci -q batch <<'EOF'
set wireless.radio0.disabled='0'
set wireless.radio0.band='2g'
set wireless.radio0.channel='6'
set wireless.radio0.htmode='HT20'
set wireless.radio0.country='US'
set wireless.default_radio0.disabled='0'
set wireless.default_radio0.mode='ap'
set wireless.default_radio0.network='lan'
set wireless.default_radio0.ssid='cm-test'
set wireless.default_radio0.encryption='psk2'
set wireless.default_radio0.key='clientmgr123'
delete wireless.radio1
delete wireless.default_radio1
delete wireless.radio2
delete wireless.default_radio2
EOF
uci commit wireless

# Ensure ubusd ACLs, wpad, and netifd pick up the new hwsim phys and wireless config
kill -HUP "$(pidof ubusd)" 2>/dev/null || true
/etc/init.d/wpad restart >/dev/null 2>&1 || true
sleep 1
ubus call network reload >/dev/null 2>&1 || true
sleep 1
wifi up

# Wait for hostapd.<ap_if> to register and become ENABLED
AP_OBJ=""
i=0
while [ "$i" -lt 30 ]; do
	AP_OBJ="$(ubus list 2>/dev/null | grep '^hostapd\.' | head -n1 || true)"
	if [ -n "$AP_OBJ" ]; then
		st="$(ubus call "$AP_OBJ" get_status 2>/dev/null | grep '"status": "ENABLED"' || true)"
		if [ -n "$st" ]; then
			break
		fi
	fi
	i=$((i + 1))
	sleep 1
done

if [ -z "$AP_OBJ" ]; then
	echo "ERROR: hostapd AP did not come up" >&2
	exit 1
fi
AP_IF="${AP_OBJ#hostapd.}"

# Ensure dnsmasq serves DHCP on br-lan and isolate AP port from QEMU SLIRP on eth0
if [ "$(uci -q get dhcp.lan.force || echo 0)" != "1" ]; then
	uci set dhcp.lan.force='1'
	uci commit dhcp
	/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
	sleep 1
fi
bridge link set dev eth0 isolated on 2>/dev/null || true
bridge link set dev "$AP_IF" isolated on 2>/dev/null || true

# Helper to configure a STA netns
setup_sta() {
	ns="$1"
	phy="$2"
	ip netns add "$ns"
	iw phy "$phy" set netns name "$ns"
	ip netns exec "$ns" ip link set lo up
	sta_if="$(ip netns exec "$ns" iw dev | awk '/Interface /{print $2; exit}')"
	if [ -z "$sta_if" ]; then
		sta_if="sta_${ns}"
		ip netns exec "$ns" iw phy "$phy" interface add "$sta_if" type managed
	fi
	ip netns exec "$ns" ip link set "$sta_if" up
	sta_mac="$(ip netns exec "$ns" cat "/sys/class/net/$sta_if/address" | tr 'A-Z' 'a-z')"

	cat >"/tmp/wpa_${ns}.conf" <<EOF
network={
	ssid="cm-test"
	psk="clientmgr123"
	scan_freq=2437
}
EOF
	ip netns exec "$ns" wpa_supplicant -B -P "/tmp/cm-wpa-${ns}.pid" -i "$sta_if" -c "/tmp/wpa_${ns}.conf" -s

	# Wait for association (up to 20s)
	j=0
	while [ "$j" -lt 20 ]; do
		if ubus call "$AP_OBJ" get_clients 2>/dev/null | grep -qi "$sta_mac"; then
			break
		fi
		j=$((j + 1))
		sleep 1
	done
	if ! ubus call "$AP_OBJ" get_clients 2>/dev/null | grep -qi "$sta_mac"; then
		echo "ERROR: STA $ns ($sta_mac) failed to associate with $AP_OBJ" >&2
		exit 1
	fi

	ip netns exec "$ns" udhcpc -q -n -f -t 10 -T 2 -i "$sta_if" -s /tmp/cm-udhcpc.script >/dev/null 2>&1
	sta_ip="$(ip netns exec "$ns" ip -4 addr show dev "$sta_if" | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)"
	echo "${ns}_IF=$sta_if"
	echo "${ns}_MAC=$sta_mac"
	echo "${ns}_IP=$sta_ip"
}

W1_INFO="$(setup_sta w1 "$PHY1")"
W2_INFO="$(setup_sta w2 "$PHY2")"

cat >/tmp/cm-wifi-env.sh <<EOF
AP_OBJ=$AP_OBJ
AP_IF=$AP_IF
PHY0=$PHY0
PHY1=$PHY1
PHY2=$PHY2
$W1_INFO
$W2_INFO
EOF

echo "WIFI SETUP OK: AP=$AP_OBJ ($AP_IF), $W1_INFO, $W2_INFO"
