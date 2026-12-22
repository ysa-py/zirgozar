/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 * Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
 * Part of Zirgozar - https://github.com/dreamboxone/zirgozar
 *
 * Profiles: the three profiles, Profile C's two modes and its two independent
 * workers, how routes are balanced, the worker and listener limits, the health
 * and quarantine thresholds - and below them what the route monitor really
 * measured. Every control here is a UCI option the backend reads
 * (zgz-profile, zgz-mkconfig); none of them is decorative. A save the backend
 * refuses is rolled back to what was there before.
 */

'use strict';
'require view';
'require form';
'require rpc';
'require poll';
'require ui';
'require uci';
'require zirgozar.i18n as i18n';

var _ = i18n.tr;

var callProfile = rpc.declare({ object: 'luci.zirgozar', method: 'profile', expect: { '': {} } });
var callAction  = rpc.declare({ object: 'luci.zirgozar', method: 'action',
                                params: [ 'name', 'arg' ], expect: { '': {} } });

/* Every route a profile can create, with the worker it belongs to. */
var ROUTES = [
	[ 'PROFILE_A_OUT',          'Profile A: Psiphon chain exit (Tor reverse carrier)' ],
	[ 'PROFILE_B_OUT',          'Profile B: Tor chain exit (Psiphon reverse carrier)' ],
	[ 'C_CHAIN_TOR_OUT',        'Profile C dual chain: Tor chain exit' ],
	[ 'C_CHAIN_PSIPHON_OUT',    'Profile C dual chain: Psiphon chain exit' ],
	[ 'C_TOR_REVERSE_OUT',      'Profile C dual reverse: C-TOR (Aether output via Tor reverse carrier)' ],
	[ 'C_PSIPHON_REVERSE_OUT',  'Profile C dual reverse: C-PSIPHON (Aether output via Psiphon reverse carrier)' ]
];

/* Every option this page writes, so that a refused save can be put back. */
var KEYS = [ 'aether_profile', 'profile_c_mode', 'profile_c_chain_tor', 'profile_c_chain_psiphon',
	'profile_c_tor_enabled', 'profile_c_psiphon_enabled', 'profile_psiphon_mode',
	'route_mode', 'route_pin', 'route_primary', 'profile_max_workers', 'profile_port_min',
	'profile_port_max', 'route_health_interval', 'route_probe_timeout', 'route_fail_threshold',
	'route_recover_threshold', 'route_quarantine_secs', 'route_max_latency_ms', 'route_min_samples',
	'route_stall_secs', 'route_restart_max', 'route_egress_check', 'route_dns_failfast' ]
	.concat(ROUTES.map(function(r) { return 'route_weight_' + r[0]; }));

var STATE_CLASS = {
	TRAFFIC_VERIFIED: 'success', QUARANTINED: 'danger', FAILED: 'danger', DEGRADED: 'warning',
	RECOVERING: 'warning', PROBE_PENDING: 'info', ACTIVE_WITHOUT_EXPECTED_PROGRESS: 'warning'
};

function ltr(v) { return E('span', { 'dir': 'ltr', 'style': 'unicode-bidi:isolate' }, v); }

function snapshot() {
	var snap = {};
	KEYS.forEach(function(k) { snap[k] = uci.get('zirgozar', 'config', k); });
	return snap;
}

function restore(snap) {
	KEYS.forEach(function(k) {
		if (snap[k] == null || snap[k] === '') uci.unset('zirgozar', 'config', k);
		else uci.set('zirgozar', 'config', k, snap[k]);
	});
	return uci.save();
}

function parse(text, fallback) {
	try { return JSON.parse(text); } catch { return fallback; }
}

/* How long ago something was measured, in one short token: a verification from
 * three days ago must not read like one from a minute ago. */
function agoText(at) {
	var s = Math.max(0, Math.round(Date.now() / 1000 - at));
	if (s < 90) return s + 's';
	if (s < 5400) return Math.round(s / 60) + 'm';
	if (s < 172800) return Math.round(s / 3600) + 'h';
	return Math.round(s / 86400) + 'd';
}

