'use strict';

import sys from 'clientmgr.sys';
import * as apply from 'clientmgr.apply';

function out(obj, code) {
	print(sprintf('%J\n', obj));
	exit(code);
}

try {
	let cmd = ARGV[0];

	if (cmd == 'apply') {
		let r = apply.applyAll(sys);
		if (r.ok) {
			out({ ok: true, warnings: r.warnings ?? [] }, 0);
		} else {
			out({
				ok: false,
				code: r.code ?? 'E_APPLY_FAILED',
				detail: r.detail ?? '',
				warnings: r.warnings ?? []
			}, 1);
		}
	} else if (cmd == 'clear') {
		let removeStatic = false;
		for (let i = 1; i < length(ARGV); i++) {
			if (ARGV[i] == '--remove-static')
				removeStatic = true;
		}
		let r = apply.clearAll(sys, removeStatic);
		out({ ok: true, removed_static: r.removed_static ?? 0 }, 0);
	} else if (cmd == 'sync') {
		let macs = slice(ARGV, 1);
		let st = apply.syncOnline(sys, macs);
		out({ ok: true, slots: length(keys(st.slots ?? {})) }, 0);
	} else {
		out({
			ok: false,
			code: 'E_INTERNAL',
			detail: 'usage: clientmgr apply|sync|clear [--remove-static]'
		}, 1);
	}
} catch (e) {
	out({
		ok: false,
		code: 'E_INTERNAL',
		detail: '' + e
	}, 1);
}
