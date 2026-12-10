import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const utilPath = path.resolve(
	__dirname,
	'../../applications/luci-app-clientmgr/htdocs/luci-static/resources/clientmgr/util.js'
);

function loadUtil(translateFn = (s) => s) {
	const body = fs.readFileSync(utilPath, 'utf8');
	const baseclass = { extend: (o) => o };
	const factory = new Function('baseclass', '_', body);
	return factory(baseclass, translateFn);
}

const ALL_CODES = [
	'E_INVALID_MAC',
	'E_INVALID_IP',
	'E_IP_OUT_OF_SUBNET',
	'E_IP_RESERVED',
	'E_IP_STATIC_CONFLICT',
	'E_STATIC_SHARED',
	'E_STATIC_FOREIGN',
	'E_DEVICE_NO_NETWORK',
	'E_INVALID_REMARK',
	'E_INVALID_RATE',
	'E_SELF_BLOCK',
	'E_ROUTER_BLOCK',
	'E_HW_OFFLOAD',
	'E_NO_SHAPER',
	'E_NOT_WIFI',
	'E_HOSTAPD',
	'E_APPLY_FAILED',
	'E_INTERNAL',
	'W_IP_IN_USE',
	'W_IP_OUTSIDE_POOL',
	'W_PORT_BUSY',
	'W_ALLOWLIST',
	'W_HW_OFFLOAD_STATS',
];

const util = loadUtil();

