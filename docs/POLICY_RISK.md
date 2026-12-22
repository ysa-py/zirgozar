# Policy and provider-risk review

Review date: 2026-12-13  
Status: **BLOCKED for a GitHub-hosted persistent tunnel runtime**

This is an engineering risk assessment based on the official provider documents linked below. It is not legal advice. Provider terms and billing rules can change; re-check the live documents before any future deployment.

## 1. GitHub Actions: persistent user-traffic proxy is not an allowed hosted-runner workload

The GitHub Terms for Additional Products and Features, effective 2026-08-27, say that Actions must not be used for specified prohibited purposes and, when GitHub-hosted runners are used, for activities unrelated to production, testing, deployment, or publication of the software project associated with the repository. The same terms also prohibit disproportionate burdens on GitHub servers and give use as a CDN or as part of a serverless application as examples.

The proposed 335-minute session runs a general user-traffic tunnel for the router. Its purpose is not to build, test, deploy, or publish Zirgozar. Putting the runner source in the repository does not turn the user-traffic relay into a software-project CI task. The safe engineering decision is therefore to **not use GitHub-hosted Actions to operate this tunnel**.

Actions remain appropriate for the repository's bounded source checks, unit/regression tests, static analysis, and package builds. The persistent-session workflow `contrib/github-tunnel-proxy/.github/workflows/vip-tunnel-v2.yml` has been removed. The CI test workflow is retained and does not launch the agent, cloudflared, relays, or a long-lived session.

Do not restore the removed workflow, copy it into per-account repositories, set a repository variable to override this decision, or use account rotation to continue the same workload. This gate is independent of whether the account has unused included compute.

