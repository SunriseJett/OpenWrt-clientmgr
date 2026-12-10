'use strict';

export const BLOCK_UL = 40211;
export const BLOCK_DL = 40212;
export const IFB_UL = 'cm-ifb-ul';
export const IFB_DL = 'cm-ifb-dl';

const MAX_SLOTS = 4000;
const MCAST_MAC = '01:00:00:00:00:00/01:00:00:00:00:00';

function safeMac(s) {
	if (type(s) != 'string')
		return null;
	let m = lc(trim(s));
	if (!match(m, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/))
		return null;
	return m;
}

function safePort(s) {
	if (type(s) != 'string' || length(s) == 0 || length(s) > 32)
		return null;
	if (!match(s, /^[A-Za-z0-9_.:-]+$/))
		return null;
	return s;
}

function safeCidr4(s) {
	if (type(s) != 'string')
		return null;
	if (!match(s, /^[0-9]{1,3}(\.[0-9]{1,3}){3}\/[0-9]{1,2}$/))
		return null;
	return s;
}

function safeCidr6(s) {
	if (type(s) != 'string')
		return null;
	if (!match(s, /^[0-9a-fA-F:.]+\/[0-9]{1,3}$/))
		return null;
	return s;
}

function toKbit(mbps) {
	if (mbps == null || mbps === '')
		return null;
	let n = null;
	let t = type(mbps);
	if (t == 'int' || t == 'double') {
		n = mbps;
	} else if (t == 'string') {
		let s = trim(mbps);
		if (!match(s, /^[0-9]+(\.[0-9]+)?$/))
			return null;
		n = +s;
	} else {
		return null;
	}
	if (n == null || n <= 0)
		return null;
	let kbit = int(n * 1000.0 + 0.5);
	return kbit > 0 ? kbit : 1;
}

function parseJsonArray(v) {
	if (type(v) == 'array')
		return v;
	if (type(v) == 'string') {
		let s = trim(v);
		if (length(s) == 0)
			return [];
		try {
			let parsed = json(s);
			return type(parsed) == 'array' ? parsed : [];
		} catch (e) {
			return [];
		}
	}
	return [];
}

function isOurClsact(q) {
	if (type(q) != 'object' || q.kind != 'clsact')
		return false;
	let ib = q.ingress_block ?? q.options?.ingress_block;
	let eb = q.egress_block ?? q.options?.egress_block;
	if (ib == null || eb == null)
		return false;
	return int(ib) == BLOCK_UL && int(eb) == BLOCK_DL;
}

export function assignSlots(prev, macs) {
	let prevMap = type(prev) == 'object' ? prev : {};
	let uniqMacs = [];
	let seen = {};
	for (let m in (type(macs) == 'array' ? macs : [])) {
		if (type(m) != 'string' || length(m) == 0)
			continue;
		if (seen[m])
			continue;
		seen[m] = true;
		push(uniqMacs, m);
	}

	let out = {};
	let used = {};

	// Keep existing valid slot assignments first
	for (let m in uniqMacs) {
		if (!exists(prevMap, m))
			continue;
		let s = int(prevMap[m]);
		if (s >= 1 && s <= MAX_SLOTS && !used[s]) {
			out[m] = s;
			used[s] = true;
		}
	}

	// Assign lowest unused slot to new MACs up to MAX_SLOTS
	let nextSlot = 1;
	for (let m in uniqMacs) {
		if (exists(out, m))
			continue;
		while (nextSlot <= MAX_SLOTS && used[nextSlot])
			nextSlot++;
		if (nextSlot > MAX_SLOTS)
			break;
		out[m] = nextSlot;
		used[nextSlot] = true;
		nextSlot++;
	}

	return out;
};

export function portsUsable(qdiscJson, ports) {
	let qdiscs = parseJsonArray(qdiscJson);
	let busyMap = {};

	for (let q in qdiscs) {
		if (type(q) != 'object' || type(q.dev) != 'string')
			continue;
		if (q.kind == 'ingress') {
			busyMap[q.dev] = true;
		} else if (q.kind == 'clsact' && !isOurClsact(q)) {
			busyMap[q.dev] = true;
		}
	}

	let usable = [];
	let busy = [];
	let seen = {};
	for (let p in (type(ports) == 'array' ? ports : [])) {
		if (type(p) != 'string' || length(p) == 0 || seen[p])
			continue;
		seen[p] = true;
		if (busyMap[p])
			push(busy, p);
		else
			push(usable, p);
	}

	return { usable, busy };
};

export function ourPorts(qdiscJson) {
	let qdiscs = parseJsonArray(qdiscJson);
	let out = [];
	let seen = {};
	for (let q in qdiscs) {
		if (type(q) != 'object' || type(q.dev) != 'string')
			continue;
		if (isOurClsact(q) && !seen[q.dev]) {
			seen[q.dev] = true;
			push(out, q.dev);
		}
	}
	return out;
};

