# Zirgozar — current engineering status

Updated: 2026-12-19 (live GitHub API evidence)  
Repository: `ysa-py/zirgozar`  
Development branch: `fix/zirgozar-pr22-production-completion`  
Latest source head: `6363c478fa905f9b04dc62a8679629a7da0a3dd5`  
PR #23: OPEN / unmerged; base `master`

## Ancestry and preservation

| Comparison | Ahead | Behind | Merge base |
|---|---:|---:|---|
| PR #22 → PR #23 | 133 | 0 | PR #22 head `287f6abeffbc3828ce2617a9e65dbac4dac91d28` |
| PR #21 → PR #23 | 139 | 30 | `master` `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a` |
| `master` → PR #23 | 139 | 0 | `master` |

PR #22 ancestry remains intact. PR #21 is divergent; its feature parity must be judged by behavior and tests, not commit ancestry. PR #21, #22 and #23 remain open/unmerged. No PR was merged or closed, `master` was not changed, no branch was deleted, and no force-push was performed.

## Current-head CI — exact commit `ab74f960d32e52e00288a068ef3722c075ddc581`

All seven PR workflows were triggered for the latest source head and were still queued at the time of this snapshot. None is reported as passed:

| Workflow | Run | Result |
|---|---:|---|
| Go helper gates | [50479421816](https://github.com/ysa-py/zirgozar/actions/runs/50479421816) | QUEUED |
| GitHub Tunnel runner tests | [50479421810](https://github.com/ysa-py/zirgozar/actions/runs/50479421810) | QUEUED |
| Build and release packages | [50479421923](https://github.com/ysa-py/zirgozar/actions/runs/50479421923) | QUEUED |
| CodeQL | [50479421832](https://github.com/ysa-py/zirgozar/actions/runs/50479421832) | QUEUED |
| Optional Rust brain gates | [50479421893](https://github.com/ysa-py/zirgozar/actions/runs/50479421893) | QUEUED |
| Parser fuzzing | [50479421792](https://github.com/ysa-py/zirgozar/actions/runs/50479421792) | QUEUED |
| Test coverage | [50479421914](https://github.com/ysa-py/zirgozar/actions/runs/50479421914) | QUEUED |

Historical evidence is kept separate:
- Go helper gates passed on commit `445b96c8bd4c7fce8c84944b3b8ecbe2696f37cc`; the latest commit subsequently changes disconnect cleanup, so the latest Go gate is still pending.
- Runner tests failed on `445b96c...` because fake-Git fixtures did not emulate the new secure `git config --get` and clone-directory behavior, and one expected-error regex was over-escaped. The fixtures and assertion were corrected in `b1e3c5d...` and `abf0399...`. The latest runner workflow is pending; the fix is not yet CI-verified.
- An earlier Go formatting failure on `34b82dfff80cd15e42d2dd3bf2b491cb02387f75` was corrected in `445b96c...`. The latest Go run is pending.

## Implementation classification

| Area | Status | Evidence / boundary |
|---|---|---|
| PR #22 ancestry | PRESERVED | Live compare: 116 ahead, 0 behind. |
| PR #21 parity | PARTIAL | Multi-path manager and constrained compatibility shim are present; legacy Actions-secret refresh remains intentionally retired; some legacy aliases remain constrained. |
| GitHub App control plane | IMPLEMENTED / MOCK-TESTED | Device Flow, durable jobs, repository/workflow checks and account identity verification are present. Real owner authorization/provisioning has not been performed. |
| GitHub App grant revocation | IMPLEMENTED / MOCK-TESTED; latest CI PENDING | Explicit CLI and LuCI action; App secret read from private file; remote grant revoked once; local state removed only after confirmed HTTP 204. Live GitHub revoke requires the owner's client-secret file and authorization. |
| Legacy workstation propagator GT-003 | IMPLEMENTED / CI PENDING | Git versions without `GIT_CONFIG_COUNT` fail closed; no token-bearing Git argv fallback. |
| Legacy workstation propagator GT-004 | IMPLEMENTED / CI PENDING | Two-file allowlist staging; symlink and non-identical existing file refusal. |
| Rust Brain | IMPLEMENTED / CI PENDING | Latest target matrix is queued. |
| OpenWrt package builds | CI PENDING | Latest architecture/build workflow is queued. |
| Router-side tunnel data plane | MISSING | No complete authenticated session-fetch client + independently permitted provider adapter + runtime route integration + traffic forwarding. |
| OpenWrt install/upgrade lifecycle and system QEMU | NOT TESTED | Package build is not install, upgrade, boot or firewall/DNS acceptance. |
| Physical Gale/IPQ4019 router and WAN | NOT TESTED | No physical-device session or real network measurements. |

## Remaining release blockers

1. Implement a supported router-side session client and adapter for an independently authorized endpoint that explicitly permits the intended traffic.
2. Integrate durable client replay/session state with Xray/profile routing, DNS and firewall lifecycle; verify real TCP/UDP capabilities and leak behavior.
3. Complete the latest seven-workflow CI cycle and automatically repair deterministic failures without weakening security assertions.
4. Run live owner-authorized GitHub App provisioning/revocation tests only with the account owner's App secret and consent.
5. Run OpenWrt system-QEMU install/upgrade/service/firewall/DNS tests, then physical Gale/IPQ4019 and real-WAN acceptance.

## Release decision

**NOT_PRODUCTION_READY**

Green CI, when obtained, will not substitute for the missing router-side data plane, real permitted provider, real-network leak/failover tests or physical-device acceptance.

## Latest authoritative engineering snapshot — 2026-12-19 (HEAD 6363c478)

This section supersedes earlier status snapshots in this file. Live GitHub API evidence at this exact head:
- PR #21: OPEN / unmerged, head `28ef3343c1b00d970782229181a1633b6d1ef92d`.
- PR #22: OPEN / unmerged, head `287f6abeffbc3828ce2617a9e65dbac4dac91d28`.
- PR #23: OPEN / unmerged, head `6363c478fa905f9b04dc62a8679629a7da0a3dd5`, branch `fix/zirgozar-pr22-production-completion`, base `master`.
- PR #22 ancestry: 133 ahead / 0 behind; merge base is PR #22 head.
- PR #21 comparison: 139 ahead / 30 behind; merge base is `master`.
- `master` comparison: 139 ahead / 0 behind.
- No PR merge/closure, branch deletion, force-push or direct `master` update occurred.

Exact-head PR CI:
| Workflow | Run | Result |
|---|---:|---|
| Go helper gates | [50486284828](https://github.com/ysa-py/zirgozar/actions/runs/50486284828) | SUCCESS |
| GitHub Tunnel runner tests | [50486284779](https://github.com/ysa-py/zirgozar/actions/runs/50486284779) | SUCCESS |
| CodeQL | [50486284773](https://github.com/ysa-py/zirgozar/actions/runs/50486284773) | SUCCESS |
| Parser fuzzing | [50486284765](https://github.com/ysa-py/zirgozar/actions/runs/50486284765) | IN_PROGRESS |
| Test coverage | [50486284749](https://github.com/ysa-py/zirgozar/actions/runs/50486284749) | IN_PROGRESS |
| Build and release packages (PR event) | [50486284764](https://github.com/ysa-py/zirgozar/actions/runs/50486284764) | QUEUED |
| Build and release packages (push event) | [50486281095](https://github.com/ysa-py/zirgozar/actions/runs/50486281095) | IN_PROGRESS |
| Optional Rust brain gates (PR event) | [50486284739](https://github.com/ysa-py/zirgozar/actions/runs/50486284739) | QUEUED |
| Optional Rust brain gates (push event) | [50486281143](https://github.com/ysa-py/zirgozar/actions/runs/50486281143) | IN_PROGRESS |

The exact-head results above are the only results counted for `6363c478fa905f9b04dc62a8679629a7da0a3dd5`; green results from an older head are not transferred. The package matrix has not yet finished, so the newly added System-QEMU gate has not yet been reported as run or passed.

Recent package/QEMU changes on this branch:
- Release staging now includes the provisioner init, the legacy argv[0] alias, managed workflow and JS rotator helper, and both vendored Go dependency licenses.
- Release post-install enables/starts the provisioning worker, matching the OpenWrt Makefile path.
- Rotation UCI configuration is staged with mode `0600`, matching OpenWrt `INSTALL_CONF`; the standalone installer also enforces mode `0600` after UCI commit. Regression tests deliberately start from mode `0644` and verify correction.
- Package tests call the release staging function with fixture binaries and verify these files, modes and startup commands.
- The x86_64 System-QEMU gate boots official checksum-pinned OpenWrt 25.12.6, configures guest networking before fetching its smoke script, installs the just-built APK, checks service/config/license modes, runs the compatibility alias and calls the live rpcd/ubus health method. This gate is still pending CI execution.

The multi-path manager is present in `tools/gtcrypto/connectivity.go` and is used by GitHub REST/OAuth transport. It is not a user-traffic VPN data plane. Real router interface binding remains NOT_TESTED.

Remaining release blockers: the permitted router-side authenticated session client and traffic data plane are MISSING; live owner-authorized GitHub App operations are BLOCKED; system-QEMU acceptance is pending; physical Gale/IPQ4019 and real-WAN validation are NOT_TESTED. Release remains `NOT_PRODUCTION_READY`.


## Live evidence refresh — 2026-12-20

Exact source HEAD: `65ae338f821754dd7f24826b2c0873ac71dee8c9` on `fix/zirgozar-pr22-production-completion`; PR #23 is OPEN / unmerged.

- The seven PR workflows for this exact SHA all completed SUCCESS: Build/Release [50531336778](https://github.com/ysa-py/zirgozar/actions/runs/50531336778), runner [50531336757](https://github.com/ysa-py/zirgozar/actions/runs/50531336757), Go [50531336790](https://github.com/ysa-py/zirgozar/actions/runs/50531336790), fuzz [50531336719](https://github.com/ysa-py/zirgozar/actions/runs/50531336719), Rust Brain [50531336713](https://github.com/ysa-py/zirgozar/actions/runs/50531336713), CodeQL [50531336763](https://github.com/ysa-py/zirgozar/actions/runs/50531336763), coverage [50531336690](https://github.com/ysa-py/zirgozar/actions/runs/50531336690).
- The x86_64 System-QEMU boot/install/ubus acceptance step passed in job `155921849592` of Build/Release run `50531336778`. It is x86_64 QEMU evidence, not physical router evidence.
- The previous exact failure on parent `bc8f5b3dc75ddd011a06ac1cfcee1dcb7fc424c2`, run [50529237102](https://github.com/ysa-py/zirgozar/actions/runs/50529237102), was the whitespace-sensitive JSON grep after successful APK install and successful ubus output. The current commit parses JSON and verifies both `ok` and the package version; exact-head rerun passed.
- CI and x86_64 QEMU status are updated; live GitHub App authorization remains BLOCKED, the permitted router traffic data plane is MISSING, real network/leak and physical Gale tests remain NOT_TESTED.

Release decision: **NOT_PRODUCTION_READY**.

## Autonomous Phase 0 / 1 milestone — 2026-12-20

Work branch: feat/zirgozar-phase0-audit-ci
Branch base: PR #23 HEAD 6e284f8fc259f5707f620514d5bc2e083f994206
Milestone commit 1: 44ae15271b72295aa3f8cfb4ef82e3d6f796cadb — docs: record Phase 0 production and CI audit (parent 6e284f8..., AUDIT.md only).

### Done
- Re-verified live PR #21/#22/#23 states: all OPEN/unmerged; PR #23 head is 6e284f8...; PR #22 ancestry remains intact; PR #21 remains divergent.
- Read all seven required Phase 0 files in full before making any product behavior change: release.yml, OpenWrt system-QEMU script, ci_audit.py, STATUS.md, TEST-REPORT.md, production acceptance and release evidence.
- Committed AUDIT.md as the first change on this feature branch. Findings include floating Go versions, duplicated per-architecture SDK downloads, missing upstream checksums/immutable geo pins, push+PR duplicate workflow triggers, no 24.10 IPK QEMU path, no summary.txt artifacts, incomplete CI audit gates, masked required command failures, unverified Aether nested-carrier runtime, absent router tunnel data plane and architecture/hardware gaps.
- Verified the source-level Psiphon-reverse + Tor-chain mapping against Aether v2.4.0; the existing Aether test only captures command arguments using a fake executable. The actual user runtime failure is still UNREPRODUCED; no speculative topology change was made.

### In progress
- PARITY.md: F1–F23 and source-level PR #21/#22 reconciliation.
- ASSUMPTIONS.md: fixed safe assumptions and provider/consent boundaries.
- Phase 0 release pipeline hardening: single apk-tool build artifact, pinned toolchains and upstream integrity, current release triggers/concurrency, 25.12 APK + 24.10 IPK system QEMU, versioned summary artifacts and production-code stub scan.

### Next
1. Complete PARITY.md, ASSUMPTIONS.md and this status refresh in a separate documentation milestone commit.
2. Implement CI plumbing in the existing release.yml and QEMU harness only; do not create a second OpenWrt pipeline.
3. Generate and upload openwrt-test-<version> artifacts with verbatim guest summary.txt; make ci_audit.py require both versions and artifact content.
4. Run both OpenWrt versions from the single release workflow; inspect exact summary artifacts before recording PASS.
5. Only after audit and CI evidence, continue product fixes. Run actual Aether carrier acceptance before changing runtime topology.

### Blockers (explicit)
- No local Git working-tree checkout was available through the GitHub connector operation; a literal git diff --stat has not been executed. GitHub API changed-file/commit stats must not be called a shell git diff --stat.
- No real Gale/IPQ4019 router or owner-run hardware-test artifact is available: HARDWARE-PENDING.
- No owner GitHub App consent/private App client secret/release key is available: live GitHub App operations that require them are NOT RUN.
- No independently authorized provider endpoint with an explicit user-traffic permission contract is available: F11 real data plane is NOT RUN; GitHub Actions will not be used as a persistent user-traffic relay.
- No real Iran-side DPI capture is available: filtering claims remain NOT RUN; only explicitly labelled SIMULATED scenarios may be accepted.
- No artifact summary.txt exists for historical QEMU run 50531336778, so the historical successful QEMU run is not accepted as satisfying the new summary-artifact requirement.

### Release state
NOT_PRODUCTION_READY. The previously verified 25.12.6 x86_64 QEMU boot/install/ubus run is useful historical CI evidence but is not physical hardware, not 24.10 opkg acceptance and not a real VPN data plane.

## CI supply-chain hardening milestone — 2026-12-20

Work branch: `feat/zirgozar-phase0-audit-ci`
Parent: `a420af2a0368e1dd1196e396de6890cd6abec72f`

### Done in this milestone
- Release workflow push events are limited to `master` and tags; PR runs are limited to `master` and the canonical PR #23 integration branch. Same-SHA events share a concurrency key to avoid duplicate full matrix runs.
- Go setup uses the existing pinned project toolchain `1.22.10` in both formerly floating `stable` steps.
- Xray downloads in the XDRIVE test and `build/build-core.sh` now require GitHub's SHA-256 digest for the exact release tag and exact asset name before extraction.
- sing-box v1.14.8 test/build downloads require exact GitHub release SHA-256 metadata.
- All four sing-box-lx fixture archives use explicit reviewed hashes; patterniha Xray v26.11.20 uses an explicit SHA-256.
- Geo test data now comes from immutable release `202612191015` and both `geoip.dat` and `geosite.dat` are checked against the exact published SHA-256 values.
- Added a unit-tested release-asset verifier under `build/`; tests are under `test/`.

### Validation status
- GitHub Actions run at preceding docs head `a420af2a...` was still in progress when last checked; it does not validate this new source commit.
- No local checkout is available in this environment, so local test execution and `git diff --stat` are NOT RUN. The new verifier's unit tests are added but need exact-head CI.
- This is CI/build plumbing only. It does not claim release, router, network, or hardware acceptance.

### Remaining
- Extract/download the OpenWrt SDK host `apk` tool once and share it to the architecture matrix.
- Parameterize the existing system-QEMU script for OpenWrt 25.12.6 APK and 24.10.8 IPK, including exact guest `summary.txt` artifacts.
- Extend `ci_audit.py` to require both version artifacts and validate the terminal result.
- Add production-payload/binary fake-stub scan and explicit QEMU signed-APK install scenario.


## Single-SDK CI milestone — 2026-12-20

Work branch: `feat/zirgozar-phase0-audit-ci`; parent: `a10d67914ebc63bf684d66e548e2b7e137f02f6d`.

- Added one prerequisite `apk-tool` job. It downloads the official 25.12.6 IPQ40xx SDK once, verifies the pinned SHA-256 before extraction, and publishes only the host `apk` executable plus its SHA-256 manifest.
- Each architecture build consumes that shared artifact instead of downloading/extracting a multi-hundred-MB SDK.
- The build job now requires the `apk-tool` job.
- Automatic pushes are scoped to `master`, `feat/**` and tags; PR runs are scoped to `master` and the canonical PR23 branch. Concurrency is keyed by source SHA so simultaneous same-source events cannot maintain two running matrices.

Validation:
- Exact-head CI for this change is pending; no earlier commit's status is transferred.
- The SDK hash is pinned to the official 25.12.6 IPQ40xx/generic SDK release archive.
- Local checkout and `git diff --stat` remain NOT RUN because the current environment cannot resolve github.com.


## Dual-version OpenWrt QEMU harness milestone — 2026-12-20

Work branch: `feat/zirgozar-phase0-audit-ci`; parent: `e106232bc3fd28c1e380baeab2a8ed677408a40f`.

- Reworked the existing `test/openwrt-system-qemu.sh` into one parameterized host runner. It selects official 25.12.6/APK or 24.10.8/IPK by explicit environment variables, verifies the official image SHA before boot, serves only the package built in this matrix job, and boots one x86_64 OpenWrt system guest.
- Guest acceptance is sourced from `ci/openwrt-test/guest-test.sh`, executes allowlisted `custom/zgz-*.sh` scenarios, and returns a marked summary. A host collector extracts the guest text to `summary.txt` and rejects missing/multiple markers, missing terminal RESULT, or contradictory FAIL+PASS.
- Added real runtime/package/RPC checks and signed APK negative/positive trust tests. 24.10 IPK path emits a narrow WARN because APK signing is not its package-manager contract.
- QEMU serial and HTTP logs are retained under the job output directory for artifact upload.
- No QEMU scenario has yet been run on this new source; result remains NOT RUN until exact-head Actions artifacts are retrieved.


## Dual-version QEMU integration and artifact gate — 2026-12-20

Work branch: `feat/zirgozar-phase0-audit-ci`; parent: `cb88246d4f719d8ba1c6bded11602b457bf23854`.

- Connected the parameterized existing QEMU harness to the x86_64 build job so both guests consume the exact APK/IPK generated by that same matrix job.
- The x86_64 job runs 25.12.6/APK and 24.10.8/IPK independently; a failure in one does not prevent the other summary from being generated.
- Uploads `openwrt-test-25.12.6` and `openwrt-test-24.10.8` run with `always()` and require non-empty output directories.
- `ci_audit.py` now requires the single `apk-tool` job and both named QEMU evidence artifacts. Its regression tests prove an absent artifact or skipped x86_64 evidence gate fails CI.
- PR concurrency now keys on the PR head SHA rather than GitHub's synthetic merge SHA; this lets a push and its corresponding PR event share one pipeline key.
- Added a no-ignore production-payload scanner for test-only mock/stub/fake markers, unfinished macros/messages and explicit hardcoded-success markers; it scans extracted APK/IPK package contents, including binary files.
- Added focused tests for the scanner and summary-extraction contract.

Status:
- The source commit is not yet CI-verified. QEMU results and exact summary artifacts remain NOT RUN until the Actions run for this exact SHA completes.
- QEMU is x86_64 system emulation only; Gale/IPQ4019 remains HARDWARE-PENDING.


## CI failure visibility and artifact content gate — 2026-12-20

Work branch: `feat/zirgozar-phase0-audit-ci`; parent: `9a1f4094e1623286e30ffc4c6d338cdb18e0039f`.

- Xray and dnsmasq version probes now fail when the executable exits non-zero, emits no output or reports an unexpected version banner; the former `|| true` paths are removed.
- APK metadata validation now requires `name`, `version` and `arch` for every package; it no longer ignores a failed `adbdump`/grep pipeline.
- The x86_64 job creates both versioned summary directories with an initial explicit `RESULT: FAIL` before the QEMU acceptance stage. The QEMU run replaces the placeholder only after the actual guest test produces a valid summary. This preserves an artifact when earlier build/test gates prevent QEMU from starting.
- `ci_audit.py` now downloads each named artifact through GitHub CLI and reads the root `summary.txt`; it verifies one terminal RESULT, rejects FAIL+PASS contradictions, requires the boot/install PASS lines on a PASS summary, and fails if an artifact is missing or reports FAIL.
- `test/test-ci-audit.py` covers missing artifact, missing summary, malformed/contradictory summary and terminal FAIL cases.

Validation:
- Exact-head Actions execution pending after this commit; previous runs do not validate these changes.


## Upstream API authentication and external-WARN reporting — 2026-12-20

Work branch: `feat/zirgozar-phase0-audit-ci`; parent: `efe51deba27b8e5fac9bf3ec5167f57aaeec7862`.

- Verified the exact upstream release metadata: Xray v26.11.9, sing-box v1.14.8 and patterniha Xray v26.11.20 expose GitHub release asset SHA-256 digests. The release-asset verifier can fail closed without relying on third-party checksum text files.
- Added the scoped `github.token` as `GH_TOKEN` to the test and architecture-build jobs so repeated GitHub release metadata lookups use authenticated, contents-read API access rather than exhausting the anonymous API quota. The token is never echoed or passed as a process argument.
- Corrected the SDK download checksum and source-manifest printf formats to use actual newline delimiters (one escaped newline, not a literal backslash-n).
- The optional live subscription-list check remains non-gating because it consumes third-party changing data, but its `continue-on-error` outcome is now explicitly reported as PASS or WARN in the job summary. The CI audit rejects any other failed step that is silently marked continue-on-error.
- Added regression cases for the accepted external WARN and for unexpected continue-on-error failures.

Current exact-head Actions:
- Run [50547675755](https://github.com/ysa-py/zirgozar/actions/runs/50547675755) is for commit `efe51deba27b8e5fac9bf3ec5167f57aaeec7862` and was IN_PROGRESS at the last API check; it does not include this commit and cannot validate the changes above.



## GitHub API token scope minimization — 2026-12-20

Work branch: `feat/zirgozar-phase0-audit-ci`; parent: `6fcabf5d4b4b76a54d330c259f25913588d7ef49`.

- Narrowed `GH_TOKEN` from whole `test` and `build` jobs to only the two steps that call the release-asset digest verifier: XDRIVE's Xray download and the Xray/sing-box core download.
- All package-build, parser, profile and architecture test scripts now run without the GitHub API token in their inherited environment.
- Existing least-privilege job permissions remain read-only for contents in these jobs.

The exact-head CI for the preceding commit `6fcabf5d4b4b76a54d330c259f25913588d7ef49` is still running; this commit also requires its own CI result.


## Package-test regression repair — 2026-12-20

Exact preceding failure:
- Run [50547675755](https://github.com/ysa-py/zirgozar/actions/runs/50547675755), commit `efe51deba27b8e5fac9bf3ec5167f57aaeec7862`, failed `Test package`: 365 passed / 1 failed.
- The one failing assertion in `test/test-package.sh` still demanded the removed single-version QEMU step name and expected guest-side networking, APK and permission checks to exist in the host runner file.
- The new design deliberately moved package-manager checks into `ci/openwrt-test/guest-test.sh`, runtime/RPC/0600 checks into `custom/zgz-package-runtime.sh`, and signed-install checks into `custom/zgz-f6-signed-apk.sh`. This was a stale test contract, not a product/runtime failure.

Correction:
- Updated `test/test-package.sh` to require both release.yml invocations (25.12.6 APK + 24.10.8 IPK), both upload artifact names, both official image URLs and hash pins, the QEMU clock/network/console gates, the guest APK baseline + opkg path, 0600 + live ubus/RPC assertions, and the negative/positive signed APK scenario that explicitly omits `--allow-untrusted`.
- No old acceptance dimension was deleted; assertions now target the new owning script.


### Package guard follow-up — 2026-12-20

A source-level assertion check against commit `a0224b84e02c1dc74455337a7510ffcabefe1ff8` found one test expectation whose text was still tied to the old standalone loop. The 60-attempt NIC wait is now embedded in the Expect command sent to the guest. The guard now checks that exact bounded condition (`test $attempt -lt 60 || break`) instead of requiring a line that no longer exists. No timing bound or runtime behavior was changed.


## Shell portability warning root-cause repair — 2026-12-20

ShellCheck's retained baseline contained two actionable cases:
- `SC2125` on package wildcard assignment in `test/openwrt-system-qemu.sh`: a glob assigned to a scalar is not expanded until a later unquoted expansion, which also relied on word-splitting. The runner now expands the matching APK/IPK wildcard directly with `set -- "$ROOT"/dist/...`, validates exactly one match, and never stores a shell glob in a variable.
- `SC2209` on `MODE=test` in `test/test-tunnel-connect.sh`: the literal is now explicitly quoted as `MODE='test'`.

The remaining retained ShellCheck findings are being separated into (a) BusyBox ash-supported extensions that POSIX-mode ShellCheck cannot model (`local`, `-nt`), (b) variables intentionally shared across sourced shell modules or indirectly assigned by OpenWrt callback APIs, and (c) genuinely actionable function-contract warnings requiring call-site audit. No ignore regex or global ShellCheck suppression was widened.


## ShellCheck follow-up — 2026-12-20

The exact-head security run `50548597580` on commit `0d760c2473f8ae117dd8ddb3c9106511cdb2c862` reported three new SC2034 warnings for `MODE`, `DEV` and `TABLE` in `test/test-tunnel-connect.sh`. These variables are intentionally read by helpers sourced into the same subshell; ShellCheck cannot resolve that dynamic source boundary. The test now explicitly references the injected settings before the helper calls (no check suppression), so the variables remain intentional and lint-visible. The same run's BusyBox-compatibility inventory reports zero new findings.


## QEMU guard and external-check outcome repair — 2026-12-20

Exact-head evidence:
- Run [50548215997](https://github.com/ysa-py/zirgozar/actions/runs/50548215997), commit `0a034e2383acddc6a109f223ed53c000cb41e511`, had `Test package` fail with 365 pass / 1 fail; source inspection isolated the remaining static guard predicate.
- The guard used `! grep -Fq -- '--allow-untrusted'` across the entire signed-install scenario. Its own explanatory comment contained that literal even though no `apk add` invocation used the flag. The assertion now rejects only an actual `apk add --allow-untrusted` command, while still requiring the positive signed install command without it.
- In the same run, the optional live-list step was `skipped` because `Test package` had already failed. The always-run reporter treated `skipped` as an impossible outcome and added a second failure. The Test package step now has an ID, and the reporter distinguishes (a) a third-party list failure, (b) a skip caused by a failed/unfinished required test (explicit WARN/NOT RUN), and (c) a genuinely unexpected skip (still an error).
- No CI check or test assertion was removed; only the signed-install guard scope and failure classification were corrected.


## AMZ-001 fix milestone — 2026-12-20

Audit finding was recorded first in commit `b4d5dc63c1bd483e5a6b7288fd524ed5052ac9ca`.

Implementation change:
- Restored file `fsync` before closing/renaming the Amnezia account state file.
- Restored containing-directory `fsync` after atomic rename, with both sync/close errors propagated.
- Restored `TestSaveAccountPrivateAndDurable`; it checks 0600 mode, stored JSON content, clean temp-file state and atomic replacement content.
- Updated PR #21 parity to record the Amnezia importer as present but previously missing this durability acceptance.

CI evidence for this product commit is pending; no claim of runtime or power-loss hardware verification is made.


## Cross-job CI outcome binding and test guard correction — 2026-12-20

Exact preceding failure:
- Run [50548993491](https://github.com/ysa-py/zirgozar/actions/runs/50548993491), commit `89fab4e1e47f70d313cc19f34fbcff0648756cef`, `Test package` remained 365/366 because the QEMU NIC-wait text assertion had two literal backslashes while the guest command has one.
- The same run's live-smoke reporter saw an empty package-test outcome because `Test package` belongs to the separate `test` job. A `steps.*` context cannot read another job's step. The reporter now uses the declared upstream `needs.test.result` job outcome; the `package-tests` step ID remains useful inside its own job.
- The NIC assertion now matches the exact one-backslash escaped shell variable in the Expect command. No functional check or timeout was removed.


## GEO-001 audit-first milestone — 2026-12-20

Comparison evidence:
- PR #21 `zgz-geo` has optional `geoip_sha256`, `geosite_sha256`, `geo_sign_key`, `geoip_sig_url`, `geosite_sig_url`, checksum/signature verification, and offline `verify`.
- PR #23 removed all of those functions and the corresponding UCI defaults; the remaining update gate validates only Xray parsing.
- The regression is recorded as High severity in `AUDIT.md` before product changes. `PARITY.md` now records the geo integrity feature as a PR21 regression.
- Backward compatibility requires empty opt-in defaults, not automatic enforcement with a missing public key. Once a key is configured, missing/invalid signature tooling or signature must fail closed.

The same current-head CI failure [50549756372](https://github.com/ysa-py/zirgozar/actions/runs/50549756372) is retained as a failed run:
- `gofmt` rejected a redundant blank line before `TestSaveAccountPrivateAndDurable` (one-line formatting-only fix required).
- The live-list reporter is within the `test` job, not a downstream job. It must use `steps.package-tests.outcome`; `needs.test.result` is undefined from within the same job and returned empty.
No QEMU test ran because the required test job failed.


## CI wiring correction — 2026-12-20

Run [50549756372](https://github.com/ysa-py/zirgozar/actions/runs/50549756372), exact source `d3d461938c49f77aab0ed5064904b5cbf30c74ff`, failed before QEMU:
- Go formatting showed only one redundant blank line before the restored Amnezia durability test. The blank line is removed; no Go code or test is changed.
- `Report live-list external dependency status` runs in the same `test` job as `Test package`, so its package outcome is a step context, not a job dependency. It now reads `steps.package-tests.outcome` (the step id is already defined in that job).


The subsequent source check confirmed the reporter already reads `steps.package-tests.outcome` from within its own `test` job. The only remaining Go formatting delta was one extra blank line before the restored durability test; this commit removes that formatting-only difference.


## GEO-001 implementation milestone — 2026-12-20

The PR #21 geo integrity capability is being restored with backward-compatible empty defaults:
- `geoip_sha256` and `geosite_sha256`: optional per-file SHA-256; a configured digest is mandatory and mismatch preserves the prior file.
- `geo_sign_key`: optional path to trusted local OpenWrt usign public key; when set, configured signature URL and signature verification become mandatory.
- `geoip_sig_url` and `geosite_sig_url`: HTTPS-only detached signature locations, bounded to 4 KiB.
- `zgz-geo verify`: checks installed hashes/signatures without network access.
- `test/test-geo-integrity.sh` exercises valid/invalid digest, detached signature, HTTPS enforcement, oversize signature and last-good preservation using fakes confined to the test directory.

This is source-level restoration plus simulated test coverage; no real release signing key or detached release signature has been provisioned, so real authenticity is NOT RUN.


### GEO-001 signature installation completion

Follow-up source review found the first port restored detached signature verification but omitted the final rename from `.sig.new` to the installed `.sig` path. The verified signature is now installed beside its geo data file, and a failed signature rename is reported as an error instead of leaving a temporary signature file silently behind. The existing last-good limitation for a filesystem failure between the data rename and signature rename remains documented; the cryptographic verification itself happens before the data rename.


## GEO-001 dual-version acceptance and rename rollback — 2026-12-20

- `zgz-geo` now stages the old data and old detached signature with same-directory renames while installing a signed replacement. If installing either the new signature or new data fails, it removes the partial new generation and restores the previous pair. It fails closed if stale rollback files from an earlier interrupted attempt already exist.
- `test/test-geo-integrity.sh` now covers geoip and geosite checksums, valid signatures for both files, missing digest tool, missing signature URL/file, missing `usign`, invalid/HTTP/oversized signatures, and injected failures at both final rename operations. Every injected installation failure checks both old data and old signature bytes and then runs offline verification.
- The QEMU host harness also serves this same test as a custom scenario; the guest runs it against the installed `/usr/libexec/zgz-geo`, not the source-tree copy. Therefore both OpenWrt 25.12.6/APK and 24.10.8/IPK acceptance paths execute the integrity tests under the guest's BusyBox shell.
- The production key and actual external detached signatures remain unconfigured; fake `usign` confirms local fail-closed logic only. A power cut between two file renames remains a documented limitation and is not claimed to be fully crash-atomic.

CI for this exact source revision has not completed yet.


## Live-list reporter failure classification — 2026-12-20

The exact run `50555556926` on commit `914976c3a005e1ddd97b775cfa378648b8249ef4` failed `Test the CI control plane` in the geo test; the live-list step was then implicitly skipped by GitHub's default `success()` condition. Its reporter incorrectly expected a non-empty package-test outcome even though a different earlier test step (the CI control plane) had failed. The reporter now records any implicit live-list skip as an explicit WARN/NOT RUN. The CI audit recognizes only this exact step name as an allowed implicit skip; other unexplained skipped steps remain failures. A regression case covers the skipped-step classification.


## CI audit syntax repair — 2026-12-20

Exact failure:
- Run [50556706956](https://github.com/ysa-py/zirgozar/actions/runs/50556706956), commit `e2bbab8f3a6e6fb35f97dbd5833a0cfe7498fd86`, failed both `Test the CI control plane` and the security Python syntax gate.
- The child diagnostics identify `.github/scripts/ci_audit.py:227`: an obsolete fragment of the former skip-reason declaration remained appended after the program's terminal `sys.exit`, creating `SyntaxError: unmatched ')'`.
- Removed only the unreachable malformed tail. The live-list implicit-skip condition was already correctly present inside `conditional_skip_reason`; the existing regression in `test/test-ci-audit.py` asserts it remains explained, while other unexplained skips still fail.


## Release workflow trigger de-duplication — 2026-12-20

- Removed `feat/**` from the `push` trigger. Feature branches with an open PR are validated by `pull_request`; master pushes and version tags retain their direct trigger.
- Concurrency now keys PR runs by PR number and non-PR runs by ref. This prevents a push and pull-request event for the same feature-branch HEAD from cancelling each other's required jobs.
- `cancel-in-progress` remains enabled for superseded commits within the same PR/ref; no tests or release gates were removed.


## Shared OpenWrt apk-tools artifact root-cause repair — 2026-12-20

Exact failure:
- Run [50558121283](https://github.com/ysa-py/zirgozar/actions/runs/50558121283), commit `25540b4d0cc9c431d4cd5a0d4830ca6e0ec64be1`, passed the `apk-tool` producer but all 29 architecture builds failed at `Verify the shared apk tool artifact`.
- Artifact `openwrt-apk-tool-25.12.6` (ID `17338451901`) was only 713 bytes. Inspection of the actual uploaded ZIP proved `apk` was a 224-byte shell wrapper which executes `../lib/ld-linux-x86-64.so.2`, preloads `../lib/runas.so`, and invokes `.apk.bin` in the same `bin` directory. The producer uploaded only that wrapper; it omitted the actual binary and all runtime libraries.
- The replacement helper `build/package-host-apk-tool.sh` packages `bin/apk`, `bin/.apk.bin` and the complete `staging_dir/host/lib` tree, preserving permissions and symlinks. It runs the relocated wrapper with `--version` before producing a tar archive and SHA-256 manifest.
- Each architecture downloads the one small runtime archive, verifies its SHA-256, extracts it preserving `bin/../lib`, asserts the wrapper, implementation, loader and preload library are present, and runs `apk --version` before any APK build.
- Added `test/test-host-apk-tool-bundle.sh` with a synthetic SDK host layout. It checks wrapper relocation, implementation, dynamic-loader and preload presence, symlink preservation, archive checksum and successful execution after extraction. The existing `test/test-package.sh` also guards the producer/consumer workflow contract.
- Earlier QEMU artifacts in run 50558121283 contain only `FAIL: ... acceptance did not start / RESULT: FAIL`; no OpenWrt guest boot/install was attempted on that run.

The GitHub Actions `download-artifact@v8` log also emits Node's `[DEP0005] Buffer()` deprecation warning inside that pinned upstream action. It is not emitted by Zirgozar source. It remains an upstream non-blocking warning unless a compatible SHA-pinned action release removes it.


### APK helper TMPDIR portability follow-up

The helper uses `set -u`; it now creates its private staging directory under the guaranteed CI `/tmp` instead of reading `TMPDIR` when that environment variable may be unset. The fixture explicitly runs the helper with `TMPDIR` removed, so this path is regression-tested.


## Authenticated native-language release metadata check — 2026-12-20

Exact failure:
- Run [50560686321](https://github.com/ysa-py/zirgozar/actions/runs/50560686321), commit `6050c3545dd5b6db8f9f2f4485cc382d74618aa9`, passed the security job but stopped at `Prepare native DNS translation checks`.
- `build/verify-github-release-asset.py` calls GitHub release metadata API for SagerNet/sing-box v1.14.8. The step downloaded the asset but its metadata lookup failed with `could not retrieve release asset metadata from GitHub`, because this consumer did not inherit `GH_TOKEN`.
- Added the repository's read-only `github.token` to that exact step only. It is not exposed to the whole test job or unrelated scripts. The token is not printed, passed in argv, or written to artifacts.
- The native-language diagnostics upload had no files because its producer step stopped before creating the report; no warning inventory result exists for this run.


## APK metadata validation pipeline root-cause repair — 2026-12-20

Exact failure:
- Run [50561210432](https://github.com/ysa-py/zirgozar/actions/runs/50561210432), source commit `5688454b0a22a404aebc823e1505f4ebaeeba666`, passed the test and security jobs, built the new shared APK runtime, and all architecture jobs reached `Verify the packages`.
- The APK itself passed cryptographic verification. Its actual `adbdump` output contained all required fields: `name: zirgozar`, `version: 5.9.19-r2`, and `arch: x86_64`.
- The verifier used `printf '%s\\n' "$metadata" | grep -Eq ...` under `set -o pipefail`. Because grep returned immediately after matching the early `name:` line, printf received SIGPIPE while writing the remaining large metadata block. `pipefail` marked the pipeline failed, and the script incorrectly reported the field as missing.
- Replaced the pipeline with Bash here-string input (`grep -Eq "$pattern" <<< "$metadata"`), which scans the stored metadata without a producer pipe or SIGPIPE.
- Added a regression guard and a 2 MiB metadata fixture that runs all three field checks under `bash -euo pipefail`. It also rejects reintroduction of the vulnerable pipeline.

The previous run's OpenWrt 25.12.6 and 24.10.8 summary artifacts contain only the required start-failure placeholders and `RESULT: FAIL`; no QEMU boot/install occurred because package verification failed before the guest step.
