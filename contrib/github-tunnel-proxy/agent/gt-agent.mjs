// --- GitHub Tunnel v2: experimental runner source (hosted runtime disabled) ---
//
// POLICY: this agent must not be launched by GitHub-hosted Actions to carry general user traffic.
// The persistent Actions workflow was removed after review of the current GitHub Actions terms.
// The code remains for source review and regression tests; this PR ships no supported router-side
// client or production deployment.
//
// Experimental components, if ever evaluated in a separately authorized and policy-compliant
// environment:
//   * Xray VLESS/WS listener bound to loopback;
//   * Quick Tunnel and outbound relay candidates;
//   * optional legacy stable slot;
//   * sealed session metadata and a bounded status supervisor.
//
// Reachability is never hard-coded: each candidate must be measured on the actual WAN. Previous
// single-line measurements are historical evidence, not nationwide/current status. Cloudflare
// edges and public relays may observe connection metadata or traffic after their termination
// points; see docs/POLICY_RISK.md.
//
// Every value generated here is masked from the job log before anything can print it.

import { seal } from './seal.mjs';
import { createPersistentReplayGuard } from './command-auth.mjs';
import { createCommandHandler } from './command-server.mjs';
import { buildXrayConfig, WS_PORT, STATUS_PORT } from './xray-config.mjs';
import { createExitBroker, exitSlots, EXIT_SLOTS } from './exits.mjs';
import { createRelays, wsProbe } from './relays.mjs';
import { readBoundedResponse, cancelResponseBody } from './http-bounds.mjs';
import { parseStrictJson } from './strict-json.mjs';
import { isRateLimited, retryDelay } from './github-retry.mjs';
import { recordHealth } from './supervisor-health.mjs';
import { safeChildEnv, selectXrayVersion, createReplayGuard, appendBoundedLog, assertTrustedDownloadUrl, publicationFingerprint, CLOUDFLARED_PIN } from './security.mjs';
import { spawn, execFile } from 'node:child_process';
import { promisify } from 'node:util';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const execFileAsync = promisify(execFile);
const pexec = (exe, args, opts = {}) => execFileAsync(exe, args, { ...opts, env: safeChildEnv(process.env, opts.env || {}) });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const T0 = Date.now();
const log = (m) => console.log(`[${((Date.now() - T0) / 1000).toFixed(0)}s] ${m}`);

const SESSION_ID = process.env.SESSION_ID || '';
const CLIENT_PUB = process.env.CLIENT_PUB || '';
const REPO = process.env.GITHUB_REPOSITORY || '';
const TOKEN = process.env.GITHUB_TOKEN || '';
delete process.env.GITHUB_TOKEN;
const KEEP_ALIVE_MINUTES = Math.min(350, Math.max(5, parseInt(process.env.KEEP_ALIVE_MINUTES || '335', 10) || 335));
if (!/^[A-Za-z0-9_-]{6,64}$/.test(SESSION_ID)) throw new Error('bad SESSION_ID');
if (!/^[A-Za-z0-9_-]{43}$/.test(CLIENT_PUB)) throw new Error('bad CLIENT_PUB');
if (!/^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/.test(REPO)) throw new Error('bad GITHUB_REPOSITORY');

// Pinned to the digests GitHub reports for these release assets. Xray follows the client's
// requested core version; an unsupported version is rejected rather than silently downgraded.
const XRAY = {
    '26.11.9': { url: 'https://github.com/XTLS/Xray-core/releases/download/v26.11.9/Xray-linux-64.zip', sha256: 'b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82' },
    '26.9.9': { url: 'https://github.com/XTLS/Xray-core/releases/download/v26.9.9/Xray-linux-64.zip', sha256: '1eb9175d0f0a8f8149c9230a7fc5ae66ce332ed20a53155ce61fe62e3f58b7df' },
    '26.7.28': { url: 'https://github.com/XTLS/Xray-core/releases/download/v26.7.28/Xray-linux-64.zip', sha256: '8195d909f1109b8f3d99eefe401a3c451d7bf4af71f24d3815420f77e5dd2a40' },
};
const XRAY_VERSION = selectXrayVersion(process.env.XRAY_VERSION, XRAY, '26.11.9');
const CLOUDFLARED = CLOUDFLARED_PIN;
const TUNNELS = 3;
// How often each quick tunnel is checked from the OUTSIDE, and how many misses in a row replace
// it. A cloudflared that is still running can serve a tunnel Cloudflare has already dropped —
// the old supervisor only noticed a process that exited, so that tunnel stayed dead for the
// rest of the session while the client kept trying it.
const HEALTH_EVERY_MS = 60000;
const HEALTH_MISSES = 2;
// The client prepares the next session before this one ends (make-before-break); this is
// when the runner starts saying so, in case the client's own clock disagrees.
const ENDING_LEAD_MS = 12 * 60 * 1000;

