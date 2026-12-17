# zgz-brain

A small, local, auditable adaptive network-strategy engine for Zirgozar on
OpenWrt. It is **not** a cloud service, **not** an LLM and **not** a neural
network. "AI Doctor" is the user-facing name for deterministic diagnostics plus
a compact online statistical model.

- Rust 2021, **zero external crates** (only `std`). Static musl build is small
  and needs no C library at runtime.
- Optional and disableable: `brain.enabled=0` (default) and existing Zirgozar
  features never depend on it. The package and LuCI work when the binary is
  absent.
- No outbound telemetry. No packet is sent unless the administrator configures
  probe targets in UCI.

## Commands

```
zgz-brain status [--json]     regime, arms, probe evidence, safety state
zgz-brain explain             human-readable explanation of state and last action
zgz-brain probe [--json]      one bounded probe round; no target => no traffic
zgz-brain reset               reset learned state (safe mode/safety kept)
zgz-brain export              redacted JSON snapshot
zgz-brain safe-mode           stop adaptive changes, keep management access
zgz-brain daemon [--once]    opt-in probe loop; only when brain.enabled=1
zgz-brain doctor [--fix]      local checks; --fix applies safe local repairs
zgz-brain quick-fix           alias for doctor --fix
zgz-brain snapshot --out P    save a checksummed copy of current state
zgz-brain restore --from P    restore a checksummed snapshot file
zgz-brain support-bundle      redacted local diagnostics (no secrets)
zgz-brain simulate [--seeds N] deterministic regime-shift simulation (offline)
```

Options include `--once` (daemon: one cycle and exit), `--fix` (doctor),
`--out PATH` (snapshot), `--from PATH` (restore).

Options: `--config PATH` (default `/etc/config/zirgozar`), `--state-dir PATH`
(override `brain.state_dir`), `--safe-mode`, `--json`, `--version`, `--help`.

## UCI configuration (`/etc/config/zirgozar`, section `brain`)

| Option | Default | Meaning |
|---|---|---|
| `enabled` | `0` | Master switch. Off by default. |
| `explore` | `0` | Allow active UCB exploration. Off by default. |
| `gamma` | `0.95` | Discount factor in `[0.5, 1.0]`. |
| `probe_interval` | `300` | Seconds between probe rounds (min 60). |
| `safe_mode` | `0` | Stop adaptive changes; management stays usable. |

Advanced (safe defaults, validated and clamped): `alpha`, `lkg_window_secs`
(default 180), `circuit_k` (default 3), `min_confidence`, `state_dir`
(default `/var/run/zirgozar-brain`), and explicit probe targets:
`probe_tcp_targets`, `probe_tls_targets`, `probe_udp_targets`,
`probe_dns_server`, `probe_dns_name`, `probe_dns_expected`. Targets are
`host:port`; invalid and duplicate entries are dropped with a warning. With no
targets configured no probe traffic is generated.

## What it does

- **Probes** (`src/probe/`): bounded TCP connect timing, raw TLS 1.2
  `ClientHello` first-flight liveness (not a full handshake, no certificate
  validation), SNI target-vs-decoy comparison, bounded UDP datagram path test
  (limited signal, not QUIC), plain DNS A query parser/comparison, HTTP
  throughput-collapse test on an operator-configured endpoint, conservative
  RST/active-probing indicators. Every probe has timeout, retry cap, rate
  limiter and volume limits.
- **Classifier** (`src/classifier.rs`): 9 clipped features, bounded multinomial
  logistic model (weights clipped to `[-4, 4]`), weak documented priors, online
  updates only from confident rule-derived labels, abstains (`Unknown`) below
  confidence/margin thresholds.
- **Selector** (`src/bandit.rs`, `src/arm.rs`): deterministic discounted-UCB
  over named strategy arms. Warm-up, hysteresis, cooldowns, circuit breaker,
  starvation guard, last-working-arm protection and a management-route
  protected state that never explores. No RNG.
- **Change points** (`src/change_point.rs`): bounded CUSUM and ADWIN-lite.
- **LKG safety** (`src/safety.rs`): 180 s confirmation window, verified rollback,
  circuit breaker after `K` failed confirmations, global safe mode, minimum
  change interval.
- **Tuner** (`src/tuner.rs`): bounded hill-climbing over 6 desync parameters
  with fixed bounds, stability scoring, per-context known-good cache and LKG
  gated apply/verify/rollback.
- **State** (`src/state.rs`): versioned JSON snapshot with SHA-256 checksum,
  atomic temp+fsync+rename, file mode 0600, directory 0700, writes only when
  bytes changed. Corrupt, truncated, bad-checksum and future-version snapshots
  are rejected and the file is preserved.
- **Whitelist regime**: after 2 probe rounds that confirm all tested external
  paths failed, arm selection returns none and probes are suppressed to one
  controlled recovery pass per 600 s. Stale "last working" history is cleared.
  Management selection (`protected_management`) still returns an arm.
- **Explanation/status** (`src/explain.rs`, `src/engine.rs`): JSON status
  document consumed by the LuCI page through the authenticated rpcd method
  `luci.zirgozar.brain`; no new unauthenticated listener.

## Build, test, package

```sh
cd zgz-brain
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo build --release --locked --target x86_64-unknown-linux-musl
sh ../build/build-zgz-brain.sh x86_64   # stages prebuilt/x86_64/zgz-brain
```

`build/build-zgz-brain.sh` maps `x86_64`, `aarch64_*`,
`arm_cortex-a7[_neon-vfpv4]` and `riscv64_*` to stable Rust musl targets. Other
targets (including `mipsel_24kc`, `mips_24kc`, `loongarch64_*`) are skipped with
a clear message; the optional binary is simply omitted there and the package
stays fully functional. No unsupported target is reported as built.

## Honest limits

- Real-router measurements, OpenWrt/QEMU runs and Rust cross-builds for ARM,
  MIPS, RISC-V were not executed in the development environment.
- Probe implementations cover the signals listed above; full QUIC handshakes,
  DoH/DoT comparison and signed geo-data refresh are not implemented yet.
- The procd daemon service (`/etc/init.d/zirgozar-brain`) is optional and not
  enabled by default. It starts a loop only when the binary exists and
  `brain.enabled=1`; with `enabled=0` no process starts. Each cycle re-reads
  UCI, sends no probe in safe mode, honours the whitelist recovery cooldown and
  probes only configured targets. The service was syntax-checked on the host
  only and has not been run under OpenWrt procd yet.
- `doctor` / `quick-fix` cover local state: config warnings, state-directory
  permissions, snapshot validity, safe mode and probe-target presence. They
  never send traffic and never change UCI. `quick-fix` only creates or tightens
  the private state directory, removes stale atomic-write temp files and
  quarantines an invalid snapshot beside the original (mode 0600).
- The classifier priors and simulator probabilities are engineering
  assumptions, not measurements of any real ISP or censorship system.
