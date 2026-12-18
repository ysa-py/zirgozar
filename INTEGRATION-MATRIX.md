# Integration Matrix — PR #21 / PR #22 / master

Evidence: `SOURCE_REVIEWED` + local tests. Starting state (2026-12-18 UTC, live GitHub API):
`master=dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`,
PR #21 open head `28ef3343c1b00d970782229181a1633b6d1ef92d`,
PR #22 open head `287f6abeffbc3828ce2617a9e65dbac4dac91d28`.
Follow-up branch `fix/zirgozar-pr22-production-completion` is based on PR #22 (stacked on `arena/49ca3e6a-zirgozar`).

| file | master behavior | PR21 behavior | PR22 behavior | selected implementation | reason | test required | status |
|---|---|---|---|---|---|---|---|
| `zgz-brain/` | absent | complete modular Rust Brain (classifier, context, bandit, regime, probes, tuner, safety, LKG, explain, simulator, daemon) | minimal `tools/zgz-brain` statistics/doctor/LKG helper | PR21 tree at `zgz-brain/` + PR22 compatibility adapter in `src/compat.rs` and legacy CLI flags in `main.rs` | directive requires complete modular Brain; keep shell LKG/doctor interfaces working | Rust fmt/clippy/tests, LKG shell integration | IMPLEMENTED, UNIT_TESTED |
| `tools/zgz-brain/` | absent | absent | minimal binary crate | deleted; replaced by `zgz-brain/` | remove duplicate Brain implementation | package/manifest checks, Rust tests | IMPLEMENTED |
| `package/zgz-brain/` | absent | optional package expects `zgz-brain` | current package | kept, build paths in `build/build-brain.sh` updated | preserve PR22 packaging + CI/release integration | package checks; no zig locally | SOURCE_REVIEWED |
| `tools/gtcrypto/` | absent | stronger default-branch workflow deployment/content-hash verification/user-workflow marker/visibility/refresh safety | canonical Go provisioning engine with Device Flow, queue, locks, request IDs, 409 retry, secret preservation | PR22 engine kept canonical; PR21 workflow default-branch deployment, exact content verification, `workflow_owned_by_user`, all-job verification, job-persisted visibility, interrupted-refresh journal ported | one provisioning implementation, strongest combined safety | `go test -race`, new regression tests | IMPLEMENTED, UNIT_TESTED, MOCK_GITHUB_VERIFIED |
| `package/zirgozar/files/luci.zirgozar` | LuCI backend existing methods | brain RPC methods; older base | PR22 GitHub App RPC + `gt_capture` + doctor bridge | PR22 backend + Brain RPC/action methods and ACL; `gt_capture` rewritten to one-deadline sleep, 20ms grace polling, no fixed 1s wait | preserve both; fix capture timing defect | Node backend tests, capture repeat, i18n | IMPLEMENTED, UNIT_TESTED |
| `package/zirgozar/files/zgz-lkg`, `zgz-doctor`, `zgz-probe`, `zgz-common.sh` | existing shell logic | Brain integration expected top-level `brain_enabled` | shell LKG/doctor/probe with overlapping Brain wrappers | `zgz_brain_enabled()` accepts top-level or `brain.enabled`; shell wrappers retained and delegated to full Brain when present | backward compatible UCI and shell paths | `test/test-lkg.sh`, recovery init test | IMPLEMENTED, UNIT_TESTED |
| `package/zirgozar/files/zirgozar.config` | existing UCI | brain config in another shape | minimal brain config | one `config brain 'brain'` section with safe defaults; no existing option removed | single source of truth | package tests, UCI checks | IMPLEMENTED |
| `zirgozar-brain*.init`, `test/test-brain-recover-init.sh` | absent | Brain service/recovery scripts + tests | shell init/service recovery | PR21 init scripts and recovery test imported; Makefile and standalone staging install/enable them | preserve Brain service lifecycle and boot recovery | recovery test; shell parse | IMPLEMENTED, UNIT_TESTED |
| LuCI views/nav/ui/i18n/ACL/menu | GitHub page and existing views | adaptive Brain page + navigation | GitHub page, translations | Brain view, navigation entry, menu/ACL (`brain` read, `brain_action` write, `doctor` retained), FA/RU/ZH keys | keep one UI, preserve ACL names and all languages | `test-i18n.js`, UI/package checks | IMPLEMENTED, UNIT_TESTED |
| `.github/workflows/gt-rotate-dispatch.yml` | workflow | marker hardening | control-plane workflow | kept PR22 workflow; added `managed-by: zirgozar-github-tunnel` marker verified by Go provisioning | prevents user-owned workflow overwrite | gtcrypto tests, actionlint | IMPLEMENTED, UNIT_TESTED |
| `.github/workflows/rust-brain.yml`, `release.yml`, `build/build-brain.sh` | absent Brain paths | `zgz-brain/` paths | `tools/zgz-brain/` paths | switched to `zgz-brain/`; release/package paths retained | match canonical crate location | source review, workflow lint | IMPLEMENTED |
| `contrib/github-tunnel-proxy/agent`, `rotate/`, `test/` | existing runner/policy | older runner | operational hardening, worker lifecycle, tests | kept PR22 runner and tests unchanged except verified workflow marker | PR22 is newer and explicitly policy-gated | full Node suite 122/122 | IMPLEMENTED |
| docs/audits | existing historical docs | Brain docs | audit ledger/docs | consolidated v2 docs added and existing ledger annotated | evidence must reflect unified state | source review | IMPLEMENTED |

