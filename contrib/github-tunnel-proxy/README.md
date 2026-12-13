# Zirgozar GitHub Tunnel runner (experimental research bundle)

This directory contains an experimental runner source bundle for code review and regression tests. It is not a supported production service or a complete router feature. The persistent GitHub-hosted session workflow has been removed because the current GitHub Actions Additional Product Terms restrict GitHub-hosted runners to work related to the associated software project; hosting general user traffic through a long-lived tunnel is outside that CI purpose. The public `ysa-py/zirgozar` repository remains public. No account, private repository, OAuth grant, or secret is created by this source bundle.

## Contents

- `agent/gt-agent.mjs`: session runner, sealed publication, status endpoint and bounded supervisor.
- `agent/exits.mjs`: isolated VPN Gate/Psiphon exit slots.
- `agent/relays.mjs`: outbound relay setup; SSH relays require explicit known-host pins, and localtunnel is used only when an already-installed binary path is supplied.
- `agent/seal.mjs`: X25519 + HKDF-SHA256 + AES-256-GCM session envelope.
- `agent/xray-config.mjs`: loopback-only VLESS/WS endpoint and restricted status-channel route.
- `agent/security.mjs`: subprocess environment, version pin, WebSocket verification, VPN Gate config allowlist, replay guard and bounded logs.
- `openwrt-client/`: Go standard-library-only X25519/HKDF/AES-256-GCM envelope opener and HMAC-SHA-256 status-command signer; cross-compiles to static ARMv7 without CGO.
- No workflow in this repository starts or hosts a user tunnel. Only the bounded source-test workflow remains.

> **Policy gate — do not deploy a persistent user-traffic tunnel on GitHub-hosted Actions.** The included Actions workflow is for project tests only. Do not copy the removed `vip-tunnel-v2.yml` into a private repository or use account rotation to keep a runner alive. See [the provider-risk review](../../docs/POLICY_RISK.md).

## Runtime contract

- Requires Node.js 22 or later only for isolated source evaluation; this PR includes no GitHub-hosted workflow that starts the agent.
- `XRAY_VERSION` must be an exact entry in the runner's pinned release map. Unknown versions fail closed; there is no silent downgrade.
- `GITHUB_TOKEN` is retained only in the agent process, removed from `process.env` before child launch, and is not inherited by Xray, cloudflared, Psiphon, OpenVPN or relay helpers.
- The runner publishes only the authenticated, encrypted session envelope. X25519 private material remains client-side.
- The status endpoint's read method is `GET /s`. Mutating exit commands use `POST /x` and `POST /x/stop`; the experimental Runner requires `X-GT-Request-ID`, `X-GT-Expires`, and `X-GT-Auth` HMAC-SHA-256 headers over the method, exact path, request ID, expiry, and SHA-256 of the exact raw body bytes. The independent 32-byte `statusCommandKey` is present only inside the X25519/HKDF/AES-256-GCM sealed session payload. Bearer authorization is rejected. Request freshness, duplicate-ID idempotency, duplicate JSON-key rejection, strict UTF-8, body size and JSON nesting limits are enforced. **A first OpenWrt-side cryptographic companion now exists under `openwrt-client/`: it generates an X25519 keypair, authenticates/decrypts the session envelope, stores secrets in mode-0600 files, and signs the exact command bytes. It is not yet wired to the router's UCI/procd/LuCI lifecycle or HTTP transport, so the complete tunnel remains non-operational end-to-end.**
- The Psiphon SOCKS path is TCP-only. UDP (including UDP DNS) is blocked in its Xray exit; it is not allowed to leak directly through the runner's default route. VPN Gate can carry UDP when the server and tunnel pass tests.
- VPN Gate profiles are parsed through a restrictive directive allowlist and endpoint matching before OpenVPN sees them. Unknown directives are rejected; some otherwise-valid VPN Gate configurations may therefore be unsupported.
- Relay SSH connections require explicit pinned known-host material in the `GT_RELAY_KNOWN_HOSTS` Actions secret. No trust-on-first-use fallback is permitted. The optional localtunnel helper is not downloaded dynamically.
- Runner and relay subprocess output is continuously size-bounded with one rotated predecessor; child environments are allowlisted; spawn failures are handled; the process supervisor handles SIGINT/SIGTERM and bounded shutdown.

## Test

```sh
npm run check
npm test
cd openwrt-client
gofmt -w .
go test ./...
go vet ./...
GOOS=linux GOARCH=arm GOARM=7 CGO_ENABLED=0 go build -trimpath -o zgz-gt .
```

Tests use Node's built-in test runner and need no third-party packages.

## Safety

Read the [bilingual safety document](https://github.com/ysa-py/zirgozar/blob/master/docs/SAFETY.md) before any isolated evaluation. This PR provides no supported production session workflow. A LuCI link can be added only after the router-side page and RPC implementation exist.

## Required integration work not included in this bundle

This bundle alone is **not** a complete `github-tunnel-proxy` feature in Zirgozar. The repository still needs a router-side implementation for GitHub Device Flow and account consent, private runner repository provisioning, least-privilege token/secret setup, UCI/procd state management, LuCI/RPC/ACL controls, and a node adapter connected to existing profiles and failover. The cryptographic client primitives and a secure key/session wrapper are present, but no HTTP polling/command transport, UCI/procd lifecycle, LuCI/RPC controls or production Device Flow have been integrated. Until those components are implemented and device-tested, do not provision a production session or describe it as end-to-end READY.

GitHub Actions usage allowances are plan-dependent and are not a fixed number of minutes or sessions. The previous `ZERO_BILLING_ENFORCED` variable was an owner attestation, not a live quota meter. This PR does not launch a session or verify a zero-billing allowance. Do not enable a paid plan or service automatically.

## Limitations

- No real OpenWrt router or Iranian ISP path was available for acceptance testing.
- A successful unit test or WebSocket handshake through a stand-in is not proof of a real Tor/Psiphon/Aether composite route.
- The retained Actions workflow runs source tests only; it does not host a session or provide a service.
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

## Control-command security limitation

The current experimental status client contract sends the decrypted `commandToken` as a Bearer authorization header. Because the VLESS inbound uses `decryption: 'none'` and a public relay may terminate the outer TLS connection, that relay can observe the command token and command contents. The replay guard is not a substitute for end-to-end command authentication. Do not use untrusted relay paths for sensitive operation until a matched router client and runner use a request MAC over method, path, request ID, expiry and body digest, with no plaintext bearer fallback. This repository does not yet contain that router client, so the limitation remains open.
