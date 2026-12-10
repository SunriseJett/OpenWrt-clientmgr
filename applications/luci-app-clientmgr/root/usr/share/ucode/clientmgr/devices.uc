'use strict';

import { normMac, parseIp4, inCidr4 } from 'clientmgr.validate';

export function parseLeases(text) {
	if (type(text) != 'string' || text == '')
		return [];
	let out = [];
	for (let raw in split(text, '\n')) {
		let line = trim(raw);
		if (line == '')
			continue;
		let parts = split(line, /\s+/);
		if (length(parts) < 4)
			continue;
		let mac = normMac(parts[1]);
		if (!mac)
			continue;
		let ip = parts[2];
		if (parseIp4(ip) == null)
			continue;
		let host = parts[3];
		if (!host || host == '*')
			host = '';
		push(out, {
			mac: mac,
			ip: ip,
			hostname: host
		});
	}
	return out;
};

function hasState(entry, name) {
	let st = entry?.state;
	if (type(st) == 'array')
		return index(st, name) >= 0;
	if (type(st) == 'string')
		return st == name;
	return false;
}

function isBridge(net) {
	if (!net)
		return false;
	let ports = net.ports ?? [];
	if (length(ports) == 0)
		return false;
	if (length(ports) == 1 && ports[0] == net.l3dev)
		return false;
	return true;
}

function isLinkLocal6(addr) {
	return match(lc(addr), /^fe[89ab][0-9a-f]:/) != null;
}

function pushUnique(arr, val) {
	if (val != null && val != '' && index(arr, val) < 0)
		push(arr, val);
}

