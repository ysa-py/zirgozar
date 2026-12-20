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

## Live resume checkpoint — 2026-12-20 (PR #23 audit branch)

**Primary PR #23 snapshot:** 6e284f8fc259f5707f620514d5bc2e083f994206 on fix/zirgozar-pr22-production-completion, OPEN / unmerged.
**Working branch:** feat/zirgozar-pr23-production-audit-20261220; created directly from PR #23 HEAD.
**Latest working commit:** 4e5f600e3091c73b1dc41c35d776a5cd2101c1d0 — docs(audit): record current PR23 root-cause findings.
PR #23's branch, PR #21, PR #22 and master have not been modified.

### Live PR and ancestry check

| Comparison | Ahead | Behind | Merge base |
|---|---:|---:|---|
| PR #22 HEAD → PR #23 HEAD | 158 | 0 | PR #22 HEAD 287f6abeffbc3828ce2617a9e65dbac4dac91d28 |
| PR #21 HEAD → PR #23 HEAD | 164 | 30 | master dbe4b51b052d44e7571cf0cecf862f0f5d6af60a |
| master → PR #23 HEAD | 164 | 0 | master |

PRs #21, #22 and #23 are all OPEN / unmerged. PR #22 ancestry is intact. PR #21 semantic parity is still a separate task; ancestry alone is not feature parity. No merge, close, force-push, branch deletion or direct master change was performed.

### Exact-head PR CI at 6e284f8

All seven workflows returned completed/success for this exact source SHA:

| Workflow | Run | Conclusion |
|---|---:|---|
| Build and release packages | [50537650343](https://github.com/ysa-py/zirgozar/actions/runs/50537650343) | SUCCESS |
| GitHub Tunnel runner tests | [50537650357](https://github.com/ysa-py/zirgozar/actions/runs/50537650357) | SUCCESS |
| Go helper gates | [50537650280](https://github.com/ysa-py/zirgozar/actions/runs/50537650280) | SUCCESS |
| Parser fuzzing | [50537650286](https://github.com/ysa-py/zirgozar/actions/runs/50537650286) | SUCCESS |
| Optional Rust brain gates | [50537650267](https://github.com/ysa-py/zirgozar/actions/runs/50537650267) | SUCCESS |
| CodeQL | [50537650271](https://github.com/ysa-py/zirgozar/actions/runs/50537650271) | SUCCESS |
| Test coverage | [50537650274](https://github.com/ysa-py/zirgozar/actions/runs/50537650274) | SUCCESS |

The package run's artifact list does not contain openwrt-test-25.12.6, openwrt-test-24.10.8, or summary.txt. Its current package job list endpoint returns only the first page; I do not attribute an uninspected job ID or guest summary to this run. The last independently recorded System-QEMU PASS is the prior exact source snapshot 65ae338f821754dd7f24826b2c0873ac71dee8c9, run [50531336778](https://github.com/ysa-py/zirgozar/actions/runs/50531336778), x86_64 / OpenWrt 25.12.6 / APK only. It is not a two-version acceptance result.

### Done

- Retrieved live metadata for PR #21/#22/#23 and compared ancestry.
- Read the required release workflow, QEMU script, audit script, STATUS, TEST-REPORT, production acceptance and release evidence files from the exact PR #23 HEAD.
- Inspected the Aether mode launcher and its existing pair-order test.
- Created a non-destructive feat/* branch from exact PR #23 HEAD.
- Committed the current-head source audit addendum as the branch's first commit. Existing historical AUDIT content was preserved; its physical measurements were not treated as freshly verified.

### In progress

- Refresh the parity matrix and assumptions from live source.
- Repair CI evidence contract and missing OpenWrt 24.10 opkg coverage.
- Pin toolchain and external build inputs only where trusted upstream digests can be verified.
- Remove root-cause error masking and add a prohibited-stub scanner without excluding production paths or weakening existing tests.

### Next

1. Commit PARITY.md and ASSUMPTIONS.md with a current PR ancestry/feature snapshot.
2. Modify the existing single release workflow (no duplicate workflow) and existing System-QEMU script.
3. Add signed APK and IPK/opkg test cases plus version-scoped summary.txt artifacts.
4. Trigger the new branch's CI; capture exact run URLs, artifacts and verbatim summaries.
5. Continue only on evidence-backed source findings. Keep the data plane NOT DONE until a separately authorized provider permits it.

### Blockers that remain

- **GitHub owner verification:** no App consent, owner-provided App credentials or live provisioning/revocation performed.
- **Tunnel data plane:** no permitted router-side endpoint adapter, authenticated transport, traffic forwarding or independent TCP/UDP/DNS egress. Do not revive persistent GitHub-hosted user-traffic relays or use account rotation to bypass policy/limits.
- **Aether mode symptom:** reverse+chain real egress not reproduced; current tests use an argv-recording stand-in. Root cause remains UNCONFIRMED.
- **Hardware:** no current hashed output from Google WiFi AC-1304 / IPQ4019. HARDWARE-PENDING.
- **Real network / Iranian DPI:** no packet capture or owner-authorized live network test. NOT RUN.

Release remains NOT_PRODUCTION_READY.