export function buildAll(input) {
	let cfg = type(input) == 'object' ? input : {};
	let rawPorts = type(cfg.ports) == 'array' ? cfg.ports : [];
	let rawAttached = type(cfg.attached) == 'array' ? cfg.attached : [];
	let cidrs = type(cfg.cidrs) == 'object' ? cfg.cidrs : {};
	let devices = type(cfg.devices) == 'array' ? cfg.devices : [];
	let shaping = !!cfg.shaping;

	let attachedSet = {};
	for (let p in rawAttached) {
		let sp = safePort(p);
		if (sp)
			attachedSet[sp] = true;
	}

	let ports = [];
	let seenPort = {};
	for (let p in rawPorts) {
		let sp = safePort(p);
		if (sp && !seenPort[sp]) {
			seenPort[sp] = true;
			push(ports, sp);
		}
	}

	if (length(ports) == 0 && length(keys(attachedSet)) == 0)
		return [];

	let lines = [];

	// Attach clsact with shared blocks to usable ports not already attached
	// Note (dev-notes.md §2.2): ingress_block/egress_block MUST precede clsact on iproute2-6.18
	for (let p in ports) {
		if (!attachedSet[p])
			push(lines, sprintf('qdisc replace dev %s ingress_block %d egress_block %d clsact', p, BLOCK_UL, BLOCK_DL));
	}

	// Clear both blocks before rebuilding filters
	push(lines, sprintf('filter del block %d', BLOCK_UL));
	push(lines, sprintf('filter del block %d', BLOCK_DL));

	// prio 100: drop blocked devices at L2 (both directions)
	let seenBlocked = {};
	for (let d in devices) {
		if (type(d) != 'object' || !d.blocked)
			continue;
		let mac = safeMac(d.mac);
		if (!mac || seenBlocked[mac])
			continue;
		seenBlocked[mac] = true;
		push(lines, sprintf('filter add block %d protocol all prio 100 flower src_mac %s action drop', BLOCK_UL, mac));
		push(lines, sprintf('filter add block %d protocol all prio 100 flower dst_mac %s action drop', BLOCK_DL, mac));
	}

	// prio 200/201/202: bypass LAN-to-LAN / router / multicast / broadcast traffic
	// Note (dev-notes.md §2.3): Linux 6.12 cls_flower forbids mixing protocols at the same prio
	let seenV4 = {};
	for (let c in (type(cidrs.v4) == 'array' ? cidrs.v4 : [])) {
		let sc = safeCidr4(c);
		if (!sc || seenV4[sc])
			continue;
		seenV4[sc] = true;
		push(lines, sprintf('filter add block %d protocol ip prio 200 flower dst_ip %s action ok', BLOCK_UL, sc));
		push(lines, sprintf('filter add block %d protocol ip prio 200 flower src_ip %s action ok', BLOCK_DL, sc));
	}

	let seenV6 = {};
	for (let c in (type(cidrs.v6) == 'array' ? cidrs.v6 : [])) {
		let sc = safeCidr6(c);
		if (!sc || seenV6[sc])
			continue;
		seenV6[sc] = true;
		push(lines, sprintf('filter add block %d protocol ipv6 prio 201 flower dst_ip %s action ok', BLOCK_UL, sc));
		push(lines, sprintf('filter add block %d protocol ipv6 prio 201 flower src_ip %s action ok', BLOCK_DL, sc));
	}

	push(lines, sprintf('filter add block %d protocol all prio 202 flower dst_mac %s action ok', BLOCK_UL, MCAST_MAC));
	push(lines, sprintf('filter add block %d protocol all prio 202 flower dst_mac %s action ok', BLOCK_DL, MCAST_MAC));

	// prio 300: per-device counting or shaping
	let ulLimited = [];
	let dlLimited = [];
	for (let d in devices) {
		if (type(d) != 'object' || d.slot == null)
			continue;
		let mac = safeMac(d.mac);
		let slot = int(d.slot);
		if (!mac || slot < 1 || slot > MAX_SLOTS)
			continue;

		let minor = sprintf('%x', 0x100 + slot);
		let ulKbit = toKbit(d.ul_mbps);
		let dlKbit = toKbit(d.dl_mbps);

		if (shaping && ulKbit != null) {
			push(lines, sprintf('filter add block %d protocol all prio 300 handle %d flower src_mac %s action skbedit priority 1:%s pipe action mirred egress redirect dev %s',
				BLOCK_UL, slot, mac, minor, IFB_UL));
			push(ulLimited, { minor, kbit: ulKbit });
		} else {
			push(lines, sprintf('filter add block %d protocol all prio 300 handle %d flower src_mac %s action gact ok',
				BLOCK_UL, slot, mac));
		}

		if (shaping && dlKbit != null) {
			push(lines, sprintf('filter add block %d protocol all prio 300 handle %d flower dst_mac %s action skbedit priority 1:%s pipe action mirred egress redirect dev %s',
				BLOCK_DL, slot, mac, minor, IFB_DL));
			push(dlLimited, { minor, kbit: dlKbit });
		} else {
			push(lines, sprintf('filter add block %d protocol all prio 300 handle %d flower dst_mac %s action gact ok',
				BLOCK_DL, slot, mac));
		}
	}

	// HTB trees on IFB devices when shaping is enabled and at least one device is limited
	if (shaping && (length(ulLimited) > 0 || length(dlLimited) > 0)) {
		push(lines, sprintf('qdisc replace dev %s root handle 1: htb default fff0', IFB_UL));
		push(lines, sprintf('class replace dev %s parent 1: classid 1:fff0 htb rate 10gbit', IFB_UL));
		for (let item in ulLimited) {
			push(lines, sprintf('class replace dev %s parent 1: classid 1:%s htb rate %dkbit ceil %dkbit',
				IFB_UL, item.minor, item.kbit, item.kbit));
			push(lines, sprintf('qdisc replace dev %s parent 1:%s handle %s: fq_codel',
				IFB_UL, item.minor, item.minor));
		}

		push(lines, sprintf('qdisc replace dev %s root handle 1: htb default fff0', IFB_DL));
		push(lines, sprintf('class replace dev %s parent 1: classid 1:fff0 htb rate 10gbit', IFB_DL));
		for (let item in dlLimited) {
			push(lines, sprintf('class replace dev %s parent 1: classid 1:%s htb rate %dkbit ceil %dkbit',
				IFB_DL, item.minor, item.kbit, item.kbit));
			push(lines, sprintf('qdisc replace dev %s parent 1:%s handle %s: fq_codel',
				IFB_DL, item.minor, item.minor));
		}
	}

	return lines;
};

