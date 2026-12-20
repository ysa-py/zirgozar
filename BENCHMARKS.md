# Benchmarks / resource measurements

Environment: Ubuntu 24.04 gVisor container, x86_64, 2 vCPU, 4 GB RAM; toolchain rustc/cargo 1.100.1 stable, target `x86_64-unknown-linux-musl`, release profile with `strip` (static-pie). Date 2026-12-18 UTC.

## Measured
| Metric | Target | Measured | Method / note |
|---|---:|---:|---|
| Stripped binary | ≤ 2.5 MiB | **825 KiB** (`844,800` bytes approx.) | `ls -lh zgz-brain/target/x86_64-unknown-linux-musl/release/zgz-brain`; `file` confirms stripped static-pie ELF |
| Gzipped binary | ≤ 1.2 MiB | **422.5 KiB** (`432,666` bytes) | `gzip -c … \| wc -c` |
| Cold `status --json` start | ≤ 100 ms | **52.5 ms** (single run, container) | Python `time.perf_counter()` around `subprocess.run`; config with `brain.enabled=0`; not a router measurement |
| Peak child RSS for `status --json` | ≤ 24 MiB | **20.55 MiB** (`21,044 KiB`) | Python `resource.getrusage(RUSAGE_CHILDREN).ru_maxrss`; output includes status JSON; single process |
| Rust tests | — | 169 passed (154 lib + 15 CLI) | `cargo test --locked --offline` |

## Not measured (targets remain)
| Metric | Target | Status |
|---|---:|---|
| Idle RSS (steady-state daemon) | ≤ 8 MiB | **NOT_TESTED** in this container; daemon requires configured router state/probe targets |
| Idle CPU | < 1% | **NOT_TESTED** |
| Steady-state flash writes | 0 when state unchanged | **NOT_TESTED** on real flash; code uses change-only atomic writes and bounded state |
| Router MIPS/ARM performance | — | **NOT_TESTED**: ziglang/QEMU/hardware unavailable |

These are container measurements only; no physical router or real network claim is made.
