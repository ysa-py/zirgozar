import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  safeChildEnv, selectXrayVersion, verifyWebSocketUpgrade,
  sanitizeVpngateConfig, createReplayGuard, appendBoundedLog, assertTrustedDownloadUrl, publicationFingerprint, CLOUDFLARED_PIN,
  createStatusCommandKey, statusCommandMac, verifyStatusCommand, parseJsonObjectNoDuplicateKeys,
} from '../agent/security.mjs';

const hash = 'a'.repeat(64);

test('child environment excludes GitHub tokens and all unapproved variables', () => {
  const env = safeChildEnv({ PATH: '/usr/bin', HOME: '/tmp', GITHUB_TOKEN: 'ghs-secret', AWS_SECRET_ACCESS_KEY: 'secret', LANG: 'C' }, { TUNNEL_TOKEN: 'only-cloudflared' });
  assert.deepEqual(env, { PATH: '/usr/bin', HOME: '/tmp', LANG: 'C', TUNNEL_TOKEN: 'only-cloudflared' });
});

test('Xray version selection is exact and rejects unknown versions', () => {
  const versions = { '26.11.9': { url: 'https://github.com/XTLS/Xray-core/releases/download/v26.11.9/x.zip', sha256: hash } };
  assert.equal(selectXrayVersion('', versions, '26.11.9'), '26.11.9');
  assert.equal(selectXrayVersion('26.11.9', versions, '26.9.9'), '26.11.9');
  assert.throws(() => selectXrayVersion('26.9.9', versions, '26.11.9'), /unsupported Xray version/);
  assert.throws(() => selectXrayVersion('26.11.9', { '26.11.9': { url: 'http://example.invalid/x', sha256: hash } }, '26.11.9'), /invalid pinned/);
});

test('WebSocket health requires a valid RFC 6455 handshake proof', () => {
  const key = crypto.randomBytes(16).toString('base64');
  const accept = crypto.createHash('sha1').update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
  const headers = { upgrade: 'websocket', connection: 'keep-alive, Upgrade', 'sec-websocket-accept': accept };
  assert.equal(verifyWebSocketUpgrade(101, headers, key), true);
  assert.equal(verifyWebSocketUpgrade(200, headers, key), false);
  assert.equal(verifyWebSocketUpgrade(101, { ...headers, 'sec-websocket-accept': 'wrong' }, key), false);
  assert.equal(verifyWebSocketUpgrade(101, { ...headers, connection: 'keep-alive' }, key), false);
});

test('VPN Gate configuration permits only a minimal remote-matched OpenVPN subset', () => {
  const source = [
    'client', 'dev tun', 'proto udp', 'remote vpn.example 1194 udp',
    'auth-user-pass', 'nobind', 'persist-key', 'persist-tun',
    '<ca>', '-----BEGIN CERTIFICATE-----', 'QUJD', '-----END CERTIFICATE-----', '</ca>',
  ].join('\n');
  const encoded = Buffer.from(source).toString('base64');
  const clean = sanitizeVpngateConfig(encoded, { host: 'vpn.example', ip: '203.0.113.1' });
  assert.match(clean, /remote vpn\.example 1194 udp/);
  assert.match(clean, /<ca>/);
  for (const bad of [
    source.replace('client', 'up /tmp/pwn'),
    source.replace('remote vpn.example 1194 udp', 'remote evil.example 1194 udp'),
    source.replace('dev tun', 'dev tap'),
    source.replace('client', 'config /etc/passwd'),
  ]) assert.throws(() => sanitizeVpngateConfig(Buffer.from(bad).toString('base64'), { host: 'vpn.example', ip: '203.0.113.1' }));
});

test('command replay guard rejects expiry and digest changes and returns cached idempotent result', () => {
  const guard = createReplayGuard({ maxEntries: 2 });
  const now = Date.now();
  const expiry = Math.floor(now / 1000) + 30;
  const id = 'request_identifier_123';
  const digest = 'b'.repeat(64);
  const first = guard(id, expiry, digest, now);
  assert.equal(first.ok, true);
  assert.equal(first.replay, false);
  first.save({ code: 200, body: 'done' });
  assert.deepEqual(guard(id, expiry, digest, now), { ok: true, replay: true, response: { code: 200, body: 'done' } });
  assert.equal(guard(id, expiry, 'c'.repeat(64), now).ok, false);
  assert.equal(guard('bad', expiry, digest, now).ok, false);
  assert.equal(guard('another_request_123', Math.floor(now / 1000) + 121, digest, now).ok, false);
});

test('log rotation remains bounded during repeated writes from a long-lived process', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-log-test-'));
  const file = path.join(dir, 'agent.log');
  try {
    appendBoundedLog(file, fs, '123456', 8);
    appendBoundedLog(file, fs, '789012', 8);
    assert.equal(fs.readFileSync(`${file}.1`, 'utf8'), '123456');
    assert.equal(fs.readFileSync(file, 'utf8'), '789012');
    appendBoundedLog(file, fs, 'XYZ', 8);
    assert.equal(fs.readFileSync(`${file}.1`, 'utf8'), '789012');
    assert.equal(fs.readFileSync(file, 'utf8'), 'XYZ');
    appendBoundedLog(file, fs, 'abcdefghijk', 8);
    assert.equal(fs.readFileSync(`${file}.1`, 'utf8'), 'XYZ');
    assert.equal(fs.readFileSync(file, 'utf8'), 'defghijk');
    assert.ok(fs.statSync(file).size <= 8);
    assert.ok(fs.statSync(`${file}.1`).size <= 8);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});


