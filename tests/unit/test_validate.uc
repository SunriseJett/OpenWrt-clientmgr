'use strict';

import { eq, ok, done } from 't';
import {
	normMac,
	parseIp4,
	ip4Str,
	cidr4,
	inCidr4,
	checkRemark,
	checkMbps,
	checkStaticIp,
	sectionName
} from 'clientmgr.validate';

function repeat(s, n) {
	let out = '';
	for (let i = 0; i < n; i++)
		out += s;
	return out;
}

// normMac
eq(normMac('AA-BB-CC-DD-EE-FF'), 'aa:bb:cc:dd:ee:ff', 'normMac dashes uppercase');
eq(normMac('aabb.ccdd.eeff'), 'aa:bb:cc:dd:ee:ff', 'normMac Cisco dotted');
eq(normMac('aa:bb:cc:dd:ee:ff'), 'aa:bb:cc:dd:ee:ff', 'normMac colons lowercase');
eq(normMac('00:00:00:00:00:00'), null, 'normMac all-zero rejected');
eq(normMac('01:00:5e:00:00:01'), null, 'normMac multicast rejected');
eq(normMac('ff:ff:ff:ff:ff:ff'), null, 'normMac broadcast rejected');
eq(normMac('zz:bb:cc:dd:ee:ff'), null, 'normMac non-hex rejected');
eq(normMac(null), null, 'normMac null rejected');

// parseIp4, ip4Str, cidr4, inCidr4
eq(ip4Str(parseIp4('192.168.1.23')), '192.168.1.23', 'parseIp4/ip4Str roundtrip');
eq(parseIp4('192.168.1.256'), null, 'parseIp4 octet > 255');
eq(parseIp4('192.168.01.1'), null, 'parseIp4 leading zero');
eq(parseIp4('not-an-ip'), null, 'parseIp4 invalid string');
eq(cidr4('192.168.1.23', 24).str, '192.168.1.0/24', 'cidr4 str');
eq(ip4Str(cidr4('192.168.1.23', 24).net), '192.168.1.0', 'cidr4 net');
eq(ip4Str(cidr4('192.168.1.23', 24).bcast), '192.168.1.255', 'cidr4 bcast');
eq(inCidr4('192.168.1.23', '192.168.1.0/24'), true, 'inCidr4 inside');
eq(inCidr4('192.168.2.1', '192.168.1.0/24'), false, 'inCidr4 outside');

// checkRemark
eq(checkRemark('  客厅电视 ').value, '客厅电视', 'checkRemark trims whitespace');
eq(checkRemark("a\nb\x07").value, 'ab', 'checkRemark strips control chars');
eq(checkRemark(repeat('x', 64)).ok, true, 'checkRemark 64 chars ok');
eq(checkRemark(repeat('x', 65)).code, 'E_INVALID_REMARK', 'checkRemark 65 chars rejected');
eq(checkRemark(repeat('中', 64)).ok, true, 'checkRemark 64 UTF-8 chars ok');
eq(checkRemark(repeat('中', 65)).code, 'E_INVALID_REMARK', 'checkRemark 65 UTF-8 chars rejected');
eq(checkRemark('').value, '', 'checkRemark empty allowed');
eq(checkRemark("'; rm -rf / #").value, "'; rm -rf / #", 'checkRemark preserves special chars verbatim');

// checkMbps
eq(checkMbps('').value, null, 'checkMbps empty string -> null');
eq(checkMbps(null).value, null, 'checkMbps null -> null');
eq(checkMbps('2.5').value, 2.5, 'checkMbps decimal string');
eq(checkMbps(0.1).value, 0.1, 'checkMbps lower bound');
eq(checkMbps(10000).value, 10000, 'checkMbps upper bound');
eq(checkMbps('0.05').code, 'E_INVALID_RATE', 'checkMbps below min');
eq(checkMbps('10001').code, 'E_INVALID_RATE', 'checkMbps above max');
eq(checkMbps('10abc').code, 'E_INVALID_RATE', 'checkMbps trailing alpha');
eq(checkMbps('-5').code, 'E_INVALID_RATE', 'checkMbps negative');

// checkStaticIp
let net = { cidr4: '192.168.1.0/24', ip4: '192.168.1.1', prefix4: 24, pool: { start: 100, limit: 150 } };
let ctx = { mac: '02:00:00:00:00:01', routerIps: ['192.168.1.1'], statics: [], inUse: [] };

eq(checkStaticIp('bad', net, ctx).code, 'E_INVALID_IP', 'checkStaticIp invalid ip');
eq(checkStaticIp('192.168.2.5', net, ctx).code, 'E_IP_OUT_OF_SUBNET', 'checkStaticIp out of subnet');
eq(checkStaticIp('192.168.1.0', net, ctx).code, 'E_IP_RESERVED', 'checkStaticIp network addr');
eq(checkStaticIp('192.168.1.255', net, ctx).code, 'E_IP_RESERVED', 'checkStaticIp broadcast addr');
eq(checkStaticIp('192.168.1.1', net, ctx).code, 'E_IP_RESERVED', 'checkStaticIp router addr');
eq(checkStaticIp('192.168.1.30', net, {
	mac: ctx.mac, routerIps: ctx.routerIps,
	statics: [{ mac: '02:00:00:00:00:99', ip: '192.168.1.30' }],
	inUse: []
}).code, 'E_IP_STATIC_CONFLICT', 'checkStaticIp conflict with other static');
eq(checkStaticIp('192.168.1.30', net, {
	mac: ctx.mac, routerIps: ctx.routerIps,
	statics: [{ mac: ctx.mac, ip: '192.168.1.30' }],
	inUse: []
}).ok, true, 'checkStaticIp own static does not conflict');
eq(checkStaticIp('192.168.1.40', net, {
	mac: ctx.mac, routerIps: ctx.routerIps,
	statics: [],
	inUse: [{ mac: '02:00:00:00:00:98', ip: '192.168.1.40' }]
}).warnings, ['W_IP_IN_USE', 'W_IP_OUTSIDE_POOL'], 'checkStaticIp warnings in-use and outside pool');
eq(checkStaticIp('192.168.1.120', net, ctx).warnings, [], 'checkStaticIp inside pool no warnings');

// sectionName
eq(sectionName('aa:bb:cc:dd:ee:ff'), 'd_aabbccddeeff', 'sectionName format');
eq(sectionName('AA-BB-CC-DD-EE-FF'), 'd_aabbccddeeff', 'sectionName normalizes');
eq(sectionName('bad'), null, 'sectionName invalid mac');

done();
