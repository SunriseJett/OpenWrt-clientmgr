'use strict';

function cleanMac(s) {
	if (type(s) != 'string')
		return null;
	let m = lc(trim(s));
	// Accept colon, hyphen, or Cisco dot notation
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

export function ruleset(blockedMacs) {
	let macs = [];
	let seen = {};
	for (let raw in (type(blockedMacs) == 'array' ? blockedMacs : [])) {
		let m = cleanMac(raw);
		if (m && !seen[m]) {
			seen[m] = true;
			push(macs, m);
		}
	}

	let lines = [
		'table inet clientmgr {}',
		'delete table inet clientmgr',
		'table inet clientmgr {',
		'\tset blocked {',
		'\t\ttype ether_addr'
	];

	if (length(macs) > 0)
		push(lines, sprintf('\t\telements = { %s }', join(', ', macs)));

	push(lines,
		'\t}',
		'\tchain pre {',
		'\t\ttype filter hook prerouting priority -300; policy accept;',
		'\t\tether saddr @blocked drop',
		'\t}',
		'}'
	);

	return join('\n', lines) + '\n';
};

export function teardown() {
	return 'table inet clientmgr {}\ndelete table inet clientmgr\n';
};

export default {
	ruleset,
	teardown
};
