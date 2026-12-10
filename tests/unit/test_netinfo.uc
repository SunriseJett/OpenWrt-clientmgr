'use strict';

import * as fs from 'fs';
import { eq, ok, done } from 't';
import { fakesys } from 'fakesys';
import { lanNetworks, routerMacs, offloadState, localCidrs } from 'clientmgr.netinfo';

const FIXDIR = sourcepath(0, true) + '/../fixtures/';

function loadJson(name) {
	return json(fs.readfile(FIXDIR + name));
}

let ifdump = loadJson('unit_ifdump.json');
let dhcpUci = loadJson('unit_dhcp.uci.json');
let fwUci = loadJson('unit_firewall.uci.json');
let brifLines = filter(
	split(trim(fs.readfile(FIXDIR + 'unit_brif_br-lan.txt')), '\n'),
	s => s != ''
);

let sys = fakesys({
	uci: {
		dhcp: dhcpUci,
		firewall: fwUci
	},
	ubus: {
		'network.interface dump': ifdump
	},
	dirs: {
		'/sys/class/net/br-lan/brif': brifLines,
		'/sys/class/net/br-guest/brif': []
	},
	files: {
		'/sys/class/net/br-lan/address': '02:aa:bb:cc:dd:01\n',
		'/sys/class/net/lan1/address': '02:aa:bb:cc:dd:01\n',
		'/sys/class/net/phy0-ap0/address': '02:aa:bb:cc:dd:02\n',
		'/sys/class/net/phy1-ap0/address': '02:AA:BB:CC:DD:03\n',
		'/sys/class/net/br-guest/address': '02:aa:bb:cc:dd:04\n'
	}
});

let nets = lanNetworks(sys);
eq(map(nets, n => n.name), ['lan', 'guest'], 'lanNetworks includes lan and guest, excludes wan/v6only/disabled');
eq(nets[0].l3dev, 'br-lan', 'lan l3dev');
eq(nets[0].ports, ['lan1', 'phy0-ap0', 'phy1-ap0'], 'lan bridge ports');
eq(nets[0].ip4, '192.168.1.1', 'lan ip4');
eq(nets[0].prefix4, 24, 'lan prefix4');
eq(nets[0].cidr4, '192.168.1.0/24', 'lan cidr4');
eq(nets[0].pool, { start: 100, limit: 150 }, 'lan pool');
eq(nets[0].cidr6, ['fd12:3456:789a::/64', '2408:8000:1:2::/64'], 'lan cidr6 deduplicated');
eq(nets[0].ip6, ['fd12:3456:789a::1', '2408:8000:1:2::1'], 'lan ip6 addresses');

eq(nets[1].l3dev, 'br-guest', 'guest l3dev');
eq(nets[1].ports, ['br-guest'], 'guest empty bridge falls back to l3dev');
eq(nets[1].pool, { start: 100, limit: 150 }, 'guest default pool 100/150');
eq(nets[1].cidr4, '192.168.20.0/24', 'guest cidr4');

let rmacs = routerMacs(sys, nets);
eq(rmacs, [
	'02:aa:bb:cc:dd:01',
	'02:aa:bb:cc:dd:02',
	'02:aa:bb:cc:dd:03',
	'02:aa:bb:cc:dd:04'
], 'routerMacs normalized and deduplicated');

let off = offloadState(sys);
eq(off.sw, true, 'offloadState sw true');
eq(off.hw, false, 'offloadState hw false');

let sysHw = fakesys({
	uci: {
		firewall: {
			defaults: { '.type': 'defaults', flow_offloading: '0', flow_offloading_hw: '1' }
		}
	}
});
eq(offloadState(sysHw), { sw: false, hw: true }, 'offloadState hw flag independent');

let cidrs = localCidrs(nets);
eq(cidrs.v4, ['192.168.1.0/24', '192.168.20.0/24'], 'localCidrs v4');
eq(cidrs.v6, ['fd12:3456:789a::/64', '2408:8000:1:2::/64', 'fe80::/10'], 'localCidrs v6 with fe80::/10');
eq(cidrs.v6[length(cidrs.v6) - 1], 'fe80::/10', 'localCidrs v6 ends with fe80::/10');

// Verify real OpenWrt 25.12.6 VM ifdump fixture (ipv6-prefix-assignment when ipv6-address/ipv6-prefix are empty)
let vmIfdump = loadJson('vm_ifdump.json');
let sysVm = fakesys({
	uci: {
		dhcp: {
			lan: { '.type': 'dhcp', '.name': 'lan', interface: 'lan', start: '100', limit: '150' },
			wan: { '.type': 'dhcp', '.name': 'wan', interface: 'wan', ignore: '1' }
		}
	},
	ubus: { 'network.interface dump': vmIfdump },
	dirs: { '/sys/class/net/br-lan/brif': ['eth0', 'c1h'] }
});
let vmNets = lanNetworks(sysVm);
eq(length(vmNets), 1, 'vm_ifdump discovers only lan');
eq(vmNets[0].cidr4, '192.168.1.0/24', 'vm_ifdump lan cidr4');
eq(vmNets[0].cidr6, ['fdc2:9cdb:a88d::/60'], 'vm_ifdump lan ULA from ipv6-prefix-assignment');
eq(vmNets[0].ip6, ['fdc2:9cdb:a88d::1'], 'vm_ifdump lan local-address ip6');
eq(vmNets[0].ports, ['c1h', 'eth0'], 'vm_ifdump lan ports sorted');

done();
