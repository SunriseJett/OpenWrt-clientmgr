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
		this.activeTab = 'online';
		this.sortKey = 'default';
		this.sortAsc = true;
		this.refreshInterval = readSavedInterval();
		this.pollFailing = false;
		this.pollBannerVisible = false;
		this.pollBannerDismissed = false;
		this.pollBannerMessage = '';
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
			return E('div', { 'class': 'alert-message warning cm-banner' }, [
				E('span', {}, text)
			]);
		}));
	},

	showPollError: function(message) {
		this.pollBannerMessage = message;

		if (this.pollFailing) {
			if (this.pollBannerVisible && !this.pollBannerDismissed)
				this.renderPollBanner();
			return;
		}

		this.pollFailing = true;
		this.pollBannerDismissed = false;
		this.pollBannerVisible = true;
		this.renderPollBanner();
	},

	markPollSuccess: function() {
		this.pollFailing = false;
		this.pollBannerDismissed = false;
	},

	dismissPollBanner: function() {
		this.pollBannerVisible = false;
		this.pollBannerDismissed = true;
		this.renderPollBanner();
	},

	renderPollBanner: function() {
		if (!this.pollBannerEl)
			return;

		if (!this.pollBannerVisible || !this.pollBannerMessage) {
			dom.content(this.pollBannerEl, []);
			return;
		}

		dom.content(this.pollBannerEl, [
			E('div', { 'class': 'alert-message error cm-banner cm-banner-dismissible' }, [
				E('span', { 'class': 'cm-banner-text' }, this.pollBannerMessage),
				E('button', {
					'type': 'button',
					'class': 'cbi-button cbi-button-neutral cm-banner-close',
					'click': L.bind(this.dismissPollBanner, this)
				}, _('Dismiss'))
			])
		]);
	},

	showNotice: function(level, text, extraNodes) {
		if (!this.noticeEl)
			return;

		var self = this;
		var cls = level === 'error' ? 'error' : (level === 'warning' ? 'warning' : 'notice');
		var children = [
			E('span', { 'class': 'cm-banner-text' }, text)
		];

		if (Array.isArray(extraNodes)) {
			for (var i = 0; i < extraNodes.length; i++)
				children.push(extraNodes[i]);
		}

		children.push(E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-neutral cm-banner-close',
			'click': function() {
				dom.content(self.noticeEl, []);
			}
		}, _('Dismiss')));

		dom.content(this.noticeEl, [
			E('div', { 'class': 'alert-message ' + cls + ' cm-banner cm-banner-dismissible cm-inline-notice' }, children)
		]);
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
		if (!this.toastContainerEl)
			return;

		var cls = level === 'error' ? 'cm-toast-error'
			: (level === 'warning' ? 'cm-toast-warning'
				: (level === 'info' ? 'cm-toast-info' : 'cm-toast-success'));
		var icon = level === 'error' ? '✕'
			: (level === 'warning' ? '!'
				: (level === 'info' ? 'i' : '✓'));
		var timeout = (typeof durationMs === 'number' && durationMs > 0)
			? durationMs
			: ((level === 'error' || level === 'warning') ? 4500 : 2800);

		var toastEl = E('div', { 'class': 'cm-toast ' + cls }, [
			E('span', { 'class': 'cm-toast-icon', 'aria-hidden': 'true' }, icon),
			E('span', { 'class': 'cm-toast-text' }, text)
		]);

		var removed = false;
		var timer = null;
		function dismiss() {
			if (removed)
				return;
			removed = true;
			if (timer)
				clearTimeout(timer);
			toastEl.classList.remove('cm-toast-show');
			setTimeout(function() {
				if (toastEl.parentNode)
					toastEl.parentNode.removeChild(toastEl);
			}, 260);
		}

		toastEl.addEventListener('click', dismiss);
		this.toastContainerEl.appendChild(toastEl);
		if (typeof window.requestAnimationFrame === 'function') {
			window.requestAnimationFrame(function() {
				toastEl.classList.add('cm-toast-show');
			});
		} else {
			toastEl.classList.add('cm-toast-show');
		}
		timer = setTimeout(dismiss, timeout);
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
			self.renderSummary();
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

	switchTab: function(tab) {
		if (tab !== 'online' && tab !== 'offline' && tab !== 'blocked')
			tab = 'online';
		if (this.activeTab === tab)
			return;

		this.activeTab = tab;
		this.renderTabs();
		this.renderTable();
	},

	renderTabs: function() {
		if (!this.tabMenuEl)
			return;

		var self = this;
		var counts = this.partitionCounts();
		var tabs = [
			{ id: 'online', label: _('Online'), count: counts.online },
			{ id: 'offline', label: _('Offline'), count: counts.offline },
			{ id: 'blocked', label: _('Blocked'), count: counts.blocked }
		];

		dom.content(this.tabMenuEl, tabs.map(function(t) {
			var isActive = self.activeTab === t.id;
			var countCls = 'cm-tab-count' + (t.id === 'blocked' && t.count > 0 ? ' cm-tab-count-blocked' : '');
			return E('li', {
				'class': isActive ? 'cbi-tab' : 'cbi-tab-disabled'
			}, [
				E('a', {
					'href': '#',
					'click': function(ev) {
						ev.preventDefault();
						self.switchTab(t.id);
					}
				}, [
					document.createTextNode(t.label),
					E('span', { 'class': countCls }, String(t.count))
				])
			]);
		}));
	},

	filteredAndSortedDevices: function() {
		var tab = this.activeTab || 'online';
		var q = this.searchQuery;
		var list = this.devices.filter(function(d) {
			if (tab === 'blocked') {
				if (!d.blocked)
					return false;
			} else if (tab === 'offline') {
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
		if (tab !== 'online' && (key === 'dl' || key === 'ul'))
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

	renderSummary: function() {
		this.renderTabs();

		if (!this.summaryEl)
			return;

		var counts = this.partitionCounts();
		dom.content(this.summaryEl, fmt(_('Online: %d · Offline: %d · Blocked: %d'),
			counts.online, counts.offline, counts.blocked));
	},

	sortIndicator: function(key) {
		if (this.sortKey !== key)
			return '';
		return this.sortAsc ? ' ▲' : ' ▼';
	},

	renderTable: function() {
		if (!this.tableEl)
			return;

		var self = this;
		var tab = this.activeTab || 'online';
		var showNet = this.showMultiNetworkColumn();
		var rows = this.filteredAndSortedDevices();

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
			E('th', { 'class': 'th right' }, _('Actions'))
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
					'class': 'td center cm-empty-cell',
					'colspan': String(headerCells.length)
				}, emptyText)
			]));
			dom.content(this.tableEl, tableRows);
			return;
		}

		for (var i = 0; i < rows.length; i++) {
			tableRows.push(this.renderDeviceRow(rows[i], showNet, tab));
		}

		dom.content(this.tableEl, tableRows);
	},

	renderDeviceRow: function(dev, showNet, tab) {
		var self = this;
		var isSelf = !!(this.selfMac && dev.mac === this.selfMac);
		var isRouter = !!dev.is_router;
		var isBusy = !!this.busyMacs[dev.mac];
		var r = this.rates[dev.mac] || { dl: null, ul: null };

		var rowClasses = ['tr', 'cbi-section-table-row'];
		if (!dev.online)
			rowClasses.push('cm-row-offline');
		if (dev.blocked)
			rowClasses.push('cm-row-blocked');

		// Name cell
		var nameTitle = '';
		if (dev.remark && dev.hostname && dev.hostname !== dev.remark)
			nameTitle = fmt(_('Hostname: %s'), dev.hostname);

		var nameCell = E('td', { 'class': 'td', 'data-title': _('Name') }, [
			E('span', { 'class': 'cm-dev-name', 'title': nameTitle }, util.displayName(dev)),
			' ',
			E('button', {
				'type': 'button',
				'class': 'cm-icon-btn',
				'title': _('Edit'),
				'aria-label': _('Edit'),
				'click': function() { self.openEditModal(dev); }
			}, '✎')
		]);

		// Connection cell (online tab)
		var connCell = null;
		if (tab === 'online') {
			var connText = dev.online ? util.connLabel(dev.conn) : _('Offline');
			var connTitle = '';
			if (dev.online && typeof dev.signal === 'number')
				connTitle = fmt(_('Signal: %d dBm'), dev.signal);

			connCell = E('td', { 'class': 'td nowrap', 'data-title': _('Connection'), 'title': connTitle }, [
				E('span', {}, connText),
				(dev.online && typeof dev.signal === 'number')
					? E('span', { 'class': 'cm-signal' }, ' (' + dev.signal + ' dBm)')
					: ''
			]);
		}

		// IP cell
		var ipPrimary = dev.ip || (Array.isArray(dev.ip6) && dev.ip6.length > 0 ? dev.ip6[0] : '-');
		var ipNodes = [E('span', { 'class': 'cm-mono' }, ipPrimary)];
		if (dev.static) {
			ipNodes.push(' ');
			ipNodes.push(E('span', {
				'class': 'cm-pin',
				'title': dev.static.shared ? _('Static IP (shared lease)') : _('Static IP')
			}, '📌'));
		}
		var ipCell = E('td', { 'class': 'td nowrap', 'data-title': _('IP Address') }, ipNodes);

		// MAC cell
		var macCell = E('td', { 'class': 'td nowrap cm-mono', 'data-title': _('MAC Address') },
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
			badges.push(E('span', { 'class': 'cm-badge cm-badge-self' }, _('This device')));
		}
		if (dev.blocked) {
			badges.push(E('span', { 'class': 'cm-badge cm-badge-blocked' }, _('Blocked')));
		}
		if (dev.dl_mbps !== null && dev.dl_mbps !== undefined ||
			dev.ul_mbps !== null && dev.ul_mbps !== undefined) {
			var dlLabel = (dev.dl_mbps !== null && dev.dl_mbps !== undefined) ? String(dev.dl_mbps) : '∞';
			var ulLabel = (dev.ul_mbps !== null && dev.ul_mbps !== undefined) ? String(dev.ul_mbps) : '∞';
			badges.push(E('span', {
				'class': 'cm-badge cm-badge-limit',
				'title': _('Download / Upload limit (Mbps)')
			}, fmt(_('Limit %s/%s'), dlLabel, ulLabel)));
		}

		var statusCell = E('td', { 'class': 'td', 'data-title': _('Status') },
			badges.length > 0 ? badges : E('span', { 'class': 'cm-muted' }, '-'));

		// Action buttons
		var blockDisabled = isBusy || (!dev.blocked && (isSelf || isRouter));
		var blockTitle = '';
		if (!dev.blocked && isSelf)
			blockTitle = util.errorText('E_SELF_BLOCK');
		else if (!dev.blocked && isRouter)
			blockTitle = util.errorText('E_ROUTER_BLOCK');

		var blockBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button ' + (dev.blocked ? 'cbi-button-apply' : 'cbi-button-negative'),
			'disabled': blockDisabled ? 'disabled' : null,
			'title': blockTitle || null,
			'click': function() { self.handleToggleBlock(dev); }
		}, dev.blocked ? _('Unblock') : _('Block'));

		var editBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-action',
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

		var actionsCell = E('td', { 'class': 'td right nowrap cbi-section-actions', 'data-title': _('Actions') }, [
			E('div', { 'class': 'cm-actions' }, actionButtons)
		]);

		var cells = [nameCell];
		if (showNet)
			cells.push(E('td', { 'class': 'td nowrap', 'data-title': _('Network') }, dev.network || '-'));
		if (connCell)
			cells.push(connCell);
		cells.push(ipCell, macCell);
		if (dlCell && ulCell)
			cells.push(dlCell, ulCell);
		cells.push(statusCell, actionsCell);

		return E('tr', { 'class': rowClasses.join(' ') }, cells);
	},

	handleToggleBlock: function(dev) {
		var self = this;
		var targetBlocked = !dev.blocked;

		if (targetBlocked) {
			var metaParts = [String(dev.mac || '').toUpperCase()];
			if (dev.ip)
				metaParts.push(dev.ip);

			var modalBody = [
				E('div', { 'class': 'cm-confirm-box' }, [
					E('div', { 'class': 'cm-confirm-name' }, util.displayName(dev)),
					E('div', { 'class': 'cm-confirm-meta cm-mono' }, metaParts.join(' · '))
				]),
				E('p', { 'class': 'cm-confirm-desc' },
					_('Block this device? Its Wi-Fi will be disconnected and all internet and router access will be blocked. You can unblock it anytime from the Blocked tab.'))
			];

			if (this.selfMac === null) {
				modalBody.push(E('div', { 'class': 'cm-confirm-warn' },
					_('Unable to identify your current device. Please confirm this is not the device you are currently using before blocking.')));
			}

			modalBody.push(E('div', { 'class': 'right cm-modal-actions' }, [
				E('button', {
					'type': 'button',
					'class': 'cbi-button cbi-button-neutral',
					'click': ui.hideModal
				}, _('Cancel')),
				E('button', {
					'type': 'button',
					'class': 'cbi-button cbi-button-negative',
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

		var modalErrorEl = E('div', { 'class': 'cm-modal-error' });
		var remarkErrEl = E('div', { 'class': 'cm-field-error' });
		var ipFeedbackEl = E('div', { 'class': 'cm-field-feedback' });
		var dlErrEl = E('div', { 'class': 'cm-field-error' });
		var ulErrEl = E('div', { 'class': 'cm-field-error' });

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
			'class': 'cbi-button cbi-button-apply'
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
				E('div', { 'class': 'alert-message error cm-banner' }, state.error)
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
			if (remarkCheck !== true) {
				dom.content(remarkErrEl, remarkCheck);
				valid = false;
			} else {
				dom.content(remarkErrEl, '');
			}

			// Static IP
			if (isSharedStatic) {
				dom.content(ipFeedbackEl, E('span', { 'class': 'cm-field-warn' }, util.errorText('E_STATIC_SHARED')));
			} else if (state.staticEnabled) {
				var ipRes = self.validateStaticIpForDevice(dev, state.staticIp);
				if (!ipRes.ok) {
					dom.content(ipFeedbackEl, E('span', { 'class': 'cm-field-error' }, ipRes.error));
					valid = false;
				} else if (ipRes.warning) {
					dom.content(ipFeedbackEl, E('span', { 'class': 'cm-field-warn' }, ipRes.warning));
				} else {
					dom.content(ipFeedbackEl, '');
				}
			} else if (dev.static && !dev.static.owned) {
				dom.content(ipFeedbackEl, E('span', { 'class': 'cm-field-hint' },
					_('Unchecking will ask to confirm deleting this pre-existing static lease.')));
			} else {
				dom.content(ipFeedbackEl, '');
			}

			// Rate limits (only validate when shaper is available)
			if (!shaperReason) {
				var dlCheck = util.checkMbps(state.dl);
				if (dlCheck !== true) {
					dom.content(dlErrEl, dlCheck);
					valid = false;
				} else {
					dom.content(dlErrEl, '');
				}

				var ulCheck = util.checkMbps(state.ul);
				if (ulCheck !== true) {
					dom.content(ulErrEl, ulCheck);
					valid = false;
				} else {
					dom.content(ulErrEl, '');
				}
			} else {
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
							'class': 'cbi-button cbi-button-action cm-banner-action',
							'click': function() { self.handleReconnect(dev); }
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
						E('div', { 'class': 'right cm-modal-actions' }, [
							E('button', {
								'type': 'button',
								'class': 'cbi-button cbi-button-neutral',
								'click': function() {
									self.openEditModal(dev, state);
								}
							}, _('Cancel')),
							E('button', {
								'type': 'button',
								'class': 'cbi-button cbi-button-apply',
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
						E('div', { 'class': 'right cm-modal-actions' }, [
							E('button', {
								'type': 'button',
								'class': 'cbi-button cbi-button-neutral',
								'click': function() {
									self.openEditModal(dev, state);
								}
							}, _('Cancel')),
							E('button', {
								'type': 'button',
								'class': 'cbi-button cbi-button-negative',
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
					E('label', { 'class': 'cm-check-label' }, [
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
			E('div', { 'class': 'right cm-modal-actions' }, [
				cancelBtn,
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
		var errEl = E('div', { 'class': 'cm-modal-error' });

		var confirmBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-negative'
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
					dom.content(errEl, E('div', { 'class': 'alert-message error cm-banner' },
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
				dom.content(errEl, E('div', { 'class': 'alert-message error cm-banner' },
					util.errorText('E_INTERNAL', rpcErrorDetail(err))));
				confirmBtn.disabled = false;
				cancelBtn.disabled = false;
			});
		});

		ui.showModal(_('Clear All Rules'), [
			errEl,
			E('p', {}, _('This will remove all blocking rules, rate limits, traffic counters, and Wi-Fi bans managed by Client Manager. Device remarks will be preserved.')),
			E('p', {}, [
				E('label', { 'class': 'cm-check-label' }, [
					removeStaticCheck,
					' ',
					_('Also delete static DHCP leases created by Client Manager')
				])
			]),
			E('div', { 'class': 'right cm-modal-actions' }, [
				cancelBtn,
				confirmBtn
			])
		]);
	},

	render: function(results) {
		this.initState(results[0], results[1], results[2]);

		this.statusAlertsEl = E('div', { 'class': 'cm-status-alerts' });
		this.pollBannerEl = E('div', { 'class': 'cm-poll-banner' });
		this.noticeEl = E('div', { 'class': 'cm-notice-banner' });
		this.toastContainerEl = E('div', { 'class': 'cm-toast-container', 'role': 'status', 'aria-live': 'polite' });
		this.tabMenuEl = E('ul', { 'class': 'cbi-tabmenu cm-tabmenu' });
		this.summaryEl = E('span', { 'class': 'cm-summary' });
		this.tableEl = E('table', { 'class': 'table cbi-section-table cm-table' });

		var searchInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text cm-search',
			'placeholder': _('Search name, IP, or MAC...'),
			'input': L.bind(this.handleSearchInput, this)
		});

		var intervalSelect = E('select', {
			'class': 'cbi-input-select cm-interval',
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
			'.cbi-map > h2.cm-title { margin-bottom: 0 !important; }',
			'.cbi-map > .cbi-map-descr.cm-descr { margin: 14px 0 !important; padding: 0 24px !important; opacity: 0.85; line-height: 1.5; }',
			'.cm-status-alerts:empty, .cm-poll-banner:empty, .cm-notice-banner:empty { display: none; margin: 0; padding: 0; }',
			'.cbi-map .cbi-section.cm-section { margin-top: 0 !important; padding: 16px 24px 22px !important; box-sizing: border-box; }',
			'.cm-tabmenu { margin: 0 0 14px 0 !important; padding: 0 !important; }',
			'.cm-tabmenu > li { margin: 0 8px 0 0 !important; padding: 0 !important; height: auto !important; line-height: normal !important; border-radius: 6px !important; }',
			'.cm-tabmenu > li > a { display: inline-flex !important; align-items: center; gap: 6px; padding: 6px 14px !important; min-height: 0 !important; height: auto !important; line-height: 1.35 !important; font-size: 0.92em !important; }',
			'.cm-tab-count { display: inline-flex; align-items: center; justify-content: center; min-width: 18px; height: 17px; padding: 0 5px; border-radius: 999px; font-size: 0.78em; font-weight: 600; line-height: 1; background: rgba(128, 128, 128, 0.16); color: inherit; }',
			'.cm-tab-count-blocked { background: rgba(220, 38, 38, 0.14); color: #dc2626; }',
			'.cm-toolbar { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px; padding: 12px 16px; margin: 0 0 16px 0; border-radius: 8px; background: rgba(128, 128, 128, 0.06); }',
			'.cm-toolbar-left, .cm-toolbar-right { display: flex; flex-wrap: wrap; align-items: center; gap: 10px; }',
			'.cm-summary { font-weight: 600; margin-right: 6px; white-space: nowrap; }',
			'.cm-search { min-width: 210px; }',
			'.cm-interval { width: auto; }',
			'.cm-table-wrap { width: 100%; overflow-x: auto; }',
			'.cm-table { width: 100%; margin: 0; }',
			'.cm-table .th, .cm-table .td { padding: 11px 14px; vertical-align: middle; }',
			'.cm-table .cbi-section-table-row:hover { background: rgba(128, 128, 128, 0.04); }',
			'.cm-empty-cell { padding: 36px 16px !important; opacity: 0.7; }',
			'.cm-banner { display: flex; align-items: center; justify-content: space-between; gap: 12px; margin: 0 0 12px 0; padding: 12px 16px; border-radius: 8px; }',
			'.cm-inline-notice.alert-message.notice { background: #f8fafc; color: #1e293b; border: 1px solid #cbd5e1; box-shadow: 0 2px 6px rgba(15, 23, 42, 0.05); }',
			'.cm-banner-text { flex: 1 1 auto; }',
			'.cm-banner-action, .cm-banner-close { flex: 0 0 auto; }',
			'.cm-sortable { cursor: pointer; user-select: none; }',
			'.cm-row-offline { opacity: 0.65; }',
			'.cm-mono { font-family: monospace; }',
			'.cm-signal { font-size: 0.85em; opacity: 0.75; }',
			'.cm-muted { opacity: 0.6; }',
			'.cm-icon-btn { background: none; border: none; cursor: pointer; padding: 0 4px; color: inherit; opacity: 0.75; }',
			'.cm-icon-btn:hover { opacity: 1; }',
			'.cm-badge { display: inline-block; padding: 2px 7px; border-radius: 4px; font-size: 0.85em; margin: 1px 4px 1px 0; border: 1px solid currentColor; }',
			'.cm-badge-self { color: #2b6cb0; }',
			'.cm-badge-blocked { color: #c53030; font-weight: 600; }',
			'.cm-badge-limit { color: #b7791f; }',
			'.cm-actions { display: inline-flex; flex-wrap: nowrap; gap: 6px; }',
			'.cm-field-error { color: #c53030; font-size: 0.9em; margin-top: 4px; }',
			'.cm-field-warn { color: #b7791f; font-size: 0.9em; margin-top: 4px; }',
			'.cm-field-hint { opacity: 0.75; font-size: 0.9em; margin-top: 4px; }',
			'.cm-check-label { display: inline-flex; align-items: center; gap: 6px; cursor: pointer; }',
			'.cm-confirm-box { padding: 12px 14px; border-radius: 8px; background: rgba(128, 128, 128, 0.08); border: 1px solid rgba(128, 128, 128, 0.18); margin-bottom: 12px; }',
			'.cm-confirm-name { font-weight: 600; font-size: 1.05em; margin-bottom: 4px; }',
			'.cm-confirm-meta { font-size: 0.9em; opacity: 0.8; }',
			'.cm-confirm-desc { margin: 0 0 12px 0; line-height: 1.55; }',
			'.cm-confirm-warn { padding: 10px 12px; border-radius: 6px; margin-bottom: 12px; background: rgba(217, 119, 6, 0.12); border: 1px solid rgba(217, 119, 6, 0.35); color: #b45309; font-size: 0.92em; line-height: 1.45; }',
			'.cm-modal-actions { display: flex; justify-content: flex-end; align-items: center; gap: 8px; margin-top: 16px; }',
			'.cm-toast-container { position: fixed; top: 24px; right: 24px; z-index: 10050; display: flex; flex-direction: column; align-items: flex-end; gap: 10px; pointer-events: none; max-width: calc(100vw - 32px); }',
			'.cm-toast { pointer-events: auto; cursor: pointer; display: flex; align-items: center; gap: 10px; padding: 11px 16px; min-width: 220px; max-width: 420px; border-radius: 10px; background: #1e293b; color: #f8fafc; box-shadow: 0 6px 16px rgba(15, 23, 42, 0.16); border: 1px solid rgba(255, 255, 255, 0.08); font-size: 0.95em; line-height: 1.4; opacity: 0; transform: translateY(-8px); transition: opacity 0.22s ease, transform 0.22s ease; }',
			'.cm-toast.cm-toast-show { opacity: 1; transform: translateY(0); }',
			'.cm-toast-icon { display: inline-flex; align-items: center; justify-content: center; flex: 0 0 auto; width: 22px; height: 22px; border-radius: 50%; font-size: 0.85em; font-weight: 700; }',
			'.cm-toast-success .cm-toast-icon { background: #10b981; color: #ffffff; }',
			'.cm-toast-warning .cm-toast-icon { background: #f59e0b; color: #ffffff; }',
			'.cm-toast-error .cm-toast-icon { background: #ef4444; color: #ffffff; }',
			'.cm-toast-info .cm-toast-icon { background: #3b82f6; color: #ffffff; }',
			'.cm-toast-text { flex: 1 1 auto; word-break: break-word; }',
			'@media (max-width: 768px) { .cbi-map > .cbi-map-descr.cm-descr { margin: 10px 0 !important; padding: 0 14px !important; } .cbi-map .cbi-section.cm-section { padding: 12px 14px 16px !important; } .cm-toolbar { padding: 10px 12px; } .cm-toast-container { top: 14px; right: 14px; left: 14px; align-items: stretch; } .cm-toast { max-width: none; } }'
		].join('\n'));

		this.renderStatusAlerts();
		if (this.initialError)
			this.showPollError(this.initialError);
		this.renderSummary();
		this.renderTable();
		this.applyPollSchedule();

		return E('div', { 'class': 'cbi-map' }, [
			styleEl,
			this.toastContainerEl,
			E('h2', { 'class': 'cm-title' }, _('Client Manager')),
			E('div', { 'class': 'cbi-map-descr cm-descr' },
				_('View connected LAN devices, set custom remarks and static IPv4 leases, block access, or limit internet speeds.')),
			this.statusAlertsEl,
			this.pollBannerEl,
			this.noticeEl,
			E('div', { 'class': 'cbi-section cm-section' }, [
				this.tabMenuEl,
				E('div', { 'class': 'cm-toolbar' }, [
					E('div', { 'class': 'cm-toolbar-left' }, [
						this.summaryEl,
						searchInput
					]),
					E('div', { 'class': 'cm-toolbar-right' }, [
						intervalSelect,
						refreshNowBtn,
						clearAllBtn
					])
				]),
				E('div', { 'class': 'cm-table-wrap' }, [this.tableEl])
			])
		]);
	}
});
