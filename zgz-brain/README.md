# zgz-brain

A small, local, auditable adaptive network-strategy engine for Zirgozar on
OpenWrt. It is **not** a cloud service, **not** an LLM and **not** a neural
network. "AI Doctor" is the user-facing name for deterministic diagnostics plus
a compact online statistical model.

- Rust 2021, **zero external crates** (only `std`). Static musl build is small
  and needs no C library at runtime.
- Optional and disableable: `brain.enabled=0` (default) and existing Zirgozar
  features never depend on it. With `enabled=0` or in safe mode no command
  (including an explicit `probe` or the LuCI probe action) sends probe traffic
  or writes adaptive state. The package and LuCI work when the binary is
  absent.
- No outbound telemetry. No packet is sent unless the administrator configures
  probe targets in UCI.

## Commands

```
zgz-brain status [--json]     regime, arms, probe evidence, safety state
zgz-brain explain             human-readable explanation of state and last action
zgz-brain probe [--json]      one bounded probe round; requires brain.enabled=1,
                              never in safe mode, no target => no traffic
zgz-brain reset               reset learned state (safe mode/safety kept)
zgz-brain export              redacted JSON snapshot
zgz-brain safe-mode           stop adaptive changes, keep management access
zgz-brain apply [--json]      one gated LKG apply; requires apply_enabled=1
zgz-brain daemon [--once]    opt-in probe loop; only when brain.enabled=1
zgz-brain doctor [--fix]      local checks; --fix applies safe local repairs
zgz-brain quick-fix           alias for doctor --fix
zgz-brain snapshot --out P    save a checksummed copy of current state
zgz-brain restore --from P    restore a checksummed snapshot file
zgz-brain support-bundle      redacted local diagnostics (no secrets)
zgz-brain simulate [--seeds N] deterministic regime-shift simulation (offline)
zgz-brain gt-plan             GitHub Tunnel rotation advice for one JSON ring
                              document on stdin (offline, stateless)
```

`gt-plan` reads one bounded JSON document (the ring as emitted by
`gt-rotate-local-rr.sh plan-json`: cursor plus per-account usage, caps, gap,
jitter and failure streak) and prints one JSON object with the next account
in strict ring order, its deterministic jitter (window widened after
failures, fifteen minutes by default, one hour hard cap), the cooldown a
further failure would earn, and a per-account eligible/reason/score table.
It never sees a token, writes no state and sends no traffic; unknown input
fields are ignored and never echoed, and rejection messages never echo the
offending value back. The LuCI GitHub Tunnel page shows this recommendation
through `gt-rotate-local-rr.sh plan`, which falls back to the shell ring
planner when the binary is not installed. The shell fallback, the JS
dispatcher (`gh-account-rotator.mjs`) and this advisor share one spacing
contract — strict ring order, a jitter window widened per consecutive
failure (at most three extra windows) capped at one hour, and an
exponential cooldown — but each uses its own deterministic mix, so jitter
values are advice and need not be bit-identical across implementations.
Oversized windows are clamped here; the JS dispatcher's config validation
rejects them instead.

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
(default `/etc/zirgozar/brain-state`), and explicit probe targets:
`probe_tcp_targets`, `probe_tls_targets`, `probe_udp_targets`,
`probe_http_target` (optional plain-HTTP endpoint for the throughput probe;
when empty the first TLS target is still used as before),
`probe_dns_server`, `probe_dns_name`, `probe_dns_expected`,
`probe_dns_trusted_server`, and context options `context_asn` (1..4294967295)
and `context_access` (`mobile`, `fixed`, `unknown`). Targets are `host:port`;
invalid and duplicate entries are dropped with a warning. DNS servers must be
literal `ip:port`; an incomplete DNS pair does not count as a target. With no
targets configured no probe traffic is generated. The raw ASN is never stored
or displayed; context keys are anonymized hashes of (ASN, access, UTC 6-hour
bucket).

