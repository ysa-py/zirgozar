# Benchmarks and measurements

All measurements below were taken in the cloud Linux VM used for development.
They are **not** router measurements and not real network measurements.

**No new benchmark or resource measurement was taken in the post-b55be7a
changes (2026-12-18).** That pass changed permission/state/branch/visibility
logic, boot-recovery status and legacy-state migration; no core runtime or
router hardware was available. Existing numbers below remain historical
host-VM measurements, not measurements of the final tree or of a router.

## Environment

- Host: x86_64 Linux container, 2 vCPU, 4 GiB RAM (shared cloud VM).
- Rust: `rustc 1.100.1 (20ddd0171 2026-11-25)`, `cargo 1.100.1`,
  `clippy 0.1.100`, edition 2021, zero external crates.
- Build profile: `[profile.release] panic = "abort", opt-level = "z", lto = true,
  codegen-units = 1, strip = true`.
- Command: `cargo build --release --locked --target x86_64-unknown-linux-musl`.
- Measurement for startup/RSS: Python `os.fork` + `os.execv` + `os.wait4`
  around `zgz-brain status --config /nonexistent`, 20 repetitions, stdout/stderr
  to `/dev/null`. Size measured with `stat` and `gzip -9`.

## Binary size

| Artifact | Stripped bytes | MiB | gzip -9 bytes | MiB | Budget | Result |
|---|---:|---:|---:|---:|---|---|
| `x86_64-unknown-linux-musl/release/zgz-brain` (static-pie) | 635,568 | 0.61 | 327,744 | 0.31 | ≤ 2.5 MiB stripped, ≤ 1.2 MiB gzip | pass |
| `x86_64-unknown-linux-gnu/release/zgz-brain` (dynamic, reference) | 514,880 | 0.49 | 262,537 | 0.25 | — | reference only |

`file` output for the musl binary: `ELF 64-bit LSB pie executable, x86-64,
... static-pie linked, stripped`.

## Cold start (one-shot CLI process)

| Binary | min | median | max |
|---|---:|---:|---:|
| musl static (`status`) | 6.4 ms | 8.1 ms | 10.9 ms |
| gnu dynamic (`status`) | 10.3 ms | 12.2 ms | 14.9 ms |

Budget: ≤ 100 ms cold start. Result: **pass** for this CLI invocation.

## Memory

| Metric | Measured value | Budget | Result |
|---|---:|---|---|
| Peak RSS of a one-shot `zgz-brain status` process (musl) | 17,112 KiB (~16.7 MiB), includes process startup | ≤ 24 MiB peak | pass as a one-shot process |
| Idle RSS of a long-running daemon | **not measured — no daemon loop exists yet** | ≤ 8 MiB idle | not measured |
| Idle CPU / steady-state flash writes | **not measured — no daemon loop exists yet** | < 1 %, 0 steady writes | not measured |

The snapshot writer is covered by tests that assert no write occurs when the
serialized bytes are unchanged (`state::tests::store_writes_once_and_creates_private_files`);
this is a functional check, not a flash-wear measurement.

## Deterministic regime-shift simulation (simulated, not real network)

Command: `zgz-brain simulate --seeds 50 --json` (same as `cargo test` suite
test). Simulated phases: Normal (60 rounds, WAN-down window rounds 25–31),
SniTlsBlocking (80), UdpThrottlingOrBlocking (80),
ActiveProbingAndIpReputation (80), WhitelistMode (40), Normal (60).

Method: deterministic splitmix64 seeds 1..=50; one probe round per decision
round; 15 % weak-evidence rounds carry no label; reward equals the realised
success indicator; recovery `N` = first round after a shift where the rolling
10-round realised success rate is ≥ 90 % of the best arm's simulated success
probability. Management selection is checked every round; whitelist phase
checks suppression, no arm trials after confirmation and `external_path_viable=false`.

Result (seed 1 example): Normal N=0, SniTlsBlocking N=2, Udp N=0, Active N=0,
Whitelist suppressed (no trials after confirmation), return to Normal N=11.

50-seed aggregate:

| Regime phase | recovered / 50 | max N among recovered |
|---|---:|---:|
| Normal (start) | 50/50 | 23 |
| SniTlsBlocking | 50/50 | 48 |
| UdpThrottlingOrBlocking | 50/50 | 19 |
| ActiveProbingAndIpReputation | 49/50 (miss: seed 13, best-arm share 0.55) | 50 |
| Normal (return) | 50/50 | 32 |

- Overall: 249/250 phases recovered, 0 misses where the selector failed to
  converge (the one miss has best-arm share 0.55 ≥ 0.5 threshold in the suite
  test, consistent with binomial window noise).
- Whitelist safe in all 50 seeds; management selection available in all seeds;
  WAN-down rounds 7 per seed absorbed without bandit or classifier updates.
- These probabilities and results are **simulation assumptions**, not
  measurements of any Iranian ISP, ASN or censorship system.

## Not measured

- ARM (armv7/aarch64), MIPS, RISC-V, loongarch binaries and their RSS/size.
- 64 MB / 128 MB OpenWrt device memory profiles.
- Real probe latency/traffic volume and real strategy success rates.
- Flash write counts on NAND/eMMC.

## Version 6.0 (2026-12-18, post-`e843826`) - no new runtime measurements

No router, QEMU image or real core binary was available in this pass, so no new
runtime/RSS/CPU/latency numbers were taken. Existing numbers remain historical
host-VM and earlier-tree measurements. The new core adapter code and recovery
watchdog have host unit tests only; do not read them as router performance
evidence.