const WORK = '/tmp/gt';
// A deployment may mount this on durable private storage. The default is intentionally ephemeral.
const STATE_DIR = path.resolve(process.env.GT_STATE_DIR || WORK);
const children = new Set();
let relayManager = null;
let statusServer = null;
let exitPublishTimer = null;
let shutdownPromise = null;
fs.mkdirSync(WORK, { recursive: true });
const rnd = (n) => crypto.randomBytes(n).toString('base64url');
const S = { uuid: crypto.randomUUID(), wsPath: '/' + rnd(12) };
for (const v of Object.values(S)) console.log(`::add-mask::${v}`);
// One VLESS user per EXIT SLOT (exits.mjs): the client picks a country by picking a user.
const EXIT_UUIDS = Array.from({ length: EXIT_SLOTS }, () => crypto.randomUUID());
for (const v of EXIT_UUIDS) console.log(`::add-mask::${v}`);

let rev = 0;
const DEADLINE = T0 + KEEP_ALIVE_MINUTES * 60 * 1000;
const COMMAND_KEY = rnd(32);
for (const v of [COMMAND_KEY]) console.log(`::add-mask::${v}`);
const result = { v: 2, rev, phase: 'starting', hosts: [], wsPath: S.wsPath, commandKey: COMMAND_KEY,
    uuids: { direct: S.uuid, ...Object.fromEntries(EXIT_UUIDS.map((u, i) => [`x${i + 1}`, u])) },
    xrayVersion: XRAY_VERSION, runner: {}, startedAt: T0, endsAt: DEADLINE, ending: false, errors: [], exits: [], catalog: null,
    // The ways in that are not Cloudflare: [{ host, kind }] (relays.mjs). A field of its own, so a
    // client that knows only quick tunnels never meets a name it would refuse.
    relays: [], transportReachable: false, endToEndVerified: false };
function updatePathReadiness() {
    result.transportReachable = result.hosts.length > 0 || result.relays.length > 0;
    // A WebSocket 101 proves only that the edge reaches the inbound. It does not authenticate
    // VLESS or prove application traffic. The router-side E2E verifier is not in this bundle.
    result.endToEndVerified = false;
    result.phase = result.transportReachable ? 'transport-reachable' : 'failed';
}
const fail = (where, e) => { const msg = `${where}: ${e && e.message ? e.message : e}`.replace(/(token|authorization|password|secret)[=: ]+[^ ]+/ig, '$1=[redacted]'); result.errors.push(msg.slice(0, 200)); if (result.errors.length > 50) result.errors.shift(); log(`ERROR ${msg.slice(0, 200)}`); };

