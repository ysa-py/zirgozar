// SPDX-License-Identifier: AGPL-3.0-or-later
// End-to-end command authentication and a fail-closed, crash-persistent replay journal.
import crypto from 'node:crypto';
import fsDefault from 'node:fs';
import path from 'node:path';
import { parseStrictJson } from './strict-json.mjs';

const MAX_SKEW_MS = 60_000;
const MAX_BODY_BYTES = 4096;
const MAX_JOURNAL_BYTES = 256 * 1024;
const ID_RE = /^[A-Za-z0-9_-]{16,96}$/;
const SIG_RE = /^[A-Za-z0-9_-]{43}$/;
const METHODS = new Set(['POST']);
const ROUTES = new Set(['/x', '/x/stop']);
const activeLockReleases = new Set();
process.once('exit', () => {
    for (const release of activeLockReleases) { try { release(); } catch {} }
});

function acquireJournalLock(file, fs) {
    const directory = path.dirname(file);
    const lockFile = `${file}.lock`;
    const token = `${process.pid}:${crypto.randomBytes(16).toString('hex')}`;
    for (let attempt = 0; attempt < 4; attempt++) {
        let fd;
        let createdLock = false;
        try {
            fd = fs.openSync(lockFile, 'wx', 0o600);
            createdLock = true;
            fs.writeFileSync(fd, token, 'utf8');
            fs.fsyncSync(fd);
            fs.closeSync(fd); fd = undefined;
            const dirfd = fs.openSync(directory, 'r');
            try { fs.fsyncSync(dirfd); } finally { fs.closeSync(dirfd); }
            let released = false;
            const release = () => {
                if (released) return;
                const readFd = fs.openSync(lockFile, fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0));
                let contents;
                try {
                    const stat = fs.fstatSync(readFd);
                    if (!stat.isFile() || stat.size > 128 || (stat.mode & 0o077) !== 0) throw new Error('unsafe replay journal lock');
                    contents = fs.readFileSync(readFd, 'utf8');
                } finally { fs.closeSync(readFd); }
                if (contents !== token) throw new Error('replay journal lock ownership changed');
                fs.unlinkSync(lockFile);
                released = true;
                activeLockReleases.delete(release);
                const syncFd = fs.openSync(directory, 'r');
                try { fs.fsyncSync(syncFd); } finally { fs.closeSync(syncFd); }
            };
            activeLockReleases.add(release);
            return release;
        } catch (error) {
            if (fd !== undefined) try { fs.closeSync(fd); } catch {}
            if (createdLock) {
                // Do not leave a malformed, unrecoverable lock behind when writing or syncing
                // our own lock file fails before a guard is returned to the caller.
                try { fs.unlinkSync(lockFile); } catch {}
                try {
                    const dirfd = fs.openSync(directory, 'r');
                    try { fs.fsyncSync(dirfd); } finally { fs.closeSync(dirfd); }
                } catch {}
            }
            if (error?.code !== 'EEXIST') throw error;
        }

        let lockFd;
        let owner;
        let lockStat;
        try {
            lockFd = fs.openSync(lockFile, fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0));
            lockStat = fs.fstatSync(lockFd);
            if (!lockStat.isFile() || lockStat.size < 1 || lockStat.size > 128 || (lockStat.mode & 0o077) !== 0) {
                throw new Error('replay journal lock is unsafe or malformed');
            }
            owner = fs.readFileSync(lockFd, 'utf8');
        } finally { if (lockFd !== undefined) fs.closeSync(lockFd); }
        const match = /^(\d+):[a-f0-9]{32}$/.exec(owner);
        if (!match) throw new Error('replay journal lock is malformed');
        const pid = Number(match[1]);
        if (!Number.isSafeInteger(pid) || pid < 1) throw new Error('replay journal lock owner is invalid');
        try { process.kill(pid, 0); throw new Error('replay journal is already in use'); }
        catch (error) { if (error?.code !== 'ESRCH') throw error; }

        const stale = `${lockFile}.stale-${process.pid}-${crypto.randomBytes(6).toString('hex')}`;
        try { fs.renameSync(lockFile, stale); }
        catch (error) { if (error?.code === 'ENOENT') continue; throw error; }
        try {
            const movedFd = fs.openSync(stale, fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0));
            let moved;
            try { moved = fs.readFileSync(movedFd, 'utf8'); } finally { fs.closeSync(movedFd); }
            if (moved !== owner) throw new Error('replay journal lock changed during stale-lock recovery');
            fs.unlinkSync(stale);
            const dirfd = fs.openSync(directory, 'r');
            try { fs.fsyncSync(dirfd); } finally { fs.closeSync(dirfd); }
        } catch (error) { throw error; }
    }
    throw new Error('could not acquire replay journal lock');
}

