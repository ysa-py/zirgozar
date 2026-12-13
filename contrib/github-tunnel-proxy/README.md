# Zirgozar GitHub Tunnel runner (experimental research bundle)

This directory contains an experimental runner source bundle for code review and regression tests. It is not a supported production service or a complete router feature. The persistent GitHub-hosted session workflow has been removed because the current GitHub Actions Additional Product Terms restrict GitHub-hosted runners to work related to the associated software project; hosting general user traffic through a long-lived tunnel is outside that CI purpose. The public `ysa-py/zirgozar` repository remains public. No account, private repository, OAuth grant, or secret is created by this source bundle.

## Contents

- `agent/gt-agent.mjs`: session runner, sealed publication, status endpoint and bounded supervisor.
- `agent/exits.mjs`: isolated VPN Gate/Psiphon exit slots.
- `agent/relays.mjs`: outbound relay setup; SSH relays require explicit known-host pins, and localtunnel is used only when an already-installed binary path is supplied.
- `agent/seal.mjs`: X25519 + HKDF-SHA256 + AES-256-GCM session envelope, signed with Ed25519 using a separately provisioned publisher key.
- `agent/xray-config.mjs`: loopback-only VLESS/WS endpoint and restricted status-channel route.
- `agent/security.mjs`: subprocess environment, version pin, WebSocket verification, VPN Gate config allowlist, replay guard and bounded logs.
- `openwrt-client/`: Go standard-library-only Ed25519 publisher-signature verifier, X25519/HKDF/AES-256-GCM envelope decrypter and HMAC-SHA-256 status-command signer; cross-compiles to static ARMv7 without CGO.
- No workflow in this repository starts or hosts a user tunnel. Only the bounded source-test workflow remains.

> **Policy gate — do not deploy a persistent user-traffic tunnel on GitHub-hosted Actions.** The included Actions workflow is for project tests only. Do not copy the removed `vip-tunnel-v2.yml` into a private repository or use account rotation to keep a runner alive. See [the provider-risk review](../../docs/POLICY_RISK.md).

## Runtime contract

- Requires Node.js 22 or later only for isolated source evaluation; this PR includes no GitHub-hosted workflow that starts the agent.
- `XRAY_VERSION` must be an exact entry in the runner's pinned release map. Unknown versions fail closed; there is no silent downgrade.
- `GITHUB_TOKEN` is retained only in the agent process, removed from `process.env` before child launch, and is not inherited by Xray, cloudflared, Psiphon, OpenVPN or relay helpers.
- The runner publishes only the Ed25519-signed, encrypted session envelope. X25519 private material remains client-side. `GT_SIGNING_PRIVATE_KEY` is mandatory for the agent; it must contain an Ed25519 PKCS#8 PEM private key supplied by the operator. The router pins the matching raw 32-byte Ed25519 public key (base64url, no padding) at `/etc/zirgozar/github-tunnel/publisher.pub`; unsigned or differently signed envelopes are rejected.
- The status endpoint's read method is `GET /s`. Mutating exit commands use `POST /x` and `POST /x/stop`; the experimental Runner requires `X-GT-Request-ID`, `X-GT-Expires`, and `X-GT-Auth` HMAC-SHA-256 headers over the method, exact path, request ID, expiry, and SHA-256 of the exact raw body bytes. The independent 32-byte `statusCommandKey` is present only inside the X25519/HKDF/AES-256-GCM sealed session payload. Bearer authorization is rejected. Request freshness, duplicate-ID idempotency, duplicate JSON-key rejection, strict UTF-8, body size and JSON nesting limits are enforced. **A first OpenWrt-side cryptographic companion now exists under `openwrt-client/`: it generates an X25519 keypair, authenticates/decrypts the session envelope, stores secrets in mode-0600 files, and signs the exact command bytes. The companion now includes a bounded HTTPS command sender with TLS certificate verification, a 10-second timeout, redirect refusal, a 64 KiB response cap and the required per-session HMAC headers. A `fetch-open` wrapper now retrieves a sealed session file from the public repository's GitHub Contents API over HTTPS and immediately verifies/decrypts it. This is an on-demand fetch, not background polling. UCI/procd/LuCI lifecycle and real device acceptance are still absent, so the complete tunnel remains non-operational end-to-end. The `request` subcommand can send the exact signed command body to an HTTPS origin (`/x` or `/x/stop`); it refuses plain HTTP, URL credentials, path prefixes, query strings, fragments and redirects.**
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

This bundle alone is **not** a complete `github-tunnel-proxy` feature in Zirgozar. The repository still needs a router-side implementation for GitHub Device Flow and account consent, private runner repository provisioning, least-privilege token/secret setup, UCI/procd state management, LuCI/RPC/ACL controls, and a node adapter connected to existing profiles and failover. The cryptographic client primitives and a local key/session wrapper are present, and the envelope now requires an Ed25519 signature verified against a pinned publisher public key. The signed HTTPS command transport is now integrated into the Go companion and OpenWrt wrapper, but background session polling, UCI/procd lifecycle, LuCI/RPC controls and production Device Flow have not been integrated. Until those components are implemented and device-tested, do not provision a production session or describe it as end-to-end READY.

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

## Control-command security status

The earlier Bearer-token design exposed command credentials to a relay that terminated the outer TLS connection. The experimental Runner has since been changed to reject Bearer authentication and require a per-session HMAC-SHA-256 request MAC. The OpenWrt companion decrypts the sealed envelope and signs exact request bytes, including deterministic vector, tamper, freshness, duplicate-JSON and envelope-interoperability tests. The envelope publisher is now authenticated by a pinned Ed25519 signature. The companion now has bounded HTTPS fetch and signed-command transport, but it is not connected to the router's UCI/procd/LuCI lifecycle. Do not use this as a production control channel until those integration and device tests pass.

## Publisher signing-key provisioning (required)

Generate one Ed25519 keypair in a trusted operator environment (never on the router and never commit the private key):

```sh
openssl genpkey -algorithm ED25519 -out gt-publisher-private.pem
openssl pkey -in gt-publisher-private.pem -pubout -out gt-publisher-public.pem
node -e "const c=require('node:crypto'),k=c.createPublicKey(require('node:fs').readFileSync('gt-publisher-public.pem')); console.log(k.export({format:'jwk'}).x)"
```

Store the complete private PEM as the protected `GT_SIGNING_PRIVATE_KEY` environment secret for the independently operated agent. Copy only the printed base64url public-key value to the router and pin it with `zgz-gt-session trust-publisher '<BASE64URL_PUBLIC_KEY>'`. The command validates its 43-character base64url form, writes it atomically with restrictive permissions, is idempotent for the same key, and refuses to silently replace an existing trust anchor. Verify its fingerprint out-of-band before provisioning. Never generate a new key automatically on the router and never accept an unsigned fallback. Key rotation requires a separately reviewed, authenticated trust-anchor update; no automatic key rollover is implemented.