export function merge(input) {
	let inp = input ?? {};
	let nets = inp.nets ?? [];

	let routerSet = {};
	for (let m in (inp.routerMacs ?? [])) {
		let nm = normMac(m);
		if (nm)
			routerSet[nm] = true;
	}

	let netByDev = {};
	for (let net in nets) {
		if (net?.l3dev)
			netByDev[net.l3dev] = net;
	}

	function networkForIp4(ipStr) {
		if (!ipStr)
			return null;
		for (let net in nets) {
			if (net?.cidr4 && inCidr4(ipStr, net.cidr4))
				return net.name;
		}
		return null;
	}

	let fdbOnline = {};
	for (let entry in (inp.fdb ?? [])) {
		if (!entry)
			continue;
		if (entry.state == 'permanent')
			continue;
		if (type(entry.flags) == 'array' && (index(entry.flags, 'permanent') >= 0 || index(entry.flags, 'self') >= 0))
			continue;
		let m = normMac(entry.mac);
		if (m)
			fdbOnline[m] = true;
	}

	let wifiMap = {};
	for (let k, info in (inp.wifi ?? {})) {
		let m = normMac(k);
		if (m && info)
			wifiMap[m] = info;
	}

	let leaseByMac = {};
	for (let l in (inp.leases ?? [])) {
		let m = normMac(l?.mac);
		if (m)
			leaseByMac[m] = l;
	}

	let staticByMac = {};
	for (let s in (inp.statics ?? [])) {
		let m = normMac(s?.mac);
		if (m)
			staticByMac[m] = s;
	}

	let cfgByMac = {};
	for (let c in (inp.cfg ?? [])) {
		let m = normMac(c?.mac);
		if (m)
			cfgByMac[m] = c;
	}

	let counterByMac = {};
	for (let k, c in (inp.counters ?? {})) {
		let m = normMac(k);
		if (m && c)
			counterByMac[m] = c;
	}

	let neighOnline = {};
	let neighDev = {};
	let v4ByMac = {};
	let v6ByMac = {};

	for (let entry in (inp.neigh ?? [])) {
		if (!entry)
			continue;
		let m = normMac(entry.lladdr);
		if (!m)
			continue;

		let dev = entry.dev;
		if (dev && length(nets) > 0 && !exists(netByDev, dev))
			continue;

		let isActive = hasState(entry, 'REACHABLE') || hasState(entry, 'DELAY') || hasState(entry, 'PROBE');
		let isStale = hasState(entry, 'STALE');
		let isDead = hasState(entry, 'FAILED') || hasState(entry, 'INCOMPLETE') || hasState(entry, 'NOARP');

		if (isDead && !isActive && !isStale)
			continue;

		if (isActive) {
			neighOnline[m] = true;
			if (dev)
				neighDev[m] = dev;
		} else if (isStale) {
			let net = dev ? netByDev[dev] : null;
			if ((net && !isBridge(net)) || fdbOnline[m])
				neighOnline[m] = true;
			if (dev && !neighDev[m])
				neighDev[m] = dev;
		}

		let dst = entry.dst;
		if (type(dst) != 'string' || dst == '')
			continue;

		if (parseIp4(dst) != null) {
			if (!v4ByMac[m])
				v4ByMac[m] = [];
			push(v4ByMac[m], {
				ip: dst,
				active: isActive,
				stale: isStale,
				dev: dev
			});
		} else if (index(dst, ':') >= 0 && !isLinkLocal6(dst)) {
			if (!v6ByMac[m])
				v6ByMac[m] = [];
			pushUnique(v6ByMac[m], dst);
		}
	}

	let allMacs = {};
	for (let m in keys(wifiMap))
		allMacs[m] = true;
	for (let m in keys(neighOnline))
		allMacs[m] = true;
	for (let m in keys(cfgByMac))
		allMacs[m] = true;
	for (let m in keys(staticByMac))
		allMacs[m] = true;

	let devices = [];
	for (let m in keys(allMacs)) {
		if (routerSet[m])
			continue;

		let wifiInfo = wifiMap[m];
		let lease = leaseByMac[m];
		let st = staticByMac[m];
		let cfg = cfgByMac[m];
		let ctr = counterByMac[m];
		let online = (wifiInfo != null) || (neighOnline[m] == true);

		let ip = null;
		if (online) {
			let cands = v4ByMac[m] ?? [];
			let activeIp = null;
			let anyIp = null;
			for (let cand in cands) {
				anyIp = cand.ip;
				if (cand.active)
					activeIp = cand.ip;
			}
			if (activeIp != null)
				ip = activeIp;
			else if (lease?.ip)
				ip = lease.ip;
			else if (anyIp != null)
				ip = anyIp;
			else if (st?.ip)
				ip = st.ip;
		} else {
			ip = st?.ip ?? lease?.ip ?? null;
		}

		let ip6 = v6ByMac[m] ?? [];

		let network = null;
		if (ip != null)
			network = networkForIp4(ip);
		else if (st?.ip)
			network = networkForIp4(st.ip);
		else if (neighDev[m] && netByDev[neighDev[m]])
			network = netByDev[neighDev[m]].name;

		let remark = cfg?.remark ?? '';
		let hostname = lease?.hostname ?? '';
		let staticName = st?.name ?? '';
		let name = (remark != '') ? remark : ((staticName != '') ? staticName : hostname);

		let conn = 'wired';
		let signal = null;
		if (wifiInfo) {
			let b = wifiInfo.band;
			if (b == '2.4g' || b == '5g' || b == '6g')
				conn = 'wifi-' + b;
			else
				conn = 'wifi';
			signal = wifiInfo.signal ?? null;
		}

		let staticObj = st
			? { ip: st.ip, owned: !!st.owned, shared: !!st.shared }
			: null;

		push(devices, {
			mac: m,
			name: name,
			remark: remark,
			hostname: hostname,
			ip: ip,
			ip6: ip6,
			network: network,
			conn: conn,
			signal: signal,
			online: online,
			is_router: false,
			static: staticObj,
			blocked: !!(cfg?.blocked),
			dl_mbps: cfg?.dl_mbps ?? null,
			ul_mbps: cfg?.ul_mbps ?? null,
			dl_bytes: ctr ? (ctr.dl_bytes ?? null) : null,
			ul_bytes: ctr ? (ctr.ul_bytes ?? null) : null
		});
	}

	sort(devices, (a, b) => {
		if (a.online != b.online)
			return a.online ? -1 : 1;
		let ia = a.ip ? parseIp4(a.ip) : null;
		let ib = b.ip ? parseIp4(b.ip) : null;
		if (ia != null && ib != null) {
			if (ia != ib)
				return ia < ib ? -1 : 1;
		} else if (ia != null) {
			return -1;
		} else if (ib != null) {
			return 1;
		}
		if (a.mac < b.mac)
			return -1;
		if (a.mac > b.mac)
			return 1;
		return 0;
	});

	return devices;
};
