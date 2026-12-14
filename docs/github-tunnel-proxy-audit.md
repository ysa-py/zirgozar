# GitHub Tunnel Proxy — source audit and implementation boundary

## Scope

This change packages and hardens the seven source files in the supplied `vip-cloud-tunnel-main.zip`. The archive contains no checksum/manifest file, so the seven SHA-256 values below were computed directly from the ZIP bytes; the previous statement that they were compared with an embedded manifest was incorrect. The hardened copy is staged under `contrib/github-tunnel-proxy/` so it cannot collide with the current router package or existing node engine.

## Input archive checksums

| Path inside ZIP | Bytes | SHA-256 |
|---|---:|---|
| `.github/workflows/vip-tunnel-v2.yml` | 1,801 | `2f98eddd6d57d18443adf6ef9bebe71cff6dd6fbb9daa70064e9d5cc2d930735` |
| `README.md` | 131 | `8001867a15413bc531dd28660a26f056ce176d693b89ebf3ff5e3b9ae6b9cd05` |
| `agent/exits.mjs` | 32,442 | `2194eead6d77be308ccda9be27195d8ac7b0411f10487dc947d2f2e64fb1ee2d` |
| `agent/gt-agent.mjs` | 24,832 | `a00c85eb0b2e418c1b401529c19dce1bbe53299267017e87976c51284bfaa01e` |
| `agent/relays.mjs` | 9,445 | `1276cc74e4fc81e1cf6f95ee25af08dc4c72cf740f071e3e29b03e6a8e3f317e` |
| `agent/seal.mjs` | 1,520 | `f12e5c068af5472be29c2fbba76255c4c54ac680bfc8467fc25d91e950070772` |
| `agent/xray-config.mjs` | 4,083 | `fea39feef80cc8f8118f69d9651b07aa60d996b5f6bd4b911e9827e7deb6fcfc` |

The archive contains seven files (plus directory entries); it does not contain `security.mjs`, `package.json`, regression tests, or an embedded manifest. Those are PR additions, not archive contents.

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

## Superseded billing-gate note

An earlier workflow draft used `ZERO_BILLING_ENFORCED=verified-free-allowance` as an owner assertion. It was never an API-verified quota meter and it does not authorize deployment. That workflow was removed; no billing variable, free allowance, private repository, or account count may be used to re-enable GitHub-hosted user-traffic tunnel execution. Respect provider restrictions and stop on limits; do not rotate accounts to continue.

## Policy gate and refreshed release pin

The long-lived GitHub-hosted session workflow was removed after reviewing the GitHub Additional Product Terms effective 2026-08-27. Actions in this repository are restricted to ordinary software-project CI tasks; the persistent user-traffic tunnel must not be dispatched from GitHub-hosted runners. The retained Actions workflow runs syntax and unit/regression tests only. The new `test/policy.test.mjs` guards against reintroducing known long-lived tunnel launch patterns.

The runner's previous cloudflared pin (`2026.9.1`) was stale at this review date. The official Cloudflare `cloudflared` GitHub release API identified `2026.12.0` (published 2026-12-03); its `cloudflared-linux-amd64` asset reports SHA-256 `55a73f40dfac9bee4a3bde83d8e8ff9364ba35816c4921adca949dc4fb9ba3ef`. The pin is centralized in `agent/security.mjs` and covered by a regression test. This update does not make the runner a supported GitHub-hosted production service.

See `docs/POLICY_RISK.md`, `docs/DEPENDENCY_MATRIX.md`, `docs/BUG_LEDGER.md`, and `docs/PROGRESS.md` for current restrictions and unimplemented scope.

## Continuation — strict reference opener

Added `agent/open-seal.mjs` to make the existing v2 session format testable without inventing a router implementation. It enforces exact envelope fields, canonical unpadded base64url encodings, bounded ciphertext size, 32-byte X25519 public keys, 12-byte IV, 16-byte GCM tag, expected `sid`, authenticated decryption, JSON-object payload and a future integer `endsAt`; transient shared/key/plaintext buffers are cleared after use. The deterministic test fixture uses fixed client and ephemeral X25519 material and a fixed nonce. Tests verify wrong-key, wrong-id, expired, malformed, truncated and modified-tag rejection. Reopening the same envelope remains possible by design: the function is stateless, so persistent replay prevention is a router responsibility and remains unimplemented.

Validation on this checkout: `cd contrib/github-tunnel-proxy && npm run check && npm test` — syntax passed and 26/26 tests passed. This is a Node reference/test result, not cross-language router compatibility, OpenWrt package coverage, or a live tunnel acceptance result.

## Continuation — bounded runner HTTP and provider-safe retry — 2026-12-13

Added a bounded streaming reader for the runner's VPN Gate catalog, GitHub Contents/error responses, pinned binary downloads and local metrics. The reader enforces byte limits independently of `Content-Length`, cancels oversized streams, and the catalog decoder rejects invalid UTF-8. GitHub retry classification now distinguishes permission-denied 403s from rate limits; honors valid `Retry-After` and primary reset deadlines without truncating them; fails closed on malformed provider deadlines; applies bounded exponential jitter only to ordinary transient failures; and stops when a wait exceeds the session deadline rather than switching accounts/providers. This does not enable or authorize running user traffic on GitHub-hosted Actions.

