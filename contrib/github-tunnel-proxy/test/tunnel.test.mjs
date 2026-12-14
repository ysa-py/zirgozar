import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createExitBroker, buildExitXrayConfig, exitSlots, parseVpngate } from '../agent/exits.mjs';
import { seal, INFO, ALG } from '../agent/seal.mjs';
import { openSealed as openSealedStrict } from '../agent/open-seal.mjs';
import { buildXrayConfig, STATUS_HOST } from '../agent/xray-config.mjs';

function sealRaw(clientPubRaw, sessionId, plaintext) {
  const clientPub = crypto.createPublicKey({ key: { kty: 'OKP', crv: 'X25519', x: clientPubRaw }, format: 'jwk' });
  const ephemeral = crypto.generateKeyPairSync('x25519');
  const epk = ephemeral.publicKey.export({ format: 'jwk' }).x;
  const shared = crypto.diffieHellman({ privateKey: ephemeral.privateKey, publicKey: clientPub });
  const salt = Buffer.concat([Buffer.from(epk, 'base64url'), Buffer.from(clientPubRaw, 'base64url')]);
  const key = Buffer.from(crypto.hkdfSync('sha256', shared, salt, Buffer.from(INFO), 32));
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  cipher.setAAD(Buffer.from(`${INFO}|${sessionId}`));
  const ct = Buffer.concat([cipher.update(plaintext), cipher.final(), cipher.getAuthTag()]);
  return { v: 2, alg: ALG, sid: sessionId, epk, iv: iv.toString('base64url'), ct: ct.toString('base64url') };
}

function openSealed(privateKey, envelope, expectedSession) {
  assert.equal(envelope.alg, ALG);
  const clientPub = crypto.createPublicKey(privateKey);
  const epk = crypto.createPublicKey({ key: { kty: 'OKP', crv: 'X25519', x: envelope.epk }, format: 'jwk' });
  const clientRaw = Buffer.from(clientPub.export({ format: 'jwk' }).x, 'base64url');
  const epkRaw = Buffer.from(envelope.epk, 'base64url');
  const shared = crypto.diffieHellman({ privateKey, publicKey: epk });
  const salt = Buffer.concat([epkRaw, clientRaw]);
  const key = Buffer.from(crypto.hkdfSync('sha256', shared, salt, Buffer.from(INFO), 32));
  const packed = Buffer.from(envelope.ct, 'base64url');
  const body = packed.subarray(0, -16);
  const tag = packed.subarray(-16);
  const decipher = crypto.createDecipheriv('aes-256-gcm', key, Buffer.from(envelope.iv, 'base64url'));
  decipher.setAAD(Buffer.from(`${INFO}|${expectedSession}`));
  decipher.setAuthTag(tag);
  return JSON.parse(Buffer.concat([decipher.update(body), decipher.final()]).toString('utf8'));
}

test('X25519/HKDF/AES-256-GCM envelope round-trips and authenticates session metadata', () => {
  const pair = crypto.generateKeyPairSync('x25519');
  const pub = pair.publicKey.export({ format: 'jwk' }).x;
  const payload = { phase: 'ready', hosts: ['example.invalid'], commandKey: crypto.randomBytes(32).toString('base64url') };
  const envelope = seal(pub, 'session_123', payload);
  assert.equal(envelope.v, 2);
  assert.equal(envelope.sid, 'session_123');
  assert.deepEqual(openSealed(pair.privateKey, envelope, 'session_123'), payload);
  assert.throws(() => openSealed(pair.privateKey, envelope, 'another_session'), /authenticate|unable to authenticate/i);
  const changedCiphertext = Buffer.from(envelope.ct, 'base64url');
  changedCiphertext[0] ^= 0x01;
  const modified = { ...envelope, ct: changedCiphertext.toString('base64url') };
  assert.throws(() => openSealed(pair.privateKey, modified, 'session_123'));
  assert.throws(() => seal('invalid-key', 'session_123', payload), /raw X25519/);
});

