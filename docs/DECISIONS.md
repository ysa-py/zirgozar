# Engineering decisions — GitHub Tunnel Proxy runner foundation

Date: 2026-12-12

1. **Keep the public repository public.** Runner implementation is staged under `contrib/github-tunnel-proxy`; it is designed to be copied into an explicitly authorized private runner repository. This change does not create another repository or change the visibility of `ysa-py/zirgozar`.
2. **Do not introduce a second router load balancer.** Zirgozar already has profile orchestration, Tor/Psiphon reverse-carrier logic, Aether chaining and weighted route monitoring. A router node adapter must reuse those interfaces rather than instantiate an independent balancer.
3. **Use the repository's current package baseline.** The current source tree identifies itself as 5.9.19-r2. The older 5.9.18-r2 value in the submitted directive is historical and is not used to rewrite the main package version.
4. **Pin and fail closed on Xray versions.** The runner's default is Xray 26.11.9. A requested version must be present in the exact version map and have a syntactically valid HTTPS URL and SHA-256 digest. Unknown versions never fall back silently.
5. **Treat end-to-end health as protocol health.** A generic HTTP status is insufficient. A tunnel is healthy only after a WebSocket 101 upgrade with a matching `Sec-WebSocket-Accept` proof.
6. **Keep credentials out of subprocesses.** The GitHub token is held by the agent for the Contents API only; child environments are allowlisted. Cloudflared receives only its own tunnel token when configured.
7. **Fail closed on untrusted VPN profiles.** VPN Gate OpenVPN text is accepted only through a narrow directive allowlist and matching remote endpoint. Unsupported directives are rejected rather than passed to a privileged OpenVPN process.
8. **Do not leak Psiphon UDP.** Psiphon is TCP-only in this architecture. UDP, including UDP DNS, is sent to a blackhole outbound rather than the runner's default route.
9. **Mutating status commands require authorization.** `/s` is read-only. Exit start/stop use POST, a bearer token sealed to the router, short-lived unique request IDs, body validation, bounded rate, and replay/idempotency checks.
10. **Protect the billing boundary by default.** Actions dispatch is blocked unless repository variable `ZERO_BILLING_ENFORCED=verified-free-allowance` is explicitly set by the owner after checking the applicable plan. This is an operator attestation, not a provider quota API; it must never be represented as automated quota measurement.
11. **Separate safety documentation from an unfinished UI.** A bilingual `docs/SAFETY.md` is included now; LuCI linking must be added together with the actual runner view and RPC endpoints, not a dead menu entry.
12. **Do not claim the full router feature is delivered.** Device Flow, per-account private-repository provisioning, router-side decryption and command calls, LuCI/RPC/ACL/UCI/procd integration, node-engine integration and hardware end-to-end validation remain separate required work. No fabricated client implementation is included.

13. **Bound logs during writes, not only at process launch.** Long-lived runner and relay subprocesses use parent-side pipes and a bounded append helper that retains at most one current and one rotated log, each capped at the configured size.
14. **Treat subprocess spawn errors as lifecycle events.** A failed Xray, cloudflared or relay spawn must not become an unhandled EventEmitter error or leave the session supervisor believing the process is alive.
15. **Initialize stable-tunnel health state explicitly.** The stable connector miss counter is initialized before the first health interval so an enabled slot cannot trigger a ReferenceError on its first monitor pass.
