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
| PR #23 initial historical head | 9fff9e78840d03a5f26ece9242b038abd487ae65 | HISTORICAL_ONLY |
| PR #22 → PR #23 ancestry | Live at evidence snapshot 81b25308: 92 ahead, 0 behind; PR #22 HEAD is merge base | SOURCE_REVIEWED |
| PR #21 → PR #23 ancestry | Live at evidence snapshot 81b25308: 98 ahead, 30 behind; merge base master | SOURCE_REVIEWED |
| Latest source implementation snapshot | d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7 | IMPLEMENTED; latest CI queued |
| Latest branch/evidence HEAD at this update | 81b25308e14edf5682692ba89df22d5ccb5a357e | SOURCE_REVIEWED; CI jobs queued |
| Latest evidence-doc revision before this update | 81b25308e14edf5682692ba89df22d5ccb5a357e | DOCUMENTED |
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


## Multi-path transport restoration commits

| Commit | Message | Main purpose |
|---|---|---|
| dd2874f6151c87b41b7009e4884123ea87e76fba | feat: restore secure multi-path GitHub transport and diagnostics | Port PR #21 path manager into gtcrypto, bind it to GitHub API/OAuth clients, add connectivity CLI and bounded safe-read failover. |
| bf1c88447046a981c8b3daa7686f00918d288652 | fix: secure multipath proxy validation and path-selection fallback | Restrict proxy trust, sanitize proxy credentials, and bound local path-selection fallback. |
| 76ef651c9699c620f8fd216839f136c1fb7d1f06 | test: import errors for proxy redaction regression | Fix missing test import for proxy diagnostic regression. |
| 188ac83a5532e448c6def74ea4ba7870f6dd2fca | fix: tighten multipath client integration and normalize Go tests | Add path-count guard, keep API/OAuth path selection shared and normalize Go imports. |
| 984fb674d577516e3945154a129dc6ccd19861b4 | fix: restore proxy redaction helper declaration | Fix syntax error found by the Go CI parser. |

### Multi-path safety contract

- Up to eight explicitly configured direct/proxy/VPN/interface paths.
- Each path has its own probe status, score, failure count, cooldown and recovery.
- Proxy URLs are HTTPS unless the proxy is loopback; plain HTTP only for loopback.
- Interface/VPN paths bind using Linux SO_BINDTODEVICE and fail closed where unsupported.
- GitHub GET/HEAD requests may perform a bounded retry across available paths.
- API writes and OAuth/refresh POSTs are not automatically replayed after ambiguous network failures.
- Credentials in proxy URL user-info are masked in status and sanitized diagnostics.

## CI history for follow-up commits

- The first migration-test run failed the Go formatting gate; the new tests were formatted in bad3878a779cf03b139d8a65ac48530c2c57cca7.
- The next Go run found a missing os import for the interim fail-closed policy; fixed in 7abd7f3b24e5b9b0f2ab589ac430d77e831959bf.
- The first multipath port CI run failed parsing connectivity.go because the safeProxy function declaration was omitted during code insertion. Fixed in 984fb674d577516e3945154a129dc6ccd19861b4.
- At evidence capture for 984fb674d577516e3945154a129dc6ccd19861b4, its Go, CodeQL, Rust, runner, fuzzing, coverage and package workflows were created but queued. These are not PASS until the exact final commit has completed checks.
- Earlier, on commit bf1c88447046a981c8b3daa7686f00918d288652, CodeQL, Optional Rust gates, runner tests and parser fuzzing completed successfully; Go helper gates failed on the later-diagnosed source parse defect. This does not substitute for validation of 984fb674....

## Updated remaining limitations

PR #21's multi-path manager has been ported into the current GitHub client. A constrained `zgz-gt-provision` executable alias has also been restored over the same hardened `zgz-gt-crypto` binary. Remote GitHub App grant revocation remains incomplete; the old Actions-secret refresh contract is intentionally retired. The complete router-side session fetcher, replay-safe command protocol integration, policy-permitted endpoint adapter and actual TCP/UDP/DNS forwarding remain missing.


## Final Go formatting correction

Commit 89a5483ffde6c38991583c1dc622ab330471b85d applies the formatting corrections reported by the Go helper gate on the multipath port: field alignment in pathManager/managedPath, the new test struct literal, blank-line formatting, and the OAuth multi-path test literal. No assertions were removed or weakened.

