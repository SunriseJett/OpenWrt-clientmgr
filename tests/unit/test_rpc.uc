'use strict';

import * as fs from 'fs';
import { eq, ok, done } from 't';
import { fakesys } from 'fakesys';

const ROOT = sourcepath(0, true) + '/../..';
const RPC_FILE = ROOT + '/applications/luci-app-clientmgr/root/usr/share/rpcd/ucode/clientmgr.uc';

let handle = null;
global.__clientmgr_export_handle = (fn) => { handle = fn; };
let plugin = loadfile(RPC_FILE)();
delete global.__clientmgr_export_handle;

ok(type(handle) == 'function', 'handle function exported from rpcd module');
ok(type(plugin['luci.clientmgr']) == 'object', 'rpcd module returns luci.clientmgr object');
eq(length(keys(plugin['luci.clientmgr'])), 9, 'luci.clientmgr exposes all 9 RPC methods');

const ROUTER_MAC = '02:aa:bb:cc:dd:01';
const C1_MAC = '02:00:00:00:00:c1';
const C2_MAC = '02:00:00:00:00:c2';
const WIFI_MAC = '02:00:00:00:00:w1';
const WIFI_MAC_VALID = '02:00:00:00:00:a1';

function makeSys(opts) {
	let o = opts ?? {};
	let hw = !!o.hw;
	let noShaper = !!o.noShaper;
	let applyFail = !!o.applyFail;

	let stateObj = {
		ports: ['lan1', 'phy0-ap0'],
		slots: { '02:00:00:00:00:c1': 1 },
		banned: [],
		features: {
			shaper: !noShaper && !hw,
			flower: !noShaper,
			ifb: !noShaper,
			hostapd: true
		},
		offload: { sw: false, hw: hw },
		warnings: hw ? [{ code: 'W_HW_OFFLOAD_STATS', detail: '' }] : [],
		applied_at: 1700000000000
	};

	let files = {
		'/sys/class/net/br-lan/address': ROUTER_MAC + '\n',
		'/sys/class/net/lan1/address': ROUTER_MAC + '\n',
		'/sys/class/net/phy0-ap0/address': '02:aa:bb:cc:dd:02\n',
		'/tmp/dhcp.leases':
			'1700003600 02:00:00:00:00:c1 192.168.1.50 client1 *\n' +
			'1700003600 02:00:00:00:00:c2 192.168.1.40 client2 *\n',
		'/tmp/clientmgr/state.json': sprintf('%J\n', stateObj)
	};

	let execMap = {
		'ip -j neigh show': {
			code: 0,
			stdout: sprintf('%J', [
				{ dst: '192.168.1.50', dev: 'br-lan', lladdr: C1_MAC, state: ['REACHABLE'] },
				{ dst: '192.168.1.40', dev: 'br-lan', lladdr: C2_MAC, state: ['REACHABLE'] },
				{ dst: '192.168.1.60', dev: 'br-lan', lladdr: WIFI_MAC_VALID, state: ['REACHABLE'] }
			]),
			stderr: ''
		},
		'bridge -j fdb show br br-lan': {
			code: 0,
			stdout: sprintf('%J', [
				{ mac: C1_MAC, ifname: 'lan1', flags: [], master: 'br-lan', state: '' },
				{ mac: C2_MAC, ifname: 'lan1', flags: [], master: 'br-lan', state: '' }
			]),
			stderr: ''
		},
		'tc -s -j filter show block 40211': {
			code: 0,
			stdout: sprintf('%J', [
				{
					kind: 'flower',
					pref: 300,
					options: {
						keys: { src_mac: C1_MAC },
						actions: [{ stats: { bytes: 1111 } }]
					}
				}
			]),
			stderr: ''
		},
		'tc -s -j filter show block 40212': {
			code: 0,
			stdout: sprintf('%J', [
				{
					kind: 'flower',
					pref: 300,
					options: {
						keys: { dst_mac: C1_MAC },
						actions: [{ stats: { bytes: 2222 } }]
					}
				}
			]),
			stderr: ''
		},
		'/usr/sbin/clientmgr apply': applyFail
			? { code: 1, stdout: sprintf('%J', { ok: false, code: 'E_APPLY_FAILED', detail: 'tc: mock error' }), stderr: '' }
			: { code: 0, stdout: sprintf('%J', { ok: true, warnings: [] }), stderr: '' }
	};

	return fakesys({
		uci: {
			dhcp: {
				lan: { '.type': 'dhcp', '.name': 'lan', interface: 'lan', start: '100', limit: '150' },
				foreign1: { '.type': 'host', '.name': 'foreign1', mac: C2_MAC, ip: '192.168.1.40', name: 'ForeignBox' },
				owned1: { '.type': 'host', '.name': 'owned1', mac: WIFI_MAC_VALID, ip: '192.168.1.60', clientmgr: '1' }
			},
			firewall: {
				defaults: { '.type': 'defaults', '.name': 'defaults', flow_offloading: '0', flow_offloading_hw: hw ? '1' : '0' }
			},
			wireless: {
				radio0: { '.type': 'wifi-device', '.name': 'radio0', band: '5g' },
				ap0: {
					'.type': 'wifi-iface',
					'.name': 'ap0',
					device: 'radio0',
					ifname: 'phy0-ap0',
					ssid: 'Home-5G',
					macfilter: 'allow',
					maclist: [WIFI_MAC_VALID]
				}
			},
			clientmgr: {
				globals: { '.type': 'globals', '.name': 'globals', enabled: '1' },
				d_0200000000c2: {
					'.type': 'device',
					'.name': 'd_0200000000c2',
					mac: C2_MAC,
					remark: 'KeepMyRemark',
					blocked: '1',
					dl_mbps: '10',
					ul_mbps: '5'
				}
			}
		},
		ubus: {
			'network.interface dump': {
				interface: [
					{
						interface: 'lan',
						up: true,
						l3_device: 'br-lan',
						device: 'br-lan',
						'ipv4-address': [{ address: '192.168.1.1', mask: 24 }],
						'ipv6-address': [],
						'ipv6-prefix': [],
						'ipv6-prefix-assignment': []
					}
				]
			},
			'hostapd.phy0-ap0 get_status': {
				freq: 5180,
				ssid: 'Home-5G',
				phy: 'phy0'
			},
			'hostapd.phy0-ap0 get_clients': {
				freq: 5180,
				clients: {
					'02:00:00:00:00:a1': { auth: true, assoc: true, signal: -52 }
				}
			}
		},
		ubusList: ['hostapd.phy0-ap0'],
		dirs: {
			'/sys/class/net/br-lan/brif': ['lan1', 'phy0-ap0']
		},
		files: files,
		exec: execMap,
		nowMs: 1700000005000
	});
}

