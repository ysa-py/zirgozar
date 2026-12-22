# GitHub Tunnel execution-host decision

Review date: 2026-12-22  
Decision: **BLOCKED — no approved execution host or complete router data plane**

## Executive decision

The current repository cannot make GitHub Tunnel operational merely by completing GitHub App authorization or account rotation. A working VPN tunnel needs an independently permitted machine or network service that actually terminates the client connection and forwards traffic to an egress network. That execution host is not provisioned by this repository.

Do not solve this missing dependency by running a persistent proxy on GitHub Actions or by moving the proxy to Cloudflare's self-serve edge products. Both options have explicit provider-policy restrictions documented below.

## Provider decision matrix

| Candidate | Technical capability | Provider-policy result | Project decision |
| --- | --- | --- | --- |
| GitHub-hosted Actions runner | Can execute Node/Xray binaries for a bounded job | Actions terms restrict general user-traffic proxy workloads; a short job timeout also cannot satisfy the Agent lifetime | **REJECTED** |
| GitHub self-hosted Actions runner | Can execute code on operator infrastructure | Actions terms also restrict prohibited uses of the Actions product/elements regardless of runner type | **REJECTED as a workaround** |
| Cloudflare Quick Tunnel | Publishes a temporary HTTPS origin endpoint | Cloudflare documents it for testing/development with no uptime guarantee; Cloudflare self-serve terms prohibit VPN or similar proxy services | **REJECTED for this data plane** |
| Cloudflare Workers / Durable Objects / TCP Sockets | Technically supports WebSockets and outbound TCP APIs | the Self-Serve Subscription Agreement applicable on the 2026-12-22 review date prohibits providing VPN or similar proxy services in section 2.2.1(j) | **REJECTED for this data plane** |
| User-owned / explicitly authorized external host | Can run a normal tunnel server and egress process | Depends on that host's actual provider terms, account permissions, network reachability and billing | **Potentially acceptable after verification** |

Sources:
- GitHub, [Terms for Additional Products and Features](https://docs.github.com/en/site-policy/github-terms/github-terms-for-additional-products-and-features), effective 2026-08-27. The Actions section restricts prohibited workloads regardless of whether a runner is self-hosted and restricts unrelated workloads on GitHub-hosted runners.
- Cloudflare, [archived pre-January 15, 2027 Self-Serve Subscription Agreement](https://nitpick.fyi/d/cloudflare.com/terms-c46439ae/en-us), last updated September 12, 2025 and last checked December 9, 2026, section 2.2.1(j): the Services must not be used to provide a virtual private network or similar proxy services. Cloudflare's [successor agreement](https://www.cloudflare.com/terms-update/) is effective January 15, 2027 and repeats the restriction; see [Cloudflare's announcement](https://blog.cloudflare.com/terms-and-privacy-policy-update/).
- Cloudflare, [Quick Tunnels](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/): testing/development, no uptime guarantee, temporary hostname.
- Cloudflare, [TCP sockets](https://developers.cloudflare.com/workers/runtime-apis/tcp-sockets/): technical API reference, not a waiver of the provider restriction.

## What is already present

| Component | Current state |
| --- | --- |
| GitHub App Device Flow and account/repository management | Source implementation exists; live owner authorization is still required |
| Repository workflow provisioning | Source implementation and tests exist |
| GitHub Actions account selection and credential check | Control-plane-only workflow; it does not host a session |
| OpenWrt token files and local round-robin | Implemented and tested |
| OpenWrt procd agent/watchdog scaffolding | Implemented; depends on an external Lease API and a functioning session consumer |
| Lease API server | **Missing** |
| Router client to fetch, open, renew and retire a sealed session | **Missing** |
| Integrated client command signer and durable client replay state | **Missing as an end-to-end network client** |
| External egress/tunnel execution host | **Not provisioned or verified** |
| Full TCP/UDP/DNS policy routing and leak prevention | **Not implemented/verified end-to-end** |
| AC-1304 physical acceptance | **Not tested** |

## Required architecture before implementation can be called complete

1. **Explicit host authorization.** The owner selects a host or network they control or are authorized to use. The provider must explicitly permit VPN/proxy traffic. No account creation, paid upgrade, or service enablement happens without owner consent.
2. **Host adapter.** Provision a hardened tunnel daemon on that host with pinned release artifacts, private credentials, restricted ingress, bounded resources, and service supervision.
3. **Control-plane API.** Implement authenticated, idempotent claim/heartbeat/report/session-renewal operations with lease expiry, account ownership checks, concurrency locking and durable state. The API must run on an approved host, not a GitHub Actions runner.
4. **Router session client.** Implement a native OpenWrt-compatible client that fetches the session envelope, authenticates the host, opens the envelope, persists consumed session IDs and request counters, signs commands, rotates sessions make-before-break, and rolls back safely.
5. **Traffic integration.** Connect the client to Xray/Aether profiles and fw4/nftables. Define and test TCP, UDP, DNS, IPv4, IPv6, MTU, failover, kill-switch and direct-leak behavior. Unsupported transports must fail closed and be reported honestly.
6. **Acceptance.** Run protocol interoperability tests, real network tests, system-QEMU installation, resource tests, then physical AC-1304 tests. Test loss of control-plane connectivity, expired/replayed sessions, host restart, quota exhaustion and recovery.

## Automatic operation contract

After the owner has explicitly authorized a policy-compliant host and the required network endpoint, routine lifecycle work can be automatic: provision the daemon, acquire credentials, establish a session, renew it, monitor health, rotate with make-before-break, and recover after failures.

The first setup cannot be honestly advertised as zero-click while the execution host/provider is unknown. A one-time owner action is required to select/authorize a permitted host and any public ingress or account. The automation must never silently use GitHub Actions, Cloudflare self-serve products, extra accounts, or a paid service as a substitute.

## Release status and readiness semantics

- BLOCKED_NO_APPROVED_EXECUTION_HOST: no provider-approved host has been selected and authorized.
- BLOCKED_NO_LEASE_API: the external Lease service is absent.
- BLOCKED_NO_ROUTER_SESSION_CLIENT: the router cannot acquire and consume a session end-to-end.
- NOT_PRODUCTION_READY: required traffic, DNS, leak, failover and hardware acceptance has not passed.

A GitHub Actions green check, OAuth consent, repository creation, a successful WebSocket upgrade, or cloudflared's local /ready response is not evidence that router traffic is forwarded. Only a verified end-to-end application request and leak-test suite may promote the service to READY.


### Contract version note

This review is dated December 22, 2026. Cloudflare's published successor Self-Serve Subscription Agreement is effective January 15, 2027, so it is not cited as already effective on the review date. The previously applicable agreement's archived copy, last updated September 12, 2025 and last checked December 9, 2026, already contains section 2.2.1(j)'s VPN/similar-proxy restriction. Confirm the exact contract accepted by the relevant account before any real deployment.