test('fixed v2 session vector opens and rejects wrong key, identity, expiry and malformed envelopes', () => {
  // Deterministic protocol fixture: fixed X25519 client key, ephemeral public key and nonce.
  const vectorClientPublic = ['pOCSkrZR', 'wni5dyxW', 'n1-puxPZ', 'BrRqtoyd', '-dwrRAn4', 'ogk'].join('');
  const clientPrivate = crypto.createPrivateKey({
    key: {
      kty: 'OKP', crv: 'X25519',
      // Derive deterministic, test-only private material at runtime so no encoded private-key
      // blob is committed and mistaken for a real credential by secret scanners.
      d: Buffer.alloc(32, 1).toString('base64url'),
      x: vectorClientPublic,
    },
    format: 'jwk',
  });
  const envelope = {
    v: 2,
    alg: 'x25519-hkdf-sha256-aes256gcm',
    sid: 'vector_session_01',
    epk: 'zo060cy2M-x7cMF4FKXHbs0CloUFDTRHRboFhw5YfVk',
    iv: 'AAECAwQFBgcICQoL',
    ct: 'RiS7DgrIIziv2uwFUXMrXT5htsPxlWDrnyfbsaJsGW898B72iNxVpyBJnetBhkKTPQxEzJozp710QJBm02M',
  };
  assert.equal(clientPrivate.export({ format: 'jwk' }).x, vectorClientPublic);
  const expectedPayload = { v: 1, phase: 'ready', endsAt: 4102444800000 };
  assert.deepEqual(openSealedStrict(clientPrivate, envelope, envelope.sid, 2000000000000), expectedPayload);

  const wrongPair = crypto.generateKeyPairSync('x25519');
  assert.throws(() => openSealedStrict(wrongPair.privateKey, envelope, envelope.sid, 2000000000000), /authentication failed/);
  assert.throws(() => openSealedStrict(clientPrivate, envelope, 'different_session', 2000000000000), /identity or protocol mismatch/);
  assert.throws(() => openSealedStrict(clientPrivate, envelope, envelope.sid, 4200000000000), /expired/);
  const noExpiry = seal(clientPrivate.export({ format: 'jwk' }).x, envelope.sid, { phase: 'ready' });
  assert.throws(() => openSealedStrict(clientPrivate, noExpiry, envelope.sid, 2000000000000), /expired or has no valid endsAt/);
  const duplicatePayload = sealRaw(clientPrivate.export({ format: 'jwk' }).x, envelope.sid,
    Buffer.from('{"endsAt":4102444800000,"nested":{"key":1,"key":2}}'));
  assert.throws(() => openSealedStrict(clientPrivate, duplicatePayload, envelope.sid, 2000000000000), /duplicate JSON object key/);
  const escapedDuplicate = sealRaw(clientPrivate.export({ format: 'jwk' }).x, envelope.sid,
    Buffer.from('{"endsAt":4102444800000,"a":1,"\\u0061":2}'));
  assert.throws(() => openSealedStrict(clientPrivate, escapedDuplicate, envelope.sid, 2000000000000), /duplicate JSON object key/);
  const nested64 = sealRaw(clientPrivate.export({ format: 'jwk' }).x, envelope.sid,
    Buffer.from(`{"endsAt":4102444800000,"nested":${'['.repeat(63)}0${']'.repeat(63)}}`));
  assert.equal(openSealedStrict(clientPrivate, nested64, envelope.sid, 2000000000000).endsAt, 4102444800000);
  const excessiveNesting = sealRaw(clientPrivate.export({ format: 'jwk' }).x, envelope.sid,
    Buffer.from(`{"endsAt":4102444800000,"nested":${'['.repeat(64)}0${']'.repeat(64)}}`));
  assert.throws(() => openSealedStrict(clientPrivate, excessiveNesting, envelope.sid, 2000000000000), /nesting exceeds limit/);
  assert.throws(() => openSealedStrict(clientPrivate, envelope, envelope.sid, Number.NaN), /clock value/);
  assert.throws(() => openSealedStrict(clientPrivate, { ...envelope, ct: envelope.ct.slice(0, -4) }, envelope.sid, 2000000000000));
  assert.throws(() => openSealedStrict(clientPrivate, { ...envelope, epk: 'not-a-key' }, envelope.sid, 2000000000000));
  assert.throws(() => openSealedStrict(clientPrivate, { ...envelope, unexpected: true }, envelope.sid, 2000000000000), /malformed/);
  const damaged = Buffer.from(envelope.ct, 'base64url');
  damaged[0] ^= 1;
  assert.throws(() => openSealedStrict(clientPrivate, { ...envelope, ct: damaged.toString('base64url') }, envelope.sid, 2000000000000), /authentication failed/);
  // Opening is intentionally stateless: callers must persist consumed session IDs to prevent replay.
  assert.deepEqual(openSealedStrict(clientPrivate, envelope, envelope.sid, 2000000000000), expectedPayload);
});