test('release-asset redirects are HTTPS and restricted to exact GitHub download hosts', () => {
  assert.equal(assertTrustedDownloadUrl('https://github.com/XTLS/Xray-core/releases/download/v26.11.9/Xray-linux-64.zip').hostname, 'github.com');
  assert.equal(assertTrustedDownloadUrl('https://release-assets.githubusercontent.com/assets/1').hostname, 'release-assets.githubusercontent.com');
  assert.throws(() => assertTrustedDownloadUrl('http://github.com/release.zip'), /untrusted/);
  assert.throws(() => assertTrustedDownloadUrl('https://github.com.evil.example/release.zip'), /untrusted/);
  assert.throws(() => assertTrustedDownloadUrl('https://github.com:8443/release.zip'), /untrusted/);
  assert.throws(() => assertTrustedDownloadUrl('https://evil.example/release.zip'), /untrusted/);
});

test('publication fingerprint coalesces unchanged semantic state despite revision increments', () => {
  const a = { phase: 'ready', hosts: ['a.example'], rev: 8, nested: { z: 1, a: 2 } };
  const b = { nested: { a: 2, z: 1 }, rev: 99, hosts: ['a.example'], phase: 'ready' };
  assert.equal(publicationFingerprint(a), publicationFingerprint(b));
  assert.notEqual(publicationFingerprint(a), publicationFingerprint({ ...b, hosts: ['b.example'] }));
});

test('cloudflared pin matches the verified official linux-amd64 release asset', () => {
  assert.equal(CLOUDFLARED_PIN.version, '2026.12.0');
  assert.equal(
    CLOUDFLARED_PIN.url,
    'https://github.com/cloudflare/cloudflared/releases/download/2026.12.0/cloudflared-linux-amd64',
  );
  assert.equal(
    CLOUDFLARED_PIN.sha256,
    '55a73f40dfac9bee4a3bde83d8e8ff9364ba35816c4921adca949dc4fb9ba3ef',
  );
  assert.match(CLOUDFLARED_PIN.sha256, /^[a-f0-9]{64}$/);
});


test('status-command HMAC matches the deterministic cross-language vector', () => {
  const key = Buffer.from(Array.from({ length: 32 }, (_, i) => i));
  const body = Buffer.from('{"cc":"DE","provider":"psiphon","requestId":"req-0001","expiresAt":1797148800}', 'utf8');
  assert.equal(crypto.createHash('sha256').update(body).digest('hex'),
    'bfae7285ac8b885d7623d4df05a0b3554f982856e5612fbde77ebee189152530');
  assert.equal(statusCommandMac({ key, method: 'POST', path: '/x', requestId: 'req-0001',
    expires: '1797148800', body }),
    '5a670ba0f417c24f3616230c45a73d54ed497eb9b0ab13b482f3ca3fd91c9359');
});

test('status-command verifier authenticates exact bytes, path, method, key and bounded freshness', () => {
  const key = createStatusCommandKey();
  assert.match(key, /^[A-Za-z0-9_-]{43}$/);
  const now = 1797148800000;
  const expires = '1797148860';
  const body = Buffer.from('{"cc":"DE","provider":"psiphon"}');
  const mac = statusCommandMac({ key, method: 'POST', path: '/x', requestId: 'request_identifier_123', expires, body });
  const base = { key, method: 'POST', path: '/x', requestId: 'request_identifier_123', expires, mac, body, now };
  assert.equal(verifyStatusCommand(base), true);
  assert.equal(verifyStatusCommand({ ...base, path: '/x/stop' }), false);
  assert.equal(verifyStatusCommand({ ...base, method: 'GET' }), false);
  assert.equal(verifyStatusCommand({ ...base, key: createStatusCommandKey() }), false);
  assert.equal(verifyStatusCommand({ ...base, body: Buffer.from(body.toString() + ' ') }), false);
  assert.equal(verifyStatusCommand({ ...base, expires: '1797149101' }), false);
  assert.equal(verifyStatusCommand({ ...base, expires: '01797148860' }), false);
  assert.equal(verifyStatusCommand({ ...base, mac: mac.toUpperCase() }), false);
});

test('status command JSON parser rejects duplicate keys, invalid shapes and trailing data', () => {
  assert.deepEqual(parseJsonObjectNoDuplicateKeys('{"cc":"DE","nested":{"a":1}}'), { cc: 'DE', nested: { a: 1 } });
  assert.throws(() => parseJsonObjectNoDuplicateKeys('{"cc":"DE","cc":"US"}'), /duplicate/);
  assert.throws(() => parseJsonObjectNoDuplicateKeys('{"x":{"a":1,"a":2}}'), /duplicate/);
  assert.throws(() => parseJsonObjectNoDuplicateKeys('[]'), /object/);
  assert.throws(() => parseJsonObjectNoDuplicateKeys('{"x":1} trailing'), /invalid|trailing/);
  assert.throws(() => parseJsonObjectNoDuplicateKeys('{"x":'.repeat(66) + '0' + '}'.repeat(66)), /nesting/);
});
