# Zirgozar — current engineering status

Updated: 2026-12-19 (live GitHub evidence)  
Repository: ysa-py/zirgozar  
Development branch: `fix/zirgozar-pr22-production-completion`  
Source + CI evidence commit: `a187e4626436b6eb47cf19febd17ea2e1c136b73`

## Live repository state

- PR #21: OPEN, unmerged; head `28ef3343c1b00d970782229181a1633b6d1ef92d`.
- PR #22: OPEN, unmerged; head `287f6abeffbc3828ce2617a9e65dbac4dac91d28`.
- PR #23: OPEN, unmerged; source/evidence head `a187e4626436b6eb47cf19febd17ea2e1c136b73`; base `master` at `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`.
- PR #23 is 103 commits ahead / 0 behind PR #22; merge base is the PR #22 head.
- PR #23 compared with PR #21 is 109 ahead / 30 behind; merge base is `master`. PR #21 parity must be judged by behavior and tests, not commit ancestry.
- PR #23 compared with `master` is 109 ahead / 0 behind.
- All three PRs remain open and unmerged. This work does not merge or close a PR, modify `master`, delete a branch, or force-push.

## Current-head CI — verified against the exact commit above

All seven pull-request workflows completed successfully for `a187e4626436b6eb47cf19febd17ea2e1c136b73` on 2026-12-19:

| Workflow | Run | Jobs | Result |
|---|---:|---|---|
| CodeQL | [50461998200](https://github.com/ysa-py/zirgozar/actions/runs/50461998200) | 3 analysis jobs | SUCCESS |
| Optional Rust brain gates | [50461998334](https://github.com/ysa-py/zirgozar/actions/runs/50461998334) | ARMv7, AArch64, x86_64 | SUCCESS |
| Go helper gates | [50461998327](https://github.com/ysa-py/zirgozar/actions/runs/50461998327) | 2 helper jobs | SUCCESS |
| Parser fuzzing | [50461998229](https://github.com/ysa-py/zirgozar/actions/runs/50461998229) | 1 fuzz job | SUCCESS |
| Test coverage | [50461998198](https://github.com/ysa-py/zirgozar/actions/runs/50461998198) | 1 coverage job | SUCCESS |
| GitHub Tunnel runner tests | [50461998245](https://github.com/ysa-py/zirgozar/actions/runs/50461998245) | 1 runner-test job | SUCCESS |
| Build and release packages | [50461998403](https://github.com/ysa-py/zirgozar/actions/runs/50461998403) | 30 jobs: test, security, CI smoke job, 27 architecture builds | SUCCESS |

The package workflow's 30 successful jobs include 27 architecture builds. The Rust workflow's three target jobs include ARMv7, AArch64 and x86_64. The workflow job named `live-smoke` is a CI job; it is **not** evidence of a live VPN endpoint, real Internet forwarding or physical-router testing.

## Implementation status

| Area | Status | Evidence / boundary |
|---|---|---|
| PR #22 ancestry | PRESERVED | Live compare: 103 ahead, 0 behind; PR #22 head is merge base. |
| PR #21 parity | PARTIAL | Multi-path manager, compatibility shim, pending Device Flow migration and UCI bridges exist; remote App grant revocation remains missing and some old behaviors are deliberately retired/restricted. |
| GitHub App control plane | IMPLEMENTED / MOCK_GITHUB_VERIFIED | Device Flow, stable account identity checks, per-account durable jobs and repository/workflow verification are implemented; live owner consent and real provisioning are not verified. |
| Multi-path GitHub API connectivity | IMPLEMENTED / CI_VERIFIED | Direct/proxy/VPN/interface path candidates, health probes, scoring, cooldown, hysteresis, recovery and conservative failover are present. Real router/kernel/network behavior is not verified. |
| Rust Brain | IMPLEMENTED / CI_VERIFIED | Current CI passed ARMv7, AArch64 and x86_64 jobs. This is not a measurement on the target router. |
| GitHub-hosted persistent user-traffic tunnel | INTENTIONALLY_RETIRED | Actions are restricted to project CI/build/test/deploy/publish. Do not restore the persistent user-traffic workflow. |
| Router-side tunnel data plane | MISSING | No complete authenticated session-fetch client + permitted provider adapter + runtime route integration + traffic forwarding exists. |
| Session envelope primitives | IMPLEMENTED / UNIT_TESTED | Go X25519/HKDF/AES-GCM opener and reference vectors exist; they are primitives, not a network client or tunnel. |
| Remote GitHub App authorization revocation | MISSING | Local disconnect/credential cleanup is not remote grant revocation. |
| OpenWrt package builds | CI_VERIFIED | Current-head package workflow passed its full 30-job matrix, including the ARM Cortex-A7 target. |
| OpenWrt install/upgrade lifecycle and system QEMU | NOT_TESTED | A package build is not installation, upgrade, boot or firewall/DNS acceptance. |
| Physical Gale/IPQ4019 router and WAN | NOT_TESTED | No physical-device session or real network measurements were available. |

## Remaining release blockers

1. Implement a supported router-side session client and a provider adapter for an independently authorized endpoint that explicitly permits the intended traffic.
2. Integrate durable client-side session/replay state with the actual Xray/profile, routing, DNS and firewall lifecycle; verify real TCP/UDP capabilities and leak behavior.
3. Resolve the remaining PR #21 compatibility gap for remote GitHub App grant revocation, or document and test an explicit owner-mediated replacement contract. Never confuse local disconnect with remote revocation.
4. Run live owner-authorized GitHub App provisioning and workflow-correlation verification.
5. Run OpenWrt system-QEMU install/upgrade and service/firewall/DNS tests, then physical Gale/IPQ4019 and real-WAN acceptance.
6. Close the documentation and evidence loop after the above tests, retaining exact commits, run URLs and failure history.

## Release decision

**NOT_PRODUCTION_READY**

CI is green on the recorded source/evidence commit. That does not satisfy the missing data-plane, real-provider, real-network, OpenWrt lifecycle or physical-router release gates.

See `TEST-REPORT.md`, `docs/RELEASE-EVIDENCE.md`, `docs/PRODUCTION-ACCEPTANCE.md` and `docs/PR21-PR23-FEATURE-PARITY.md`.
