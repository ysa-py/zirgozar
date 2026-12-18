# ADR-001 — Unified integration of PR #21 and PR #22

Status: accepted for the follow-up branch `fix/zirgozar-pr22-production-completion`.
Date: 2026-12-18.

## Context
- PR #22 (`arena/49ca3e6a-zirgozar`, `287f6abe…`) is open against `master` and owns operational hardening, shell LKG/doctor, Go provisioning, LuCI/RPC and tests.
- PR #21 (`28ef3343…`) is open against `master` and owns the complete modular Rust Brain plus some provisioning hardening.
- Both share merge base `master=dbe4b51b…`. Neither original branch was modified.

## Decisions
1. **Branch ancestry follows PR #22 (Case A).** A stacked follow-up branch preserves PR #22's history and targets PR #22's branch. This avoids duplicate diffs and leaves both original branches intact.
2. **Brain architecture comes from PR #21.** The full modular `zgz-brain/` crate replaces the minimal PR #22 `tools/zgz-brain`. A thin `compat.rs` adapter keeps PR #22's shell-facing `analyze`, `lkg` and positional/legacy `doctor` behavior.
3. **GitHub provisioning stays one Go engine (`tools/gtcrypto`).** PR #22's durable queue, locks, request-ID correlation and secret safety are retained. PR #21 semantics are ported into it: deploy and verify the managed workflow on the default branch *and* target branch; refuse a user-owned workflow; require every workflow job completed with `success`/`skipped`; persist repository visibility per job and never convert an existing repository; journal refresh rotation so a crash after a single-use refresh cannot replay an old token.
4. **One recovery model.** Shell `zgz-lkg`, `zgz-doctor` and the Brain's LKG/doctor compose through one `zgz_brain_enabled()` helper reading either legacy top-level `brain_enabled` or `brain.enabled`; the independent `zirgozar-brain-recover` init script is installed and enabled at boot while the adaptive engine remains opt-in/off by default.
5. **One `gt_capture` implementation.** The wedged-helper RPC bug was fixed in the LuCI backend, not in the test: one deadline sleep, 20 ms grace polling, process-group termination with `gt_process_ids`/`gt_signal_ids` fallback, and private tmp state cleanup.
6. **Policy boundaries remain.** The GitHub runner is a control-plane-only test bundle. No tunnel data path, GitHub-hosted user traffic, secret/private key in UCI, or force-push is added.

## Consequences
- Positive: one Brain, one provisioning engine, one LKG/doctor surface, backward-compatible UCI/CLI/LuCI, stronger workflow verification and crash safety.
- Costs/limits: PR #22's minimal Brain is removed (its shell compatibility is preserved); cross-architecture Rust builds still require `ziglang`; real GitHub/QEMU/physical verification remains external.
