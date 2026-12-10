'use strict';

import { eq, ok, done } from 't';
import { fakesys } from 'fakesys';
import {
	STATE_PATH, readCfg, loadState, saveState,
	applyAll, syncOnline, counters, clearAll
} from 'clientmgr.apply';

function baseFixtures(overrides) {
	let o = overrides ?? {};
	return {
		uci: {
			dhcp: {
				lan: { '.type': 'dhcp', interface: 'lan', start: '100', limit: '150' },
				host_owned: { '.type': 'host', mac: '02:00:00:00:00:11', ip: '192.168.1.50', clientmgr: '1' },
				host_foreign: { '.type': 'host', mac: '02:00:00:00:00:12', ip: '192.168.1.51' }
			},
			firewall: {
				defaults: {
					'.type': 'defaults',
					flow_offloading: o.swOffload ? '1' : '0',
					flow_offloading_hw: o.hwOffload ? '1' : '0'
				}
			},
			clientmgr: o.clientmgr ?? {
				globals: { '.type': 'globals', enabled: '1' },
				d_020000000001: {
					'.type': 'device',
					mac: '02:00:00:00:00:01',
					remark: 'LimitedBox',
					blocked: '0',
					dl_mbps: '10',
					ul_mbps: '2.5'
				},
				d_020000000002: {
					'.type': 'device',
					mac: '02:00:00:00:00:02',
					remark: 'BlockedBox',
					blocked: '1',
					dl_mbps: '',
					ul_mbps: ''
				}
			},
			wireless: {
				radio0: { '.type': 'wifi-device', band: '2g' },
				default_radio0: { '.type': 'wifi-iface', device: 'radio0', mode: 'ap', ssid: 'TestAP' }
			}
		},
		dirs: {
			'/sys/class/net/br-lan/brif': o.ports ?? ['lan1', 'phy0-ap0']
		},
		files: {
			'/sys/class/net/br-lan/address': '02:aa:bb:cc:dd:00\n',
			'/sys/class/net/lan1/address': '02:aa:bb:cc:dd:01\n',
			'/sys/class/net/phy0-ap0/address': '02:aa:bb:cc:dd:02\n',
			...(o.files ?? {})
		},
		ubusList: o.ubusList ?? ['hostapd.phy0-ap0'],
		ubus: {
			'network.interface dump': {
				interface: [
					{
						interface: 'lan',
						up: true,
						l3_device: 'br-lan',
						'ipv4-address': [{ address: '192.168.1.1', mask: 24 }],
						'ipv6-prefix-assignment': [{ address: 'fd00:1::', mask: 64 }]
					}
				]
			},
			'hostapd.phy0-ap0 get_status': { status: 'ENABLED', phy: 'phy0', freq: 2437, ssid: 'TestAP' },
			'hostapd.phy0-ap0 get_clients': { freq: 2437, clients: {} },
			...(o.ubus ?? {})
		},
		exec: {
			'ip -j neigh show': { code: 0, stdout: '[{"dst":"192.168.1.101","dev":"br-lan","lladdr":"02:00:00:00:00:01","state":["REACHABLE"]}]', stderr: '' },
			'bridge -j fdb show br br-lan': { code: 0, stdout: '[]', stderr: '' },
			'tc -j qdisc show': { code: 0, stdout: o.qdiscJson ?? '[]', stderr: '' },
			...(o.exec ?? {})
		},
		nowMs: 1700000123456
	};
}

// 1. Normal applyAll: two ports, one limited, one blocked
let fs = fakesys(baseFixtures());
let cfg = readCfg(fs);
eq(length(cfg), 2, 'readCfg reads two device sections');
eq(loadState(fs).ports, [], 'loadState returns empty state when file missing');

let r = applyAll(fs);
eq(r.ok, true, 'normal applyAll succeeds');
eq(r.warnings, [], 'no warnings on clean apply');
eq(r.state.ports, ['lan1', 'phy0-ap0'], 'state records usable ports');
eq(r.state.banned, ['02:00:00:00:00:02'], 'state records banned MACs');
eq(r.state.features, { shaper: true, flower: true, ifb: true, hostapd: true }, 'all features detected');
eq(r.state.applied_at, 1700000123456, 'state records applied_at');

