'use strict';

import { readfile, dirname } from 'fs';
import { eq, ok, done } from 't';
import {
	BLOCK_UL, BLOCK_DL, IFB_UL, IFB_DL,
	assignSlots, portsUsable, ourPorts,
	buildAll, buildSync, teardown, parseStats
} from 'clientmgr.shaper';

let fixDir = dirname(sourcepath(0)) + '/../fixtures/';
function loadJson(name) {
	return json(readfile(fixDir + name));
}

// Constants
eq(BLOCK_UL, 40211, 'BLOCK_UL constant');
eq(BLOCK_DL, 40212, 'BLOCK_DL constant');
eq(IFB_UL, 'cm-ifb-ul', 'IFB_UL constant');
eq(IFB_DL, 'cm-ifb-dl', 'IFB_DL constant');

// assignSlots: preserve existing, reuse freed lowest slot, remove absent
eq(assignSlots({ 'a': 1, 'b': 2 }, ['b', 'c']), { 'b': 2, 'c': 1 }, 'assignSlots reuses slot 1');
eq(assignSlots(null, ['m1', 'm2', 'm1']), { 'm1': 1, 'm2': 2 }, 'assignSlots deduplicates and starts at 1');

// assignSlots: 4000 limit cap
let manyMacs = [];
for (let i = 1; i <= 4005; i++)
	push(manyMacs, sprintf('02:00:00:00:%02x:%02x', (i >> 8) & 0xff, i & 0xff));
let manySlots = assignSlots({}, manyMacs);
eq(length(keys(manySlots)), 4000, 'assignSlots caps at 4000 slots');
eq(manySlots[manyMacs[0]], 1, 'first slot is 1');
eq(manySlots[manyMacs[3999]], 4000, '4000th slot is 4000');
eq(exists(manySlots, manyMacs[4000]), false, '4001st MAC omitted');

// portsUsable (Review Focus #1: SQM/foreign ingress/clsact detected as busy, our clsact is usable)
let qdiscFixture = loadJson('shaper_tc_qdisc_show.json');
let pu = portsUsable(qdiscFixture, ['lan1', 'phy0-ap0', 'eth9']);
eq(pu.busy, ['eth9'], 'eth9 with SQM ingress is busy');
eq(pu.usable, ['lan1', 'phy0-ap0'], 'lan1 (our clsact) and phy0-ap0 (clean) are usable');

let pu2 = portsUsable(qdiscFixture, ['lan1', 'eth9', 'eth10', 'eth11']);
eq(pu2.busy, ['eth9', 'eth10', 'eth11'], 'foreign ingress and foreign clsact ports are busy');
eq(pu2.usable, ['lan1'], 'only our clsact port is usable');
eq(ourPorts(qdiscFixture), ['lan1'], 'ourPorts returns only ports with our clsact blocks');

// portsUsable also accepts raw JSON string
let puStr = portsUsable(readfile(fixDir + 'shaper_tc_qdisc_show.json'), ['lan1', 'eth9']);
eq(puStr, { usable: ['lan1'], busy: ['eth9'] }, 'portsUsable accepts raw JSON string');

// buildAll with shaping=true
let baseInput = {
	ports: ['lan1'],
	cidrs: { v4: ['192.168.1.0/24'], v6: ['fe80::/10'] },
	devices: [
		{ mac: '02:00:00:00:00:01', slot: 1, blocked: false, dl_mbps: 10, ul_mbps: 2.5 },
		{ mac: '02:00:00:00:00:02', slot: 2, blocked: true, dl_mbps: null, ul_mbps: null }
	],
	shaping: true
};
let lines = buildAll(baseInput);