Validation on this working tree: runner `npm run check` and `npm test` passed (**55/55**, no skips); the repository `sh test/run.sh` exited 0 with **1,989 checks passed and 0 failed**. The repository suite now scopes logs to each private test rig and emits explicit skips for Ucode-dependent checks when `ucode` is unavailable. This environment had no Ucode/digest module, live Xray binary, nft/kernel access, or network namespaces; those cases were skipped, not verified. Go tests/vet/race and Ucode signer vectors could not be run here because the Go and Ucode toolchains are absent. No target router, provider, or censored network was exercised.

Remote verification for the committed implementation on PR #14: Build and release packages run [`49287853974`](https://github.com/ysa-py/zirgozar/actions/runs/49287853974) completed **30/30 jobs successfully**; security/test run [`49287865688`](https://github.com/ysa-py/zirgozar/actions/runs/49287865688) passed, as did runner tests [`49287865828`](https://github.com/ysa-py/zirgozar/actions/runs/49287865828), coverage [`49287865807`](https://github.com/ysa-py/zirgozar/actions/runs/49287865807), and fuzz [`49287865788`](https://github.com/ysa-py/zirgozar/actions/runs/49287865788). The release job was skipped because PR #14 is Draft; it is not a package build failure. These CI checks verify builds/tests, not production deployment, router acceptance, or live censored-network behavior.

## Input limitation on this continuation

The supplied DocSend URL returned an email access gate, and `vip-cloud-tunnel-main.tar.gz` plus both named Screenrecorder MP4s were not found in the workspace. No email was supplied to the gate. The archive/video review described elsewhere in repository history is not reasserted as a fresh review of these newly linked inputs.

## Continuation — HMAC command protocol and live socket tests — 2026-12-13

The command endpoint now uses the `commandKey` from the encrypted session envelope and refuses Bearer credentials. `command-auth.mjs` authenticates the exact POST route, request identifier, short expiry and exact body bytes; `command-server.mjs` exposes the production handler for isolated loopback HTTP integration tests. The replay journal reserves request IDs before side effects, uses atomic private-file replacement, fsyncs the journal and parent directory, and fails closed on corrupt or unsafe files. The 34-test pass covers the reference protocol and real local sockets, but does not establish router compatibility, confidentiality through a terminating relay, durable storage across host replacement, or production readiness.

The `dropbox/vip-cloud-tunnel-main.zip` archive was retrieved and reviewed during this continuation (28,566 bytes; SHA-256 `ad689f61b0ce2a0fdb1c7ac62fd83363aa8dcdd3b0084bd409da0a6a2599aadd`). It includes the long-lived GitHub Actions tunnel workflow, which was not executed and must not be used for user traffic under the documented provider-policy gate. Dropbox searches did not locate the two requested MP4 screen recordings; they remain unreviewed.

## Fresh archive review — 2026-12-13

The ZIP was enumerated without extracting or modifying the user-owned `dropbox/` directory. It contains exactly seven files: the workflow, README, and five agent modules. The seven per-file SHA-256 values are those in the table above; they match the current audited input. The ZIP has no `security.mjs`, package manifest, test suite, `open-seal.mjs`, command-auth/server modules, Go helper, licence, source commit ID, or checksum manifest. The staged files are intentionally hardened/extended derivatives and are not byte-identical to the ZIP's five JS agent files; the reference hashes in this document identify the unmodified archive source.

The archived workflow named `tunnel-v2` is manually dispatchable, requests `contents: write`, checks out `agent/`, launches `node agent/gt-agent.mjs` on `ubuntu-latest`, and sets a 345-minute job timeout (335-minute keep-alive). It forwards the session ID, client public key, Xray version, slot and exit-country inputs, and three repository slot secrets. The workflow pins `actions/checkout@v4` only by mutable tag. This workflow was inspected, not run. Its long-lived user-traffic purpose is disallowed by this project's provider-policy gate regardless of pinning, free allowance, or account count; it must not be copied into another repository or dispatched.

The protocol comparison found that the archived bundle itself does not contain a router client, Device Flow/OAuth provisioning, account manager, OpenWrt RPC/LuCI/procd integration, or end-to-end tests. The repo's Go helper and Node opener implement only the sealed v2 payload boundary; command HMAC server tests exercise local Node sockets, not a live runner-to-router session. The Go decoder rejects duplicate keys in raw envelope and decrypted JSON; the Node reference opener performs the duplicate-key/depth checks on decrypted payload bytes (its envelope input is already a parsed JavaScript object). Both bound nesting to reduce parser ambiguity. OpenWrt cross-build/unit tests passed in Actions run `49166498998` (Go formatting, race tests, vet, and all 27 architecture package builds); Go is not installed in this local environment. These builds are not target-device acceptance. No network session or tunnel was started.
