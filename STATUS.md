# Status — Zirgozar PR #23 engineering follow-up

Updated: 2026-12-19 UTC  
Repository: ysa-py/zirgozar  
Development branch: fix/zirgozar-pr22-production-completion

## Live repository state

- PR #21: open and unmerged; head 28ef3343c1b00d970782229181a1633b6d1ef92d.
- PR #22: open and unmerged; head 287f6abeffbc3828ce2617a9e65dbac4dac91d28.
- PR #23: open and unmerged; canonical development branch is fix/zirgozar-pr22-production-completion.
- Latest source implementation snapshot: d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7. Latest evidence/documentation snapshot before this status refresh: 81b25308e14edf5682692ba89df22d5ccb5a357e.
- Live ancestry at evidence snapshot 81b25308e14edf5682692ba89df22d5ccb5a357e: PR #23 was 92 commits ahead of PR #22, zero behind; PR #22 HEAD (287f6abeffbc3828ce2617a9e65dbac4dac91d28) is the merge base.
- PR #21 remains a divergent history: PR #23 was 98 commits ahead and 30 behind PR #21; merge base is master (dbe4b51b052d44e7571cf0cecf862f0f5d6af60a). Source-level parity is tracked in docs/PR21-PR23-FEATURE-PARITY.md.
- PR #21, #22 and #23 remain open/unmerged. No master update, PR merge/closure, branch deletion or force-push was performed.
- Master was not modified. No PR was merged or closed. No branch was deleted or force-pushed.

## Current implementation status

| Area | Status | Summary |
|---|---|---|
| PR #22 ancestry | PRESERVED | Live compare at evidence snapshot 81b25308 showed 92 commits ahead and zero behind; PR #22 HEAD is the merge base. |
| PR #21 feature parity | PARTIAL | Token-pair and pending Device Flow migration, UCI compatibility, multi-path health/scoring/hysteresis/recovery, connectivity and a constrained zgz-gt-provision CLI shim are implemented; remote revocation remains missing and old Actions-secret sync is intentionally retired. |
| GitHub App control plane | IMPLEMENTED / MOCK_GITHUB_VERIFIED | Device Flow, account-ID checks, durable per-account jobs and repository/workflow verification exist; real owner consent/API verification is BLOCKED. |
| Legacy App token-pair migration | IMPLEMENTED / regression tests added | Only explicit github_app_device_flow pairs migrate; source pair is retained and client ID is preserved. |
| Legacy OAuth App pair | INTENTIONALLY_RETIRED | Not converted to PAT/App; requires owner reauthorization. |
| Legacy multi-path config | IMPLEMENTED / CI PENDING | Old github_paths_json is parsed by the restored path manager; direct/proxy/VPN/interface paths, per-path probes, scores, cooldown, hysteresis, recovery and safe-read failover are integrated. |
| UCI provisioning compatibility | IMPLEMENTED / regression test added | Prior repo/branch/visibility/auto-provision/client-ID/state-dir options are bridged into the current worker; new options take precedence. |
| Rust Brain | IMPLEMENTED / UNIT_TESTED | Prior evidence: 169 tests across supported CI Rust toolchains and successful optional Rust CI matrix. |
| GitHub-hosted persistent user-traffic tunnel | INTENTIONALLY_RETIRED | Actions remain limited to repository CI/build/test/deploy/publish. |
| Router-side tunnel data plane | MISSING / NOT_PRODUCTION_READY | No complete authenticated session-fetch client, permitted endpoint adapter, traffic forwarding, DNS/firewall or end-to-end route verification exists. |
| Legacy CLI compatibility | IMPLEMENTED / CI PENDING | Same prebuilt executable installed as zgz-gt-provision; constrained Device Flow, in-progress GitHub App Device Flow migration, poll, PAT import, App refresh, connectivity and version aliases. Durable jobs retain auto-provision policy. Regression tests added; latest CI still queued. |
| OpenWrt package builds | CI_VERIFIED on prior code commit | Prior workflow built 27 architecture jobs; final follow-up CI must be checked separately. |
| QEMU system boot / package install lifecycle | NOT_TESTED | Historical QEMU user-mode checks are not a system boot or install/upgrade acceptance test. |
| Physical router / WAN | NOT_TESTED | No router session or real network measurements were available. |

## Follow-up code commits

See docs/RELEASE-EVIDENCE.md for the full commit table. The code changes include PR #21 multi-path transport restoration, legacy App pair and pending Device Flow migration, safe legacy OAuth refusal, constrained CLI aliasing, durable per-job configuration, local App refresh, credential cleanup and old UCI option forwarding to LuCI/procd workers.

## Current CI

The follow-up commits triggered new push and pull-request workflows. Queued or in-progress jobs are not passed. The final head's check results must be re-read from GitHub Actions before release; see docs/RELEASE-EVIDENCE.md and TEST-REPORT.md.

## Release decision

NOT_PRODUCTION_READY.

The missing router-side data plane and remaining PR #21 gaps (remote App revocation and some legacy CLI/secret behavior) are implementation gaps, not external test-only blockers. Live GitHub consent, OpenWrt system-QEMU, package lifecycle, physical router and real-network checks are also outstanding.

See docs/PRODUCTION-ACCEPTANCE.md for the exact acceptance matrix.


## Compatibility code and CI snapshot — 2026-12-19

Source implementation snapshot: d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7. This includes the argv[0]-selected zgz-gt-provision compatibility shim, migration of valid pending PR #21 GitHub App Device Flow state into the current durable queue, per-job persistence of repository/token directory/branch/visibility/rotation/auto-provision/client ID, default-branch preservation, account-scoped App refresh and terminal cleanup. Regression tests were added in tools/gtcrypto/legacy_cli_test.go.

Latest evidence snapshot 81b25308 CI: Go helper gates run 50405859571; GitHub Tunnel runner tests run 50405859416; Build and release packages PR run 50405859595 and push run 50405851117; test coverage 50405859531; optional Rust Brain gates 50405859534; parser fuzz 50405859404; CodeQL 50405859641. All were queued; classification is BLOCKED/NOT_YET_RUN, not CI_VERIFIED. Earlier CI success at HEAD 1526297479dc5e2e9b287f9b4a6ecabbb3087f6a does not verify these later changes.

GitHub App owner consent, real repository provisioning, actual permitted endpoint, tunnel forwarding, QEMU system/package lifecycle, and physical router remain BLOCKED or NOT_TESTED. The router-side production data plane remains MISSING; release decision remains NOT_PRODUCTION_READY.


The pending Device Flow migration accepts only an unexpired, mode-restricted version-1 state explicitly marked `github_app_device_flow` with canonical GitHub endpoints and matching public status. It verifies the new durable job before removing the old private device-code file. Unsupported OAuth App/custom/expired source state is retained unchanged. Per-job `AutoProvisionConfigured` / `AutoProvision` fields prevent later UCI changes from changing the behavior of already queued operations.