function decodeKey(key) {
    const raw = typeof key === 'string' && /^[A-Za-z0-9_-]{43}$/.test(key)
        ? Buffer.from(key, 'base64url')
        : Buffer.isBuffer(key) ? Buffer.from(key) : null;
    if (!raw || raw.length !== 32 || (typeof key === 'string' && raw.toString('base64url') !== key)) {
        throw new Error('command key must be a canonical 32-byte base64url value');
    }
    return raw;
}

function validInput({ method, pathname, requestId, expiresAt, body, now }) {
    const bytes = Buffer.isBuffer(body) ? body : Buffer.from(String(body ?? ''), 'utf8');
    if (!METHODS.has(method) || !ROUTES.has(pathname) || !ID_RE.test(String(requestId || '')) ||
        !Number.isSafeInteger(expiresAt) || !Number.isSafeInteger(now) ||
        expiresAt <= now || expiresAt > now + MAX_SKEW_MS || bytes.length > MAX_BODY_BYTES) {
        return null;
    }
    return bytes;
}

function digestBytes(bytes) {
    return crypto.createHash('sha256').update(bytes).digest('hex');
}

function canonical(method, pathname, requestId, expiresAt, bytes) {
    return `${method}\n${pathname}\n${requestId}\n${expiresAt}\n${digestBytes(bytes)}`;
}

export function signCommand(key, { method = 'POST', pathname, requestId, expiresAt, body = '', now = Date.now() }) {
    const bytes = validInput({ method, pathname, requestId, expiresAt, body, now });
    if (!bytes) throw new Error('invalid or expired command authentication input');
    const secret = decodeKey(key);
    try {
        return crypto.createHmac('sha256', secret).update(canonical(method, pathname, requestId, expiresAt, bytes), 'utf8').digest('base64url');
    } finally { secret.fill(0); }
}

export function verifyCommand(key, input) {
    const { method = 'POST', pathname, requestId, expiresAt, body = '', signature, now = Date.now() } = input || {};
    const bytes = validInput({ method, pathname, requestId, expiresAt, body, now });
    if (!bytes || typeof signature !== 'string' || !SIG_RE.test(signature)) return { ok: false };
    const secret = decodeKey(key);
    try {
        const expected = crypto.createHmac('sha256', secret).update(canonical(method, pathname, requestId, expiresAt, bytes), 'utf8').digest();
        const supplied = Buffer.from(signature, 'base64url');
        const ok = supplied.length === expected.length && crypto.timingSafeEqual(supplied, expected);
        expected.fill(0);
        supplied.fill(0);
        return ok ? { ok: true, requestId, expiresAt, digest: digestBytes(bytes) } : { ok: false };
    } finally { secret.fill(0); }
}

/**
 * Persist request reservations before a command can have side effects. Corrupt state, unsafe
 * permissions, or storage errors fail closed. A replay after a crash is rejected even when its
 * prior response had not yet been recorded.
 */
