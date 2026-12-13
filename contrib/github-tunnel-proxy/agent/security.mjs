import crypto from 'node:crypto';

const ENV_KEYS = ['PATH', 'HOME', 'LANG', 'LC_ALL', 'TMPDIR', 'TMP', 'TEMP'];
const ALLOWED_OPENVPN_BLOCKS = new Set(['ca', 'cert', 'key', 'tls-auth', 'tls-crypt']);

// Official Cloudflare cloudflared Linux x86_64 release asset metadata, checked 2026-12-13.
export const CLOUDFLARED_PIN = Object.freeze({
    version: '2026.12.0',
    url: 'https://github.com/cloudflare/cloudflared/releases/download/2026.12.0/cloudflared-linux-amd64',
    sha256: '55a73f40dfac9bee4a3bde83d8e8ff9364ba35816c4921adca949dc4fb9ba3ef',
});

const TRUSTED_DOWNLOAD_HOSTS = new Set([
    'github.com',
    'raw.githubusercontent.com',
    'release-assets.githubusercontent.com',
    'objects.githubusercontent.com',
]);

/** Reject insecure or lookalike hosts before following a pinned release-asset redirect. */
export function assertTrustedDownloadUrl(value) {
    const url = new URL(String(value));
    if (url.protocol !== 'https:' || (url.port && url.port !== '443') ||
        !TRUSTED_DOWNLOAD_HOSTS.has(url.hostname.toLowerCase()) || url.username || url.password) {
        throw new Error('untrusted binary download URL');
    }
    return url;
}

/** Fingerprint the semantic session state, excluding the monotonic publication revision. */
export function publicationFingerprint(payload) {
    const withoutRevision = { ...payload };
    delete withoutRevision.rev;
    const stable = (value) => {
        if (Array.isArray(value)) return value.map(stable);
        if (value && typeof value === 'object') {
            const out = {};
            for (const key of Object.keys(value).sort()) out[key] = stable(value[key]);
            return out;
        }
        return value;
    };
    return crypto.createHash('sha256').update(JSON.stringify(stable(withoutRevision))).digest('hex');
}

/** Build a subprocess environment without GitHub credentials or unrelated Actions secrets. */
export function safeChildEnv(source = process.env, extra = {}) {
    const env = {};
    for (const key of ENV_KEYS) {
        const value = source && source[key];
        if (typeof value === 'string' && value.length && !/[\0\r\n]/.test(value)) env[key] = value;
    }
    if (Object.hasOwn(extra, 'TUNNEL_TOKEN')) {
        const token = String(extra.TUNNEL_TOKEN || '');
        if (token && !/[\0\r\n]/.test(token)) env.TUNNEL_TOKEN = token;
    }
    return env;
}

/** Never silently substitute a different core for a requested Xray version. */
export function selectXrayVersion(requested, versions, defaultVersion) {
    const version = String(requested || defaultVersion || '').trim();
    if (!version || !Object.hasOwn(versions, version)) {
        throw new Error(`unsupported Xray version: ${version || '(empty)'}`);
    }
    const artifact = versions[version];
    if (!artifact || typeof artifact.url !== 'string' || !/^https:\/\//.test(artifact.url) ||
        !/^[a-f0-9]{64}$/.test(String(artifact.sha256 || ''))) {
        throw new Error(`invalid pinned Xray artifact for ${version}`);
    }
    return version;
}

