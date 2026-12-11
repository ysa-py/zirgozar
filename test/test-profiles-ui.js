/* SPDX-License-Identifier: AGPL-3.0-or-later
 * Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
 *
 * The Profiles page: every control is a UCI option the backend actually
 * reads, the limits on the page are the limits the backend enforces, a save
 * the backend refuses is rolled back, and every string has all four languages.
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const root = path.join(__dirname, '../package');
const read = p => fs.readFileSync(path.join(root, p), 'utf8');
const res = 'luci-app-zirgozar/root/www/luci-static/resources/';
const source = read(res + 'view/zirgozar/profiles.js');
const files = 'zirgozar/files/';
const backend = ['zgz-profile', 'zgz-mkconfig', 'zirgozar.init', 'zgz-common.sh', 'zgz-aether'].map(f => read(files + f)).join('\n');

/* ---- a LuCI stand-in that records what the page declares */
const options = [];
class Option { constructor(type, name, title, desc) { Object.assign(this, { type, name, title, description: desc, deps: [], values: [] }); }
	value(v, l) { this.values.push([v, l]); } depends(k, v) { this.deps.push([k, v]); } }
const form = { Map: class { constructor(...a) { this.title = a[1]; } section() { return { tab() {}, taboption: (...a) => { const o = new Option(a[1], a[2], a[3], a[4]); options.push(o); return o; } }; }
	render() { return Promise.resolve({ node: true }); } }, NamedSection: 1, MultiValue: 'MultiValue', ListValue: 'ListValue', Flag: 'Flag', Value: 'Value' };
let config = {}; const calls = [];
const uci = { load: () => Promise.resolve(), get: (...a) => config[a[2]], set: (...a) => { calls.push(['set', a[2], a[3]]); config[a[2]] = a[3]; },
	unset: (...a) => { calls.push(['unset', a[2]]); delete config[a[2]]; }, save: () => { calls.push(['save']); return Promise.resolve(); } };
let profileReply = { settings_ok: 1, valid: 1, status: '{"routes":[]}', dns: '{"routes":[]}', events: '', ports: '' };
const actions = [];
const rpc = { declare: spec => spec.method === 'profile' ? () => Promise.resolve(profileReply) : (...a) => { actions.push(a); return Promise.resolve({}); } };
const strings = [];
const i18n = { tr: s => { strings.push(s); return s; }, get: () => 'en', dir: () => 'ltr', setLang() {} };
const notes = [];
const ui = { addNotification: (...a) => notes.push(a[2]) };
/* Every element the page builds is kept, so what it renders can be read back
 * as text: an alert nobody can find in the DOM is an alert nobody sees. */
const made = [];
function node(tag, attrs, kids) {
	return { tag: tag, attrs: attrs || {}, kids: kids == null ? [] : [].concat(kids),
		appendChild(k) { this.kids.push(k); }, querySelector: () => null,
		replaceChildren(...k) { this.kids = k; }, replaceWith() {}, textContent: '' };
}
const E = (tag, attrs, kids) => { const n = node(tag, attrs, kids); made.push(n); return n; };
const textOf = n => typeof n === 'string' ? n : (n && n.kids ? n.kids.map(textOf).join(' ') : '');
const L = { toArray: v => v == null ? [] : Array.isArray(v) ? v : String(v).split(/\s+/).filter(Boolean) };
let baseSaves = 0;
function View() {} View.prototype.handleSave = function() { return Promise.resolve(); }; View.extend = o => Object.assign(Object.create(View.prototype), o);
const win = { setTimeout: () => 0, location: { reload() { win.reloaded = true; } } };
const page = new Function('view', 'form', 'rpc', 'poll', 'ui', 'uci', 'i18n', 'E', 'L', 'window', 'setTimeout', source)(
	View, form, rpc, { add() {} }, ui, uci, i18n, E, L, win, () => 0);

