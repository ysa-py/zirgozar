# GitHub Tunnel Proxy — source audit and implementation boundary

## Scope

This change packages and hardens the seven-file `vip-cloud-tunnel-main.zip` source bundle supplied with the engineering directive. The original bundle's seven file hashes were checked against its manifest before modification. The hardened copy is staged under `contrib/github-tunnel-proxy/` so it cannot collide with the current router package or existing node engine.

## Fixed in this runner foundation

- **Xray selection:** exact-version selection is now fail-closed; the default is 26.11.9. The 26.11.9 x86_64 official release digest was checked against the GitHub release API before inclusion.
- **Tunnel health:** arbitrary status codes no longer count as healthy. The probe verifies an RFC 6455 WebSocket upgrade, status 101 and the SHA-1 `Sec-WebSocket-Accept` value derived from its request key.
- **GitHub publication:** requests have a 15-second abort deadline, redirects are rejected, publications are serialized, updates coalesce by content hash, retries are bounded and jittered, rate-limit headers are considered, and `rev` advances only after the Contents API confirms the write.
- **Subprocess secrets:** GitHub credentials are removed from the inherited process environment and helper processes receive an allowlisted environment. The stable-tunnel token is passed only to its cloudflared child.
- **Status commands:** the former GET mutations are changed to authenticated POST commands with input validation, request IDs, short expiries, rate limiting, replay checks and cached idempotent results. Client compatibility is not claimed until the router control client is updated.
- **VPN Gate OpenVPN:** downloaded configuration is filtered through a strict data-only directive allowlist; arbitrary script/plugin/include/route commands are rejected, and remote endpoint matching is required. Invalid IPv4 values and malformed hostnames are rejected by the catalogue parser.
- **Psiphon UDP:** all UDP is blocked on a Psiphon SOCKS exit, including DNS; no direct-UDP fallback remains.
- **HTTP checks:** catalogue and probe requests use HTTPS, enforce successful HTTP response codes and validate response payloads. Missing geolocation is UNKNOWN and cannot produce READY.
- **Relays and lifecycle:** runtime `npx` package resolution is removed; SSH relay connections require pinned host keys; stdout/stderr logs are bounded on every write (including long-lived processes); failed relay launches are terminated; runner subprocess spawn errors are handled; relay shutdown is awaited with a deadline.

## Tests

`npm run check` and `npm test` run on Node.js 22. The regression suite covers:

- environment allowlisting and token exclusion;
- exact Xray version selection;
- positive and negative WebSocket upgrade validation;
- VPN Gate allowlist and malicious directive rejection;
- expired/mutated/replayed commands and idempotent response reuse;
- bounded log rotation across repeated writes and oversized chunks;
- X25519/HKDF/AES-256-GCM round-trip, associated-data binding and tamper rejection;
- Psiphon UDP blackholing and VPN Gate interface binding;
- endpoint and country parsing;
- the Xray status-channel route being evaluated before the private-address block.

## Not complete / not claimed

The source bundle does not contain a router-side GitHub Device Flow/OAuth implementation, private repository provisioner, router-side sealed-payload decoder, or router command client. The current public Zirgozar tree also has no `github-tunnel-proxy` node adapter. Existing Aether/Tor/Psiphon/profile facilities were identified and must be reused, but the LuCI/RPC/ACL/UCI/procd/node/profile integration is not implemented by this runner-only change. No account is registered, no private repository is provisioned, no secret is written, and no workflow is dispatched by this PR. A bilingual safety document is added at `docs/SAFETY.md`; linking it into LuCI is deferred until the router-side view/RPC integration exists.

No real OpenWrt AC-1304 device or Iranian WAN path was available. No live Tor/Psiphon/Aether composite route, router-side DNS, LAN policy routing, hardware resource usage, or make-before-break recovery was tested. CI/unit tests are not substituted for those acceptance tests.

## Billing constraint

The workflow refuses to start unless the repository owner sets `ZERO_BILLING_ENFORCED=verified-free-allowance` after independently confirming the applicable free allowance and billing settings. This guard is an owner attestation, not an API-verified quota meter. If allowance cannot be verified, leave the variable unset and the workflow remains blocked. Never rotate accounts to evade plan limits.