test('Psiphon exit explicitly blocks UDP and never includes a direct UDP fallback', () => {
  const cfg = buildExitXrayConfig({ port: 21101, provider: 'psiphon', psiphonPort: 21201 });
  assert.equal(cfg.inbounds[0].settings.udp, false);
  assert.ok(cfg.outbounds.some(x => x.tag === 'out' && x.protocol === 'socks'));
  assert.ok(cfg.outbounds.some(x => x.tag === 'udp-block' && x.protocol === 'blackhole'));
  assert.ok(cfg.routing.rules.some(x => x.network === 'udp' && x.outboundTag === 'udp-block'));
  assert.ok(!cfg.outbounds.some(x => x.protocol === 'freedom'));
  assert.equal(Object.hasOwn(cfg, 'dns'), false);
});

test('VPN Gate exit binds to its dedicated tunnel interface and rejects malformed device names', () => {
  const cfg = buildExitXrayConfig({ port: 21101, provider: 'vpngate', dev: 'tun21' });
  assert.equal(cfg.inbounds[0].settings.udp, true);
  assert.equal(cfg.outbounds[0].streamSettings.sockopt.interface, 'tun21');
  assert.throws(() => buildExitXrayConfig({ port: 21101, provider: 'vpngate', dev: 'eth0' }), /bad tun device/);
});

test('stopping an exit while its provider binary is resolving cancels the stale generation before spawn', async () => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-exit-stop-race-'));
  let releaseBinary;
  let spawnCalls = 0;
  const binaryPromise = new Promise(resolve => { releaseBinary = resolve; });
  const broker = createExitBroker({
    work, log: () => {}, sleep: async () => {}, pexec: async () => ({ stdout: '' }), xrayBin: '/bin/true',
    fetchPinned: () => binaryPromise,
    spawnProcess: () => { spawnCalls++; throw new Error('stale generation must not spawn'); },
  });
  broker.init(Array.from({ length: 6 }, (_, i) => `uuid-${i + 1}`));
  try {
    assert.equal(broker.request('SE').state, 'starting');
    const stopped = broker.stop('x1');
    releaseBinary('/tmp/not-used');
    assert.equal((await stopped).state, 'idle');
    assert.equal(spawnCalls, 0);
    assert.equal(broker.publicState().exits.length, 0);
  } finally {
    await broker.stopAll();
    fs.rmSync(work, { recursive: true, force: true });
  }
});

