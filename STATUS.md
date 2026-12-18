# Status — Zirgozar PR #23 engineering follow-up

Updated: 2026-12-19 UTC  
Repository: ysa-py/zirgozar  
Development branch: fix/zirgozar-pr22-production-completion

## Live repository state

- PR #21: open and unmerged; head 28ef3343c1b00d970782229181a1633b6d1ef92d.
- PR #22: open and unmerged; head 287f6abeffbc3828ce2617a9e65dbac4dac91d28.
- PR #23: open and unmerged; canonical development branch is fix/zirgozar-pr22-production-completion.
- Current source-code snapshot for this status: e33433d6d63af7de86143c8ca5ee48aaea8797bd. Subsequent commits update evidence/documentation only.
- Live ancestry at that code snapshot: PR #23 was 68 commits ahead of PR #22, zero behind; PR #22 HEAD (287f6abeffbc3828ce2617a9e65dbac4dac91d28) is the merge base.
- PR #21 remains a divergent history: PR #23 was 74 commits ahead and 30 behind PR #21; merge base is master (dbe4b51b052d44e7571cf0cecf862f0f5d6af60a). Source-level parity is tracked in docs/PR21-PR23-FEATURE-PARITY.md.
- PR #21, #22 and #23 remain open/unmerged. No master update, PR merge/closure, branch deletion or force-push was performed.
- Master was not modified. No PR was merged or closed. No branch was deleted or force-pushed.

## Current implementation status

| Area | Status | Summary |
|---|---|---|
| PR #22 ancestry | PRESERVED | Live compare showed PR #23 includes all six PR #22 commits. |
| PR #21 feature parity | PARTIAL | Token migration, UCI compatibility, multi-path health/scoring/hysteresis/recovery, connectivity and a constrained zgz-gt-provision CLI shim are implemented; remote revocation remains missing and old Actions-secret sync is intentionally retired. |
| GitHub App control plane | IMPLEMENTED / MOCK_GITHUB_VERIFIED | Device Flow, account-ID checks, durable per-account jobs and repository/workflow verification exist; real owner consent/API verification is BLOCKED. |
| Legacy App token-pair migration | IMPLEMENTED / regression tests added | Only explicit github_app_device_flow pairs migrate; source pair is retained and client ID is preserved. |
| Legacy OAuth App pair | INTENTIONALLY_RETIRED | Not converted to PAT/App; requires owner reauthorization. |
| Legacy multi-path config | IMPLEMENTED / CI PENDING | Old github_paths_json is parsed by the restored path manager; direct/proxy/VPN/interface paths, per-path probes, scores, cooldown, hysteresis, recovery and safe-read failover are integrated. |
| UCI provisioning compatibility | IMPLEMENTED / regression test added | Prior repo/branch/visibility/auto-provision/client-ID/state-dir options are bridged into the current worker; new options take precedence. |
| Rust Brain | IMPLEMENTED / UNIT_TESTED | Prior evidence: 169 tests across supported CI Rust toolchains and successful optional Rust CI matrix. |
| GitHub-hosted persistent user-traffic tunnel | INTENTIONALLY_RETIRED | Actions remain limited to repository CI/build/test/deploy/publish. |
| Router-side tunnel data plane | MISSING / NOT_PRODUCTION_READY | No complete authenticated session-fetch client, permitted endpoint adapter, traffic forwarding, DNS/firewall or end-to-end route verification exists. |
| Legacy CLI compatibility | IMPLEMENTED / CI PENDING | Same prebuilt executable installed as zgz-gt-provision; constrained Device Flow, poll, PAT import, App refresh, connectivity and version aliases. Regression tests added; latest Go CI still queued. |
| OpenWrt package builds | CI_VERIFIED on prior code commit | Prior workflow built 27 architecture jobs; final follow-up CI must be checked separately. |
| QEMU system boot / package install lifecycle | NOT_TESTED | Historical QEMU user-mode checks are not a system boot or install/upgrade acceptance test. |
| Physical router / WAN | NOT_TESTED | No router session or real network measurements were available. |

## Follow-up code commits

See docs/RELEASE-EVIDENCE.md for the full commit table. The code changes include legacy App pair migration, safe legacy OAuth refusal, single-path fail-closed protection for old multipath settings, local status/disconnect availability during migration, and old UCI option forwarding to LuCI/procd workers.

## Current CI

The follow-up commits triggered new push and pull-request workflows. Queued or in-progress jobs are not passed. The final head's check results must be re-read from GitHub Actions before release; see docs/RELEASE-EVIDENCE.md and TEST-REPORT.md.

## Release decision

NOT_PRODUCTION_READY.

The missing router-side data plane and remaining PR #21 gaps (remote App revocation and some legacy CLI/secret behavior) are implementation gaps, not external test-only blockers. Live GitHub consent, OpenWrt system-QEMU, package lifecycle, physical router and real-network checks are also outstanding.

See docs/PRODUCTION-ACCEPTANCE.md for the exact acceptance matrix.


## Compatibility code and CI snapshot — 2026-12-19

Source implementation snapshot: e33433d6d63af7de86143c8ca5ee48aaea8797bd. This includes the argv[0]-selected zgz-gt-provision compatibility shim, per-job persistence of legacy settings and Device Flow client ID, default-branch preservation, account-scoped App refresh and terminal cleanup of device-flow material. Regression tests were added in tools/gtcrypto/legacy_cli_test.go.

Latest source commit CI at the time of this note: Go helper gates run 50404754603, GitHub Tunnel runner tests run 50404754523, Build and release packages run 50404754652. All three were still queued; classification is BLOCKED/NOT_YET_RUN, not CI_VERIFIED. Earlier CI success at HEAD 1526297479dc5e2e9b287f9b4a6ecabbb3087f6a does not verify these later changes.

GitHub App owner consent, real repository provisioning, actual permitted endpoint, tunnel forwarding, QEMU system/package lifecycle, and physical router remain BLOCKED or NOT_TESTED. The router-side production data plane remains MISSING; release decision remains NOT_PRODUCTION_READY.
