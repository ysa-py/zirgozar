/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 * Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
 * Part of Zirgozar - https://github.com/dreamboxone/zirgozar
 *
 * GitHub Tunnel: the multi-account rotation. One GitHub account at a time in
 * strict round-robin, with the cursor, the cooldowns and the adaptive probe
 * baseline kept on the router and in the GitHub Actions cache, so no account is
 * ever used twice in a row and none is used more often than its plan allows.
 *
 * The page shows which account holds the lease, which ones are cooling down,
 * and lets the administrator add a token, start the procd service or ask the
 * agent for a fast switch. A token is written to
 * /etc/zirgozar/gt-tokens/<label> with mode 0600 and is never read back into
 * the browser: the router only reports that a credential is there.
 */

'use strict';
'require view';
'require rpc';
'require poll';
'require uci';
'require zirgozar.i18n as i18n';
'require zirgozar.ui as pui';

var _ = i18n.tr;

/* The poll handle of the live page, kept so a re-render replaces its own poller
 * instead of stacking another one on LuCI's page-lifetime queue. */
var livePoller = null;

/* jshn booleans arrive as JSON true/false, while a few older fields are
 * strings such as "1". Accept both shapes so the page never reports a running
 * service as stopped merely because the representation changed. */
function truthy(value) {
	return value === true || value === 1 || value === '1' || value === 'true';
}

function errorText(reply, fallback) {
	if (reply && reply.error) return String(reply.error);
	return fallback || _('unknown error');
}

var callStatus = rpc.declare({ object: 'luci.zirgozar', method: 'gtrotate',
                               expect: { '': {} } });
var callAct = rpc.declare({ object: 'luci.zirgozar', method: 'gtrotate_action',
                            params: [ 'action', 'label', 'token', 'section', 'option', 'value' ],
                            expect: { '': {} } });

function act(action, o) {
	o = o || {};
	return callAct(action, o.label || '', o.token || '', o.section || '',
	                o.option || '', o.value || '');
}

function line(label, el) {
	return E('tr', { 'class': 'tr' }, [
		E('td', { 'class': 'td left', 'width': '38%' }, label),
		E('td', { 'class': 'td left' }, el)
	]);
}

function input(id, value, type) {
	return E('input', {
		'id': id,
		'type': type || 'text',
		'class': 'cbi-input-text',
		'style': 'width:100%;min-width:12em',
		'value': value == null ? '' : String(value),
		'autocomplete': 'off',
		'spellcheck': 'false'
	});
}

function flag(id, value) {
	return E('input', { 'id': id, 'type': 'checkbox', 'checked': value ? true : null });
}

function txt(id) {
	var el = document.getElementById(id);
	return el ? String(el.value || '').trim() : '';
}

function on(id) {
	var el = document.getElementById(id);
	return el && el.checked ? '1' : '0';
}

/* One line under the buttons reports what the router answered. */
function say(el, text, bad) {
	el.textContent = text;
	el.style.color = bad ? '#dc2626' : '#16a34a';
}

