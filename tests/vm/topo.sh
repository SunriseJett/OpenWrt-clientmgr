#!/bin/sh
# Idempotent VM test topology setup (runs inside OpenWrt 25.12.6 VM):
# - netns c1: veth c1h in br-lan, peer c1p MAC 02:00:00:00:00:c1, IP via udhcpc
# - netns srv: veth srvr as UCI iface srvnet (203.0.113.1/24 in wan zone),
#              peer srvp 203.0.113.2/24, uhttpd serving 20MB /big.bin on :80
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

# Clean up any previous uhttpd in srv netns
if [ -f /tmp/cm-srv-uhttpd.pid ]; then
	oldpid="$(cat /tmp/cm-srv-uhttpd.pid 2>/dev/null || true)"
	[ -n "$oldpid" ] && kill "$oldpid" 2>/dev/null || true
	rm -f /tmp/cm-srv-uhttpd.pid
fi

# Ensure OpenWrt dnsmasq serves DHCP on br-lan even though QEMU SLIRP exists on eth0,
# and isolate eth0 <-> c1h at bridge layer so c1 gets DHCP strictly from 192.168.1.1.
if [ "$(uci -q get dhcp.lan.force || echo 0)" != "1" ]; then
	uci set dhcp.lan.force='1'
	uci commit dhcp
	/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
	sleep 1
fi

# Recreate netns c1 and veth c1h <-> c1p
ip netns del c1 2>/dev/null || true
ip link del c1h 2>/dev/null || true
ip netns add c1
ip link add c1h type veth peer name c1p
ip link set c1p address 02:00:00:00:00:c1
ip link set c1p netns c1
ip link set c1h master br-lan up
bridge link set dev eth0 isolated on 2>/dev/null || true
bridge link set dev c1h isolated on 2>/dev/null || true
ip netns exec c1 ip link set lo up
ip netns exec c1 ip link set c1p up

# Recreate netns srv and veth srvr <-> srvp
ip netns del srv 2>/dev/null || true
ip link del srvr 2>/dev/null || true
ip netns add srv
ip link add srvr type veth peer name srvp
ip link set srvp netns srv
ip link set srvr up

# Configure UCI interface srvnet + wan firewall zone idempotently
uci -q batch <<'EOF'
set network.srvnet=interface
set network.srvnet.proto='static'
set network.srvnet.device='srvr'
set network.srvnet.ipaddr='203.0.113.1'
set network.srvnet.netmask='255.255.255.0'
EOF
uci commit network

WAN_ZONE=""
for idx in 0 1 2 3 4 5; do
	zname="$(uci -q get firewall.@zone[$idx].name || true)"
	if [ "$zname" = "wan" ]; then
		WAN_ZONE="@zone[$idx]"
		break
	fi
done
if [ -n "$WAN_ZONE" ]; then
	cur_nets="$(uci -q get firewall.${WAN_ZONE}.network || true)"
	case " $cur_nets " in
		*" srvnet "*) ;;
		*)
			uci add_list firewall.${WAN_ZONE}.network='srvnet'
			uci commit firewall
			;;
	esac
fi

ubus call network reload >/dev/null 2>&1 || /etc/init.d/network reload
sleep 1
ip link set srvr up
ip addr replace 203.0.113.1/24 dev srvr
fw4 reload >/dev/null 2>&1 || /etc/init.d/firewall reload

# Configure srv netns IP and uhttpd serving 20MB big.bin
ip netns exec srv ip link set lo up
ip netns exec srv ip link set srvp up
ip netns exec srv ip addr replace 203.0.113.2/24 dev srvp
ip netns exec srv ip route replace default via 203.0.113.1 dev srvp

mkdir -p /tmp/www
cur_sz=0
if [ -f /tmp/www/big.bin ]; then
	cur_sz="$(wc -c </tmp/www/big.bin | tr -d ' ')"
fi
if [ "$cur_sz" != "20971520" ]; then
	dd if=/dev/zero of=/tmp/www/big.bin bs=1M count=20 2>/dev/null
fi
echo "clientmgr-ok" >/tmp/www/index.html

ip netns exec srv uhttpd -f -p 203.0.113.2:80 -h /tmp/www >/dev/null 2>&1 &
echo "$!" >/tmp/cm-srv-uhttpd.pid
sleep 1

# Obtain DHCP lease for c1
ip netns exec c1 udhcpc -q -n -f -t 10 -T 2 -i c1p -s /tmp/cm-udhcpc.script >/dev/null 2>&1
c1_ip="$(ip netns exec c1 ip -4 addr show dev c1p | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)"
if [ -z "$c1_ip" ]; then
	echo "ERROR: c1 failed to acquire DHCP IP" >&2
	exit 1
fi

# Warm ARP/FDB and verify routing c1 -> srv
ip netns exec c1 ping -c 1 -W 2 192.168.1.1 >/dev/null
ip netns exec c1 ping -c 1 -W 2 203.0.113.2 >/dev/null
echo "TOPO OK: c1=$c1_ip (02:00:00:00:00:c1), srv=203.0.113.2"
