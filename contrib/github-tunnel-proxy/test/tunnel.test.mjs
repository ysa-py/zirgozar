import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { seal, INFO, ALG, envelopeSigningMessage, loadSigningKey } from '../agent/seal.mjs';
import { buildExitXrayConfig, exitSlots, parseVpngate } from '../agent/exits.mjs';
import { buildXrayConfig, STATUS_HOST } from '../agent/xray-config.mjs';

function openSealed(privateKey, envelope, expectedSession, publisherPublicKey) {
  assert.equal(envelope.alg, ALG);
  assert.ok(publisherPublicKey, 'pinned publisher key required');
  if (typeof envelope.sig !== 'string' || !/^[A-Za-z0-9_-]+$/.test(envelope.sig)) throw new Error('publisher signature missing or malformed');
  const signature = Buffer.from(envelope.sig, 'base64url');
  if (signature.length !== 64 || !crypto.verify(null, envelopeSigningMessage(envelope), publisherPublicKey, signature)) throw new Error('publisher signature verification failed');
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

test('publisher signing key is mandatory and must be Ed25519', () => {
  assert.throws(() => loadSigningKey(''), /GT_SIGNING_PRIVATE_KEY is required/);
  assert.throws(() => loadSigningKey('not a PEM key'));
  const rsa = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
  assert.throws(() => loadSigningKey(rsa.privateKey.export({ type: 'pkcs8', format: 'pem' })), /must be an Ed25519/);
});

test('X25519/HKDF/AES-256-GCM envelope seals the per-session status HMAC key', () => {
  const pair = crypto.generateKeyPairSync('x25519');
  const publisher = crypto.generateKeyPairSync('ed25519');
  const pub = pair.publicKey.export({ format: 'jwk' }).x;
  const statusCommandKey = crypto.randomBytes(32).toString('base64url');
  const payload = { phase: 'transport-reachable', hosts: ['example.invalid'], statusCommandKey };
  const envelope = seal(pub, 'session_123', payload, publisher.privateKey.export({ type: 'pkcs8', format: 'pem' }));
  assert.equal(envelope.v, 2);
  assert.equal(envelope.sid, 'session_123');
  assert.equal(JSON.stringify(envelope).includes(statusCommandKey), false);
  assert.deepEqual(openSealed(pair.privateKey, envelope, 'session_123', publisher.publicKey), payload);
  assert.throws(() => openSealed(pair.privateKey, envelope, 'another_session', publisher.publicKey), /authenticate|unable to authenticate/i);
  const changedCiphertext = Buffer.from(envelope.ct, 'base64url');
  changedCiphertext[0] ^= 0x01;
  const modified = { ...envelope, ct: changedCiphertext.toString('base64url') };
  assert.throws(() => openSealed(pair.privateKey, modified, 'session_123', publisher.publicKey));
  assert.throws(() => openSealed(pair.privateKey, envelope, 'session_123', crypto.generateKeyPairSync('ed25519').publicKey), /publisher signature/);
  const unsigned = { ...envelope }; delete unsigned.sig;
  assert.throws(() => openSealed(pair.privateKey, unsigned, 'session_123', publisher.publicKey), /publisher signature/);
  assert.throws(() => seal('invalid-key', 'session_123', payload, publisher.privateKey.export({ type: 'pkcs8', format: 'pem' })), /raw X25519/);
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