// 1. status
let fsNormal = makeSys();
let st = handle(fsNormal, 'status', {});
eq(st.ok, true, 'status ok');
eq(st.data.networks[0].name, 'lan', 'status network name');
eq(st.data.networks[0].cidr4, '192.168.1.0/24', 'status network cidr4');
eq(st.data.macfilter_allow, ['Home-5G'], 'status macfilter_allow');
eq(st.data.features.shaper, true, 'status shaper enabled');
eq(st.data.now_ms, 1700000005000, 'status now_ms');

// 2. devices (collects data -> syncOnline -> counters -> merge -> renews ban for blocked C2)
let devRes = handle(fsNormal, 'devices', {});
eq(devRes.ok, true, 'devices ok');
eq(devRes.data.now_ms, 1700000005000, 'devices now_ms');
let devByMac = {};
for (let d in devRes.data.devices)
	devByMac[d.mac] = d;
eq(devByMac[C1_MAC].dl_bytes, 2222, 'devices c1 dl_bytes from counters');
eq(devByMac[C1_MAC].ul_bytes, 1111, 'devices c1 ul_bytes from counters');
eq(devByMac[WIFI_MAC_VALID].conn, 'wifi-5g', 'devices wifi client conn');
ok(length(filter(fsNormal.calls, c => c[0] == 'ubus' && c[2] == 'del_client' && c[3].addr == C2_MAC && c[3].ban_time == 2000000000)) >= 1,
	'devices renews hostapd ban for blocked device');

// 3. set_block: self-block, router-block, normal block + W_ALLOWLIST
eq(handle(fsNormal, 'set_block', { mac: C1_MAC, blocked: true, self_mac: C1_MAC }).code, 'E_SELF_BLOCK', 'set_block rejects self_mac');
eq(handle(fsNormal, 'set_block', { mac: ROUTER_MAC, blocked: true }).code, 'E_ROUTER_BLOCK', 'set_block rejects router mac');
let blkWifi = handle(fsNormal, 'set_block', { mac: WIFI_MAC_VALID, blocked: true, self_mac: C1_MAC });
eq(blkWifi.ok, true, 'set_block succeeds on wifi client');
eq(blkWifi.data.warnings[0].code, 'W_ALLOWLIST', 'set_block warns W_ALLOWLIST when in allow macfilter');
eq(fsNormal.uci.clientmgr.d_0200000000a1.blocked, '1', 'set_block saves blocked=1 to uci');

// 4. set_limit: HW offload, no shaper, clearing always allowed, invalid rate
let fsHw = makeSys({ hw: true });
eq(handle(fsHw, 'set_limit', { mac: C1_MAC, dl_mbps: '10' }).code, 'E_HW_OFFLOAD', 'set_limit rejects when HW offload enabled');
eq(handle(fsHw, 'set_limit', { mac: C1_MAC, dl_mbps: '', ul_mbps: '' }).ok, true, 'set_limit clearing always allowed with HW offload');

