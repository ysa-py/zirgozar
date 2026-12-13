import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { signCommand } from '../agent/command-auth.mjs';
import { createPersistentReplayGuard } from '../agent/command-auth.mjs';
import { createCommandHandler } from '../agent/command-server.mjs';

async function withServer(handler, callback) {
    const server = http.createServer(handler);
    await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
    try { await callback(`http://127.0.0.1:${server.address().port}`); }
    finally { await new Promise((resolve) => server.close(resolve)); }
}

function makeSignedRequest(key, now, pathname, requestId, body, overrides = {}) {
    const expiresAt = now + 30_000;
    const signature = signCommand(key, { method: 'POST', pathname, requestId, expiresAt, body, now });
    return {
        method: 'POST',
        headers: {
            'content-type': 'application/json',
            'x-gt-request-id': requestId,
            'x-gt-expires': String(expiresAt),
            'x-gt-auth': signature,
            ...overrides,
        },
        body,
    };
}

test('real HTTP command endpoint authenticates, persists before execution and serves idempotent retry', async () => {
    const now = 1_800_000_000_000;
    const key = crypto.randomBytes(32).toString('base64url');
    const requestId = 'integration-request-123456';
    const bytes = Buffer.from('{"cc":"US","provider":"vpngate"}');
    const digest = crypto.createHash('sha256').update(bytes).digest('hex');
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-command-http-'));
    const journal = path.join(dir, 'journal.json');
    let executions = 0;
    const makeHandler = () => createCommandHandler({
        commandKey: key,
        acceptRequest: createPersistentReplayGuard({ file: journal, now }),
        now: () => now,
        execute: async (route, command) => {
            executions++;
            assert.equal(route, '/x');
            assert.equal(command.cc, 'US');
            return { asked: { id: 'x1' } };
        },
        sealResponse: (extra, instant) => ({ sealed: extra, at: instant }),
    });
    try {
        await withServer(makeHandler(), async (base) => {
            let response = await fetch(`${base}/x`, makeSignedRequest(key, now, '/x', requestId, bytes));
            assert.equal(response.status, 200);
            assert.deepEqual(await response.json(), { sealed: { asked: { id: 'x1' } }, at: now });
            assert.equal(executions, 1);

            response = await fetch(`${base}/x`, makeSignedRequest(key, now, '/x', requestId, bytes));
            assert.equal(response.status, 200);
            assert.deepEqual(await response.json(), { sealed: { asked: { id: 'x1' } }, at: now });
            assert.equal(executions, 1, 'retries return the saved result without repeating the side effect');
        });

        // A new handler instance reloads the same on-disk journal, modeling a process restart.
        await withServer(makeHandler(), async (base) => {
            const response = await fetch(`${base}/x`, makeSignedRequest(key, now, '/x', requestId, bytes));
            assert.equal(response.status, 200);
            assert.deepEqual(await response.json(), { sealed: { asked: { id: 'x1' } }, at: now });
            assert.equal(executions, 1);
        });

        const changed = Buffer.from('{"cc":"US","provider":"psiphon"}');
        await withServer(makeHandler(), async (base) => {
            const response = await fetch(`${base}/x`, makeSignedRequest(key, now, '/x', requestId, changed));
            assert.equal(response.status, 409, 'same request ID cannot be rebound to a new body');
            assert.equal(executions, 1);
        });
        assert.equal(fs.statSync(journal).mode & 0o777, 0o600);
        assert.equal(digest.length, 64);
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('HTTP command endpoint enforces the 20-per-minute authenticated command limit', async () => {
    const now = 1_800_000_000_000;
    const key = crypto.randomBytes(32).toString('base64url');
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-command-limit-'));
    let executions = 0;
    const handler = createCommandHandler({
        commandKey: key,
        acceptRequest: createPersistentReplayGuard({ file: path.join(dir, 'journal.json'), now }),
        now: () => now,
        execute: async () => { executions++; return {}; },
        sealResponse: (extra) => extra,
    });
    try {
        await withServer(handler, async (base) => {
            for (let index = 0; index < 21; index++) {
                const requestId = `rate-limit-request-${String(index).padStart(4, '0')}`;
                const response = await fetch(`${base}/x`, makeSignedRequest(key, now, '/x', requestId, Buffer.from('{"cc":"US"}')));
                assert.equal(response.status, index < 20 ? 200 : 429);
                if (index === 20) assert.equal(response.headers.get('retry-after'), '60');
            }
        });
        assert.equal(executions, 20);
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('HTTP command endpoint rejects bad MACs, bad routes, stale signatures and body tampering', async () => {
    const now = 1_800_000_000_000;
    let clock = now;
    const key = crypto.randomBytes(32).toString('base64url');
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-command-negative-'));
    let executions = 0;
    const handler = createCommandHandler({
        commandKey: key,
        acceptRequest: createPersistentReplayGuard({ file: path.join(dir, 'journal.json'), now }),
        now: () => clock,
        execute: async () => { executions++; return {}; },
        sealResponse: (extra) => extra,
    });
    try {
        await withServer(handler, async (base) => {
            let response = await fetch(`${base}/x`, {
                ...makeSignedRequest(key, now, '/x', 'bad-signature-request-123', Buffer.from('{"cc":"US"}')),
                headers: { 'x-gt-request-id': 'bad-signature-request-123', 'x-gt-expires': String(now + 30_000), 'x-gt-auth': 'A'.repeat(43) },
            });
            assert.equal(response.status, 401);

            const signed = makeSignedRequest(key, now, '/x', 'tamper-request-identifier-1', Buffer.from('{"cc":"US"}'));
            response = await fetch(`${base}/x`, { ...signed, body: '{"cc":"CA"}' });
            assert.equal(response.status, 401);

            response = await fetch(`${base}/unknown`, makeSignedRequest(key, now, '/x', 'wrong-path-request-id-123', Buffer.from('{}')));
            assert.equal(response.status, 404);
            response = await fetch(`${base}/x?unexpected=1`, makeSignedRequest(key, now, '/x', 'query-route-request-id-1234', Buffer.from('{}')));
            assert.equal(response.status, 404);

            const expired = makeSignedRequest(key, now, '/x', 'expired-request-id-123456', Buffer.from('{"cc":"US"}'));
            clock = now + 30_001;
            response = await fetch(`${base}/x`, expired);
            assert.equal(response.status, 401);
            assert.equal(executions, 0);
        });
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});
