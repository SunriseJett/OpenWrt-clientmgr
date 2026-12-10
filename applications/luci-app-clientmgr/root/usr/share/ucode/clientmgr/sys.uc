'use strict';

import * as fs from 'fs';
import * as uciMod from 'uci';
import * as ubusMod from 'ubus';

let uciCursor = null;
let uciDirty = {};
let ubusConn = null;

function getUci() {
	if (!uciCursor)
		uciCursor = uciMod.cursor();
	return uciCursor;
}

function getUbus() {
	if (!ubusConn)
		ubusConn = ubusMod.connect();
	return ubusConn;
}

function ensureDir(dir) {
	if (!dir || dir == '/' || dir == '.')
		return true;
	if (fs.stat(dir))
		return true;
	let parent = fs.dirname(dir);
	if (parent && parent != dir)
		ensureDir(parent);
	return fs.mkdir(dir) == true;
}

export function uciGetAll(config) {
	let c = getUci();
	if (!uciDirty[config])
		c.unload(config);
	return c.get_all(config) ?? {};
};

export function uciSet(config, section, opt, val) {
	let c = getUci();
	let ok;
	if (val == null)
		ok = c.delete(config, section, opt);
	else
		ok = c.set(config, section, opt, val);
	uciDirty[config] = true;
	return ok;
};

export function uciAdd(config, stype, name) {
	let c = getUci();
	if (name) {
		c.set(config, name, stype);
		uciDirty[config] = true;
		return name;
	}
	let sec = c.add(config, stype);
	uciDirty[config] = true;
	return sec;
};

export function uciDelete(config, section, opt) {
	let c = getUci();
	let ok = (opt != null)
		? c.delete(config, section, opt)
		: c.delete(config, section);
	uciDirty[config] = true;
	return ok;
};

export function uciCommit(config) {
	let c = getUci();
	let ok = c.commit(config);
	delete uciDirty[config];
	c.unload(config);
	return ok;
};

export function ubus(obj, method, args) {
	let conn = getUbus();
	if (!conn)
		return { res: null, err: 'ubus connect failed' };
	let res = conn.call(obj, method, args ?? {});
	let err = conn.error();
	if (err) {
		if (err == 'Connection failed') {
			ubusConn = ubusMod.connect();
			if (ubusConn) {
				res = ubusConn.call(obj, method, args ?? {});
				err = ubusConn.error();
			}
		}
		if (err)
			return { res: null, err: err };
	}
	return { res: res ?? {}, err: null };
};

export function ubusList(pattern) {
	let conn = getUbus();
	if (!conn)
		return [];
	let list = conn.list();
	if (type(list) != 'array')
		return [];
	if (pattern == null || pattern == '')
		return list;
	let out = [];
	for (let name in list) {
		if (type(name) == 'string' && wildcard(name, pattern))
			push(out, name);
	}
	return out;
};

export function exec(argv, stdin) {
	if (type(argv) != 'array' || length(argv) == 0)
		return { code: 127, stdout: '', stderr: 'invalid argv' };

	let tmpdir = fs.mkdtemp('/tmp/clientmgr-exec-XXXXXX');
	if (!tmpdir)
		return { code: 127, stdout: '', stderr: 'mkdtemp failed: ' + (fs.error() ?? '') };

	let inPath = '/dev/null';
	let outPath = tmpdir + '/out';
	let errPath = tmpdir + '/err';
	let hasIn = false;

	let cleanup = () => {
		if (hasIn)
			fs.unlink(inPath);
		fs.unlink(outPath);
		fs.unlink(errPath);
		fs.rmdir(tmpdir);
	};

	try {
		if (stdin != null) {
			inPath = tmpdir + '/in';
			if (fs.writefile(inPath, '' + stdin) == null) {
				cleanup();
				return { code: 127, stdout: '', stderr: 'write stdin failed' };
			}
			hasIn = true;
		}

		// Pass argv strictly via positional parameters + exec "$@" so no shell parsing occurs on argv.
		let cmd = [
			'/bin/sh',
			'-c',
			'in="$1"; out="$2"; err="$3"; shift 3; exec "$@" <"$in" >"$out" 2>"$err"',
			'_',
			inPath,
			outPath,
			errPath,
			...argv
		];
		let code = system(cmd);
		let stdout = fs.readfile(outPath) ?? '';
		let stderr = fs.readfile(errPath) ?? '';
		cleanup();
		return {
			code: (code == null ? 127 : code),
			stdout: stdout,
			stderr: stderr
		};
	} catch (e) {
		cleanup();
		return { code: 127, stdout: '', stderr: '' + e };
	}
};

export function readFile(path) {
	return fs.readfile(path);
};

export function writeFile(path, str) {
	ensureDir(fs.dirname(path));
	return fs.writefile(path, str) != null;
};

export function removeFile(path) {
	return fs.unlink(path) == true;
};

export function listDir(path) {
	let entries = fs.lsdir(path);
	if (!entries)
		return null;
	return sort(entries);
};

export function nowMs() {
	let t = clock();
	return t[0] * 1000 + int(t[1] / 1000000);
};

export const sys = {
	uciGetAll: uciGetAll,
	uciSet: uciSet,
	uciAdd: uciAdd,
	uciDelete: uciDelete,
	uciCommit: uciCommit,
	ubus: ubus,
	ubusList: ubusList,
	exec: exec,
	readFile: readFile,
	writeFile: writeFile,
	removeFile: removeFile,
	listDir: listDir,
	nowMs: nowMs
};

export default sys;