let fsNoShaper = makeSys({ noShaper: true });
eq(handle(fsNoShaper, 'set_limit', { mac: C1_MAC, dl_mbps: '10' }).code, 'E_NO_SHAPER', 'set_limit rejects when shaper unavailable');
eq(handle(fsNoShaper, 'set_limit', { mac: C1_MAC, dl_mbps: '', ul_mbps: '' }).ok, true, 'set_limit clearing always allowed without shaper');

eq(handle(fsNormal, 'set_limit', { mac: C1_MAC, dl_mbps: 'abc' }).code, 'E_INVALID_RATE', 'set_limit invalid rate');
eq(handle(fsNormal, 'set_limit', { mac: C1_MAC, dl_mbps: '12.5', ul_mbps: '3' }).ok, true, 'set_limit valid rates');
eq(fsNormal.uci.clientmgr.d_0200000000c1.dl_mbps, '12.5', 'set_limit saved dl_mbps');
eq(fsNormal.uci.clientmgr.d_0200000000c1.ul_mbps, '3', 'set_limit saved ul_mbps');

// 5. set_static & clear_static
let fsStatic = makeSys();
// Remove foreign1 conflict so 192.168.1.40 is only in-use (not static conflict) to match plan assertion
delete fsStatic.uci.dhcp.foreign1;
eq(handle(fsStatic, 'set_static', { mac: C1_MAC, ip: '192.168.1.40' }).code, 'W_IP_IN_USE', 'set_static refuses in-use IP without force');
eq(handle(fsStatic, 'set_static', { mac: C1_MAC, ip: '192.168.1.40', force: true }).ok, true, 'set_static allows in-use IP with force=true');
eq(handle(fsStatic, 'set_static', { mac: '02:00:00:00:00:99', ip: '10.9.9.9' }).code, 'E_DEVICE_NO_NETWORK', 'set_static offline device outside all nets -> E_DEVICE_NO_NETWORK');
eq(handle(fsNormal, 'clear_static', { mac: C2_MAC, delete_foreign: false }).code, 'E_STATIC_FOREIGN', 'clear_static refuses foreign without flag');
eq(handle(fsNormal, 'clear_static', { mac: C2_MAC, delete_foreign: true }).ok, true, 'clear_static deletes foreign with delete_foreign=true');

// 6. set_remark: invalid mac, apply fail still persists UCI config
eq(handle(fsNormal, 'set_remark', { mac: 'bad', remark: 'x' }).code, 'E_INVALID_MAC', 'set_remark invalid mac');
let fsApplyFail = makeSys({ applyFail: true });
let rf = handle(fsApplyFail, 'set_remark', { mac: C1_MAC, remark: 'x' });
eq(rf.code, 'E_APPLY_FAILED', 'set_remark returns E_APPLY_FAILED on apply failure');
eq(fsApplyFail.uci.clientmgr.d_0200000000c1.remark, 'x', 'set_remark persists UCI config even when apply fails');

// 7. reconnect
eq(handle(fsNormal, 'reconnect', { mac: WIFI_MAC_VALID }).ok, true, 'reconnect kicks online wifi device');
eq(handle(fsNormal, 'reconnect', { mac: C1_MAC }).code, 'E_NOT_WIFI', 'reconnect wired device -> E_NOT_WIFI');

// 8. clear_all: resets blocked=0, clears dl_mbps/ul_mbps, preserves remark, removes owned statics when requested
let fsClear = makeSys();
let cr = handle(fsClear, 'clear_all', { remove_static: true });
eq(cr.ok, true, 'clear_all ok');
eq(cr.data.removed_static, 1, 'clear_all removed 1 owned static');
eq(fsClear.uci.clientmgr.d_0200000000c2.remark, 'KeepMyRemark', 'clear_all preserves remark');
eq(fsClear.uci.clientmgr.d_0200000000c2.blocked, '0', 'clear_all resets blocked=0');
eq(fsClear.uci.clientmgr.d_0200000000c2.dl_mbps, '', 'clear_all clears dl_mbps');
eq(fsClear.uci.clientmgr.d_0200000000c2.ul_mbps, '', 'clear_all clears ul_mbps');
eq(fsClear.uci.dhcp.owned1, null, 'clear_all deleted owned static lease');
ok(fsClear.uci.dhcp.foreign1 != null, 'clear_all preserved foreign static lease');

// 9. E_INTERNAL on thrown exception and unknown method
let fsThrows = {
	uciGetAll: function() { die('boom'); }
};
eq(handle(fsThrows, 'devices', {}).code, 'E_INTERNAL', 'thrown exception caught as E_INTERNAL');
eq(handle(fsNormal, 'nope', {}).code, 'E_INTERNAL', 'unknown method -> E_INTERNAL');

done();