At the time of this evidence update, for exact HEAD 89a5483ffde6c38991583c1dc622ab330471b85d:
- Go helper gates run 50399240430: queued.
- CodeQL run 50399240457: queued.
- Optional Rust brain gates run 50399240312: queued.
- Build and release packages run 50399240371: queued.
- GitHub Tunnel runner tests run 50399240353: queued.
- Parser fuzzing run 50399240344: in_progress.
- Test coverage run 50399240323: in_progress.

Queued or in-progress does not meet the CI_VERIFIED classification. Earlier successful runner tests on documentation-only follow-up commit d765584ecb18abd363608a333cb37a45c1332da4 do not replace Go validation of the latest source-code head.


## Legacy CLI compatibility implementation — 2026-12-19

| Commit | Change | Evidence |
|---|---|---|
| `b591fdd6c7cf03abbd6e219138bef45a613a84bc` | Add constrained `zgz-gt-provision` CLI compatibility shim | `tools/gtcrypto/legacy_cli.go` |
| `63467a15231d1f9e2a59b9a809709dfb23c59d9d`, `d7563d95f1269ac986a3f64a08c8b6c84da32687` | Add account-scoped poll and local GitHub App refresh path | `tools/gtcrypto/cli.go`, `provision.go` |
| `795892402a13b752518fd246259e2c17e4cd935e`, `b5fc5f9adbd5566c1353d92a300e7990ea032769` | Select legacy command by argv[0] and install packaged executable alias | `main.go`, `package/zirgozar/Makefile` |
| `965ec5457235a78068da478cc3b480221334b2d7`, `fe0ffdfbbd1b9058b98a2e73224a2f63ea4e7250` | Add regression tests for safe compatibility and reject relative PAT paths | `legacy_cli_test.go` |
| `8276172bc458ba83cc963e39cfe78e1148ac3e3c`, `8bf70b3280211c00688468c4fe9baf50f912536c`, `99fb990efac452c4d91e84fe01f09bca595e451d`, `8727c6bf7e68adfe06de80639ed770394ca889a7` | Persist per-job settings and clean Device Flow client ID on reset | `store.go` |
| `929f454d774c104a2021d2717602f3ecf2f6ef11`, `22fdda48a59f451af670c827898abb7a63843755`, `6c651b61be8a4f2cce405ba837ce5d6e6648b150`, `cc5ce37e927237e0e1a6c6cac38ea4c739bed816`, `e33433d6d63af7de86143c8ca5ee48aaea8797bd` | Resume jobs using stored App ID/repository/token directory/options; honor default branch; clear secrets on terminal failure | `provision.go` |
| `18c25526abf6634e4ffc175f45883df025ca3152`, `02d606367dcae19e114fc705e9e2c86a836bf11`, `1a81f8ab1d2c1f5e7196e7d8f5c397d96cc74bf7`, `0c8a5ecf7eaadead48fa8f78916d6dcd1ef0a197` | Reconcile feature parity, migration and compatibility evidence | Documentation |

Compatibility behavior is constrained by design: legacy OAuth App conversion, custom workflow/rotator/API/state paths, blocking polling, forced early refresh and `GT_TOKENS_JSON` Actions-secret refresh are rejected. PAT source files must be absolute-path, private regular files; originals are retained and different existing destinations are never overwritten. The queue stores repository name, token directory, branch intent, visibility, rotation choice and public GitHub App client ID so the worker can resume after a process restart.

## Final current-head CI state

At evidence HEAD `0c8a5ecf7eaadead48fa8f78916d6dcd1ef0a197`, all newly triggered jobs were queued: Go gates run `50404855160`; coverage `50404855144`; package/security `50404855128`; runner tests `50404855206`; Rust Brain matrix `50404855151`; fuzz `50404855148`; CodeQL `50404855120`; push package workflow `50404851763`. Classification: `BLOCKED` / pending execution, not `CI_VERIFIED`. Prior successful package build/security tests at commit `1526297479dc5e2e9b287f9b4a6ecabbb3087f6a` are retained as historical CI evidence only; they do not validate the later compatibility changes. The ARM Cortex-A7 package build at that older source snapshot passed CI, but this is not a physical router installation or hardware test.

