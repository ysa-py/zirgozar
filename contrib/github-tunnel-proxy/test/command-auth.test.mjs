import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { signCommand, verifyCommand, createPersistentReplayGuard } from '../agent/command-auth.mjs';

const key = crypto.randomBytes(32).toString('base64url');
const now = 1_800_000_000_000;
const request = {
    method: 'POST', pathname: '/x', requestId: 'request-identifier_1234',
    expiresAt: now + 30_000, body: Buffer.from('{"cc":"US","provider":"vpngate"}'), now,
};

test('HMAC wire format matches an independently calculated deterministic vector', () => {
    const vector = {
        key: Buffer.from(Array.from({ length: 32 }, (_, index) => index)).toString('base64url'),
        method: 'POST', pathname: '/x', requestId: 'vector-request-id-0001',
        expiresAt: 1_800_000_030_000,
        body: Buffer.from('{"cc":"US","provider":"vpngate"}'),
        now: 1_800_000_000_000,
    };
    const signature = signCommand(vector.key, vector);
    assert.equal(Buffer.from(signature, 'base64url').toString('hex'),
        'f4761d62d4f4ac2d96044cfc1a69981615888b6deb6d623c231b8bf9aa4cabbb');
    assert.deepEqual(verifyCommand(vector.key, { ...vector, signature }), {
        ok: true, requestId: vector.requestId, expiresAt: vector.expiresAt,
        digest: 'df1313a9242862f8c44936431f1a25d77726b8035da524f65cf9399ee9799f32',
    });
});

test('MAC binds command method, path, request ID, expiry and exact body bytes', () => {
    const signature = signCommand(key, request);
    assert.match(signature, /^[A-Za-z0-9_-]{43}$/);
    assert.deepEqual(verifyCommand(key, { ...request, signature }), {
        ok: true, requestId: request.requestId, expiresAt: request.expiresAt,
        digest: crypto.createHash('sha256').update(request.body).digest('hex'),
    });
    for (const changed of [
        { pathname: '/x/stop' }, { method: 'GET' }, { requestId: 'other-request-identifier' },
        { expiresAt: request.expiresAt + 1 }, { body: Buffer.from('{"cc":"US","provider":"psiphon"}') },
    ]) {
        assert.deepEqual(verifyCommand(key, { ...request, ...changed, signature }), { ok: false });
    }
    assert.deepEqual(verifyCommand(crypto.randomBytes(32).toString('base64url'), { ...request, signature }), { ok: false });
});

test('authentication rejects malformed keys, unknown routes, stale/far-future expiry and oversized bodies', () => {
    assert.throws(() => signCommand('short', request), /32-byte/);
    assert.throws(() => signCommand(key, { ...request, pathname: '/admin' }), /invalid/);
    assert.throws(() => signCommand(key, { ...request, expiresAt: now }), /invalid/);
    assert.throws(() => signCommand(key, { ...request, expiresAt: now + 60_001 }), /invalid/);
    assert.throws(() => signCommand(key, { ...request, body: Buffer.alloc(4097) }), /invalid/);
    assert.deepEqual(verifyCommand(key, { ...request, expiresAt: now - 1, signature: signCommand(key, request) }), { ok: false });
});

