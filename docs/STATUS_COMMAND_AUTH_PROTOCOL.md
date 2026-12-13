# GitHub Tunnel status-command authentication contract

Status: **Runner HMAC verification and OpenWrt cryptographic companion implemented; HTTP transport and router integration remain open**  
Date: 2026-12-13  
Related open ledger item: GT-123

## Why this contract is required

The original experimental design accepted a plaintext Bearer credential on the status-command endpoint. Because the outer TLS/WebSocket connection can terminate at a public relay, that design exposed the credential to the relay. The Runner now rejects Bearer authentication; this document records the replacement HMAC contract and remaining integration gates.

The experimental Runner implements server-side HMAC verification and rejects the legacy Bearer header. The OpenWrt Go companion now generates X25519 keys, authenticates/decrypts the session envelope, validates duplicate JSON keys, stores the session key with restrictive permissions, and signs exact request bytes. It is not yet an HTTP client or a managed OpenWrt service. Do not deploy it as an end-to-end production control channel.

## Key material

- Generate one independent 32-byte cryptographically random `K_status` per session.
- Include `K_status` only inside the authenticated/encrypted session envelope delivered to the router.
- The runner retains the same key in memory only for the lifetime of that session.
- Never put the key in a URL, query string, log, process argument, environment variable, GitHub artifact, workflow output, or plaintext HTTP header.
- Do not derive it from UUIDs, request IDs, timestamps, account identifiers, or public session metadata.
- Do not reuse it across sessions or across unrelated cryptographic purposes.
- The router must fail closed if the envelope is absent, invalid, expired, or bound to another session.

## Request format

Only HTTPS POST is accepted for mutating commands. The HTTP method and exact path are part of the MAC.

Required headers:

- `X-GT-Request-ID`: 16–64 characters from `[A-Za-z0-9_-]`; unique within the session.
- `X-GT-Expires`: canonical unsigned decimal Unix time in seconds (no sign, whitespace, or leading zero except the value `0`).
- `X-GT-Auth`: lowercase 64-character hexadecimal HMAC-SHA-256.

The body is the exact UTF-8 byte sequence transmitted. The client must serialize it once and MAC those exact bytes; the server must hash the exact received bytes before parsing JSON. Reject bodies larger than 4096 bytes, invalid UTF-8, duplicate JSON object keys, arrays, null, and non-object JSON values. The server must validate the command schema after authentication and parsing.

No `Authorization: Bearer` header is accepted. A compatibility fallback would preserve the credential-exposure vulnerability and is forbidden.

## Canonical message and MAC

Let:

- `method` be the uppercase HTTP method;
- `path` be the exact allowed path (`/x` or `/x/stop`); query strings are forbidden;
- `request_id` be the exact validated request ID;
- `expires` be the canonical decimal timestamp string;
- `body_digest` be lowercase hex SHA-256 of the exact raw body bytes.

The canonical UTF-8 message is these five fields joined with one LF byte (0x0A), with no leading or trailing LF and no final newline:

```text
METHOD
PATH
REQUEST_ID
EXPIRES
BODY_SHA256_HEX
```

Compute:

```text
signature = lowercase_hex(HMAC-SHA256(K_status, canonical_message))
```

Compare the supplied and expected 32-byte MACs in constant time. Reject malformed MAC encodings before comparison.

## Freshness, replay and idempotency

- Require `now - 30 <= expires <= now + 120` (seconds); use a wall clock with bounded skew.
- Reject timestamps outside the window before executing any command.
- Retain accepted request IDs and a request fingerprint (`SHA-256(method + LF + exact path + LF + exact raw body)`) plus the result for the whole session, bounded by a documented maximum. If the bound is reached, fail closed with a retryable capacity response; do not silently evict an unexpired ID and permit replay.
- A repeated ID with the same digest returns the stored result without re-executing the operation.
- A repeated ID with a different digest is a conflict and is rejected.
- Persisting the replay ledger is not required across process restart if the session key is destroyed and the session is invalidated on restart. If session continuity survives restart, the replay ledger must survive too.
- Apply per-session rate limits after authentication and before command execution. Rate-limit responses must not reveal MAC validity to unauthenticated callers.

## Server validation order