let tcBatches = filter(fs.calls, c => c[0] == 'exec' && c[1][0] == 'tc' && index(c[1], '-batch') >= 0);
let nftCalls = filter(fs.calls, c => c[0] == 'exec' && c[1][0] == 'nft');
eq(length(tcBatches), 1, 'single tc -batch invocation');
eq(length(nftCalls), 1, 'single nft invocation');
ok(index(tcBatches[0][2], 'qdisc replace dev lan1 ingress_block 40211 egress_block 40212 clsact') >= 0, 'tc batch uses corrected clsact block order');
ok(index(tcBatches[0][2], 'htb rate 10000kbit ceil 10000kbit') >= 0, 'tc batch configures DL HTB class');
ok(index(nftCalls[0][2], '02:00:00:00:00:02') >= 0, 'nft ruleset includes blocked MAC');
ok(length(filter(fs.calls, c => c[0] == 'ubus' && c[2] == 'del_client' && c[3].addr == '02:00:00:00:00:02' && c[3].ban_time == 2000000000)) == 1, 'wifi ban called for blocked MAC');
ok(fs.files[STATE_PATH] != null, 'state file written');

// 2. Hardware offload enabled: no HTB, W_HW_OFFLOAD_STATS warning, counting filters remain
let fsHw = fakesys(baseFixtures({ hwOffload: true }));
let rHw = applyAll(fsHw);
eq(rHw.ok, true, 'HW offload applyAll succeeds');
eq(map(rHw.warnings, w => w.code), ['W_HW_OFFLOAD_STATS'], 'warns W_HW_OFFLOAD_STATS on HW offload');
let hwTc = filter(fsHw.calls, c => c[0] == 'exec' && c[1][0] == 'tc' && index(c[1], '-batch') >= 0)[0][2];
eq(index(hwTc, 'htb'), -1, 'no htb lines when HW offload enabled');
ok(index(hwTc, 'action gact ok') >= 0, 'counting filter still installed under HW offload');

// 3. Review Focus #5: tc batch failure -> ok=false, E_APPLY_FAILED, nft still runs, state still written
let fsTcFail = fakesys(baseFixtures({
	exec: {
		'tc -force -batch -': { code: 2, stdout: '', stderr: 'RTNETLINK answers: Operation not supported' }
	}
}));
let rf = applyAll(fsTcFail);
eq(rf.ok, false, 'tc batch failure returns ok=false');
eq(rf.code, 'E_APPLY_FAILED', 'tc batch failure returns E_APPLY_FAILED');
ok(index(rf.detail, 'tc') == 0, 'detail starts with failing command name');
eq(length(filter(fsTcFail.calls, c => c[0] == 'exec' && c[1][0] == 'nft')), 1, 'nft still executes after tc failure');
ok(fsTcFail.files[STATE_PATH] != null, 'state file still written after tc failure');

// 4. Flower missing fallback: features.flower=false, nft still applies
let fsNoFlower = fakesys(baseFixtures({
	exec: {
		'tc -force -batch -': (argv, stdin) => {
			if (index(stdin, 'flower') >= 0)
				return { code: 2, stdout: '', stderr: 'Unknown filter "flower", hence option "src_mac" is unparsable' };
			return { code: 0, stdout: '', stderr: '' };
		}
	}
}));
let rnf = applyAll(fsNoFlower);
eq(rnf.ok, true, 'missing flower degrades cleanly');
eq(rnf.state.features.flower, false, 'features.flower becomes false');
eq(rnf.state.features.shaper, false, 'features.shaper becomes false');
eq(length(filter(fsNoFlower.calls, c => c[0] == 'exec' && c[1][0] == 'nft')), 1, 'nft still runs when flower missing');

