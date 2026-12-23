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


---

## 2026-12-20 milestone — deterministic Go toolchains

- Audit-first commit: `dddd26c98b4f87da75b1c2118a2b3dad0512b2a4` (current-head findings appended to `AUDIT.md` before product/CI edits).
- Regression-test commit: `37ce7c3ce5994af2f9abb39b6da8f67de151d15c` adds `test/test-release-toolchain-pins.py`.
- CI correction commit: `669077032e2ec7ef1bd423320046693255775565` pins the two general setup-go jobs to Go `1.26.12`, preserves the separately constrained ARM/Psiphon Go `1.22.10`, and runs the new guard in the release workflow.
- New regression test: `test/test-release-toolchain-pins.py`; exact-head CI result is pending at this milestone. No pass is claimed until GitHub Actions completes.
- Current source branch: `fix/zirgozar-pr22-production-completion`; expected HEAD after this status update: this documentation commit.
- PR #21/#22/#23 remain OPEN and unmerged. PR #22 is an ancestor of PR #23 (158 ahead / 0 behind at the pre-change head); PR #23 is 164 ahead / 0 behind master at the pre-change head.
- Exact-head CI before these three commits (head `6e284f8fc259f5707f620514d5bc2e083f994206`): all seven workflows completed SUCCESS; Build and release packages run `50537650343` had successful test/security/live-smoke and all listed architecture build jobs. This is historical evidence for that head, not evidence for the new commits.
- Remaining immediate work: verify exact-head CI for the Go pin; pin and hash-verify downloaded Xray/sing-box/patterniha/lx assets; replace moving geo-data branch with immutable inputs and verified hashes; remove duplicate push/PR execution; complete OpenWrt 24.10 IPK/opkg QEMU coverage.
- Critical release blocker unchanged: no permitted router-side data plane or real TCP/UDP/DNS forwarding/leak proof. Real GitHub App consent and physical Gale/IPQ4019 acceptance are also outstanding.
- Release decision: **NOT_PRODUCTION_READY**.

No PR was merged or closed, no branch was deleted, no force-push was used, and `master` was not modified.

---

## 2026-12-20 milestone — exact-head package-test failure reproduced