The PR remains open/unmerged. No PR was merged or closed, no branch deleted, no force-push used, and `master` was not modified. Release decision: `NOT_PRODUCTION_READY`.


## Pending Device Flow state migration and per-job auto-provision — 2026-12-19

| Commit | Change | Purpose |
|---|---|---|
| `011ac36be5a8659edb2b6cbf75a1ff395787ab6e`, `908587540ea32e9137773e1ca275244ec9efcf07` | Migrate pending PR #21 GitHub App Device Flow | Validate paired public/private legacy status, exact provider, canonical endpoint, private file, code/expiry; persist and read back durable job before removing old private device code. |
| `3e225d61e8fa830f0b4dba225c503513d618ea93`, `655fd9b320179ae1cd5ae7d79173af195dac5724`, `19bba707bed1eaa0cde00954deb53d3d73cf3a5b` | Persist and apply per-job auto-provision choice | Prevent later UCI/config changes from altering queued Device Flow or provisioning semantics. |
| `d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7` | Add pending Device Flow migration and auto-provision regression tests | Success, OAuth App refusal/source retention, custom workflow refusal and expired-state retention. |

Evidence snapshot `81b25308e14edf5682692ba89df22d5ccb5a357e` (source implementation through `d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7`): PR #23 is 92 commits ahead / 0 behind PR #22 and 98 ahead / 30 behind PR #21. PR #22 is the merge base for PR #23; PR #21 remains divergent with `master` as merge base.

Current-head checks at this evidence snapshot were all queued: Go `50405859571`, runner `50405859416`, package PR `50405859595`, package push `50405851117`, coverage `50405859531`, Rust Brain `50405859534`, fuzz `50405859404`, CodeQL `50405859641`. These are pending, not pass. Earlier successful CI at commit `1526297479dc5e2e9b287f9b4a6ecabbb3087f6a` is historical pre-compatibility evidence only.

## PR #23 gate-repair ledger — 2026-12-19

| Commit | Parent | Purpose | Evidence |
|---|---|---|---|
| `60ef471b16789e0810b1e36df502110a6c50d674` | `30108e30e61632d84e87a47657418d1c7962e857` | Repair Go parse/format blockers; make per-job configuration durable under the queue lock; preserve repository/default and explicit branch selection | Local gofmt/vet/race PASS; both push/PR gtcrypto CI jobs PASS; full shell and Node PASS |
| `30c3b2dd0cd4866f36f484b9fceb7cba4caaa76f` | `60ef471b16789e0810b1e36df502110a6c50d674` | Remove real-process coupling from the Brain missing-validator unit contract and expose diagnostics | Rust 1.85.1 fmt/clippy/focused/full tests PASS locally; new-head CI pending at capture |

Changed source/test files in these commits:

- `tools/gtcrypto/cli.go`
- `tools/gtcrypto/legacy_cli.go`
- `tools/gtcrypto/legacy_cli_test.go`
- `tools/gtcrypto/provision.go`
- `tools/gtcrypto/provision_test.go`
- `tools/gtcrypto/store.go`
- `zgz-brain/src/core_adapter.rs`

Live repository evidence at `30c3b2dd0cd4866f36f484b9fceb7cba4caaa76f`:

- PR #21: open/unmerged, `28ef3343c1b00d970782229181a1633b6d1ef92d`.
- PR #22: open/unmerged, `287f6abeffbc3828ce2617a9e65dbac4dac91d28`.
- PR #23: open/unmerged, `30c3b2dd0cd4866f36f484b9fceb7cba4caaa76f`; base `master`.
- PR #22 comparison: 102 ahead, 0 behind; merge base `287f6abeffbc3828ce2617a9e65dbac4dac91d28`.
- PR #21 comparison: diverged, 108 ahead and 30 behind; merge base `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`.
- Both pushes were explicit non-force fast-forwards after checking the unchanged remote head. `master` was not modified; no PR was merged/closed and no branch deleted.

The observed failing evidence is retained: Go runs `50406090679` / package job `155540489475` had the `legacy_cli.go:283` parser failure; Rust job `155700593195` had the missing-validator test failure. At `60ef471b...`, successful checks include push and PR Go helper runs `50461080922` and `50461084548`, runner runs `50461080917` and `50461084490`, and CodeQL run `50461084654`. These successes do not erase the recorded AArch64 failure and do not classify `30c3b2d...` as CI-verified until its own runs finish.

