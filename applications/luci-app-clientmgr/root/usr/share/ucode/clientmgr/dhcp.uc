'use strict';

import { normMac, parseIp4 } from 'clientmgr.validate';

function isTruthyFlag(v) {
	return v == '1' || v == 1 || v == true;
}

function extractMacs(raw) {
	let items = [];
	if (type(raw) == 'array') {
		for (let el in raw) {
			if (type(el) == 'string') {
				for (let tok in split(trim(el), /\s+/)) {
					if (tok != '')
						push(items, tok);
				}
			}
		}
	} else if (type(raw) == 'string') {
		for (let tok in split(trim(raw), /\s+/)) {
			if (tok != '')
				push(items, tok);
		}
	}

	let out = [];
	for (let tok in items) {
		let m = normMac(tok);
		if (m && index(out, m) < 0)
			push(out, m);
	}
	return out;
}

function sanitizeHostname(name) {
	if (type(name) != 'string')
		return '';
	let s = replace(name, /[^A-Za-z0-9-]/g, '');
	s = replace(s, /^-+/, '');
	s = replace(s, /-+$/, '');
	if (length(s) > 63) {
		s = substr(s, 0, 63);
		s = replace(s, /-+$/, '');
	}
	return s;
}

export function statics(sys) {
	let cfg = sys.uciGetAll('dhcp') ?? {};
	let out = [];

	for (let secName, sec in cfg) {
		if (type(sec) != 'object' || sec['.type'] != 'host')
			continue;
		let macs = extractMacs(sec.mac);
		if (length(macs) == 0)
			continue;
		let shared = length(macs) > 1;
		let owned = isTruthyFlag(sec.clientmgr);
		let section = sec['.name'] ?? secName;
		let ip = sec.ip ?? '';
		let name = sec.name ?? '';

		for (let m in macs) {
			push(out, {
				mac: m,
				ip: ip,
				name: name,
				section: section,
				owned: owned,
				shared: shared
			});
		}
	}

	return out;
};

export function setStatic(sys, mac, ip, name) {
	let m = normMac(mac);
	if (!m)
		return { ok: false, code: 'E_INVALID_MAC' };
	if (parseIp4(ip) == null)
		return { ok: false, code: 'E_INVALID_IP' };

	let cleanName = sanitizeHostname(name);
	let existing = null;
	for (let s in statics(sys)) {
		if (s.mac == m) {
			existing = s;
			break;
		}
	}

	let section = null;
	if (existing) {
		if (existing.shared)
			return { ok: false, code: 'E_STATIC_SHARED' };
		section = existing.section;
		sys.uciSet('dhcp', section, 'ip', ip);
		if (cleanName != '')
			sys.uciSet('dhcp', section, 'name', cleanName);
	} else {
		section = sys.uciAdd('dhcp', 'host');
		sys.uciSet('dhcp', section, 'mac', m);
		sys.uciSet('dhcp', section, 'ip', ip);
		if (cleanName != '')
			sys.uciSet('dhcp', section, 'name', cleanName);
		sys.uciSet('dhcp', section, 'clientmgr', '1');
	}

	sys.uciCommit('dhcp');
	let r = sys.exec(['/etc/init.d/dnsmasq', 'reload']);
	if (r && r.code != 0) {
		return {
			ok: false,
			code: 'E_APPLY_FAILED',
			detail: 'dnsmasq reload: ' + substr(r.stderr || r.stdout || '', 0, 500)
		};
	}

	return { ok: true, section: section };
};

export function clearStatic(sys, mac, deleteForeign) {
	let m = normMac(mac);
	if (!m)
		return { ok: false, code: 'E_INVALID_MAC' };

	let existing = null;
	for (let s in statics(sys)) {
		if (s.mac == m) {
			existing = s;
			break;
		}
	}

	if (!existing)
		return { ok: true };

	if (existing.shared)
		return { ok: false, code: 'E_STATIC_SHARED' };

	if (!existing.owned && !deleteForeign)
		return { ok: false, code: 'E_STATIC_FOREIGN', foreign: true };

	sys.uciDelete('dhcp', existing.section);
	sys.uciCommit('dhcp');
	let r = sys.exec(['/etc/init.d/dnsmasq', 'reload']);
	if (r && r.code != 0) {
		return {
			ok: false,
			code: 'E_APPLY_FAILED',
			detail: 'dnsmasq reload: ' + substr(r.stderr || r.stdout || '', 0, 500)
		};
	}

	return { ok: true };
};

export function removeOwned(sys) {
	let cfg = sys.uciGetAll('dhcp') ?? {};
	let count = 0;

	for (let secName, sec in cfg) {
		if (type(sec) != 'object' || sec['.type'] != 'host')
			continue;
		if (isTruthyFlag(sec.clientmgr)) {
			sys.uciDelete('dhcp', sec['.name'] ?? secName);
			count++;
		}
	}

	if (count > 0) {
		sys.uciCommit('dhcp');
		sys.exec(['/etc/init.d/dnsmasq', 'reload']);
	}

	return count;
};