return view.extend({
	__init__: function() { return pui.mount(this); },

	load: function() {
		return Promise.all([
			callStatus().catch(function() { return {}; }),
			uci.load('zirgozar').catch(function() { return null; })
		]);
	},

	render: function(data) {
		var status = data[0] || {};
		var lang = uci.get('zirgozar', 'config', 'lang');
		if (lang && typeof i18n.setLang === 'function') i18n.setLang(lang);

		/* The element this render returns and whether it has been in the document
		 * yet. Once it has been and is no longer connected, the user has left the
		 * page and its poller must remove itself. */
		var rootEl = null, seenConnected = false, pollBusy = false;

		var live = {};
		var message = E('div', { 'class': 'cbi-value-description', 'role': 'status' }, '');

		var pill = E('span', { 'class': 'mk-badge' }, '');
		var activeEl = E('span', {}, '');
		var leaseEl = E('span', {}, '');
		var healthEl = E('span', {}, '');
		var cursorEl = E('span', {}, '');
		var adaptiveEl = E('span', {}, '');
		var tokenDirEl = E('span', {}, '');
		var diagEl = E('span', { 'style': 'direction:ltr;display:inline-block;font-family:monospace;font-size:11px;text-align:left' }, '');
		var accountsEl = E('tbody', {}, []);
		var oauthEl = E('tbody', {}, []);

		/* ---------------- accounts ---------------- */
		function renderAccounts() {
			var accounts = (live.accounts && typeof live.accounts === 'object') ? live.accounts : {};
			var labels = Object.keys(accounts).sort();
			var rows = [];
			if (!labels.length) {
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td left', 'colspan': '3' },
						_('No account yet. Add a GitHub token below: the rotation has nothing to rotate until one is stored.'))
				]));
			}
			labels.forEach(function(label) {
				var entry = accounts[label] || {};
				var badge = entry.ready
					? E('span', { 'style': 'color:#16a34a' }, _('stored'))
					: E('span', { 'style': 'color:#dc2626' }, _('too short to be a token'));
					/* Anti-ban state from the local round-robin journal, when this
					   label also exists in accounts.list: eligible, cooldown, gap,
					   hourly_cap, daily_cap or anti_repeat, plus the minutes until
					   the next allowed slot. The state is a technical identifier
					   and is shown as-is in a monospace face. */
					var ring = (live.ring && typeof live.ring === 'object') ? live.ring[label] : null;
					var ringEl = null;
					if (ring && ring.state) {
						var retry = Number(ring.retry_seconds || 0);
						ringEl = E('span', {
							'style': 'margin-right:6px;font-family:monospace;font-size:11px;opacity:.85'
						}, String(ring.state) + (retry > 0 ? ' · ' + Math.ceil(retry / 60) + 'm' : ''));
					}
					/* Provisioning status comes from the background worker's public
					   state file. It never contains a token. */
					var prov = entry.provision && typeof entry.provision === 'object' ? entry.provision : null;
					var provBits = [ badge ];
					if (ringEl) provBits.push(' ', ringEl);
					if (prov && prov.status) {
						var provText = String(prov.status) + (prov.step ? ' · ' + prov.step : '')
							+ (prov.error_code ? ' · ' + prov.error_code : '');
						provBits.push(E('div', { 'style': 'font-family:monospace;font-size:11px;opacity:.85' }, provText));
						if (prov.error) provBits.push(E('div', { 'style': 'color:#dc2626;font-size:11px' }, String(prov.error)));
						if (prov.warning) provBits.push(E('div', { 'style': 'color:#f59e0b;font-size:11px' }, String(prov.warning)));
						if (prov.repo_url && /^https:\/\/github\.com\//.test(prov.repo_url)) {
							provBits.push(E('div', {}, E('a', { 'href': prov.repo_url, 'target': '_blank', 'rel': 'noopener noreferrer' }, prov.repo_url)));
						}
						if (prov.verification_conclusion) {
							provBits.push(E('div', { 'style': 'font-size:11px;opacity:.85' }, _('Verification run') + ': ' + String(prov.verification_conclusion)));
						}
					}
					var actions = [];
					if (truthy(entry.ready)) {
						actions.push(pui.btn(_('Provision'), 'soft-blue mk-small', function() {
							return act('provision', { label: label }).then(function(r) {
								say(message, (r && r.ok) ? _('Provisioning queued for %s.').format(label)
								                         : _('Refused: %s').format(errorText(r)), !(r && r.ok));
								return refresh();
							}).catch(function(e) {
								say(message, _('Refused: %s').format(e && e.message ? e.message : _('unknown error')), true);
								return refresh();
							});
						}, 'play'));
						actions.push(' ');
					}
					actions.push(pui.btn(_('Remove'), 'soft-blue mk-small', function() {
						return act('token-remove', { label: label }).then(function(r) {
							say(message, (r && r.ok) ? _('Removed %s.').format(label)
							                         : _('Could not remove %s.').format(label), !(r && r.ok));
							return refresh();
						});
					}, 'trash'));
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td left' }, E('strong', {}, label)),
					E('td', { 'class': 'td left' }, E('span', {}, provBits)),
					E('td', { 'class': 'td right' }, actions)
				]));
			});
			while (accountsEl.firstChild) accountsEl.firstChild.remove();
			rows.forEach(function(r) { accountsEl.appendChild(r); });
		}

		/* Device-flow status entries, including labels that have no token yet. */
		function renderOauth() {
			var oauth = (live.oauth && typeof live.oauth === 'object') ? live.oauth : {};
			var labels = Object.keys(oauth).sort();
			var rows = [];
			if (!labels.length) {
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td left', 'colspan': '3' },
						_('No GitHub authorization is pending.'))
				]));
			}
			labels.forEach(function(label) {
				var o = oauth[label] || {};
				var info = String(o.status || '') + (o.error_code ? ' · ' + o.error_code : '')
					+ (o.error ? ' — ' + o.error : '');
				var codeBits = [];
				if (o.status === 'pending' && o.user_code) {
					codeBits.push(E('div', {}, _('Code') + ': ' + E('strong', { 'style': 'font-family:monospace;font-size:14px' }, String(o.user_code))));
					if (o.verification_uri && /^https:\/\/github\.com\//.test(o.verification_uri)) {
						codeBits.push(E('div', {}, E('a', { 'href': o.verification_uri, 'target': '_blank', 'rel': 'noopener noreferrer' }, o.verification_uri)));
					}
				}
				var linkBits = [];
				if (o.repo_url && /^https:\/\/github\.com\//.test(o.repo_url)) {
					linkBits.push(E('div', {}, E('a', { 'href': o.repo_url, 'target': '_blank', 'rel': 'noopener noreferrer' }, o.repo_url)));
				}
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td left' }, E('strong', {}, label), codeBits),
					E('td', { 'class': 'td left' }, info, linkBits),
					E('td', { 'class': 'td right' })
				]));
			});
			while (oauthEl.firstChild) oauthEl.firstChild.remove();
			rows.forEach(function(r) { oauthEl.appendChild(r); });
		}

		function paint() {
			var running = truthy(live.running);
			var wd = truthy(live.watchdog);
			pill.textContent = running ? _('running') : _('stopped');
			pill.style.color = running ? '#16a34a' : '#dc2626';
			activeEl.textContent = live.account || _('none');
			leaseEl.textContent = live.lease_id
				? live.lease_id + (live.age ? ' · ' + live.age : '') + (live.mode ? ' · ' + live.mode : '')
				: _('no lease');

			/* ok / fail come from the agent's cached probe; anything else means
				there is no fresh result yet (or the agent is not running). With no
				lease there is no session to judge, so the tunnel is not shown as
				"unreachable" merely because nothing has been started yet. */
			var hasLease = !!live.lease_id;
			var healthLabel = live.health === 'ok' ? _('reachable') : live.health === 'fail' ? _('unreachable') : '—';
			healthEl.textContent = (hasLease ? healthLabel : '—')
				+ (wd ? ' · ' + _('watchdog active') : ' · ' + _('watchdog stopped'));
			healthEl.style.color = hasLease && live.health === 'ok' ? '#16a34a'
				: hasLease && live.health === 'fail' ? '#dc2626' : '#64748b';
			/* "Next in the ring" is the account the local ring would use next,
				computed by the backend from the per-account ring state. It used to
				show the cursor, which is empty until the first use and therefore read
				"not set yet" on a fully configured page. */
			cursorEl.textContent = live.next_account || _('not set yet');
			adaptiveEl.textContent = _('latency %s cs, consecutive failures %s, probe every %s s, fail limit %s')
				.format(Number(live.adaptive_ewma_cs || 0), Number(live.adaptive_fails || 0),
								live.wd_interval || '20', live.wd_fail_limit || '2');
			tokenDirEl.textContent = live.token_dir || '/etc/zirgozar/gt-tokens';
			/* Last claim/adoption attempt as recorded by the agent: technical values
				are shown as-is. This is where a missing lease explains itself (control
				plane unreachable, no eligible token account, switch hook or warm-up
				failure). */
			var diag = [];
			if (live.last_mode) diag.push(String(live.last_mode));
			if (live.last_result) diag.push(String(live.last_result));
			if (Number(live.last_attempt_age) > 0) diag.push(Number(live.last_attempt_age) + 's');
			var diagText = diag.join(' · ');
			if (live.last_error) diagText += (diagText ? ' — ' : '') + String(live.last_error);
			diagEl.textContent = diagText || '—';

			renderAccounts();
			renderOauth();
		}

		function refresh() {
			return callStatus().then(function(r) {
				live = r || live;
				paint();
			}).catch(function() { return null; });
		}

		/* Run one validated RPC action, report its real result and refresh the
		 * status either way. A rejected transport call is an error too; the old
		 * handlers had no catch() and could leave an unhandled rejection. */
		function runAction(promise, onOk, fallback) {
			return promise.then(function(r) {
				if (r && truthy(r.ok)) {
					onOk(r);
				} else {
					say(message, _('Refused: %s').format(errorText(r, fallback)), true);
				}
				return refresh();
			}).catch(function(e) {
				say(message, _('Refused: %s').format(e && e.message ? e.message : fallback), true);
				return refresh();
			});
		}

		live = status;
		paint();

		/* ---------------- cards ---------------- */
		var buttons = E('div', { 'class': 'cbi-section-actions' }, [
			pui.btn(_('Start'), 'primary', function() {
				return runAction(act('start'), function() {
					say(message, _('Rotation service started.'), false);
				}, _('The service did not start: it needs a token and an init script.'));
			}, 'power'),
			' ',
			pui.btn(_('Restart'), 'soft-blue', function() {
				return runAction(act('restart'), function() {
					say(message, _('Rotation service restarted.'), false);
				}, _('Restart failed.'));
			}, 'refresh'),
			' ',
			pui.btn(_('Switch account now'), 'soft-blue', function() {
				return runAction(act('switch'), function() {
					say(message, _('The agent was asked for a fast switch: the new account is warmed up before the live session is replaced.'), false);
				}, _('unknown error'));
			}, 'send'),
			' ',
			pui.btn(_('Stop'), 'soft-blue', function() {
				return runAction(act('stop'), function() {
					say(message, _('Rotation service stopped.'), false);
				}, _('Stop failed.'));
			}, 'close'),
			' ',
			pui.btn(_('Forget learned state'), 'soft-blue', function() {
				return runAction(act('reset'), function() {
					say(message, _('Cooldowns, cursor and adaptive baseline were cleared. The tokens are untouched.'), false);
				}, _('unknown error'));
			}, 'trash')
		]);

		var stateCard = pui.card(_('Multi-account rotation'), 'send', '#22c55e', E('div', {}, [
			E('table', { 'class': 'table' }, E('tbody', {}, [
				line(_('Service'), pill),
				line(_('Account holding the lease'), activeEl),
				line(_('Lease'), leaseEl),
				line(_('Tunnel'), healthEl),
				line(_('Next in the ring'), cursorEl),
				line(_('Adaptive watchdog'), adaptiveEl),
				line(_('Last attempt'), diagEl),
				line(_('Token directory'), tokenDirEl)
			])),
			buttons,
			message
		]));

		/* Accounts + token form. */
		var labelIn = input('gt-new-label', '', 'text');
		var tokenIn = input('gt-new-token', '', 'password');
		var accountsCard = pui.card(_('GitHub accounts'), 'users', '#3b82f6', E('div', {}, [
			E('p', { 'class': 'cbi-value-description' },
				_('One token per account. It is stored with mode 0600 and never sent to the control plane or shown again.')),
			E('table', { 'class': 'table' }, [
				E('thead', { 'class': 'thead' }, E('tr', { 'class': 'tr' }, [
					E('th', { 'class': 'th left' }, _('Label')),
					E('th', { 'class': 'th left' }, _('Credential')),
					E('th', { 'class': 'th right' }, '')
				])),
				accountsEl
			]),
			E('table', { 'class': 'table' }, E('tbody', {}, [
				line(_('New label'), labelIn),
				line(_('Token'), tokenIn),
				E('tr', { 'class': 'tr' }, E('td', { 'class': 'td left', 'colspan': '2' },
					pui.btn(_('Store the token'), 'primary', function() {
						var label = txt('gt-new-label'), token = txt('gt-new-token');
						if (!/^[A-Za-z0-9_-]{1,32}$/.test(label)) {
							say(message, _('The label may only hold letters, digits, - and _.'), true);
							return null;
						}
						return act('token-add', { label: label, token: token }).then(function(r) {
							if (r && truthy(r.ok)) {
								tokenIn.value = '';
								say(message, _('Token stored for %s.').format(label) + (truthy(r.started) ? ' ' + _('Rotation service started.') : ''), false);
							} else {
								say(message, _('Refused: %s').format(errorText(r)), true);
							}
							return refresh();
						}).catch(function(e) {
							say(message, _('Refused: %s').format(e && e.message ? e.message : _('unknown error')), true);
							return refresh();
						});
					}, 'check')))
			]))
		]));

		/* Anti-ban plan: the UCI options the agent reads on every loop. */
		var fields = [
			[ 'control_url', _('Control plane URL'), live.control_url ],
			[ 'label', _('Router label'), live.label ],
			[ 'rotate_after', _('Planned rotation (seconds)'), live.rotate_after ],
			[ 'lease_ttl', _('Lease TTL (seconds)'), live.lease_ttl ],
			[ 'health_interval', _('Health interval (seconds)'), live.health_interval ],
			[ 'health_fail_limit', _('Failures before a switch'), live.health_fail_limit ],
			[ 'warm_checks', _('Warm-up probes'), live.warm_checks ],
			[ 'overlap_ms', _('Zero-downtime overlap (ms)'), live.overlap_ms ]
		];
		var planRows = fields.map(function(f) {
			return line(f[1], input('gt-' + f[0], f[2], 'text'));
		});
		planRows.push(line(_('Offline round-robin fallback'), flag('gt-local_fallback', String(live.local_fallback) === '1')));
		planRows.push(line(_('Shared secret (empty keeps the current one)'), input('gt-agent_key', '', 'password')));

		var planCard = pui.card(_('Anti-ban plan'), 'shield', '#8b5cf6', E('div', {}, [
			E('p', { 'class': 'cbi-value-description' },
				_('Each account is used once per session, never twice in a row, never more often than its hourly and daily cap. A failure puts it on an exponential cooldown instead of retrying it.')),
			E('table', { 'class': 'table' }, E('tbody', {}, planRows)),
			E('div', { 'class': 'cbi-section-actions' }, pui.btn(_('Save the plan'), 'primary', function() {
				var writes = fields.map(function(f) {
					return { option: f[0], value: txt('gt-' + f[0]) };
				});
				writes.push({ option: 'local_fallback', value: on('gt-local_fallback') });
				var secret = txt('gt-agent_key');
				if (secret) writes.push({ option: 'agent_key', value: secret });

				/* One ubus call per option, in order: rpcd is single-threaded per
				   connection and a half-applied plan is worse than none. */
				var failed = null;
				var chain = Promise.resolve();
				writes.forEach(function(w) {
					chain = chain.then(function() {
						if (failed) return null;
						return act('set', { section: 'rotation', option: w.option, value: w.value })
							.then(function(r) {
								if (!r || !truthy(r.ok)) failed = w.option + ': ' + errorText(r, _('refused'));
							});
					});
				});
				return chain.then(function() {
					say(message, failed ? _('Not saved: %s').format(failed)
						: _('Plan saved. Restart the service for it to take effect.'), !!failed);
					return refresh();
				}).catch(function(e) {
					say(message, _('Not saved: %s').format(e && e.message ? e.message : _('unknown error')), true);
					return refresh();
				});
			}, 'check'))
		]));

		/* Adaptive watchdog engine (GT-105). */
		var wdFields = [
			[ 'wd_interval', _('Base probe interval (seconds)'), live.wd_interval ],
			[ 'wd_interval_min', _('Fastest probe interval (seconds)'), live.wd_interval_min ],
			[ 'wd_interval_max', _('Slowest probe interval (seconds)'), live.wd_interval_max ],
			[ 'wd_high_latency_cs', _('Slow link threshold (centiseconds)'), live.wd_high_latency_cs ],
			[ 'wd_stale_after', _('Agent heartbeat timeout (seconds)'), live.wd_stale_after ],
			[ 'wd_fail_limit', _('Failures before a switch'), live.wd_fail_limit ],
			[ 'wd_grace', _('Grace period before a restart (seconds)'), live.wd_grace ]
		];
		var wdRows = wdFields.map(function(f) {
			return line(f[1], input('gt-' + f[0], f[2], 'text'));
		});
		wdRows.push(line(_('Adaptive probing'), flag('gt-wd_adaptive', String(live.wd_adaptive) === '1')));
		wdRows.push(line(_('Watchdog enabled'), flag('gt-wd_enabled', String(live.wd_enabled) === '1')));

		var watchdogCard = pui.card(_('Adaptive watchdog'), 'pulse', '#f59e0b', E('div', {}, [
			E('p', { 'class': 'cbi-value-description' },
				_('The watchdog probes the real tunnel, averages the answer time and moves the probe interval and the fail threshold between the two bounds: a slow or failing link is watched closely, a stable one is left alone. Six hard restarts per window at most, so a dead uplink can never become a restart storm.')),
			E('table', { 'class': 'table' }, E('tbody', {}, wdRows)),
			E('div', { 'class': 'cbi-section-actions' }, pui.btn(_('Save the watchdog'), 'primary', function() {
				var oldVals = {}, wanted = {}, labels = {};
				wdFields.forEach(function(f) {
					var key = f[0].replace(/^wd_/, '');
					oldVals[key] = String(live[f[0]] == null ? '' : live[f[0]]);
					wanted[key] = txt('gt-' + f[0]);
					labels[key] = f[1];
				});
				/* Local validation first: a refused value must not leave half of the
				   tuple written. Whole numbers only, then interval_min <= interval <=
				   interval_max (the backend enforces the same rule). */
				var numericKeys = ['interval', 'interval_min', 'interval_max', 'high_latency_cs', 'stale_after', 'fail_limit', 'grace'];
				var bad = null;
				numericKeys.forEach(function(key) {
					if (!bad && !/^\d+$/.test(wanted[key])) bad = labels[key] + ': a whole number is required';
				});
				if (!bad && (Number(wanted.interval_min) > Number(wanted.interval) || Number(wanted.interval) > Number(wanted.interval_max))) {
					bad = 'interval_min <= interval <= interval_max (got ' + wanted.interval_min + ', ' + wanted.interval + ', ' + wanted.interval_max + ')';
				}
				if (bad) {
					say(message, _('Not saved: %s').format(bad), true);
					return null;
				}
				/* Write order keeps the stored tuple valid after every single call:
				   widen (raise max, lower min) -> base -> narrow (raise min, lower max). */
				var changes = [];
				function addChange(option, value) {
					if (String(oldVals[option]) !== String(value)) changes.push({ option: option, value: String(value), label: labels[option] || option });
				}
				if (Number(wanted.interval_max) > Number(oldVals.interval_max)) addChange('interval_max', wanted.interval_max);
				if (Number(wanted.interval_min) < Number(oldVals.interval_min)) addChange('interval_min', wanted.interval_min);
				addChange('interval', wanted.interval);
				if (Number(wanted.interval_min) > Number(oldVals.interval_min)) addChange('interval_min', wanted.interval_min);
				if (Number(wanted.interval_max) < Number(oldVals.interval_max)) addChange('interval_max', wanted.interval_max);
				['high_latency_cs', 'stale_after', 'fail_limit', 'grace'].forEach(function(key) { addChange(key, wanted[key]); });
				var newAdaptive = on('gt-wd_adaptive'), newEnabled = on('gt-wd_enabled');
				if (String(live.wd_adaptive) !== newAdaptive) changes.push({ option: 'adaptive', value: newAdaptive, label: 'adaptive' });
				if (String(live.wd_enabled) !== newEnabled) changes.push({ option: 'enabled', value: newEnabled, label: 'enabled' });
				var failed = null;
				var chain = Promise.resolve();
				changes.forEach(function(w) {
					chain = chain.then(function() {
						if (failed) return null;
						return act('set', { section: 'watchdog', option: w.option, value: w.value })
							.then(function(r) {
								if (!r || !truthy(r.ok)) failed = w.label + ': ' + errorText(r, _('refused'));
							});
					});
				});
				return chain.then(function() {
					say(message, failed ? _('Not saved: %s').format(failed)
						: _('Watchdog settings saved. Restart the service for them to take effect.'), !!failed);
					return refresh();
				}).catch(function(e) {
					say(message, _('Not saved: %s').format(e && e.message ? e.message : _('unknown error')), true);
					return refresh();
				});
			}, 'check'))
		]));

		/* OAuth device flow and automatic provisioning. The client ID is a public
		 * identifier; no client secret is stored on the router and the access
		 * token is never shown in this page. */
		var oauthProviderIn = input('gt-oauth_provider', live.oauth_provider || 'github_app_device_flow', 'text');
		var githubAppClientIn = input('gt-github_app_client_id', live.github_app_client_id || '', 'text');
		var oauthClientIn = input('gt-oauth_client_id', live.oauth_client_id || '', 'text');
		var oauthLabelIn = input('gt-oauth_label', '', 'text');
		var provFields = [
			[ 'provision_repo', _('Target repository name'), live.provision_repo ],
			[ 'provision_branch', _('Target branch (empty = repository default)'), live.provision_branch ],
			[ 'provision_visibility', _('Repository visibility (private or public; existing repositories are never changed automatically)'), live.provision_visibility || 'private' ]
		];
		var provRows = [
			line(_('Authentication provider (github_app_device_flow or legacy_oauth_app)'), oauthProviderIn),
			line(_('GitHub App client ID (public; scope offline_access only; no private key)'), githubAppClientIn),
			line(_('Legacy OAuth App client ID (public; used only by legacy_oauth_app)'), oauthClientIn),
			line(_('Account label for the new GitHub account'), oauthLabelIn)
		];
		provFields.forEach(function(f) {
			provRows.push(line(f[1], input('gt-' + f[0], f[2], 'text')));
		});
		provRows.push(line(_('Push the account token as a repository secret'), flag('gt-provision_flag_secret', true)));
		provRows.push(line(_('Enable scheduled rotation after provisioning'), flag('gt-provision_enable_rotation', String(live.provision_enable_rotation) !== '0')));
		provRows.push(line(_('Run a safe dry-run verification after provisioning'), flag('gt-provision_verify_run', String(live.provision_verify_run) !== '0')));
		provRows.push(line(_('Automatic provisioning when a token is stored'), flag('gt-auto_provision', truthy(live.auto_provision))));

		var provisionCard = pui.card(_('Connect GitHub account and automatic provisioning'), 'github', '#0ea5e9', E('div', {}, [
			E('p', { 'class': 'cbi-value-description' },
				_('Connect a GitHub account with the official device flow. The browser shows a short code and a github.com link; after approval the router obtains a short-lived token, stores it with mode 0600 and provisions a private repository with only the control-plane workflow. The full Zirgozar project is never cloned or forked.')),
			E('table', { 'class': 'table' }, [
				E('thead', { 'class': 'thead' }, E('tr', { 'class': 'tr' }, [
					E('th', { 'class': 'th left' }, _('Label')),
					E('th', { 'class': 'th left' }, _('Authorization')),
					E('th', { 'class': 'th right' }, '')
				])),
				oauthEl
			]),
			E('table', { 'class': 'table' }, E('tbody', {}, provRows)),
			E('div', { 'class': 'cbi-section-actions' }, [
				pui.btn(_('Connect GitHub account'), 'primary', function() {
					var label = txt('gt-oauth_label');
					if (!/^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/.test(label)) {
						say(message, _('The label may only hold letters, digits, dots, - and _.'), true);
						return null;
					}
					var provider = txt('gt-oauth_provider');
					if (provider !== 'github_app_device_flow' && provider !== 'legacy_oauth_app') {
						say(message, _('Authentication provider must be github_app_device_flow or legacy_oauth_app.'), true);
						return null;
					}
					var appClientId = txt('gt-github_app_client_id');
					var legacyClientId = txt('gt-oauth_client_id');
					var chain = act('set', { section: 'rotation', option: 'oauth_provider', value: provider })
						.then(function(r) {
							if (!r || !truthy(r.ok)) throw new Error(errorText(r));
							return act('set', { section: 'rotation', option: 'github_app_client_id', value: appClientId });
						})
						.then(function(r) {
							if (!r || !truthy(r.ok)) throw new Error(errorText(r));
							return act('set', { section: 'rotation', option: 'oauth_client_id', value: legacyClientId });
						})
						.then(function(r) {
							if (!r || !truthy(r.ok)) throw new Error(errorText(r));
							return act('oauth-start', { label: label });
						})
						.then(function(r) {
							if (r && truthy(r.ok)) say(message, _('Authorization started for %s: open github.com/login/device and enter the code shown below.').format(label), false);
							else say(message, _('Refused: %s').format(errorText(r)), true);
							return refresh();
						}).catch(function(e) {
							say(message, _('Refused: %s').format(e && e.message ? e.message : _('unknown error')), true);
							return refresh();
						});
					return chain;
				}, 'github'),
				' ',
				pui.btn(_('Save provisioning settings'), 'soft-blue', function() {
					var visibility = txt('gt-provision_visibility');
					if (visibility !== 'private' && visibility !== 'public') {
						say(message, _('Repository visibility must be private or public.'), true);
						return null;
					}
					var writes = [
						{ option: 'provision_repo', value: txt('gt-provision_repo') },
						{ option: 'provision_branch', value: txt('gt-provision_branch') },
						{ option: 'provision_visibility', value: visibility },
						{ option: 'provision_enable_rotation', value: on('gt-provision_enable_rotation') },
						{ option: 'provision_verify_run', value: on('gt-provision_verify_run') },
						{ option: 'auto_provision', value: on('gt-auto_provision') }
					];
					var failed = null;
					var chain = Promise.resolve();
					writes.forEach(function(w) {
						chain = chain.then(function() {
							if (failed) return null;
							return act('set', { section: 'rotation', option: w.option, value: w.value })
								.then(function(r) { if (!r || !truthy(r.ok)) failed = w.option + ': ' + errorText(r, _('refused')); });
						});
					});
					return chain.then(function() {
						say(message, failed ? _('Not saved: %s').format(failed) : _('Provisioning settings saved.'), !!failed);
						return refresh();
					}).catch(function(e) {
						say(message, _('Not saved: %s').format(e && e.message ? e.message : _('unknown error')), true);
						return refresh();
					});
				}, 'check')
			])
		]));

		var helpCard = pui.card(_('How the rotation behaves'), 'book', '#64748b', E('div', {}, [
			E('p', {}, _('One account per session. The agent claims the next one in the ring while the current session still serves traffic, stages it, warms it up with real probes, and only then replaces the live session. If the warm-up fails, the previous link is restored and the new account is reported as failed.')),
			E('p', {}, _('Without a reachable control plane the router falls back to its own persisted round-robin, so the tunnel never goes dark just because the dispatcher is offline.'))
		]));

		/* One poller per live page. A re-render removes the previous one, and the
		 * poller removes itself once the rendered element has left the document
		 * (the app's router also clears page polls on navigation). It never runs
		 * while the previous request is still in flight, so a slow answer cannot
		 * pile requests up on a small router. */
		if (typeof poll.remove === 'function' && livePoller) {
			try { poll.remove(livePoller); } catch { /* already gone */ }
		}
		var tick = function() {
			if (rootEl && rootEl.isConnected) seenConnected = true;
			if (seenConnected && (!rootEl || !rootEl.isConnected)) {
				if (typeof poll.remove === 'function') {
					try { poll.remove(tick); } catch { /* already gone */ }
				}
				if (livePoller === tick) livePoller = null;
				return Promise.resolve();
			}
			if (pollBusy) return Promise.resolve();
			pollBusy = true;
			return refresh().then(function() { pollBusy = false; }, function() { pollBusy = false; });
		};
		livePoller = tick;
		poll.add(tick, 10);

		rootEl = pui.page([ stateCard, accountsCard, provisionCard, planCard, watchdogCard, helpCard ]);
		return rootEl;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