test('persistent replay journal reserves before side effects and replays cached responses after restart', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-'));
    const file = path.join(dir, 'state', 'requests.json');
    const digest = crypto.createHash('sha256').update(request.body).digest('hex');
    try {
        let guard = createPersistentReplayGuard({ file, maxEntries: 4, now });
        const accepted = guard(request.requestId, request.expiresAt, digest, now);
        assert.equal(accepted.ok, true);
        assert.equal(accepted.replay, false);
        assert.equal((fs.statSync(file).mode & 0o777), 0o600);
        assert.equal((fs.statSync(path.dirname(file)).mode & 0o777), 0o700);
        accepted.save({ code: 200, extra: { asked: { id: 'x1' } } });
        guard.close();

        guard = createPersistentReplayGuard({ file, maxEntries: 4, now });
        const replay = guard(request.requestId, request.expiresAt, digest, now);
        assert.equal(replay.ok, true);
        assert.equal(replay.replay, true);
        assert.deepEqual(replay.response, { code: 200, extra: { asked: { id: 'x1' } } });
        assert.equal(guard(request.requestId, request.expiresAt, 'a'.repeat(64), now).ok, false);
        const pendingId = 'pending-request-id-0001';
        assert.equal(guard(pendingId, request.expiresAt, digest, now).ok, true);
        guard.close();

        guard = createPersistentReplayGuard({ file, maxEntries: 4, now });
        const pendingReplay = guard(pendingId, request.expiresAt, digest, now);
        assert.equal(pendingReplay.ok, true);
        assert.equal(pendingReplay.replay, true);
        assert.equal(pendingReplay.response, null);
        guard.close();
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('persistent replay journal does not acknowledge a reservation when directory fsync fails', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-fsync-'));
    const file = path.join(dir, 'state', 'requests.json');
    const failingFs = Object.create(fs);
    let directorySyncs = 0;
    failingFs.fsyncSync = (fd) => {
        if (fs.fstatSync(fd).isDirectory() && ++directorySyncs === 2) {
            const error = new Error('simulated directory fsync failure');
            error.code = 'EIO';
            throw error;
        }
        return fs.fsyncSync(fd);
    };
    const digest = crypto.createHash('sha256').update(request.body).digest('hex');
    try {
        const guard = createPersistentReplayGuard({ file, fs: failingFs, now });
        assert.throws(() => guard(request.requestId, request.expiresAt, digest, now), /directory fsync failure/);
        // The rename may already be visible even though it was not durably acknowledged. This
        // process must be poisoned too: retrying here could otherwise accept the same ID twice.
        assert.throws(() => guard(request.requestId, request.expiresAt, digest, now), /restart required/);
        // A fresh guard must treat any visible reservation as spent; if it is absent, the first
        // command was never acknowledged and therefore had no side effect.
        guard.close();
        const ordinaryGuard = createPersistentReplayGuard({ file, now });
        const retry = ordinaryGuard(request.requestId, request.expiresAt, digest, now);
        assert.equal(retry.ok, true);
        assert.equal(retry.replay, true);
        assert.equal(retry.response, null);
        ordinaryGuard.close();
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('persistent replay journal removes its partial lock when lock initialization fails', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-lock-write-'));
    const file = path.join(dir, 'journal.json');
    const failingFs = Object.create(fs);
    failingFs.writeFileSync = () => { const error = new Error('simulated lock write failure'); error.code = 'ENOSPC'; throw error; };
    try {
        assert.throws(() => createPersistentReplayGuard({ file, fs: failingFs, now }), /lock write failure/);
        assert.equal(fs.existsSync(`${file}.lock`), false, 'partial lock does not strand the journal');
        const guard = createPersistentReplayGuard({ file, now });
        guard.close();
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('persistent replay journal stays closed if lock-removal durability fails', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-lock-close-'));
    const file = path.join(dir, 'journal.json');
    const failingFs = Object.create(fs);
    let directorySyncs = 0;
    failingFs.fsyncSync = (fd) => {
        if (fs.fstatSync(fd).isDirectory() && ++directorySyncs === 2) {
            const error = new Error('simulated lock removal fsync failure');
            error.code = 'EIO';
            throw error;
        }
        return fs.fsyncSync(fd);
    };
    try {
        const guard = createPersistentReplayGuard({ file, fs: failingFs, now });
        assert.throws(() => guard.close(), /lock removal fsync failure/);
        assert.throws(() => guard(request.requestId, request.expiresAt,
            crypto.createHash('sha256').update(request.body).digest('hex'), now), /closed/);
        assert.equal(fs.existsSync(`${file}.lock`), false);
        const next = createPersistentReplayGuard({ file, now });
        next.close();
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('persistent replay journal serializes guard instances and recovers a dead-owner lock', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-lock-'));
    const file = path.join(dir, 'journal.json');
    const lockFile = `${file}.lock`;
    try {
        const guard = createPersistentReplayGuard({ file, now });
        assert.throws(() => createPersistentReplayGuard({ file, now }), /already in use/);
        guard.close();

        fs.writeFileSync(lockFile, '2147483647:0123456789abcdef0123456789abcdef', { mode: 0o600 });
        fs.chmodSync(lockFile, 0o600);
        const recovered = createPersistentReplayGuard({ file, now });
        assert.equal(fs.readFileSync(lockFile, 'utf8').startsWith(`${process.pid}:`), true);
        recovered.close();
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('persistent replay journal excludes a simultaneous writer in another process', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-process-'));
    const file = path.join(dir, 'journal.json');
    const moduleUrl = new URL('../agent/command-auth.mjs', import.meta.url).href;
    const script = 'const { createPersistentReplayGuard } = await import(process.argv[2]); const guard = createPersistentReplayGuard({ file: process.argv[1] }); console.log("ready"); process.stdin.once("end", () => { guard.close(); }); process.stdin.resume();';
    const child = spawn(process.execPath, ['--input-type=module', '-e', script, file, moduleUrl], { stdio: ['pipe', 'pipe', 'pipe'] });
    let stderr = '';
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', chunk => { stderr += chunk; });
    try {
        const lines = createInterface({ input: child.stdout });
        let ready = false;
        for await (const line of lines) {
            if (line === 'ready') { ready = true; break; }
        }
        assert.equal(ready, true, `lock-holding process failed to start: ${stderr}`);
        assert.equal(Number(fs.readFileSync(`${file}.lock`, 'utf8').split(':', 1)[0]), child.pid);
        assert.throws(() => createPersistentReplayGuard({ file, now }), /already in use/);
        child.stdin.end();
        const [code, signal] = await once(child, 'exit');
        assert.equal(code, 0, `child exited ${signal ?? code}: ${stderr}`);
    } finally {
        if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL');
        fs.rmSync(dir, { recursive: true, force: true });
    }
});

test('persistent replay journal refuses symlinked parent paths without chmodding the target', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-parent-link-'));
    const target = path.join(dir, 'target');
    const alias = path.join(dir, 'alias');
    const stateDir = path.join(target, 'state');
    fs.mkdirSync(stateDir, { recursive: true });
    fs.chmodSync(stateDir, 0o755);
    fs.symlinkSync(target, alias, 'dir');
    try {
        assert.throws(() => createPersistentReplayGuard({ file: path.join(alias, 'state', 'journal.json'), now }), /must not traverse symlinks/);
        assert.equal(fs.statSync(stateDir).mode & 0o777, 0o755, 'rejected symlink target permissions remain unchanged');
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('persistent replay journal fails closed on corrupt or group/world-readable state', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-invalid-'));
    const file = path.join(dir, 'state.json');
    try {
        fs.writeFileSync(file, '{not-json', { mode: 0o600 });
        assert.throws(() => createPersistentReplayGuard({ file, now }), /invalid JSON string/);
        fs.writeFileSync(file, JSON.stringify({ version: 1, entries: [] }), { mode: 0o644 });
        fs.chmodSync(file, 0o644);
        assert.throws(() => createPersistentReplayGuard({ file, now }), /private regular file/);
        fs.writeFileSync(file, '{"version":1,"entries":[],"\\u0065ntries":[]}');
        fs.chmodSync(file, 0o600);
        assert.throws(() => createPersistentReplayGuard({ file, now }), /duplicate JSON object key/);
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});