// ── publishing ──────────────────────────────────────────────────────────────────
async function gh(method, url, body) {
    return fetch(url, {
        signal: AbortSignal.timeout(15000),
        redirect: 'error',
        method,
        headers: {
            Authorization: `Bearer ${TOKEN}`, Accept: 'application/vnd.github+json',
            'X-GitHub-Api-Version': '2022-11-28', 'User-Agent': 'vip-gt-agent',
            ...(body ? { 'Content-Type': 'application/json' } : {}),
        },
        body: body ? JSON.stringify(body) : undefined,
    });
}
// One publish at a time: the first way in, the ways that come up after it and the supervisor can
// all want to publish in the same second, and two PUTs racing for one file's sha lose one rev.
let publishing = Promise.resolve(true);
function publish() {
    publishing = publishing.then(publishNow, publishNow);
    return publishing;
}
let lastPublishedHash = '';
async function publishNow() {
    const url = `https://api.github.com/repos/${REPO}/contents/sessions/${SESSION_ID}.json`;
    const snapshot = { ...result };
    const fingerprint = publicationFingerprint(snapshot);
    if (fingerprint === lastPublishedHash) return true;
    const candidateRev = rev + 1;
    snapshot.rev = candidateRev;
    const content = Buffer.from(JSON.stringify(seal(CLIENT_PUB, SESSION_ID, snapshot))).toString('base64');
    for (let i = 0; i < 5; i++) {
        let sha;
        let current;
        try { current = await gh('GET', url); }
        catch (e) {
            const wait = retryDelay(null, i);
            if (Date.now() + wait >= DEADLINE) return false;
            log(`publish GET: ${String(e.message || e).slice(0, 120)}; retrying in ${Math.round(wait)} ms`);
            await sleep(wait);
            continue;
        }
        if (current.ok) {
            try {
                const body = parseStrictJson(await readBoundedResponse(current, 256 * 1024, 'GitHub contents response'));
                if (!body || Array.isArray(body) || typeof body.sha !== 'string' || !/^[a-f0-9]{40}$/.test(body.sha)) {
                    log('publish GET returned malformed contents metadata; stopping publication');
                    return false;
                }
                sha = body.sha;
            } catch (e) {
                await cancelResponseBody(current);
                log(`publish GET response rejected: ${String(e.message || e).slice(0, 120)}`);
                return false;
            }
        } else if (current.status !== 404) {
            const status = current.status;
            const rateLimited = await responseIsRateLimited(current);
            await cancelResponseBody(current);
            const retryable = rateLimited || status >= 500 || status === 409;
            if (!retryable) { log(`publish GET blocked HTTP ${status}; stopping without account or provider fallback`); return false; }
            const wait = retryDelay(current.headers, i, rateLimited && !current.headers.has('retry-after') && current.headers.get('x-ratelimit-remaining') !== '0');
            if (Date.now() + wait >= DEADLINE) { log(`publish GET HTTP ${status}; retry window exceeds session lifetime, stopping`); return false; }
            log(`publish GET HTTP ${status}; retrying in ${Math.round(wait)} ms`);
            await sleep(wait);
            continue;
        } else await cancelResponseBody(current);
        try {
            const response = await gh('PUT', url, { message: 'GitHub Tunnel: update sealed session', content, ...(sha ? { sha } : {}) });
            if (response.ok) {
                await cancelResponseBody(response);
                rev = candidateRev;
                result.rev = candidateRev;
                lastPublishedHash = fingerprint;
                log(`published rev ${rev} (${result.phase}, ${result.hosts.length} hosts)`);
                return true;
            }
            const status = response.status;
            const rateLimited = await responseIsRateLimited(response);
            await cancelResponseBody(response);
            const retryable = rateLimited || status >= 500 || status === 409;
            if (!retryable) {
                log(`publish PUT blocked HTTP ${status}; stopping without account or provider fallback`);
                return false;
            }
            const wait = retryDelay(response.headers, i, rateLimited && !response.headers.has('retry-after') && response.headers.get('x-ratelimit-remaining') !== '0');
            if (Date.now() + wait >= DEADLINE) { log(`publish PUT HTTP ${status}; retry window exceeds session lifetime, stopping`); return false; }
            log(`publish PUT HTTP ${status}; retrying in ${Math.round(wait)} ms`);
            await sleep(wait);
        } catch (e) {
            const wait = retryDelay(null, i);
            if (Date.now() + wait >= DEADLINE) return false;
            log(`publish PUT: ${String(e.message || e).slice(0, 120)}; retrying in ${Math.round(wait)} ms`);
            await sleep(wait);
        }
    }
    return false;
}
async function responseIsRateLimited(response) {
    const status = response.status;
    if (status !== 403 && status !== 429) return false;
    const retryAfter = response.headers.has('retry-after');
    const primaryLimit = response.headers.get('x-ratelimit-remaining') === '0';
    if (status === 429 || retryAfter || primaryLimit) return isRateLimited(status, response.headers);
    try {
        const body = parseStrictJson(await readBoundedResponse(response, 64 * 1024, 'GitHub error response'));
        return isRateLimited(status, response.headers, body?.message);
    } catch { return false; }
}

