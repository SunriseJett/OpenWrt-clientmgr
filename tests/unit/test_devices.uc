'use strict';

import * as fs from 'fs';
import { eq, ok, done } from 't';
import { parseLeases, merge } from 'clientmgr.devices';

const FIXDIR = sourcepath(0, true) + '/../fixtures/';

function loadJson(name) {
	return json(fs.readfile(FIXDIR + name));
}

let leaseText = fs.readfile(FIXDIR + 'unit_dhcp.leases');
let leases = parseLeases(leaseText);
eq(length(leases), 3, 'parseLeases ignores duid line and parses 3 IPv4 leases');
eq(leases[0], { mac: '02:00:00:00:00:0a', ip: '192.168.1.23', hostname: 'iPad' }, 'parseLeases normal hostname');
eq(leases[1], { mac: '02:00:00:00:00:0e', ip: '192.168.1.60', hostname: '' }, 'parseLeases wildcard hostname -> empty');

let nets = [
	{
		name: 'lan',
		l3dev: 'br-lan',
		ports: ['lan1', 'phy0-ap0', 'phy1-ap0'],
		ip4: '192.168.1.1',
		prefix4: 24,
		cidr4: '192.168.1.0/24',
		ip6: ['2408:8000:1:2::1'],
		cidr6: ['2408:8000:1:2::/64'],
		pool: { start: 100, limit: 150 }
	},
	{
		name: 'guest',
		l3dev: 'br-guest',
		ports: ['br-guest'],
		ip4: '192.168.20.1',
		prefix4: 24,
		cidr4: '192.168.20.0/24',
		ip6: [],
		cidr6: [],
		pool: { start: 100, limit: 150 }
	}
];

let MAC_A = '02:00:00:00:00:0a'; // Wi-Fi 5G online, lease + remark
let MAC_B = '02:00:00:00:00:0b'; // Wired REACHABLE, no lease, no remark
let MAC_C = '02:00:00:00:00:0c'; // Wired STALE, not in fdb, has static -> offline
let MAC_D = '02:00:00:00:00:0d'; // IPv6-only REACHABLE -> ip=null, listed
let MAC_E = '02:00:00:00:00:0e'; // Two IPv4s (STALE + REACHABLE) -> picks REACHABLE
let MAC_F = '02:00:00:00:00:0f'; // Only in cfg (blocked=1), offline
let MAC_G = '02:aa:bb:cc:dd:01'; // Router MAC in neigh -> excluded
let MAC_UNCFG_STALE = '02:00:00:00:00:99'; // STALE, not in fdb, no cfg/static -> excluded
let MAC_WAN = '02:00:00:00:00:ee'; // On WAN eth1 -> excluded

let list = merge({
	nets: nets,
	neigh: loadJson('unit_neigh.json'),
	fdb: loadJson('unit_fdb.json'),
	leases: leases,
	wifi: loadJson('unit_wifi_clients.json'),
	statics: [
		{ mac: MAC_C, ip: '192.168.1.55', name: 'OfficeNAS', owned: true, shared: false }
	],
	cfg: [
		{ mac: MAC_A, remark: '小明的iPad', blocked: false, dl_mbps: 10, ul_mbps: 2 },
		{ mac: MAC_F, remark: '旧手机', blocked: true, dl_mbps: null, ul_mbps: null }
	],
	routerMacs: [MAC_G],
	counters: {
		'02:00:00:00:00:0a': { dl_bytes: 50000, ul_bytes: 12000 }
	}
});

let byMac = {};
for (let d in list)
	byMac[d.mac] = d;

// Core plan assertions (A-G)
eq(byMac[MAC_A].name, '小明的iPad', 'A: remark overrides hostname');
eq(byMac[MAC_A].hostname, 'iPad', 'A: hostname preserved');
eq(byMac[MAC_A].conn, 'wifi-5g', 'A: wifi-5g conn');
eq(byMac[MAC_A].signal, -55, 'A: wifi signal');
eq(byMac[MAC_A].dl_bytes, 50000, 'A: dl_bytes from counters');
eq(byMac[MAC_A].ul_bytes, 12000, 'A: ul_bytes from counters');
eq(byMac[MAC_A].ip6, [], 'A: fe80 link-local excluded from ip6');
eq(byMac[MAC_A].online, true, 'A: online');

eq(byMac[MAC_B].name, '', 'B: no lease no remark -> empty name');
eq(byMac[MAC_B].ip, '192.168.1.50', 'B: ip from neighbor table');
eq(byMac[MAC_B].conn, 'wired', 'B: wired conn');
eq(byMac[MAC_B].online, true, 'B: REACHABLE online');
eq(byMac[MAC_B].dl_bytes, null, 'B: no counter -> null');

eq(byMac[MAC_C].online, false, 'C: wired STALE not in fdb -> offline');
eq(byMac[MAC_C].name, 'OfficeNAS', 'C: static name used when no remark');
eq(byMac[MAC_C].ip, '192.168.1.55', 'C: offline ip from static');
eq(byMac[MAC_C].static, { ip: '192.168.1.55', owned: true, shared: false }, 'C: static info');
eq(byMac[MAC_C].network, 'lan', 'C: network inferred from static ip');

