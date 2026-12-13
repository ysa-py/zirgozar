// --- GitHub Tunnel runner: seal the session for the one client that dispatched it ---
// Every envelope is signed by a separately provisioned Ed25519 publisher key. The OpenWrt
// client pins the matching public key out-of-band; X25519 only provides recipient confidentiality.
import crypto from 'node:crypto';

export const INFO = 'vip-gt-session-v2';
export const ALG = 'x25519-hkdf-sha256-aes256gcm';
export const SIGNING_DOMAIN = 'vip-gt-envelope-v1';

const b64u = (buf) => Buffer.from(buf).toString('base64url');

export function envelopeSigningMessage(envelope) {
    return Buffer.from([
        SIGNING_DOMAIN, String(envelope.v), envelope.alg, envelope.sid,
        envelope.epk, envelope.iv, envelope.ct,
    ].join('\n'), 'utf8');
}

export function loadSigningKey(signingKey = process.env.GT_SIGNING_PRIVATE_KEY) {
    if (!signingKey) throw new Error('GT_SIGNING_PRIVATE_KEY is required; refusing unsigned session publication');
    const privateKey = crypto.createPrivateKey(signingKey.replace(/\\n/g, '\n'));
    if (privateKey.asymmetricKeyType !== 'ed25519') throw new Error('GT_SIGNING_PRIVATE_KEY must be an Ed25519 private key');
    return privateKey;
}

export function seal(clientPubRaw, sessionId, payload, signingKey = process.env.GT_SIGNING_PRIVATE_KEY) {
    if (!/^[A-Za-z0-9_-]{43}$/.test(String(clientPubRaw || ''))) throw new Error('client_pub is not a raw X25519 key');
    const privateKey = loadSigningKey(signingKey);
    const clientPub = crypto.createPublicKey({ key: { kty: 'OKP', crv: 'X25519', x: clientPubRaw }, format: 'jwk' });
    const eph = crypto.generateKeyPairSync('x25519');
    const epk = eph.publicKey.export({ format: 'jwk' }).x;

    const shared = crypto.diffieHellman({ privateKey: eph.privateKey, publicKey: clientPub });
    const salt = Buffer.concat([Buffer.from(epk, 'base64url'), Buffer.from(clientPubRaw, 'base64url')]);
    const key = Buffer.from(crypto.hkdfSync('sha256', shared, salt, Buffer.from(INFO), 32));
    const iv = crypto.randomBytes(12);

    const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
    cipher.setAAD(Buffer.from(`${INFO}|${sessionId}`));
    const ct = Buffer.concat([cipher.update(Buffer.from(JSON.stringify(payload), 'utf8')), cipher.final(), cipher.getAuthTag()]);
    const envelope = { v: 2, alg: ALG, sid: sessionId, epk, iv: b64u(iv), ct: b64u(ct) };
    envelope.sig = b64u(crypto.sign(null, envelopeSigningMessage(envelope), privateKey));
    return envelope;
}