// ── binaries ────────────────────────────────────────────────────────────────────
async function fetchPinned({ url, sha256 }) {
    let target = assertTrustedDownloadUrl(url);
    let res;
    for (let redirects = 0; redirects <= 5; redirects++) {
        res = await fetch(target, { redirect: 'manual', signal: AbortSignal.timeout(90000) });
        if (![301, 302, 303, 307, 308].includes(res.status)) break;
        if (redirects === 5) { await cancelResponseBody(res); throw new Error('binary download exceeded redirect limit'); }
        const location = res.headers.get('location');
        if (!location) { await cancelResponseBody(res); throw new Error('binary download redirect omitted Location'); }
        const next = new URL(location, target).toString();
        await cancelResponseBody(res);
        target = assertTrustedDownloadUrl(next);
    }
    if (!res || !res.ok) {
        const status = res ? res.status : 'unknown';
        await cancelResponseBody(res);
        throw new Error(`HTTP ${status} for ${path.basename(new URL(url).pathname)}`);
    }
    const buf = await readBoundedResponse(res, 100 * 1024 * 1024, 'binary artifact');
    const got = crypto.createHash('sha256').update(buf).digest('hex');
    if (got !== sha256) throw new Error(`sha256 mismatch for ${path.basename(url)}`);
    const file = path.join(WORK, path.basename(new URL(url).pathname));
    fs.writeFileSync(file, buf, { mode: 0o700 });
    return file;
}
function daemon(name, exe, args) {
    const logFile = path.join(WORK, `${name}.log`);
    const p = spawn(exe, args, { stdio: ['ignore', 'pipe', 'pipe'], env: safeChildEnv() });
    const writeLog = (chunk) => {
        try { appendBoundedLog(logFile, fs, chunk); }
        catch (e) { log(`${name} log write failed: ${String(e.message || e).slice(0, 100)}`); }
    };
    p.stdout.on('data', writeLog);
    p.stderr.on('data', writeLog);
    children.add(p);
    p.on('error', (e) => { p.spawnError = e; children.delete(p); log(`${name} spawn failed: ${String(e.message || e).slice(0, 120)}`); });
    p.on('exit', (code) => { children.delete(p); log(`${name} exited (${code})`); });
    p.on('close', () => children.delete(p));
    return p;
}

// ── the stable tunnel (github-tunnel/gt-slots.js) ───────────────────────────────
// A named Cloudflare tunnel the user's Worker reaches through Workers VPC — no domain, no public
// hostname. This session runs the connector of ONE slot; the token is a repository secret for
// that slot, handed to the connector in its environment (never on a command line, where `ps`
// shows it). Both slots' secrets leave this process's environment at once: nothing started later
// — cloudflared's quick tunnels, Xray — inherits them.
const SLOT = /^[abc]$/.test(process.env.SLOT || '') ? process.env.SLOT : '';
const SLOT_TOKEN = SLOT ? String(process.env[`GT_SLOT_${SLOT.toUpperCase()}`] || '') : '';
delete process.env.GT_SLOT_A;
delete process.env.GT_SLOT_B;
delete process.env.GT_SLOT_C;
const SLOT_METRICS = 20299;
let slotProc = null;
let slotMisses = 0;
function startSlot() {
    const logFile = path.join(WORK, 'slot.log');
    // QUIC (the default): Workers VPC reaches a connector only over QUIC.
    slotProc = spawn(CF, ['tunnel', '--no-autoupdate', '--metrics', `127.0.0.1:${SLOT_METRICS}`, 'run'],
        { stdio: ['ignore', 'pipe', 'pipe'], env: safeChildEnv(process.env, { TUNNEL_TOKEN: SLOT_TOKEN }) });
    const writeLog = (chunk) => {
        try { appendBoundedLog(logFile, fs, chunk); }
        catch (e) { log(`slot log write failed: ${String(e.message || e).slice(0, 100)}`); }
    };
    slotProc.stdout.on('data', writeLog);
    slotProc.stderr.on('data', writeLog);
    children.add(slotProc);
    slotProc.on('error', (e) => { slotProc.spawnError = e; children.delete(slotProc); log(`slot connector spawn failed: ${String(e.message || e).slice(0, 120)}`); });
    slotProc.on('exit', (code) => { children.delete(slotProc); log(`slot connector exited (${code})`); });
    slotProc.on('close', () => children.delete(slotProc));
}
/** Registered with Cloudflare and able to take requests (cloudflared's own readiness answer). */
async function slotReady() {
    try {
        if (!slotProc || slotProc.spawnError || slotProc.exitCode !== null) return false;
        const r = await fetch(`http://127.0.0.1:${SLOT_METRICS}/ready`, { signal: AbortSignal.timeout(3000) });
        await cancelResponseBody(r);
        return r.status === 200;
    } catch (e) { return false; }
}
async function bringSlot(timeoutMs = 40000) {
    const until = Date.now() + timeoutMs;
    while (Date.now() < until) {
        if (await slotReady()) return true;
        if (slotProc && slotProc.exitCode !== null) return false;
        await sleep(1000);
    }
    return false;
}

