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

/*
 * Account-label contract, shared with LABEL_RE and CREDENTIAL_RE in
 * gh-account-rotator.mjs and valid_label in zgz-brain and
 * gt-rotate-local-rr.sh: one to 64 characters, a letter or digit first,
 * then letters, digits, dots, - and _. A credential shape is never a label:
 * a token pasted into a label field is refused and never echoed. Keeping
 * the bound at module scope - and the same width as the rotator's LABEL_RE -
 * is what lets a whole 64-character label reach its account row instead of
 * the "no eligible account right now" path.
 */
var labelLike = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/;
var credentialLike = /\b(?:gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{16,})\b/;

function isLabelLike(value) {
	return typeof value === 'string' && labelLike.test(value) && !credentialLike.test(value);
}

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
var callGitHub = rpc.declare({ object: 'luci.zirgozar', method: 'gtgithub',
                              expect: { '': {} } });
var callDoctor = rpc.declare({ object: 'luci.zirgozar', method: 'doctor',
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
			callStatus().catch(function() { return null; }),
			callGitHub().catch(function() { return null; }),
			uci.load('zirgozar').catch(function() { return null; })
		]);
	},

	render: function(data) {
		var status = data[0] || {};
		var statusKnown = !!data[0];
		var lang = uci.get('zirgozar', 'config', 'lang');
		var githubLive = data[1] || {};
		if (lang && typeof i18n.setLang === 'function') i18n.setLang(lang);

		/* The element this render returns and whether it has been in the document
		 * yet. Once it has been and is no longer connected, the user has left the
		 * page and its poller must remove itself. */
		var rootEl = null, seenConnected = false, pollBusy = false;

		var live = {};
		var githubRows = E('tbody', {}, []);
		var githubNotice = E('div', { 'class': 'cbi-value-description', 'role': 'status' }, '');
		var doctorNotice = E('pre', { 'class': 'cbi-value-description', 'style': 'white-space:pre-wrap' }, '');
		var message = E('div', { 'class': 'cbi-value-description', 'role': 'status' }, '');

		var pill = E('span', { 'class': 'mk-badge' }, '');
		var activeEl = E('span', {}, '');
		var leaseEl = E('span', {}, '');
		var healthEl = E('span', {}, '');
		var cursorEl = E('span', {}, '');
		var adaptiveEl = E('span', {}, '');
		var tokenDirEl = E('span', {}, '');
		var depsEl = E('span', {}, '');
		var brainEl = E('span', {}, '');
		var diagEl = E('span', { 'style': 'direction:ltr;display:inline-block;font-family:monospace;font-size:11px;text-align:left' }, '');
		var accountsEl = E('tbody', {}, []);

		/* ---------------- accounts ---------------- */
		function renderAccounts() {
			var accounts = (live.accounts && typeof live.accounts === 'object') ? live.accounts : {};
			var labels = Object.keys(accounts).sort();
			var rows = [];
			if (!labels.length) {
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td left', 'colspan': '3' },
						_('No account yet. Connect with the GitHub App below, or add an optional legacy token.'))
				]));
			}
			labels.forEach(function(label) {
				var entry = accounts[label] || {};
				var app = (githubLive.accounts || []).find(function(a) { return a.label === label; });
				var badge = entry.ready
					? E('span', { 'style': 'color:#16a34a' }, app && app.kind === 'app' ? (app.reauthorize ? _('reconnect required') : _('GitHub App: %s').format(app.login || label)) : _('stored'))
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
				var rowActions = [ pui.btn(_('Remove'), 'soft-blue mk-small', function() {
					return act('token-remove', { label: label }).then(function(r) {
						say(message, (r && truthy(r.ok)) ? _('Removed %s.').format(label)
						                         : _('Could not remove %s.').format(label), !(r && truthy(r.ok)));
						return refresh();
					}).catch(function() {
						say(message, _('Could not remove %s.').format(label), true);
						return refresh();
					});
				}, 'trash') ];
			if (app && app.kind === 'app') {
				rowActions.push(' ', pui.btn(_('Disconnect locally'), 'soft-blue mk-small', function() {
					if (!window.confirm(_('Disconnect this local account? This does not revoke the GitHub App grant.'))) return null;
						return runAction(act('github-disconnect', { label: label }), function() {
							say(message, _('Local GitHub account state removed.'), false);
						}, _('Could not disconnect the local GitHub account.'));
					}, 'unlink'));
					rowActions.push(' ', pui.btn(_('Revoke GitHub App access'), 'soft-blue mk-small', function() {
						if (!window.confirm(_('This revokes the GitHub App grant for this account and invalidates its App tokens. It requires the private client-secret file on the router. Continue?'))) return null;
						return runAction(act('github-revoke', { label: label }), function() {
							say(message, _('GitHub App grant revoked and local credentials removed.'), false);
						}, _('Could not revoke the GitHub App grant.'));
					}, 'shield-off'));
				}
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td left' }, E('strong', {}, label)),
					E('td', { 'class': 'td left' }, E('span', {}, ringEl ? [ badge, ' ', ringEl ] : [ badge ])),
					E('td', { 'class': 'td right' }, rowActions)
				]));
			});
			while (accountsEl.firstChild) accountsEl.firstChild.remove();
			rows.forEach(function(r) { accountsEl.appendChild(r); });
		}

		function renderGitHub() {
			var jobs = Array.isArray(githubLive.jobs) ? githubLive.jobs : [];
			var accounts = Array.isArray(githubLive.accounts) ? githubLive.accounts : [];
			var rows = [];
			if (!jobs.length && !accounts.length) rows.push(E('tr', { 'class': 'tr' }, E('td', { 'class': 'td left', 'colspan': '3' }, _('No GitHub App connection yet.'))));
			jobs.forEach(function(job) {
				var detail = [String(job.state || ''), String(job.stage || ''), String(job.error || '')].filter(Boolean).join(' · ');
				var approval = job.user_code && job.verification_uri === 'https://github.com/login/device'
					? E('span', {}, [ E('strong', {}, job.user_code), ' ', E('a', { 'href': 'https://github.com/login/device', 'target': '_blank', 'rel': 'noopener noreferrer' }, _('Open GitHub and approve')) ])
					: E('span', {}, job.repo_url && /^https:\/\/github\.com\//.test(job.repo_url) ? E('a', { 'href': job.repo_url, 'target': '_blank', 'rel': 'noopener noreferrer' }, _('Repository')) : '—');
				var action = job.state === 'failed' || job.state === 'reauthorization_required'
					? pui.btn(job.state === 'reauthorization_required' ? _('Reconnect') : (job.error === 'existing_secret_unmodified' ? _('Keep existing secret and retry') : _('Retry')), 'soft-blue mk-small', function() { return runAction(act('github-retry', { label: job.label }), function() { say(githubNotice, _('Queued.'), false); }, _('Could not queue the operation.')); }, 'refresh')
					: E('span', {}, job.run_url && /^https:\/\/github\.com\//.test(job.run_url) ? E('a', { 'href': job.run_url, 'target': '_blank', 'rel': 'noopener noreferrer' }, _('Workflow')) : '—');
				if (job.error === 'existing_secret_unmodified') detail += ' · ' + _('An existing secret is not changed. Retry to keep it and continue; GitHub cannot reveal its contents.');
				rows.push(E('tr', { 'class': 'tr' }, [ E('td', { 'class': 'td left' }, job.label), E('td', { 'class': 'td left' }, [ detail, E('div', {}, approval) ]), E('td', { 'class': 'td right' }, action) ]));
			});
			while (githubRows.firstChild) githubRows.firstChild.remove();
			rows.forEach(function(row) { githubRows.appendChild(row); });
			if (githubLive && githubLive.ok === false) say(githubNotice, errorText(githubLive), true);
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
				if (!statusKnown) {
					depsEl.textContent = _('Status unavailable');
					depsEl.style.color = '#64748b';
				} else {
					depsEl.textContent = !truthy(live.deps_ok)
						? _('missing: %s').format(live.deps_missing || '?')
							+ (live.deps_manager && live.deps_manager !== 'none' ? '' : ' · ' + _('no package manager found'))
						: live.deps_missing_recommended
							? _('optional missing: %s').format(String(live.deps_missing_recommended))
								+ (live.deps_manager ? ' (' + String(live.deps_manager) + ')' : '')
							: _('all installed') + (live.deps_manager ? ' (' + String(live.deps_manager) + ')' : '');
					depsEl.style.color = !truthy(live.deps_ok) ? '#dc2626'
						: live.deps_missing_recommended ? '#b45309' : '#16a34a';
					var depsResult = typeof live.deps_result === 'string' ? live.deps_result.trim() : '';
					if (depsResult.indexOf('error') === 0) {
						depsEl.textContent += ' · ' + _('Dependency installation failed. Details: %s')
							.format(_(depsResult.slice(6).trim()) || _('See the installation log.'));
					}
				}
				/* Local Rust brain recommendation (or the shell fallback plan when
				   zgz-brain is not installed): one JSON string from the backend,
				   parsed defensively. Only the next label and the jitter advice
				   are shown; the strict ring order itself never changes. */
				var brainText = '—';
				if (statusKnown && live.brain_plan) {
					try {
						var plan = JSON.parse(String(live.brain_plan));
						if (plan && typeof plan === 'object' && !Array.isArray(plan) && plan.ok === true) {
							var jitterOk = typeof plan.jitter_seconds === 'number'
								&& Number.isInteger(plan.jitter_seconds)
								&& plan.jitter_seconds >= 0 && plan.jitter_seconds <= 3600;
							var gapOk = typeof plan.effective_gap_seconds === 'number'
								&& Number.isInteger(plan.effective_gap_seconds)
								&& plan.effective_gap_seconds >= 0 && plan.effective_gap_seconds <= 86400;
							var coolOk = typeof plan.cooldown_seconds === 'number'
								&& Number.isInteger(plan.cooldown_seconds)
								&& plan.cooldown_seconds >= 0 && plan.cooldown_seconds <= 21600;
							if (typeof plan.next === 'string' && isLabelLike(plan.next)) {
								brainText = plan.next
									+ (jitterOk ? ' · jitter ' + plan.jitter_seconds + 's' : '')
									+ (gapOk ? ' · gap ' + plan.effective_gap_seconds + 's' : '')
									+ (coolOk ? ' · cooldown ' + plan.cooldown_seconds + 's' : '')
									+ (typeof plan.planner === 'string' && isLabelLike(plan.planner) ? ' · ' + plan.planner : '');
							} else if (plan.next == null) {
								brainText = _('no eligible account right now');
							} else {
								/* A non-null value that is not a plain label is never shown. */
								brainText = '—';
							}
						}
					} catch (_e) { brainText = '—'; }
				}
				brainEl.textContent = brainText + (!statusKnown || truthy(live.brain_installed) ? '' : ' · ' + _('Rust brain not installed; shell fallback'));
				brainEl.style.color = '#64748b';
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
			renderGitHub();
		}

		function refresh() {
			return Promise.all([callStatus().catch(function() { return null; }), callGitHub().catch(function() { return null; })]).then(function(r) {
				if (r[0]) { live = r[0]; statusKnown = true; }
				githubLive = r[1] || githubLive;
				paint();
				return statusKnown;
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

		/* Automatic OpenWrt dependencies and a fresh brain plan. The install
		   runs as a detached job (index refresh can take minutes on a bad
		   uplink); the page poll above picks the result up through
		   deps_missing, so no spinner has to survive here. */
		var depsButtons = E('div', { 'class': 'cbi-section-actions' }, [
			pui.btn(_('Install dependencies automatically'), 'primary', function() {
				return runAction(act('deps-install'), function() {
					say(message, _('Dependency installation started in the background; the Rotation dependencies row updates when it finishes.'), false);
				}, _('The automatic dependency installer could not be started.'));
			}, 'check'),
			' ',
			pui.btn(_('Ask the local brain'), 'soft-blue', function() {
				return refresh().then(function(known) {
						say(message, known ? _('Local brain recommendation refreshed.')
							: _('The local brain recommendation could not be refreshed.'), !known);
					});
				}, 'pulse')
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
				line(_('Token directory'), tokenDirEl),
				line(_('Rotation dependencies'), depsEl),
				line(_('Local brain recommendation'), brainEl)
			])),
			buttons,
			depsButtons,
			message
		]));

		/* Accounts + token form. */
		var labelIn = input('gt-new-label', '', 'text');
		var tokenIn = input('gt-new-token', '', 'password');
		var accountsCard = pui.card(_('GitHub accounts'), 'users', '#3b82f6', E('div', {}, [
			E('p', { 'class': 'cbi-value-description' },
				_('GitHub App tokens refresh automatically. Optional legacy PATs are stored with mode 0600 and never shown again.')),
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
						if (!isLabelLike(label)) {
							say(message, _('The label may only hold letters, digits, dots, - and _ (max 64; start with a letter or digit).'), true);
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

		var githubFields = [
			[ 'github_client_id', _('Public GitHub App client ID'), live.github_client_id ],
			[ 'github_repo', _('Private control repository name'), live.github_repo || 'gh-tunnel' ],
			[ 'github_proxy', _('Optional HTTPS proxy (empty: direct)'), live.github_proxy ],
			[ 'github_interface', _('Optional network interface'), live.github_interface ],
			[ 'github_timeout', _('GitHub timeout (seconds)'), live.github_timeout || '15' ]
		];
		var githubForm = githubFields.map(function(f) { return line(f[1], input('gt-' + f[0], f[2], 'text')); });
		githubForm.push(line(_('Automatically provision after approval'), flag('gt-github_auto_provision', truthy(live.github_auto_provision))));
		githubForm.push(line(_('Private repository (recommended)'), flag('gt-github_private', truthy(live.github_private))));
		githubForm.push(line(_('Enable scheduled control-plane checks'), flag('gt-github_rotate', truthy(live.github_rotate))));
		var githubCard = pui.card(_('GitHub App connection and provisioning'), 'github', '#111827', E('div', {}, [
			E('p', { 'class': 'cbi-value-description' }, _('Authorize once on GitHub; the router rotates expiring tokens automatically. The application owner must register a GitHub App with device flow and expiring tokens. No client secret or PAT is required for App mode.')),
			E('table', { 'class': 'table' }, E('tbody', {}, githubForm)),
			E('div', { 'class': 'cbi-section-actions' }, [
				pui.btn(_('Save GitHub settings'), 'soft-blue', function() {
					var writes = githubFields.map(function(f) { return { option: f[0], value: txt('gt-' + f[0]) }; });
					['github_auto_provision', 'github_private', 'github_rotate'].forEach(function(key) { writes.push({ option: key, value: on('gt-' + key) }); });
					var chain = Promise.resolve();
					writes.forEach(function(w) { chain = chain.then(function() { return act('set', { section: 'rotation', option: w.option, value: w.value }).then(function(r) { if (!r || !truthy(r.ok)) throw new Error(errorText(r)); }); }); });
					return chain.then(function() { say(githubNotice, _('GitHub settings saved.'), false); return refresh(); }, function(e) { say(githubNotice, _('Not saved: %s').format(e.message), true); });
				}, 'check'), ' ',
				pui.btn(_('Connect with GitHub'), 'primary', function() {
					var label = txt('gt-new-label');
					if (label && !isLabelLike(label)) { say(githubNotice, _('Invalid account label.'), true); return null; }
					return runAction(act('github-connect', { label: label }), function() { say(githubNotice, _('Authorization queued. Open GitHub when the code appears below.'), false); }, _('Could not start GitHub authorization.'));
				}, 'send'), ' ',
				pui.btn(_('Diagnose account'), 'soft-blue', function() {
					var label = txt('gt-new-label');
					if (!label) { say(githubNotice, _('Enter an account label first.'), true); return null; }
					return runAction(act('github-diagnose', { label: label }), function() { say(githubNotice, _('Identity diagnosis queued.'), false); }, _('Could not queue diagnosis.'));
				}, 'pulse'), ' ',
				pui.btn(_('Provision account'), 'soft-blue', function() {
					var label = txt('gt-new-label');
					if (!label) { say(githubNotice, _('Enter an account label first.'), true); return null; }
					return runAction(act('github-provision', { label: label }), function() { say(githubNotice, _('Provisioning queued.'), false); }, _('Could not queue provisioning.'));
				}, 'check'), ' ',
				pui.btn(_('Router doctor'), 'soft-blue', function() { return callDoctor().then(function(r) { doctorNotice.textContent = JSON.stringify(r || {}, null, 2); }, function(e) { doctorNotice.textContent = e && e.message ? e.message : _('Diagnostics unavailable.'); }); }, 'search')
			]),
			E('table', { 'class': 'table' }, [ E('thead', { 'class': 'thead' }, E('tr', { 'class': 'tr' }, [ E('th', { 'class': 'th left' }, _('Label')), E('th', { 'class': 'th left' }, _('Status / approval')), E('th', { 'class': 'th right' }, _('Action')) ])), githubRows ]),
			githubNotice,
			doctorNotice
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

		var helpCard = pui.card(_('How the rotation behaves'), 'book', '#64748b', E('div', {}, [
			E('p', {}, _('One account per session. The agent claims the next one in the ring while the current session still serves traffic, stages it, warms it up with real probes, and only then replaces the live session. If the warm-up fails, the previous link is restored and the new account is reported as failed.')),
			E('p', {}, _('Without a reachable control plane the router falls back to its own persisted round-robin, so the tunnel never goes dark just because the dispatcher is offline.')),
			E('p', {}, _('Missing OpenWrt packages are installed by the Install dependencies automatically button (or by zgz-deps install gt). The local Rust brain (zgz-brain, optional) only advises on spacing: the next account in strict ring order, a deterministic jitter of up to fifteen minutes and an exponential cooldown after a failure. When it is not installed, the shell fallback applies the same strict ring order with its own deterministic jitter and cooldown advice.'))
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

		rootEl = pui.page([ stateCard, accountsCard, githubCard, planCard, watchdogCard, helpCard ]);
		return rootEl;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