The gated apply path is off by default: `apply_enabled=1` is required for
both the daemon and the explicit `apply` command. `apply_config_path` names
the non-management config file, and `apply_validate_cmd`, `apply_apply_cmd`,
`apply_health_cmd` and optional `apply_rollback_cmd` are absolute executables
run directly with no shell and a bounded `apply_timeout_ms` (default 5000).
The validator receives the staged candidate path as argv[1] and in
`ZGZ_CANDIDATE`. Protected paths (`/etc/config/`, init scripts, firewall, DNS,
SSH, Dropbear, tokens, crontabs, profile) are refused with canonical path
checks; symlinked parents/destinations are rejected and existing parent
permissions are preserved. The candidate is written to `<config>.candidate` and
validated there while the live configuration is unchanged. After validation it
is activated atomically, the `apply` command runs, and a genuine timed
confirmation window (`lkg_window_secs`, default 180 s) performs repeated
independent health checks; one successful check never confirms. The transaction
uses journal states `CANDIDATE_STAGED`, `CANDIDATE_ACTIVE`, `PENDING_CONFIRM`,
`HEALTHY_READY`, `COMMIT_INTENT`, `COMMITTED`, `ROLLBACK_REQUIRED` and
`ROLLBACK_VERIFIED`; a separate `<lkg>.prev` baseline stays valid until the
commit is durable, so a failed `safety.confirm()` can still roll back. A
durable `COMMITTED` or `ROLLBACK_VERIFIED` journal is finalized on startup
without rolling back committed config; an unconfirmed journal restores the
verified baseline. Recovery runs independently of `brain.enabled` and
`apply_enabled` through `zgz-brain recover` and the boot-time
`zirgozar-brain-recover` service. Journal commands/paths must match the current
trusted configuration. A failed validation leaves live config untouched; a
failed apply, health check or confirmation restores and verifies the baseline.
LKG write failure is never reported as committed; a missing baseline is refused
and a corrupt/unverifiable rollback enters safe mode. Concurrent CLI/daemon
applies are serialized by an `flock` lock file (`<state_dir>/apply.lock`).

## Legacy state migration and recovery status

When the configured state directory is the default
`/etc/zirgozar/brain-state` and `/var/run/zirgozar-brain` exists, startup
migrates a validated checksummed `state.json` and valid `apply-pending.json`
idempotently. Symlinks are rejected, a newer valid current snapshot is kept, an
older/replaced current file is backed up as `state.json.pre-migration`, writes
are atomic and verified, the legacy files stay untouched, and
`migration-v1.json` records the sanitized outcome. The runtime `apply.lock` is
not copied. The boot recovery init script records a private sanitized
`recovery-status.json` (exit code, classified result/detail, recovery id,
timestamp) and logs it; `zgz-brain status` and the support bundle include the
`recovery` and `migration` records when present.

## What it does