Local evidence classes are deliberately bounded: Go tests are `UNIT_TESTED` and `MOCK_GITHUB_VERIFIED`; Node is fixture/simulated `INTEGRATION_TESTED`; Rust is `UNIT_TESTED`; ARMv7/AArch64/x86_64 Go outputs establish cross-compilation only. No real tunnel, live provider, OpenWrt installation, QEMU system boot or physical-router result is inferred.

Release decision remains `NOT_PRODUCTION_READY` because real owner-authorized GitHub App verification, a permitted tunnel data plane, real traffic/leak validation, OpenWrt lifecycle/system-QEMU validation and physical hardware acceptance remain open.

## Authoritative live evidence refresh — 2026-12-19

Evidence source commit: `a187e4626436b6eb47cf19febd17ea2e1c136b73`  
Branch: `fix/zirgozar-pr22-production-completion`  
PR #23: OPEN / unmerged.

### Live ancestry

| Comparison | Ahead | Behind | Merge base |
|---|---:|---:|---|
| PR #22 head `287f6abeffbc3828ce2617a9e65dbac4dac91d28` → PR #23 `a187e4626436b6eb47cf19febd17ea2e1c136b73` | 103 | 0 | PR #22 head |
| PR #21 head `28ef3343c1b00d970782229181a1633b6d1ef92d` → PR #23 `a187e4626436b6eb47cf19febd17ea2e1c136b73` | 109 | 30 | `master` `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a` |
| `master` → PR #23 `a187e4626436b6eb47cf19febd17ea2e1c136b73` | 109 | 0 | `master` |

### Current-head Actions evidence

