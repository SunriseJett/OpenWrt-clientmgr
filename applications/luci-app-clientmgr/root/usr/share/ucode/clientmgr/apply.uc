'use strict';

import { normMac, checkMbps } from 'clientmgr.validate';
import * as netinfo from 'clientmgr.netinfo';
import * as devices from 'clientmgr.devices';
import * as dhcp from 'clientmgr.dhcp';
import * as shaper from 'clientmgr.shaper';
import * as firewall from 'clientmgr.firewall';
import * as wifi from 'clientmgr.wifi';

export const STATE_PATH = '/tmp/clientmgr/state.json';

function isTruthyFlag(v) {
	return v == '1' || v == 1 || v === true;
}

function defaultState() {
	return {
		ports: [],
		slots: {},
		banned: [],
		features: {
			shaper: false,
			flower: false,
			ifb: false,
			hostapd: false
		},
		offload: {
			sw: false,
			hw: false
		},
		warnings: [],
		applied_at: 0
	};
}

function parseJsonSafe(str, fallback) {
	if (type(str) != 'string' || length(trim(str)) == 0)
		return fallback;
	try {
		let parsed = json(str);
		return parsed ?? fallback;
	} catch (e) {
		return fallback;
	}
}

function leaseFilePath(sys) {
	let cfg = sys.uciGetAll('dhcp') ?? {};
	for (let name, sec in cfg) {
		if (type(sec) == 'object' && sec['.type'] == 'dnsmasq' && type(sec.leasefile) == 'string' && length(sec.leasefile) > 0)
			return sec.leasefile;
	}
	return '/tmp/dhcp.leases';
}

function pushUnique(arr, val) {
	if (val != null && val != '' && index(arr, val) < 0)
		push(arr, val);
}

function ensureIfb(sys, dev) {
	let rAdd = sys.exec(['ip', 'link', 'add', dev, 'type', 'ifb']);
	if (rAdd && rAdd.code != 0) {
		let errLow = lc(rAdd.stderr ?? '');
		if (index(errLow, 'file exists') < 0)
			return false;
	}
	let rUp = sys.exec(['ip', 'link', 'set', dev, 'up']);
	return (!rUp || rUp.code == 0);
}

function isFlowerMissing(res) {
	if (!res || res.code == 0)
		return false;
	let err = lc((res.stderr ?? '') + ' ' + (res.stdout ?? ''));
	return (index(err, 'unknown filter') >= 0 ||
		index(err, 'flower') >= 0 && (index(err, 'not found') >= 0 || index(err, 'not supported') >= 0 || index(err, 'unknown') >= 0 || index(err, 'no such') >= 0));
}

function truncateErr(res) {
	let s = trim((res?.stderr ?? '') || (res?.stdout ?? ''));
	if (length(s) == 0)
		s = 'exit ' + (res?.code ?? 1);
	return substr(s, 0, 500);
}

export function readCfg(sys) {
	let raw = sys.uciGetAll('clientmgr') ?? {};
	let out = [];
	let seen = {};

	for (let secName, sec in raw) {
		if (type(sec) != 'object' || sec['.type'] != 'device')
			continue;
		let mac = normMac(sec.mac);
		if (!mac || seen[mac])
			continue;
		seen[mac] = true;

		let dl = checkMbps(sec.dl_mbps);
		let ul = checkMbps(sec.ul_mbps);
		push(out, {
			mac: mac,
			remark: type(sec.remark) == 'string' ? sec.remark : '',
			blocked: isTruthyFlag(sec.blocked),
			dl_mbps: dl.ok ? dl.value : null,
			ul_mbps: ul.ok ? ul.value : null
		});
	}

	return out;
};

export function loadState(sys) {
	let raw = sys.readFile(STATE_PATH);
	let parsed = parseJsonSafe(raw, null);
	let def = defaultState();
	if (type(parsed) != 'object')
		return def;

	return {
		ports: type(parsed.ports) == 'array' ? parsed.ports : def.ports,
		slots: type(parsed.slots) == 'object' ? parsed.slots : def.slots,
		banned: type(parsed.banned) == 'array' ? parsed.banned : def.banned,
		features: {
			shaper: !!(parsed.features?.shaper),
			flower: !!(parsed.features?.flower),
			ifb: !!(parsed.features?.ifb),
			hostapd: !!(parsed.features?.hostapd)
		},
		offload: {
			sw: !!(parsed.offload?.sw),
			hw: !!(parsed.offload?.hw)
		},
		warnings: type(parsed.warnings) == 'array' ? parsed.warnings : def.warnings,
		applied_at: type(parsed.applied_at) == 'int' ? parsed.applied_at : 0
	};
};