describe('clientmgr.util', () => {

	describe('formatRate', () => {
		it('formats null and invalid values as dash', () => {
			assert.equal(util.formatRate(null), '-');
			assert.equal(util.formatRate(undefined), '-');
			assert.equal(util.formatRate(Number.NaN), '-');
			assert.equal(util.formatRate(-1), '-');
		});

		it('formats bytes, KB/s, and MB/s', () => {
			assert.equal(util.formatRate(0), '0 B/s');
			assert.equal(util.formatRate(512), '512 B/s');
			assert.equal(util.formatRate(1536), '1.5 KB/s');
			assert.equal(util.formatRate(3355443), '3.2 MB/s');
			assert.equal(util.formatRate(1024), '1.0 KB/s');
			assert.equal(util.formatRate(1048576), '1.0 MB/s');
		});
	});

	describe('rate', () => {
		it('returns null when prev is missing or invalid', () => {
			assert.equal(util.rate(null, { bytes: 10, t: 1000 }), null);
			assert.equal(util.rate(undefined, { bytes: 10, t: 1000 }), null);
			assert.equal(util.rate({ bytes: null, t: 0 }, { bytes: 10, t: 1000 }), null);
			assert.equal(util.rate({ bytes: 0, t: 0 }, { bytes: null, t: 1000 }), null);
		});

		it('computes bytes per second from ms timestamps', () => {
			assert.equal(util.rate({ bytes: 0, t: 0 }, { bytes: 2000, t: 2000 }), 1000);
			assert.equal(util.rate({ bytes: 1000, t: 1000 }, { bytes: 1000, t: 3000 }), 0);
		});

		it('returns null on non-increasing timestamp or counter reset', () => {
			assert.equal(util.rate({ bytes: 5000, t: 0 }, { bytes: 100, t: 2000 }), null);
			assert.equal(util.rate({ bytes: 100, t: 2000 }, { bytes: 200, t: 2000 }), null);
			assert.equal(util.rate({ bytes: 100, t: 3000 }, { bytes: 200, t: 2000 }), null);
		});
	});

	describe('checkMbps', () => {
		it('allows empty/null for unlimited and valid numbers in [0.1, 10000]', () => {
			assert.equal(util.checkMbps(''), true);
			assert.equal(util.checkMbps('   '), true);
			assert.equal(util.checkMbps(null), true);
			assert.equal(util.checkMbps('0.1'), true);
			assert.equal(util.checkMbps('2.5'), true);
			assert.equal(util.checkMbps('10000'), true);
			assert.equal(util.checkMbps(10), true);
		});

		it('rejects out-of-range or malformed values with message string', () => {
			for (const bad of ['0', '0.05', '-1', '10000.1', '10001', '10abc', 'abc', '1e3', 'Infinity']) {
				const res = util.checkMbps(bad);
				assert.notEqual(res, true, `expected ${bad} to be rejected`);
				assert.equal(typeof res, 'string');
				assert.ok(res.length > 0);
			}
		});
	});

	describe('checkIp4 and inCidr4', () => {
		it('validates IPv4 addresses', () => {
			assert.equal(util.checkIp4('192.168.1.23'), true);
			assert.equal(util.checkIp4('0.0.0.0'), true);
			assert.equal(util.checkIp4('255.255.255.255'), true);

			for (const bad of ['', '192.168.1', '192.168.1.256', '192.168.01.1', 'abc', '192.168.1.1/24']) {
				const res = util.checkIp4(bad);
				assert.notEqual(res, true, `expected ${bad} to be rejected`);
				assert.equal(typeof res, 'string');
			}
		});

		it('checks CIDR membership', () => {
			assert.equal(util.inCidr4('192.168.1.9', '192.168.1.0/24'), true);
			assert.equal(util.inCidr4('192.168.1.0', '192.168.1.0/24'), true);
			assert.equal(util.inCidr4('192.168.1.255', '192.168.1.0/24'), true);
			assert.equal(util.inCidr4('192.168.2.9', '192.168.1.0/24'), false);
			assert.equal(util.inCidr4('10.0.1.5', '10.0.0.0/16'), true);
			assert.equal(util.inCidr4('10.1.0.5', '10.0.0.0/16'), false);
			assert.equal(util.inCidr4('bad', '192.168.1.0/24'), false);
			assert.equal(util.inCidr4('192.168.1.9', '192.168.1.0/33'), false);
		});

		it('computes cidr4Info for network and broadcast checks', () => {
			const info = util.cidr4Info('192.168.1.0/24');
			assert.equal(info.prefix, 24);
			assert.equal(info.net, util.parseIp4('192.168.1.0'));
			assert.equal(info.bcast, util.parseIp4('192.168.1.255'));
			assert.equal(util.cidr4Info('invalid'), null);
		});
	});

	describe('checkRemark', () => {
		it('accepts empty and remarks up to 64 chars', () => {
			assert.equal(util.checkRemark(''), true);
			assert.equal(util.checkRemark('  客厅电视  '), true);
			assert.equal(util.checkRemark('x'.repeat(64)), true);
		});

		it('rejects remarks over 64 chars', () => {
			const res = util.checkRemark('x'.repeat(65));
			assert.notEqual(res, true);
			assert.equal(typeof res, 'string');
		});
	});

	describe('displayName and connLabel', () => {
		it('returns device name or Unknown device fallback', () => {
			assert.equal(util.displayName({ name: '' }), 'Unknown device');
			assert.equal(util.displayName({ name: null }), 'Unknown device');
			assert.equal(util.displayName(null), 'Unknown device');
			assert.equal(util.displayName({ name: 'Living Room TV' }), 'Living Room TV');
		});

		it('maps connection types to labels', () => {
			assert.equal(util.connLabel('wired'), 'Wired');
			assert.equal(util.connLabel('wifi-2.4g'), '2.4G');
			assert.equal(util.connLabel('wifi-5g'), '5G');
			assert.equal(util.connLabel('wifi-6g'), '6G');
			assert.equal(util.connLabel('wifi'), 'Wi-Fi');
			assert.equal(util.connLabel(''), '-');
		});
	});

	describe('errorText', () => {
		it('handles unknown codes with Unexpected error and code name', () => {
			assert.match(util.errorText('E_FOO'), /Unexpected/);
			assert.match(util.errorText('E_FOO'), /E_FOO/);
		});

		it('has a specific translated message for every documented error and warning code', () => {
			for (const c of ALL_CODES) {
				const msg = util.errorText(c);
				assert.equal(typeof msg, 'string');
				assert.ok(msg.length > 0, `empty message for ${c}`);
				assert.doesNotMatch(msg, /Unexpected/, `missing message for ${c}`);
			}
		});

		it('appends detail when provided', () => {
			const msg = util.errorText('E_APPLY_FAILED', 'tc: RTNETLINK answers');
			assert.match(msg, /tc: RTNETLINK answers/);
			const noDetail = util.errorText('E_APPLY_FAILED', '');
			assert.doesNotMatch(noDetail, /: $/);
		});

		it('passes strings through the _() translator', () => {
			const translatedUtil = loadUtil((s) => `[T]${s}`);
			assert.ok(translatedUtil.displayName({ name: '' }).startsWith('[T]'));
			assert.ok(translatedUtil.connLabel('wired').startsWith('[T]'));
			assert.ok(translatedUtil.errorText('E_SELF_BLOCK').startsWith('[T]'));
		});
	});
});