- **Probes** (`src/probe/`): bounded TCP connect timing, raw TLS 1.2
  `ClientHello` first-flight liveness (not a full handshake, no certificate
  validation), SNI target-vs-decoy comparison, bounded UDP datagram path test
  (a timeout is reported as unmeasured, not as success), QUIC Version
  Negotiation probe (one 1200-byte greased-version long-header packet; the
  server's version list is informational, no crypto or full handshake), plain
  DNS A query over UDP and TCP with source-address, id and question-echo
  validation plus optional trusted-resolver comparison, HTTP throughput-collapse
  test on an operator-configured plain-HTTP endpoint (`probe_http_target`, with
  the old TLS-target fallback when unset), conservative RST/active-probing
  indicators. Every probe has timeout, retry cap, rate limiter and volume
  limits.
- **Classifier** (`src/classifier.rs`): 9 clipped features, bounded multinomial
  logistic model (weights clipped to `[-4, 4]`), weak documented priors, online
  updates only from confident rule-derived labels, abstains (`Unknown`) below
  confidence/margin thresholds.
- **Selector** (`src/bandit.rs`, `src/arm.rs`): deterministic discounted-UCB
  over named strategy arms. Warm-up, hysteresis, cooldowns, circuit breaker,
  starvation guard, last-working-arm protection and a management-route
  protected state that never explores. No RNG.
- **Change points** (`src/change_point.rs`): bounded CUSUM and ADWIN-lite.
- **LKG safety** (`src/safety.rs`, `src/apply.rs`): 180 s timed confirmation
  window with repeated health checks, persistent pending journal and recovery,
  cross-process apply lock, verified rollback,
  circuit breaker after `K` failed confirmations, global safe mode, minimum
  change interval. Safe mode is sticky on state load: a saved snapshot cannot
  clear a newer UCI `safe_mode=1` or `--safe-mode`, and `rollback_failed`
  always loads in safe mode.
- **Tuner** (`src/tuner.rs`): bounded hill-climbing over 6 desync parameters
  with fixed bounds, stability scoring, per-context known-good cache and LKG
  gated apply/verify/rollback.
- **State** (`src/state.rs`): versioned JSON snapshot with SHA-256 checksum,
  atomic temp+fsync+rename, file mode 0600, private state directory 0700,
  writes only when bytes changed. Existing parent directories keep their
  permissions; symlinked parents/destinations are rejected. Corrupt, truncated,
  bad-checksum and future-version snapshots are rejected and preserved.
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
`arm_cortex-a7[_neon-vfpv4]` and `riscv64_*` to stable Rust musl targets.
aarch64 and armv7 use `-C linker=rust-lld` with rustup's self-contained musl
libc. riscv64 musl has no self-contained libc: the script uses
`riscv64-linux-musl-gcc` / `riscv64-linux-gnu-gcc` when present, and otherwise
skips loudly (exit 0, binary omitted). Other targets (including `mipsel_24kc`,
`mips_24kc`, `loongarch64_*`) are skipped with a clear message; the optional
binary is simply omitted there and the package stays fully functional. No
unsupported target is reported as built.

## Honest limits

- Real-router measurements, OpenWrt/QEMU runs and Rust cross-builds for ARM,
  MIPS, RISC-V were not executed in the development environment in this pass.
- Per-core runtime adapters for Xray, sing-box, Mihomo, WARP, AmneziaWG and
  WireGuard are still not implemented; only the command-backed desync preset
  adapter exists. Core arms therefore remain unavailable unless that real
  adapter path is configured and proven.
- Probe implementations cover the signals listed above; full QUIC handshakes
  and DoH/DoT (which need a TLS stack) are not implemented. DoH/DoT was not
  hand-rolled because the crate has zero external dependencies and no audited
  TLS client. The geo downloader supports optional SHA-256 checksums
  (`geoip_sha256`, `geosite_sha256`) with last-known-good fallback, optional
  detached OpenWrt `usign` signatures (`geo_sign_key`, `geoip_sig_url`,
  `geosite_sig_url`) with last-known-good fallback, and `zgz-geo verify`;
  the default upstream publishes checksums but no signatures yet.
- The procd daemon service (`/etc/init.d/zirgozar-brain`) is optional and not
  enabled by default. It starts a loop only when the binary exists and
  `brain.enabled=1`; with `enabled=0` no process starts. Each cycle re-reads
  UCI, sends no probe in safe mode, honours the whitelist recovery cooldown and
  probes only configured targets. The service was syntax-checked on the host
  only and has not been run under OpenWrt procd yet.
- `doctor` has a 16-check local catalogue: enabled state, config warnings,
  state-directory path/permissions/writability, snapshot validity/permissions,
  safe mode, probe-target presence, DNS-pair completeness, probe interval, LKG
  window, circuit breaker limit, exploration flag, display-safe context and
  clock range. It never sends traffic and never changes UCI. `quick-fix` only
  creates or tightens the private state directory, removes stale atomic-write
  temp files, tightens a loose snapshot to 0600 and quarantines an invalid
  snapshot beside the original (mode 0600).
- The classifier priors and simulator probabilities are engineering
  assumptions, not measurements of any real ISP or censorship system.

## Core adapters (Version 6.0)

`core_adapter` implements the runtime contract for the cores Zirgozar packages:
Xray, sing-box, sing-box-lx, Mihomo, WireGuard, AmneziaWG and WARP. States are
`INVENTORIED`, `AVAILABLE`, `VALIDATED`, `ACTIVE`, `HEALTHY`, `UNSUPPORTED`.
Detection checks the executable, architecture (when configured), version probe
and supported minimum. Validation runs the core's own CLI contract (for example
`xray run -test -config <staged>` or `sing-box check -c <staged>`) against an
atomically staged file while the live config is unchanged. Activation requires a
previous baseline, checks reload, core health and end-to-end connectivity, and
on any failure restores and health-verifies the baseline. Protected management
paths, disabled brain and safe mode are refused; a cross-process lock prevents
concurrent applies. WARP without an explicit validator is reported
`UNSUPPORTED`. `status --json` and `support-bundle` include `core_adapters`.

Host unit tests use mock executables through `SystemRunner`; real-core runtime
validation on a router is still open (O-102).