export function saveState(sys, state) {
	return sys.writeFile(STATE_PATH, sprintf('%J\n', state));
};

function discoverOnlineMacs(sys, nets, apIfs, cfg, routerMacList) {
	let neighRes = sys.exec(['ip', '-j', 'neigh', 'show']);
	let neigh = (neighRes && neighRes.code == 0) ? parseJsonSafe(neighRes.stdout, []) : [];
	if (type(neigh) != 'array')
		neigh = [];

	let fdb = [];
	for (let net in nets) {
		if (!net.l3dev)
			continue;
		let isBr = (length(net.ports ?? []) > 1 || (length(net.ports ?? []) == 1 && net.ports[0] != net.l3dev));
		if (!isBr)
			continue;
		let fdbRes = sys.exec(['bridge', '-j', 'fdb', 'show', 'br', net.l3dev]);
		if (fdbRes && fdbRes.code == 0) {
			let arr = parseJsonSafe(fdbRes.stdout, []);
			if (type(arr) == 'array') {
				for (let item in arr)
					push(fdb, item);
			}
		}
	}

	let leaseText = sys.readFile(leaseFilePath(sys));
	let leases = devices.parseLeases(leaseText ?? '');
	let wifiClients = length(apIfs) > 0 ? wifi.clients(sys, apIfs) : {};

	let merged = devices.merge({
		nets: nets,
		neigh: neigh,
		fdb: fdb,
		leases: leases,
		wifi: wifiClients,
		statics: [],
		cfg: cfg,
		routerMacs: routerMacList,
		counters: {}
	});

	let out = [];
	for (let d in merged) {
		if (d.online)
			pushUnique(out, d.mac);
	}
	return out;
}

