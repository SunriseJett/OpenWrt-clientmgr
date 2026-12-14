'use strict';
'require view';
'require rpc';
'require ui';
'require poll';
'require request';
'require dom';
'require clientmgr.util as util';

var STORAGE_INTERVAL_KEY = 'clientmgr.interval';
var VALID_INTERVALS = [1, 2, 5, 0];
var SUCCESS_CLS = 'success';

var callStatus = rpc.declare({
	object: 'luci.clientmgr',
	method: 'status'
});

var callDevices = rpc.declare({
	object: 'luci.clientmgr',
	method: 'devices'
});

var callSetRemark = rpc.declare({
	object: 'luci.clientmgr',
	method: 'set_remark',
	params: ['mac', 'remark']
});

var callSetStatic = rpc.declare({
	object: 'luci.clientmgr',
	method: 'set_static',
	params: ['mac', 'ip', 'force']
});

var callClearStatic = rpc.declare({
	object: 'luci.clientmgr',
	method: 'clear_static',
	params: ['mac', 'delete_foreign']
});

var callSetBlock = rpc.declare({
	object: 'luci.clientmgr',
	method: 'set_block',
	params: ['mac', 'blocked', 'self_mac']
});

var callSetLimit = rpc.declare({
	object: 'luci.clientmgr',
	method: 'set_limit',
	params: ['mac', 'dl_mbps', 'ul_mbps']
});

var callReconnect = rpc.declare({
	object: 'luci.clientmgr',
	method: 'reconnect',
	params: ['mac']
});

var callClearAll = rpc.declare({
	object: 'luci.clientmgr',
	method: 'clear_all',
	params: ['remove_static']
});

function fmt(tpl) {
	var args = Array.prototype.slice.call(arguments, 1);
	var idx = 0;
	return String(tpl).replace(/%[sd]/g, function() {
		var val = args[idx++];
		return val !== undefined && val !== null ? String(val) : '';
	});
}

function normalizeClientIp(ip) {
	if (typeof ip !== 'string')
		return null;

	var s = ip.trim().toLowerCase();
	if (!s)
		return null;

	if (s.indexOf('::ffff:') === 0)
		s = s.slice(7);

	return s;
}

function isWifiConn(conn) {
	return typeof conn === 'string' && conn.indexOf('wifi') === 0;
}

function collectWarnings(res) {
	var list = [];
	var seen = Object.create(null);

	function pushList(arr) {
		if (!Array.isArray(arr))
			return;

		for (var i = 0; i < arr.length; i++) {
			var item = arr[i];
			var code = typeof item === 'string' ? item : (item && item.code);
			var detail = (item && typeof item === 'object' && item.detail) ? String(item.detail) : '';
			if (!code)
				continue;

			var key = code + '|' + detail;
			if (!seen[key]) {
				seen[key] = true;
				list.push({ code: code, detail: detail });
			}
		}
	}

	if (res && typeof res === 'object') {
		pushList(res.warnings);
		if (res.data && typeof res.data === 'object')
			pushList(res.data.warnings);
	}

	return list;
}

function unwrapRpc(res) {
	if (!res || typeof res !== 'object') {
		return {
			ok: false,
			code: 'E_INTERNAL',
			detail: _('Empty response from router'),
			data: {},
			warnings: []
		};
	}

	if (res.ok === true) {
		return {
			ok: true,
			data: (res.data && typeof res.data === 'object') ? res.data : {},
			warnings: collectWarnings(res)
		};
	}

	return {
		ok: false,
		code: res.code || 'E_INTERNAL',
		detail: res.detail ? String(res.detail) : '',
		data: (res.data && typeof res.data === 'object') ? res.data : {},
		warnings: collectWarnings(res)
	};
}

function rpcErrorDetail(err) {
	if (!err)
		return _('Request failed');
	if (typeof err === 'string')
		return err;
	if (err.message)
		return String(err.message);
	return String(err);
}

function readSavedInterval() {
	try {
		var raw = window.localStorage.getItem(STORAGE_INTERVAL_KEY);
		if (raw !== null) {
			var val = Number(raw);
			if (VALID_INTERVALS.indexOf(val) >= 0)
				return val;
		}
	} catch (e) {
		// Ignore localStorage access errors
	}
	return 2;
}

function saveInterval(val) {
	try {
		window.localStorage.setItem(STORAGE_INTERVAL_KEY, String(val));
	} catch (e) {
		// Ignore localStorage access errors
	}
}

function fetchWhoami() {
	return request.get(L.url('admin/network/clientmgr/whoami')).then(function(res) {
		if (!res || !res.ok)
			return null;

		return Promise.resolve(res.json()).then(function(data) {
			if (data && typeof data.ip === 'string')
				return normalizeClientIp(data.ip);
			return null;
		});
	}).catch(function() {
		return null;
	});
}