// 5. Review Focus #1: Port occupied by SQM ingress -> W_PORT_BUSY, never deletes foreign qdisc
let sqmQdisc = sprintf('%J', [
	{ kind: 'ingress', handle: 'ffff:', dev: 'eth9', parent: 'ffff:fff1', options: {} },
	{ kind: 'clsact', handle: 'ffff:', dev: 'lan1', parent: 'ffff:fff1', ingress_block: 40211, egress_block: 40212, options: {} }
]);
let fsBusy = fakesys(baseFixtures({
	ports: ['lan1', 'eth9'],
	qdiscJson: sqmQdisc,
	files: {
		'/tmp/clientmgr/state.json': sprintf('%J', { ports: ['lan1', 'eth9'], slots: {}, banned: [], features: { flower: true } })
	}
}));
let rBusy = applyAll(fsBusy);
eq(rBusy.ok, true, 'applyAll with SQM port succeeds');
eq(rBusy.warnings, [{ code: 'W_PORT_BUSY', detail: 'eth9' }], 'warns W_PORT_BUSY for SQM port');
eq(rBusy.state.ports, ['lan1'], 'only usable port stored in state');
let busyBatch = filter(fsBusy.calls, c => c[0] == 'exec' && c[1][0] == 'tc' && index(c[1], '-batch') >= 0)[0][2];
eq(index(busyBatch, 'eth9'), -1, 'busy SQM port never appears in tc batch (neither replace nor del)');

// 6. Previously blocked MAC now unblocked -> unban called on Wi-Fi
let fsUnban = fakesys(baseFixtures({
	clientmgr: {
		globals: { '.type': 'globals', enabled: '1' },
		d_020000000002: { '.type': 'device', mac: '02:00:00:00:00:02', remark: 'Unblocked', blocked: '0' }
	},
	files: {
		'/tmp/clientmgr/state.json': sprintf('%J', {
			ports: ['lan1'],
			slots: { '02:00:00:00:00:02': 1 },
			banned: ['02:00:00:00:00:02'],
			features: { shaper: true, flower: true, ifb: true, hostapd: true }
		})
	}
}));
let rUnban = applyAll(fsUnban);
eq(rUnban.ok, true, 'unban applyAll succeeds');
eq(rUnban.state.banned, [], 'banned list cleared');
ok(
	length(filter(fsUnban.calls, c => c[0] == 'ubus' && c[2] == 'del_client' && c[3].addr == '02:00:00:00:00:02' && c[3].ban_time == 0)) == 1,
	'wifi unban called for previously blocked MAC'
);

// 7. syncOnline: adds only new MACs without clearing block
let stSynced = syncOnline(fs, ['02:00:00:00:00:01', '02:00:00:00:00:09']);
ok(exists(stSynced.slots, '02:00:00:00:00:09'), 'syncOnline assigns slot to new MAC');
let syncBatches = filter(fs.calls, c => c[0] == 'exec' && c[1][0] == 'tc' && index(c[1], '-batch') >= 0);
eq(length(syncBatches), 2, 'syncOnline runs one incremental tc batch');
eq(index(syncBatches[1][2], 'filter del'), -1, 'syncOnline never clears blocks');
ok(index(syncBatches[1][2], '02:00:00:00:00:09') >= 0, 'syncOnline adds filter for new MAC');
// Calling syncOnline again with same MACs is a no-op
syncOnline(fs, ['02:00:00:00:00:09']);
eq(length(filter(fs.calls, c => c[0] == 'exec' && c[1][0] == 'tc' && index(c[1], '-batch') >= 0)), 2, 'syncOnline is no-op when MAC already slotted');

// 8. counters
let fsCtr = fakesys(baseFixtures({
	exec: {
		'tc -s -j filter show block 40211': {
			code: 0,
			stdout: '[{"protocol":"all","pref":300,"kind":"flower","options":{"handle":1,"keys":{"src_mac":"02:00:00:00:00:01"},"actions":[{"order":1,"kind":"gact","stats":{"bytes":111}}]}}]',
			stderr: ''
		},
		'tc -s -j filter show block 40212': {
			code: 0,
			stdout: '[{"protocol":"all","pref":300,"kind":"flower","options":{"handle":1,"keys":{"dst_mac":"02:00:00:00:00:01"},"actions":[{"order":1,"kind":"gact","stats":{"bytes":222}}]}}]',
			stderr: ''
		}
	}
}));
eq(counters(fsCtr)['02:00:00:00:00:01'], { ul_bytes: 111, dl_bytes: 222 }, 'counters parses block 40211 and 40212');

