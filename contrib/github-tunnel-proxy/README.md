# Zirgozar GitHub Tunnel runner (experimental research bundle)

This directory contains an experimental runner source bundle for code review and regression tests. It is not a supported production service or a complete router feature. The persistent GitHub-hosted session workflow has been removed because the current GitHub Actions Additional Product Terms restrict GitHub-hosted runners to work related to the associated software project; hosting general user traffic through a long-lived tunnel is outside that CI purpose. The public `ysa-py/zirgozar` repository remains public. No account, private repository, OAuth grant, or secret is created by this source bundle.

## Contents

- `agent/gt-agent.mjs`: session runner, sealed publication, status endpoint and bounded supervisor.
- `agent/exits.mjs`: isolated VPN Gate/Psiphon exit slots.
- `agent/relays.mjs`: outbound relay setup; SSH relays require explicit known-host pins, and localtunnel is used only when an already-installed binary path is supplied.
- `agent/seal.mjs`: X25519 + HKDF-SHA256 + AES-256-GCM session envelope.
- `agent/open-seal.mjs`: strict Node.js reference opener for the v2 envelope, including canonical base64url checks, authenticated session-ID binding and expiry validation. `tools/gtcrypto` provides a Go opener/key generator cross-built for the supported OpenWrt package architectures; it uses vendored BSD-3-Clause Go crypto modules and is a crypto primitive, not a router network client.
- `agent/command-auth.mjs` and `agent/command-server.mjs`: method/path/request/body-bound HMAC command authentication, HTTP handler, and crash-persistent fail-closed runner replay journal.
- `agent/xray-config.mjs`: loopback-only VLESS/WS endpoint and restricted status-channel route.
- `agent/security.mjs`: subprocess environment, version pin, WebSocket verification, VPN Gate config allowlist, replay guard and bounded logs.
- No workflow in this repository starts or hosts a user tunnel. The rotation workflow is a control-plane credential check only; the other workflows are source, packaging and security tests.

> **Policy gate — do not deploy a persistent user-traffic tunnel on GitHub-hosted Actions.** The included Actions workflow is for project tests only. Do not copy the removed `vip-tunnel-v2.yml` into a private repository or use account rotation to keep a runner alive. See [the provider-risk review](../../docs/POLICY_RISK.md).

## Runtime contract

- Requires Node.js 22 or later only for isolated source evaluation; this PR includes no GitHub-hosted workflow that starts the agent.
- `XRAY_VERSION` must be an exact entry in the runner's pinned release map. Unknown versions fail closed; there is no silent downgrade.
- `GITHUB_TOKEN` is retained only in the agent process, removed from `process.env` before child launch, and is not inherited by Xray, cloudflared, Psiphon, OpenVPN or relay helpers.
- The runner publishes only the authenticated, encrypted session envelope. X25519 private material remains client-side.
- The status endpoint's read method is `GET /s`. Mutating exit commands use `POST /x` and `POST /x/stop`, authenticated with a sealed 32-byte command key and an HMAC over method, path, request ID, expiry, and exact body digest. Signatures expire within 60 seconds. The runner persists request reservations before side effects and rejects replay after a process restart; its journal must be on private, durable storage for that guarantee. There is no bearer fallback. The package has experimental Go envelope-open/keygen and Ucode HMAC-signing primitives, but no network client integrates them; neither is target-router verified.
- `GT_STATE_DIR` may point to a dedicated private persistent mount for the replay journal; default `/tmp/gt` is ephemeral and does not survive host replacement.
- The Psiphon SOCKS path is TCP-only. UDP (including UDP DNS) is blocked in its Xray exit; it is not allowed to leak directly through the runner's default route. VPN Gate can carry UDP when the server and tunnel pass tests.
- VPN Gate profiles are parsed through a restrictive directive allowlist and endpoint matching before OpenVPN sees them. Unknown directives are rejected; some otherwise-valid VPN Gate configurations may therefore be unsupported.
- Relay SSH connections require explicit pinned known-host material in the `GT_RELAY_KNOWN_HOSTS` Actions secret. No trust-on-first-use fallback is permitted. The optional localtunnel helper is not downloaded dynamically.
- Runner and relay subprocess output is continuously size-bounded with one rotated predecessor; child environments are allowlisted; spawn failures are handled; the process supervisor handles SIGINT/SIGTERM and bounded shutdown.

## Test

```sh
npm run check
npm test
```

Tests use Node's built-in test runner and need no third-party packages.

## Safety