// ── quick tunnels ───────────────────────────────────────────────────────────────
const CF = path.join(WORK, 'cloudflared');
const tunnels = [];
function startTunnel(n) {
    const t = { n, metrics: 20240 + n, logFile: path.join(WORK, `cf${n}.log`), host: null, ok: false, restarts: 0 };
    t.proc = daemon(`cf${n}`, CF, ['tunnel', '--no-autoupdate', '--url', `http://127.0.0.1:${WS_PORT}`,
        '--metrics', `127.0.0.1:${t.metrics}`, '--loglevel', 'info']);
    return t;
}
async function resolveHost(t, timeoutMs = 90000) {
    const until = Date.now() + timeoutMs;
    while (Date.now() < until) {
        if (t.proc.spawnError || t.proc.exitCode !== null) return null;
        try {
            const r = await fetch(`http://127.0.0.1:${t.metrics}/quicktunnel`, { signal: AbortSignal.timeout(3000) });
            if (r.ok) {
                const j = parseStrictJson(await readBoundedResponse(r, 16 * 1024, 'cloudflared metrics response'));
                if (j && typeof j.hostname === 'string' && /^[a-z0-9-]+\.trycloudflare\.com$/.test(j.hostname)) return j.hostname;
            } else await cancelResponseBody(r);
        } catch (e) {}
        try {
            const m = fs.readFileSync(t.logFile, 'utf8').match(/https:\/\/([a-z0-9-]+\.trycloudflare\.com)/);
            if (m) return m[1];
        } catch (e) {}
        await sleep(1000);
    }
    return null;
}
// Through Cloudflare's edge and back: require a valid RFC 6455 WebSocket upgrade (101),
// including the Sec-WebSocket-Accept proof, not an arbitrary HTTP success/error response.
async function selfTest(t) {
    const until = Date.now() + 45000;
    while (Date.now() < until) {
        const status = await wsProbe(t.host, S.wsPath, {}, 8000);
        t.status = status;
        if (status === 101) return true;
        await sleep(2000);
    }
    return false;
}
async function bring(t) {
    // In flight: the session may already be open on another path, and the supervisor must not
    // judge (or replace) a tunnel that is still coming up.
    t.bringing = true;
    try {
        t.host = await resolveHost(t);
        if (!t.host) { t.ok = false; return t; }
        console.log(`::add-mask::${t.host}`);
        t.ok = await selfTest(t);
        return t;
    } finally {
        t.bringing = false;
    }
}
const liveHosts = () => tunnels.filter((t) => t.ok && t.host).map((t) => ({ host: t.host }));
function publishCurrentSoon(where) {
    result.hosts = liveHosts();
    result.relays = relayManager ? relayManager.live() : [];
    updatePathReadiness();
    publish().then((ok) => { if (!ok) fail(where, new Error('state publication did not complete')); })
        .catch((error) => fail(where, error));
}
/** True as soon as any of `promises` resolves true; false once all have settled without one. */
function firstTrue(promises) {
    return new Promise((resolve) => {
        let left = promises.length;
        if (!left) { resolve(false); return; }
        for (const p of promises) {
            p.then((v) => { if (v) resolve(true); if (--left === 0) resolve(false); }, () => { if (--left === 0) resolve(false); });
        }
    });
}

// One look from the outside, the way the client's traffic arrives: through Cloudflare's edge.
async function healthy(t) {
    if (!t.host) return false;
    if (t.proc && (t.proc.spawnError || t.proc.exitCode !== null)) return false;
    return (await wsProbe(t.host, S.wsPath, {}, 10000)) === 101;
}