// 9. clearAll: cleans only state.ports ∪ our block-40211 ports (never foreign SQM port), unbans, removes owned static leases if requested
let clearQdisc = sprintf('%J', [
	{ kind: 'clsact', handle: 'ffff:', dev: 'lan1', parent: 'ffff:fff1', ingress_block: 40211, egress_block: 40212, options: {} },
	{ kind: 'clsact', handle: 'ffff:', dev: 'lan2', parent: 'ffff:fff1', ingress_block: 40211, egress_block: 40212, options: {} },
	{ kind: 'ingress', handle: 'ffff:', dev: 'eth9', parent: 'ffff:fff1', options: {} }
]);
let fsClear = fakesys(baseFixtures({
	qdiscJson: clearQdisc,
	files: {
		'/tmp/clientmgr/state.json': sprintf('%J', {
			ports: ['lan1', 'eth9'],
			slots: { '02:00:00:00:00:02': 1 },
			banned: ['02:00:00:00:00:02'],
			features: { shaper: true, flower: true, ifb: true, hostapd: true }
		})
	}
}));
let rc = clearAll(fsClear, true);
eq(rc, { ok: true, removed_static: 1 }, 'clearAll returns ok and removed_static count');
let clearBatch = filter(fsClear.calls, c => c[0] == 'exec' && c[1][0] == 'tc' && index(c[1], '-batch') >= 0)[0][2];
ok(index(clearBatch, 'qdisc del dev lan1 clsact') >= 0, 'clearAll deletes clsact on state.ports');
ok(index(clearBatch, 'qdisc del dev lan2 clsact') >= 0, 'clearAll deletes clsact on discovered block-40211 port');
eq(index(clearBatch, 'eth9'), -1, 'clearAll never deletes foreign qdisc on eth9');
ok(length(filter(fsClear.calls, c => c[0] == 'exec' && join(' ', c[1]) == 'ip link del cm-ifb-ul')) == 1, 'clearAll deletes cm-ifb-ul');
ok(length(filter(fsClear.calls, c => c[0] == 'exec' && join(' ', c[1]) == 'ip link del cm-ifb-dl')) == 1, 'clearAll deletes cm-ifb-dl');
ok(length(filter(fsClear.calls, c => c[0] == 'exec' && c[1][0] == 'nft' && index(c[2], 'delete table inet clientmgr') >= 0)) == 1, 'clearAll tears down nft table');
ok(length(filter(fsClear.calls, c => c[0] == 'ubus' && c[2] == 'del_client' && c[3].ban_time == 0)) == 1, 'clearAll unbans Wi-Fi MACs');
eq(fsClear.files[STATE_PATH], null, 'clearAll removes state.json');
eq(exists(fsClear.uci.dhcp, 'host_owned'), false, 'clearAll deletes owned static host');
eq(exists(fsClear.uci.dhcp, 'host_foreign'), true, 'clearAll preserves foreign static host');

// 10. Repeated apply when IFB already has root htb deletes old htb before recreating
let existingHtbQdisc = sprintf('%J', [
	{ kind: 'clsact', handle: 'ffff:', dev: 'lan1', parent: 'ffff:fff1', ingress_block: 40211, egress_block: 40212, options: {} },
	{ kind: 'htb', handle: '1:', dev: 'cm-ifb-ul', root: true, options: {} },
	{ kind: 'htb', handle: '1:', dev: 'cm-ifb-dl', root: true, options: {} }
]);
let fsReapply = fakesys(baseFixtures({ qdiscJson: existingHtbQdisc }));
let rReapply = applyAll(fsReapply);
eq(rReapply.ok, true, 'repeated apply with existing IFB htb succeeds');
let reapplyBatch = filter(fsReapply.calls, c => c[0] == 'exec' && c[1][0] == 'tc' && index(c[1], '-batch') >= 0)[0][2];
ok(index(reapplyBatch, 'qdisc del dev cm-ifb-ul root') >= 0, 'deletes existing root htb on cm-ifb-ul before replace');
ok(index(reapplyBatch, 'qdisc del dev cm-ifb-dl root') >= 0, 'deletes existing root htb on cm-ifb-dl before replace');
ok(index(reapplyBatch, 'qdisc del dev cm-ifb-dl root') < index(reapplyBatch, 'qdisc replace dev cm-ifb-dl root handle 1: htb default fff0'), 'del precedes replace on cm-ifb-dl');

done();