export function applyAll(sys) {
	let prevState = loadState(sys);
	let cfg = readCfg(sys);
	let nets = netinfo.lanNetworks(sys);
	let offload = netinfo.offloadState(sys);
	let rMacs = netinfo.routerMacs(sys, nets);
	let warnings = [];
	let errors = [];

	let cfgByMac = {};
	let blockedMacs = [];
	for (let c in cfg) {
		cfgByMac[c.mac] = c;
		if (c.blocked)
			pushUnique(blockedMacs, c.mac);
	}

	// Collect all unique candidate LAN ports
	let allPorts = [];
	for (let net in nets) {
		for (let p in (net.ports ?? []))
			pushUnique(allPorts, p);
	}

	// Probe tc and inspect existing qdiscs (Review Focus #1)
	let qRes = sys.exec(['tc', '-j', 'qdisc', 'show']);
	let tcOk = (!qRes || qRes.code == 0);
	let qdiscText = (tcOk && qRes) ? (qRes.stdout ?? '') : '[]';

	let pu = shaper.portsUsable(qdiscText, allPorts);
	let usablePorts = pu.usable;
	let busyPorts = pu.busy;
	let currentlyAttached = shaper.ourPorts(qdiscText);

	for (let bp in busyPorts)
		push(warnings, { code: 'W_PORT_BUSY', detail: bp });

	// Probe Wi-Fi APs
	let apIfs = wifi.apIfaces(sys);
	let hasHostapd = length(apIfs) > 0;

	// Probe/create IFB devices
	let ifbOk = false;
	if (tcOk) {
		let ulOk = ensureIfb(sys, shaper.IFB_UL);
		let dlOk = ensureIfb(sys, shaper.IFB_DL);
		ifbOk = ulOk && dlOk;
	}

	let features = {
		shaper: tcOk && ifbOk,
		flower: tcOk,
		ifb: tcOk && ifbOk,
		hostapd: hasHostapd
	};

	if (offload.hw)
		push(warnings, { code: 'W_HW_OFFLOAD_STATS', detail: '' });

	// Build list of MACs that need tc slots: online ∪ (blocked or limited in cfg)
	let onlineMacs = discoverOnlineMacs(sys, nets, apIfs, cfg, rMacs);
	let neededMacs = [...onlineMacs];
	let routerSet = {};
	for (let rm in rMacs)
		routerSet[rm] = true;

	for (let c in cfg) {
		if (routerSet[c.mac])
			continue;
		if (c.blocked || c.dl_mbps != null || c.ul_mbps != null)
			pushUnique(neededMacs, c.mac);
	}

	let slots = shaper.assignSlots(prevState.slots, neededMacs);

	// Clean up stale ports from prevState that are no longer usable, ONLY if they still have our clsact (never touch busy/foreign ports)
	let staleOurPorts = [];
	for (let p in (prevState.ports ?? [])) {
		if (index(usablePorts, p) < 0 && index(busyPorts, p) < 0 && index(currentlyAttached, p) >= 0)
			pushUnique(staleOurPorts, p);
	}

	// Build tc batch
	let shaping = features.ifb && features.flower && !offload.hw;
	let tcDevices = [];
	let addedMac = {};
	for (let mac, slot in slots) {
		addedMac[mac] = true;
		let c = cfgByMac[mac];
		push(tcDevices, {
			mac: mac,
			slot: slot,
			blocked: !!(c?.blocked),
			dl_mbps: c?.dl_mbps ?? null,
			ul_mbps: c?.ul_mbps ?? null
		});
	}
	// Ensure blocked MACs without slots (e.g. >4000 cap) still get prio 100 drop
	for (let mac in blockedMacs) {
		if (!addedMac[mac]) {
			push(tcDevices, {
				mac: mac,
				slot: null,
				blocked: true,
				dl_mbps: null,
				ul_mbps: null
			});
		}
	}

	if (tcOk) {
		let cidrs = netinfo.localCidrs(nets);
		let tcLines = [];
		for (let sp in staleOurPorts)
			push(tcLines, sprintf('qdisc del dev %s clsact', sp));

		// Linux sch_htb does not support qdisc replace/change in-place when root htb already exists;
		// delete existing root htb on our IFBs first so repeated applies always succeed cleanly.
		let qdiscs = parseJsonSafe(qdiscText, []);
		if (type(qdiscs) == 'array') {
			let delIfb = {};
			for (let q in qdiscs) {
				if (type(q) != 'object' || !q.root || q.kind != 'htb')
					continue;
				if ((q.dev == shaper.IFB_UL || q.dev == shaper.IFB_DL) && !delIfb[q.dev]) {
					delIfb[q.dev] = true;
					push(tcLines, sprintf('qdisc del dev %s root', q.dev));
				}
			}
		}

		let mainLines = shaper.buildAll({
			ports: usablePorts,
			attached: currentlyAttached,
			cidrs: cidrs,
			devices: tcDevices,
			shaping: shaping
		});
		for (let l in mainLines)
			push(tcLines, l);

		if (length(tcLines) > 0) {
			let tcRes = sys.exec(['tc', '-force', '-batch', '-'], join('\n', tcLines) + '\n');
			if (tcRes && tcRes.code != 0) {
				if (isFlowerMissing(tcRes)) {
					// Fallback: flower unavailable -> disable flower & shaper, keep nft + Wi-Fi block
					features.flower = false;
					features.shaper = false;
					if (length(usablePorts) > 0) {
						let cleanLines = shaper.teardown(usablePorts);
						sys.exec(['tc', '-force', '-batch', '-'], join('\n', cleanLines) + '\n');
					}
				} else {
					push(errors, 'tc: ' + truncateErr(tcRes));
				}
			}
		}
	} else {
		push(errors, 'tc: ' + truncateErr(qRes));
	}

	// Execute nft fallback table (always runs even if tc failed — Review Focus #5)
	let nftScript = firewall.ruleset(blockedMacs);
	let nftRes = sys.exec(['nft', '-f', '-'], nftScript);
	if (nftRes && nftRes.code != 0)
		push(errors, 'nft: ' + truncateErr(nftRes));

	// Execute Wi-Fi ban / unban
	if (length(apIfs) > 0) {
		for (let mac in blockedMacs)
			wifi.ban(sys, apIfs, mac);
		for (let prevMac in (prevState.banned ?? [])) {
			if (index(blockedMacs, prevMac) < 0)
				wifi.unban(sys, apIfs, prevMac);
		}
	}

	let state = {
		ports: features.flower ? usablePorts : [],
		slots: features.flower ? slots : {},
		banned: blockedMacs,
		features: features,
		offload: offload,
		warnings: warnings,
		applied_at: sys.nowMs()
	};
	saveState(sys, state);

	if (length(errors) > 0) {
		return {
			ok: false,
			code: 'E_APPLY_FAILED',
			detail: join('; ', errors),
			warnings: warnings,
			state: state
		};
	}

	return {
		ok: true,
		warnings: warnings,
		state: state
	};
};

