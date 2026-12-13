// SPDX-License-Identifier: AGPL-3.0-or-later
// Reference opener for the experimental runner protocol. This is not an OpenWrt router client.
import crypto from 'node:crypto';

export const INFO = 'vip-gt-session-v2';
export const ALG = 'x25519-hkdf-sha256-aes256gcm';
const EXPECTED_FIELDS = ['alg', 'ct', 'epk', 'iv', 'sid', 'v'];
const MAX_CIPHERTEXT_BYTES = 256 * 1024;

function decodeCanonical(value, expectedBytes, label, maxBytes = expectedBytes) {
    if (typeof value !== 'string' || !/^[A-Za-z0-9_-]+$/.test(value) || value.length > Math.ceil(maxBytes * 4 / 3)) {
        throw new Error(`invalid ${label} encoding`);
    }
    const bytes = Buffer.from(value, 'base64url');
    if (!bytes.length || bytes.length > maxBytes || bytes.toString('base64url') !== value ||
        (expectedBytes !== null && bytes.length !== expectedBytes)) {
        throw new Error(`invalid ${label} encoding`);
    }
    return bytes;
}

/**
 * Open exactly the v2 envelope emitted by seal.mjs. The expected session ID is mandatory and
 * is checked before decryption; consumers must separately enforce payload expiry and replay policy.
 */
export function openSealed(privateKey, envelope, expectedSessionId, now = Date.now()) {
    if (!privateKey || privateKey.type !== 'private' || privateKey.asymmetricKeyType !== 'x25519') {
        throw new Error('expected an X25519 private key');
    }
    if (!/^[A-Za-z0-9_-]{6,64}$/.test(String(expectedSessionId || '')) || !Number.isSafeInteger(now)) {
        throw new Error('invalid expected session identifier or clock value');
    }
    if (!envelope || typeof envelope !== 'object' || Array.isArray(envelope) ||
        Object.keys(envelope).sort().join(',') !== EXPECTED_FIELDS.join(',')) {
        throw new Error('malformed session envelope');
    }
    if (envelope.v !== 2 || envelope.alg !== ALG || envelope.sid !== expectedSessionId) {
        throw new Error('session envelope identity or protocol mismatch');
    }

    const epkRaw = decodeCanonical(envelope.epk, 32, 'ephemeral public key');
    const iv = decodeCanonical(envelope.iv, 12, 'initialization vector');
    const packed = decodeCanonical(envelope.ct, null, 'ciphertext', MAX_CIPHERTEXT_BYTES);
    if (packed.length < 17) throw new Error('truncated session ciphertext');

    let ephemeralPublic;
    try {
        ephemeralPublic = crypto.createPublicKey({
            key: { kty: 'OKP', crv: 'X25519', x: epkRaw.toString('base64url') },
            format: 'jwk',
        });
    } catch {
        throw new Error('invalid ephemeral public key');
    }

    const clientPublicRaw = decodeCanonical(privateKey.export({ format: 'jwk' }).x, 32, 'client public key');
    let shared;
    let key;
    try {
        shared = crypto.diffieHellman({ privateKey, publicKey: ephemeralPublic });
        const salt = Buffer.concat([epkRaw, clientPublicRaw]);
        key = Buffer.from(crypto.hkdfSync('sha256', shared, salt, Buffer.from(INFO, 'ascii'), 32));
    } catch {
        if (shared) shared.fill(0);
        if (key) key.fill(0);
        throw new Error('session key agreement failed');
    }
    const ciphertext = packed.subarray(0, -16);
    const tag = packed.subarray(-16);

    let plaintext;
    try {
        const decipher = crypto.createDecipheriv('aes-256-gcm', key, iv);
        decipher.setAAD(Buffer.from(`${INFO}|${expectedSessionId}`, 'ascii'));
        decipher.setAuthTag(tag);
        plaintext = Buffer.concat([decipher.update(ciphertext), decipher.final()]);
    } catch {
        throw new Error('session envelope authentication failed');
    } finally {
        shared.fill(0);
        key.fill(0);
    }

    let payload;
    try {
        payload = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(plaintext));
    } catch {
        throw new Error('session payload is not valid JSON');
    } finally {
        plaintext.fill(0);
    }
    if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
        throw new Error('session payload must be a JSON object');
    }
    if (!Number.isSafeInteger(payload.endsAt) || payload.endsAt <= now) {
        throw new Error('session payload is expired or has no valid endsAt');
    }
    return payload;
}