export function buildSync(devices) {
	let lines = [];
	for (let d in (type(devices) == 'array' ? devices : [])) {
		if (type(d) != 'object' || d.slot == null)
			continue;
		let mac = safeMac(d.mac);
		let slot = int(d.slot);
		if (!mac || slot < 1 || slot > MAX_SLOTS)
			continue;
		push(lines, sprintf('filter add block %d protocol all prio 300 handle %d flower src_mac %s action gact ok',
			BLOCK_UL, slot, mac));
		push(lines, sprintf('filter add block %d protocol all prio 300 handle %d flower dst_mac %s action gact ok',
			BLOCK_DL, slot, mac));
	}
	return lines;
};

export function teardown(ports) {
	let lines = [];
	let seen = {};
	for (let p in (type(ports) == 'array' ? ports : [])) {
		let sp = safePort(p);
		if (sp && !seen[sp]) {
			seen[sp] = true;
			push(lines, sprintf('qdisc del dev %s clsact', sp));
		}
	}
	push(lines, sprintf('qdisc del dev %s root', IFB_UL));
	push(lines, sprintf('qdisc del dev %s root', IFB_DL));
	return lines;
};

function accumulateStats(out, entries, keyName, fieldName) {
	for (let f in entries) {
		if (type(f) != 'object' || f.kind != 'flower')
			continue;
		let prio = f.pref ?? f.prio;
		if (prio == null || int(prio) != 300)
			continue;
		let opts = f.options;
		if (type(opts) != 'object')
			continue;
		let keysObj = opts.keys;
		if (type(keysObj) != 'object')
			continue;
		let mac = safeMac(keysObj[keyName]);
		if (!mac)
			continue;
		let actions = opts.actions;
		let bytes = 0;
		if (type(actions) == 'array' && length(actions) > 0) {
			let first = actions[0];
			if (type(first) == 'object' && type(first.stats) == 'object' && first.stats.bytes != null)
				bytes = int(first.stats.bytes);
		}
		if (!exists(out, mac))
			out[mac] = { ul_bytes: 0, dl_bytes: 0 };
		out[mac][fieldName] += bytes;
	}
}

export function parseStats(jsonUl, jsonDl) {
	let out = {};
	accumulateStats(out, parseJsonArray(jsonUl), 'src_mac', 'ul_bytes');
	accumulateStats(out, parseJsonArray(jsonDl), 'dst_mac', 'dl_bytes');
	return out;
};

export default {
	BLOCK_UL,
	BLOCK_DL,
	IFB_UL,
	IFB_DL,
	assignSlots,
	portsUsable,
	ourPorts,
	buildAll,
	buildSync,
	teardown,
	parseStats
};