ok(index(lines, 'qdisc replace dev lan1 ingress_block 40211 egress_block 40212 clsact') >= 0, 'attaches clsact on usable port (blocks before clsact)');
ok(index(lines, 'filter del block 40211') >= 0, 'clears block 40211');
ok(index(lines, 'filter del block 40212') >= 0, 'clears block 40212');
ok(index(lines, 'filter add block 40211 protocol all prio 100 flower src_mac 02:00:00:00:00:02 action drop') >= 0, 'prio 100 UL drop for blocked MAC');
ok(index(lines, 'filter add block 40212 protocol all prio 100 flower dst_mac 02:00:00:00:00:02 action drop') >= 0, 'prio 100 DL drop for blocked MAC');
ok(index(lines, 'filter add block 40211 protocol ip prio 200 flower dst_ip 192.168.1.0/24 action ok') >= 0, 'prio 200 UL IPv4 LAN bypass');
ok(index(lines, 'filter add block 40212 protocol ip prio 200 flower src_ip 192.168.1.0/24 action ok') >= 0, 'prio 200 DL IPv4 LAN bypass');
ok(index(lines, 'filter add block 40211 protocol ipv6 prio 201 flower dst_ip fe80::/10 action ok') >= 0, 'prio 201 UL IPv6 LAN bypass');
ok(index(lines, 'filter add block 40212 protocol ipv6 prio 201 flower src_ip fe80::/10 action ok') >= 0, 'prio 201 DL IPv6 LAN bypass');
ok(index(lines, 'filter add block 40211 protocol all prio 202 flower dst_mac 01:00:00:00:00:00/01:00:00:00:00:00 action ok') >= 0, 'prio 202 UL multicast/broadcast bypass');
ok(index(lines, 'filter add block 40212 protocol all prio 202 flower dst_mac 01:00:00:00:00:00/01:00:00:00:00:00 action ok') >= 0, 'prio 202 DL multicast/broadcast bypass');
ok(index(lines, 'filter add block 40211 protocol all prio 300 handle 1 flower src_mac 02:00:00:00:00:01 action skbedit priority 1:101 pipe action mirred egress redirect dev cm-ifb-ul') >= 0, 'prio 300 UL shaping redirect');
ok(index(lines, 'filter add block 40212 protocol all prio 300 handle 1 flower dst_mac 02:00:00:00:00:01 action skbedit priority 1:101 pipe action mirred egress redirect dev cm-ifb-dl') >= 0, 'prio 300 DL shaping redirect');
ok(index(lines, 'filter add block 40211 protocol all prio 300 handle 2 flower src_mac 02:00:00:00:00:02 action gact ok') >= 0, 'prio 300 UL counting filter for unlimited device');
ok(index(lines, 'filter add block 40212 protocol all prio 300 handle 2 flower dst_mac 02:00:00:00:00:02 action gact ok') >= 0, 'prio 300 DL counting filter for unlimited device');
ok(index(lines, 'qdisc replace dev cm-ifb-ul root handle 1: htb default fff0') >= 0, 'IFB UL htb root qdisc');
ok(index(lines, 'class replace dev cm-ifb-ul parent 1: classid 1:fff0 htb rate 10gbit') >= 0, 'IFB UL default class');
ok(index(lines, 'class replace dev cm-ifb-ul parent 1: classid 1:101 htb rate 2500kbit ceil 2500kbit') >= 0, 'IFB UL device class 2.5Mbps -> 2500kbit');
ok(index(lines, 'qdisc replace dev cm-ifb-ul parent 1:101 handle 101: fq_codel') >= 0, 'IFB UL fq_codel leaf');
ok(index(lines, 'qdisc replace dev cm-ifb-dl root handle 1: htb default fff0') >= 0, 'IFB DL htb root qdisc');
ok(index(lines, 'class replace dev cm-ifb-dl parent 1: classid 1:fff0 htb rate 10gbit') >= 0, 'IFB DL default class');
ok(index(lines, 'class replace dev cm-ifb-dl parent 1: classid 1:101 htb rate 10000kbit ceil 10000kbit') >= 0, 'IFB DL device class 10Mbps -> 10000kbit');
ok(index(lines, 'qdisc replace dev cm-ifb-dl parent 1:101 handle 101: fq_codel') >= 0, 'IFB DL fq_codel leaf');

// buildAll skips qdisc replace for ports already attached with our clsact
let linesAttached = buildAll({ ...baseInput, ports: ['lan1', 'phy0-ap0'], attached: ['lan1'] });
eq(index(linesAttached, 'qdisc replace dev lan1 ingress_block 40211 egress_block 40212 clsact'), -1, 'skips already-attached port');
ok(index(linesAttached, 'qdisc replace dev phy0-ap0 ingress_block 40211 egress_block 40212 clsact') >= 0, 'attaches unattached port');

