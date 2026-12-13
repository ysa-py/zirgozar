# Supplied Tunnel archive and recording audit

Review date: 2026-12-13  
Repository baseline: `master` at merge commit `abeeed8cd12af2fbc476bd6654863dd64afa8190`  
Input: user-supplied `vip-cloud-tunnel-main.zip`, `1000021130.mp4`, `1000021101.mp4`

## 1. Archive inventory and integrity

The ZIP opened successfully. It contains 11 entries including directories and exactly seven source/document files:

| Path | Bytes | SHA-256 |
|---|---:|---|
| `.github/workflows/vip-tunnel-v2.yml` | 1,801 | `2f98eddd6d57d18443adf6ef9bebe71cff6dd6fbb9daa70064e9d5cc2d930735` |
| `README.md` | 131 | `8001867a15413bc531dd28660a26f056ce176d693b89ebf3ff5e3b9ae6b9cd05` |
| `agent/exits.mjs` | 32,442 | `2194eead6d77be308ccda9be27195d8ac7b0411f10487dc947d2f2e64fb1ee2d` |
| `agent/gt-agent.mjs` | 24,832 | `a00c85eb0b2e418c1b401529c19dce1bbe53299267017e87976c51284bfaa01e` |
| `agent/relays.mjs` | 9,445 | `1276cc74e4fc81e1cf6f95ee25af08dc4c72cf740f071e3e29b03e6a8e3f317e` |
| `agent/seal.mjs` | 1,520 | `f12e5c068af5472be29c2fbba76255c4c54ac680bfc8467fc25d91e950070772` |
| `agent/xray-config.mjs` | 4,083 | `fe39feef80cc8f8118f69d9651b07aa60d996b5f6bd4b911e9827e7deb6fcfc` |

No checksum manifest or licence/provenance manifest is embedded in the ZIP. Hashes above were computed from the extracted bytes; they are not publisher-provided checksums.

All five supplied `.mjs` files pass Node syntax parsing (`node --check`, 5/5). This does not establish that the workflow runs, dependencies are complete, cryptography is interoperable, or a tunnel works end to end.

## 2. Material defects in the supplied archive

The supplied archive is an older and materially less hardened source snapshot than the current repository's `contrib/github-tunnel-proxy/` tree.

| Area | Observed in supplied ZIP | Consequence |
|---|---|---|
| Workflow permissions | `contents: write`; no bounded Actions-dispatch permission model | Broader write access than the workflow's stated session need; no safe successor dispatch contract |
| Action pinning | `actions/checkout@v4` mutable major tag | Action revision is not immutable |
| Xray selection | Only 26.9.9 and 26.7.28 digests; unknown input silently falls back to 26.9.9 | A request for 26.11.9 can silently run an older core |
| cloudflared | Pin is 2026.9.1 for linux-amd64 | The supplied archive does not establish current release validity or digest provenance |
| Lifetime | `timeout-minutes: 345`, `KEEP_ALIVE_MINUTES: 335` | A long-lived general user-traffic workload; policy review is required independently of available quota |
| Child processes | `spawn` calls do not consistently pass a minimal allowlisted environment | GitHub token and session inputs can be inherited by helpers |
| Relay SSH | `StrictHostKeyChecking=accept-new` and per-run known-host file | Trust-on-first-use is not a persistent host-key pin |
| localtunnel | `npx -y localtunnel@2` | Runtime package resolution is not an exact, integrity-pinned dependency |
| Xray inbound | VLESS `decryption: 'none'` | An intermediary terminating outer TLS may observe the inner stream and status bearer credential |
| Routing | `domainStrategy: 'AsIs'` | The explicit IP block rules do not themselves prove hostname-to-private-IP protection |
| Status mutation | GET-style state-changing routes are not protected by an end-to-end request MAC/replay contract | A reachable VLESS user can potentially invoke mutation routes; transport reachability is not client authentication |
| Publication | Revision is incremented before publication success; publication can create frequent Contents API commits | Failed publication can advance local revision; excessive repository history churn |
| Health/renewal | 60-second checks, two misses, fixed 12-minute ending lead | Failure detection and renewal timing are not derived from measured build-time distribution |
| Async errors | Late publication continuation lacks a terminal rejection handler | A rejected Promise can become unhandled after session publication |

These findings are archive-specific. The current repository's experimental runner contains later hardening in several of these areas; do not copy the older ZIP over the newer source.

## 3. Missing companion components

The ZIP does not contain:

- `agent/security.mjs` (present in the current repository's experimental bundle, absent from this ZIP);
- router-side `gt-session-crypto.js` / X25519 envelope opener;
- `gt-workflow-template.js`;
- `gt-slots.js`;
- the `cloudflare-worker/gt-broker` implementation;
- router transport/client code;
- Device Flow, credential store, account scheduler, provisioning client, UCI/procd integration, LuCI/RPC/ACL feature, or offline recovery implementation.

The old runner source imports only the modules present in the archive, so its five JavaScript modules pass syntax checks. That fact does not supply the missing router/client half and does not make the archive a complete installable feature.

## 4. Recordings — source-supported observations

Both MP4 files were inspected by sampling their displayed UI at multiple points; no personal account identifier, IP address or other identifying screen value is reproduced here.

- Recording `1000021130.mp4` shows a GitHub Tunnel UI, an account authorization flow, a build-progress screen, session metadata, exit-country choices and an external IP-check page.
- The GitHub authorization screen visibly requests broad repository access (public and private) and broad personal-user-data access, alongside workflow-related permission. The recording therefore does not demonstrate least-privilege authorization.
- The UI later displays **“Session ready — not connected”**. That is explicitly not evidence that the router's real application traffic has passed an end-to-end test.
- Recording `1000021101.mp4` shows Device Activation and code entry, followed by session-build progress. It does not show a complete verified application-traffic test, renewal, offline recovery, or a router reboot/restore test.
- An external IP-check page is visible in the first recording. A changed egress IP alone does not establish confidentiality, safety, anonymity, or correct routing of all traffic.

## 5. Current repository disposition

At the reviewed master commit:

- `contrib/github-tunnel-proxy/` is explicitly documented as an experimental source-review and regression-test bundle, not a supported production service.
- The persistent GitHub-hosted session workflow has been removed. The retained Actions workflow runs bounded project tests; it does not launch the agent or a user-traffic tunnel.
- `agent/security.mjs`, runner tests, bilingual safety guidance and policy documentation are present in the current repository.
- The current README explicitly lists router-side Device Flow, provisioning, matching crypto opener/client, UCI/procd, LuCI/RPC/ACL, node adapter and offline recovery as missing.
- The current `docs/POLICY_RISK.md` blocks a persistent general-user-traffic tunnel on GitHub-hosted Actions under the current Additional Product Terms. The old workflow must not be restored or copied into private repositories. A zero-cost quota does not override this policy restriction.

## 6. Required next engineering gate

The original request's GitHub Actions-hosted persistent tunnel cannot be implemented as specified without conflicting with the provider-policy gate recorded in the repository. Continue only with compliant components: local OpenWrt offline recovery, a provider-neutral node adapter for an independently authorized endpoint, secure client/runner protocol design for a permitted host, least-privilege Device Flow where actually needed, and reproducible package/hardware tests. Do not represent GitHub Actions as a free VPS or use account rotation to keep a user-traffic runner alive.

## 7. Reproduction

From an extracted copy of the supplied archive:

```sh
find agent -name '*.mjs' -print0 | xargs -0 -n1 node --check
```

Expected result for the supplied archive: five syntax checks exit successfully. No functional or end-to-end claim follows from this command.