export function syncOnline(sys, onlineMacs) {
	let state = loadState(sys);
	if (!state.features.flower || length(state.ports) == 0)
		return state;

	let newMacs = [];
	for (let raw in (type(onlineMacs) == 'array' ? onlineMacs : [])) {
		let m = normMac(raw);
		if (m && !exists(state.slots, m) && index(newMacs, m) < 0)
			push(newMacs, m);
	}

	if (length(newMacs) == 0)
		return state;

	let allMacs = [...keys(state.slots), ...newMacs];
	let nextSlots = shaper.assignSlots(state.slots, allMacs);

	let toAdd = [];
	for (let m in newMacs) {
		if (exists(nextSlots, m))
			push(toAdd, { mac: m, slot: nextSlots[m] });
	}

	if (length(toAdd) > 0) {
		let lines = shaper.buildSync(toAdd);
		if (length(lines) > 0) {
			let res = sys.exec(['tc', '-force', '-batch', '-'], join('\n', lines) + '\n');
			if (!res || res.code == 0) {
				state.slots = nextSlots;
				saveState(sys, state);
			}
		}
	}

	return state;
};

export function counters(sys) {
	let ulRes = sys.exec(['tc', '-s', '-j', 'filter', 'show', 'block', '' + shaper.BLOCK_UL]);
	let dlRes = sys.exec(['tc', '-s', '-j', 'filter', 'show', 'block', '' + shaper.BLOCK_DL]);
	let ulJson = (ulRes && ulRes.code == 0) ? (ulRes.stdout ?? '[]') : '[]';
	let dlJson = (dlRes && dlRes.code == 0) ? (dlRes.stdout ?? '[]') : '[]';
	return shaper.parseStats(ulJson, dlJson);
};

export function clearAll(sys, removeStatic) {
	let state = loadState(sys);

	let qRes = sys.exec(['tc', '-j', 'qdisc', 'show']);
	let qdiscText = (!qRes || qRes.code == 0) ? (qRes?.stdout ?? '') : '[]';

	let ourAttached = shaper.ourPorts(qdiscText);
	let pu = shaper.portsUsable(qdiscText, state.ports ?? []);

	// Never delete clsact on a port that now holds a foreign qdisc (Review Focus #1)
	let portsToClean = [];
	for (let p in pu.usable)
		pushUnique(portsToClean, p);
	for (let p in ourAttached)
		pushUnique(portsToClean, p);

	let tdLines = shaper.teardown(portsToClean);
	if (length(tdLines) > 0)
		sys.exec(['tc', '-force', '-batch', '-'], join('\n', tdLines) + '\n');

	sys.exec(['ip', 'link', 'del', shaper.IFB_UL]);
	sys.exec(['ip', 'link', 'del', shaper.IFB_DL]);

	sys.exec(['nft', '-f', '-'], firewall.teardown());

	let apIfs = wifi.apIfaces(sys);
	if (length(apIfs) > 0) {
		for (let mac in (state.banned ?? []))
			wifi.unban(sys, apIfs, mac);
	}

	if (type(sys.removeFile) == 'function')
		sys.removeFile(STATE_PATH);
	else
		sys.exec(['rm', '-f', STATE_PATH]);

	let removedStatic = 0;
	if (removeStatic)
		removedStatic = dhcp.removeOwned(sys);

	return {
		ok: true,
		removed_static: removedStatic
	};
};

export default {
	STATE_PATH,
	readCfg,
	loadState,
	saveState,
	applyAll,
	syncOnline,
	counters,
	clearAll
};
