'use strict';

import { eq, ok, done } from 't';
import { fakesys } from 'fakesys';
import { statics, setStatic, clearStatic, removeOwned } from 'clientmgr.dhcp';

let fs = fakesys({
	uci: {
		dhcp: {
			host1: {
				'.type': 'host',
				'.name': 'host1',
				mac: 'AA:BB:CC:00:00:01',
				ip: '192.168.1.20',
				name: 'ExistingHost'
			},
			host2: {
				'.type': 'host',
				'.name': 'host2',
				mac: 'aa:bb:cc:00:00:02 aa:bb:cc:00:00:03',
				ip: '192.168.1.22'
			},
			host3: {
				'.type': 'host',
				'.name': 'host3',
				mac: ['aa:bb:cc:00:00:04'],
				ip: '192.168.1.24',
				clientmgr: '1'
			}
		}
	}
});

// statics parsing: single string uppercase, space-separated multi-MAC, list mac
let st = statics(fs);
eq(length(st), 4, 'statics expands all 4 MACs across 3 host sections');
eq(filter(st, s => s.mac == 'aa:bb:cc:00:00:01')[0].owned, false, 'host1 not owned');
eq(filter(st, s => s.mac == 'aa:bb:cc:00:00:01')[0].shared, false, 'host1 not shared');
eq(filter(st, s => s.mac == 'aa:bb:cc:00:00:02')[0].shared, true, 'host2 mac1 shared');
eq(filter(st, s => s.mac == 'aa:bb:cc:00:00:03')[0].shared, true, 'host2 mac2 shared');
eq(filter(st, s => s.mac == 'aa:bb:cc:00:00:04')[0].owned, true, 'host3 owned');
eq(filter(st, s => s.mac == 'aa:bb:cc:00:00:04')[0].shared, false, 'host3 single list mac not shared');

// Review Focus #4: modifying or deleting multi-MAC shared host section rejected
eq(setStatic(fs, 'aa:bb:cc:00:00:03', '192.168.1.33', '').code, 'E_STATIC_SHARED', 'setStatic rejects shared host');
eq(clearStatic(fs, 'aa:bb:cc:00:00:02', true).code, 'E_STATIC_SHARED', 'clearStatic rejects shared host');

// Different MAC format (dashes/uppercase) updates existing foreign host1 in place, preserves original name when name is empty
eq(setStatic(fs, 'AA-BB-CC-00-00-01', '192.168.1.21', '').ok, true, 'setStatic updates existing foreign host');
eq(fs.uci.dhcp.host1.ip, '192.168.1.21', 'host1 ip updated in place');
eq(fs.uci.dhcp.host1.name, 'ExistingHost', 'host1 original name preserved when name empty');

// New MAC creates new host section with clientmgr='1'
let created = setStatic(fs, 'aa:bb:cc:00:00:05', '192.168.1.55', 'TV-Living');
eq(created.ok, true, 'setStatic creates new section');
eq(fs.uci.dhcp[created.section].mac, 'aa:bb:cc:00:00:05', 'new section mac');
eq(fs.uci.dhcp[created.section].ip, '192.168.1.55', 'new section ip');
eq(fs.uci.dhcp[created.section].name, 'TV-Living', 'new section hostname');
eq(fs.uci.dhcp[created.section].clientmgr, '1', 'new section marked clientmgr=1');

// Chinese-only remark leaves dnsmasq hostname empty (not written)
let createdZh = setStatic(fs, 'aa:bb:cc:00:00:06', '192.168.1.56', '客厅电视');
eq(createdZh.ok, true, 'setStatic with Chinese name succeeds');
eq(fs.uci.dhcp[createdZh.section].name, null, 'Chinese-only name omitted from dhcp host');
// Clean up 00:06 so removeOwned below matches plan assertion count=1
eq(clearStatic(fs, 'aa:bb:cc:00:00:06', false).ok, true, 'clearStatic removes owned 00:06');

// clearStatic on foreign without deleteForeign -> E_STATIC_FOREIGN with foreign:true
let cf = clearStatic(fs, 'aa:bb:cc:00:00:01', false);
eq(cf.code, 'E_STATIC_FOREIGN', 'clearStatic refuses foreign without flag');
eq(cf.foreign, true, 'clearStatic sets foreign=true');
ok(fs.uci.dhcp.host1 != null, 'host1 not deleted');

// clearStatic on owned host3 (list mac) succeeds
eq(clearStatic(fs, 'aa:bb:cc:00:00:04', false).ok, true, 'clearStatic removes owned host3');
eq(fs.uci.dhcp.host3, null, 'host3 deleted');

// dnsmasq reload invoked
ok(index(map(fs.calls, c => join(' ', c[1] ?? [])), '/etc/init.d/dnsmasq reload') >= 0, 'dnsmasq reload called');

// removeOwned removes only remaining clientmgr=1 section (00:05), leaves foreign host1 & host2
eq(removeOwned(fs), 1, 'removeOwned deletes 1 owned host');
eq(fs.uci.dhcp[created.section], null, 'owned 00:05 deleted');
ok(fs.uci.dhcp.host1 != null, 'foreign host1 preserved');
ok(fs.uci.dhcp.host2 != null, 'foreign host2 preserved');

// clearStatic on foreign with deleteForeign=true succeeds
eq(clearStatic(fs, 'aa:bb:cc:00:00:01', true).ok, true, 'clearStatic deletes foreign when confirmed');
eq(fs.uci.dhcp.host1, null, 'foreign host1 deleted after confirmation');

// Multi-MAC list mac also detected as shared (Review Focus #4)
let fsListMulti = fakesys({
	uci: {
		dhcp: {
			hostList: {
				'.type': 'host',
				'.name': 'hostList',
				mac: ['AA-BB-CC-11-22-33', 'aabb.cc11.2244'],
				ip: '192.168.1.80'
			}
		}
	}
});
let stList = statics(fsListMulti);
eq(length(stList), 2, 'list mac with 2 entries produces 2 statics');
eq(stList[0].shared, true, 'list mac multi entry 1 shared');
eq(stList[1].shared, true, 'list mac multi entry 2 shared');
eq(setStatic(fsListMulti, 'aa:bb:cc:11:22:33', '192.168.1.81', '').code, 'E_STATIC_SHARED', 'multi list mac rejected');

// Validation errors
eq(setStatic(fs, 'bad-mac', '192.168.1.90', '').code, 'E_INVALID_MAC', 'setStatic invalid mac');
eq(setStatic(fs, 'aa:bb:cc:00:00:09', 'bad-ip', '').code, 'E_INVALID_IP', 'setStatic invalid ip');

done();