// buildAll with shaping=false degrades limited devices to counting filter and emits no htb lines
let linesNoShape = buildAll({ ...baseInput, shaping: false });
eq(length(filter(linesNoShape, l => index(l, 'htb') >= 0)), 0, 'no htb lines when shaping=false');
eq(length(filter(linesNoShape, l => index(l, 'mirred') >= 0)), 0, 'no mirred lines when shaping=false');
ok(index(linesNoShape, 'filter add block 40212 protocol all prio 300 handle 1 flower dst_mac 02:00:00:00:00:01 action gact ok') >= 0, 'shaping=false falls back to gact ok');

// buildAll safety: invalid MAC/port/CIDR strings are never interpolated
let linesUnsafe = buildAll({
	ports: ['lan1', 'eth0; rm -rf /'],
	cidrs: { v4: ['192.168.1.0/24', 'bad;cidr'], v6: ['fe80::/10'] },
	devices: [{ mac: "'; rm -rf / #", slot: 5, blocked: true, dl_mbps: 10, ul_mbps: 10 }],
	shaping: true
});
eq(length(filter(linesUnsafe, l => index(l, 'rm -rf') >= 0 || index(l, 'bad;cidr') >= 0)), 0, 'rejects unsafe strings in tc batch');

// buildSync: only adds prio 300 counting filters without clearing blocks
let syncLines = buildSync([{ mac: '02:00:00:00:00:05', slot: 5 }]);
eq(syncLines, [
	'filter add block 40211 protocol all prio 300 handle 5 flower src_mac 02:00:00:00:00:05 action gact ok',
	'filter add block 40212 protocol all prio 300 handle 5 flower dst_mac 02:00:00:00:00:05 action gact ok'
], 'buildSync emits only prio 300 counting filters');

// teardown
eq(teardown(['lan1']), [
	'qdisc del dev lan1 clsact',
	'qdisc del dev cm-ifb-ul root',
	'qdisc del dev cm-ifb-dl root'
], 'teardown deletes clsact on owned ports and IFB root qdiscs');

// parseStats
let ulFix = loadJson('shaper_tc_filter_block40211.json');
let dlFix = loadJson('shaper_tc_filter_block40212.json');
let stats = parseStats(ulFix, dlFix);
eq(stats['02:00:00:00:00:01'], { ul_bytes: 12345, dl_bytes: 67890 }, 'parseStats extracts shaped device bytes from first action');
eq(stats['02:00:00:00:00:03'], { ul_bytes: 500, dl_bytes: 1500 }, 'parseStats extracts gact counting device bytes');
eq(exists(stats, '02:00:00:00:00:02'), false, 'parseStats ignores prio 100 drop filters');

// parseStats also accepts JSON strings
let statsStr = parseStats(
	readfile(fixDir + 'shaper_tc_filter_block40211.json'),
	readfile(fixDir + 'shaper_tc_filter_block40212.json')
);
eq(statsStr['02:00:00:00:00:01'], { ul_bytes: 12345, dl_bytes: 67890 }, 'parseStats accepts raw JSON strings');

// Verify against real OpenWrt 25.12.6 VM captures (vm_tc_*.json)
let vmQdisc = loadJson('vm_tc_qdisc_show.json');
eq(ourPorts(vmQdisc), ['eth0', 'c1h'], 'ourPorts detects real VM clsact ports');
eq(portsUsable(vmQdisc, ['eth0', 'c1h', 'eth1']), { usable: ['eth0', 'c1h', 'eth1'], busy: [] }, 'portsUsable accepts real VM qdisc output');

let vmStats = parseStats(
	readfile(fixDir + 'vm_tc_filter_block40211.json'),
	readfile(fixDir + 'vm_tc_filter_block40212.json')
);
eq(vmStats['02:00:00:00:00:c1'], { ul_bytes: 34845, dl_bytes: 3511431 }, 'parseStats matches real VM shaped counters');
eq(vmStats['02:00:00:00:00:c2'], { ul_bytes: 0, dl_bytes: 0 }, 'parseStats matches real VM idle gact counters');
eq(exists(vmStats, '02:00:00:00:00:02'), false, 'parseStats ignores real VM prio 100 drop filter');

done();