eq(byMac[MAC_D].ip, null, 'D: IPv6-only -> ip is null');
eq(byMac[MAC_D].ip6, ['2408:8000:1:2::50'], 'D: global IPv6 collected, fe80 excluded');
eq(byMac[MAC_D].online, true, 'D: IPv6-only REACHABLE is online');
eq(byMac[MAC_D].network, 'lan', 'D: network inferred from neigh dev');
eq(byMac[MAC_D].name, '', 'D: no name -> empty string');

eq(byMac[MAC_E].ip, '192.168.1.61', 'E: prefers REACHABLE IPv4 over STALE');
eq(byMac[MAC_E].online, true, 'E: online');

eq(byMac[MAC_F].blocked, true, 'F: blocked from cfg');
eq(byMac[MAC_F].online, false, 'F: offline');
eq(byMac[MAC_F].ip, '192.168.1.30', 'F: offline ip from lease');
eq(byMac[MAC_F].name, '旧手机', 'F: remark overrides lease hostname');

eq(byMac[MAC_G], null, 'G: router MAC excluded');
eq(byMac[MAC_UNCFG_STALE], null, 'unconfigured STALE not in fdb excluded');
eq(byMac[MAC_WAN], null, 'WAN neighbor excluded');

// Ordering: online first (A:.23, B:.50, E:.61, D:null), then offline (F:.30, C:.55)
eq(map(list, d => d.online), [true, true, true, true, false, false], 'online devices sorted before offline');
eq(map(list, d => d.mac), [MAC_A, MAC_B, MAC_E, MAC_D, MAC_F, MAC_C], 'sorted by online desc, ip4 asc, null-ip last');

// Additional edge cases: STALE + in non-permanent FDB => online; STALE on non-bridge => online; unknown wifi band => 'wifi'
let edgeList = merge({
	nets: nets,
	neigh: [
		{ dst: '192.168.1.70', dev: 'br-lan', lladdr: '02:00:00:00:00:70', state: ['STALE'] },
		{ dst: '192.168.20.10', dev: 'br-guest', lladdr: '02:00:00:00:00:71', state: ['STALE'] }
	],
	fdb: [
		{ mac: '02:00:00:00:00:70', ifname: 'lan1', flags: [], master: 'br-lan', state: '' }
	],
	leases: [],
	wifi: {
		'02:00:00:00:00:72': { band: null, signal: -60 }
	},
	statics: [],
	cfg: [],
	routerMacs: [],
	counters: {}
});

let edgeByMac = {};
for (let d in edgeList)
	edgeByMac[d.mac] = d;

eq(edgeByMac['02:00:00:00:00:70'].online, true, 'STALE + non-permanent FDB -> online');
eq(edgeByMac['02:00:00:00:00:71'].online, true, 'STALE on non-bridge network -> online');
eq(edgeByMac['02:00:00:00:00:71'].network, 'guest', 'guest network detected');
eq(edgeByMac['02:00:00:00:00:72'].conn, 'wifi', 'unknown wifi band -> wifi');
eq(edgeByMac['02:00:00:00:00:72'].online, true, 'wifi client without neigh -> online');

// Verify real OpenWrt 25.12.6 VM neigh + fdb captures
let vmList = merge({
	nets: [
		{
			name: 'lan',
			l3dev: 'br-lan',
			ports: ['c1h', 'eth0'],
			ip4: '192.168.1.1',
			prefix4: 24,
			cidr4: '192.168.1.0/24',
			ip6: ['fdc2:9cdb:a88d::1'],
			cidr6: ['fdc2:9cdb:a88d::/60'],
			pool: { start: 100, limit: 150 }
		}
	],
	neigh: loadJson('vm_neigh.json'),
	fdb: loadJson('vm_fdb.json'),
	leases: [],
	wifi: {},
	statics: [],
	cfg: [],
	routerMacs: ['52:54:00:12:34:56', '26:3d:06:95:4a:af'],
	counters: {}
});
let vmByMac = {};
for (let d in vmList)
	vmByMac[d.mac] = d;
eq(vmByMac['02:00:00:00:00:c1'].online, true, 'vm_neigh c1 online');
eq(vmByMac['02:00:00:00:00:c1'].ip, '192.168.1.50', 'vm_neigh c1 ip');
eq(vmByMac['02:00:00:00:00:c1'].ip6, [], 'vm_neigh c1 fe80 excluded');
eq(vmByMac['52:55:c0:a8:01:02'].online, true, 'vm_neigh host online');
eq(vmByMac['52:56:00:00:00:02'].online, true, 'vm_neigh STALE + dynamic FDB online');
eq(vmByMac['0a:e3:3c:a7:15:b7'], null, 'vm_neigh srvr (non-LAN) excluded');
eq(vmByMac['52:55:0a:00:02:02'], null, 'vm_neigh eth1 (WAN) excluded');

done();
