'use strict';

import {
	normMac,
	parseIp4,
	inCidr4,
	checkRemark,
	checkMbps,
	checkStaticIp,
	sectionName
} from 'clientmgr.validate';
import * as netinfo from 'clientmgr.netinfo';
import * as devices from 'clientmgr.devices';
import * as dhcp from 'clientmgr.dhcp';
import * as wifi from 'clientmgr.wifi';
import * as apply from 'clientmgr.apply';

function parseJsonSafe(str, fallback) {
	if (type(str) != 'string' || length(trim(str)) == 0)
		return fallback;
	try {
		let v = json(str);
		return v ?? fallback;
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

function collectNeighAndFdb(sys, nets) {
	let neighRes = sys.exec(['ip', '-j', 'neigh', 'show']);
	let neigh = (neighRes && neighRes.code == 0) ? parseJsonSafe(neighRes.stdout, []) : [];
	if (type(neigh) != 'array')
		neigh = [];

	let fdb = [];
	for (let net in nets) {
		if (!net?.l3dev)
			continue;
		let ports = net.ports ?? [];
		let isBr = (length(ports) > 1 || (length(ports) == 1 && ports[0] != net.l3dev));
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

	return { neigh: neigh, fdb: fdb };
}

function ensureDeviceSection(sys, mac) {
	let sec = sectionName(mac);
	let all = sys.uciGetAll('clientmgr') ?? {};
	if (!exists(all, sec)) {
		sys.uciAdd('clientmgr', 'device', sec);
		sys.uciSet('clientmgr', sec, 'mac', mac);
	}
	return sec;
}

function runApply(sys) {
	let r = sys.exec(['/usr/sbin/clientmgr', 'apply']);
	let parsed = parseJsonSafe(r?.stdout, null);

	if (!r || r.code != 0) {
		let code = (type(parsed) == 'object' && parsed.code) ? parsed.code : 'E_APPLY_FAILED';
		let detail = (type(parsed) == 'object' && parsed.detail)
			? parsed.detail
			: substr(trim((r?.stderr ?? '') || (r?.stdout ?? '') || 'apply failed'), 0, 500);
		return {
			ok: false,
			code: code,
			detail: detail,
			warnings: (type(parsed) == 'object' && type(parsed.warnings) == 'array') ? parsed.warnings : []
		};
	}

	if (type(parsed) == 'object' && parsed.ok === false) {
		return {
			ok: false,
			code: parsed.code || 'E_APPLY_FAILED',
			detail: parsed.detail ?? '',
			warnings: type(parsed.warnings) == 'array' ? parsed.warnings : []
		};
	}

	return {
		ok: true,
		warnings: (type(parsed) == 'object' && type(parsed.warnings) == 'array') ? parsed.warnings : []
	};
}

function hasWarningCode(list, code) {
	for (let w in list) {
		let c = (type(w) == 'object') ? w.code : w;
		if (c == code)
			return true;
	}
	return false;
}

function handleStatus(sys) {
	let nets = netinfo.lanNetworks(sys);
	let offload = netinfo.offloadState(sys);
	let st = apply.loadState(sys);
	let apIfs = wifi.apIfaces(sys);

	let macfilterAllow = [];
	for (let iface in apIfs) {
		if (iface.macfilter == 'allow') {
			let label = (type(iface.ssid) == 'string' && length(iface.ssid) > 0)
				? iface.ssid
				: (iface.ifname ?? '');
			if (label != '' && index(macfilterAllow, label) < 0)
				push(macfilterAllow, label);
		}
	}

	let features;
	if (st.applied_at > 0) {
		let ifb = !!(st.features?.ifb);
		let flower = !!(st.features?.flower);
		features = {
			shaper: ifb && flower && !offload.hw,
			flower: flower,
			ifb: ifb,
			hostapd: !!(st.features?.hostapd) || length(apIfs) > 0
		};
	} else {
		features = {
			shaper: !offload.hw,
			flower: true,
			ifb: true,
			hostapd: length(apIfs) > 0
		};
	}

	let warnings = [];
	for (let w in (st.warnings ?? [])) {
		if (type(w) == 'object' && w.code) {
			if (w.code == 'W_HW_OFFLOAD_STATS' && !offload.hw)
				continue;
			push(warnings, { code: w.code, detail: w.detail ?? '' });
		}
	}
	if (offload.hw && !hasWarningCode(warnings, 'W_HW_OFFLOAD_STATS'))
		push(warnings, { code: 'W_HW_OFFLOAD_STATS', detail: '' });

	let networks = map(nets, n => ({
		name: n.name,
		cidr4: n.cidr4,
		ip4: n.ip4,
		pool: n.pool
	}));

	return {
		ok: true,
		data: {
			features: features,
			offload: offload,
			warnings: warnings,
			networks: networks,
			macfilter_allow: macfilterAllow,
			now_ms: sys.nowMs()
		}
	};
}

function handleDevices(sys) {
	let nets = netinfo.lanNetworks(sys);
	let rMacs = netinfo.routerMacs(sys, nets);
	let nf = collectNeighAndFdb(sys, nets);
	let leaseText = sys.readFile(leaseFilePath(sys));
	let leases = devices.parseLeases(leaseText ?? '');
	let apIfs = wifi.apIfaces(sys);
	let wifiClients = length(apIfs) > 0 ? wifi.clients(sys, apIfs) : {};
	let staticsList = dhcp.statics(sys);
	let cfg = apply.readCfg(sys);

	let preMerged = devices.merge({
		nets: nets,
		neigh: nf.neigh,
		fdb: nf.fdb,
		leases: leases,
		wifi: wifiClients,
		statics: staticsList,
		cfg: cfg,
		routerMacs: rMacs,
		counters: {}
	});

	let onlineMacs = [];
	for (let d in preMerged) {
		if (d.online)
			push(onlineMacs, d.mac);
	}

	apply.syncOnline(sys, onlineMacs);
	let ctrs = apply.counters(sys);

	let devList = devices.merge({
		nets: nets,
		neigh: nf.neigh,
		fdb: nf.fdb,
		leases: leases,
		wifi: wifiClients,
		statics: staticsList,
		cfg: cfg,
		routerMacs: rMacs,
		counters: ctrs
	});

	// Renew hostapd bans for blocked devices while UI is active
	if (length(apIfs) > 0) {
		for (let c in cfg) {
			if (c.blocked)
				wifi.ban(sys, apIfs, c.mac);
		}
	}

	return {
		ok: true,
		data: {
			now_ms: sys.nowMs(),
			devices: devList
		}
	};
}

function handleSetRemark(sys, args) {
	let mac = normMac(args?.mac);
	if (!mac)
		return { ok: false, code: 'E_INVALID_MAC' };

	let chk = checkRemark(args?.remark ?? '');
	if (!chk.ok)
		return { ok: false, code: chk.code };

	let sec = ensureDeviceSection(sys, mac);
	sys.uciSet('clientmgr', sec, 'remark', chk.value);
	sys.uciCommit('clientmgr');

	let ar = runApply(sys);
	if (!ar.ok)
		return { ok: false, code: ar.code, detail: ar.detail };

	return { ok: true, data: {}, warnings: ar.warnings };
}

function handleSetStatic(sys, args) {
	let mac = normMac(args?.mac);
	if (!mac)
		return { ok: false, code: 'E_INVALID_MAC' };

	let ipStr = (type(args?.ip) == 'string') ? trim(args.ip) : '';
	if (parseIp4(ipStr) == null)
		return { ok: false, code: 'E_INVALID_IP' };

	let nets = netinfo.lanNetworks(sys);
	if (length(nets) == 0)
		return { ok: false, code: 'E_DEVICE_NO_NETWORK' };

	let rMacs = netinfo.routerMacs(sys, nets);
	let nf = collectNeighAndFdb(sys, nets);
	let leaseText = sys.readFile(leaseFilePath(sys));
	let leases = devices.parseLeases(leaseText ?? '');
	let apIfs = wifi.apIfaces(sys);
	let wifiClients = length(apIfs) > 0 ? wifi.clients(sys, apIfs) : {};
	let staticsList = dhcp.statics(sys);
	let cfg = apply.readCfg(sys);

	let merged = devices.merge({
		nets: nets,
		neigh: nf.neigh,
		fdb: nf.fdb,
		leases: leases,
		wifi: wifiClients,
		statics: staticsList,
		cfg: cfg,
		routerMacs: rMacs,
		counters: {}
	});

	let devNetName = null;
	let inUse = [];
	for (let d in merged) {
		if (d.mac == mac && d.network)
			devNetName = d.network;
		if (d.online && d.ip)
			push(inUse, { mac: d.mac, ip: d.ip });
	}

	let ipNet = null;
	let devNet = null;
	for (let n in nets) {
		if (!ipNet && n.cidr4 && inCidr4(ipStr, n.cidr4))
			ipNet = n;
		if (!devNet && devNetName && n.name == devNetName)
			devNet = n;
	}

	let targetNet = ipNet ?? devNet;
	if (!targetNet)
		return { ok: false, code: 'E_DEVICE_NO_NETWORK' };

	let chk = checkStaticIp(ipStr, targetNet, {
		mac: mac,
		routerIps: map(nets, n => n.ip4),
		statics: staticsList,
		inUse: inUse
	});

	if (!chk.ok)
		return { ok: false, code: chk.code };

	if (index(chk.warnings, 'W_IP_IN_USE') >= 0 && !args?.force)
		return { ok: false, code: 'W_IP_IN_USE' };

	let remark = '';
	for (let c in cfg) {
		if (c.mac == mac) {
			remark = c.remark ?? '';
			break;
		}
	}

	let sr = dhcp.setStatic(sys, mac, ipStr, remark);
	if (!sr.ok)
		return { ok: false, code: sr.code, ...(sr.detail ? { detail: sr.detail } : {}) };

	let warnObjs = map(chk.warnings, w => ({ code: w, detail: '' }));
	return {
		ok: true,
		data: { warnings: warnObjs },
		warnings: warnObjs
	};
}

function handleClearStatic(sys, args) {
	let mac = normMac(args?.mac);
	if (!mac)
		return { ok: false, code: 'E_INVALID_MAC' };

	let r = dhcp.clearStatic(sys, mac, !!args?.delete_foreign);
	if (!r.ok) {
		let res = { ok: false, code: r.code };
		if (r.foreign)
			res.foreign = true;
		if (r.detail)
			res.detail = r.detail;
		return res;
	}

	return { ok: true, data: {} };
}

function handleSetBlock(sys, args) {
	let mac = normMac(args?.mac);
	if (!mac)
		return { ok: false, code: 'E_INVALID_MAC' };

	let blocked = !!args?.blocked;
	if (blocked) {
		let selfMac = normMac(args?.self_mac);
		if (selfMac && mac == selfMac)
			return { ok: false, code: 'E_SELF_BLOCK' };

		let nets = netinfo.lanNetworks(sys);
		let rMacs = netinfo.routerMacs(sys, nets);
		if (index(rMacs, mac) >= 0)
			return { ok: false, code: 'E_ROUTER_BLOCK' };
	}

	let sec = ensureDeviceSection(sys, mac);
	sys.uciSet('clientmgr', sec, 'blocked', blocked ? '1' : '0');
	sys.uciCommit('clientmgr');

	let ar = runApply(sys);
	if (!ar.ok)
		return { ok: false, code: ar.code, detail: ar.detail };

	let warnings = [...ar.warnings];
	if (blocked) {
		let conflicts = wifi.allowListConflicts(wifi.apIfaces(sys), mac);
		if (length(conflicts) > 0)
			push(warnings, { code: 'W_ALLOWLIST', detail: join(', ', conflicts) });
	}

	return {
		ok: true,
		data: { warnings: warnings },
		warnings: warnings
	};
}

function handleSetLimit(sys, args) {
	let mac = normMac(args?.mac);
	if (!mac)
		return { ok: false, code: 'E_INVALID_MAC' };

	let dl = checkMbps(args?.dl_mbps);
	if (!dl.ok)
		return { ok: false, code: dl.code };

	let ul = checkMbps(args?.ul_mbps);
	if (!ul.ok)
		return { ok: false, code: ul.code };

	if (dl.value != null || ul.value != null) {
		let offload = netinfo.offloadState(sys);
		if (offload.hw)
			return { ok: false, code: 'E_HW_OFFLOAD' };

		let st = apply.loadState(sys);
		if (st.applied_at > 0 && (!st.features?.ifb || !st.features?.flower))
			return { ok: false, code: 'E_NO_SHAPER' };
	}

	let sec = ensureDeviceSection(sys, mac);
	sys.uciSet('clientmgr', sec, 'dl_mbps', dl.value != null ? '' + dl.value : '');
	sys.uciSet('clientmgr', sec, 'ul_mbps', ul.value != null ? '' + ul.value : '');
	sys.uciCommit('clientmgr');

	let ar = runApply(sys);
	if (!ar.ok)
		return { ok: false, code: ar.code, detail: ar.detail };

	return {
		ok: true,
		data: { warnings: ar.warnings },
		warnings: ar.warnings
	};
}

function handleReconnect(sys, args) {
	let mac = normMac(args?.mac);
	if (!mac)
		return { ok: false, code: 'E_INVALID_MAC' };

	let apIfs = wifi.apIfaces(sys);
	let r = wifi.kick(sys, apIfs, mac);
	if (!r.ok)
		return { ok: false, code: r.code || 'E_HOSTAPD' };

	return { ok: true, data: {} };
}

function handleClearAll(sys, args) {
	let raw = sys.uciGetAll('clientmgr') ?? {};
	for (let secName, sec in raw) {
		if (type(sec) != 'object' || sec['.type'] != 'device')
			continue;
		let sname = sec['.name'] ?? secName;
		sys.uciSet('clientmgr', sname, 'blocked', '0');
		sys.uciSet('clientmgr', sname, 'dl_mbps', '');
		sys.uciSet('clientmgr', sname, 'ul_mbps', '');
	}
	sys.uciCommit('clientmgr');

	let cr = apply.clearAll(sys, !!args?.remove_static);
	return {
		ok: true,
		data: {
			removed_static: cr?.removed_static ?? 0
		}
	};
}

function handle(sys, method, args) {
	try {
		switch (method) {
		case 'status':
			return handleStatus(sys);
		case 'devices':
			return handleDevices(sys);
		case 'set_remark':
			return handleSetRemark(sys, args ?? {});
		case 'set_static':
			return handleSetStatic(sys, args ?? {});
		case 'clear_static':
			return handleClearStatic(sys, args ?? {});
		case 'set_block':
			return handleSetBlock(sys, args ?? {});
		case 'set_limit':
			return handleSetLimit(sys, args ?? {});
		case 'reconnect':
			return handleReconnect(sys, args ?? {});
		case 'clear_all':
			return handleClearAll(sys, args ?? {});
		default:
			return { ok: false, code: 'E_INTERNAL', detail: 'unknown method: ' + (method ?? '') };
		}
	} catch (e) {
		return { ok: false, code: 'E_INTERNAL', detail: '' + e };
	}
}

let _realSys = null;
function getRealSys() {
	if (!_realSys)
		_realSys = loadstring("import * as s from 'clientmgr.sys'; return s;")();
	return _realSys;
}

const methods = {
	status: {
		call: function(req) {
			return handle(getRealSys(), 'status', req.args);
		}
	},
	devices: {
		call: function(req) {
			return handle(getRealSys(), 'devices', req.args);
		}
	},
	set_remark: {
		args: { mac: 'string', remark: 'string' },
		call: function(req) {
			return handle(getRealSys(), 'set_remark', req.args);
		}
	},
	set_static: {
		args: { mac: 'string', ip: 'string', force: true },
		call: function(req) {
			return handle(getRealSys(), 'set_static', req.args);
		}
	},
	clear_static: {
		args: { mac: 'string', delete_foreign: true },
		call: function(req) {
			return handle(getRealSys(), 'clear_static', req.args);
		}
	},
	set_block: {
		args: { mac: 'string', blocked: true, self_mac: 'string' },
		call: function(req) {
			return handle(getRealSys(), 'set_block', req.args);
		}
	},
	set_limit: {
		args: { mac: 'string', dl_mbps: 'string', ul_mbps: 'string' },
		call: function(req) {
			return handle(getRealSys(), 'set_limit', req.args);
		}
	},
	reconnect: {
		args: { mac: 'string' },
		call: function(req) {
			return handle(getRealSys(), 'reconnect', req.args);
		}
	},
	clear_all: {
		args: { remove_static: true },
		call: function(req) {
			return handle(getRealSys(), 'clear_all', req.args);
		}
	}
};

if (type(global.__clientmgr_export_handle) == 'function')
	global.__clientmgr_export_handle(handle);

return { 'luci.clientmgr': methods };
