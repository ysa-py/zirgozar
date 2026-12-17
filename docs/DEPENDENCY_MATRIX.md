# GitHub Tunnel Proxy dependency and reachability matrix

Review date: 2026-12-13. This matrix describes the source currently in PR #10 and explicitly distinguishes implemented code from unimplemented router integration. A listed endpoint is a measurement candidate, not a claim that it is reachable from Iran or available at all times.

| Operation | Required services / hosts | Measurement required | Fallback / blocked behaviour | Current status |
|---|---|---|---|---|
| Source CI (syntax/tests) | GitHub repository, GitHub Actions test runner, Node.js 22 toolchain | Checkout, Node version, `npm run check`, `npm test` | Re-run locally from a trusted checkout; no tunnel is started | Implemented and CI-tested |
| Router Device Flow | GitHub device authorization page and `api.github.com` token polling | TLS certificate, HTTP status, OAuth response, polling interval, `slow_down`, expiry/denial | Would queue locally; no implementation exists to do this today | Not implemented |
| Account permission inspection | GitHub REST API, supported App/OAuth permission model | Authenticated API response, permission set, expiry/revocation | Fail closed; do not provision | Not implemented |
| Private per-account repository provisioning | `api.github.com` repository and Contents APIs | Authenticated create/get, private visibility, default branch, file tree, commit SHA, Actions state | Queue only after secure local queue exists; no fallback is currently implemented | Not implemented |
| Workflow deployment | GitHub repository Contents API and Actions workflow endpoints | File SHA, workflow state, permissions and repository settings | **No persistent tunnel workflow is deployed by this PR** | Intentionally disabled |
| Session dispatch for user traffic | GitHub Actions workflow dispatch endpoint | Would require policy, billing, and provider approval in addition to API success | Do not dispatch a long-lived user-traffic tunnel through GitHub-hosted runners | Blocked by policy gate |
| Sealed session publication | `api.github.com` Contents API for `sessions/<id>.json` in the old runner design | HTTPS/TLS, authenticated status, commit and blob verification | The code serializes bounded publication attempts, but router rendezvous/fallback is not integrated | Runner code only; no supported end-to-end client |
| Quick Tunnel candidate | `cloudflared` download from GitHub Releases; Cloudflare edge; `trycloudflare.com` name | DNS, TCP, TLS certificate, real WebSocket 101 and `Sec-WebSocket-Accept` | Mark unavailable; do not assume Cloudflare reachability; Quick Tunnel has no uptime guarantee | Experimental path only; not production-approved |
| Public SSH relay candidate | Configured relay hostnames, DNS, TCP/SSH, pinned host keys, reverse-forward target | DNS, TCP, SSH host-key verification, then real WebSocket upgrade through relay | Skip a relay with missing/changed host pin or failed health test; other relays are untrusted candidates | Runner code only; no current target-line measurements |
| Optional localtunnel | Operator-provided local binary plus its configured service | Binary identity/version, DNS/TLS, WebSocket upgrade | Disabled when no preinstalled binary is provided; no runtime npm download | Optional candidate only |
| Status read path | An already working data path to the runner status host | TLS/relay path plus valid response and session identity | Without a live path, status cannot be polled remotely | Runner endpoint exists; router client absent |
| Authenticated exit commands | Existing status path, command token, request ID, expiry, replay guard | Authenticated POST, bounded request body, expiry and replay checks | Reject invalid or repeated command; never turn a failed request into success | Runner implementation/tests exist; router command client absent |
| Runner-side renewal | Authenticated live status path plus successor orchestration permission | Command authentication, dead-man switch, policy and budget gate, successor proof | No automatic chain; no remote renewal in total blackout | **Not implemented** |
| Local OpenWrt service | Router-local LuCI/rpcd/ubus/UCI/procd and local storage | Local socket/service checks independent of WAN | Must preserve local LAN and configuration during blackout | Not implemented in this PR |
| Offline repair/import | Verified cached files, signed snapshot, local USB/LAN/Extroot | Signature, architecture, version, expiry, size and replay checks | Reject unverified bundle; do not download the only repair tool | Not implemented in this PR |
| DNS resilience | Router resolver plus explicitly configured DNS/DoH/DoT endpoints | Resolve and compare answers, TLS identity, response integrity, WAN binding | Use bounded retry and last-known-good only while valid | No router-side implementation |
| WAN/profile balancing | Existing Zirgozar route/profile APIs and measured independent WANs | Real end-to-end probe per path and WAN; detect loops/leaks | Preserve last-known-good; no new parallel balancer | No GitHub Tunnel node adapter exists |

