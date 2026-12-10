'use strict';
'require baseclass';

function parseIp4(str) {
	if (typeof str !== 'string')
		return null;

	var m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(str.trim());
	if (!m)
		return null;

	var n = 0;
	for (var i = 1; i <= 4; i++) {
		var part = m[i];
		var octet = Number(part);
		if (octet < 0 || octet > 255 || String(octet) !== part)
			return null;
		n = ((n << 8) | octet) >>> 0;
	}

	return n;
}

function cidr4Info(cidr) {
	if (typeof cidr !== 'string')
		return null;

	var slash = cidr.indexOf('/');
	if (slash <= 0)
		return null;

	var ipPart = cidr.slice(0, slash).trim();
	var prefixPart = cidr.slice(slash + 1).trim();
	if (!/^\d{1,2}$/.test(prefixPart))
		return null;

	var prefix = Number(prefixPart);
	if (prefix < 0 || prefix > 32)
		return null;

	var ipNum = parseIp4(ipPart);
	if (ipNum === null)
		return null;

	var mask = prefix === 0 ? 0 : (0xffffffff << (32 - prefix)) >>> 0;
	var net = (ipNum & mask) >>> 0;
	var hostMask = (~mask) >>> 0;
	var bcast = (net | hostMask) >>> 0;

	return {
		net: net,
		bcast: bcast,
		prefix: prefix
	};
}

return baseclass.extend({
	parseIp4: parseIp4,
	cidr4Info: cidr4Info,

	formatRate: function(bytesPerSec) {
		if (bytesPerSec === null || bytesPerSec === undefined ||
			typeof bytesPerSec !== 'number' || !Number.isFinite(bytesPerSec) ||
			bytesPerSec < 0)
			return '-';

		if (bytesPerSec < 1024)
			return Math.round(bytesPerSec) + ' B/s';

		if (bytesPerSec < 1048576)
			return (bytesPerSec / 1024).toFixed(1) + ' KB/s';

		return (bytesPerSec / 1048576).toFixed(1) + ' MB/s';
	},

	rate: function(prev, cur) {
		if (!prev || !cur)
			return null;

		if (typeof prev.bytes !== 'number' || typeof cur.bytes !== 'number' ||
			typeof prev.t !== 'number' || typeof cur.t !== 'number')
			return null;

		if (!Number.isFinite(prev.bytes) || !Number.isFinite(cur.bytes) ||
			!Number.isFinite(prev.t) || !Number.isFinite(cur.t))
			return null;

		if (cur.t <= prev.t || cur.bytes < prev.bytes)
			return null;

		return ((cur.bytes - prev.bytes) * 1000) / (cur.t - prev.t);
	},

	checkMbps: function(str) {
		if (str === null || str === undefined)
			return true;

		var s = String(str).trim();
		if (s === '')
			return true;

		if (!/^\d+(\.\d+)?$/.test(s))
			return _('Rate limit must be between 0.1 and 10000 Mbps, or empty for unlimited');

		var n = Number(s);
		if (!Number.isFinite(n) || n < 0.1 || n > 10000)
			return _('Rate limit must be between 0.1 and 10000 Mbps, or empty for unlimited');

		return true;
	},

	checkIp4: function(str) {
		if (parseIp4(str) === null)
			return _('Invalid IPv4 address');

		return true;
	},

	inCidr4: function(ip, cidr) {
		var ipNum = parseIp4(ip);
		var info = cidr4Info(cidr);
		if (ipNum === null || !info)
			return false;

		var mask = info.prefix === 0 ? 0 : (0xffffffff << (32 - info.prefix)) >>> 0;
		return ((ipNum & mask) >>> 0) === info.net;
	},

	checkRemark: function(str) {
		if (str === null || str === undefined)
			return true;

		var cleaned = String(str).trim().replace(/[\x00-\x1f\x7f]/g, '');
		if (Array.from(cleaned).length > 64)
			return _('Remark must be 64 characters or fewer');

		return true;
	},

	displayName: function(dev) {
		if (dev && typeof dev.name === 'string' && dev.name.length > 0)
			return dev.name;

		return _('Unknown device');
	},

	connLabel: function(conn) {
		switch (conn) {
		case 'wired':
			return _('Wired');
		case 'wifi-2.4g':
			return '2.4G';
		case 'wifi-5g':
			return '5G';
		case 'wifi-6g':
			return '6G';
		case 'wifi':
			return 'Wi-Fi';
		default:
			return '-';
		}
	},

	errorText: function(code, detail) {
		var msg;

		switch (code) {
		case 'E_INVALID_MAC':
			msg = _('Invalid MAC address');
			break;
		case 'E_INVALID_IP':
			msg = _('Invalid IPv4 address');
			break;
		case 'E_IP_OUT_OF_SUBNET':
			msg = _('IP address is outside the LAN subnet');
			break;
		case 'E_IP_RESERVED':
			msg = _('IP address is reserved (network, broadcast, or router address)');
			break;
		case 'E_IP_STATIC_CONFLICT':
			msg = _('IP address is already assigned to another static lease');
			break;
		case 'E_STATIC_SHARED':
			msg = _('This static lease is shared by multiple MAC addresses; please edit it on the DHCP and DNS page');
			break;
		case 'E_STATIC_FOREIGN':
			msg = _('This static lease was not created by Client Manager. Delete it anyway?');
			break;
		case 'E_DEVICE_NO_NETWORK':
			msg = _('Cannot determine which LAN network this device belongs to');
			break;
		case 'E_INVALID_REMARK':
			msg = _('Remark must be 64 characters or fewer');
			break;
		case 'E_INVALID_RATE':
			msg = _('Rate limit must be between 0.1 and 10000 Mbps, or empty for unlimited');
			break;
		case 'E_SELF_BLOCK':
			msg = _('Cannot block the device you are currently using');
			break;
		case 'E_ROUTER_BLOCK':
			msg = _('Cannot block the router itself');
			break;
		case 'E_HW_OFFLOAD':
			msg = _('Rate limiting is unavailable while hardware flow offloading is enabled');
			break;
		case 'E_NO_SHAPER':
			msg = _('Rate limiting is unavailable because required tc/IFB kernel support is missing');
			break;
		case 'E_NOT_WIFI':
			msg = _('This device is not currently connected via Wi-Fi');
			break;
		case 'E_HOSTAPD':
			msg = _('Failed to communicate with Wi-Fi service (hostapd)');
			break;
		case 'E_APPLY_FAILED':
			msg = _('Settings were saved, but applying network rules failed');
			break;
		case 'E_INTERNAL':
			msg = _('Internal backend error');
			break;
		case 'W_IP_IN_USE':
			msg = _('This IP address is currently used by another online device');
			break;
		case 'W_IP_OUTSIDE_POOL':
			msg = _('IP address is outside the DHCP pool range (still allowed)');
			break;
		case 'W_PORT_BUSY':
			msg = _('Some ports already have another traffic control qdisc (e.g. SQM) and were skipped');
			break;
		case 'W_ALLOWLIST':
			msg = _('One or more Wi-Fi networks use an allow-list MAC filter; Wi-Fi blocking may conflict with it');
			break;
		case 'W_HW_OFFLOAD_STATS':
			msg = _('Hardware flow offloading is enabled: rate limiting is unavailable and speed statistics may be lower than actual');
			break;
		default:
			msg = _('Unexpected error') + ': ' + String(code || '');
			break;
		}

		if (detail !== null && detail !== undefined && String(detail).length > 0)
			return msg + ': ' + String(detail);

		return msg;
	}
});
