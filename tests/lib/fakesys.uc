'use strict';

function clone(v) {
	let t = type(v);
	if (t == 'array') {
		let out = [];
		for (let item in v)
			push(out, clone(item));
		return out;
	}
	if (t == 'object') {
		let out = {};
		for (let k, val in v)
			out[k] = clone(val);
		return out;
	}
	return v;
}

function globMatch(pat, str) {
	if (pat == null || pat == '' || pat == '*')
		return true;
	let pi = 0, si = 0, star = -1, matchPos = 0;
	let plen = length(pat), slen = length(str);
	while (si < slen) {
		let pc = pi < plen ? substr(pat, pi, 1) : '';
		let sc = substr(str, si, 1);
		if (pc == '?' || pc == sc) {
			pi++;
			si++;
		} else if (pc == '*') {
			star = pi;
			matchPos = si;
			pi++;
		} else if (star >= 0) {
			pi = star + 1;
			matchPos++;
			si = matchPos;
		} else {
			return false;
		}
	}
	while (pi < plen && substr(pat, pi, 1) == '*')
		pi++;
	return pi == plen;
}

function normPath(p) {
	if (type(p) != 'string')
		return '';
	if (length(p) > 1 && substr(p, -1) == '/')
		return substr(p, 0, length(p) - 1);
	return p;
}

export function fakesys(fixtures) {
	let fix = fixtures ?? {};
	let uciStore = clone(fix.uci ?? {});
	let fileStore = clone(fix.files ?? {});
	let dirStore = {};
	for (let k, v in (fix.dirs ?? {}))
		dirStore[normPath(k)] = clone(v);

	let calls = [];
	let anonSeq = 0;

	let sys = {
		calls: calls,
		uci: uciStore,
		files: fileStore,
		dirs: dirStore,

		uciGetAll: function(config) {
			push(calls, ['uciGetAll', config]);
			let cfg = uciStore[config];
			if (!cfg)
				return {};
			let res = {};
			for (let secName, sec in cfg) {
				let copy = clone(sec);
				if (type(copy) == 'object' && !exists(copy, '.name'))
					copy['.name'] = secName;
				res[secName] = copy;
			}
			return res;
		},

		uciSet: function(config, section, opt, val) {
			push(calls, ['uciSet', config, section, opt, val]);
			if (!uciStore[config])
				uciStore[config] = {};
			if (!uciStore[config][section])
				uciStore[config][section] = { '.name': section };
			if (val == null)
				delete uciStore[config][section][opt];
			else
				uciStore[config][section][opt] = clone(val);
			return true;
		},

		uciAdd: function(config, stype, name) {
			push(calls, ['uciAdd', config, stype, name]);
			if (!uciStore[config])
				uciStore[config] = {};
			let secName = name;
			let anon = false;
			if (!secName) {
				anonSeq++;
				secName = sprintf('cfg%02x0001', anonSeq);
				anon = true;
			}
			uciStore[config][secName] = {
				'.type': stype,
				'.name': secName,
				'.anonymous': anon
			};
			return secName;
		},

		uciDelete: function(config, section, opt) {
			if (opt != null)
				push(calls, ['uciDelete', config, section, opt]);
			else
				push(calls, ['uciDelete', config, section]);
			if (!uciStore[config] || !uciStore[config][section])
				return true;
			if (opt != null)
				delete uciStore[config][section][opt];
			else
				delete uciStore[config][section];
			return true;
		},

		uciCommit: function(config) {
			push(calls, ['uciCommit', config]);
			return true;
		},

		ubus: function(obj, method, args) {
			push(calls, ['ubus', obj, method, args ?? {}]);
			let u = fix.ubus;
			if (type(u) == 'function')
				return u(obj, method, args ?? {});
			if (type(u) == 'object') {
				let keySpace = obj + ' ' + method;
				let keyDot = obj + '.' + method;
				let entry = null;
				let found = false;
				if (exists(u, keySpace)) {
					entry = u[keySpace];
					found = true;
				} else if (exists(u, keyDot)) {
					entry = u[keyDot];
					found = true;
				} else if (exists(u, obj) && type(u[obj]) == 'object' && exists(u[obj], method)) {
					entry = u[obj][method];
					found = true;
				}
				if (found) {
					if (type(entry) == 'function')
						return entry(args ?? {}, obj, method);
					if (type(entry) == 'object' && (exists(entry, 'res') || exists(entry, 'err')))
						return clone(entry);
					return { res: clone(entry), err: null };
				}
			}
			return { res: {}, err: null };
		},

		ubusList: function(pattern) {
			push(calls, ['ubusList', pattern]);
			let ul = fix.ubusList;
			if (type(ul) == 'function')
				return ul(pattern);
			if (type(ul) == 'object') {
				if (pattern != null && exists(ul, pattern))
					return clone(ul[pattern]);
				return [];
			}
			if (type(ul) == 'array') {
				let out = [];
				for (let name in ul) {
					if (globMatch(pattern, name))
						push(out, name);
				}
				return out;
			}
			return [];
		},

		exec: function(argv, stdin) {
			if (stdin != null)
				push(calls, ['exec', argv, stdin]);
			else
				push(calls, ['exec', argv]);
			let ex = fix.exec;
			if (type(ex) == 'function')
				return ex(argv, stdin);
			if (type(ex) == 'object') {
				let cmd = join(' ', argv);
				if (exists(ex, cmd)) {
					let entry = ex[cmd];
					if (type(entry) == 'function')
						return entry(argv, stdin);
					return clone(entry);
				}
			}
			return { code: 0, stdout: '', stderr: '' };
		},

		readFile: function(path) {
			push(calls, ['readFile', path]);
			if (exists(fileStore, path))
				return fileStore[path];
			return null;
		},

		writeFile: function(path, content) {
			push(calls, ['writeFile', path, content]);
			if (fix.writeFail)
				return false;
			fileStore[path] = content;
			return true;
		},

		removeFile: function(path) {
			push(calls, ['removeFile', path]);
			delete fileStore[path];
			return true;
		},

		listDir: function(path) {
			push(calls, ['listDir', path]);
			let p = normPath(path);
			if (exists(dirStore, p))
				return clone(dirStore[p]);
			return null;
		},

		nowMs: function() {
			push(calls, ['nowMs']);
			if (type(fix.nowMs) == 'function')
				return fix.nowMs();
			return fix.nowMs ?? 1700000000000;
		}
	};

	return sys;
};

export default fakesys;
