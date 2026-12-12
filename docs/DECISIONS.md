# Engineering decisions — GitHub Tunnel Proxy runner foundation

Date: 2026-12-12

1. **Keep the public repository public.** Runner implementation is staged under `contrib/github-tunnel-proxy` as an experimental source and regression-test fixture. It is not to be copied into a private repository for a persistent GitHub-hosted user-traffic service. This change does not create another repository or change the visibility of `ysa-py/zirgozar`.
2. **Do not introduce a second router load balancer.** Zirgozar already has profile orchestration, Tor/Psiphon reverse-carrier logic, Aether chaining and weighted route monitoring. A router node adapter must reuse those interfaces rather than instantiate an independent balancer.
3. **Use the repository's current package baseline.** The current source tree identifies itself as 5.9.19-r2. The older 5.9.18-r2 value in the submitted directive is historical and is not used to rewrite the main package version.
4. **Pin and fail closed on Xray versions.** The runner's default is Xray 26.11.9. A requested version must be present in the exact version map and have a syntactically valid HTTPS URL and SHA-256 digest. Unknown versions never fall back silently.
5. **Treat the WebSocket check as an ingress smoke test only.** A generic HTTP status is insufficient; the runner checks for a WebSocket 101 upgrade with a matching `Sec-WebSocket-Accept` proof. That does not prove a router's real application/data-plane path and cannot by itself mark the complete Zirgozar feature READY.
6. **Keep credentials out of subprocesses.** The GitHub token is held by the agent for the Contents API only; child environments are allowlisted. Cloudflared receives only its own tunnel token when configured.
7. **Fail closed on untrusted VPN profiles.** VPN Gate OpenVPN text is accepted only through a narrow directive allowlist and matching remote endpoint. Unsupported directives are rejected rather than passed to a privileged OpenVPN process.
8. **Do not leak Psiphon UDP.** Psiphon is TCP-only in this architecture. UDP, including UDP DNS, is sent to a blackhole outbound rather than the runner's default route.
9. **Mutating status commands require authorization.** `/s` is read-only. Exit start/stop use POST, a bearer token sealed to the router, short-lived unique request IDs, body validation, bounded rate, and replay/idempotency checks.
10. **Historical billing gate (superseded).** An earlier draft used `ZERO_BILLING_ENFORCED=verified-free-allowance` as an owner assertion before dispatch. It was never a provider quota API or an automated billing check. This draft gate is retired: the persistent tunnel workflow has been removed under decision 16, so this variable must not be used to re-enable hosted tunnel dispatch.
11. **Separate safety documentation from an unfinished UI.** A bilingual `docs/SAFETY.md` is included now; LuCI linking must be added together with the actual runner view and RPC endpoints, not a dead menu entry.
12. **Do not claim the full router feature is delivered.** Device Flow, per-account private-repository provisioning, router-side decryption and command calls, LuCI/RPC/ACL/UCI/procd integration, node-engine integration and hardware end-to-end validation remain separate required work. No fabricated client implementation is included.

13. **Bound logs during writes, not only at process launch.** Long-lived runner and relay subprocesses use parent-side pipes and a bounded append helper that retains at most one current and one rotated log, each capped at the configured size.
14. **Treat subprocess spawn errors as lifecycle events.** A failed Xray, cloudflared or relay spawn must not become an unhandled EventEmitter error or leave the session supervisor believing the process is alive.
15. **Initialize stable-tunnel health state explicitly.** The stable connector miss counter is initialized before the first health interval so an enabled slot cannot trigger a ReferenceError on its first monitor pass.


## Policy and provenance decisions — 2026-12-13

16. **Do not run a persistent user-traffic tunnel on GitHub-hosted Actions.** The current GitHub Additional Product Terms restrict GitHub-hosted runner activities to the associated software project's production, testing, deployment, or publication; a general-purpose router traffic relay is outside that CI purpose. The long-lived `vip-tunnel-v2.yml` workflow is removed. Actions may run bounded repository tests and package builds only. See `docs/POLICY_RISK.md`.
17. **The zero-billing variable is not a billing meter.** `ZERO_BILLING_ENFORCED=verified-free-allowance` was an operator-entered assertion; it did not measure remaining compute or storage usage and cannot guarantee no charge. No billing or plan upgrade is performed automatically.
18. **Do not pool free accounts to multiply allowance.** Follow GitHub's one-free-account-per-person/legal-entity rule, its separate machine-account conditions, and the prohibition on shared logins. Never rotate accounts to avoid quotas, billing, rate limits, or enforcement.
19. **Cloudflare Quick Tunnels are test-only candidates.** They have no uptime guarantee, temporary hostnames, request limits, and documented testing/development intent. Do not make them a required production transport.
20. **Refresh cloudflared only from verified official release metadata.** The runner uses the official 2026.12.0 Linux x86_64 asset and its published SHA-256 digest, checked on 2026-12-13. The pin and digest are covered by a regression test.
21. **Preserve provenance uncertainty.** The provided ZIP has no embedded licence, upstream commit identifier, or checksum manifest. The Android and Windows MLMVPN repositories have different licence files. Do not assume one licence applies to all source files; complete file-level provenance before further redistribution.
22. **CI must not reintroduce a hosted tunnel runtime.** `test/policy.test.mjs` scans this repository's workflow directories for known persistent-tunnel launch patterns and checks that every Action in the retained tunnel-test workflow is pinned to a full commit SHA.

23. **Use reviewed Node 24 GitHub Actions runtimes.** The previous checkout/setup-node SHAs triggered GitHub's Node 20 deprecation warning. The test workflow now pins checkout v7.0.1 (`3d3c42e5aac5ba805825da76410c181273ba90b1`) and setup-node v7.2.0 (`8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce`); both upstream `action.yml` files declare `node24`. `test/policy.test.mjs` fixes these reviewed SHAs until their runtimes are re-audited.
