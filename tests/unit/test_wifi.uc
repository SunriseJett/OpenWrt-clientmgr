'use strict';

import { readfile, dirname } from 'fs';
import { eq, ok, done } from 't';
import { fakesys } from 'fakesys';
import {
	BAN_MS, apIfaces, clients, ban, unban, kick, allowListConflicts
} from 'clientmgr.wifi';

let fixDir = dirname(sourcepath(0)) + '/../fixtures/';
function loadJson(name) {
	return json(readfile(fixDir + name));
}
function loadLines(name) {
	return filter(split(trim(readfile(fixDir + name)), '\n'), l => length(trim(l)) > 0);
}

eq(BAN_MS, 2000000000, 'BAN_MS constant');

let hostapdObjs = loadLines('wifi_ubus_list_hostapd.txt');
let statusPhy0 = loadJson('wifi_hostapd_get_status_phy0.json');
let statusPhy1 = loadJson('wifi_hostapd_get_status_phy1.json');
let clientsPhy0 = loadJson('wifi_hostapd_get_clients_phy0.json');
let clientsPhy1 = loadJson('wifi_hostapd_get_clients_phy1.json');
let wirelessUci = loadJson('wifi_wireless.uci.json');

let fs = fakesys({
	ubusList: hostapdObjs,
	uci: { wireless: wirelessUci },
	ubus: {
		'hostapd.phy0-ap0 get_status': statusPhy0,
		'hostapd.phy1-ap0 get_status': statusPhy1,
		'hostapd.phy0-ap0 get_clients': clientsPhy0,
		'hostapd.phy1-ap0 get_clients': clientsPhy1
	}
});

// apIfaces
let ifs = apIfaces(fs);
eq(length(ifs), 2, 'discovers two hostapd AP interfaces');
eq(map(ifs, i => i.band), ['2.4g', '5g'], 'maps freq to 2.4g and 5g');
eq(ifs[0].ifname, 'phy0-ap0', 'phy0 ifname');
eq(ifs[0].macfilter, 'disable', 'phy0 macfilter disable');
eq(ifs[1].macfilter, 'allow', 'phy1 macfilter allow');
eq(ifs[1].maclist, ['02:00:00:00:00:0a'], 'phy1 maclist normalized lowercase');

// clients
let cl = clients(fs, ifs);
eq(cl['02:00:00:00:00:0a'], { band: '5g', signal: -55, obj: 'hostapd.phy1-ap0' }, '5g client parsed');
eq(cl['02:00:00:00:00:0b'], { band: '2.4g', signal: -62, obj: 'hostapd.phy0-ap0' }, '2.4g client parsed');

// ban across all AP interfaces
let br = ban(fs, ifs, '02:00:00:00:00:0a');
eq(br, { ok: true, failed: [] }, 'ban succeeds on all interfaces');
eq(
	length(filter(fs.calls, c => c[0] == 'ubus' && c[2] == 'del_client' && c[3].ban_time == 2000000000)),
	2,
	'ban calls del_client with BAN_MS on both interfaces'
);

// unban across all AP interfaces
let ur = unban(fs, ifs, '02:00:00:00:00:0a');
eq(ur, { ok: true, failed: [] }, 'unban succeeds on all interfaces');
eq(
	length(filter(fs.calls, c => c[0] == 'ubus' && c[2] == 'del_client' && c[3].ban_time == 0 && c[3].addr == '02:00:00:00:00:0a')),
	2,
	'unban calls del_client with ban_time 0 on both interfaces'
);

// kick: offline/non-wifi client -> E_NOT_WIFI
eq(kick(fs, ifs, '02:00:00:00:00:77').code, 'E_NOT_WIFI', 'kick returns E_NOT_WIFI for non-wifi MAC');

// kick: connected wifi client -> only calls del_client on its associated AP
let beforeCalls = length(fs.calls);
let kr = kick(fs, ifs, '02:00:00:00:00:0b');
eq(kr, { ok: true }, 'kick succeeds for associated client');
let kickDelCalls = filter(slice(fs.calls, beforeCalls), c => c[0] == 'ubus' && c[2] == 'del_client');
eq(length(kickDelCalls), 1, 'kick only calls del_client on one interface');
eq(kickDelCalls[0][1], 'hostapd.phy0-ap0', 'kick targets associated AP');
eq(kickDelCalls[0][3].ban_time, 0, 'kick uses ban_time 0');

// allowListConflicts
eq(allowListConflicts(ifs, '02:00:00:00:00:0a'), ['Home-5G'], 'detects allowlist conflict');
eq(allowListConflicts(ifs, '02:00:00:00:00:0b'), [], 'no conflict when MAC not in allowlist');

// Partial ubus failure: failing iface goes into failed[], remaining ifaces still called
let fsPartial = fakesys({
	ubusList: hostapdObjs,
	uci: { wireless: wirelessUci },
	ubus: {
		'hostapd.phy0-ap0 get_status': statusPhy0,
		'hostapd.phy1-ap0 get_status': statusPhy1,
		'hostapd.phy0-ap0 del_client': { res: null, err: 'Not found' },
		'hostapd.phy1-ap0 del_client': { res: {}, err: null }
	}
});
let ifsP = apIfaces(fsPartial);
let brP = ban(fsPartial, ifsP, '02:00:00:00:00:0a');
eq(brP.ok, false, 'ban returns ok=false on partial failure');
eq(brP.failed, ['hostapd.phy0-ap0'], 'failed interface reported');
eq(
	length(filter(fsPartial.calls, c => c[0] == 'ubus' && c[2] == 'del_client')),
	2,
	'remaining interface still executed despite first failing'
);

// 6GHz band + explicit ifname match + space-separated maclist
let fs6g = fakesys({
	ubusList: ['hostapd.wlan6'],
	uci: {
		wireless: {
			w6: {
				'.type': 'wifi-iface',
				ifname: 'wlan6',
				mode: 'ap',
				ssid: 'Home-6G',
				macfilter: 'allow',
				maclist: 'AA:BB:CC:DD:EE:01 aa:bb:cc:dd:ee:02'
			}
		}
	},
	ubus: {
		'hostapd.wlan6 get_status': { freq: 6175, ssid: 'Home-6G' }
	}
});
let ifs6 = apIfaces(fs6g);
eq(ifs6[0].band, '6g', 'freq >= 5950 maps to 6g');
eq(ifs6[0].macfilter, 'allow', 'matches wireless section by explicit ifname');
eq(ifs6[0].maclist, ['aa:bb:cc:dd:ee:01', 'aa:bb:cc:dd:ee:02'], 'parses space-separated maclist');

done();