| Workflow | Run | Jobs | Result |
|---|---:|---|---|
| CodeQL | [50461998200](https://github.com/ysa-py/zirgozar/actions/runs/50461998200) | 3 analysis jobs | SUCCESS |
| Optional Rust brain gates | [50461998334](https://github.com/ysa-py/zirgozar/actions/runs/50461998334) | ARMv7, AArch64, x86_64 | SUCCESS |
| Go helper gates | [50461998327](https://github.com/ysa-py/zirgozar/actions/runs/50461998327) | 2 helper jobs | SUCCESS |
| Parser fuzzing | [50461998229](https://github.com/ysa-py/zirgozar/actions/runs/50461998229) | 1 fuzz job | SUCCESS |
| Test coverage | [50461998198](https://github.com/ysa-py/zirgozar/actions/runs/50461998198) | 1 coverage job | SUCCESS |
| GitHub Tunnel runner tests | [50461998245](https://github.com/ysa-py/zirgozar/actions/runs/50461998245) | 1 runner-test job | SUCCESS |
| Build and release packages | [50461998403](https://github.com/ysa-py/zirgozar/actions/runs/50461998403) | 30 jobs: test, security, CI smoke job, 27 architecture builds | SUCCESS |

All seven runs were re-read via GitHub API and point to exact `head_sha=a187e4626436b6eb47cf19febd17ea2e1c136b73`, `event=pull_request`, and `status=completed`. All job conclusions are `success`. Build/release contains 30 successful jobs, including 27 architecture builds; Rust contains three successful jobs for ARMv7, AArch64 and x86_64.

### Evidence limits and residual blockers

- `CI_VERIFIED`: only the seven workflow runs listed above, for the exact source/evidence commit.
- `MOCK_GITHUB_VERIFIED`: Go fake-server OAuth, repository and workflow tests. `REAL_GITHUB_VERIFIED` remains `BLOCKED` pending explicit owner authorization and live provisioning.
- `UNIT_TESTED`: cryptographic envelope primitives. They do not constitute a router-side network client.
- Router-side session acquisition, permitted provider adapter, durable client replay integration, Xray/profile routing, DNS/firewall control and actual traffic forwarding: `MISSING` / `NOT_TESTED`.
- Real tunnel, independent egress verification, IPv4/IPv6 leak tests and real-network failover: `NOT_TESTED`.
- OpenWrt system-QEMU boot, install/upgrade lifecycle and physical Gale/IPQ4019 tests: `NOT_TESTED`.
- PR #21 feature parity remains partial; remote GitHub App grant revocation is still missing. Local disconnect is not remote revocation.

The CI workflow job named `live-smoke` is not counted as a live provider/network test. Cross-compilation and package-build jobs are not counted as hardware tests.

PR #21, #22 and #23 remain open/unmerged. No merge, closure, branch deletion, force-push or direct `master` change was performed by this evidence refresh.

**Release decision: `NOT_PRODUCTION_READY`.**

---

## Latest authoritative source and evidence snapshot — 2026-12-19

Latest source HEAD: `ab74f960d32e52e00288a068ef3722c075ddc581`  
PR #23: OPEN / unmerged; branch `fix/zirgozar-pr22-production-completion`; base `master`.

| Comparison | Ahead | Behind | Merge base |
|---|---:|---:|---|
| PR #22 → PR #23 | 116 | 0 | PR #22 head `287f6abeffbc3828ce2617a9e65dbac4dac91d28` |
| PR #21 → PR #23 | 122 | 30 | `master` `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a` |
| `master` → PR #23 | 122 | 0 | `master` |

### Current-head Actions results

All seven pull-request workflows were re-read for exact `head_sha=ab74f960d32e52e00288a068ef3722c075ddc581`. All were queued:

| Workflow | Run | Result |
|---|---:|---|
| Go helper gates | [50479421816](https://github.com/ysa-py/zirgozar/actions/runs/50479421816) | QUEUED |
| GitHub Tunnel runner tests | [50479421810](https://github.com/ysa-py/zirgozar/actions/runs/50479421810) | QUEUED |
| Build and release packages | [50479421923](https://github.com/ysa-py/zirgozar/actions/runs/50479421923) | QUEUED |
| CodeQL | [50479421832](https://github.com/ysa-py/zirgozar/actions/runs/50479421832) | QUEUED |
| Optional Rust brain gates | [50479421893](https://github.com/ysa-py/zirgozar/actions/runs/50479421893) | QUEUED |
| Parser fuzzing | [50479421792](https://github.com/ysa-py/zirgozar/actions/runs/50479421792) | QUEUED |
| Test coverage | [50479421914](https://github.com/ysa-py/zirgozar/actions/runs/50479421914) | QUEUED |

### Changes since the earlier evidence snapshots

1. **GT-003:** no fallback to `git -c http.extraheader=...`; unsupported Git fails before clone/push. This avoids placing the encoded Authorization credential in Git's argv.
2. **GT-004:** the standalone propagator writes only its two allowlisted managed files, refuses symlinked directories and different pre-existing target files, and stages only those two paths.
3. **Remote App grant revocation:** new explicit `github revoke LABEL`; it reads a private App client-secret file, checks stored App/client/account identity, blocks duplicate local labels for the same App/account, makes one non-redirecting request, and only removes local credentials after confirmed HTTP 204. LuCI exposes distinct local disconnect and remote revoke controls with a confirmation dialog; no secret is passed through LuCI/RPC.
4. **Disconnect cleanup:** removes the refresh-pending journal after safe preflight as well as account/token files. Network-response-loss regression keeps local credentials and never retries the remote revoke automatically.

### Failure history and validation status

The Go formatting gate failed on earlier head `34b82d...` and was corrected in `445b96c...`; Go helper gates passed on `445b96c...`. Runner tests on `445b96c...` completed 121/125 with four fake-Git fixture/assertion failures. Those test fixtures and the regex were subsequently corrected in `b1e3c5d...` and `abf0399...`. The latest head `ab74f960d32e52e00288a068ef3722c075ddc581` has a new Runner and Go workflow queued; therefore those corrections remain **PENDING CI VERIFICATION**. Historical CI success is not transferred to a later head.

### Residual production gates

- Owner-authorized live GitHub App grant revocation and live provisioning: `BLOCKED` until the owner configures the private App client-secret file and explicitly authorizes the operation.
- Complete router-side session fetcher, independently permitted provider adapter, replay-safe client runtime and actual TCP/UDP/DNS forwarding: `MISSING`.
- Real tunnel/e2e route, independent egress, IPv4/IPv6/DNS leak and real-network failover: `NOT_TESTED`.
- OpenWrt system-QEMU boot/install/upgrade and physical Gale/IPQ4019 validation: `NOT_TESTED`.

No PR was merged/closed, no branch deleted, no force-push performed and `master` was not changed. The release remains **NOT_PRODUCTION_READY**.
undefined