Read the [bilingual safety document](https://github.com/ysa-py/zirgozar/blob/master/docs/SAFETY.md) before any isolated evaluation. This source provides no supported production session workflow. The LuCI GitHub Tunnel page and RPC exist for account and rotation control; they do not implement a tunnel data path.

## Required integration work not included in this bundle

This bundle alone is **not** a complete `github-tunnel-proxy` feature in Zirgozar. The OpenWrt package includes `zgz-gt-crypto` (X25519 key generation and v2 envelope opening), `zgz-gt-auth` (the runner's command HMAC signer), and opt-in GitHub account provisioning with a durable queue, procd worker and LuCI/RPC/ACL controls. The router still has no network client that fetches envelopes, installs or rotates session state, invokes the signer, or dispatches commands; it still needs a policy-compliant execution host, durable session/replay integration and a node adapter connected to profiles/failover. GitHub account authorization is explicit Device Flow consent, not permission to host a tunnel. The GitHub-hosted persistent tunnel deployment is explicitly blocked by provider terms; do not restore it. Until a permitted host, the client integration, and target-device acceptance exist, do not provision a production session or describe it as end-to-end READY.

GitHub Actions usage allowances are plan-dependent and are not a fixed number of minutes or sessions. The previous `ZERO_BILLING_ENFORCED` variable was an owner attestation, not a live quota meter. This PR does not launch a session or verify a zero-billing allowance. Do not enable a paid plan or service automatically.

## Limitations

- No real OpenWrt router or Iranian ISP path was available for acceptance testing.
- A successful unit test or WebSocket handshake through a stand-in is not proof of a real Tor/Psiphon/Aether composite route.
- The retained Actions workflows run source tests and optional control-plane checks only; they do not host a session or provide a tunnel service.
- Any future host or provider must be reviewed for policy, billing, data handling and account authorization before use.


## Provider and provenance gates

- Read [the current policy assessment](../../docs/POLICY_RISK.md) before further work.
- Quick Tunnels are documented by Cloudflare for testing and development and have no uptime guarantee; they are not a production availability promise.
- The supplied runner archive did not include a licence or source manifest. Upstream MLMVPN file provenance and applicable notices remain under review. Do not strip copyright or licence notices from any source that is later established to be derived from an upstream project.

## Readiness semantics

The runner's WebSocket probe validates transport reachability (HTTP 101 and the WebSocket accept
proof) only. It does **not** prove VLESS client authentication or successful application traffic.
Accordingly, this source reports `transport-reachable`, never `ready`, until a separate
router-side authenticated VLESS and application-level test supplies end-to-end evidence. The
optional named-tunnel slot's local `/ready` metric is reported as `connectorReady` only; it is not
counted as a client-reachable data path. Do not treat either signal as production readiness.

## Control-command security boundary

The runner now requires an HMAC-SHA256 request signature derived from a 32-byte key carried only inside the sealed session envelope. The MAC input is UTF-8 bytes in this exact format (no trailing newline): `POST\n<path>\n<request-id>\n<expiry-ms-decimal>\n<lowercase-hex-SHA256-of-exact-body-bytes>`. The signature is unpadded base64url HMAC-SHA256. The key is represented as canonical unpadded base64url; request ID and expiry are also sent in `X-GT-Request-ID` and `X-GT-Expires`, with the signature in `X-GT-Auth`. The MAC binds the HTTP method, exact route, unique request ID, expiry and SHA-256 of the exact request bytes. It has a 60-second maximum validity window; there is no plaintext bearer fallback. The runner journals accepted IDs to a mode-0600 file in a mode-0700 directory before side effects and caches bounded responses for idempotent retries. Corrupt or accessible-to-other-users journal files fail closed. A deterministic independently calculated wire vector is covered in `test/command-auth.test.mjs`; it does not replace target-side interoperability testing.

This closes first-use bearer-token theft and replay across a runner process restart when its journal remains on private durable storage. It does not encrypt request bodies or status responses end-to-end: an intermediary terminating the outer TLS can observe those contents. The repository has only a limited router-side HMAC signer primitive; it still has no integrated router client, durable client nonce store, or persistent runtime deployment, so end-to-end compatibility and production safety are not established. Do not expose sensitive command content through an untrusted relay.

## Strict reference opener and vector

`agent/open-seal.mjs` is the Node reference opener; `tools/gtcrypto` is a Go implementation cross-built for supported OpenWrt package architectures, using vendored BSD-3-Clause crypto modules. CI tests the Go implementation against a fixed envelope independently generated with Node's X25519/HKDF/AES-GCM implementation. `zgz-gt-auth` separately signs runner commands. Neither primitive is wired into a network client or persistent session manager. The opener rejects expired/missing `endsAt` values, but a caller must persist consumed session IDs and request IDs to reject replay across process restarts. CI build/vector results do not replace execution on a target OpenWrt device.


## Production execution-host gate (2026-12-22)

This source bundle is not a deployable user-traffic tunnel. Do not run it on GitHub-hosted Actions: the current GitHub Actions terms restrict that use, and the archived 5-minute job timeout cannot satisfy the 35-minute Agent deadline. Do not port the same proxy workload to Cloudflare Workers, Durable Objects, TCP Sockets, Quick Tunnels, or Cloudflare Tunnel under the self-serve agreement: the applicable Self-Serve Subscription Agreement section 2.2.1(j) prohibits VPN or similar proxy services. The successor agreement published on December 14, 2026 is effective January 15, 2027 and repeats the same clause. A protocol being technically available does not grant provider permission.

No provider-approved execution host, Lease API service, or integrated router session client is currently configured in this repository. The account/provisioning controls and local rotation helpers are not the missing data plane. A real deployment requires an explicitly authorized external host whose terms permit VPN traffic, plus a router client, a complete authenticated session lifecycle, TCP/UDP/DNS routing, leak tests and target-device acceptance. See [the execution-host decision](../../docs/GITHUB_TUNNEL_EXECUTION_HOST.md). Until then the only valid release status is NOT_PRODUCTION_READY.

See also [the production execution-host decision](../../docs/GITHUB_TUNNEL_EXECUTION_HOST.md).