test('stopping during VPN Gate startup drains the pending lane before allowing slot reuse', async () => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-vpngate-stop-race-'));
  const xrayBin = path.join(work, 'xray');
  fs.writeFileSync(xrayBin, 'test-only fake binary');
  let markOpenvpnStarted;
  let releaseOpenvpn;
  const openvpnStarted = new Promise(resolve => { markOpenvpnStarted = resolve; });
  const openvpnGate = new Promise(resolve => { releaseOpenvpn = resolve; });
  const commands = [];
  let spawnCalls = 0;
  const config = Buffer.from([
    'client', 'dev tun', 'proto udp', 'remote vpn.example 1194 udp', 'nobind',
    '<ca>', '-----BEGIN CERTIFICATE-----', 'QUJD', '-----END CERTIFICATE-----', '</ca>',
  ].join('\n')).toString('base64');
  const csv = ['vpn.example,198.51.100.10,100,10,5000,,JP,,,,,,,,"' + config + '"'].join('\n');
  const broker = createExitBroker({
    work, log: () => {}, sleep: async () => {}, xrayBin,
    fetchPinned: async () => { throw new Error('unexpected download'); },
    fetchImpl: async () => ({ ok: true, text: async () => csv }),
    pexec: async (executable, args) => {
      commands.push([executable, args]);
      if (executable === 'which') return { stdout: '/usr/sbin/openvpn' };
      if (executable === 'sudo' && args[0] === 'openvpn') { markOpenvpnStarted(); return openvpnGate; }
      if (args[0] === 'cat') return { stdout: '' };
      return { stdout: '' };
    },
    spawnProcess: () => { spawnCalls++; throw new Error('cancelled VPN Gate startup must not spawn Xray'); },
  });
  broker.init(Array.from({ length: 6 }, (_, i) => `uuid-${i + 1}`));
  try {
    await broker.refreshCatalog();
    assert.equal(broker.request('JP', 'vpngate').state, 'starting');
    await openvpnStarted;
    const stopped = broker.stop('x1');
    releaseOpenvpn({ stdout: '' });
    assert.equal((await stopped).state, 'idle');
    assert.ok(commands.some(([exe, args]) => exe === 'sudo' && args[0] === 'ip' && args[1] === 'route' && args[2] === 'flush'),
      'pending policy route cleanup runs before stop resolves');
    assert.equal(spawnCalls, 0);
    assert.equal(broker.publicState().exits.length, 0);
  } finally {
    releaseOpenvpn({ stdout: '' });
    await broker.stopAll();
    fs.rmSync(work, { recursive: true, force: true });
  }
});

test('exit slot allocation preserves stable IDs and ports', () => {
  assert.deepEqual(exitSlots(['a', 'b']), [
    { id: 'x1', uuid: 'a', port: 21101 }, { id: 'x2', uuid: 'b', port: 21102 },
  ]);
});

test('VPN Gate parser accepts only country-coded rows with IPv4 endpoint and config', () => {
  const fields = ['vpn.example', '198.51.100.10', '100', '10', '5000', '', 'JP', '', '', '', '', '', '', '', Buffer.from('client').toString('base64')];
  const parsed = parseVpngate(fields.join(','));
  assert.equal(parsed.JP.length, 1);
  const quoted = fields.slice(); quoted[14] = `\"${quoted[14]}\"`;
  assert.equal(parseVpngate(quoted.join(',')).JP.length, 1);
  assert.equal(parseVpngate(fields.map((v, i) => i === 6 ? 'JPN' : v).join(',')).JP, undefined);
  assert.equal(parseVpngate(fields.map((v, i) => i === 1 ? '999.1.1.1' : v).join(',')).JP, undefined);
});

test('main Xray config routes status channel specifically before private IP block', () => {
  const cfg = buildXrayConfig({ uuid: '00000000-0000-4000-8000-000000000001', wsPath: '/private-path' });
  assert.equal(cfg.inbounds[0].listen, '127.0.0.1');
  assert.equal(cfg.routing.rules[0].domain[0], `full:${STATUS_HOST}`);
  assert.equal(cfg.routing.rules[0].outboundTag, 'status');
  assert.ok(cfg.routing.rules.some(x => x.ip?.includes('geoip:private') && x.outboundTag === 'block'));
  // Resolve unmatched hostnames before applying IP rules, so private/metadata IP blocks
  // also cover names that resolve to those addresses (actual pinned-Xray integration test pending).
  assert.equal(cfg.routing.domainStrategy, 'IPIfNonMatch');
  assert.ok(cfg.routing.rules.some(x => x.ip?.includes('169.254.169.254/32') && x.outboundTag === 'block'));
});