/** Validate the actual RFC 6455 upgrade, including the server's accept proof. */
export function verifyWebSocketUpgrade(statusCode, headers, requestKey) {
    if (statusCode !== 101 || !headers || typeof requestKey !== 'string') return false;
    const get = (name) => String(headers[name] || headers[name.toLowerCase()] || '').toLowerCase();
    if (get('upgrade') !== 'websocket' || !get('connection').split(/\s*,\s*/).includes('upgrade')) return false;
    const expected = crypto.createHash('sha1')
        .update(`${requestKey}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
    const actual = String(headers['sec-websocket-accept'] || headers['Sec-WebSocket-Accept'] || '');
    const a = Buffer.from(actual);
    const b = Buffer.from(expected);
    return a.length === b.length && crypto.timingSafeEqual(a, b);
}

/**
 * VPN Gate publishes arbitrary OpenVPN configuration text. Only a narrow data-only subset is
 * accepted; scripts, plugins, external includes, route mutation and arbitrary commands fail closed.
 */
export function sanitizeVpngateConfig(encoded, candidate = {}) {
    const raw = String(encoded || '');
    if (!raw || raw.length > 180000 || !/^[A-Za-z0-9+/]+={0,2}$/.test(raw)) {
        throw new Error('invalid VPN Gate base64 configuration');
    }
    const decodedBytes = Buffer.from(raw, 'base64');
    if (decodedBytes.toString('base64').replace(/=+$/, '') !== raw.replace(/=+$/, '')) throw new Error('non-canonical VPN Gate base64');
    const decoded = decodedBytes.toString('utf8');
    if (!decoded || decoded.length > 120000 || decoded.includes('\0') || decoded.includes('\ufffd')) {
        throw new Error('invalid VPN Gate configuration encoding');
    }
    const allowedHosts = new Set([candidate.host, candidate.ip].filter(Boolean).map((x) => String(x).toLowerCase()));
    const output = [];
    let block = null;
    let remoteCount = 0;
    let clientSeen = false;
    let devSeen = false;
    for (const original of decoded.split(/\r?\n/)) {
        const line = original.trim();
        if (!line || line.startsWith('#') || line.startsWith(';')) continue;
        const open = line.match(/^<(ca|cert|key|tls-auth|tls-crypt)>$/i);
        const close = line.match(/^<\/(ca|cert|key|tls-auth|tls-crypt)>$/i);
        if (open) {
            if (block || !ALLOWED_OPENVPN_BLOCKS.has(open[1].toLowerCase())) throw new Error('nested or unsupported OpenVPN block');
            block = open[1].toLowerCase();
            output.push(`<${block}>`);
            continue;
        }
        if (close) {
            if (!block || block !== close[1].toLowerCase()) throw new Error('mismatched OpenVPN inline block');
            output.push(`</${block}>`);
            block = null;
            continue;
        }
        if (block) {
            if (line.length > 4096 || /<\/?[a-z][^>]*>/i.test(line) || /[^\x09\x0a\x0d\x20-\x7e]/.test(line)) {
                throw new Error('invalid OpenVPN inline material');
            }
            output.push(line);
            continue;
        }
        const parts = line.split(/\s+/);
        const directive = parts.shift().toLowerCase();
        const args = parts;
        switch (directive) {
        case 'client':
        case 'nobind':
        case 'persist-key':
        case 'persist-tun':
        case 'auth-nocache':
        case 'auth-user-pass':
        case 'mute-replay-warnings':
            if (args.length) throw new Error(`unexpected arguments for ${directive}`);
            if (directive === 'client') clientSeen = true;
            output.push(directive);
            break;
        case 'dev':
            if (args.length !== 1 || args[0] !== 'tun') throw new Error('VPN Gate must use a tun device');
            devSeen = true; output.push('dev tun'); break;
        case 'proto':
            if (args.length !== 1 || !/^(udp|udp4|udp6|tcp-client|tcp4-client|tcp6-client)$/.test(args[0])) throw new Error('unsupported VPN Gate transport');
            output.push(`proto ${args[0]}`); break;
        case 'remote': {
            if (args.length < 2 || args.length > 3 || !allowedHosts.has(String(args[0]).toLowerCase()) ||
                !/^\d{1,5}$/.test(args[1]) || Number(args[1]) < 1 || Number(args[1]) > 65535 ||
                (args[2] && !/^(udp|udp4|udp6|tcp-client|tcp4-client|tcp6-client)$/.test(args[2]))) {
                throw new Error('VPN Gate remote does not match the advertised server');
            }
            remoteCount++;
            output.push(`remote ${args.join(' ')}`);
            break;
        }
        case 'resolv-retry':
            if (args.length !== 1 || !/^(infinite|\d{1,5})$/.test(args[0])) throw new Error('invalid resolv-retry');
            output.push(`resolv-retry ${args[0]}`); break;
        case 'remote-cert-tls':
            if (args.length !== 1 || args[0] !== 'server') throw new Error('invalid remote-cert-tls');
            output.push('remote-cert-tls server'); break;
        case 'cipher':
        case 'auth':
        case 'data-ciphers-fallback':
            if (args.length !== 1 || !/^[A-Za-z0-9_:.-]{1,80}$/.test(args[0])) throw new Error(`invalid ${directive}`);
            output.push(`${directive} ${args[0]}`); break;
        case 'data-ciphers':
            if (args.length !== 1 || !/^[A-Za-z0-9_:.-]{1,240}$/.test(args[0])) throw new Error('invalid data-ciphers');
            output.push(`data-ciphers ${args[0]}`); break;
        case 'tls-version-min':
            if (args.length !== 1 || !/^1\.[23]$/.test(args[0])) throw new Error('invalid tls-version-min');
            output.push(`tls-version-min ${args[0]}`); break;
        case 'verb':
            if (args.length !== 1 || !/^[0-6]$/.test(args[0])) throw new Error('invalid verb');
            output.push(`verb ${args[0]}`); break;
        case 'explicit-exit-notify':
            if (args.length > 1 || (args[0] && !/^[0-2]$/.test(args[0]))) throw new Error('invalid explicit-exit-notify');
            output.push(args.length ? `explicit-exit-notify ${args[0]}` : directive); break;
        default:
            throw new Error(`forbidden OpenVPN directive: ${directive}`);
        }
    }
    if (block) throw new Error('unterminated OpenVPN inline block');
    if (!clientSeen || !devSeen || remoteCount !== 1) throw new Error('incomplete VPN Gate client configuration');
    return `${output.join('\n')}\n`;
}



/** HMAC-SHA-256 status-command authentication. The key is per-session and must only be
 * delivered inside the authenticated X25519/AES-GCM session envelope. */
export function createStatusCommandKey() {
    return crypto.randomBytes(32).toString('base64url');
}

export function statusCommandMac({ key, method, path, requestId, expires, body }) {
    const keyBytes = Buffer.isBuffer(key) ? key : Buffer.from(String(key || ''), 'base64url');
    if (keyBytes.length !== 32) throw new Error('invalid status command key');
    const bodyBytes = Buffer.isBuffer(body) ? body : Buffer.from(body || '');
    const digest = crypto.createHash('sha256').update(bodyBytes).digest('hex');
    const canonical = [String(method).toUpperCase(), String(path), String(requestId), String(expires), digest].join('\n');
    return crypto.createHmac('sha256', keyBytes).update(canonical, 'utf8').digest('hex');
}

export function verifyStatusCommand({ key, method, path, requestId, expires, mac, body, now = Date.now() }) {
    const bytes = Buffer.isBuffer(body) ? body : Buffer.from(body || '');
    if (bytes.length > 4096 || String(method) !== 'POST' || !['/x', '/x/stop'].includes(path) ||
        !/^[A-Za-z0-9_-]{16,64}$/.test(String(requestId || '')) ||
        !/^(0|[1-9][0-9]{0,11})$/.test(String(expires || '')) ||
        !/^[a-f0-9]{64}$/.test(String(mac || ''))) return false;
    const expiry = Number(expires);
    if (!Number.isSafeInteger(expiry) || expiry * 1000 < now - 30000 || expiry * 1000 > now + 120000) return false;
    let expected;
    try { expected = Buffer.from(statusCommandMac({ key, method, path, requestId, expires, body: bytes }), 'hex'); }
    catch (e) { return false; }
    const supplied = Buffer.from(String(mac), 'hex');
    return supplied.length === expected.length && crypto.timingSafeEqual(supplied, expected);
}

/** Parse JSON while rejecting duplicate object keys (JSON.parse alone silently keeps the last). */


export function parseJsonObjectNoDuplicateKeys(source) {
    const text = String(source);
    let i = 0;
    const ws = () => { while (/[\t\n\r ]/.test(text[i] || '') && i < text.length) i++; };
    const stringToken = () => {
        const start = i;
        if (text[i++] !== '"') throw new Error('expected JSON string');
        while (i < text.length) {
            const c = text[i++];
            if (c === '"') return JSON.parse(text.slice(start, i));
            if (c === '\\') {
                if (i >= text.length) throw new Error('invalid JSON escape');
                i++;
            } else if (c.charCodeAt(0) < 0x20) throw new Error('invalid JSON string');
        }
        throw new Error('unterminated JSON string');
    };
    const value = (depth = 0) => {
        if (depth > 64) throw new Error('JSON nesting limit exceeded');
        ws();
        if (text[i] === '{') {
            i++; ws();
            const keys = new Set();
            if (text[i] === '}') { i++; return; }
            while (i < text.length) {
                ws();
                const key = stringToken();
                if (keys.has(key)) throw new Error('duplicate JSON object key');
                keys.add(key); ws();
                if (text[i++] !== ':') throw new Error('invalid JSON object');
                value(depth + 1); ws();
                if (text[i] === '}') { i++; return; }
                if (text[i++] !== ',') throw new Error('invalid JSON object');
            }
            throw new Error('unterminated JSON object');
        }
        if (text[i] === '[') {
            i++; ws();
            if (text[i] === ']') { i++; return; }
            while (i < text.length) {
                value(depth + 1); ws();
                if (text[i] === ']') { i++; return; }
                if (text[i++] !== ',') throw new Error('invalid JSON array');
            }
            throw new Error('unterminated JSON array');
        }
        if (text[i] === '"') { stringToken(); return; }
        const start = i;
        while (i < text.length && !/[\s,\]}]/.test(text[i])) i++;
        if (start === i) throw new Error('invalid JSON value');
        const token = text.slice(start, i);
        if (!/^(?:true|false|null|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)$/.test(token)) {
            throw new Error('invalid JSON value');
        }
    };
    value(); ws();
    if (i !== text.length) throw new Error('trailing JSON data');
    const parsed = JSON.parse(text);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error('command body must be an object');
    return parsed;
}

/** Idempotent request-ID replay guard with a short, bounded expiry window. */
export function createReplayGuard({ maxEntries = 1024 } = {}) {
    const seen = new Map();
    return function accept(requestId, expiresAt, digest, now = Date.now()) {
        for (const [id, entry] of seen) if (entry.expiresAt * 1000 < now - 30000) seen.delete(id);
        if (!/^[A-Za-z0-9_-]{16,64}$/.test(String(requestId || '')) ||
            !Number.isSafeInteger(expiresAt) || expiresAt * 1000 < now - 30000 || expiresAt * 1000 > now + 120000 ||
            !/^[a-f0-9]{64}$/.test(String(digest || ''))) return { ok: false, replay: false };
        const previous = seen.get(requestId);
        if (previous) return { ok: previous.digest === digest, replay: true, response: previous.response || null };
        if (seen.size >= maxEntries) return { ok: false, replay: false };
        const entry = { digest, expiresAt, response: null };
        seen.set(requestId, entry);
        return {
            ok: true, replay: false,
            save(response) { entry.response = response; },
        };
    };
}

/**
 * Append data while keeping the active log and its one rotated predecessor bounded.
 * Rotation happens during writes, not just once when a process starts.
 */
export function appendBoundedLog(file, fs, chunk, maxBytes = 1024 * 1024) {
    if (!Number.isSafeInteger(maxBytes) || maxBytes < 1) throw new Error('invalid log size limit');
    const incoming = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk));
    if (!incoming.length) return 0;
    let currentSize = 0;
    try { currentSize = fs.statSync(file).size; }
    catch (e) { if (e.code !== 'ENOENT') throw e; }
    if (currentSize + incoming.length > maxBytes) {
        if (currentSize > 0) {
            const keep = Math.min(currentSize, maxBytes);
            const tail = Buffer.alloc(keep);
            const readFd = fs.openSync(file, 'r');
            try { fs.readSync(readFd, tail, 0, keep, currentSize - keep); }
            finally { fs.closeSync(readFd); }
            fs.writeFileSync(`${file}.1`, tail, { mode: 0o600 });
        }
        fs.writeFileSync(file, Buffer.alloc(0), { mode: 0o600 });
    }
    const data = incoming.length > maxBytes ? incoming.subarray(incoming.length - maxBytes) : incoming;
    const fd = fs.openSync(file, 'a', 0o600);
    try { fs.writeSync(fd, data); }
    finally { fs.closeSync(fd); }
    return data.length;
}