// ── the status channel ──────────────────────────────────────────────────────────
// The same sealed payload the repo gets, served on loopback. Xray sends the client's requests
// for STATUS_HOST here (xray-config.mjs), so any live quick tunnel carries it: a replaced tunnel
// or the session's end reaches the client in seconds, without GitHub and without DNS. Sealed per
// response: only the client that dispatched this session can read it, and a tampered copy fails
// its tag. Loopback only — nothing outside this machine can open it.
// Also the EXIT BROKER's two authenticated POST commands: `/x` starts/reuses an exit and
// `/x/stop` stops one. Requests require a body-bound HMAC key from the sealed session.
let exitBroker = null;
const acceptCommandId = createPersistentReplayGuard({ file: path.join(STATE_DIR, 'command-replay.json'), maxEntries: 1024, fs });
const commandHandler = createCommandHandler({
    commandKey: COMMAND_KEY,
    acceptRequest: acceptCommandId,
    execute: async (route, body) => {
        if (!exitBroker) throw new Error('exit broker is not ready');
        if (route === '/x') return { asked: exitBroker.request(body.cc, body.provider || '') };
        return { stopped: await exitBroker.stop(body.id) };
    },
    sealResponse: (extra, instant) => seal(CLIENT_PUB, SESSION_ID, {
        ...result, ...(exitBroker ? exitBroker.publicState() : {}), now: instant, ...extra,
    }),
});
function startStatusServer() {
    const srv = http.createServer(async (req, res) => {
        const send = (code, extra = {}) => {
            try {
                const body = JSON.stringify(seal(CLIENT_PUB, SESSION_ID, { ...result, ...(exitBroker ? exitBroker.publicState() : {}), now: Date.now(), ...extra }));
                res.writeHead(code, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', 'Content-Length': Buffer.byteLength(body) });
                res.end(body);
            } catch (e) { res.writeHead(500); res.end(); }
        };
        const url = new URL(req.url || '/', 'http://status');
        if (req.method === 'GET' && url.pathname === '/s') return send(200);
        if (!exitBroker) { res.writeHead(404); res.end(); return; }
        return commandHandler(req, res);
    });
    // The status channel is loopback-only but reachable through the proxy route. Bound slow
    // headers, incomplete bodies, keep-alive use and concurrent sockets as well as body bytes.
    srv.headersTimeout = 10_000;
    srv.requestTimeout = 20_000;
    srv.keepAliveTimeout = 5_000;
    srv.maxRequestsPerSocket = 100;
    srv.maxConnections = 64;
    srv.on('error', (e) => fail('status server', e));
    srv.listen(STATUS_PORT, '127.0.0.1');
    return srv;
}
async function curlJson(url) {
    try {
        if (!/^https:\/\//.test(url)) return null;
        const { stdout } = await pexec('curl', ['-fSs', '--proto', '=https', '--connect-timeout', '5', '--max-time', '10', '-w', '\n%{http_code}', url], { timeout: 15000 });
        const cut = String(stdout).lastIndexOf('\n');
        const code = Number(String(stdout).slice(cut + 1));
        if (cut < 1 || code < 200 || code >= 300) return null;
        return JSON.parse(String(stdout).slice(0, cut));
    } catch (e) { return null; }
}

async function shutdown(code = 0) {
    if (shutdownPromise) return shutdownPromise;
    shutdownPromise = (async () => {
        if (exitPublishTimer) { clearTimeout(exitPublishTimer); exitPublishTimer = null; }
        if (statusServer) await new Promise((resolve) => statusServer.close(() => resolve()));
        try { relayManager && await relayManager.stopAll(); } catch (e) {}
        try { exitBroker && await exitBroker.stopAll(); } catch (e) {}
        for (const child of children) { try { child.kill('SIGTERM'); } catch (e) {} }
        await Promise.race([Promise.all([...children].map((child) => new Promise((resolve) => {
            if (child.exitCode !== null) return resolve();
            child.once('exit', resolve); child.once('error', resolve);
        }))), sleep(2500)]);
        for (const child of children) { try { if (child.exitCode === null) child.kill('SIGKILL'); } catch (e) {} }
        try { acceptCommandId.close(); } catch (e) { log(`replay journal lock release failed: ${String(e.message || e).slice(0, 120)}`); }
        process.exit(code);
    })();
    return shutdownPromise;
}
process.once('SIGINT', () => { log('received SIGINT; shutting down'); shutdown(130).catch(() => process.exit(130)); });
process.once('SIGTERM', () => { log('received SIGTERM; shutting down'); shutdown(143).catch(() => process.exit(143)); });

// ── main ────────────────────────────────────────────────────────────────────────
(async () => {
    log(`session starting: xray ${XRAY_VERSION}, ${KEEP_ALIVE_MINUTES} min`);

    const [xz, cfb] = await Promise.all([fetchPinned(XRAY[XRAY_VERSION]), fetchPinned(CLOUDFLARED)]);
    await pexec('unzip', ['-o', '-q', xz, '-d', path.join(WORK, 'xray')]);
    fs.renameSync(cfb, CF);
    fs.chmodSync(CF, 0o755);
    const XRAY_BIN = path.join(WORK, 'xray', 'xray');
    log('binaries verified');

    // A congestion controller built for long fat pipes, and buffers to match.
    for (const s of ['net.core.default_qdisc=fq', 'net.ipv4.tcp_congestion_control=bbr',
        'net.core.rmem_max=67108864', 'net.core.wmem_max=67108864',
        'net.ipv4.tcp_rmem=4096 87380 67108864', 'net.ipv4.tcp_wmem=4096 65536 67108864', 'net.ipv4.tcp_mtu_probing=1']) {
        try { await pexec('sudo', ['sysctl', '-w', s]); } catch (e) { fail('sysctl', e); }
    }

    statusServer = startStatusServer();
    fs.writeFileSync(path.join(WORK, 'xray.json'), JSON.stringify(buildXrayConfig({ uuid: S.uuid, wsPath: S.wsPath, exits: exitSlots(EXIT_UUIDS) })));
    exitBroker = createExitBroker({ work: WORK, log, sleep, pexec, xrayBin: XRAY_BIN, fetchPinned, onChange: () => {
        Object.assign(result, exitBroker.publicState());
        if (result.transportReachable) {
            if (exitPublishTimer) clearTimeout(exitPublishTimer);
            exitPublishTimer = setTimeout(() => { exitPublishTimer = null; publish().catch((e) => fail('exit publish', e)); }, 1000);
        }
    },
        // An exit found leaving from this address is not an exit at all (exits.mjs › leakOf).
        ownIp: () => (result.runner && result.runner.ip) || '' });
    exitBroker.init(EXIT_UUIDS);
    let xray = daemon('xray', XRAY_BIN, ['run', '-c', path.join(WORK, 'xray.json')]);
    await sleep(800);

    for (let n = 1; n <= TUNNELS; n++) tunnels.push(startTunnel(n));
    if (SLOT && SLOT_TOKEN) startSlot();
    // Beside the quick tunnels, the ways in without Cloudflare. Once the session is open, a relay
    // that comes up late, dies or moves to another name is republished at once.
    const relays = createRelays({ work: WORK, log, pexec, sleep, wsPort: WS_PORT, wsPath: S.wsPath,
        onChange: () => { result.relays = relays.live(); publish().catch((e) => fail('relay publish', e)); } });
    relayManager = relays;
    const relayP = await relays.begin();
    // The client only ever learns whether its slot answers — never the token, never an id.
    if (SLOT) result.slot = { name: SLOT, ready: false, connectorReady: false, endToEndVerified: false };
    const geoP = (async () => {
        const geo = await curlJson('https://api.ip.sb/geoip') || await curlJson('https://ipinfo.io/json');
        if (geo) result.runner = { ip: geo.ip, country: geo.country_code || geo.country, city: geo.city, org: geo.organization || geo.asn_organization || geo.org };
        if (result.runner.ip) console.log(`::add-mask::${result.runner.ip}`);
    })().catch(() => {});

    // THE FIRST WAY IN OPENS THE SESSION. Measured 2026-09-23: all three quick tunnels failed on
    // one runner while its stable tunnel was up in seconds, and waiting for all of them held the
    // session back 58 s. Now whichever path answers first makes the session ready — with a short
    // grace for the others, so the client rarely has to reload for a path that was a second late —
    // and anything that comes up after is published as it does (the client's status channel
    // picks it up).
    const bringing = tunnels.map((t) => bring(t).then(() => t.ok, () => false));
    const slotP = slotProc ? bringSlot().then((ok) => { result.slot.connectorReady = ok; return false; }, () => false) : Promise.resolve(false);
    const all = Promise.all([...bringing, slotP, ...relayP]);
    await firstTrue([...bringing, ...relayP]);
    await Promise.race([all, sleep(8000)]);
    await Promise.race([geoP, sleep(5000)]);
    result.hosts = liveHosts();
    result.relays = relays.live();
    const describe = () => `tunnels: ${tunnels.map((t) => (t.ok ? 'ok' : t.host === null && !t.status ? '…' : `FAIL(${t.status || 'no host'})`)).join(' ')}; stable ${SLOT || '-'} connector: ${result.slot && result.slot.connectorReady ? 'connected; path unverified' : SLOT && !SLOT_TOKEN ? 'no token' : SLOT ? 'not yet' : 'off'}; relays: ${relays.describe()}`;
    log(describe());

    // Any path is a way in: the quick tunnels, the stable one, or a relay alone.
    updatePathReadiness();
    const usable = () => result.transportReachable;
    const published = await publish();
    if (!usable() || !published) { log(!usable() ? 'no tunnel came up' : 'session publication failed; refusing to report transport reachability'); await shutdown(1); return; }
    relays.started();
    // The countries an exit can be asked for — fetched once the session is open, never before it —
    // then the ones the user chose (the `exits` input), started now so they are ready by the time
    // the client asks. Only well-formed codes: `JP` or `JP:psiphon`, six at most.
    const wanted = String(process.env.EXITS || '').split(',').map((s) => s.trim()).filter((s) => /^[A-Z]{2}(:(vpngate|psiphon))?$/.test(s)).slice(0, 6);
    exitBroker.refreshCatalog().catch(() => {}).then(() => {
        for (const w of wanted) {
            const [cc, provider] = w.split(':');
            try { exitBroker.request(cc, provider || ''); log(`exit ${cc}${provider ? `/${provider}` : ''}: started at boot`); } catch (e) { log(`exit ${cc}: ${e.message}`); }
        }
    });
    all.then(async () => {
        const before = JSON.stringify([result.hosts, result.slot]);
        result.hosts = liveHosts();
        result.relays = relays.live();
        updatePathReadiness();
        if (JSON.stringify([result.hosts, result.slot]) !== before) { log(`late: ${describe()}`); await publish(); }
    }).catch((e) => fail('late path publication', e));

    // Stay up; bring back whatever dies — a process that exits, or a tunnel Cloudflare stopped
    // serving while its process kept running — and tell the client where it went.
    let lastHealth = Date.now();
    while (Date.now() < DEADLINE) {
        await sleep(20000);
        let changed = false;
        if (xray.spawnError || xray.exitCode !== null) { log('xray died or failed to spawn; restarting'); xray = daemon('xray', XRAY_BIN, ['run', '-c', path.join(WORK, 'xray.json')]); }
        const healthTurn = Date.now() - lastHealth >= HEALTH_EVERY_MS;
        // The relays publish their own changes (onChange above).
        await relays.supervise(healthTurn);
        if (healthTurn) {
            lastHealth = Date.now();
            // Exits that stopped carrying data are brought up again; the catalog is refreshed now
            // and then (VPN Gate's list changes through the day).
            if (exitBroker) {
                exitBroker.supervise().catch(() => {});
                if (Date.now() - (exitBroker.publicState().catalog.at || 0) > 30 * 60 * 1000) exitBroker.refreshCatalog().catch(() => {});
            }
            await Promise.all(tunnels.map(async (t) => {
                if (t.bringing || t.proc.exitCode !== null) return;
                const transition = recordHealth(t, await healthy(t), HEALTH_MISSES);
                if (transition.recovered) {
                    // A tunnel that failed its initial probe can recover while its process stays
                    // alive. Re-advertise it once the outside-in probe proves it is usable.
                    changed = true;
                    log(`tunnel ${t.n} recovered and is healthy`);
                }
                if (transition.changed) changed = true;
                if (transition.quarantine) {
                    log(`tunnel ${t.n} stopped answering through Cloudflare; replacing it`);
                    try { t.proc.kill('SIGKILL'); } catch (e) {}
                    await sleep(500);
                }
            }));
            // The stable tunnel: cloudflared's own readiness, the same two-miss rule.
            if (slotProc && !slotProc.spawnError && slotProc.exitCode === null) {
                const slotHealth = { ok: result.slot.connectorReady, misses: slotMisses };
                const transition = recordHealth(slotHealth, await slotReady(), HEALTH_MISSES);
                slotMisses = slotHealth.misses;
                if (transition.recovered) {
                    result.slot.connectorReady = true;
                    changed = true;
                    log('stable tunnel connector ready; data path remains unverified');
                }
                if (transition.quarantine) {
                    if (result.slot.connectorReady) { result.slot.connectorReady = false; changed = true; }
                    log('stable tunnel stopped answering; restarting its connector');
                    try { slotProc.kill('SIGKILL'); } catch (e) {}
                    await sleep(500);
                }
            }
        }
        if (changed) {
            publishCurrentSoon('health-state publication');
            changed = false;
        }
        if (slotProc && (slotProc.spawnError || slotProc.exitCode !== null) && Date.now() < DEADLINE) {
            if (result.slot?.connectorReady) {
                result.slot.connectorReady = false;
                publishCurrentSoon('stable connector failure publication');
            }
            log('stable tunnel connector died; restarting');
            startSlot();
            slotMisses = 0;
            const ok = await bringSlot();
            if (result.slot.connectorReady !== ok) { result.slot.connectorReady = ok; changed = true; }
        }
        for (const t of tunnels) {
            if (t.bringing || (!t.proc.spawnError && t.proc.exitCode === null)) continue;
            const restarts = t.restarts + 1;
            log(`tunnel ${t.n} died; restarting`);
            Object.assign(t, startTunnel(t.n), { restarts, misses: 0 });
            publishCurrentSoon(`tunnel ${t.n} replacement publication`);
            await bring(t);
            changed = true;
        }
        // Said once, well before the end: the client uses it to have the next session ready.
        if (!result.ending && DEADLINE - Date.now() <= ENDING_LEAD_MS) { result.ending = true; changed = true; log('session ending soon'); }
        if (changed) { result.hosts = liveHosts(); result.relays = relays.live(); updatePathReadiness(); await publish(); }
    }
    log('session over');
    await shutdown(0);
})().catch(async (e) => {
    fail('fatal', e);
    result.phase = 'failed';
    await publish();
    await shutdown(1);
});

