# Rust Brain — technical documentation

The canonical Brain is the Rust crate `zgz-brain/` (PR #21 architecture, extended with PR #22 shell compatibility). It is optional: `brain.enabled=0` by default, and all existing Zirgozar shell/LuCI/package features continue without the binary.

## Modules
| Module | Responsibility |
|---|---|
| `classifier.rs`, `regime.rs`, `change_point.rs` | Deterministic regime classification with evidence/confidence/abstention, NaN/inf rejection, change-point detection; regimes include normal, SNI/TLS blocking, UDP throttling/blocking, active probing/IP reputation, whitelist mode, unknown |
| `context.rs`, `privacy.rs` | Anonymized `(ASN, access, 6h UTC bucket)` context keys; unknown when unconfident; no raw ASN in state/output |
| `bandit.rs`, `arm.rs`, `engine.rs` | Discounted-UCB selection with bounded exploration, min samples, cooldown, hysteresis, circuit breaker, starvation protection; management path is protected from exploration |
| `probe/` | Bounded TCP/TLS/HTTP/UDP/DNS probes only for configured targets; timeouts/retry limits/no broad scanning |
| `tuner.rs`, `apply.rs`, `core_adapter.rs` | Staged, validated, reversible configuration changes only when `apply_enabled=1`; protected-path refusal; native validator/health/rollback hooks |
| `safety.rs`, `state.rs`, `lkg.rs`, `doctor.rs` | Safe mode, bounded state, integrity checks, transactional snapshot/rollback, 180-second confirmation window, doctor checks and safe limited fixes |
| `explain.rs`, `simulator.rs` | Human-readable explanations and deterministic offline regime-shift simulation |
| `daemon.rs`, `main.rs`, `compat.rs` | Opt-in bounded daemon, CLI, and PR #22 compatibility commands: `analyze`, `lkg mark|observe|status`, legacy `doctor [--json] <dir>` |

## CLI
`status`, `explain`, `probe`, `reset`, `export`, `safe-mode`, `apply`, `daemon [--once]`, `doctor [--fix]`, `quick-fix`, `snapshot --out P`, `restore --from P`, `support-bundle`, `simulate [--seeds N]`, plus compatibility commands. Global options: `--config PATH` (default `/etc/config/zirgozar`), `--state-dir PATH`, `--safe-mode`, `--json`, `--version`, `--help`.

## UCI
`config brain 'brain'` with `enabled` (default `0`), `explore` (default `0`), `gamma`, `probe_interval` (min 60), `safe_mode`, `apply_enabled` (default `0`), `state_dir`, `lkg_window_secs` (180), circuit/confidence/target options as documented in `zgz-brain/README.md`. Legacy top-level `brain_enabled` is still accepted by `zgz_brain_enabled()`.

## OpenWrt integration
- `package/zirgozar/Makefile` and `build/packages.inc.sh` install `zirgozar-brain.init`, `zirgozar-brain-recover.init` and LuCI `brain.js`; `zirgozar-brain-recover` is enabled at post-install independently of `brain.enabled` so boot LKG recovery can run.
- LuCI menu/ACL: `admin/services/zirgozar/brain`; RPC `brain` and `brain_action`; `doctor` ACL preserved.
- Optional binary package: `package/zgz-brain`; build via `build/build-brain.sh [arch]` (requires `ziglang` in the selected Python).
- Default static musl x86_64 build is 825 KiB stripped, 422.5 KiB gzipped; cold `status --json` 52.5 ms, peak RSS 20.55 MiB in this container (`BENCHMARKS.md`).

## Verification
`cargo fmt --check`, `cargo clippy --locked --offline --all-targets -- -D warnings`, `cargo test --locked --offline` (154 lib + 15 CLI), `sh test/test-lkg.sh`, `sh test/test-brain-recover-init.sh`, `node test/test-i18n.js`.

## Limits
No real core/network/router tests were run here; active probes require explicit authorized targets and configured router contexts. The Brain never controls the data plane directly and remains off by default.
