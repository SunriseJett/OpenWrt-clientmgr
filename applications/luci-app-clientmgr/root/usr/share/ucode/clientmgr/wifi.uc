'use strict';

export const BAN_MS = 2000000000;

function cleanMac(s) {
	if (type(s) != 'string')
		return null;
	let m = lc(trim(s));
	let h = null;
	if (match(m, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/)) {
		h = replace(m, /:/g, '');
	} else if (match(m, /^[0-9a-f]{2}(-[0-9a-f]{2}){5}$/)) {
		h = replace(m, /-/g, '');
	} else if (match(m, /^[0-9a-f]{4}(\.[0-9a-f]{4}){2}$/)) {
		h = replace(m, /\./g, '');
	} else {
		return null;
	}
	if (h == '000000000000')
		return null;
	if ((hex(substr(h, 0, 2)) & 1) != 0)
		return null;
	return sprintf('%s:%s:%s:%s:%s:%s',
		substr(h, 0, 2), substr(h, 2, 2), substr(h, 4, 2),
		substr(h, 6, 2), substr(h, 8, 2), substr(h, 10, 2));
}

function freqToBand(freq) {
	if (freq == null)
		return null;
	let f = int(freq);
	if (f <= 0)
		return null;
	if (f < 3000)
		return '2.4g';
	if (f < 5950)
		return '5g';
	return '6g';
}

function normUciBand(b) {
	if (type(b) != 'string')
		return null;
	let l = lc(trim(b));
	if (l == '2g' || l == '2.4g')
		return '2.4g';
	if (l == '5g')
		return '5g';
	if (l == '6g')
		return '6g';
	return null;
}

function parseMacList(val) {
	let items = [];
	if (type(val) == 'array') {
		items = val;
	} else if (type(val) == 'string') {
		items = split(trim(val), /\s+/);
	}
	let out = [];
	let seen = {};
	for (let item in items) {
		let m = cleanMac(item);
		if (m && !seen[m]) {
			seen[m] = true;
			push(out, m);
		}
	}
	return out;
}

function phyFromIfname(ifname) {
	let m = match(ifname, /^(phy[0-9]+)/);
	return m ? m[1] : null;
}

function deviceMatchesPhyOrBand(devName, phy, band, devices) {
	if (type(devName) != 'string' || length(devName) == 0)
		return false;
	if (phy && devName == phy)
		return true;
	if (phy) {
		let pm = match(phy, /^phy([0-9]+)$/);
		let rm = match(devName, /^radio([0-9]+)$/);
		if (pm && rm && pm[1] == rm[1])
			return true;
	}
	let devSec = devices[devName];
	if (band && type(devSec) == 'object') {
		let devBand = normUciBand(devSec.band);
		if (devBand && devBand == band)
			return true;
	}
	return false;
}

function matchWirelessSection(ifname, ssid, phy, band, wifiIfaces, wifiDevices) {
	// 1. Exact ifname match
	for (let sec in wifiIfaces) {
		if (sec.ifname && sec.ifname == ifname)
			return sec;
	}

	// 2. device + ssid match
	if (ssid != null && length(ssid) > 0) {
		for (let sec in wifiIfaces) {
			if (sec.ssid == ssid && deviceMatchesPhyOrBand(sec.device, phy, band, wifiDevices))
				return sec;
		}

		// 3. Unique ssid fallback when device metadata doesn't link directly
		let ssidMatches = [];
		for (let sec in wifiIfaces) {
			if (sec.ssid == ssid)
				push(ssidMatches, sec);
		}
		if (length(ssidMatches) == 1)
			return ssidMatches[0];
	}

	return null;
}

