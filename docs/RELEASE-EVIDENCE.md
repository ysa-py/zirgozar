# Release evidence ledger

Date: 2026-12-19 UTC  
Repository: ysa-py/zirgozar  
Development branch: fix/zirgozar-pr22-production-completion

## Repository and PR evidence

| Item | Observed value | Classification |
|---|---|---|
| Master | dbe4b51b052d44e7571cf0cecf862f0f5d6af60a | SOURCE_REVIEWED |
| PR #21 | Open, unmerged; head 28ef3343c1b00d970782229181a1633b6d1ef92d | SOURCE_REVIEWED |
| PR #22 | Open, unmerged; head 287f6abeffbc3828ce2617a9e65dbac4dac91d28 | SOURCE_REVIEWED |
| PR #23 initial head | 9fff9e78840d03a5f26ece9242b038abd487ae65 | SOURCE_REVIEWED |
| PR #22 → PR #23 ancestry | PR #23 was ahead 6, behind 0; PR #22 head was merge base | SOURCE_REVIEWED |
| PR #21 → PR #23 ancestry | Separate history, merge base master | SOURCE_REVIEWED |
| Latest follow-up HEAD | 224cad414be07c5ff13eda868f3e3b263e4810b9 at initial evidence capture; verify live before release | IMPLEMENTED |
| Merge/close/delete/force-push | None performed | VERIFIED |

## Follow-up commits

| Commit | Message | Main purpose |
|---|---|---|
| f7f86f4e9fed7dd4fd5bb22c4c4243bdce91cef0 | fix: retain client identity for legacy App credential migration | Store each GitHub App's public client ID with account state. |
| 8cd8723d2e0862d474460b432d1aae229a2d8be2 | fix: safely migrate legacy GitHub App token pairs | Migrate only explicitly marked App Device Flow pairs; preserve source and refuse legacy OAuth conversion. |
| 19a551c67c2cb9ac101cc1ada8cb5b7cad8c1e98 | fix: reject silently ignored legacy multi-path network policy | Reject stale GT_PATHS_JSON in the single-path client. |
| 5f4a674e1e0704ade6f422aac89e679d3e586227 | fix: keep local GitHub status available during path migration | Keep local status/disconnect usable when old path config blocks network operations. |
| a513bcc2e0a05458855c38e260aad00ab91fbcec | test: enforce fail-closed legacy path migration | Add test for old path-policy rejection. |
| d01e563900114bf2353aa6186c37c9e8dbf37e7b | test: cover PR21 credential migration and preservation | Test imported GitHub App pair and legacy OAuth App refusal. |
| c58b9349bd1ee4455c7f35a2d948f636c7dfbca5 | fix: map legacy provisioning UCI settings into GitHub worker | Carry forward prior UCI values into current Go worker. |
| 8550084a5c7c51b5a8888653f69ff723810ed37f | fix: preserve provisioning settings in procd worker environment | Apply the same compatibility bridge to the persistent worker. |
| c14eda380aa46414c72170ec1be5f0fd0763a69f | feat: expose explicit GitHub provisioning branch setting | Add current branch setting. |
| 224cad414be07c5ff13eda868f3e3b263e4810b9 | test: assert provisioning UCI compatibility wiring | Add regression for legacy UCI bridge. |

## Files changed by this follow-up

- tools/gtcrypto/store.go
- tools/gtcrypto/provision.go
- tools/gtcrypto/github.go
- tools/gtcrypto/cli.go
- tools/gtcrypto/github_test.go
- tools/gtcrypto/provision_test.go
- package/zirgozar/files/luci.zirgozar
- contrib/github-tunnel-proxy/rotate/zirgozar-gt-provision.init
- contrib/github-tunnel-proxy/rotate/zirgozar_gt_rotate.config
- contrib/github-tunnel-proxy/test/rotate.test.mjs
- docs/PR21-PR23-FEATURE-PARITY.md
- docs/PRODUCTION-ACCEPTANCE.md
- docs/RELEASE-EVIDENCE.md
- docs/fa/github-tunnel-provision.md
- plus existing status, migration, audit, threat-model, policy, feature-compatibility and setup documents updated to describe these findings.

## Prior successful automated evidence (not a substitute for this follow-up's CI)

The pre-follow-up commit de54b8d had:
- Rust fmt/clippy/tests successful on the supported CI toolchains; 169 Rust tests.
- Go tests including race detection successful on that code state.
- Node runner suite 122/122.
- Shell LKG and Brain recovery tests successful.
- GitHub Actions Optional Rust Brain gates run 50377692210: 3/3 jobs successful.
- Build and release package run 50377692373: 34 jobs passed; 39/39 checks passed; 27 architecture package jobs.
These runs pre-date the migration and UCI bridge commits above.

## New follow-up CI runs

CI was triggered for the follow-up commits. Record current run IDs and conclusions from GitHub Actions before release; queued/in-progress is not PASS. See the latest PR #23 check list and branch workflow runs. The new Go/Node tests must pass at the final HEAD.

## Verification not completed

| Verification | Status |
|---|---|
| GitHub App owner consent and live API provisioning | BLOCKED |
| Real repository contents/Secrets/Variables write | BLOCKED |
| Live workflow dispatch and request-ID run correlation | BLOCKED |
| Router session acquisition | NOT_TESTED / MISSING |
| Actual TCP/UDP/DNS forwarding through a permitted endpoint | NOT_TESTED / MISSING |
| End-to-end traffic route/leak testing | NOT_TESTED |
| OpenWrt system-QEMU boot and package lifecycle | NOT_TESTED |
| Physical IPQ4019/Gale router | NOT_TESTED |
| Real WAN/provider measurements | NOT_TESTED |

## Release decision

NOT_PRODUCTION_READY

The branch preserves PR #22 ancestry and adds safe migration behavior, but it does not restore all PR #21 path-manager features and it does not contain a complete supported router-side tunnel data plane. Neither successful mock tests nor historical package CI can close these blockers.
