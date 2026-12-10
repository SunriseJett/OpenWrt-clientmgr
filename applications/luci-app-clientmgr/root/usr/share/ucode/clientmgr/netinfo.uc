'use strict';

import { normMac, cidr4 } from 'clientmgr.validate';

function isTruthyFlag(v) {
	return v == '1' || v == 1 || v == true;
}

function parseIntOr(v, fallback) {
	if (type(v) == 'int')
		return v;
	if (type(v) == 'string' && match(trim(v), /^[0-9]+$/))
		return int(trim(v));
	return fallback;
}

function parseIp6Groups(addr) {
	if (type(addr) != 'string')
		return null;
	let s = lc(trim(addr));
	let halves = split(s, '::');
	if (length(halves) > 2)
		return null;

	let left = (halves[0] == '') ? [] : split(halves[0], ':');
	let right = (length(halves) == 2 && halves[1] != '') ? split(halves[1], ':') : [];

	let groups = [];
	if (length(halves) == 1) {
		if (length(left) != 8)
			return null;
		for (let p in left) {
			if (!match(p, /^[0-9a-f]{1,4}$/))
				return null;
			push(groups, hex(p));
		}
		return groups;
	}

	let missing = 8 - length(left) - length(right);
	if (missing < 0)
		return null;

	for (let p in left) {
		if (!match(p, /^[0-9a-f]{1,4}$/))
			return null;
		push(groups, hex(p));
	}
	for (let i = 0; i < missing; i++)
		push(groups, 0);
	for (let p in right) {
		if (!match(p, /^[0-9a-f]{1,4}$/))
			return null;
		push(groups, hex(p));
	}
	return groups;
}

function formatIp6Groups(groups) {
	let bestStart = -1, bestLen = 0;
	let curStart = -1, curLen = 0;
	for (let i = 0; i < 8; i++) {
		if (groups[i] == 0) {
			if (curStart < 0)
				curStart = i;
			curLen++;
			if (curLen > bestLen) {
				bestStart = curStart;
				bestLen = curLen;
			}
		} else {
			curStart = -1;
			curLen = 0;
		}
	}

	if (bestLen < 2)
		return join(':', map(groups, g => sprintf('%x', g)));

	let pre = [];
	for (let i = 0; i < bestStart; i++)
		push(pre, sprintf('%x', groups[i]));
	let post = [];
	for (let i = bestStart + bestLen; i < 8; i++)
		push(post, sprintf('%x', groups[i]));

	return join(':', pre) + '::' + join(':', post);
}

function cidr6Norm(addr, prefix) {
	let groups = parseIp6Groups(addr);
	if (!groups)
		return null;
	let pref = parseIntOr(prefix, -1);
	if (pref < 0 || pref > 128)
		return null;
	// Skip link-local fe80::/10 (added explicitly by localCidrs)
	if ((groups[0] & 0xffc0) == 0xfe80)
		return null;

	let masked = [];
	for (let i = 0; i < 8; i++) {
		let bits = pref - i * 16;
		if (bits <= 0)
			push(masked, 0);
		else if (bits < 16)
			push(masked, groups[i] & ((0xffff << (16 - bits)) & 0xffff));
		else
			push(masked, groups[i]);
	}
	return formatIp6Groups(masked) + '/' + pref;
}

function pushUnique(arr, val) {
	if (val != null && val != '' && index(arr, val) < 0)
		push(arr, val);
}

export function lanNetworks(sys) {
	let dhcpCfg = sys.uciGetAll('dhcp') ?? {};
	let dump = sys.ubus('network.interface', 'dump', {});
	let ifaces = dump?.res?.interface ?? [];

	let ifaceMap = {};
	for (let iface in ifaces) {
		if (iface?.interface)
			ifaceMap[iface.interface] = iface;
	}

	let seen = {};
	let nets = [];

	for (let secName, sec in dhcpCfg) {
		if (type(sec) != 'object' || sec['.type'] != 'dhcp')
			continue;
		if (isTruthyFlag(sec.ignore))
			continue;
		if (sec.dhcpv4 == 'disabled')
			continue;

		let name = sec.interface ?? sec['.name'] ?? secName;
		if (!name || seen[name])
			continue;

		let iface = ifaceMap[name];
		if (!iface || iface.up === false)
			continue;

		let v4List = iface['ipv4-address'];
		if (type(v4List) != 'array' || length(v4List) == 0)
			continue;

		let l3dev = iface.l3_device ?? iface.device;
		if (!l3dev)
			continue;

		let v4 = v4List[0];
		let ip4 = v4?.address;
		let prefix4 = parseIntOr(v4?.mask, null);
		let c4 = cidr4(ip4, prefix4);
		if (!c4)
			continue;

		let brif = sys.listDir('/sys/class/net/' + l3dev + '/brif');
		let ports = (type(brif) == 'array' && length(brif) > 0)
			? sort([...brif])
			: [l3dev];

		let ip6 = [];
		let cidr6 = [];

		for (let pa in (iface['ipv6-prefix-assignment'] ?? [])) {
			if (pa?.address != null && pa?.mask != null)
				pushUnique(cidr6, cidr6Norm(pa.address, pa.mask));
			let loc = pa?.['local-address']?.address;
			if (loc)
				pushUnique(ip6, loc);
		}
		for (let p6 in (iface['ipv6-prefix'] ?? [])) {
			if (p6?.address != null && p6?.mask != null)
				pushUnique(cidr6, cidr6Norm(p6.address, p6.mask));
		}
		for (let a6 in (iface['ipv6-address'] ?? [])) {
			if (a6?.address) {
				pushUnique(ip6, a6.address);
				if (a6.mask != null)
					pushUnique(cidr6, cidr6Norm(a6.address, a6.mask));
			}
		}

		let pool = {
			start: parseIntOr(sec.start, 100),
			limit: parseIntOr(sec.limit, 150)
		};

		seen[name] = true;
		push(nets, {
			name: name,
			l3dev: l3dev,
			ports: ports,
			ip4: ip4,
			prefix4: c4.prefix,
			cidr4: c4.str,
			ip6: ip6,
			cidr6: cidr6,
			pool: pool
		});
	}

	return nets;
};

export function routerMacs(sys, nets) {
	let macs = [];
	let seenDev = {};

	for (let net in (nets ?? [])) {
		let devs = [net.l3dev, ...(net.ports ?? [])];
		for (let dev in devs) {
			if (!dev || seenDev[dev])
				continue;
			seenDev[dev] = true;
			let raw = sys.readFile('/sys/class/net/' + dev + '/address');
			let m = normMac(raw);
			if (m)
				pushUnique(macs, m);
		}
	}

	return macs;
};

export function offloadState(sys) {
	let fw = sys.uciGetAll('firewall') ?? {};
	let sw = false;
	let hw = false;

	for (let secName, sec in fw) {
		if (type(sec) == 'object' && sec['.type'] == 'defaults') {
			sw = isTruthyFlag(sec.flow_offloading);
			hw = isTruthyFlag(sec.flow_offloading_hw);
			break;
		}
	}

	return { sw: sw, hw: hw };
};

export function localCidrs(nets) {
	let v4 = [];
	let v6 = [];

	for (let net in (nets ?? [])) {
		pushUnique(v4, net.cidr4);
		for (let c in (net.cidr6 ?? []))
			pushUnique(v6, c);
	}
	pushUnique(v6, 'fe80::/10');

	return { v4: v4, v6: v6 };
};