return view.extend({
	handleSaveApply: null,
	handleSave: null,
	handleReset: null,

	load: function() {
		return Promise.all([
			callStatus().then(unwrapRpc).catch(function(err) {
				return { ok: false, code: 'E_INTERNAL', detail: rpcErrorDetail(err), data: {}, warnings: [] };
			}),
			callDevices().then(unwrapRpc).catch(function(err) {
				return { ok: false, code: 'E_INTERNAL', detail: rpcErrorDetail(err), data: {}, warnings: [] };
			}),
			fetchWhoami()
		]);
	},

	initState: function(statusRes, devicesRes, selfIp) {
		this.statusData = (statusRes && statusRes.ok) ? statusRes.data : {
			features: {},
			offload: {},
			warnings: [],
			networks: [],
			macfilter_allow: []
		};
		this.devices = [];
		this.prevCounters = Object.create(null);
		this.rates = Object.create(null);
		this.selfIp = selfIp;
		this.selfMac = null;

		this.searchQuery = '';
		this.sortKey = 'default';
		this.sortAsc = true;
		this.refreshInterval = readSavedInterval();
		this.pollFailing = false;
		this.pollMsgEl = null;
		this.pollInFlight = false;
		this.busyMacs = Object.create(null);

		this.initialError = null;
		if (devicesRes && devicesRes.ok) {
			this.ingestDevices(devicesRes.data);
		} else if (devicesRes) {
			this.initialError = util.errorText(devicesRes.code, devicesRes.detail);
		}

		if (statusRes && !statusRes.ok && !this.initialError) {
			this.initialError = util.errorText(statusRes.code, statusRes.detail);
		}
	},

	resolveSelfMac: function() {
		if (!this.selfIp) {
			this.selfMac = null;
			return;
		}

		for (var i = 0; i < this.devices.length; i++) {
			var d = this.devices[i];
			if (d.ip && normalizeClientIp(d.ip) === this.selfIp) {
				this.selfMac = d.mac;
				return;
			}
			if (Array.isArray(d.ip6)) {
				for (var j = 0; j < d.ip6.length; j++) {
					if (normalizeClientIp(d.ip6[j]) === this.selfIp) {
						this.selfMac = d.mac;
						return;
					}
				}
			}
		}

		this.selfMac = null;
	},

	ingestDevices: function(data) {
		var list = (data && Array.isArray(data.devices)) ? data.devices : [];
		var nowMs = (data && typeof data.now_ms === 'number' && Number.isFinite(data.now_ms))
			? data.now_ms : Date.now();

		var nextPrev = Object.create(null);
		var nextRates = Object.create(null);

		for (var i = 0; i < list.length; i++) {
			var d = list[i];
			if (!d || !d.mac)
				continue;

			var prev = this.prevCounters[d.mac] || null;
			var dlCur = (typeof d.dl_bytes === 'number' && Number.isFinite(d.dl_bytes))
				? { bytes: d.dl_bytes, t: nowMs } : null;
			var ulCur = (typeof d.ul_bytes === 'number' && Number.isFinite(d.ul_bytes))
				? { bytes: d.ul_bytes, t: nowMs } : null;

			if (!d.online) {
				nextRates[d.mac] = { dl: null, ul: null };
			} else {
				nextRates[d.mac] = {
					dl: dlCur ? util.rate(prev ? prev.dl : null, dlCur) : null,
					ul: ulCur ? util.rate(prev ? prev.ul : null, ulCur) : null
				};
			}

			nextPrev[d.mac] = { dl: dlCur, ul: ulCur };
		}

		this.devices = list;
		this.prevCounters = nextPrev;
		this.rates = nextRates;
		this.resolveSelfMac();
	},

	getShaperDisabledReason: function() {
		var offload = (this.statusData && this.statusData.offload) || {};
		var features = (this.statusData && this.statusData.features) || {};

		if (offload.hw === true)
			return util.errorText('E_HW_OFFLOAD');

		if (features.ifb === false || features.flower === false || features.shaper === false)
			return util.errorText('E_NO_SHAPER');

		return null;
	},

	showMultiNetworkColumn: function() {
		var nets = (this.statusData && Array.isArray(this.statusData.networks))
			? this.statusData.networks : [];
		if (nets.length > 1)
			return true;

		var seen = Object.create(null);
		var count = 0;
		for (var i = 0; i < this.devices.length; i++) {
			var n = this.devices[i].network;
			if (n && !seen[n]) {
				seen[n] = true;
				count++;
				if (count > 1)
					return true;
			}
		}

		return false;
	},

	renderStatusAlerts: function() {
		if (!this.statusAlertsEl)
			return;

		var items = [];
		var seen = Object.create(null);

		function addItem(code, detail) {
			var key = code + '|' + (detail || '');
			if (seen[key])
				return;
			seen[key] = true;
			items.push(util.errorText(code, detail));
		}

		var st = this.statusData || {};
		var offload = st.offload || {};
		var features = st.features || {};

		if (Array.isArray(st.warnings)) {
			for (var i = 0; i < st.warnings.length; i++) {
				var w = st.warnings[i];
				if (typeof w === 'string')
					addItem(w, '');
				else if (w && w.code)
					addItem(w.code, w.detail || '');
			}
		}

		if (offload.hw === true && !seen['W_HW_OFFLOAD_STATS|']) {
			var hasHwWarn = false;
			for (var k in seen) {
				if (k.indexOf('W_HW_OFFLOAD_STATS|') === 0) {
					hasHwWarn = true;
					break;
				}
			}
			if (!hasHwWarn)
				addItem('W_HW_OFFLOAD_STATS', '');
		}

		if (!offload.hw && (features.ifb === false || features.flower === false || features.shaper === false)) {
			addItem('E_NO_SHAPER', '');
		}

		if (Array.isArray(st.macfilter_allow) && st.macfilter_allow.length > 0) {
			var hasAllowWarn = false;
			for (var ak in seen) {
				if (ak.indexOf('W_ALLOWLIST|') === 0) {
					hasAllowWarn = true;
					break;
				}
			}
			if (!hasAllowWarn)
				addItem('W_ALLOWLIST', st.macfilter_allow.join(', '));
		}

		dom.content(this.statusAlertsEl, items.map(function(text) {
			return E('div', { 'class': 'alert-message warning' }, text);
		}));
	},

	showPollError: function(message) {
		if (this.pollMsgEl && this.pollMsgEl.isConnected) {
			this.pollMsgEl.textContent = message;
			return;
		}
		if (this.pollFailing)
			return;

		this.pollFailing = true;
		this.pollMsgEl = E('p', {}, message);
		ui.addNotification(null, this.pollMsgEl, 'error');
	},

	markPollSuccess: function() {
		this.pollFailing = false;
		if (this.pollMsgEl && this.pollMsgEl.isConnected) {
			var alertEl = this.pollMsgEl.closest('.alert-message');
			if (alertEl && alertEl.parentNode)
				alertEl.parentNode.removeChild(alertEl);
		}
		this.pollMsgEl = null;
	},

	showNotice: function(level, text, extraNodes) {
		var cls = level === 'error' ? 'error'
			: (level === 'warning' ? 'warning' : 'info');
		var body = [E('p', {}, text)];

		if (Array.isArray(extraNodes) && extraNodes.length > 0)
			body.push(E('div', {}, extraNodes));

		ui.addNotification(null, body, cls);
	},

	showWarningsNotice: function(warnings) {
		if (!Array.isArray(warnings) || warnings.length === 0)
			return;

		var parts = warnings.map(function(w) {
			return util.errorText(w.code, w.detail);
		});
		this.showToast('warning', parts.join(' · '));
	},

	showToast: function(level, text, durationMs) {
		var cls = level === 'error' ? 'error'
			: (level === 'warning' ? 'warning' : SUCCESS_CLS);
		var timeout = (typeof durationMs === 'number' && durationMs > 0)
			? durationMs
			: ((level === 'error' || level === 'warning') ? 4500 : 2800);

		if (typeof ui.addTimeLimitedNotification === 'function')
			ui.addTimeLimitedNotification(null, E('p', {}, text), timeout, cls);
		else
			ui.addNotification(null, E('p', {}, text), cls);
	},

	refreshStatus: function() {
		var self = this;
		return callStatus().then(unwrapRpc).then(function(res) {
			if (res.ok) {
				self.statusData = res.data;
				self.renderStatusAlerts();
			}
		}).catch(function() {
			// Ignore background status refresh error; main table remains usable
		});
	},

	pollDevices: function() {
		if (this.pollInFlight)
			return Promise.resolve();

		var self = this;
		this.pollInFlight = true;

		return callDevices().then(unwrapRpc).then(function(res) {
			if (!res.ok) {
				self.showPollError(util.errorText(res.code, res.detail));
				return;
			}

			self.markPollSuccess();
			self.ingestDevices(res.data);
			self.updateTabTitles();
			self.renderTable();
		}).catch(function(err) {
			self.showPollError(util.errorText('E_INTERNAL', rpcErrorDetail(err)));
		}).finally(function() {
			self.pollInFlight = false;
		});
	},

	applyPollSchedule: function() {
		if (this.pollFn) {
			poll.remove(this.pollFn);
			this.pollFn = null;
		}

		if (this.refreshInterval > 0) {
			this.pollFn = L.bind(this.pollDevices, this);
			poll.add(this.pollFn, this.refreshInterval);
		}
	},

	handleIntervalChange: function(ev) {
		var val = Number(ev.target.value);
		if (VALID_INTERVALS.indexOf(val) < 0)
			val = 2;

		this.refreshInterval = val;
		saveInterval(val);
		this.applyPollSchedule();
	},

	handleSearchInput: function(ev) {
		this.searchQuery = String(ev.target.value || '').trim().toLowerCase();
		this.renderTable();
	},

	handleSort: function(key) {
		if (this.sortKey === key) {
			this.sortAsc = !this.sortAsc;
		} else {
			this.sortKey = key;
			this.sortAsc = (key === 'name' || key === 'ip');
		}
		this.renderTable();
	},

	partitionCounts: function() {
		var counts = { online: 0, offline: 0, blocked: 0 };
		for (var i = 0; i < this.devices.length; i++) {
			var d = this.devices[i];
			if (d.blocked)
				counts.blocked++;
			else if (d.online)
				counts.online++;
			else
				counts.offline++;
		}
		return counts;
	},

	updateTabTitles: function() {
		if (!this.sectionEl)
			return;

		var counts = this.partitionCounts();
		var meta = {
			online: { label: _('Online'), count: counts.online },
			offline: { label: _('Offline'), count: counts.offline },
			blocked: { label: _('Blocked'), count: counts.blocked }
		};

		var items = this.sectionEl.querySelectorAll('.cbi-tabmenu > li[data-tab]');
		for (var i = 0; i < items.length; i++) {
			var li = items[i];
			var id = li.getAttribute('data-tab');
			var info = meta[id];
			if (!info)
				continue;

			var title = info.label + ' (' + info.count + ')';
			if (li.firstElementChild)
				li.firstElementChild.textContent = title;

			var pane = this.sectionEl.querySelector('.cm-tabgroup > div[data-tab="' + id + '"]');
			if (pane)
				pane.setAttribute('data-tab-title', title);
		}
	},

	filteredAndSortedDevices: function(tab) {
		var t = tab || 'online';
		var q = this.searchQuery;
		var list = this.devices.filter(function(d) {
			if (t === 'blocked') {
				if (!d.blocked)
					return false;
			} else if (t === 'offline') {
				if (d.blocked || d.online)
					return false;
			} else {
				if (d.blocked || !d.online)
					return false;
			}

			if (!q)
				return true;

			var fields = [
				util.displayName(d),
				d.name || '',
				d.remark || '',
				d.hostname || '',
				d.ip || '',
				d.mac || '',
				d.network || ''
			];
			if (Array.isArray(d.ip6))
				fields = fields.concat(d.ip6);

			for (var i = 0; i < fields.length; i++) {
				if (String(fields[i]).toLowerCase().indexOf(q) >= 0)
					return true;
			}
			return false;
		});

		var self = this;
		var key = this.sortKey;
		if (t !== 'online' && (key === 'dl' || key === 'ul'))
			key = 'default';
		var dir = this.sortAsc ? 1 : -1;

		list.sort(function(a, b) {
			if (key === 'default') {
				if (a.online !== b.online)
					return a.online ? -1 : 1;

				var aIp = a.ip ? util.parseIp4(a.ip) : null;
				var bIp = b.ip ? util.parseIp4(b.ip) : null;
				if (aIp !== null && bIp !== null && aIp !== bIp)
					return aIp - bIp;
				if (aIp !== null && bIp === null)
					return -1;
				if (aIp === null && bIp !== null)
					return 1;
				return String(a.mac || '').localeCompare(String(b.mac || ''));
			}

			if (key === 'name') {
				var an = util.displayName(a).toLowerCase();
				var bn = util.displayName(b).toLowerCase();
				if (an !== bn)
					return an < bn ? -dir : dir;
				return String(a.mac || '').localeCompare(String(b.mac || ''));
			}

			if (key === 'ip') {
				var ai = a.ip ? util.parseIp4(a.ip) : null;
				var bi = b.ip ? util.parseIp4(b.ip) : null;
				if (ai === null && bi === null)
					return String(a.mac || '').localeCompare(String(b.mac || ''));
				if (ai === null)
					return 1;
				if (bi === null)
					return -1;
				if (ai !== bi)
					return (ai - bi) * dir;
				return String(a.mac || '').localeCompare(String(b.mac || ''));
			}

			if (key === 'dl' || key === 'ul') {
				var ar = self.rates[a.mac] ? self.rates[a.mac][key] : null;
				var br = self.rates[b.mac] ? self.rates[b.mac][key] : null;
				if (ar === null && br === null)
					return String(a.mac || '').localeCompare(String(b.mac || ''));
				if (ar === null)
					return 1;
				if (br === null)
					return -1;
				if (ar !== br)
					return (ar - br) * dir;
				return String(a.mac || '').localeCompare(String(b.mac || ''));
			}

			return 0;
		});

		return list;
	},

	sortIndicator: function(key) {
		if (this.sortKey !== key)
			return '';
		return this.sortAsc ? ' ▲' : ' ▼';
	},

	renderTable: function() {
		this.renderTableFor('online');
		this.renderTableFor('offline');
		this.renderTableFor('blocked');
	},

	renderTableFor: function(tab) {
		var tableEl = this.tables && this.tables[tab];
		if (!tableEl)
			return;

		var self = this;
		var showNet = this.showMultiNetworkColumn();
		var rows = this.filteredAndSortedDevices(tab);

		var headerCells = [
			E('th', {
				'class': 'th cm-sortable',
				'click': function() { self.handleSort('name'); }
			}, _('Name') + this.sortIndicator('name'))
		];

		if (showNet) {
			headerCells.push(E('th', { 'class': 'th' }, _('Network')));
		}

		if (tab === 'online') {
			headerCells.push(E('th', { 'class': 'th' }, _('Connection')));
		}

		headerCells.push(
			E('th', {
				'class': 'th cm-sortable',
				'click': function() { self.handleSort('ip'); }
			}, _('IP Address') + this.sortIndicator('ip')),
			E('th', { 'class': 'th' }, _('MAC Address'))
		);

		if (tab === 'online') {
			headerCells.push(
				E('th', {
					'class': 'th cm-sortable',
					'click': function() { self.handleSort('dl'); }
				}, '↓ ' + _('Download') + this.sortIndicator('dl')),
				E('th', {
					'class': 'th cm-sortable',
					'click': function() { self.handleSort('ul'); }
				}, '↑ ' + _('Upload') + this.sortIndicator('ul'))
			);
		}

		headerCells.push(
			E('th', { 'class': 'th' }, _('Status')),
			E('th', { 'class': 'th cbi-section-actions' }, _('Actions'))
		);

		var tableRows = [
			E('tr', { 'class': 'tr table-titles' }, headerCells)
		];

		if (rows.length === 0) {
			var emptyText;
			if (tab === 'blocked')
				emptyText = this.searchQuery ? _('No matching blocked devices found.') : _('No blocked devices.');
			else if (tab === 'offline')
				emptyText = this.searchQuery ? _('No matching offline devices found.') : _('No offline devices.');
			else
				emptyText = this.searchQuery ? _('No matching online devices found.') : _('No online devices.');

			tableRows.push(E('tr', { 'class': 'tr placeholder' }, [
				E('td', {
					'class': 'td',
					'colspan': String(headerCells.length)
				}, E('em', {}, emptyText))
			]));
			dom.content(tableEl, tableRows);
			return;
		}

		for (var i = 0; i < rows.length; i++) {
			tableRows.push(this.renderDeviceRow(rows[i], showNet, tab, i));
		}

		dom.content(tableEl, tableRows);
	},

	renderDeviceRow: function(dev, showNet, tab, index) {
		var self = this;
		var isSelf = !!(this.selfMac && dev.mac === this.selfMac);
		var isRouter = !!dev.is_router;
		var isBusy = !!this.busyMacs[dev.mac];
		var r = this.rates[dev.mac] || { dl: null, ul: null };

		var rowClass = 'tr cbi-rowstyle-' + (index % 2 + 1);

		// Name cell
		var nameTitle = '';
		if (dev.remark && dev.hostname && dev.hostname !== dev.remark)
			nameTitle = fmt(_('Hostname: %s'), dev.hostname);

		var nameCell = E('td', { 'class': 'td', 'data-title': _('Name') }, [
			E('span', { 'title': nameTitle || null }, util.displayName(dev))
		]);

		// Connection cell (online tab)
		var connCell = null;
		if (tab === 'online') {
			var connText = dev.online ? util.connLabel(dev.conn) : _('Offline');
			var connTitle = '';
			if (dev.online && typeof dev.signal === 'number') {
				connTitle = fmt(_('Signal: %d dBm'), dev.signal);
				connText += ' (' + dev.signal + ' dBm)';
			}

			connCell = E('td', { 'class': 'td nowrap', 'data-title': _('Connection'), 'title': connTitle || null }, connText);
		}

		// IP cell
		var ipPrimary = dev.ip || (Array.isArray(dev.ip6) && dev.ip6.length > 0 ? dev.ip6[0] : '-');
		var ipNodes = [ipPrimary];
		if (dev.static) {
			ipNodes.push(' ');
			ipNodes.push(E('span', {
				'title': dev.static.shared ? _('Static IP (shared lease)') : _('Static IP')
			}, '📌'));
		}
		var ipCell = E('td', { 'class': 'td nowrap cm-nowrap', 'data-title': _('IP Address') }, ipNodes);

		// MAC cell
		var macCell = E('td', { 'class': 'td nowrap cm-nowrap', 'data-title': _('MAC Address') },
			String(dev.mac || '').toUpperCase());

		// Speed cells (online tab)
		var dlCell = null;
		var ulCell = null;
		if (tab === 'online') {
			dlCell = E('td', { 'class': 'td nowrap', 'data-title': _('Download') },
				dev.online ? util.formatRate(r.dl) : '-');
			ulCell = E('td', { 'class': 'td nowrap', 'data-title': _('Upload') },
				dev.online ? util.formatRate(r.ul) : '-');
		}

		// Status badges
		var badges = [];
		if (isSelf) {
			badges.push(E('span', { 'class': 'ifacebadge' }, _('This device')));
		}
		if (dev.blocked) {
			badges.push(E('span', { 'class': 'ifacebadge' }, _('Blocked')));
		}
		if (dev.dl_mbps !== null && dev.dl_mbps !== undefined ||
			dev.ul_mbps !== null && dev.ul_mbps !== undefined) {
			var dlLabel = (dev.dl_mbps !== null && dev.dl_mbps !== undefined) ? String(dev.dl_mbps) : '∞';
			var ulLabel = (dev.ul_mbps !== null && dev.ul_mbps !== undefined) ? String(dev.ul_mbps) : '∞';
			badges.push(E('span', {
				'class': 'ifacebadge',
				'title': _('Download / Upload limit (Mbps)')
			}, fmt(_('Limit %s/%s'), dlLabel, ulLabel)));
		}

		var statusNodes = [];
		for (var bi = 0; bi < badges.length; bi++) {
			if (bi > 0)
				statusNodes.push(' ');
			statusNodes.push(badges[bi]);
		}

		var statusCell = E('td', { 'class': 'td', 'data-title': _('Status') },
			statusNodes.length > 0 ? statusNodes : '-');

		// Action buttons
		var blockDisabled = isBusy || (!dev.blocked && (isSelf || isRouter));
		var blockTitle = '';
		if (!dev.blocked && isSelf)
			blockTitle = util.errorText('E_SELF_BLOCK');
		else if (!dev.blocked && isRouter)
			blockTitle = util.errorText('E_ROUTER_BLOCK');

		var blockBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button ' + (dev.blocked ? 'cbi-button-positive' : 'cbi-button-negative'),
			'disabled': blockDisabled ? 'disabled' : null,
			'title': blockTitle || null,
			'click': function() { self.handleToggleBlock(dev); }
		}, dev.blocked ? _('Unblock') : _('Block'));

		var editBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-edit',
			'disabled': isBusy ? 'disabled' : null,
			'click': function() { self.openEditModal(dev); }
		}, _('Edit'));

		var actionButtons = [editBtn, blockBtn];
		if (tab === 'online') {
			var canReconnect = dev.online && isWifiConn(dev.conn);
			var reconnectTitle = canReconnect
				? _('Disconnect this Wi-Fi device so it reconnects')
				: _('Only available for online Wi-Fi devices');

			actionButtons.push(E('button', {
				'type': 'button',
				'class': 'cbi-button cbi-button-neutral',
				'disabled': (isBusy || !canReconnect) ? 'disabled' : null,
				'title': reconnectTitle,
				'click': function() { self.handleReconnect(dev); }
			}, _('Reconnect')));
		}

		var actionsCell = E('td', { 'class': 'td cbi-section-table-cell nowrap cbi-section-actions', 'data-title': _('Actions') },
			E('div', {}, actionButtons));

		var cells = [nameCell];
		if (showNet)
			cells.push(E('td', { 'class': 'td nowrap', 'data-title': _('Network') }, dev.network || '-'));
		if (connCell)
			cells.push(connCell);
		cells.push(ipCell, macCell);
		if (dlCell && ulCell)
			cells.push(dlCell, ulCell);
		cells.push(statusCell, actionsCell);

		return E('tr', { 'class': rowClass }, cells);
	},

	handleToggleBlock: function(dev) {
		var self = this;
		var targetBlocked = !dev.blocked;

		if (targetBlocked) {
			var metaParts = [String(dev.mac || '').toUpperCase()];
			if (dev.ip)
				metaParts.push(dev.ip);

			var modalBody = [
				E('p', {}, [
					E('strong', {}, util.displayName(dev)),
					E('br'),
					metaParts.join(' · ')
				]),
				E('p', {},
					_('Block this device? Its Wi-Fi will be disconnected and all internet and router access will be blocked. You can unblock it anytime from the Blocked tab.'))
			];

			if (this.selfMac === null) {
				modalBody.push(E('div', { 'class': 'alert-message warning' },
					_('Unable to identify your current device. Please confirm this is not the device you are currently using before blocking.')));
			}

			modalBody.push(E('div', { 'class': 'right' }, [
				E('button', {
					'type': 'button',
					'class': 'cbi-button cbi-button-neutral',
					'click': ui.hideModal
				}, _('Cancel')),
				' ',
				E('button', {
					'type': 'button',
					'class': 'cbi-button cbi-button-negative important',
					'click': function() {
						ui.hideModal();
						self.executeToggleBlock(dev, true);
					}
				}, _('Confirm'))
			]));

			ui.showModal(_('Confirm Block'), modalBody);
			return;
		}

		this.executeToggleBlock(dev, false);
	},

	executeToggleBlock: function(dev, blocked) {
		var self = this;
		this.busyMacs[dev.mac] = true;
		this.renderTable();

		return callSetBlock(dev.mac, blocked, this.selfMac || '').then(unwrapRpc).then(function(res) {
			if (!res.ok) {
				self.showToast('error', util.errorText(res.code, res.detail));
				return;
			}

			if (res.warnings && res.warnings.length > 0) {
				self.showWarningsNotice(res.warnings);
			} else {
				self.showToast('success', blocked
					? fmt(_('Blocked %s'), util.displayName(dev))
					: fmt(_('Unblocked %s'), util.displayName(dev)));
			}

			return self.pollDevices();
		}).catch(function(err) {
			self.showToast('error', util.errorText('E_INTERNAL', rpcErrorDetail(err)));
		}).finally(function() {
			delete self.busyMacs[dev.mac];
			self.renderTable();
		});
	},

	handleReconnect: function(dev) {
		var self = this;
		this.busyMacs[dev.mac] = true;
		this.renderTable();

		return callReconnect(dev.mac).then(unwrapRpc).then(function(res) {
			if (!res.ok) {
				self.showToast('error', util.errorText(res.code, res.detail));
				return;
			}

			self.showToast('success', fmt(_('Reconnect requested for %s'), util.displayName(dev)));
			return self.pollDevices();
		}).catch(function(err) {
			self.showToast('error', util.errorText('E_INTERNAL', rpcErrorDetail(err)));
		}).finally(function() {
			delete self.busyMacs[dev.mac];
			self.renderTable();
		});
	},

	validateStaticIpForDevice: function(dev, ipStr) {
		var trimmed = String(ipStr || '').trim();
		var ipCheck = util.checkIp4(trimmed);
		if (ipCheck !== true)
			return { ok: false, error: ipCheck, warning: null };

		var nets = (this.statusData && Array.isArray(this.statusData.networks))
			? this.statusData.networks : [];

		var matchedNet = null;
		if (dev.network) {
			for (var i = 0; i < nets.length; i++) {
				if (nets[i].name === dev.network) {
					matchedNet = nets[i];
					break;
				}
			}
			if (matchedNet && matchedNet.cidr4 && !util.inCidr4(trimmed, matchedNet.cidr4)) {
				return { ok: false, error: util.errorText('E_IP_OUT_OF_SUBNET'), warning: null };
			}
		}

		if (!matchedNet && nets.length > 0) {
			for (var j = 0; j < nets.length; j++) {
				if (nets[j].cidr4 && util.inCidr4(trimmed, nets[j].cidr4)) {
					matchedNet = nets[j];
					break;
				}
			}
			if (!matchedNet) {
				return { ok: false, error: util.errorText('E_IP_OUT_OF_SUBNET'), warning: null };
			}
		}

		if (matchedNet && matchedNet.cidr4) {
			var info = util.cidr4Info(matchedNet.cidr4);
			var ipNum = util.parseIp4(trimmed);
			if (info && ipNum !== null) {
				if (info.prefix < 31 && (ipNum === info.net || ipNum === info.bcast)) {
					return { ok: false, error: util.errorText('E_IP_RESERVED'), warning: null };
				}
				if (matchedNet.ip4 && trimmed === matchedNet.ip4) {
					return { ok: false, error: util.errorText('E_IP_RESERVED'), warning: null };
				}
			}
		}

		for (var k = 0; k < this.devices.length; k++) {
			var other = this.devices[k];
			if (other.mac !== dev.mac && other.static && other.static.ip === trimmed) {
				return { ok: false, error: util.errorText('E_IP_STATIC_CONFLICT'), warning: null };
			}
		}

		var warnings = [];
		if (matchedNet && matchedNet.cidr4 && matchedNet.pool &&
			typeof matchedNet.pool.start === 'number' && typeof matchedNet.pool.limit === 'number') {
			var poolInfo = util.cidr4Info(matchedNet.cidr4);
			var num = util.parseIp4(trimmed);
			if (poolInfo && num !== null) {
				var poolStart = poolInfo.net + matchedNet.pool.start;
				var poolEnd = poolStart + matchedNet.pool.limit - 1;
				if (num < poolStart || num > poolEnd)
					warnings.push(util.errorText('W_IP_OUTSIDE_POOL'));
			}
		}

		for (var m = 0; m < this.devices.length; m++) {
			var o = this.devices[m];
			if (o.mac !== dev.mac && o.online && o.ip === trimmed) {
				warnings.push(util.errorText('W_IP_IN_USE'));
				break;
			}
		}

		return {
			ok: true,
			error: null,
			warning: warnings.length > 0 ? warnings.join(' · ') : null
		};
	},

	openEditModal: function(dev, draft) {
		var self = this;
		var isSharedStatic = !!(dev.static && dev.static.shared);
		var shaperReason = this.getShaperDisabledReason();

		var state = draft || {
			origRemark: dev.remark || '',
			remark: dev.remark || '',
			origHasStatic: !!dev.static,
			origStaticIp: (dev.static && dev.static.ip) ? dev.static.ip : '',
			staticEnabled: !!dev.static,
			staticIp: (dev.static && dev.static.ip) ? dev.static.ip : (dev.ip || ''),
			origDl: (dev.dl_mbps !== null && dev.dl_mbps !== undefined) ? String(dev.dl_mbps) : '',
			origUl: (dev.ul_mbps !== null && dev.ul_mbps !== undefined) ? String(dev.ul_mbps) : '',
			dl: (dev.dl_mbps !== null && dev.dl_mbps !== undefined) ? String(dev.dl_mbps) : '',
			ul: (dev.ul_mbps !== null && dev.ul_mbps !== undefined) ? String(dev.ul_mbps) : '',
			error: ''
		};

		var modalErrorEl = E('div');
		var remarkErrEl = E('div', { 'class': 'cbi-value-description cm-field-msg cm-field-error' });
		var ipFeedbackEl = E('div', { 'class': 'cbi-value-description cm-field-msg' });
		var dlErrEl = E('div', { 'class': 'cbi-value-description cm-field-msg cm-field-error' });
		var ulErrEl = E('div', { 'class': 'cbi-value-description cm-field-msg cm-field-error' });

		var remarkInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'value': state.remark,
			'placeholder': dev.hostname || _('Optional custom name'),
			'maxlength': '128'
		});

		var staticCheck = E('input', {
			'type': 'checkbox',
			'checked': state.staticEnabled ? 'checked' : null,
			'disabled': isSharedStatic ? 'disabled' : null
		});

		var staticIpInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'value': state.staticIp,
			'placeholder': '192.168.1.x',
			'disabled': (isSharedStatic || !state.staticEnabled) ? 'disabled' : null
		});

		var dlInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'value': state.dl,
			'placeholder': _('Unlimited'),
			'disabled': shaperReason ? 'disabled' : null,
			'title': shaperReason || null
		});

		var ulInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'value': state.ul,
			'placeholder': _('Unlimited'),
			'disabled': shaperReason ? 'disabled' : null,
			'title': shaperReason || null
		});

		var saveBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-positive important'
		}, _('Save'));

		var cancelBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-neutral',
			'click': ui.hideModal
		}, _('Cancel'));

		var saving = false;

		function renderModalError(msg) {
			state.error = msg || '';
			if (!state.error) {
				dom.content(modalErrorEl, []);
				return;
			}
			dom.content(modalErrorEl, [
				E('div', { 'class': 'alert-message error' }, state.error)
			]);
		}

		function validateAll() {
			state.remark = remarkInput.value;
			state.staticEnabled = !!staticCheck.checked;
			state.staticIp = staticIpInput.value;
			state.dl = dlInput.value;
			state.ul = ulInput.value;

			staticIpInput.disabled = isSharedStatic || !state.staticEnabled;

			var valid = true;

			// Remark
			var remarkCheck = util.checkRemark(state.remark);
			remarkInput.classList.toggle('cbi-input-invalid', remarkCheck !== true);
			if (remarkCheck !== true) {
				dom.content(remarkErrEl, remarkCheck);
				valid = false;
			} else {
				dom.content(remarkErrEl, '');
			}

			// Static IP
			if (isSharedStatic) {
				staticIpInput.classList.remove('cbi-input-invalid');
				dom.content(ipFeedbackEl, E('span', { 'class': 'cm-field-warn' }, util.errorText('E_STATIC_SHARED')));
			} else if (state.staticEnabled) {
				var ipRes = self.validateStaticIpForDevice(dev, state.staticIp);
				staticIpInput.classList.toggle('cbi-input-invalid', !ipRes.ok);
				if (!ipRes.ok) {
					dom.content(ipFeedbackEl, E('span', { 'class': 'cm-field-error' }, ipRes.error));
					valid = false;
				} else if (ipRes.warning) {
					dom.content(ipFeedbackEl, E('span', { 'class': 'cm-field-warn' }, ipRes.warning));
				} else {
					dom.content(ipFeedbackEl, '');
				}
			} else if (dev.static && !dev.static.owned) {
				staticIpInput.classList.remove('cbi-input-invalid');
				dom.content(ipFeedbackEl, E('span', {},
					_('Unchecking will ask to confirm deleting this pre-existing static lease.')));
			} else {
				staticIpInput.classList.remove('cbi-input-invalid');
				dom.content(ipFeedbackEl, '');
			}

			// Rate limits (only validate when shaper is available)
			if (!shaperReason) {
				var dlCheck = util.checkMbps(state.dl);
				dlInput.classList.toggle('cbi-input-invalid', dlCheck !== true);
				if (dlCheck !== true) {
					dom.content(dlErrEl, dlCheck);
					valid = false;
				} else {
					dom.content(dlErrEl, '');
				}

				var ulCheck = util.checkMbps(state.ul);
				ulInput.classList.toggle('cbi-input-invalid', ulCheck !== true);
				if (ulCheck !== true) {
					dom.content(ulErrEl, ulCheck);
					valid = false;
				} else {
					dom.content(ulErrEl, '');
				}
			} else {
				dlInput.classList.remove('cbi-input-invalid');
				ulInput.classList.remove('cbi-input-invalid');
				dom.content(dlErrEl, '');
				dom.content(ulErrEl, '');
			}

			saveBtn.disabled = saving || !valid;
			return valid;
		}

		remarkInput.addEventListener('input', validateAll);
		staticCheck.addEventListener('change', validateAll);
		staticIpInput.addEventListener('input', validateAll);
		dlInput.addEventListener('input', validateAll);
		ulInput.addEventListener('input', validateAll);

		function runSaveSequence(opts) {
			opts = opts || {};
			if (saving)
				return;
			if (!validateAll())
				return;

			saving = true;
			saveBtn.disabled = true;
			cancelBtn.disabled = true;
			renderModalError('');

			var collectedWarnings = [];
			var staticSaved = !!opts.staticSaved;
			var forceStatic = !!opts.forceStatic;
			var deleteForeign = !!opts.deleteForeign;

			var p = Promise.resolve();

			// Step 1: Remark
			var nextRemark = state.remark.trim();
			if (nextRemark !== state.origRemark) {
				p = p.then(function() {
					return callSetRemark(dev.mac, nextRemark).then(unwrapRpc).then(function(res) {
						if (!res.ok)
							throw { rpcFail: res };
						state.origRemark = nextRemark;
						state.remark = nextRemark;
						collectedWarnings = collectedWarnings.concat(res.warnings);
					});
				});
			}

			// Step 2: Static IP
			if (!isSharedStatic) {
				var nextIp = state.staticIp.trim();
				if (state.staticEnabled && (!state.origHasStatic || state.origStaticIp !== nextIp)) {
					p = p.then(function() {
						return callSetStatic(dev.mac, nextIp, forceStatic).then(unwrapRpc).then(function(res) {
							if (!res.ok) {
								if (res.code === 'W_IP_IN_USE' && !forceStatic)
									throw { needConfirmInUse: true };
								throw { rpcFail: res };
							}
							state.origHasStatic = true;
							state.origStaticIp = nextIp;
							staticSaved = true;
							collectedWarnings = collectedWarnings.concat(res.warnings);
						});
					});
				} else if (!state.staticEnabled && state.origHasStatic) {
					p = p.then(function() {
						return callClearStatic(dev.mac, deleteForeign).then(unwrapRpc).then(function(res) {
							if (!res.ok) {
								if (res.code === 'E_STATIC_FOREIGN' && !deleteForeign)
									throw { needConfirmForeign: true };
								throw { rpcFail: res };
							}
							state.origHasStatic = false;
							state.origStaticIp = '';
							collectedWarnings = collectedWarnings.concat(res.warnings);
						});
					});
				}
			}

			// Step 3: Rate limits
			var nextDl = state.dl.trim();
			var nextUl = state.ul.trim();
			if (!shaperReason && (nextDl !== state.origDl || nextUl !== state.origUl)) {
				p = p.then(function() {
					return callSetLimit(dev.mac, nextDl, nextUl).then(unwrapRpc).then(function(res) {
						if (!res.ok)
							throw { rpcFail: res };
						state.origDl = nextDl;
						state.origUl = nextUl;
						collectedWarnings = collectedWarnings.concat(res.warnings);
					});
				});
			}

			p.then(function() {
				saving = false;
				ui.hideModal();

				if (staticSaved) {
					var extra = [];
					if (dev.online && isWifiConn(dev.conn)) {
						extra.push(E('button', {
							'type': 'button',
							'class': 'cbi-button cbi-button-action',
							'click': function(ev) {
								var alertEl = ev.currentTarget && ev.currentTarget.closest('.alert-message');
								if (alertEl && alertEl.parentNode)
									alertEl.parentNode.removeChild(alertEl);
								self.handleReconnect(dev);
							}
						}, _('Reconnect now')));
					}
					var msg = _('Static IP saved. It will take effect after the device reconnects or its DHCP lease expires.');
					if (collectedWarnings.length > 0) {
						msg += ' ' + collectedWarnings.map(function(w) {
							return util.errorText(w.code, w.detail);
						}).join(' · ');
					}
					if (extra.length > 0) {
						self.showNotice(collectedWarnings.length > 0 ? 'warning' : 'notice', msg, extra);
					} else {
						self.showToast(collectedWarnings.length > 0 ? 'warning' : 'success', msg, 4000);
					}
				} else if (collectedWarnings.length > 0) {
					self.showWarningsNotice(collectedWarnings);
				} else {
					self.showToast('success', fmt(_('Saved settings for %s'), util.displayName(dev)));
				}

				return self.pollDevices();
			}).catch(function(err) {
				saving = false;
				cancelBtn.disabled = false;

				if (err && err.needConfirmInUse) {
					ui.showModal(_('IP Address In Use'), [
						E('p', {}, util.errorText('W_IP_IN_USE')),
						E('p', {}, _('Assign this IP address anyway?')),
						E('div', { 'class': 'right' }, [
							E('button', {
								'type': 'button',
								'class': 'cbi-button cbi-button-neutral',
								'click': function() {
									self.openEditModal(dev, state);
								}
							}, _('Cancel')),
							' ',
							E('button', {
								'type': 'button',
								'class': 'cbi-button cbi-button-positive important',
								'click': function() {
									self.openEditModal(dev, state);
									// Trigger retry with force=true after modal re-opens
									self.continueEditSave(dev, state, { forceStatic: true, staticSaved: staticSaved });
								}
							}, _('Assign Anyway'))
						])
					]);
					return;
				}

				if (err && err.needConfirmForeign) {
					ui.showModal(_('Delete Static Lease'), [
						E('p', {}, util.errorText('E_STATIC_FOREIGN')),
						E('div', { 'class': 'right' }, [
							E('button', {
								'type': 'button',
								'class': 'cbi-button cbi-button-neutral',
								'click': function() {
									self.openEditModal(dev, state);
								}
							}, _('Cancel')),
							' ',
							E('button', {
								'type': 'button',
								'class': 'cbi-button cbi-button-negative important',
								'click': function() {
									self.openEditModal(dev, state);
									self.continueEditSave(dev, state, { deleteForeign: true, staticSaved: staticSaved });
								}
							}, _('Delete'))
						])
					]);
					return;
				}

				var errMsg;
				if (err && err.rpcFail) {
					errMsg = util.errorText(err.rpcFail.code, err.rpcFail.detail);
				} else {
					errMsg = util.errorText('E_INTERNAL', rpcErrorDetail(err));
				}

				renderModalError(errMsg);
				validateAll();
			});
		}

		this._activeEditSave = runSaveSequence;
		saveBtn.addEventListener('click', function() { runSaveSequence(); });

		var shaperHintNode = shaperReason
			? E('div', { 'class': 'cbi-value-description cm-field-warn' }, shaperReason)
			: null;

		var clearExistingLimitBtn = null;
		if (shaperReason && (state.origDl !== '' || state.origUl !== '')) {
			clearExistingLimitBtn = E('button', {
				'type': 'button',
				'class': 'cbi-button cbi-button-neutral',
				'style': 'margin-top: 6px;',
				'click': function() {
					callSetLimit(dev.mac, '', '').then(unwrapRpc).then(function(res) {
						if (!res.ok) {
							renderModalError(util.errorText(res.code, res.detail));
							return;
						}
						state.origDl = '';
						state.origUl = '';
						state.dl = '';
						state.ul = '';
						dlInput.value = '';
						ulInput.value = '';
						if (clearExistingLimitBtn && clearExistingLimitBtn.parentNode)
							clearExistingLimitBtn.parentNode.removeChild(clearExistingLimitBtn);
						self.pollDevices();
					}).catch(function(err) {
						renderModalError(util.errorText('E_INTERNAL', rpcErrorDetail(err)));
					});
				}
			}, _('Clear existing rate limit'));
		}

		var body = [
			modalErrorEl,
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Remark')),
				E('div', { 'class': 'cbi-value-field' }, [
					remarkInput,
					remarkErrEl
				])
			]),
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Static IPv4')),
				E('div', { 'class': 'cbi-value-field' }, [
					E('label', {}, [
						staticCheck,
						' ',
						_('Assign static IPv4 address')
					]),
					E('div', { 'style': 'margin-top: 6px;' }, [staticIpInput]),
					ipFeedbackEl
				])
			]),
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Download limit (Mbps)')),
				E('div', { 'class': 'cbi-value-field' }, [
					dlInput,
					dlErrEl
				])
			]),
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Upload limit (Mbps)')),
				E('div', { 'class': 'cbi-value-field' }, [
					ulInput,
					ulErrEl,
					shaperHintNode || '',
					clearExistingLimitBtn || ''
				])
			]),
			E('div', { 'class': 'right' }, [
				cancelBtn,
				' ',
				saveBtn
			])
		];

		renderModalError(state.error);
		validateAll();

		ui.showModal(
			fmt(_('Edit Device — %s (%s)'), util.displayName(dev), String(dev.mac || '').toUpperCase()),
			body
		);
	},

	continueEditSave: function(dev, state, opts) {
		if (typeof this._activeEditSave === 'function')
			this._activeEditSave(opts);
	},

	openClearAllModal: function() {
		var self = this;
		var removeStaticCheck = E('input', { 'type': 'checkbox' });
		var errEl = E('div');

		var confirmBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-negative important'
		}, _('Clear all rules'));

		var cancelBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-neutral',
			'click': ui.hideModal
		}, _('Cancel'));

		confirmBtn.addEventListener('click', function() {
			confirmBtn.disabled = true;
			cancelBtn.disabled = true;
			dom.content(errEl, []);

			var removeStatic = !!removeStaticCheck.checked;
			callClearAll(removeStatic).then(unwrapRpc).then(function(res) {
				if (!res.ok) {
					dom.content(errEl, E('div', { 'class': 'alert-message error' },
						util.errorText(res.code, res.detail)));
					confirmBtn.disabled = false;
					cancelBtn.disabled = false;
					return;
				}

				ui.hideModal();
				self.prevCounters = Object.create(null);
				self.rates = Object.create(null);

				var removed = (res.data && typeof res.data.removed_static === 'number')
					? res.data.removed_static : 0;
				var msg = removeStatic
					? fmt(_('All rules cleared. Removed %d static leases created by Client Manager.'), removed)
					: _('All rules cleared. Device remarks were kept.');
				self.showToast('success', msg, 3500);

				return Promise.all([self.refreshStatus(), self.pollDevices()]);
			}).catch(function(err) {
				dom.content(errEl, E('div', { 'class': 'alert-message error' },
					util.errorText('E_INTERNAL', rpcErrorDetail(err))));
				confirmBtn.disabled = false;
				cancelBtn.disabled = false;
			});
		});

		ui.showModal(_('Clear All Rules'), [
			errEl,
			E('p', {}, _('This will remove all blocking rules, rate limits, traffic counters, and Wi-Fi bans managed by Client Manager. Device remarks will be preserved.')),
			E('p', {}, [
				E('label', {}, [
					removeStaticCheck,
					' ',
					_('Also delete static DHCP leases created by Client Manager')
				])
			]),
			E('div', { 'class': 'right' }, [
				cancelBtn,
				' ',
				confirmBtn
			])
		]);
	},

	render: function(results) {
		this.initState(results[0], results[1], results[2]);

		this.statusAlertsEl = E('div', { 'class': 'cm-alerts' });
		this.tables = {
			online: E('table', { 'class': 'table cbi-section-table' }),
			offline: E('table', { 'class': 'table cbi-section-table' }),
			blocked: E('table', { 'class': 'table cbi-section-table' })
		};

		var searchInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'placeholder': _('Search name, IP, or MAC...'),
			'input': L.bind(this.handleSearchInput, this)
		});

		var intervalSelect = E('select', {
			'class': 'cbi-input-select',
			'change': L.bind(this.handleIntervalChange, this)
		}, [
			E('option', { 'value': '1', 'selected': this.refreshInterval === 1 ? 'selected' : null }, _('Refresh: 1s')),
			E('option', { 'value': '2', 'selected': this.refreshInterval === 2 ? 'selected' : null }, _('Refresh: 2s')),
			E('option', { 'value': '5', 'selected': this.refreshInterval === 5 ? 'selected' : null }, _('Refresh: 5s')),
			E('option', { 'value': '0', 'selected': this.refreshInterval === 0 ? 'selected' : null }, _('Refresh: Paused'))
		]);

		var refreshNowBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-neutral',
			'click': ui.createHandlerFn(this, 'pollDevices')
		}, _('Refresh'));

		var clearAllBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-negative',
			'click': L.bind(this.openClearAllModal, this)
		}, _('Clear all rules'));

		var styleEl = E('style', {}, [
			'.cm-alerts:empty { display: none; }',
			'.cbi-section-node-tabbed > .cm-toolbar { display: flex; flex-direction: row; flex-wrap: wrap; align-items: center; gap: var(--control-gap, .5rem); padding: var(--field-gap, .75rem) var(--section-inset, 1rem) 0; margin: 0; }',
			'.cm-toolbar-spacer { flex: 1 1 auto; }',
			'.cbi-section-node-tabbed > .cm-toolbar > input { width: auto; min-width: 15em; margin: 0; }',
			'.cbi-section-node-tabbed > .cm-toolbar > select { width: auto; margin: 0; }',
			'.cm-tabgroup > [data-tab-active="false"] { display: none; }',
			'.cm-sortable { cursor: pointer; user-select: none; }',
			'.cm-nowrap { white-space: nowrap; overflow-wrap: normal; }',
			'.cm-field-msg:empty { display: none; }',
			'.cm-field-error { color: #c53030; }',
			'.cm-field-warn { color: #b7791f; }'
		].join('\n'));

		var paneOnline = E('div', {
			'data-tab': 'online',
			'data-tab-title': _('Online'),
			'data-tab-active': 'false'
		}, [this.tables.online]);

		var paneOffline = E('div', {
			'data-tab': 'offline',
			'data-tab-title': _('Offline'),
			'data-tab-active': 'false'
		}, [this.tables.offline]);

		var paneBlocked = E('div', {
			'data-tab': 'blocked',
			'data-tab-title': _('Blocked'),
			'data-tab-active': 'false'
		}, [this.tables.blocked]);

		var groupEl = E('div', {
			'class': 'cbi-section-node cbi-section-node-tabbed cm-tabgroup',
			'data-tab-group': '0'
		}, [
			E('div', { 'class': 'cm-toolbar' }, [
				searchInput,
				E('span', { 'class': 'cm-toolbar-spacer' }),
				intervalSelect,
				refreshNowBtn,
				clearAllBtn
			]),
			paneOnline,
			paneOffline,
			paneBlocked
		]);

		this.sectionEl = E('div', { 'class': 'cbi-section' }, [groupEl]);

		this.renderStatusAlerts();
		if (this.initialError)
			this.showPollError(this.initialError);
		this.renderTable();
		this.applyPollSchedule();

		ui.tabs.initTabGroup([paneOnline, paneOffline, paneBlocked]);
		this.updateTabTitles();

		return E('div', { 'class': 'cbi-map' }, [
			styleEl,
			E('h2', { 'name': 'content' }, _('Client Manager')),
			E('div', { 'class': 'cbi-map-descr' },
				_('View connected LAN devices, set custom remarks and static IPv4 leases, block access, or limit internet speeds.')),
			this.statusAlertsEl,
			this.sectionEl
		]);
	}
});
