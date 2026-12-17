/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 * Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
 * Part of Zirgozar - https://github.com/dreamboxone/zirgozar
 *
 * Adaptive engine status page for zgz-brain. The engine is a local statistical
 * helper, not an LLM and not a cloud service. It is disabled by default and
 * never required for normal operation. This page only reads the local status
 * document through the authenticated rpcd method; the three actions run the
 * bounded CLI commands on the router. No token, key or private URL is shown.
 */

'use strict';
'require view';
'require rpc';
'require poll';
'require uci';
'require zirgozar.i18n as i18n';
'require zirgozar.ui as pui';

var _ = i18n.tr;

var callBrain = rpc.declare({
	object: 'luci.zirgozar',
	method: 'brain',
	expect: { '': {} }
});

var callAction = rpc.declare({
	object: 'luci.zirgozar',
	method: 'brain_action',
	params: [ 'action' ],
	expect: { '': {} }
});

function parseStatus(reply) {
	if (!reply || typeof reply.status_json !== 'string' || !reply.status_json) return null;
	try { return JSON.parse(reply.status_json); } catch (e) { return null; }
}

function line(label, value) {
	return E('tr', { 'class': 'tr' }, [
		E('td', { 'class': 'td left', 'width': '38%' }, label),
		E('td', { 'class': 'td left' }, value == null || value === '' ? '-' : String(value))
	]);
}

function card(title, icon, color, rows, buttons) {
	return pui.card(title, icon, color, E('div', {}, [
		E('table', { 'class': 'table' }, E('tbody', {}, rows)),
		buttons ? E('div', { 'class': 'cbi-value' }, buttons) : ''
	]));
}

return view.extend({
	load: function() {
		return Promise.all([
			callBrain().catch(function() { return {}; }),
			uci.load('zirgozar').catch(function() { return null; })
		]);
	},

	render: function(data) {
		var reply = data[0] || {};
		var lang = uci.get('zirgozar', 'config', 'lang');
		if (lang && typeof i18n.setLang === 'function') i18n.setLang(lang);
		var s = parseStatus(reply);
		var msg = E('p', { 'class': 'cbi-value-title' }, '');
		var cards = [];

		cards.push(card(_('Adaptive engine'), 'psychology', '#0ea5e9', [
			line(_('Status'), s ? (s.safe_mode ? _('Safe mode') : (reply.enabled ? _('Enabled') : _('No'))) : _('Unavailable')),
			line(_('Installed'), reply.installed && Number(reply.installed) === 1 ? _('Yes') : _('No')),
			E('p', { 'class': 'cbi-value-description' }, _('Local statistical engine, not an LLM. Disabled by default and never required for normal operation.'))
		]));

		if (!s) {
			cards.push(pui.card(_('Unavailable'), 'warning', '#f59e0b',
				E('p', {}, _('The adaptive engine binary is not installed on this router.'))));
		} else {
			var regime = s.regime || {};
			var viable = s.external_path_viable;
			var viableText = viable === true ? _('Viable') : (viable === false ? _('Not viable') : _('Not measured'));
			cards.push(card(_('Network regime'), 'insights', '#10b981', [
				line(_('Network regime'), regime.label || '-'),
				line(_('Confidence'), regime.confidence != null ? Number(regime.confidence).toFixed(2) : '-'),
				line(_('External path'), viableText),
				line(_('Last probe'), s.last_probe && s.last_probe.summary ? (new Date((s.last_probe.timestamp || 0) * 1000).toLocaleString() + ' - ' + s.last_probe.summary) : _('No probe has run yet')),
				E('p', { 'class': 'cbi-value-description' }, _('Probes only run against targets you configure in UCI.'))
			]));

			var armRows = [];
			var arms = ((s.bandit && s.bandit.arms) || []).slice().sort(function(a, b) {
				return (b.mean || 0) - (a.mean || 0);
			});
			arms.forEach(function(a) {
				armRows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td left' }, String(a.arm || '')),
					E('td', { 'class': 'td' }, Number(a.mean || 0).toFixed(3)),
					E('td', { 'class': 'td' }, String(a.pulls || 0)),
					E('td', { 'class': 'td left' }, a.available ? _('Enabled') : _('Unavailable'))
				]));
			});
			cards.push(pui.card(_('Candidate strategies'), 'layers', '#6366f1', E('table', { 'class': 'table' }, [
				E('thead', {}, E('tr', { 'class': 'tr' }, [
					E('th', { 'class': 'th left' }, ' '),
					E('th', { 'class': 'th' }, _('Mean score')),
					E('th', { 'class': 'th' }, _('Pulls')),
					E('th', { 'class': 'th left' }, ' ')
				])),
				E('tbody', {}, armRows)
			])));

			var safety = s.safety || {};
			cards.push(card(_('Safety gate'), 'shield', '#64748b', [
				line(_('Status'), safety.state || '-'),
				line(_('Safe mode'), safety.safe_mode ? _('Yes') : _('No')),
				line(_('Rollbacks'), safety.rollback_count != null ? safety.rollback_count : 0)
			]));
		}

		var act = function(action) {
			msg.textContent = '';
			return callAction(action).then(function(r) {
				if (r && r.error) {
					msg.textContent = _('Error') + ': ' + r.error;
					return;
				}
				window.location.reload();
			}, function(e) {
				msg.textContent = _('Error') + ': ' + (e && e.message ? e.message : e);
			});
		};
		var buttons = E('div', {}, [
			E('button', { 'class': 'btn cbi-button cbi-button-action', 'click': function() { act('probe'); } }, _('Run probe')),
			E('button', { 'class': 'btn cbi-button cbi-button-reset', 'click': function() { act('safe-mode'); } }, _('Enter safe mode')),
			E('button', { 'class': 'btn cbi-button cbi-button-reset', 'click': function() { act('reset'); } }, _('Reset learning')),
			msg
		]);
		if (!reply.installed || Number(reply.installed) !== 1) {
			buttons = E('div', {}, [ msg ]);
		}
		cards.push(pui.card(_('Actions'), 'settings', '#64748b', buttons));

		return pui.page(cards);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