## Rejected / deferred
- `REJECT_DUPLICATE`: `tools/zgz-brain` (replaced by complete `zgz-brain`).
- `REJECT_DUPLICATE`: importing PR21's separate provisioning CLI/tooling stack; ported its safety semantics into canonical `tools/gtcrypto` instead.
- `DEFER_WITH_REASON`: real GitHub consent/provisioning, QEMU/system packages, physical router, and a local tunnel data path — see `TEST-REPORT.md`; the repository explicitly states no supported router data-path client exists in this bundle.


## PR #21 provisioning parity addendum (2026-12-19)

| PR #21 item | Current implementation | Classification | Proof / required follow-up |
|---|---|---|---|
| Device Flow token-pair persistence | Explicit GitHub App token pair import into Account store; source pair retained | REIMPLEMENTED | New Go regression tests; still requires live authorization. |
| legacy_oauth_app | No silent provider conversion; new authorization required | INTENTIONALLY_RETIRED | Regression test. |
| github_paths_json | Parsed by the restored Go path manager; up to eight explicit direct/proxy/VPN/interface paths | REIMPLEMENTED | Probe, health, scoring, cooldown, hysteresis and recovery ported; latest Go CI still pending. |
| Direct/proxy/VPN/interface path selection | Per-path transport, Linux interface binding, independent probe/state and scoring | IMPLEMENTED / CI PENDING | Regression tests added; real OpenWrt interface binding and network failover remain NOT_TESTED. |
| Legacy UCI provisioning settings | Mapped into current backend and procd worker | REIMPLEMENTED | Node static wiring regression was added; CI result pending at time of update. |
| Old zgz-gt-provision CLI | Packaged argv[0]-selected alias to current zgz-gt-crypto binary; durable account-scoped worker | REIMPLEMENTED (constrained) | Device-start, device-poll, refresh, provision, connectivity and version; tests added, latest Go CI queued. Unsafe overrides, OAuth App conversion and Actions-secret refresh are rejected. |
| Remote OAuth/App revoke | Local state disconnect only | MISSING | Owner-managed GitHub authorized application revocation remains manual. |
| Router data plane | No complete authenticated session-fetch/forwarding client | MISSING | Separate policy-permitted endpoint and end-to-end router client are required. |

The full classification is in docs/PR21-PR23-FEATURE-PARITY.md. This table supersedes any broad claim in older matrix rows that PR #21 provisioning has full feature parity.


## Compatibility and release evidence refresh — 2026-12-19

The constrained legacy executable alias and account-scoped local refresh have been implemented in source and packaged through `package/zirgozar/Makefile`. The worker persists per-job configuration, and tests cover safe PAT import, source preservation, token overwrite refusal and rejected legacy secret synchronization. `REMOTE_APP_REVOKE` remains MISSING; the old Actions-secret refresh contract is INTENTIONALLY_RETIRED. The actual router-side tunnel data plane remains MISSING.

Current evidence snapshot: `81b25308e14edf5682692ba89df22d5ccb5a357e`. Relevant CI runs were queued, not passed: Go `50405859571`, runner `50405859416`, package PR `50405859595` and push `50405851117`, Rust `50405859534`, fuzz `50405859404`, coverage `50405859531`, CodeQL `50405859641`. See `docs/RELEASE-EVIDENCE.md` for exact ancestry and test classification.


Pending legacy GitHub App Device Flow state migration is now source-implemented and covered by tests. It imports only a matching unexpired `github_app_device_flow` secret/public state pair using canonical GitHub endpoints; a new durable job must be read back successfully before the old private device-code file is removed. Legacy OAuth App, custom endpoints/workflows and expired states are rejected without deleting source. Per-job auto-provision intent is persisted.
