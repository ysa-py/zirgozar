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

The runner command contract carries a random 32-byte `commandKey` only inside the X25519-sealed session result and requires HMAC-SHA256 over method, path, request ID, expiry, and body digest. There is no plaintext bearer fallback. The runner also persists accepted request IDs before side effects in a bounded private journal, so retries cannot repeat a command after a process restart if the journal survives. A standalone OpenWrt Go helper now has X25519 keygen/v2 envelope-open support, and a Ucode helper can sign commands; these primitives are not integrated into a router network/session client, durable client replay store, or scheduler. Therefore the protocol is not deployable or end-to-end verified. The runner's VLESS inbound remains configured with `decryption: 'none'`; an intermediary terminating outer HTTPS can still observe command bodies and status responses. Do not send sensitive command content over an untrusted relay.

Consequences: a malicious or compromised relay may capture the bearer token and attempt to invoke the currently exposed exit start/stop commands until the session ends. The short expiry and request replay guard reduce replay duration and duplicate execution, but do not protect a bearer token that was stolen before its first use.

Do not treat public relays as trusted. Before any deployment, replace the bearer token on the wire with an end-to-end request authenticator (for example, HMAC over method, path, request ID, expiry and body digest using a session key only available inside the sealed envelope), and implement the matching router-side client. Reject stale timestamps, duplicate IDs and invalid MACs; do not retain a bearer compatibility fallback. Add a relay-observation/replay test. This protocol change is deliberately not made in the runner alone because the corresponding router client is absent from this repository and an unpaired change would break compatibility without completing the security property.

## 6. OAuth consent seen in the supplied screen recording

A supplied video frame of the MLMVPN authorization flow displayed requests for public/private repository access, full personal user-data access, and permission to update GitHub Action workflow files. This is much broader than should be requested without a complete operation-by-operation justification. No OAuth application has been created or authorized by this change. A future Device Flow must use a supported application type and the narrowest permissions that actually support each operation; it must not copy the broad consent screen as-is.

No Device Flow or account provisioning code exists in this PR today.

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