function statusTable(data) {
	var st = parse(data.status, { routes: [] }), dns = parse(data.dns, { routes: [] });
	var dnsBy = {};
	(dns.routes || []).forEach(function(r) { dnsBy[r.route] = r; });
	var head = E('tr', { 'class': 'tr table-titles' }, [
		_('Route'), _('Worker'), _('Listener'), _('State'), _('Latency'), _('Jitter'),
		_('Loss'), _('Observed egress'), _('DNS (IPv4 / IPv6)'), _('Reason')
	].map(function(h) { return E('th', { 'class': 'th' }, h); }));
	var rows = (st.routes || []).map(function(r) {
		var d = dnsBy[r.route];
		return E('tr', { 'class': 'tr' }, [
			E('td', { 'class': 'td' }, [ ltr(r.route), E('br'), E('small', {}, r.exit_kind || '') ]),
			E('td', { 'class': 'td' }, ltr(r.worker)),
			E('td', { 'class': 'td' }, ltr('127.0.0.1:' + r.port)),
			E('td', { 'class': 'td' }, [ E('span', { 'class': 'label ' + (STATE_CLASS[r.state] || '') }, r.state),
				r.usage === 'HEALTHY_BUT_UNUSED' ? E('small', {}, ' ' + _('healthy, not used')) : '' ]),
			E('td', { 'class': 'td' }, r.latency_ms ? r.latency_ms + ' ms' : '-'),
			E('td', { 'class': 'td' }, r.jitter_ms ? r.jitter_ms + ' ms' : '-'),
			E('td', { 'class': 'td' }, (r.loss_pct != null ? r.loss_pct : '-') + ' %'),
			E('td', { 'class': 'td' }, r.egress_ip ? ltr(r.egress_ip) : _('not measured')),
			E('td', { 'class': 'td' }, d ? ltr('v4 ' + (d.ipv4 || d.a.split(' ')[0]) + ' / v6 ' + (d.ipv6 || d.aaaa.split(' ')[0])) : _('not verified')),
			E('td', { 'class': 'td' }, r.reason || '')
		]);
	});
	if (!rows.length)
		rows = [ E('tr', { 'class': 'tr placeholder' }, E('td', { 'class': 'td', 'colspan': 10 },
			E('em', {}, _('No route has been measured yet. Enable a profile, save, and start the service.')))) ];
	/* The DNS column is the result of a check somebody asked for, and it stays
	 * on disk: the age belongs next to it, or an old answer reads as a current
	 * one. */
	var checked = parseInt(dns.checked, 10);
	if (!(checked > 0)) checked = 0;
	rows.push(E('tr', { 'class': 'tr' }, E('td', { 'class': 'td', 'colspan': 10 },
		E('em', {}, checked
			? _('DNS through each route was verified') + ' ' + agoText(checked) + ' ' + _('ago')
			: _('DNS through these routes has not been verified yet')))));
	return E('table', { 'class': 'table' }, [ head ].concat(rows));
}