Official sources:
- [GitHub Terms for Additional Products and Features](https://docs.github.com/en/site-policy/github-terms/github-terms-for-additional-products-and-features) — effective 2026-08-27.
- [GitHub Actions billing and usage](https://docs.github.com/en/actions/concepts/billing-and-usage).
- [GitHub Actions limits](https://docs.github.com/en/actions/reference/limits).

## 2. Zero-billing is not established by a repository variable

The current GitHub Free usage table lists 500 MB of Actions artifact storage and **$12 USD of included compute usage per month**. This is a monetary allowance, not a fixed number of runner minutes or sessions. Standard GitHub-hosted runner usage for private/internal repositories can draw from included compute. Additional usage may be chargeable unless usage budgets and the stop-usage setting are configured; on accounts without a valid payment method, usage is blocked after included usage is consumed.

The previous workflow's `ZERO_BILLING_ENFORCED=verified-free-allowance` check was only an owner-entered string. It did not query the billing account, establish the applicable allowance, inspect remaining usage, or prove that a run could not incur a charge. It must not be represented as an automated zero-billing guard. Removing the persistent workflow is the only safe default in this PR; no paid upgrade or paid service is enabled.

Never hardcode a session count. Never treat a free-tier amount as permission to operate a workload that the provider terms otherwise disallow.

Official sources:
- [Product usage included with each GitHub plan](https://docs.github.com/en/billing/reference/product-usage-included).
- [GitHub Actions billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions).

## 3. Account pooling and account ownership

GitHub's Terms of Service state that one person or legal entity may maintain no more than one free account. A person may additionally control no more than one free machine account, which must be created by a human and used exclusively for automated tasks. A login may not be shared by multiple people.

Consequences for this project:
- Do not create or enroll extra accounts to multiply Actions allowances.
- Do not rotate accounts to avoid billing, usage limits, rate limits, enforcement, or suspension.
- Never ask an account owner to share their login or personal token.
- A future account integration must use explicit delegated permissions, least privilege, revocation, and a clear statement of which person/entity owns each account. It must not pool quotas as an evasion mechanism.

Official source:
- [GitHub Terms of Service](https://docs.github.com/en/site-policy/github-terms/github-terms-of-service).

## 4. Cloudflare Quick Tunnels are not a production availability layer

Cloudflare's Quick Tunnel documentation says they are for testing and development, have no uptime guarantee, use a temporary hostname that changes on recreation, support up to 200 in-flight requests, and do not support Server-Sent Events. Anyone with the URL can reach the exposed local service unless separate access controls are used.

Therefore Quick Tunnels may be evaluated as an optional test candidate only. They are not a stable production dependency, a guaranteed way around filtering, or a substitute for an independently controlled endpoint. The runner must not mark a path READY merely because cloudflared starts or prints a hostname.

Official source:
- [Cloudflare Quick Tunnels](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/) (documentation updated 2026-12-03).

## 5. Public relay and network exposure

The SSH reverse relays in the runner are independent third parties. Their uptime, privacy practices, retention, filtering reachability, and continued availability are not guaranteed by this repository. Require pinned SSH host keys; never fall back to trust-on-first-use. Do not route sensitive traffic through volunteer VPN Gate exits by default. A relay or CDN termination point may observe connection metadata and, depending on where TLS terminates, the inner stream.

The runner's VLESS inbound currently uses `decryption: 'none'`; the fact that the router-to-edge leg uses HTTPS/SSH does not mean every relay operator is unable to inspect data after termination. This must remain disclosed until an end-to-end transport-security design is implemented and tested.


## 5A. Status-command credential exposure

There is no plaintext bearer credential on the wire: the current experimental runner verifies an HMAC-SHA256 derived from a key inside the sealed session envelope and persists replay reservations before side effects. This protects command authentication when the key remains private, but the command body/response is not end-to-end encrypted through a TLS-terminating relay. A relay that can observe requests may still read command contents and status metadata. The router-side network client, durable client nonce store, and target-device interoperability test do not exist, so this protocol is not deployable or end-to-end verified.

Do not treat public relays as trusted. Keep sensitive command data out of this experimental protocol until an end-to-end encrypted request/response format, compatible router client, relay-observation test, and target acceptance testing are implemented.

## 6. OAuth consent seen in the supplied screen recording

A supplied video frame of the MLMVPN authorization flow displayed requests for public/private repository access, full personal user-data access, and permission to update GitHub Action workflow files. This is much broader than should be requested without a complete operation-by-operation justification. No OAuth application has been created or authorized by this change. A future Device Flow must use a supported application type and the narrowest permissions that actually support each operation; it must not copy the broad consent screen as-is.

The current PR #23 follow-up contains GitHub App Device Flow and a Go account/repository provisioning control plane in tools/gtcrypto. This implementation is source-reviewed and exercised against local mock GitHub servers; it has not been authorized or provisioned against a real GitHub account. The implementation is not a router tunnel data plane. See docs/GITHUB_TUNNEL_SETUP.md and docs/PR21-PR23-FEATURE-PARITY.md.

## 7. Source and licence provenance

The supplied ZIP contains seven source files but no `LICENSE`, `NOTICE`, copyright manifest, upstream commit identifier, or checksum manifest. The source comments identify MLMVPN as the original application context, but do not establish the copyright lineage of every file.

The currently inspected `mlmvpn/mlmvpn_android` `LICENSE` is GPL-3.0 text, including the standard section 7 additional-terms framework and section 13 text addressing combination with AGPL-3.0. The inspected `mlmvpn/mlmvpn_windows` `LICENSE` is a separate “MLMVPN Attribution License” v1.0 (September 2026), which is source-available and not OSI-approved and contains product/source/promotion attribution conditions. These are not interchangeable licences.

Before further copying or distributing upstream MLMVPN code:
1. establish file-by-file provenance;
2. retain the applicable original copyright and licence notices;
3. determine which upstream licence applies to each copied file;
4. comply with any attribution condition that actually applies;
5. record the resulting notice in the product and documentation.

No legal conclusion is made here about the exact origin or licence of every ZIP file. The LuCI About attribution cannot be implemented until the LuCI feature exists.

Inspected upstream sources:
- [MLMVPN Android repository](https://github.com/mlmvpn/mlmvpn_android).
- [MLMVPN Windows repository](https://github.com/mlmvpn/mlmvpn_windows).

## 8. Decision

**Do not run a persistent user-traffic tunnel on GitHub-hosted Actions.** Keep Actions limited to ordinary project CI. Keep the runner source as an experimental code sample for static/unit-test review only. A future deployment design must use an execution environment and network providers whose policies explicitly permit the intended use; it must independently verify cost, reachability, data handling, and availability. The current zero-recurring-cost requirement cannot override provider terms or create a guarantee that a free host will permit long-lived proxy workloads.


## 9. Execution-host provider gate — 2026-12-22

The Self-Serve Subscription Agreement version applicable on this review date contains the prohibition at section 2.2.1(j): the Services may not be used to provide a virtual private network or similar proxy service. A tracked copy of the prior agreement (last updated September 12, 2025; last checked December 9, 2026) contains this clause: [archived version](https://nitpick.fyi/d/cloudflare.com/terms-c46439ae/en-us). Cloudflare published a successor agreement on December 14, 2026; its [official terms page](https://www.cloudflare.com/terms-update/) states that version is effective January 15, 2027, after this review date, and it repeats the same prohibition. See Cloudflare's [announcement](https://blog.cloudflare.com/terms-and-privacy-policy-update/). This review therefore relies on the pre-January 15 agreement for the 2026-12-22 decision and records the successor wording only as a forward-looking confirmation. Before any deployment, verify the agreement accepted by the specific account and obtain written permission for any exception. A Worker, Durable Object, TCP Socket API, WebSocket relay, Quick Tunnel, or Cloudflare Tunnel must therefore **not** be deployed by this project as the user-traffic VPN/proxy data plane under the self-serve agreement. Technical support for WebSockets or outbound TCP does not grant permission to use those products for this purpose.

Cloudflare separately documents Quick Tunnels as testing/development tools, with no uptime guarantee and temporary hostnames; they are not a production substitute. See [Quick Tunnels](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/) and [TCP sockets](https://developers.cloudflare.com/workers/runtime-apis/tcp-sockets/). Do not implement a Cloudflare Worker / Durable Object proxy as a workaround for the Actions restriction.

GitHub's [Terms for Additional Products and Features](https://docs.github.com/en/site-policy/github-terms/github-terms-for-additional-products-and-features), effective 2026-08-27, restrict Actions itself (including elements of Actions when self-hosted runners are used) and restrict GitHub-hosted runner workloads unrelated to the repository software lifecycle. A self-hosted runner does not turn GitHub Actions into an approved general-purpose VPN service. A five-minute job timeout and a 35-minute application keep-alive are not a valid or functioning long-lived runtime design.

### Consequence

There is currently **no provider-approved execution host configured or provisioned by this repository**. GitHub App Device Flow can authorize a GitHub account and the Go helper can provision repository control-plane files; neither creates an independently authorized network egress host. The Lease API service for claim/report/heartbeat is also not implemented in this repository, and the router has no integrated session-fetch/data-plane client.

The only responsible current status is:

- GitHub account control/provisioning: implemented in source; real owner consent and live account acceptance pending.
- Local account-token storage and round-robin selection: implemented and covered by tests.
- GitHub-hosted persistent runner: prohibited by the documented GitHub policy gate.
- Cloudflare self-serve VPN/proxy relay: prohibited by the provider restriction above.
- External user-owned / explicitly authorized execution host: not configured or verified.
- Router-side session client and real TCP/UDP/DNS forwarding: missing.
- Production acceptance: **NOT_PRODUCTION_READY**.

A future implementation may integrate a host that the user owns or is explicitly authorized to use, but only after its provider terms explicitly permit this workload. That host must have a reachable ingress or an independently permitted reverse-connect path, a real egress route, bounded cost/usage controls, and a documented data-handling model. The project must not create accounts, accept paid upgrades, or consume provider quotas automatically to evade these gates.

A genuinely automatic first deployment still requires explicit owner consent to the selected host/provider and any required network permissions. After that consent, provisioning, session renewal, health checks, and recovery can be automated. "Zero-click" cannot safely mean silently creating or using an unapproved execution service.


## 10. Repository-level GitHub Actions budget guardrails — 2026-12-22

The managed credential-check workflow now has explicit resource limits. These are CI controls only; they do not enable or authorize a user-traffic tunnel.

- The scheduled workflow runs once per day, not every six hours.
- A read-only preflight queries this repository's workflow-run history before checkout or Node setup. It permits at most one workflow run per rolling 24-hour window for this repository; account count does not change this global 24-hour limit. If any prior run was created in that window, later steps are skipped. The preflight fails closed if the API request or timestamp parsing fails.
- The active job has a five-minute hard timeout.
- A repository-scoped concurrency group prevents parallel executions; an active run is not cancelled to make room for a duplicate.
- Multi-account rotation remains strict round-robin credential selection: one authorized account per eligible run, with no consecutive repeat while multiple enabled accounts exist. Default per-account controls are conservative (one selection per rolling day, a 24-hour minimum gap, a one-per-hour cap, jitter, and exponential cooldown after failures). These per-account controls do not multiply Actions compute or create a quota pool.
- Manual previews count against the workflow-level budget because they still consume runner compute.

**Scope limitation:** this is a per-repository guard, not a GitHub billing-account-wide meter. It does not create an account-wide or cross-repository quota pool. It cannot measure or cap other workflows or other repositories. It must not be copied across multiple accounts/repositories to multiply the budget. The project does not synchronize Actions allowances across accounts, use account rotation to avoid rate limits or billing, or create additional accounts. GitHub's Terms of Service permit no more than one free personal account per person or legal entity, with at most one additional free machine account for exclusively automated tasks; credentials and logins must not be shared among people. See [GitHub Terms of Service, Account Requirements](https://docs.github.com/en/site-policy/github-terms/github-terms-of-service).

The one-run-per-day gate is a conservative repository-level CI guardrail, not a zero-cost guarantee. Other Actions workflows remain governed by their own triggers, the repository owner's billing settings, GitHub's usage limits and provider terms. Review the [Actions limits](https://docs.github.com/en/actions/reference/limits) and [Actions billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions) pages for the applicable account and plan.

The active workflow remains a control-plane credential check only. It must not start agent/gt-agent.mjs, cloudflared, reverse relays, Xray user-traffic sessions, or any persistent proxy process. The preserved legacy 5-minute / 35-minute workflow block is comment-only archival material and has no execution effect.
