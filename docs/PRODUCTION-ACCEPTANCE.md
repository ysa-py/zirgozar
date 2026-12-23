# Production acceptance gates

Date: 2026-12-19 UTC  
Current engineering branch: fix/zirgozar-pr22-production-completion

This document defines acceptance from evidence, not intent. A compiled binary, mock GitHub response, successful workflow dispatch, or process presence is not proof of a functioning VPN.

## Acceptance matrix

| Gate | Required evidence | Current status | Reason / next proof |
|---|---|---|---|
| PR #22 history preservation | Live ancestry compare | IMPLEMENTED | Live comparison at evidence snapshot 81b25308e14edf5682692ba89df22d5ccb5a357e: PR #23 is 92 commits ahead and zero behind PR #22; PR #22 HEAD is the merge base. |
| PR #21 feature parity | Source-level matrix and regression tests | PARTIAL / BLOCKED | Multi-path manager and connectivity command are reimplemented. A constrained zgz-gt-provision compatibility shim now covers Device Flow start, migration of valid pending GitHub App Device Flow state, account-scoped poll/refresh, PAT import, provisioning and connectivity. Remote authorization revocation remains missing; Actions-secret refresh is intentionally retired. |
| GitHub App Device Flow | Device flow test plus explicit owner consent | MOCK_GITHUB_VERIFIED / REAL_GITHUB_VERIFIED: BLOCKED | Local fake-server tests pass historically; no live owner authorization was performed. |
| Stable account identity | GitHub numeric ID check and duplicate prevention | MOCK_GITHUB_VERIFIED | Live owner/account identity has not been exercised. |
| Private repository provisioning | Actual owner-authorized API create/discover, ownership and visibility proof | MOCK_GITHUB_VERIFIED / REAL_GITHUB_VERIFIED: BLOCKED | No live GitHub App authorization. |
| Managed file publication | Contents API write with blob SHA and owner workflow preservation | MOCK_GITHUB_VERIFIED | No live repository operation executed. |
| Actions secret/variables | Correct per-repo encryption and preservation | MOCK_GITHUB_VERIFIED | App mode does not require legacy PAT pool secret; real permission scopes not exercised. |
| Workflow correlation | Exact request ID, branch, run, jobs and named step | MOCK_GITHUB_VERIFIED | Real workflow dispatch/result not observed. |
| Queue persistence/recovery | Locking, atomic writes, reboot/process restart tests on OpenWrt | UNIT_TESTED / MOCK_VERIFIED | Host tests exist; target filesystem/reboot lifecycle not tested. |
| Multi-path GitHub API transport | Independent direct/proxy/VPN/interface health, scores, cooldown, hysteresis, recovery | IMPLEMENTED / NOT_TESTED ON FINAL HEAD | Restored in tools/gtcrypto/connectivity.go; regression tests are present. CI for the latest evidence head 0c8a5ecf7eaadead48fa8f78916d6dcd1ef0a197 was queued at the time of this update. |
| Router session acquisition client | Authenticated TLS client, envelope retrieval, bounds, expiry, retries | NOT_TESTED / MISSING | No production router-side session-fetch client is present. |
| Session cryptography | Independent X25519/HKDF/AES-GCM vector and negative tests | UNIT_TESTED | This validates envelope primitives only, not a tunnel. |
| Durable replay state | Persistent nonce/request reservation and crash-safe state machine | NOT_TESTED / MISSING | No complete deployable client protocol exists. |
| Real traffic forwarding | TCP/UDP/DNS/routing/firewall end-to-end path | NOT_TESTED / MISSING | No supported data-plane client or permitted execution endpoint is integrated. |
| Leak prevention | Independent egress and DNS/IPv4/IPv6 leak probes | NOT_TESTED | Requires real client, router and network. |
| Health/recovery state machine | Actual ONLINE/DEGRADED/BLACKOUT transitions under network faults | NOT_TESTED | Current control-plane workflow success is not tunnel health. |
| Rust Brain integration | Unit, CLI, LKG and package integration tests | UNIT_TESTED / CI_VERIFIED (prior code commit) | See TEST-REPORT.md; physical resource behavior remains unmeasured. |
| OpenWrt architecture builds | CI package build matrix | CI_VERIFIED (prior code commit) | Prior successful matrix includes 27 architecture jobs. New follow-up commits require current CI confirmation. |
| OpenWrt package installation/upgrade | Install, upgrade, rollback and config-preservation tests on OpenWrt/QEMU | NOT_TESTED | No target SDK/system image in original test environment. |
| QEMU system test | Boot OpenWrt image and exercise services/firewall/DNS | NOT_TESTED | Prior QEMU user-mode jobs are not a system boot. |
| Physical reference router | Install and verify actual IPQ4019/Gale device | NOT_TESTED | No device session or WAN access is available. |
| Real-network measurement | Real ISP DNS/TCP/TLS/throughput and failover | NOT_TESTED | No router WAN measurements collected. |
| Security critical/high review | Static review, tests and live permissions | PARTIAL | Legacy workstation propagation and live App/API authorization remain outside the verified surface. |
| Documentation accuracy | Source-evidence cross-check | IMPLEMENTED IN THIS FOLLOW-UP | New parity, Persian provisioning and acceptance documents added; run docs consistency checks. |