1. Require POST and an exact allowed path; reject query strings.
2. Enforce header syntax and body-size limit while streaming.
3. Read raw bytes once; reject invalid UTF-8.
4. Validate request ID and canonical expiry syntax.
5. Compute the body digest and expected MAC; compare in constant time.
6. Validate freshness.
7. Parse JSON with duplicate-key rejection and validate command-specific schema.
8. Apply replay/idempotency logic atomically.
9. Apply authenticated rate limit and execute the operation once.
10. Cache the bounded result for idempotent retry; never log the key, MAC input body, or secret headers.

Do not disclose whether a request failed due to key mismatch, stale timestamp, or unknown request ID in externally distinguishable unauthenticated responses. Operational logs may use bounded reason codes without secrets or raw payloads.

## Deterministic interoperability vector

This vector is for implementation tests only. It is not a production key.

- Test key bytes: `00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f 10 11 12 13 14 15 16 17 18 19 1a 1b 1c 1d 1e 1f`
- Method: `POST`
- Path: `/x`
- Request ID: `req-0001-12345678`
- Expiry: `1797148800`
- Exact body bytes (UTF-8): `{"cc":"DE","provider":"psiphon","requestId":"req-0001-12345678","expiresAt":1797148800}`
- SHA-256 body digest: `19962cab11fdc78c92f0453e6b86a68d5d6d425f63f2dc2d244b69ae66636901`
- Canonical message (LF separators):
```text
POST
/x
req-0001-12345678
1797148800
19962cab11fdc78c92f0453e6b86a68d5d6d425f63f2dc2d244b69ae66636901
```
- Expected HMAC-SHA-256: `96c8eeb0086d146ad741d58cf7c8034a5761b1fa9012c8642a56cb8c445577c0`

Implementations in Node.js and the OpenWrt client must independently reproduce this vector byte-for-byte before integration.

## Required negative tests

- One-bit key change, body change, method change, path change, request-ID change, or expiry change invalidates the MAC.
- Uppercase/short/long/non-hex MAC rejected.
- GET, unknown path, query string, duplicate headers, malformed decimal expiry, stale/future expiry rejected.
- Body truncation, body over limit, invalid UTF-8, duplicate JSON keys, malformed JSON, non-object JSON rejected.
- Same request ID + same body is idempotent and executes once.
- Same request ID + different body is rejected.
- Concurrent duplicate requests execute at most once.
- Expired replay entry cannot be used to execute a command after the session's allowed window.
- Session restart invalidates old keys and requests unless replay state is durably restored.
- A relay capture containing the complete HTTP request must not contain `K_status`; replaying the captured request must not cause a second execution.

## Integration gates

This contract is not complete until all of the following exist:

1. Runner implementation with no Bearer fallback. (Implemented in the experimental branch; runtime integration still required.)
2. OpenWrt cryptographic companion for envelope opening and request signing. (Implemented and covered by Go tests; no HTTP transport yet.)
3. Cross-language deterministic vector and negative-case suite. (The deterministic vector is present; broader relay-level tests remain open.)
4. A relay-observation test proving the captured request does not reveal the key.
5. Replay and concurrent duplicate integration tests against the live status server.
6. Envelope binding to the exact session ID and expiry, with fail-closed invalidation.
7. A managed OpenWrt HTTP client with strict TLS validation, timeouts, bounded retries and safe cancellation.
8. UCI/procd/LuCI/RPC lifecycle, reviewed migration, CI/package validation and hardware tests on supported OpenWrt targets.

Until those gates pass, GT-123 remains OPEN and this feature must not be described as production-secure or end-to-end ready.


## Publisher authentication gate

The envelope now includes an Ed25519 signature over the canonical LF-separated fields `vip-gt-envelope-v1`, version, algorithm, session ID, ephemeral public key, IV and ciphertext. The OpenWrt companion requires a separately pinned raw Ed25519 public key and rejects unsigned, tampered or incorrectly signed envelopes before decrypting them. The runner requires `GT_SIGNING_PRIVATE_KEY` (Ed25519 PKCS#8 PEM) and refuses unsigned publication. The signing private key must be provisioned by the operator and never committed; the public key is provisioned out-of-band. Key rotation is not automatic. This publisher identity check is separate from the per-session HMAC used to authenticate status commands. HTTP transport and router lifecycle integration remain outstanding.
