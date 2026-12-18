# Threat model — unified branch additions

Scope: changes in `fix/zirgozar-pr22-production-completion` on top of PR #22; existing `docs/POLICY_RISK.md`, `docs/SAFETY.md` and `docs/security/*` remain applicable.

## Assets
- GitHub App access/refresh tokens, device codes and pending OAuth pairs.
- Router UCI configuration, management access (LAN/SSH/LuCI), LKG snapshots and Brain state.
- Target repository contents, branches and existing secrets.
- Flash lifetime and router memory/CPU.

## Trust boundaries and controls
| Threat | Control in this branch | Residual / evidence |
|---|---|---|
| User-owned workflow overwritten | Managed marker check plus `managed-by` workflow marker; mismatches return `workflow_owned_by_user` | Unit/mock test added; real API untested |
| Provisioning claims success when workflow on wrong branch / unrelated run | Deploy + exact content verification on default branch and target branch; request-ID run correlation; all jobs must be completed and `success`/`skipped` | Mocked tests; real workflow untested |
| Existing public repo silently used for private request | Job-persisted visibility; `target_repository_is_not_private`; existing visibility never converted | Mocked test added |
| Single-use refresh token replay after crash | `beginRefresh` journal before exchange; interrupted journal clears tokens and marks `reauthorize`; cleared after atomic pair save | Unit test with no network; real OAuth untested |
| Token/log leakage | Go redaction, private `0600` files/dirs, symlink checks and no secrets in UCI; tests scan state for plaintext tokens | Existing tests pass; gitleaks project scan clean (only toolchain stdlib fixtures flagged) |
| Wedged helper holds LuCI RPC and leaves descendants | `gt_capture` process-group termination with fallback PID scan, single deadline sleep, bounded grace, private tmp cleanup | Node regression and full suite pass |
| Brain exploring away management path / unsafe tuner | `brain.enabled=0` default, `apply_enabled=0`, protected-path checks, safe mode, LKG 180s boundary, bounded probes/targets | Rust tests + shell LKG tests |
| Flash wear / memory exhaustion | Bounded state sizes, atomic change-only writes, read-only status; targets measured in `BENCHMARKS.md` | Target flash writes not measured in this VM; x86_64 RSS/start measured |
| Policy misuse of Actions as tunnel | No persistent user-traffic workflow; control-plane dry-run only; docs reiterate prohibition | Source/policy tests; no real deployment |

## Out of scope / unresolved
- Real GitHub App permission preflight, registration and token revocation against live GitHub.
- Router-side tunnel data path (does not exist in this bundle).
- OpenWrt system-level firewall/DNS/reboot testing in QEMU or on physical hardware.
- Legacy workstation propagator fallback on Git < 2.31 remains a documented residual risk in PR #22.
