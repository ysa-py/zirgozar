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

## Live recheck — 2026-12-19

PR #23 at live recheck was open at `30108e30e61632d84e87a47657418d1c7962e857`; PR #22 remained open at `287f6abeffbc3828ce2617a9e65dbac4dac91d28`, and PR #21 remained open at `28ef3343c1b00d970782229181a1633b6d1ef92d`. PR #23 contains PR #22's ancestry (100 ahead, 0 behind; merge base PR #22 head). PR #21 is divergent (106 ahead, 30 behind; merge base master `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`).

A follow-up local commit `ecb48b030325aad9ae3f6c6120f40e6de21319cf` fixes the Go syntax defect found by the prior-head CI gate and adds a regression test. No official Go tests or new-head CI evidence existed at documentation time. The router-side session acquisition and forwarding implementation remains missing; owner-authorized live GitHub, system-QEMU and physical-router validations remain blocked/not tested. Release decision: `NOT_PRODUCTION_READY`.