- Audit-first milestone committed as `4db760c1de213d1ea8cb12551a7101f74befdfb6`; the current PR #23 head at that audit point was `1432ab7399010eec7480f76e7aa2a65506ba1aba`.
- Live failure: Build and release packages run [50577494193](https://github.com/ysa-py/zirgozar/actions/runs/50577494193), job `test` ID `156063047323`. `Test package` failed with **365 passed, 1 failed** at the static System-QEMU source-contract check; downstream package-install/QEMU and build jobs were skipped. This run did not execute QEMU.
- Root cause recorded as CI-005 in `AUDIT.md`: test expectations still require literal APK filename / HTTP-port commands and an obsolete `UCI_CONFIG_PERMS` assignment, while the actual QEMU guest script is parameterized by `PACKAGE_NAME` and `HTTP_PORT`.
- OWRT-003 records the missing diagnostic for the mode-0600 check. The QEMU network-interface guard is already present; no duplicate change is planned.
- Six sibling PR workflows for parent `1432ab7...` passed: runner, Go, parser fuzzing, CodeQL, Rust Brain and coverage. They do not override the failed package workflow.
- In progress: update the stale static contract assertions without removing behavioral checks; add the fail-closed permission diagnostic; re-run the package test and QEMU acceptance on a new exact head.
- No PR was merged or closed, no branch deleted, no force-push used, and `master` was not modified.
- Release decision remains **NOT_PRODUCTION_READY**: the policy-compliant router data plane, live owner-authorized GitHub App verification, real-network forwarding/leak/failover and physical Gale/IPQ4019 acceptance remain incomplete.

## 2026-12-20 milestone — CI-005 regression contract corrected

- Test-only correction committed as `66d0b203adfa3a0561ea29460bc2f4d9dc8f3a31`.
- `test/test-package.sh` now checks the active QEMU contract: generated `PACKAGE_NAME`, runtime `HTTP_PORT` download, variable APK path and IPK/opkg path. It no longer requires obsolete hardcoded `/tmp/zirgozar.apk` command strings or the retired `UCI_CONFIG_PERMS` output.
- Existing checks for x86_64 workflow gating, pinned OpenWrt image and SHA-256, network/interface failure guard, 0600 UCI mode, QEMU readiness markers, rpcd recovery, JSON health/version validation and prohibition of direct `rpcd reload` remain in place.
- Exact-head test run is pending; this commit does not claim the release workflow is green. Next: add the explicit observed-vs-expected UCI permission diagnostic (OWRT-003), then inspect the new CI results.

## 2026-12-20 milestone — OWRT-003 QEMU diagnostics corrected

- Runtime QEMU change committed as `94d228b74d807cf68043bff66c6e73cb7816b732`.
- The guest still requires the exact `-rw-------` mode for `/etc/config/zirgozar_gt_rotate`; on failure it now reports the observed permission string and expected mode before exiting non-zero.
- The package-test static contract now checks this diagnostic. The network-interface guard was already present and remains unchanged.
- Exact-head CI is pending; QEMU/guest behavior is not claimed PASS until the new release workflow reaches the real guest step and its result is inspected.

## 2026-12-20 milestone — OWRT-004 dual-format QEMU audit

- Audit entry committed as `82086265985b0285e649b9a8231e11405b7d8d05`.
- The current QEMU harness supports OpenWrt 25.12.6/APK and 24.10.8/IPK, and emits a per-version `summary.txt`; the release workflow currently runs only the former and uploads no per-version QEMU evidence.
- The 24.10.8 ext4-combined x86/64 image digest already present in the harness was matched against the official OpenWrt image index. The test code will reuse that exact digest.
- The APK build step creates `dist/zirgozar-build.pem` from the exact signing key used for the APK (ephemeral test key on non-release PR builds, configured release key when publishing). The QEMU signed-path test can therefore use the matching public key without introducing a new secret.
- In progress: wire both guest paths and separate `openwrt-test-<version>` artifacts into the existing `release.yml` workflow, then assert the workflow contract in the package suite.

---

## 2026-12-20 milestone — OWRT-004 dual-format QEMU acceptance wired

- Updated `.github/workflows/release.yml` to run the existing 25.12.6 APK QEMU path with both the baseline untrusted install and the matching signed reinstall, using the public key generated from the same package-signing key.
- Added the 24.10.8 x86_64 IPK/opkg QEMU path, reusing packages built in this same matrix job and the already checksum-pinned official image.
- Added separate `openwrt-test-25.12.6` and `openwrt-test-24.10.8` artifact uploads. Each path points to the harness's version-specific summary/log directory; uploads run after failed guest tests as well.
- Added a stable `normalize` step ID so the IPK QEMU check can still execute after an APK QEMU failure, but only when package normalization succeeded. No second workflow was introduced.
- Extended `test/test-package.sh` to require both version steps, signed APK mode, the matching public key, version-specific artifact names, summary output contract and the pinned 24.10.8 image digest.
- Source/CI validation is pending on this commit; neither QEMU version is marked PASS until the exact-head guest jobs and artifact contents are inspected.

## 2026-12-20 milestone — CI-004 duplicate package matrix confirmed

- At parent `370d6cd39e88da75aded9c8c2ebe3fc99cdfcf53`, identical-source heavy Build/Release runs were observed for PR event `50578769531` and push event `50578767472`; both were queued for the same SHA.
- Audit evidence and root cause were committed first in `6a8be10c7554f5cca6f2f37bc5e24bf596c89f62`.
- Planned correction: trigger release builds on pushes to `master` and `v*` tags, pull requests targeting `master`, and manual dispatch. This keeps PR validation and release/tag/manual workflows while preventing each PR-branch push from scheduling a second full package matrix.
- A regression assertion will run in the existing `Test the CI control plane` step; no separate workflow is being introduced.

---

## 2026-12-20 milestone — CI-004 duplicate package-matrix trigger corrected

- `.github/workflows/release.yml` now runs package builds on pushes to `master`, version tags `v*`, pull requests targeting `master`, and explicit `workflow_dispatch`.
- Feature-branch pushes no longer independently trigger a second expensive release matrix when the pull_request event already validates that branch. Tag publication and manual release/test controls remain available.
- Extended the existing `test/test-release-toolchain-pins.py` CI control-plane gate to parse/verify the trigger lists as well as exact Go versions; it requires exactly master for push and PR branches, retains `v*` tags and requires manual dispatch.
- The release workflow already invokes this script in `Test the CI control plane`, so no second pipeline or new dependency was added.
- This change prevents future duplicate feature push + PR runs; it does not cancel or alter existing queued/running runs. Those are reported separately.
- Exact-head CI is pending; no pass is claimed until the workflow runs.

## CI-004 regression-test parser correction

- The first CI-004 test implementation used over-escaped raw-regex patterns for YAML newlines and whitespace. The error was caught by source review before treating any run as passing.
- Corrected the parser patterns to match actual newline/whitespace characters while retaining the exact trigger contract checks. The current head's CI run will be the first authoritative execution of this revised guard.

## 2026-12-20 milestone — WARN-001 targeted AWK issues fixed

- Refactored the parser query lookup into a two-argument default wrapper (`qs`) and an explicit three-argument `qs_mode`; every form-decoding call now passes its mode explicitly. Normal query calls no longer read a missing optional AWK argument.
- Added an empty-string fast return to `jraw` before calling `substr`.
- Extended `build/check-native-languages.py` so the same existing native-language CI step fails if either exact gawk diagnostic reappears. The rest of `gawk --lint` remains visible and unsuppressed.
- Validation still pending on the exact new PR head. WARN-002 (intentional local-parameter shadow diagnostics) and WARN-003 (unset optional command-line mode flags) remain explicitly classified in `AUDIT.md`; they have not been claimed fixed.

## 2026-12-20 milestone — CI-006 stale-run concurrency root cause

- At current PR ref, `release.yml` concurrency includes the commit SHA. This creates a separate group for each commit on the same PR merge ref, so `cancel-in-progress: true` cannot coalesce stale queued revisions.
- Audit finding CI-006 was committed before source modification as `bc6493000cada5f3182147776bf57001d73f9896`.
- Planned correction removes only the commit SHA from the concurrency group and retains a unique run-ID suffix for manual dispatch, preserving manual/automatic isolation.

## 2026-12-20 milestone — CI-006 concurrency coalescing implemented

- Removed `github.sha` from the release workflow concurrency group. Runs for successive revisions of the same PR/ref now share a group and the existing `cancel-in-progress: true` policy can cancel superseded work.
- Manual dispatch still receives a unique `github.run_id` suffix, so a manual run is not cancelled by automatic push/PR runs and vice versa.
- Extended the existing release CI-control test to require the exact concurrency expression and forbid `github.sha` in the group. This remains part of `Test the CI control plane`.
- Exact-head CI is pending; cancellation behavior has not been claimed as live-tested yet.

## CI-006 regression-test regex correction

- Re-inspection found the new concurrency test's whitespace regex was over-escaped and would look for a literal backslash-s. Corrected it to match actual YAML whitespace. This is a test-only correction; the workflow concurrency expression is unchanged.
- The current exact-head Actions run is the first authoritative run for the corrected policy assertion.

## 2026-12-20 milestone — DNS-001 encrypted DNS failure reproduced

- Current PR #23 head at investigation: `d0a75e7a15f262e59fcba3e92b368dc76869d73c`; PR #23 remains OPEN / unmerged.
- Run [50579482250](https://github.com/ysa-py/zirgozar/actions/runs/50579482250), job `test` / `156074658815`, failed only at `Test encrypted-dns` after 46 passes and 1 failure. The exact assertion reports that `poisoned.encrypted.example.net` received an answer containing the prohibited address.
- Sing-box in that job is the official `1.14.8` binary. The immediately preceding authenticated TLS DNS query succeeds and traverses the SOCKS proxy.
- `AUDIT.md` records DNS-001. In progress: strengthen the generated-config contract and failure diagnostics without weakening the poison check. No DNS product-code fix or PASS claim has been made yet.
- `security / source-security` in the same run completed SUCCESS; `release-gate` was cancelled, build and live-smoke were skipped, and `ci-summary` was still queued at the last check.
- Release decision remains **NOT_PRODUCTION_READY**.

## 2026-12-20 milestone — DNS-001 response-filter contract and diagnostics strengthened

- `test/test-encrypted-dns.sh` now requires the actual Sing-box 1.14+ response-filter rule sequence: `evaluate(dns-remote)`, `match_response:true + ip_cidr=10.10.34.0/24`, `predefined SERVFAIL`, and `respond`. It also requires `dns.final=dns-remote` and no legacy inverted-IP filter for the same range.
- `test/test-encrypted-dns-live.py` now decodes DNS RCODE, flags, record counts and A/AAAA answers when the poison assertion fails; it includes the raw fixture response and last 100 lines of the per-test core log. It prints the exact DNS rule list for poisoned/mixed Sing-box tests and enables debug logs only for those synthetic cases.
- The poison assertion is unchanged in strength: the prohibited address must not appear anywhere after the DNS question section. The expected behavior for native Sing-box remains fail-closed; the mixed answer is still rejected.
- Exact-head CI is pending; this is test/diagnostic hardening, not a claimed product fix.

- Diagnostic formatting follow-up: the Sing-box log excerpt now uses real newline separators in the assertion text (rather than literal backslash-n characters). No test condition changed.

## 2026-12-20 milestone — DNS-001 differential core-vs-generated-config test

- Added an independent minimal Sing-box reference configuration using the same synthetic TLS resolver, proxy, DNS inbound and blocked CIDR but only three ordered rules: `evaluate(dns-remote)`, `match_response/ip_cidr → predefined SERVFAIL`, and `respond`.
- The live suite now runs that reference before the full generated Zirgozar DNS config. This isolates a Sing-box core/runtime behavior from a translator-generated configuration issue.
- Poisoned and mixed native Sing-box queries now require an actual DNS SERVFAIL RCODE (2); a timeout is no longer accepted as a successful fail-closed result. The original prohibited-address check also remains.
- Exact-head CI is pending; root cause remains open until the reference and generated cases are observed separately.

- Sing-box version check: official 1.14.10 exists, but upstream v1.14.8→v1.14.10 did not change DNS response matching or the DNS rule walker; only RCODE error classification changed in `dns/client.go`. No version bump was made without evidence that it fixes this NOERROR response-filter failure.

## 2026-12-20 milestone — DNS-001 live regression now passes; QEMU/CI summary defects audited

- On the exact HEAD `a83e3ba7f726716d7c6ee550535c3da57dc1fe33`, the test job completed SUCCESS. The encrypted-DNS suite reported `47 passed, 0 failed`: both the minimal Sing-box reference config and the full Zirgozar-generated config returned an actual SERVFAIL for the poisoned and mixed synthetic answers. The byte-level poison assertion stayed enabled. This is a passing live regression on this run; the earlier one-off failure was not reproduced, and no product DNS translator change is being claimed.
- `security / source-security` and `live-smoke` completed SUCCESS.
- 29 of 30 architecture builds succeeded. The only failed matrix build was x86_64, in the two System-QEMU acceptance paths.
- QEMU-001: downloaded acceptance artifacts were inspected. The 25.12.6 serial log shows the clock marker emitted literally as `QEMU_CLOCK_READY=$?`, followed by the 600-second expect timeout; the guest never reached network/setup or its smoke script. The 24.10.8 path stopped before QEMU because GNU gzip returned 2 for the exact `decompression OK, trailing garbage ignored` warning after the pinned archive's SHA-256 had passed. Its artifact contains no serial console log.
- CI-007: ci-summary's skipped-step allow-list covered only the 25.12.6 QEMU boot step; it omitted the 24.10.8 boot step and both x86_64-only evidence-upload steps, explaining the false skip errors on non-x86_64 architecture jobs.
- Release remains NOT_PRODUCTION_READY until both QEMU installs complete and the current-head CI summary passes.

## 2026-12-20 milestone — QEMU and CI skip-audit code fixes committed

- Fixed the Expect/Tcl command construction: clock, network and guest-smoke commands now use explicit numeric sentinels, braced shell blocks and a `format` insertion for the HTTP port. Shell `$?` no longer passes through double escaping.
- Added a testable decompression helper. It accepts gzip exit code 2 only when stderr contains the exact complete-stream/trailing-garbage diagnostic, after the pinned archive SHA-256 check; it then requires a non-empty image and successful `qemu-img info -f raw`. Corrupt/truncated inputs remain failures.
- Suppressed only transient host HTTP readiness-probe noise and added an early check that the host package server has not exited.
- Fixed CI-007's allow-list for all four x86_64-only QEMU/evidence steps. They are explained as NOT APPLICABLE on other architectures; they remain mandatory on x86_64.
- Added `test/test-openwrt-qemu.py` and extended `test/test-ci-audit.py`; both are now run in the CI control-plane test step.
- Exact-head CI is pending; no QEMU install PASS is claimed until both guest acceptance scripts finish and upload their complete evidence.

- Follow-up marker hardening: Expect matches numeric clock/network/smoke markers that are generated at runtime with `printf`; those values no longer appear literally in the echoed command text. This prevents a false positive where a terminal echo could satisfy the marker before the shell command actually ran.

## 2026-12-20 milestone — QEMU-002 and IPK-001 reproduced from exact-head acceptance artifacts

- Exact HEAD `cee474403686a6f272826cc88c5171ea8d0e4416`; run [50588246866](https://github.com/ysa-py/zirgozar/actions/runs/50588246866), x86_64 job [156099084286](https://github.com/ysa-py/zirgozar/actions/runs/50588246866/job/156099084286).
- Test, security and live-smoke jobs succeeded; 29 of 30 architecture builds succeeded. The only build failure was x86_64 system-QEMU acceptance.
- QEMU 25.12.6 artifact 17350289033 proves the boot, network, download, APK baseline install and rpcd health all pass; signed reinstall fails only because `install -m` is absent from the BusyBox guest (exit 127).
- QEMU 24.10.8 artifact 17351336301 proves boot, network, IPK download and official feed refresh pass; opkg then fails while resolving the direct `dnsmasq-full` dependency against the image's already-installed `dnsmasq` due overlapping package-owned files.
- The existing `install_dnsmasq_full` helper already implements safe opkg replacement with download-before-remove, rollback, and user configuration preservation. The package transaction order currently prevents that helper from being reached.
- Audit findings QEMU-002 and IPK-001 are now recorded. No installation fix is claimed until both guest acceptance tests pass on a new exact HEAD.
- Release remains **NOT_PRODUCTION_READY**.

## 2026-12-20 milestone — QEMU smoke portability and first-boot dnsmasq migration implemented

- Replaced the guest's GNU-only `install -m 0644` call with BusyBox-compatible `mkdir -p`, `cp` and `chmod 0644`.
- Changed the package transaction's direct prerequisite from `dnsmasq-full` to the compatible `dnsmasq` provider. The existing `zgz-deps install` path still requires `dnsmasq-full` and uses the download-before-remove, rollback and config-preserving replacement helper.
- Added `zirgozar-deps.init` at boot order S94. It waits for a usable uplink and invokes the package dependency transaction after the original package-manager transaction has ended. The main tunnel service remains S95 and now refuses to start while `dnsmasq-full` is absent.
- Enabled/disabled the bootstrap service through both package hooks and added it to both the OpenWrt Makefile and standalone APK/IPK staging builder.
- The QEMU guest acceptance script now runs the S94 service, verifies `dnsmasq-full` on both apk/opkg, and on opkg also verifies that the conflicting stock `dnsmasq` package no longer owns the provider.
- Added source/package-control regression assertions for BusyBox portability, package dependency metadata, bootstrap staging/order and the actual IPK control archive. Bumped synchronized package/UI revisions to `5.9.19-r3`.
- Exact-head CI is pending; neither QEMU install is claimed fixed until both OpenWrt guest runs and their evidence artifacts pass.

## 2026-12-20 milestone — PR HEAD f344990: four checks in screenshot independently audited

- Live PR #23 remains OPEN / unmerged on `f3449901c2e1a6c3e611362950a04cd7c73ae088`.
- Run [50591152360](https://github.com/ysa-py/zirgozar/actions/runs/50591152360) has two primary source failures: test job 156105328169 and security job 156105327885. `ci-summary` job 156105926935 is correctly red as a consequence; 0/30 architecture builds ran because mandatory prerequisites failed.
- CI-009: three CI-control assertions share one cause: the release tree is version 5.9.19-r3 but the repository only has matching r1/r2 notes. Add the r3 Persian/English pair; do not weaken the release gate.
- BUSYBOX-001: the only two new BusyBox warnings are SC2034 for S94/S11 in the new rc.common init script; those variables are init metadata consumed externally.
- RUST-001: the aarch64 optional Brain test has 153 passes and one failure; the spawn error is hidden as a generic "binary could not be started". Preserve the exact error kind and reproduce before modifying concurrency.
- No changes to product/test source have been made for these three findings before recording them here.
- Release remains **NOT_PRODUCTION_READY**.

## 2026-12-20 milestone — release notes, rc.common lint and Rust spawn diagnostics implemented

- Added the Persian and English release notes for exact package revision `v5.9.19-r3`; `build/release-notes.sh` now has the required pair for the version declared in `build/packages.inc.sh`.
- Exported only the two rc.common service metadata variables `START=94` and `STOP=11`, which are read by the init launcher outside the script's static scope. Package regression assertions verify the exact exported values and that the main service remains S95. No warning baseline or ShellCheck gate was changed.
- Rust `run_bounded` now reports only the OS error kind on spawn failure. Adapter detection preserves that cause in the Unsupported detail and correctly reports the executable path as present even when its interpreter cannot be launched.
- Added a Rust regression test for an executable shell file with a deliberately missing interpreter; it requires `spawn failed: NotFound`. This does not claim that the AArch64 runner failure is resolved until the next exact-head run reports its real spawn cause and the complete Rust matrix passes.
- Next: run release-note/CI-control tests, BusyBox warning inventory, and the native AArch64 Rust gate; then continue through the test, QEMU and full 30-architecture matrix.

- Rustfmt follow-up: the first exact-head CI attempt correctly stopped the Rust jobs at formatting validation before compiling/running tests. The single newly-added multi-line assertion is now formatted to the pinned Rustfmt output. No assertion, test scope or product behavior changed; Rust tests must run again before the AArch64 spawn diagnostic can be evaluated.

- Rust target portability follow-up: the first diagnostic run showed the OS message text varies across libc/targets (`entity not found` versus a named kind), while the regression asserted one display string. The implementation and regression now use the stable `Debug` name of `std::io::ErrorKind` (for example `NotFound`) rather than localized/platform-specific display text. No test was removed or relaxed to accept arbitrary failures.

## 2026-12-20 milestone — CI-010 migration-test order defect isolated on current matrix

- Exact HEAD `7570e8263e3a2f00d017861bbaaa5b763442d9d5`; run [50592584359](https://github.com/ysa-py/zirgozar/actions/runs/50592584359) passed test, security, live-smoke, CodeQL, Go, fuzz, coverage and all three Rust targets. The 30-architecture build matrix then reported 10 failures at `Verify unified package migration`.
- Affected jobs share one traceback: `test/test-unified-packages.py:106`, `APK omits the automatic dependency bootstrap`.
- Root cause: the test installs an intentionally old fixture containing only the old config, then checks for the new dependency init before installing/upgrading the new `main_apk`. The package staging builder `stage_zgz` and Makefile already include the bootstrap; the IPK archive acceptance assertion also checks it.
- Finding CI-010 is recorded before modifying the test. Planned correction: assert the init script only after the actual main APK upgrade, require executable mode, and keep the old fixture minimal.
- Release remains **NOT_PRODUCTION_READY** until the corrected matrix and both QEMU installs pass.

- CI-010 test correction: the legacy APK fixture is explicitly required not to contain the r3 bootstrap. The test verifies `zirgozar-deps` only after upgrading to the real current APK, and requires the installed service to be executable. The IPK archive payload assertion remains unchanged. This tests old-to-current migration at the correct state boundary rather than weakening the requirement.

## 2026-12-23 milestone — log redaction (LOG-001) and route admission (ADM-001) implemented

- **LOG-001 (audit item D1) — fixed.** `zgz-nodes` logged a subscription URL verbatim, so a token in the userinfo, path or query landed in `/tmp/log/zirgozar.log` — the file `zirgozar log` and any support bundle show. Added `url_authority` / `url_safe` / `url_redact` to `zgz-common.sh` and used them at every address-logging site (`zgz-nodes`, `zgz-common.sh` download and kernel-repository diagnostics, `zgz-cores`, `zgz-geo`). The fix is scoped to **secrets**; the alleged `203.0.113.77 → 203.x.x.77` IP masking does not exist here and was **not** introduced — it would be an unrequested behaviour change and would break `test/test-profile-monitor.sh`'s egress-address assertion.
- **ADM-001 (audit item R2) — fixed.** `route_enter` had no failure path and `route_leave` always returned 0, so a route whose probes passed was reported as admitted even when the core never accepted the outbound, and `dns_gate_follow` opened client DNS from that same report. Both helpers now return real status, `tick_route` gates `eligible` on an observed admission (`TRAFFIC_VERIFIED && _adm`), quarantine recovery is gated on the core taking the route back, refusals are emitted as events, and the DNS gate additionally requires an installed core with a distinct reason when it has none. With no core installed, behaviour is unchanged — which is what `test/test-profile-monitor.sh` depends on.
- **Topology A and B (audit item AETH-001) — no port mapping changed.** Both profiles were dumped and are symmetric; Profile B was missing the listener-uniqueness and upstream assertions Profile A already had, and now has them. Reproduction of the reported *Psiphon reverse + Tor chain produces no usable sites* failure still needs the real Aether 2.4.0 binary, which cannot be downloaded in this sandbox, so **AETH-001 stays OPEN / BLOCKED** and is documented in `docs/psiphon-tor-topology.md`. The audit's own instruction — do not change port mapping by guess — is followed.
- **Audit items D2, D3, D4, D5 — no change, with reasons recorded in `AUDIT.md`.** D2's claimed backoff sequence does not exist; D3's alleged functions do not exist; D4 is rejected on the source; D5's duplicate-ID claim is false (55 unique `GT-###` rows).
- **New regressions:** `test/test-log-redaction.sh` (29 checks) and `test/test-profile-admission.sh` (39 checks), both wired into `test/run.sh` and into `.github/workflows/release.yml` with check-count floors. Both were run against the **pre-fix** sources as well: 26/29 and 12/39 failures respectively, so neither is a test that passes either way.
- **Full suite after all changes:** `sh test/run.sh` — **2266 assertions passed, 0 failed, 17 skip lines, 61 summary blocks, exit 0** (`.arena-artifacts/run-after.log`). Same environment as the pre-change baseline `.arena-artifacts/run-ucode.log` (2194 passed / 0 failed / 17 skips); the +72 is 39 + 29 new checks, 2 new Profile B checks, and `test-package.sh` enumerating the two new test files. ShellCheck error severity clean; `build/check-shell-warnings.py` reports **0 new** warning findings for both the POSIX and BusyBox passes; `test/test-warning-policy.py` passes.
- **Packages:** `dist/zirgozar_5.9.19-r3_arm_cortex-a7_neon-vfpv4.ipk` and `dist/luci-app-zirgozar_5.9.19-r3_all.ipk` rebuilt after the fixes; the payload was unpacked and the redaction helpers and the admission reason strings verified present inside it. **APK remains BLOCKED** — the OpenWrt SDK host is unreachable from this sandbox.
- Release remains **NOT_PRODUCTION_READY**: no real-network, real-Aether, real-Tor/Psiphon or AC-1304 hardware evidence exists.
