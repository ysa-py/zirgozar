# Zirgozar GitHub Tunnel runner (experimental foundation)

This directory is a source-controlled runner bundle intended to be copied into a **separate private runner repository** owned by an explicitly authorized GitHub account. It is not a VPS replacement and GitHub Actions is a temporary job runner, not an always-on server. The public `ysa-py/zirgozar` repository remains public; this bundle does not create private repositories, OAuth apps, tokens, secrets, or workflows on behalf of an account.

## Contents

- `agent/gt-agent.mjs`: session runner, sealed publication, status endpoint and bounded supervisor.
- `agent/exits.mjs`: isolated VPN Gate/Psiphon exit slots.
- `agent/relays.mjs`: outbound relay setup; SSH relays require explicit known-host pins, and localtunnel is used only when an already-installed binary path is supplied.
- `agent/seal.mjs`: X25519 + HKDF-SHA256 + AES-256-GCM session envelope.
- `agent/xray-config.mjs`: loopback-only VLESS/WS endpoint and restricted status-channel route.
- `agent/security.mjs`: subprocess environment, version pin, WebSocket verification, VPN Gate config allowlist, replay guard and bounded logs.
- `.github/workflows/vip-tunnel-v2.yml`: manual Actions entry point.

## Runtime contract

- Requires Node.js 22 or later on the Actions runner.
- `XRAY_VERSION` must be an exact entry in the runner's pinned release map. Unknown versions fail closed; there is no silent downgrade.
- `GITHUB_TOKEN` is retained only in the agent process, removed from `process.env` before child launch, and is not inherited by Xray, cloudflared, Psiphon, OpenVPN or relay helpers.
- The runner publishes only the authenticated, encrypted session envelope. X25519 private material remains client-side.
- The status endpoint's read method is `GET /s`. Mutating exit commands use `POST /x` and `POST /x/stop`, require `Authorization: Bearer <commandToken>` from the sealed session, a unique request ID, a short expiry, validated JSON and replay protection. Older clients that used unauthenticated GET mutations are incompatible until the router-side client is updated.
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

Read the [bilingual safety document](https://github.com/ysa-py/zirgozar/blob/master/docs/SAFETY.md) before configuring a runner or publishing a session. The LuCI page link will be wired only when the router-side page and RPC implementation are available.

## Required integration work not included in this bundle

This bundle alone is **not** a complete `github-tunnel-proxy` feature in Zirgozar. The repository still needs a router-side implementation for GitHub Device Flow and account consent, private runner repository provisioning, least-privilege token/secret setup, the matching X25519 decoder and command client, UCI/procd state management, LuCI/RPC/ACL controls, and a node adapter connected to existing profiles and failover. No client or UI code is fabricated here. Until that work is implemented and device-tested, do not provision a production session or describe it as end-to-end READY.

GitHub Actions minutes, storage, network egress and repository allowances are plan-dependent. This workflow does not claim a zero-cost quota or bypass provider limits. Do not select paid plans or enable paid services automatically. The `contents: write` token is limited to the private runner repository and is used only to publish encrypted session files.

## Limitations

- No real OpenWrt router or Iranian ISP path was available for acceptance testing.
- A successful unit test or WebSocket handshake through a stand-in is not proof of a real Tor/Psiphon/Aether composite route.
- Actions jobs terminate at the configured timeout and can be cancelled or throttled by GitHub.
- Provider terms, current plan quotas and account authorization must be checked by the account owner before dispatch.