return view.extend({
	load: function() {
		return Promise.all([ uci.load('zirgozar'), callProfile().catch(function() { return {}; }) ]);
	},

	render: function(loaded) {
		var data = loaded[1] || {};
		i18n.setLang(uci.get('zirgozar', 'config', 'lang'));
		var m = new form.Map('zirgozar', _('Profiles'),
			_('Three profiles share one LAN-facing VPN entry and one routing core. Only routes whose real request through the whole path succeeded receive traffic; nothing falls back to your ISP.'));
		m.tabbed = true;
		var s = m.section(form.NamedSection, 'config', 'zirgozar');
		s.addremove = false;
		var o;

		s.tab('profiles', _('Profiles'));
		s.tab('routing', _('Routing'));
		s.tab('limits', _('Workers and ports'));
		s.tab('health', _('Health and recovery'));

		/* ---------------------------------------------------- profiles */
		o = s.taboption('profiles', form.MultiValue, 'aether_profile', _('Enabled profiles'),
			_('Empty keeps the single-instance behaviour every installation already has. Profile A: Tor reverse carrier, Aether tunnel, Psiphon chain exit. Profile B: Psiphon reverse carrier, Aether tunnel, Tor chain exit. Profile C: both, in the mode below. A reverse carrier is never reported as an application exit. Needs an Aether config selected as the node.'));
		o.value('a', _('Profile A: Tor reverse + Psiphon chain'));
		o.value('b', _('Profile B: Psiphon reverse + Tor chain'));
		o.value('c', _('Profile C: dual'));
		o.display_size = 3;
		o.cfgvalue = function(sid) {
			return L.toArray(uci.get('zirgozar', sid, 'aether_profile')).join(' ').split(/\s+/).filter(Boolean);
		};
		o.write = function(sid, val) {
			var v = L.toArray(val).join(' ');
			if (v) uci.set('zirgozar', sid, 'aether_profile', v); else uci.unset('zirgozar', sid, 'aether_profile');
		};
		o.remove = function(sid) { uci.unset('zirgozar', sid, 'aether_profile'); };

		o = s.taboption('profiles', form.ListValue, 'profile_c_mode', _('Profile C mode'),
			_('Dual Chain: one Aether process, a Tor chain and a Psiphon chain. Dual Reverse: two independently supervised Aether workers, C-TOR (Tor reverse only) and C-PSIPHON (Psiphon reverse only). Dual Reverse is never silently replaced by Dual Chain.'));
		o.value('dual-chain', _('Dual Chain'));
		o.value('dual-reverse', _('Dual Reverse'));
		o.default = 'dual-chain';

		o = s.taboption('profiles', form.Flag, 'profile_c_chain_tor', _('Dual Chain: Tor chain'));
		o.default = '1'; o.rmempty = false; o.depends('profile_c_mode', 'dual-chain');
		o = s.taboption('profiles', form.Flag, 'profile_c_chain_psiphon', _('Dual Chain: Psiphon chain'));
		o.default = '1'; o.rmempty = false; o.depends('profile_c_mode', 'dual-chain');
		o = s.taboption('profiles', form.Flag, 'profile_c_tor_enabled', _('Dual Reverse: C-TOR worker'),
			_('Tor reverse carrier only. Stopped or failed independently of C-PSIPHON.'));
		o.default = '1'; o.rmempty = false; o.depends('profile_c_mode', 'dual-reverse');
		o = s.taboption('profiles', form.Flag, 'profile_c_psiphon_enabled', _('Dual Reverse: C-PSIPHON worker'),
			_('Psiphon reverse carrier only. Stopped or failed independently of C-TOR.'));
		o.default = '1'; o.rmempty = false; o.depends('profile_c_mode', 'dual-reverse');

		o = s.taboption('profiles', form.ListValue, 'profile_psiphon_mode', _('Psiphon connection'),
			_('Default: CDN for profile A only; profiles B and C keep the setting of the config itself.'));
		o.value('', _('Default'));
		o.value('auto', _('Automatic'));
		o.value('cdn', _('CDN'));
		o.value('direct', _('Direct'));

		/* ----------------------------------------------------- routing */
		o = s.taboption('routing', form.ListValue, 'route_mode', _('Balancing mode'),
			_('Each connection stays on the route it was given; there is no packet-level aggregation. Weighted gives every route a share of new connections in proportion to its weight (a statistical share, measured over many connections, not a promise for any single one).'));
		o.value('auto', _('Automatic'));
		o.value('failover', _('Failover (preferred route first)'));
		o.value('active-active', _('Active-active'));
		o.value('weighted', _('Weighted'));
		o.value('least-latency', _('Lowest latency'));
		o.default = 'auto';

		o = s.taboption('routing', form.ListValue, 'route_primary', _('Preferred route (failover)'));
		o.value('', _('None'));
		ROUTES.forEach(function(r) { o.value(r[0], r[0]); });
		o.depends('route_mode', 'failover');

		o = s.taboption('routing', form.ListValue, 'route_pin', _('Pin all traffic to one route'),
			_('Manual pinning: only this route is used and nothing else, even if it fails. The route must belong to an enabled profile.'));
		o.value('', _('Not pinned'));
		ROUTES.forEach(function(r) { o.value(r[0], r[0]); });

		ROUTES.forEach(function(r) {
			o = s.taboption('routing', form.Value, 'route_weight_' + r[0], _('Weight') + ': ' + r[0],
				_(r[1]));
			o.datatype = 'range(1,100)'; o.placeholder = '1';
			o.depends('route_mode', 'weighted');
		});

		/* ------------------------------------------------------- limits */
		o = s.taboption('limits', form.Value, 'profile_max_workers', _('Worker limit'),
			_('A hard limit on Aether processes. If the enabled profiles need more, the start is refused with an explanation - no worker is dropped silently.'));
		o.datatype = 'range(1,8)'; o.placeholder = '2';
		o = s.taboption('limits', form.Value, 'profile_port_min', _('Listener range: first port'));
		o.datatype = 'range(1024,65535)'; o.placeholder = '10820';
		o = s.taboption('limits', form.Value, 'profile_port_max', _('Listener range: last port'),
			_('Ports this router already uses are skipped. The range must leave three free ports per worker.'));
		o.datatype = 'range(1024,65535)'; o.placeholder = '10899';
		o.validate = function(sid, v) {
			var lo = parseInt(this.map.lookupOption('profile_port_min', sid)[0].formvalue(sid) || '10820', 10);
			if (v !== '' && parseInt(v, 10) <= lo) return _('Must be above the first port.');
			return true;
		};

		/* ------------------------------------------------------- health */
		[
			[ 'route_health_interval',   _('Probe interval (seconds)'),        '5,3600',   '30' ],
			[ 'route_probe_timeout',     _('Probe timeout (seconds)'),         '1,60',     '8' ],
			[ 'route_fail_threshold',    _('Failed probes before quarantine'), '1,20',     '3' ],
			[ 'route_recover_threshold', _('Verified probes before re-entry'), '1,20',     '2' ],
			[ 'route_quarantine_secs',   _('Quarantine cooldown (seconds)'),   '10,86400', '300' ],
			[ 'route_max_latency_ms',    _('Latency limit (ms, 0 = none)'),    '0,60000',  '0' ],
			[ 'route_min_samples',       _('Samples before the latency limit applies'), '1,100', '5' ],
			[ 'route_stall_secs',        _('Stall time with open connections (seconds)'), '10,3600', '120' ],
			[ 'route_restart_max',       _('Restart budget for a hung worker'), '0,50',    '5' ],
			[ 'route_restart_cooldown',  _('Re-arm the restart budget after (seconds)'), '60,86400', '1800' ],
			[ 'route_egress_secs',       _('Check the exit address every (seconds)'), '1,86400', '900' ],
			[ 'route_score_latency_ref', _('Latency that costs score points (ms)'), '50,60000', '400' ],
			[ 'route_bootstrap_grace_secs', _('Bootstrap grace for a new route (seconds)'), '0,86400', '600' ]
		].forEach(function(d) {
			o = s.taboption('health', form.Value, d[0], d[1]);
			o.datatype = 'range(' + d[2] + ')'; o.placeholder = d[3];
		});
		o = s.taboption('health', form.Flag, 'route_egress_check', _('Measure each route\'s public egress address'),
			_('A request through each route to an address-echo service. The result is shown as measured; two routes may well show the same address.'));
		o.default = '1'; o.rmempty = false;
		o = s.taboption('health', form.Flag, 'route_dns_failfast', _('Refuse DNS lookups at once when no route is verified'),
			_('While no route is admitted, the protected resolver answers REFUSED immediately instead of leaving every client to time out. Lookups never go to a direct or ISP resolver either way.'));
		o.default = '1'; o.rmempty = false;

		return m.render().then(function(node) {
			var box = E('div', { 'class': 'cbi-section', 'id': 'zgz-profile-status', 'dir': i18n.dir() });
			var alertBox = E('div', { 'id': 'zgz-profile-alert' });
			var evBox = E('pre', { 'style': 'max-height:14em;overflow:auto', 'dir': 'ltr' }, '');
			var portBox = E('pre', { 'style': 'max-height:10em;overflow:auto', 'dir': 'ltr' }, '');
			var verify = E('button', { 'class': 'btn cbi-button cbi-button-action',
				'click': function(ev) {
					ev.target.disabled = true;
					return callAction('profile_dns_verify', '').then(function() {
						ui.addNotification(null, E('p', _('DNS verification started. The result appears below when it is done.')), 'info');
					}).catch(function(e) {
						ui.addNotification(null, E('p', e.message), 'danger');
					}).then(function() { setTimeout(function() { ev.target.disabled = false; }, 5000); });
				} }, _('Verify DNS through each route'));

			function paint(d) {
				d = d || {};
				var notes = [];
				if (d.settings_ok === 0)
					notes.push(E('div', { 'class': 'alert-message danger' }, [ E('strong', {}, _('Invalid settings') + ': '), d.settings_message ]));
				else if (d.valid === 0 && (uci.get('zirgozar', 'config', 'aether_profile') || '') !== '')
					notes.push(E('div', { 'class': 'alert-message warning' }, [ E('strong', {}, _('Profiles cannot start yet') + ': '), d.message ]));
				/* The monitor replaces a value it cannot compare with a number and
				 * records it; without this the setting would look applied while the
				 * protection it belongs to is off. */
				var ignored = parse(d.status, {}).settings_ignored || [];
				if (ignored.length)
					notes.push(E('div', { 'class': 'alert-message warning' }, [
						E('strong', {}, _('Ignored settings') + ': '),
						ignored.map(function(i) { return i.option + '=' + i.value + ' (' + _('using') + ' ' + i.using + ')'; }).join(', ')
					]));
				alertBox.replaceChildren.apply(alertBox, notes);
				var table = statusTable(d);
				var old = box.querySelector('table');
				if (old) old.replaceWith(table); else box.appendChild(table);
				evBox.textContent = d.events || _('No recovery events yet.');
				portBox.textContent = d.ports || '';
			}
			box.appendChild(E('h3', {}, _('Runtime status')));
			box.appendChild(alertBox);
			box.appendChild(E('div', { 'class': 'cbi-section-descr' },
				_('A route is traffic-verified only after a real request through its whole path. A process, a PID or an open port is not proof.')));
			box.appendChild(E('div', { 'class': 'cbi-page-actions', 'style': 'text-align:start' }, verify));
			box.appendChild(E('h3', {}, _('Recent errors and recovery events')));
			box.appendChild(evBox);
			box.appendChild(E('h3', {}, _('Listeners and owners')));
			box.appendChild(portBox);
			paint(data);
			poll.add(function() { return callProfile().then(paint); }, 10);
			return E([ node, box ]);
		});
	},

	/* Save, ask the backend whether it accepts what was saved, and put the
	   previous values back if it does not. */
	handleSave: function() {
		var snap = snapshot();
		return view.prototype.handleSave.apply(this, arguments).then(function() {
			return callProfile();
		}).then(function(r) {
			if (r && r.settings_ok === 0) {
				return restore(snap).then(function() {
					ui.addNotification(null, E('div', [
						E('p', _('The settings were not saved: the backend refused them.')),
						E('p', ltr(r.settings_message || '')),
						E('p', _('The previous values have been restored.')) ]), 'danger');
					window.setTimeout(function() { window.location.reload(); }, 3000);
				});
			}
		}).catch(function(e) {
			return restore(snap).then(function() {
				ui.addNotification(null, E('p', _('Saving failed; the previous values have been restored.') + ' ' + (e && e.message || '')), 'danger');
			});
		});
	}
});