## Exact readiness decision

NOT_PRODUCTION_READY

Why:
1. The supported router-side traffic data plane is missing, not merely awaiting a credential.
2. Remote GitHub App authorization revocation remains absent; the legacy Actions-secret refresh contract is intentionally retired.
3. The router-side session client and real traffic forwarding remain missing.
4. Real GitHub, OpenWrt installation/QEMU system, physical router and real-network tests remain unperformed.

## Owner actions that are necessary but not sufficient

1. Register/configure a GitHub App with Device Flow enabled and the minimum repository permissions, then approve the Device Flow as the account owner. Set only the public client ID in UCI.
2. Choose a separately authorized execution host/provider that explicitly permits the intended VPN/user traffic, and validate cost, privacy, quotas and availability. GitHub-hosted Actions must not be used as a persistent user-traffic relay.
3. Provide a real target router and test network for acceptance. The reference hardware is Google WiFi AC-1304 / Gale (IPQ4019); identify the installed hardware/firmware before device-specific testing.

Owner authorization cannot substitute for the missing router-side session client and traffic-forwarding implementation. Those require engineering changes before release.

## Evidence labels

Use only:
IMPLEMENTED, UNIT_TESTED, INTEGRATION_TESTED, MOCK_VERIFIED, MOCK_GITHUB_VERIFIED, REAL_GITHUB_VERIFIED, CI_VERIFIED, REAL_TUNNEL_VERIFIED, REAL_NETWORK_VERIFIED, OPENWRT_QEMU_VERIFIED, PHYSICAL_ROUTER_VERIFIED, BLOCKED, NOT_TESTED.


## Evidence snapshot update — 2026-12-19

Evidence snapshot: `81b25308e14edf5682692ba89df22d5ccb5a357e` (source implementation through `d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7`; subsequent commits in the interval update docs). PR #23 is open and unmerged. It is 92 commits ahead of PR #22 and zero behind, with PR #22 HEAD as merge base. PR #21 remains divergent: PR #23 is 98 ahead and 30 behind, merge base `master` (`dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`).

Compatibility implementation added to `tools/gtcrypto`: argv[0]-selected `zgz-gt-provision` shim, persistent per-job repository/token-directory/branch/visibility/rotation and public App client-ID options, account-scoped poll and App refresh, absolute-path validation, PAT-source preservation and overwrite refusal, and terminal Device Flow credential cleanup. Regression tests were added in `tools/gtcrypto/legacy_cli_test.go`. These tests are `IMPLEMENTED`; not `CI_VERIFIED` until the latest CI completes.

Latest HEAD 81b25308... checks at capture were queued: PR test coverage `50405859531`, build/release `50405859595`, runner `50405859416`, Rust Brain matrix `50405859534`, parser fuzz `50405859404`, Go gates `50405859571`, CodeQL `50405859641`, and push build/release `50405851117`. All corresponding jobs were `queued`; this is not a pass. An earlier source snapshot `1526297479dc5e2e9b287f9b4a6ecabbb3087f6a` had successful package/security CI including an ARMv7 Cortex-A7 package-build job, but that result predates the new compatibility code.

Release decision remains `NOT_PRODUCTION_READY`: no actual router session acquisition/data plane, permitted external transport endpoint, real traffic forwarding, live GitHub owner consent, system-QEMU test or physical Gale router validation is evidenced.


The legacy pending-Device-Flow migration and per-job auto-provision policy have implementation and regression tests in source commit `d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7`. These tests remain `IMPLEMENTED`, not `CI_VERIFIED`, until the queued latest-head runs complete.

## Authoritative current-head check refresh — 2026-12-19

The following seven GitHub Actions workflows were re-read against exact PR #23 source/evidence commit `a187e4626436b6eb47cf19febd17ea2e1c136b73` (`fix/zirgozar-pr22-production-completion`). All runs completed successfully:

| CodeQL | [50461998200](https://github.com/ysa-py/zirgozar/actions/runs/50461998200) | 3 analysis jobs | SUCCESS |
| Optional Rust brain gates | [50461998334](https://github.com/ysa-py/zirgozar/actions/runs/50461998334) | ARMv7, AArch64, x86_64 | SUCCESS |
| Go helper gates | [50461998327](https://github.com/ysa-py/zirgozar/actions/runs/50461998327) | 2 helper jobs | SUCCESS |
| Parser fuzzing | [50461998229](https://github.com/ysa-py/zirgozar/actions/runs/50461998229) | 1 fuzz job | SUCCESS |
| Test coverage | [50461998198](https://github.com/ysa-py/zirgozar/actions/runs/50461998198) | 1 coverage job | SUCCESS |
| GitHub Tunnel runner tests | [50461998245](https://github.com/ysa-py/zirgozar/actions/runs/50461998245) | 1 runner-test job | SUCCESS |
| Build and release packages | [50461998403](https://github.com/ysa-py/zirgozar/actions/runs/50461998403) | 30 jobs: test, security, CI smoke job, 27 architecture builds | SUCCESS |

The package workflow has 30 successful jobs, including 27 architecture builds. The Rust workflow passed ARMv7, AArch64 and x86_64 jobs. These are CI results only; the job named `live-smoke` does not prove a live VPN endpoint or real Internet forwarding.

| Gate | Current evidence | Status |
|---|---|---|
| PR #22 ancestry | 103 ahead / 0 behind; PR #22 head is merge base | CI/ancestry verified |
| PR #21 feature parity | Constrained CLI and multipath restored; remote App grant revocation absent | PARTIAL / BLOCKED |
| GitHub App authorization | Fake-server suite only; no owner consent in this run | MOCK_GITHUB_VERIFIED / REAL_GITHUB_VERIFIED: BLOCKED |
| Go/Rust/runner/fuzz/coverage/CodeQL CI | Seven current-head workflows above | CI_VERIFIED |
| Router-side session fetcher/provider adapter | No complete deployable client or permitted endpoint implementation | MISSING |
| Traffic forwarding and end-to-end route/DNS/leak proof | No real tunnel/data path | NOT_TESTED |
| OpenWrt package matrix | 30 successful package workflow jobs, including target ARMv7 build | CI_VERIFIED |
| OpenWrt system-QEMU and install/upgrade | No booted target system or lifecycle acceptance evidence | NOT_TESTED |
| Physical Gale/IPQ4019 router and WAN | No device/network session | NOT_TESTED |

**Release decision remains `NOT_PRODUCTION_READY`.** Green CI is now confirmed for the current source/evidence commit, but mandatory production gates remain open. The missing data plane is an implementation blocker and cannot be resolved by additional documentation or a mock test.

---

## Latest acceptance snapshot — 2026-12-19

Exact source head: `da9116653673f673642e1b10cf7406987ee596da`. The following seven PR workflows for this head were queued at the evidence check:

| Workflow | Run | Result |
|---|---:|---|
| Go helper gates | [50479421816](https://github.com/ysa-py/zirgozar/actions/runs/50479421816) | QUEUED |
| GitHub Tunnel runner tests | [50479421810](https://github.com/ysa-py/zirgozar/actions/runs/50479421810) | QUEUED |
| Build and release packages | [50479421923](https://github.com/ysa-py/zirgozar/actions/runs/50479421923) | QUEUED |
| CodeQL | [50479421832](https://github.com/ysa-py/zirgozar/actions/runs/50479421832) | QUEUED |
| Optional Rust brain gates | [50479421893](https://github.com/ysa-py/zirgozar/actions/runs/50479421893) | QUEUED |
| Parser fuzzing | [50479421792](https://github.com/ysa-py/zirgozar/actions/runs/50479421792) | QUEUED |
| Test coverage | [50479421914](https://github.com/ysa-py/zirgozar/actions/runs/50479421914) | QUEUED |

| Gate | Latest implementation/evidence | Status |
|---|---|---|
| PR #22 ancestry | 117 ahead / 0 behind; PR #22 head is merge base | VERIFIED |
| PR #21 semantic parity | Multi-path manager and constrained CLI compatibility present; Actions-secret refresh retired; some legacy aliases remain constrained | PARTIAL |
| GitHub App grant revocation | CLI + LuCI action; private secret file, no UI secret transfer, one-shot API, HTTP 204 before local deletion, duplicate identity guard, unknown outcome retains local state | IMPLEMENTED / MOCK-TESTED; latest CI PENDING |
| Legacy workstation credential safety (GT-003) | Git without working `GIT_CONFIG_COUNT` fails closed; no Authorization header in Git argv | IMPLEMENTED; latest Runner CI PENDING |
| Legacy managed-file safety (GT-004) | two-path allowlist, symlink rejection, non-identical existing file refusal | IMPLEMENTED; latest Runner CI PENDING |
| Go helper gates | Go formatting corrected; later refresh-journal cleanup change is on latest head | PENDING latest head |
| Runner tests | fake Git fixtures and error regex corrected after 4 failures on `445b96c...` | PENDING latest head |
| Rust/CodeQL/fuzz/coverage/package matrix | workflows were triggered on latest head | PENDING |
| Live owner-authorized GitHub App operations | no owner consent or App secret available in this test evidence | BLOCKED |
| Router-side session client/provider adapter | no complete session-fetch/data-plane implementation | MISSING |
| Actual traffic forwarding and leak/failover evidence | no real network route/tunnel was tested | NOT_TESTED |
| OpenWrt system-QEMU install/upgrade | no system image/QEMU lifecycle test completed | NOT_TESTED |
| Physical Gale/IPQ4019 router and WAN | no physical device/network session | NOT_TESTED |

**Release decision: `NOT_PRODUCTION_READY`.** No package build or mock API response is proof of a functioning VPN.

---

## Latest authoritative engineering snapshot — 2026-12-19 (HEAD 6363c478)

Exact source HEAD: `6363c478fa905f9b04dc62a8679629a7da0a3dd5`; PR #23 remains OPEN / unmerged.
- PR #22 ancestry: 133 ahead / 0 behind (PR #22 HEAD is merge base).
- PR #21 ancestry comparison: 139 ahead / 30 behind (merge base: `master`).
- Go helper gates: SUCCESS [50486284828](https://github.com/ysa-py/zirgozar/actions/runs/50486284828).
- GitHub Tunnel runner tests: SUCCESS [50486284779](https://github.com/ysa-py/zirgozar/actions/runs/50486284779).
- CodeQL: SUCCESS [50486284773](https://github.com/ysa-py/zirgozar/actions/runs/50486284773).
- Parser fuzzing and coverage: IN_PROGRESS [50486284765](https://github.com/ysa-py/zirgozar/actions/runs/50486284765), [50486284749](https://github.com/ysa-py/zirgozar/actions/runs/50486284749).
- Build/release: PR run QUEUED [50486284764](https://github.com/ysa-py/zirgozar/actions/runs/50486284764); push run IN_PROGRESS [50486281095](https://github.com/ysa-py/zirgozar/actions/runs/50486281095).
- Rust matrix: PR run QUEUED [50486284739](https://github.com/ysa-py/zirgozar/actions/runs/50486284739); push run IN_PROGRESS [50486281143](https://github.com/ysa-py/zirgozar/actions/runs/50486281143).

The release package staging now mirrors the SDK Makefile for provisioner/init/alias/workflow/JS assets and Go license files; post-install enables/starts the provisioning worker. The GitHub rotation UCI configuration is protected at mode 0600 in both package and standalone installer paths, with regression checks. The System-QEMU x86_64 gate is implemented but has not yet completed; no OpenWrt system install result is claimed.

| Gate | Exact-head status |
|---|---|
| API multipath transport | IMPLEMENTED / UNIT_TESTED; live OpenWrt interface binding NOT_TESTED |
| GitHub App live owner consent/provision/revoke | BLOCKED |
| Router-side permitted session client and actual traffic forwarding | MISSING |
| System-QEMU OpenWrt boot/install and rpcd health | CI_PENDING / NOT_TESTED |
| Physical Gale/IPQ4019 router and WAN | NOT_TESTED |
| Real IPv4/IPv6, DNS and tunnel leak/failover probes | NOT_TESTED |

**Release decision: NOT_PRODUCTION_READY.** CI success for Go/Runner/CodeQL is not evidence of a complete VPN or physical-router acceptance.


## Authoritative live verification — 2026-12-20

Exact PR #23 source HEAD: `65ae338f821754dd7f24826b2c0873ac71dee8c9`  
Branch: `fix/zirgozar-pr22-production-completion`; PR #23 is OPEN / unmerged.

### PR ancestry (live GitHub comparison)

- PR #22 head `287f6abeffbc3828ce2617a9e65dbac4dac91d28` → PR #23: **157 ahead / 0 behind**; merge base is the PR #22 head.
- PR #21 head `28ef3343c1b00d970782229181a1633b6d1ef92d` → PR #23: **163 ahead / 30 behind**; merge base is `master` at `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`.
- PR #21 and PR #22 remain open/unmerged. PR #21 semantic feature parity remains a separate, partial audit; ancestry is not treated as feature parity.

### Exact-head pull-request CI

All seven pull-request workflows were retrieved for exact commit `65ae338f821754dd7f24826b2c0873ac71dee8c9`; each is completed with conclusion SUCCESS:

| Workflow | Run | Result |
|---|---:|---|
| Build and release packages | [50531336778](https://github.com/ysa-py/zirgozar/actions/runs/50531336778) | SUCCESS |
| GitHub Tunnel runner tests | [50531336757](https://github.com/ysa-py/zirgozar/actions/runs/50531336757) | SUCCESS |
| Go helper gates | [50531336790](https://github.com/ysa-py/zirgozar/actions/runs/50531336790) | SUCCESS |
| Parser fuzzing | [50531336719](https://github.com/ysa-py/zirgozar/actions/runs/50531336719) | SUCCESS |
| Optional Rust brain gates | [50531336713](https://github.com/ysa-py/zirgozar/actions/runs/50531336713) | SUCCESS |
| CodeQL | [50531336763](https://github.com/ysa-py/zirgozar/actions/runs/50531336763) | SUCCESS |
| Test coverage | [50531336690](https://github.com/ysa-py/zirgozar/actions/runs/50531336690) | SUCCESS |

The exact-head package workflow contains 30 successful jobs. Its `build (x86_64, x86_64)` job (job ID `155921849592`) completed successfully and its step `Boot OpenWrt 25.12.6 in System QEMU and install the x86_64 APK` is SUCCESS, not skipped. The guest log reports: official OpenWrt boot, deterministic guest network, APK download, official APK index refresh, real APK/dependency installation, package/init/UCI/Go-helper checks, rpcd registration and ubus health response; then `OPENWRT_SYSTEM_QEMU_ACCEPTANCE=PASS` and `QEMU_SMOKE_DONE=0`.

### Reproduced QEMU failure and correction

On parent commit `bc8f5b3dc75ddd011a06ac1cfcee1dcb7fc424c2`, PR workflow [50529237102](https://github.com/ysa-py/zirgozar/actions/runs/50529237102) failed only in the x86_64 System-QEMU step (job ID `155915444311`). The guest had already installed Zirgozar `5.9.19-r2`, resolved dependencies, validated package/init files and called the ubus health method. Its JSON output was formatted with whitespace:

```json
{
  "ok": true,
  "version": "5.9.19-r2"
}
```

The previous smoke script then used the literal-text check `grep -q '"ok":true' /tmp/zirgozar-ubus-health.json`, which rejected valid pretty-printed JSON and caused `QEMU_SMOKE_DONE=1`. The final Actions exit-code line was only the wrapper symptom; package installation was not the failing operation.

Commit `65ae338f821754dd7f24826b2c0873ac71dee8c9` replaces that grep with ucode JSON parsing and requires both `ok == true` and the installed version to equal `/etc/zirgozar/version`. The exact-head QEMU rerun above passed. Regression source assertion was added to `test/test-package.sh`.

### Evidence boundaries and release decision

- CI workflows at `65ae338f821754dd7f24826b2c0873ac71dee8c9`: `CI_VERIFIED`.
- OpenWrt 25.12.6 x86_64 system boot + package install + rpcd/ubus health in QEMU at `65ae338f821754dd7f24826b2c0873ac71dee8c9`: `OPENWRT_QEMU_VERIFIED`.
- Live owner-authorized GitHub App consent/provision/revoke: `BLOCKED`; mock/API tests do not substitute for owner authorization.
- Router-side permitted tunnel provider/session client and real TCP/UDP traffic-forwarding data plane: `MISSING`.
- Real-network egress, IPv4/IPv6 forwarding, DNS leak prevention, failover and packet-path verification: `NOT_TESTED`.
- Physical Google WiFi AC-1304 / Gale / IPQ4019 validation: `NOT_TESTED`.
- OpenWrt upgrade/rollback lifecycle and physical router resource measurements: `NOT_TESTED`.

The x86_64 QEMU result is not hardware evidence and does not prove a functioning VPN data plane. Release decision remains **`NOT_PRODUCTION_READY`**.

PR #21, #22 and #23 remain open/unmerged. No PR was merged or closed; no branch was deleted; no force-push or direct `master` change was performed.