## Reachability rules

1. A successful DNS lookup is not proof of TCP, TLS, authentication, or service reachability.
2. A process being alive or a tunnel hostname being printed is not proof of a functioning WebSocket path.
3. Every TLS probe must verify the certificate and the intended hostname. No invalid-TLS or IP-substitution fallback is allowed.
4. An existing sealed status channel can only be used while its actual underlying route remains alive. It cannot provide connectivity after every route is gone.
5. The runner's own source comments report that `trycloudflare.com` was blocked on one earlier Iranian mobile-line measurement. That is historical, not a current nationwide conclusion. No live target ISP test was supplied.
6. If all configured probes fail, a single router can report only a widespread-connectivity-failure suspicion, not prove a national shutdown.
7. No path is READY until a router-side end-to-end data-plane test exists. That test does not exist in this PR.


## GitHub API operation → permission matrix (verified against the endpoints used by `tools/gtprovision` and the control-plane files)

| Operation | Endpoint | Token scope / permission | Notes |
|---|---|---|---|
| Account identity | `GET /user` | any valid token (`read:user` / metadata) | Numeric `id` is the immutable identity |
| Repository read | `GET /repos/{owner}/{repo}`, `GET /repos/{owner}/{repo}/branches/{branch}` | `repo` (private repo read) | Reuses only the authenticated owner's repo |
| Repository creation | `POST /user/repos` | `repo` (`public_repo` is not enough for private) | Always `private: true`, `auto_init: true` |
| Managed file create/update | `GET/PUT /repos/{owner}/{repo}/contents/{path}` | `repo`; workflow files under `.github/workflows/` also need `workflow` | 403 mentioning workflow maps to `missing_permission_workflows` |
| Actions secret public key | `GET /repos/{owner}/{repo}/actions/secrets/public-key` | `repo` (Actions secrets write) | Encrypted with libsodium sealed box (`crypto_box_seal` layout) |
| Actions secret write/read metadata | `PUT/GET /repos/{owner}/{repo}/actions/secrets/GT_TOKENS_JSON` | `repo` (Actions secrets write/read) | Value is never read back (GitHub API does not return it) |
| Actions variable write/read | `POST/PATCH/GET /repos/{owner}/{repo}/actions/variables` | `repo` (Actions variables) | Optional `GT_ROTATE_ENABLED`; value read back for verification |
| Workflow listing | `GET /repos/{owner}/{repo}/actions/workflows` | `repo` (Actions read) | Must list the expected path and `state=active` |
| Workflow dispatch | `POST /repos/{owner}/{repo}/actions/workflows/{id}/dispatches` | `repo` (Actions write) | `dry_run=true` only |
| Workflow run inspection | `GET /repos/{owner}/{repo}/actions/workflows/{id}/runs` | `repo` (Actions read) | Completed + conclusion `success` + expected branch required |

OAuth device flow (`tools/gtprovision/device.go`) uses `repo workflow` scopes.
GitHub OAuth App tokens do not expire and have no refresh token; GitHub App
expiring user tokens require the app client secret to refresh, which is not
stored on the router, so expiry results in `REAUTHORIZATION_REQUIRED`.