export function apIfaces(sys) {
	let objs = sys.ubusList('hostapd.*');
	if (type(objs) != 'array' || length(objs) == 0)
		return [];

	let wireless = sys.uciGetAll('wireless');
	let wifiDevices = {};
	let wifiIfaces = [];
	if (type(wireless) == 'object') {
		for (let name, sec in wireless) {
			if (type(sec) != 'object')
				continue;
			if (sec['.type'] == 'wifi-device') {
				wifiDevices[name] = sec;
			} else if (sec['.type'] == 'wifi-iface') {
				if (sec.disabled == '1' || sec.disabled === true)
					continue;
				if (sec.mode && sec.mode != 'ap')
					continue;
				push(wifiIfaces, sec);
			}
		}
	}

	let out = [];
	for (let obj in objs) {
		if (type(obj) != 'string' || substr(obj, 0, 8) != 'hostapd.')
			continue;
		let ifname = substr(obj, 8);
		if (length(ifname) == 0)
			continue;

		let r = sys.ubus(obj, 'get_status', {});
		let res = (type(r) == 'object' && r.err == null && type(r.res) == 'object') ? r.res : null;
		let band = res ? freqToBand(res.freq) : null;
		let ssid = (res && type(res.ssid) == 'string') ? res.ssid : '';
		let phy = (res && type(res.phy) == 'string') ? res.phy : phyFromIfname(ifname);

		let sec = matchWirelessSection(ifname, ssid, phy, band, wifiIfaces, wifiDevices);
		let macfilter = 'disable';
		let maclist = [];
		if (sec) {
			if (sec.macfilter == 'allow' || sec.macfilter == 'deny')
				macfilter = sec.macfilter;
			maclist = parseMacList(sec.maclist);
		}

		push(out, {
			obj,
			ifname,
			band,
			ssid,
			macfilter,
			maclist
		});
	}

	return out;
};

export function clients(sys, ifaces) {
	let out = {};
	for (let iface in (type(ifaces) == 'array' ? ifaces : [])) {
		if (type(iface) != 'object' || type(iface.obj) != 'string')
			continue;
		let r = sys.ubus(iface.obj, 'get_clients', {});
		if (type(r) != 'object' || r.err != null || type(r.res) != 'object')
			continue;
		let clMap = r.res.clients;
		if (type(clMap) != 'object')
			continue;
		for (let rawMac, info in clMap) {
			let mac = cleanMac(rawMac);
			if (!mac)
				continue;
			if (type(info) == 'object' && info.assoc === false)
				continue;
			let signal = (type(info) == 'object' && info.signal != null) ? int(info.signal) : null;
			out[mac] = {
				band: iface.band ?? null,
				signal,
				obj: iface.obj
			};
		}
	}
	return out;
};

function callDelClient(sys, ifaces, mac, banTime) {
	let norm = cleanMac(mac);
	if (!norm)
		return { ok: false, failed: [] };

	let failed = [];
	for (let iface in (type(ifaces) == 'array' ? ifaces : [])) {
		if (type(iface) != 'object' || type(iface.obj) != 'string')
			continue;
		let r = sys.ubus(iface.obj, 'del_client', {
			addr: norm,
			reason: 5,
			deauth: true,
			ban_time: banTime
		});
		if (type(r) != 'object' || r.err != null)
			push(failed, iface.obj);
	}
	return { ok: length(failed) == 0, failed };
}

export function ban(sys, ifaces, mac) {
	return callDelClient(sys, ifaces, mac, BAN_MS);
};

export function unban(sys, ifaces, mac) {
	return callDelClient(sys, ifaces, mac, 0);
};

export function kick(sys, ifaces, mac) {
	let norm = cleanMac(mac);
	if (!norm)
		return { ok: false, code: 'E_NOT_WIFI' };

	let cl = clients(sys, ifaces);
	if (!exists(cl, norm))
		return { ok: false, code: 'E_NOT_WIFI' };

	let r = sys.ubus(cl[norm].obj, 'del_client', {
		addr: norm,
		reason: 5,
		deauth: true,
		ban_time: 0
	});
	if (type(r) != 'object' || r.err != null)
		return { ok: false, code: 'E_HOSTAPD' };

	return { ok: true };
};

export function allowListConflicts(ifaces, mac) {
	let norm = cleanMac(mac);
	if (!norm)
		return [];
	let out = [];
	for (let iface in (type(ifaces) == 'array' ? ifaces : [])) {
		if (type(iface) != 'object')
			continue;
		if (iface.macfilter != 'allow')
			continue;
		if (type(iface.maclist) == 'array' && index(iface.maclist, norm) >= 0) {
			let label = (type(iface.ssid) == 'string' && length(iface.ssid) > 0) ? iface.ssid : (iface.ifname ?? '');
			if (length(label) > 0 && index(out, label) < 0)
				push(out, label);
		}
	}
	return out;
};

export default {
	BAN_MS,
	apIfaces,
	clients,
	ban,
	unban,
	kick,
	allowListConflicts
};
