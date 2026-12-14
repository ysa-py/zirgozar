# OpenWrt GitHub Tunnel envelope crypto helper

`zgz-gt-crypto` is a small Go standard-library-only helper for the experimental v2 session envelope. It has no network client and does not start or maintain a tunnel.

## Commands

Generate a fresh X25519 identity. The private key is persisted as canonical unpadded base64url in a new mode-0600 file; the public key is the only output:

```sh
/usr/libexec/zirgozar/zgz-gt-crypto keygen /etc/zirgozar/gt-client.key
```

Open an already-fetched v2 envelope, binding it to the expected session ID and current expiry. The decrypted payload (with `commandKey` removed) and HMAC command key are atomically stored as separate mode-0600 files. Stdout contains only the session ID and expiry metadata:

```sh
/usr/libexec/zirgozar/zgz-gt-crypto open \
  /etc/zirgozar/gt-client.key SESSION_ID /tmp/gt/envelope.json \
  /etc/zirgozar/gt-session.json /etc/zirgozar/gt-command.key
```

The opener checks canonical base64url, exact envelope fields/version/algorithm/session ID, X25519-HKDF-SHA256-AES-256-GCM authentication, command-key encoding, payload JSON, and `endsAt`. Key and output files are rejected when symlinked, non-regular, accessible to group/other users, or located in a group/world-writable directory. The caller remains responsible for fetching the envelope over an approved authenticated path, durable replay protection, expiry scheduling, and cleaning up prior session state.

This is a cryptographic primitive, **not** a complete OpenWrt client. It does not invoke the HMAC signer, dispatch commands, connect to GitHub, implement OAuth/Device Flow, configure Xray, or establish an end-to-end data path. It must not be presented as production-ready without the remaining integration and target-device acceptance.

The deterministic test vector is generated independently with Node.js `crypto` and verifies the exact X25519/HKDF/AES-GCM envelope protocol emitted by `contrib/github-tunnel-proxy/agent/seal.mjs`.
