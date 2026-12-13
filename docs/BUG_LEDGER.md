# GitHub Tunnel Proxy bug and gap ledger

Review date: 2026-12-13. “Present + CI” means the current PR source contains the described hardening and the latest observed PR CI succeeded; it does not mean the complete router feature or a real tunnel was accepted on hardware.

## Runner hardening present in the current PR head

| ID | Area | Finding / change present in PR source | Validation evidence | Status |
|---|---|---|---|---|
| GT-001 | Xray selection | Unknown requested Xray versions are rejected by exact selection; no silent fallback to an older map entry | `test/tunnel.test.mjs`, `test/security.test.mjs`; runner test CI | Present; earlier CI only (current head pending) |
| GT-002 | Tunnel readiness | WebSocket health requires HTTP 101 and a valid `Sec-WebSocket-Accept` proof | `test/security.test.mjs`; runner test CI | Present; earlier CI only (current head pending) |
| GT-003 | Publication | Serialized, bounded publication retries; hash coalescing; revision advances only after successful write | Source inspection of `agent/gt-agent.mjs`; test suite exercises publication fingerprint | Present; deeper fault-injection still needed |
| GT-004 | Secrets | Child environment is allowlisted; GitHub token is removed before child processes are launched | `test/security.test.mjs`; runner test CI | Present; earlier CI only (current head pending) |
| GT-005 | Status commands | Mutating commands use authenticated POST, request IDs, expiry and replay checks rather than unauthenticated GET mutations | `test/security.test.mjs`; runner test CI | Present; earlier CI only (current head pending) |
| GT-006 | VPN Gate | Downloaded OpenVPN configuration is restricted to a data-only directive allowlist and matching remote endpoint | `test/security.test.mjs`, `test/tunnel.test.mjs`; runner test CI | Present; earlier CI only (current head pending) |
| GT-007 | Psiphon | Psiphon exit UDP is blackholed rather than falling through to the runner's default route | `test/tunnel.test.mjs`; runner test CI | Present; earlier CI only (current head pending) |
| GT-008 | Logs/processes | Log writes remain bounded with rotation; spawn failures and bounded shutdown are handled | `test/security.test.mjs`; runner test CI | Present; earlier CI only (current head pending) |
| GT-009 | Relays | SSH host-key checking requires supplied pins; dynamic `npx` installation of localtunnel is removed | Source inspection of `agent/relays.mjs`; runner test CI | Present; earlier CI only (current head pending) |
| GT-010 | cloudflared pin | Updated from 2026.9.1 to official 2026.12.0 linux-amd64 asset, using the SHA-256 digest returned by the official Cloudflare GitHub release API on 2026-12-13 | `test/security.test.mjs`; official release asset metadata | Present; post-commit CI pending |
| GT-011 | Provider policy | Removed the long-lived GitHub-hosted tunnel workflow; added a CI regression test to prevent reintroducing it in this repository | `test/policy.test.mjs`; runner test CI | Present; post-commit CI pending |
| GT-012 | CI action runtime | Node 20 deprecation warning observed for the previously pinned checkout/setup-node actions; upgraded to reviewed v7.0.1/v7.2.0 commits whose action.yml declares Node 24 | `test/policy.test.mjs` exact-SHA assertion; GitHub runner test logs | Present; post-commit CI pending |

## Additional runner findings fixed in this continuation

| ID | Area | Finding / fix in branch | Regression evidence | Status |
|---|---|---|---|---|
| GT-115 | Tunnel recovery | A previously failed quick tunnel is now marked healthy and republishes its host when the outside-in WebSocket probe later succeeds | Added policy regression guard; runner CI queued for current head | Source fix; CI pending |
| GT-116 | GitHub API rate limits | Treats unannotated 403 responses on both publication GET and PUT as retryable and applies a minimum 60-second delay when secondary-limit headers are absent; retries remain bounded | Added policy regression guard; runner CI queued | Source fix; CI pending |
| GT-117 | Exit cancellation | Stale generation cleanup now checks the resource handle generation before teardown to avoid killing a newer request's provider handles | Added policy regression guard; runner CI queued | Source fix; CI pending |
| GT-118 | Process privilege | CAP_NET_RAW is set on a dedicated xray-exit copy, not the main inbound Xray executable | Added policy regression guard; runner CI queued | Source fix; CI pending |
| GT-119 | OpenVPN logging | Overrides imported profile verbosity with --verb 3 to reduce packet-level logging growth on long-lived daemon files | Added policy regression guard; runner CI queued | Source fix; CI pending |
| GT-120 | Secret scanning | Security workflow now scans the checked-out merge result with Gitleaks dir in addition to history, covering merge-resolution-only content | Added policy regression guard; security workflow CI queued | Source fix; CI pending |
| GT-121 | Promise rejection handling | The late `Promise.all(...).then(async ...)` continuation awaited a follow-up publication without a terminal rejection handler; an unexpected seal/publication failure could become an unhandled rejection. Added a failure-path handler that records the error through `fail()` | Added a targeted policy regression test for the exact continuation; runner CI required | Source fix; CI pending |
| GT-122 | READY semantics | A WebSocket 101 proves edge-to-inbound transport only, not VLESS authentication or application traffic; the optional named connector `/ready` is also only local connector health. Runner now reports `transport-reachable` and keeps `endToEndVerified=false`; connector readiness is separate and cannot satisfy path selection. Actual router-side end-to-end READY remains unimplemented | Added policy regression tests; still requires a router-side VLESS + real application request verifier | Mitigation added; full E2E remains OPEN |

## Open defects and unimplemented acceptance items

