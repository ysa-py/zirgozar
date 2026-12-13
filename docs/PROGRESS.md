# GitHub Tunnel Proxy implementation progress

Review date: 2026-12-13  
PR: [#10 — Add experimental GitHub tunnel runner foundation](https://github.com/ysa-py/zirgozar/pull/10)  
Working branch at review start: `feat/github-tunnel-proxy-runner-foundation-20261212`

## Current gate

**Phase 1: targeted input/PR inventory — completed for the supplied archive and PR-related paths.**  
**Policy gate: persistent GitHub-hosted tunnel runtime — blocked and removed.**  
**Overall feature acceptance: NOT COMPLETE.**

## Completed in this review

- Read the current PR metadata, changed-file inventory, latest branch head and relevant runner/test/documentation files.
- Inspected all seven actual source files in the supplied `vip-cloud-tunnel-main.zip`; computed SHA-256 for each. The archive has no embedded checksum/manifest file.
- Inspected representative frames from both supplied recordings. The authorization screen shows broad requested scopes; the recording is not proof of a live end-to-end OpenWrt data path.
- Rechecked the current GitHub Actions Additional Product Terms, billing/usage tables, account limits, and Cloudflare Quick Tunnel documentation.
- Verified that the previous `ZERO_BILLING_ENFORCED` string was only an owner attestation, not an automated quota meter.
- Removed the long-lived GitHub-hosted session workflow and added a test that prevents its reintroduction in the public repository's workflow directories.
- Updated the Cloudflare binary pin to the official 2026.12.0 linux-amd64 release asset and its published SHA-256 digest.
- Added policy, dependency, bug-ledger, manual-step, and progress documents.

## CI evidence observed before this review's new commit

At PR head `a8c9051bdf29e48fc55e05fd3655d3f31539fde8`, the latest observed PR workflows had completed successfully:
- runner syntax and unit/regression tests;
- repository test job;
- source-security scan;
- Xray live smoke test;
- CodeQL jobs;
- parser fuzzing;
- coverage;
- all 29 package architecture build jobs.

These results apply to the prior head only. The new policy test and pin update require their own post-commit CI result. The Xray smoke test does not prove a real GitHub runner session, router data path, or composite Tor/Psiphon/Aether route.

## Deliberately not claimed

- No full line-by-line audit of every tracked Zirgozar file has been completed in this pass.
- No OAuth application, account, private Tunnel repository, secret, or workflow run was created.
- No GitHub-hosted tunnel session was dispatched.
- No router-side Device Flow, private-repository provisioning, sealed-payload opener, renewal client, node adapter, LuCI/RPC/ACL, UCI/procd integration, or offline recovery plane has been implemented by this PR.
- No hardware measurements or Iranian ISP measurements were performed.
- No 24/7 service, zero downtime, free usage guarantee, nationwide reachability, anonymity, or error-free runtime is claimed.

## Continued review — runner review findings

Addressed six concrete PR review findings on the current feature branch:
- Re-advertise a tunnel that recovers after its initial outside-in health probe.
- Retry unannotated GitHub API 403 secondary-rate-limit responses on both publication GET and PUT with a bounded delay of at least one minute.
- Clean up generation-tagged provider handles even when an exit start fails after cancellation.
- Make stale exit-provider teardown generation-aware.
- Place CAP_NET_RAW only on a dedicated exit-Xray copy, not the main network-facing Xray binary.
- Force OpenVPN daemon verbosity to level 3 to reduce unbounded packet-level log growth.
- Add a checked-out-tree Gitleaks scan alongside history scanning to catch merge-resolution-only secret content.
- Added regression guards in test/policy.test.mjs for these source and workflow changes.
- Latest observed runner, build, coverage, CodeQL, and parser-fuzz workflows for head 5558b33ebada61645de5ea7ea999939741dc5872 were queued, not completed. No passing CI claim is made for this head.

## Next gate

Do not resume feature implementation on GitHub-hosted Actions as a long-lived user-traffic proxy. Any future execution design must first be reviewed against the applicable host/provider terms, cost, data handling, and real network dependencies. The PR should remain Draft while the open items in `docs/BUG_LEDGER.md` remain unresolved.

- Investigated a Node 20 deprecation warning in the retained Actions workflow and upgraded both Actions to reviewed Node 24-compatible commits; the policy test now checks the exact reviewed SHAs.


## Continued review — 2026-12-13

- Re-opened the live PR #10 metadata and source diff; confirmed it remains open, unmerged, and should stay Draft. The latest reviewed head before this continuation was `0dba4c409c04699a65191173fd3d2e257a33ac57`.
- Investigated GT-106: the main Xray config had `domainStrategy: 'AsIs'`, leaving hostname-to-private/metadata IP handling insufficiently specified. Changed it to `IPIfNonMatch` so unmatched hostnames are resolved before IP rules, and added a config-level regression assertion that the private/metadata block is present.
- Updated `docs/BUG_LEDGER.md` to record the mitigation without claiming it is fully validated. A test using the exact pinned Xray binary and controlled hostnames resolving to private/metadata IPs is still required.
- New commits: `1eaa48f22233ea780978684c217393644a449032` (Xray routing mitigation), `8143d899e7cb15b4824ed151a274d014958d253b` (regression assertion), `78dd4285444f1e1665eff464e433737444d75ff` (bug ledger status).
- Queried GitHub Actions for the latest commit; no workflow runs were returned yet. No post-change CI pass is claimed.
