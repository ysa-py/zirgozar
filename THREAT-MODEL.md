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


## PR #21 migration boundary and newly explicit residuals (2026-12-19)

| Threat / failure mode | Follow-up control | Residual risk / evidence |
|---|---|---|
| Legacy App pair interpreted as PAT or wrong OAuth provider | Import requires version 1, exact label and auth_provider=github_app_device_flow; App client ID is preserved; source pair is not deleted | Unit regression added; final branch CI must pass before release. |
| Legacy OAuth App credential silently reused as GitHub App | Provider mismatch returns reauthorization_required; no token mirror is created | Unit regression added; owner must authorize the GitHub App. |
| Old multipath policy silently bypassed via direct WAN | GT_PATHS_JSON is forwarded from UCI and causes network operations to fail closed; local status/disconnect remain available | Availability impact: router provisioning cannot use GitHub until admin chooses one path or a multipath manager is implemented. |
| Legacy UCI settings ignored by procd worker | Backend and init service bridge previous options to current environment; current settings take precedence | Static Node regression added; verify in latest CI and a real OpenWrt UCI/procd test. |
| Local disconnect mistaken for remote revocation | Documentation explicitly separates local deletion from GitHub authorization revoke | Remote revoke endpoint remains unimplemented; owner must revoke using GitHub settings. |
| Workflow success mistaken for a VPN | Acceptance docs state separate control-plane and data-plane stages | Data plane is missing; no real tunnel claim is made. |

## Security residual status

The old standalone workstation propagator and its older Git credential behavior remain a separate opt-in legacy tool. The current router Go path does not call it, but that does not resolve its standalone risk. It must be hardened or explicitly deprecated in a separate reviewed change. Live permission testing, remote App revocation and target-device filesystem/race behavior remain unverified.


## Multi-path transport safety update — 2026-12-19

The earlier fail-closed-only behavior for GT_PATHS_JSON has been superseded by a path manager port. Controls include a maximum of eight explicitly configured candidates, duplicate-key/size validation, HTTPS-only remote proxies (plain HTTP only for loopback), masked proxy credentials, no automatic redirect following, per-path probe timeout, bounded GET/HEAD retries, and no automatic replay of API writes or OAuth/refresh POSTs. Linux interface/VPN paths use SO_BINDTODEVICE; unsupported platforms fail closed.

The multi-path implementation has regression tests, but latest-head Go CI was queued after a syntax error was repaired in 984fb674d577516e3945154a129dc6ccd19861b4. Do not label it CI_VERIFIED until the exact tested head passes. Live path failover, proxy privacy, and interface binding on the target router remain NOT_TESTED.