(async () => {
	config = { aether_profile: 'a c', route_mode: 'weighted' };
	await page.render([null, profileReply]);
	const names = options.map(o => o.name);

	/* 1. every control reaches a backend that reads it */
	for (const n of names) {
		const key = n.startsWith('route_weight_') ? 'route_weight_' : n;
		assert.ok(backend.includes(key), 'option ' + n + ' is not read by any backend script (decorative control)');
	}
	/* ...and has a default in the shipped configuration, or is an empty-by-default one */
	const defaults = read(files + 'zirgozar.config');
	for (const n of names.filter(n => !n.startsWith('route_weight_')))
		assert.match(defaults, new RegExp("option " + n + " "), n + ' has no default in zirgozar.config');

	/* 2. the page asks for what the task lists */
	for (const n of ['aether_profile', 'profile_c_mode', 'profile_c_tor_enabled', 'profile_c_psiphon_enabled',
		'profile_c_chain_tor', 'profile_c_chain_psiphon', 'route_mode', 'route_pin', 'route_primary',
		'profile_max_workers', 'profile_port_min', 'profile_port_max', 'route_fail_threshold',
		'route_recover_threshold', 'route_quarantine_secs', 'route_health_interval'])
		assert.ok(names.includes(n), 'missing control ' + n);
	for (const t of ['PROFILE_A_OUT', 'PROFILE_B_OUT', 'C_CHAIN_TOR_OUT', 'C_CHAIN_PSIPHON_OUT', 'C_TOR_REVERSE_OUT', 'C_PSIPHON_REVERSE_OUT'])
		assert.ok(names.includes('route_weight_' + t), 'no weight for ' + t);
	/* the route list is the backend's own */
	for (const t of ['PROFILE_A_OUT', 'PROFILE_B_OUT', 'C_CHAIN_TOR_OUT', 'C_CHAIN_PSIPHON_OUT', 'C_TOR_REVERSE_OUT', 'C_PSIPHON_REVERSE_OUT'])
		assert.ok(read(files + 'zgz-profile').includes(t), t + ' is not a route in zgz-profile');

	/* 3. the page's limits are the backend's limits */
	for (const m of read(files + 'zgz-profile').matchAll(/num_in (\w+) (\d+) (\d+)/g)) {
		const o = options.find(x => x.name === m[1]);
		assert.ok(o, 'backend limit for ' + m[1] + ' has no control');
		assert.equal(o.datatype, 'range(' + m[2] + ',' + m[3] + ')', m[1] + ' range differs from the backend');
	}
	const modes = options.find(o => o.name === 'route_mode').values.map(v => v[0]);
	assert.deepEqual(modes.sort(), ['active-active', 'auto', 'failover', 'least-latency', 'weighted']);
	assert.deepEqual(options.find(o => o.name === 'profile_c_mode').values.map(v => v[0]), ['dual-chain', 'dual-reverse']);
	assert.deepEqual(options.find(o => o.name === 'aether_profile').values.map(v => v[0]), ['a', 'b', 'c']);
	assert.ok(options.find(o => o.name === 'profile_c_tor_enabled').deps.some(d => d[1] === 'dual-reverse'), 'C-TOR control appears only in Dual Reverse');
	assert.ok(options.find(o => o.name === 'profile_c_chain_tor').deps.some(d => d[1] === 'dual-chain'), 'chain controls appear only in Dual Chain');

	/* 4. the multi-profile value is stored the way the backend reads it: one space separated option */
	const ap = options.find(o => o.name === 'aether_profile');
	assert.deepEqual(ap.cfgvalue('config'), ['a', 'c']);
	calls.length = 0; ap.write('config', ['a', 'b']);
	assert.deepEqual(calls, [['set', 'aether_profile', 'a b']]);
	calls.length = 0; ap.write('config', []);
	assert.deepEqual(calls, [['unset', 'aether_profile']], 'no profile selected removes the option: the legacy behaviour');

	/* 5. a save the backend refuses is rolled back; one it accepts is left alone */
	config = { aether_profile: 'a', route_mode: 'auto', route_fail_threshold: '3' };
	profileReply = Object.assign({}, profileReply, { settings_ok: 0, settings_message: 'route_fail_threshold must be between 1 and 20, not 99.' });
	const realBase = View.prototype.handleSave;
	View.prototype.handleSave = function() { baseSaves++; config.route_fail_threshold = '99'; config.route_pin = 'C_TOR_REVERSE_OUT'; return Promise.resolve(); };
	calls.length = 0; notes.length = 0; win.reloaded = false;
	await page.handleSave.call(page, {});
	assert.equal(baseSaves, 1, 'the underlying save ran exactly once');
	assert.equal(config.route_fail_threshold, '3', 'the old value is back');
	assert.equal(config.route_pin, undefined, 'a key that did not exist is removed again');
	assert.equal(config.aether_profile, 'a');
	assert.ok(calls.some(c => c[0] === 'save'), 'the rollback is saved');
	assert.ok(notes.includes('danger'), 'the user is told');

	profileReply = Object.assign({}, profileReply, { settings_ok: 1 });
	config = { route_fail_threshold: '3' };
	View.prototype.handleSave = function() { config.route_fail_threshold = '5'; return Promise.resolve(); };
	calls.length = 0;
	await page.handleSave.call(page, {});
	assert.equal(config.route_fail_threshold, '5', 'an accepted save is kept');
	assert.ok(!calls.some(c => c[0] === 'unset' || c[0] === 'set'), 'nothing is rolled back');

	View.prototype.handleSave = function() { return Promise.reject(new Error('rpc down')); };
	config = { route_fail_threshold: '3' };
	await page.handleSave.call(page, {});
	assert.equal(config.route_fail_threshold, '3', 'a failed save leaves the previous values');
	View.prototype.handleSave = realBase;

	/* 6. every string on the page exists in Persian, Chinese and Russian */
	const i18nSrc = read(res + 'zirgozar/i18n.js'), zh = read(res + 'zirgozar/lang_zh.js'), ru = read(res + 'zirgozar/lang_ru.js');
	const has = (src, k) => src.includes(JSON.stringify(k)) || src.includes("'" + k.replace(/\\/g, '\\\\').replace(/'/g, "\\'") + "'");
	const routeLabels = [...source.matchAll(/\[ '(?:PROFILE_[AB]|C_[A-Z_]+)_OUT',\s+'((?:[^'\\]|\\.)*)' \]/g)].map(m => m[1].replace(/\\'/g, "'"));
	assert.equal(routeLabels.length, 6);
	for (const s of new Set([...strings, ...routeLabels]))
		for (const [lang, src] of [['fa', i18nSrc], ['zh', zh], ['ru', ru]])
			assert.ok(has(src, s), lang + ' has no translation for: ' + s);

	/* 8. a setting the monitor had to replace is shown, not hidden: the page
	 * must not report a protection that is quietly not in force */
	const alertOf = () => made.filter(n => n.attrs.id === 'zgz-profile-alert').pop();
	profileReply = Object.assign({}, profileReply, { settings_ok: 1,
		status: '{"routes":[],"settings_ignored":[{"option":"route_max_latency_ms","value":"400ms","using":"0"}]}' });
	await page.render([null, profileReply]);
	assert.match(textOf(alertOf()), /route_max_latency_ms=400ms \(using 0\)/, 'an ignored setting is reported on the page');
	profileReply = Object.assign({}, profileReply, { status: '{"routes":[],"settings_ignored":[]}' });
	await page.render([null, profileReply]);
	assert.doesNotMatch(textOf(alertOf()), /route_max_latency_ms/, 'and the note goes away once it is fixed');

	/* 9. the DNS verification is dated: an old answer must not read as a fresh one */
	const now = Math.floor(Date.now() / 1000);
	profileReply = Object.assign({}, profileReply, { dns: '{"checked":' + (now - 300) + ',"routes":[]}' });
	await page.render([null, profileReply]);
	const fresh = made.filter(n => n.tag === 'table').pop();
	assert.match(textOf(fresh), /DNS through each route was verified 5m ago/, 'a five-minute-old check says so');
	profileReply = Object.assign({}, profileReply, { dns: '{"checked":' + (now - 3 * 86400) + ',"routes":[]}' });
	await page.render([null, profileReply]);
	assert.match(textOf(made.filter(n => n.tag === 'table').pop()), /verified 3d ago/, 'a three-day-old one says that instead');
	profileReply = Object.assign({}, profileReply, { dns: '{"checked":0,"routes":[]}' });
	await page.render([null, profileReply]);
	assert.match(textOf(made.filter(n => n.tag === 'table').pop()), /has not been verified yet/, 'and never checked says so plainly');
	for (const [lang, src] of [['fa', i18nSrc], ['zh', zh], ['ru', ru]])
		for (const s2 of ['Ignored settings', 'using', 'DNS through each route was verified', 'ago',
			'DNS through these routes has not been verified yet'])
			assert.ok(has(src, s2), lang + ' has no translation for: ' + s2);

	/* 7. the page is reachable: menu, ACL and rpcd method agree */
	assert.match(read('luci-app-zirgozar/root/usr/share/luci/menu.d/luci-app-zirgozar.json'), /"path": "zirgozar\/profiles"/);
	assert.match(read('luci-app-zirgozar/root/usr/share/rpcd/acl.d/luci-app-zirgozar.json'), /"warp", "profile"/);
	assert.match(read(files + 'luci.zirgozar'), /profile\) method_profile ;;/);
	assert.match(read(files + 'luci.zirgozar'), /profile_dns_verify\)/);
	console.log('Profiles page: ' + names.length + ' controls all read by the backend, limits match, rollback, 4 languages, menu/ACL/rpcd passed');
})().catch(e => { console.error(e); process.exit(1); });
