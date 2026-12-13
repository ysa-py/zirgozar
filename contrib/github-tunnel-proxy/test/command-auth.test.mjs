import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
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

        guard = createPersistentReplayGuard({ file, maxEntries: 4, now });
        const pendingReplay = guard(request.requestId, request.expiresAt, digest, now);
        assert.equal(pendingReplay.ok, true);
        assert.equal(pendingReplay.replay, true);
        assert.equal(pendingReplay.response, null);

        accepted.save({ code: 200, extra: { asked: { id: 'x1' } } });
        guard = createPersistentReplayGuard({ file, maxEntries: 4, now });
        const replay = guard(request.requestId, request.expiresAt, digest, now);
        assert.equal(replay.ok, true);
        assert.equal(replay.replay, true);
        assert.deepEqual(replay.response, { code: 200, extra: { asked: { id: 'x1' } } });
        assert.equal(guard(request.requestId, request.expiresAt, 'a'.repeat(64), now).ok, false);
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('persistent replay journal does not acknowledge a reservation when directory fsync fails', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-fsync-'));
    const file = path.join(dir, 'state', 'requests.json');
    const failingFs = Object.create(fs);
    failingFs.fsyncSync = (fd) => {
        if (fs.fstatSync(fd).isDirectory()) {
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
        // The rename may already be visible even though it was not durably acknowledged. A fresh
        // guard must treat that reservation as spent; this preserves fail-closed crash semantics.
        const ordinaryGuard = createPersistentReplayGuard({ file, now });
        const retry = ordinaryGuard(request.requestId, request.expiresAt, digest, now);
        assert.equal(retry.ok, true);
        assert.equal(retry.replay, true);
        assert.equal(retry.response, null);
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('persistent replay journal fails closed on corrupt or group/world-readable state', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-replay-invalid-'));
    const file = path.join(dir, 'state.json');
    try {
        fs.writeFileSync(file, '{not-json', { mode: 0o600 });
        assert.throws(() => createPersistentReplayGuard({ file, now }), SyntaxError);
        fs.writeFileSync(file, JSON.stringify({ version: 1, entries: [] }), { mode: 0o644 });
        fs.chmodSync(file, 0o644);
        assert.throws(() => createPersistentReplayGuard({ file, now }), /private regular file/);
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});
