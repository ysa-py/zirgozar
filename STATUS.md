# Zirgozar — current engineering status

Updated: 2026-12-19 (live GitHub API evidence)  
Repository: `ysa-py/zirgozar`  
Development branch: `fix/zirgozar-pr22-production-completion`  
Latest source head: `ab74f960d32e52e00288a068ef3722c075ddc581`  
PR #23: OPEN / unmerged; base `master`

## Ancestry and preservation

| Comparison | Ahead | Behind | Merge base |
|---|---:|---:|---|
| PR #22 → PR #23 | 116 | 0 | PR #22 head `287f6abeffbc3828ce2617a9e65dbac4dac91d28` |
| PR #21 → PR #23 | 122 | 30 | `master` `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a` |
| `master` → PR #23 | 122 | 0 | `master` |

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