| ID | File / area | Remaining issue | Required evidence before closure | Status |
|---|---|---|---|---|
| GT-101 | Router integration | No GitHub Device Flow, account-consent workflow, least-privilege token client, or private repository provisioner | Router implementation, scope review, mocked + live auth tests, revocation tests | Open |
| GT-102 | Session crypto | An experimental Go X25519/HKDF/AES-GCM opener with Ed25519 publisher verification now exists and is ARMv7-cross-compiled in runner CI. No fixed deterministic Node-to-Go envelope vector, installed router integration, or on-device validation exists | Fixed envelope vectors consumed independently by Node and Go; package/device tests | Partially implemented; deterministic cross-language proof and router integration OPEN |
| GT-103 | Envelope semantics | Go tests cover duplicate/unknown/trailing JSON, expiry, wrong publisher, unsigned/tampered envelope and wrong session; the production router transport and persistent envelope replay ledger are not integrated | Cross-language negative vectors, replay across restarts, live transport tests | Partially implemented; production integration and replay persistence OPEN |
| GT-104 | Renewal | No authenticated `/renew` status command or bounded successor-workflow dispatcher | Command MAC/auth, expiry, dead-man, one-successor limit, policy/billing checks and integration tests | Open |
| GT-105 | Health timing | Runner health checks use a 60-second interval and two misses; the end-of-session notice uses a fixed 12-minute lead | Measured build-time distribution, adaptive threshold tests, path-failure timing data | Open |
| GT-106 | Private/metadata IPs | Changed routing to `IPIfNonMatch` so unmatched hostnames are resolved before IP rules; private and `169.254.169.254/32` block rules remain in place. Config-level regression guard added, but actual Xray routing semantics still need runtime confirmation | Runner test CI plus an integration test resolving controlled hostnames to private/metadata IPs through the exact pinned Xray binary | Mitigation added; runtime acceptance OPEN |
| GT-107 | Stream confidentiality | VLESS inbound uses `decryption: 'none'`; edge/relay termination may observe the inner stream and connection metadata | Documented threat model plus an end-to-end protected transport tested with the actual client/core | Open |
| GT-108 | Zirgozar node/profile | No `github-tunnel-proxy` node adapter integrated with existing profile, routing, kill-switch and load balancing | Actual node import, route tests, failure and rollback regression tests | Open |
| GT-109 | LuCI/OpenWrt | No LuCI page, RPC/ACL, UCI schema/migration, procd service or package inclusion for this feature | Built APK/IPK containing all files; rpcd ACL tests; local-only UI tests | Open |
| GT-110 | Offline recovery | No persistent local queue, signed recovery bundle, LAN/USB import, or blackout integration | Network-namespace blackout tests and router reboot/restore test | Open |
| GT-111 | Fault injection | The requested full netns/netem/nftables provider-fault harness is not delivered | Reproducible tests for DNS poisoning, blocked hosts, partial windows, WAN loss and blackout | Open |
| GT-112 | Hardware acceptance | No Google WiFi AC-1304/IPQ4019 device or Iranian ISP path was available | Memory/CPU/flash measurements and repeated real end-to-end ISP tests | Open |
| GT-113 | Zero billing | The old repository variable was an owner attestation, not a live quota/budget meter | Official authenticated usage + budget integration and a non-billable admission proof; hosted tunnel remains policy-blocked regardless | Open |
| GT-114 | Source provenance | ZIP contains no licence or source-manifest; exact per-file MLMVPN origin and applicable licence are not established | File-by-file provenance, applicable original notices and reviewed distribution terms | Open |

| GT-123 | Status command authentication | Runner now generates a per-session 32-byte HMAC key, includes it only in the sealed session payload, verifies exact raw-body HMAC with constant-time comparison, rejects Bearer auth, malformed UTF-8/duplicate JSON keys/query strings, and applies freshness/replay/idempotency and post-auth rate limits. An experimental Go OpenWrt crypto client now opens the sealed envelope and signs exact request bytes; UCI/procd/HTTP/LuCI integration and router runtime tests remain outstanding. | Runner HMAC deterministic vector and Go/Node signature/negative tests; require a fixed cross-language envelope vector, OpenWrt integration, relay capture/replay and concurrent duplicate tests before closure | Partially implemented in PR #11; OPEN |
| GT-124 | Profile B connectivity | Source maps Profile B to `tor=chain, psiphon=reverse` with `PROFILE_B_OUT` as the Tor chain exit via the Psiphon reverse carrier. Existing tests check config acceptance/route scaffolding but do not reproduce the reported failure on a real Aether/ISP data path | New structural test checks plan, route metadata and MASQUE/H2 validation; still requires pinned Aether binary + deterministic end-to-end test for a real application request | Structural regression added; reported connectivity defect remains OPEN |

| GT-126 | Publisher trust-anchor wrapper | Fixed a literal non-unique temp path and malformed newline in `trust-publisher`; installation now uses same-filesystem `ln` no-clobber semantics so concurrent first-time pins cannot replace the winning key. Added a regression test for serialization, idempotency, invalid length, replacement refusal and concurrent competing keys. | `sh -n package/zirgozar/files/zgz-gt-session`; `sh test/test-gt-session-wrapper.sh`; tunnel runner CI | Source and regression test present; latest CI for the follow-up commit pending |

## Scope warning

The current PR is an experimental runner foundation plus hardening/tests. It is not accepted as a complete GitHub Tunnel Proxy feature. All open rows above remain blockers; a green syntax/unit/build workflow must not be converted into a READY production-session claim.

| GT-125 | Relay callback / async errors | `agent/relays.mjs` previously invoked the async session-publication callback inside a synchronous try/catch and discarded synchronous exceptions. Promise rejections were not caught, so relay-name changes could trigger unhandled publication failures. | Added Promise-aware rejection handling that logs a bounded error; added a source regression test ensuring the callback rejection is observed and not silently swallowed. | Source patch committed; current-head CI pending |