export function createPersistentReplayGuard({ file, maxEntries = 1024, fs = fsDefault, now = Date.now() } = {}) {
    if (typeof file !== 'string' || !file || !Number.isSafeInteger(maxEntries) || maxEntries < 1 || maxEntries > 4096 || !Number.isSafeInteger(now)) {
        throw new Error('invalid persistent replay guard configuration');
    }
    const directory = path.dirname(file);
    fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
    const directoryStat = fs.lstatSync(directory);
    if (!directoryStat.isDirectory()) throw new Error('replay journal directory is not a real directory');
    if (fs.realpathSync(directory) !== path.resolve(directory)) throw new Error('replay journal directory must not traverse symlinks');
    fs.chmodSync(directory, 0o700);
    if ((fs.statSync(directory).mode & 0o077) !== 0) throw new Error('replay journal directory is not private');
    const seen = new Map();
    // A failed fsync after rename leaves persistence uncertain. Never accept more work in this
    // process until restart/reload resolves whether the reservation reached durable storage.
    let poisoned = false;
    let closed = false;

    function persist() {
        const data = JSON.stringify({ version: 1, entries: [...seen.entries()] });
        if (Buffer.byteLength(data) > MAX_JOURNAL_BYTES) throw new Error('replay journal exceeds size limit');
        const temp = `${file}.tmp-${process.pid}-${crypto.randomBytes(6).toString('hex')}`;
        let fd;
        try {
            fd = fs.openSync(temp, 'wx', 0o600);
            fs.writeFileSync(fd, data, 'utf8');
            fs.fsyncSync(fd);
            fs.closeSync(fd); fd = undefined;
            fs.renameSync(temp, file);
            // A successful file fsync does not make the rename durable. The directory entry must
            // also be flushed; if the platform/filesystem cannot do that, fail closed rather
            // than acknowledge a replay reservation that may disappear after a crash.
            const dirfd = fs.openSync(directory, 'r');
            try { fs.fsyncSync(dirfd); } finally { fs.closeSync(dirfd); }
        } catch (error) {
            if (fd !== undefined) try { fs.closeSync(fd); } catch {}
            try { fs.unlinkSync(temp); } catch {}
            throw error;
        }
    }

    const releaseLock = acquireJournalLock(file, fs);
    try {
    if (fs.existsSync(file)) {
        const noFollow = fs.constants.O_NOFOLLOW || 0;
        const fd = fs.openSync(file, fs.constants.O_RDONLY | noFollow);
        let contents;
        try {
            const stat = fs.fstatSync(fd);
            if (!stat.isFile() || stat.size > MAX_JOURNAL_BYTES || (stat.mode & 0o077) !== 0) {
                throw new Error('replay journal is not a private regular file');
            }
            contents = fs.readFileSync(fd);
        } finally { fs.closeSync(fd); }
        const parsed = parseStrictJson(contents);
        if (!parsed || Array.isArray(parsed) || Object.getPrototypeOf(parsed) !== Object.prototype ||
            Object.keys(parsed).sort().join(',') !== 'entries,version' || parsed.version !== 1 ||
            !Array.isArray(parsed.entries) || parsed.entries.length > maxEntries) {
            throw new Error('invalid replay journal');
        }
        for (const pair of parsed.entries) {
            if (!Array.isArray(pair) || pair.length !== 2 || typeof pair[0] !== 'string' || !ID_RE.test(pair[0]) || seen.has(pair[0])) {
                throw new Error('invalid replay journal entry');
            }
            const value = pair[1];
            if (!value || Array.isArray(value) || Object.getPrototypeOf(value) !== Object.prototype ||
                Object.keys(value).sort().join(',') !== 'digest,expiresAt,response' ||
                !Number.isSafeInteger(value.expiresAt) || !/^[a-f0-9]{64}$/.test(value.digest) ||
                (value.response !== null && (!value.response || Array.isArray(value.response) ||
                    Object.getPrototypeOf(value.response) !== Object.prototype ||
                    Object.keys(value.response).sort().join(',') !== 'code,extra' ||
                    !Number.isInteger(value.response.code) || value.response.code < 100 || value.response.code > 599 ||
                    !value.response.extra || Array.isArray(value.response.extra) ||
                    Object.getPrototypeOf(value.response.extra) !== Object.prototype ||
                    Buffer.byteLength(JSON.stringify(value.response)) > 8192))) {
                throw new Error('invalid replay journal entry');
            }
            if (value.expiresAt >= now) seen.set(pair[0], value);
        }
        if (seen.size !== parsed.entries.length) {
            try { persist(); } catch (error) { poisoned = true; throw error; }
        }
    }
    } catch (error) {
        try { releaseLock(); } catch {}
        throw error;
    }

    const accept = function accept(requestId, expiresAt, digest, at = Date.now()) {
        if (closed) throw new Error('replay journal is closed');
        if (poisoned) throw new Error('replay journal persistence is uncertain; restart required');
        if (!ID_RE.test(String(requestId || '')) || !Number.isSafeInteger(expiresAt) || expiresAt < at ||
            expiresAt > at + MAX_SKEW_MS || !/^[a-f0-9]{64}$/.test(String(digest || '')) || !Number.isSafeInteger(at)) {
            return { ok: false, replay: false };
        }
        for (const [id, item] of seen) if (item.expiresAt < at) seen.delete(id);
        const existing = seen.get(requestId);
        if (existing) return { ok: existing.digest === digest, replay: true, response: existing.response };
        if (seen.size >= maxEntries) return { ok: false, replay: false };
        const entry = { digest, expiresAt, response: null };
        seen.set(requestId, entry);
        try { persist(); }
        catch (error) { poisoned = true; throw error; }
        return {
            ok: true,
            replay: false,
            save(response) {
                let serialized;
                try { serialized = JSON.stringify(response); }
                catch { throw new Error('invalid replay response'); }
                if (typeof serialized !== 'string' || Buffer.byteLength(serialized) > 8192) throw new Error('invalid replay response');
                let stored;
                try { stored = parseStrictJson(Buffer.from(serialized)); }
                catch { throw new Error('invalid replay response'); }
                if (!stored || Array.isArray(stored) || Object.getPrototypeOf(stored) !== Object.prototype ||
                    Object.keys(stored).sort().join(',') !== 'code,extra' || !Number.isInteger(stored.code) ||
                    stored.code < 100 || stored.code > 599 || !stored.extra || Array.isArray(stored.extra) ||
                    Object.getPrototypeOf(stored.extra) !== Object.prototype) throw new Error('invalid replay response');
                entry.response = stored;
                try { persist(); } catch (error) { poisoned = true; throw error; }
            },
        };
    };
    accept.close = () => {
        if (closed) return;
        closed = true;
        releaseLock();
    };
    return accept;
}
