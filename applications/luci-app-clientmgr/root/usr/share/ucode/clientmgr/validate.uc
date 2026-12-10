'use strict';

export function normMac(s) {
	if (type(s) != 'string')
		return null;
	let str = trim(s);
	let hex12 = null;
	if (match(str, /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/)) {
		hex12 = lc(replace(str, /:/g, ''));
	} else if (match(str, /^([0-9a-fA-F]{2}-){5}[0-9a-fA-F]{2}$/)) {
		hex12 = lc(replace(str, /-/g, ''));
	} else if (match(str, /^([0-9a-fA-F]{4}\.){2}[0-9a-fA-F]{4}$/)) {
		hex12 = lc(replace(str, /\./g, ''));
	} else {
		return null;
	}

	if (hex12 == '000000000000')
		return null;

	let firstByte = hex(substr(hex12, 0, 2));
	if ((firstByte & 1) != 0)
		return null;

	return join(':', [
		substr(hex12, 0, 2),
		substr(hex12, 2, 2),
		substr(hex12, 4, 2),
		substr(hex12, 6, 2),
		substr(hex12, 8, 2),
		substr(hex12, 10, 2)
	]);
};

export function parseIp4(s) {
	if (type(s) != 'string')
		return null;
	let m = match(trim(s), /^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$/);
	if (!m)
		return null;
	let parts = [m[1], m[2], m[3], m[4]];
	let vals = [];
	for (let p in parts) {
		if (length(p) > 1 && substr(p, 0, 1) == '0')
			return null;
		let v = int(p);
		if (v < 0 || v > 255)
			return null;
		push(vals, v);
	}
	return ((vals[0] << 24) | (vals[1] << 16) | (vals[2] << 8) | vals[3]);
};

export function ip4Str(n) {
	if (type(n) != 'int' || n < 0 || n > 0xffffffff)
		return null;
	return sprintf('%d.%d.%d.%d',
		(n >> 24) & 0xff,
		(n >> 16) & 0xff,
		(n >> 8) & 0xff,
		n & 0xff
	);
};

export function cidr4(ip, prefix) {
	let ipInt = (type(ip) == 'int') ? ip : parseIp4(ip);
	if (ipInt == null || ipInt < 0 || ipInt > 0xffffffff)
		return null;

	let pref = null;
	if (type(prefix) == 'int') {
		pref = prefix;
	} else if (type(prefix) == 'string' && match(trim(prefix), /^[0-9]{1,2}$/)) {
		pref = int(trim(prefix));
	}
	if (pref == null || pref < 0 || pref > 32)
		return null;

	let mask = (pref == 0) ? 0 : ((0xffffffff << (32 - pref)) & 0xffffffff);
	let net = ipInt & mask;
	let bcast = (net | ((~mask) & 0xffffffff)) & 0xffffffff;
	return {
		net: net,
		bcast: bcast,
		prefix: pref,
		str: ip4Str(net) + '/' + pref
	};
};

export function inCidr4(ipStr, cidrStr) {
	let ipInt = parseIp4(ipStr);
	if (ipInt == null || type(cidrStr) != 'string')
		return false;
	let parts = split(trim(cidrStr), '/');
	if (length(parts) != 2)
		return false;
	let c = cidr4(parts[0], parts[1]);
	if (!c)
		return false;
	return (ipInt >= c.net && ipInt <= c.bcast);
};

function stripCtrl(s) {
	let out = '';
	let len = length(s);
	for (let i = 0; i < len; i++) {
		let b = ord(s, i);
		if (b >= 0x20 && b != 0x7f)
			out += substr(s, i, 1);
	}
	return out;
}

function utf8Len(s) {
	let n = 0;
	let len = length(s);
	for (let i = 0; i < len; i++) {
		if ((ord(s, i) & 0xc0) != 0x80)
			n++;
	}
	return n;
}

export function checkRemark(s) {
	if (s == null)
		return { ok: true, value: '' };
	if (type(s) != 'string')
		return { ok: false, code: 'E_INVALID_REMARK' };
	let cleaned = trim(stripCtrl(s));
	if (utf8Len(cleaned) > 64)
		return { ok: false, code: 'E_INVALID_REMARK' };
	return { ok: true, value: cleaned };
};

export function checkMbps(v) {
	if (v == null)
		return { ok: true, value: null };
	let n = null;
	let tv = type(v);
	if (tv == 'string') {
		let s = trim(v);
		if (s == '')
			return { ok: true, value: null };
		if (!match(s, /^[0-9]+(\.[0-9]+)?$/))
			return { ok: false, code: 'E_INVALID_RATE' };
		n = +s;
	} else if (tv == 'int' || tv == 'double') {
		if (v != v)
			return { ok: false, code: 'E_INVALID_RATE' };
		n = v;
	} else {
		return { ok: false, code: 'E_INVALID_RATE' };
	}

	if (n < 0.1 || n > 10000)
		return { ok: false, code: 'E_INVALID_RATE' };
	return { ok: true, value: n };
};

export function checkStaticIp(ipStr, net, ctx) {
	let ipInt = parseIp4(ipStr);
	if (ipInt == null)
		return { ok: false, code: 'E_INVALID_IP', warnings: [] };

	let c = null;
	if (net) {
		if (net.ip4 != null && net.prefix4 != null) {
			c = cidr4(net.ip4, net.prefix4);
		} else if (net.cidr4) {
			let parts = split(net.cidr4, '/');
			if (length(parts) == 2)
				c = cidr4(parts[0], parts[1]);
		}
	}
	if (!c)
		return { ok: false, code: 'E_DEVICE_NO_NETWORK', warnings: [] };

	if (ipInt < c.net || ipInt > c.bcast)
		return { ok: false, code: 'E_IP_OUT_OF_SUBNET', warnings: [] };

	if (c.prefix < 31 && (ipInt == c.net || ipInt == c.bcast))
		return { ok: false, code: 'E_IP_RESERVED', warnings: [] };

	if (net.ip4 != null && parseIp4(net.ip4) == ipInt)
		return { ok: false, code: 'E_IP_RESERVED', warnings: [] };

	let ctxt = ctx ?? {};
	for (let rip in (ctxt.routerIps ?? [])) {
		if (parseIp4(rip) == ipInt)
			return { ok: false, code: 'E_IP_RESERVED', warnings: [] };
	}

	let selfMac = normMac(ctxt.mac);
	for (let st in (ctxt.statics ?? [])) {
		if (parseIp4(st.ip) == ipInt) {
			let stMac = normMac(st.mac);
			if (!selfMac || stMac != selfMac)
				return { ok: false, code: 'E_IP_STATIC_CONFLICT', warnings: [] };
		}
	}

	let warnings = [];
	for (let u in (ctxt.inUse ?? [])) {
		if (parseIp4(u.ip) == ipInt) {
			let uMac = normMac(u.mac);
			if (!selfMac || uMac != selfMac) {
				push(warnings, 'W_IP_IN_USE');
				break;
			}
		}
	}

	if (net.pool && net.pool.start != null && net.pool.limit != null && net.pool.limit > 0) {
		let poolStart = c.net + net.pool.start;
		let poolEnd = poolStart + net.pool.limit - 1;
		if (ipInt < poolStart || ipInt > poolEnd)
			push(warnings, 'W_IP_OUTSIDE_POOL');
	}

	return { ok: true, warnings: warnings };
};

export function sectionName(mac) {
	let m = normMac(mac);
	if (!m)
		return null;
	return 'd_' + replace(m, /:/g, '');
};
