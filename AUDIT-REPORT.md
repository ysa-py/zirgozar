# Zirgozar forensic audit report

Scope of this report: changes on branch `freebuff/b8e12996595447d31dfc1ea7`
(commit baseline `d685df5`), covering the adaptive engine (`zgz-brain`), its
UCI/rpcd/LuCI integration, the GitHub Tunnel provisioning helper
(`tools/gtprovision`, earlier commits `9536071`/`d685df5`) and the repository
interfaces protected by the compatibility inventory.

Evidence classes used below:

- **Verified by running** — command/test/log output exists (see `STATUS.md` and
  `BENCHMARKS.md` for commands).
- **Verified by reading** — source evidence only.
- **Simulated** — deterministic simulator output, not a real network.
- **Not checked** — not inspected or tool unavailable in this environment.

Earlier router-measured findings for Zirgozar 1.0.0 are kept in `AUDIT.md` and
`docs/BUG_LEDGER.md`.

## 1. Findings fixed in this scope

| ID | file:line | Severity | Class | Proof | Root Cause | Impact | Fix | Verification Test | Status |
|---|---|---|---|---|---|---|---|---|---|
| B-001 | `zgz-brain/src/classifier.rs` priors | High | Model logic error | Test predicted `Normal` with 0.59 confidence for `SniTlsBlocking` evidence | Feature encoded as true=+1/false=-1, but priors used +weight on `external_all_failed` for `Normal`; measured "not failed" (-1) pushed against `Normal` | Wrong regime label and wrong training signal | Corrected prior signs and documented the encoding | `classifier::tests::*`, `simulator` end prediction check | Fixed, verified by running |
| B-002 | `zgz-brain/src/bandit.rs` `select` | High | Safety/adaptation lock | Warm-up test returned `RealityVision` for all 6 rounds | Only-working-arm protection ran before warm-up and treated one lucky probe as a confirmed working path | Selector could lock other arms out forever | Warm-up moved before the protection; working arms now require `min_pulls` samples | `bandit::tests::warmup_is_deterministic_round_robin`, `only_working_arm_is_kept_without_validated_fallback` | Fixed, verified by running |
| B-003 | `zgz-brain/src/engine.rs` `observe_evidence` | High | Whitelist thrash | Simulator whitelist phase tried 38/40 rounds before fix | Stale `last_working` from earlier phases kept the whitelist gate open | Repeated useless arm trials in a whitelist regime | Clear `last_working` when the no-viable state is confirmed; gate no longer depends on it | `engine::tests::whitelist_stops_selection_and_suppresses_probes_but_management_stays`, `whitelist_all_ok` in 50-seed suite | Fixed, verified by simulation |
| B-004 | `zgz-brain/src/simulator.rs` `synth_evidence` | Medium | Probe scheduling bug in simulator | `suppressed_rounds=1` and probes every round in whitelist | Evidence timestamp hardcoded to `1`, so recovery-cooldown comparison was always true | Wrong simulation evidence for cooldown/whitelist suppression | Pass the simulated clock into synthetic evidence | 50-seed suite whitelist assertions | Fixed, verified by simulation |
| B-005 | `zgz-brain/src/probe/throughput.rs` | Medium | Probe logic error | `collapse: None` for an 80 kB fast-then-stalled transfer | Required `first_half_ms > 0`; fast local transfer can finish in 0 ms | Throughput collapse missed on fast links | Removed the impossible `> 0` requirement; rate uses `max(1)` ms | `probe::throughput::tests::detects_fast_then_stalled_transfer` | Fixed, verified by running |
| B-006 | `zgz-brain/src/safety.rs` `record_rollback` | Medium | State reporting | Failed rollback reported only `SafeMode` | `enter_safe_mode()` overwrote `RollbackFailed` | Distinction between safe mode and a failed rollback was hidden | Preserve `RollbackFailed` while safe mode is active | `safety::tests::failed_rollback_verification_enters_safe_mode` | Fixed, verified by running |
| B-007 | `zgz-brain/src/json.rs`, `state.rs` | High | Input robustness | Tests reject truncated, bad-checksum, bad-magic, future-version and deep-nested input | Snapshot/status parsing must never panic on hostile files | Corrupt snapshot could crash the CLI or be accepted | Depth cap, size cap (`MAX_SNAPSHOT_BYTES`), checksum, explicit version gate, original file preserved on rejection | `state::tests::*`, `cli::corrupted_snapshot_is_rejected_and_state_falls_back_safely` | Fixed, verified by running |
| B-008 | `package/zirgozar/files/luci.zirgozar` `method_brain` | Medium | rpcd responsiveness | Uses `gt_capture` 5 s/15 s bound; read-only status | A hung helper would hold the rpcd request | Slow LuCI page or wedged request | Output captured through a temp file with a watchdog kill, same pattern as `method_gtrotate` | `test/test-package.sh`, shell `sh -n` | Fixed, verified by package test |
| B-009 | `.github/workflows/brain.yml`, `tools/feature-inventory` | Medium | Release/feature-loss gate | `gen_inventory.py --check` passes with 0 missing | No machine-readable interface list existed for this scope | Silent deletion of UCI keys, rpcd methods, views, scripts could go unnoticed | Inventory manifest `compat/feature-inventory.json` + CI check | `python3 tools/feature-inventory/gen_inventory.py --check compat/feature-inventory.json`, `test/test-package.sh` 345/345 | Fixed, verified by running |
| B-010 | `zgz-brain/src/probe/dns.rs` `query_a` | High | Response spoofing / validation gap | Response was accepted by transaction id only; `recv_from` ignored the source address and the question echo was never checked; id was low 16 bits of the clock | Off-path or wrong-question DNS answers could be recorded as real measurements (false `dns_mismatch` or false clean) | Source must equal the queried server, transaction id comes from `RandomState`, and question (name, QTYPE A, QCLASS IN) is validated; added TCP query with the same validation | `probe::dns::tests::{validates_id_and_question_echo, udp_query_ignores_wrong_question_and_accepts_real_answer, tcp_query_roundtrip}`, 99 lib tests | Fixed, verified by running loopback tests |
| B-011 | `zgz-brain/src/probe/udp_quic.rs`, `probe/mod.rs` | High | False measurement | A silent UDP target timed out and was recorded as `reachable=true` -> `udp_ok=Some(true)` | A blocked UDP path could be labelled `Normal` and reset the no-viable counter | Timeout is now reported as `reachable=false` and mapped to unmeasured `None`; only a reply is `true` and a hard ICMP error is `false` | `probe::udp_quic::tests::silent_target_timeout_is_not_reachable`, `probe::tests::external_all_failed_requires_two_definitive_failures` | Fixed, verified by running |
| B-012 | `zgz-brain/src/probe/mod.rs` `run_round` | High | Whitelist detection dead code | `external_all_failed` was hardcoded to `None` in every real probe round | Real probes could never confirm a whitelist-like regime; only the simulator could | Added `derive_external_all_failed`: `true` only when TCP and TLS both measured failed and no transport succeeded; any success => `false`; otherwise unmeasured | `probe::tests::external_all_failed_requires_two_definitive_failures` | Fixed, verified by running |
| B-013 | `zgz-brain/src/probe/mod.rs` `run_round` | Medium | Ghost probe target | `probe_dns_server` without `probe_dns_name` made `has_any=true`, returning `Some(evidence)` with `samples=0` and no traffic | Empty probe rounds could train/save state without measuring anything | DNS counts as configured only when both server and name are set; invalid DNS server/name are rejected by config with a warning | `probe::tests::dns_server_without_name_is_not_a_probe_target`, `config::tests::dns_and_context_options_validate` | Fixed, verified by running |
| B-014 | `build/build-zgz-brain.sh`, `.github/workflows/release.yml` | High | Release build failure / missing binary | With only `rustup target add`, aarch64 and armv7 musl linking failed (`ld: unrecognized option '--fix-cortex-a53-843419'`); riscv64 musl has no self-contained libc; the release build job never invoked the brain build at all | Release matrix would fail or omit the optional binary silently | aarch64/armv7 use `-C linker=rust-lld`; riscv64 requires a cross C toolchain or is skipped loudly (exit 0, binary omitted); release build job now calls the script per arch | `sh build/build-zgz-brain.sh aarch64_cortex-a53` and `x86_64` built locally; armv7 built with the same `RUSTFLAGS`; riscv64 printed the skip message | Fixed, verified by running locally (not the full release job) |

## 2. Open findings and risks (not hidden)

| ID | Area | Severity | Class | Evidence | Risk | Next action | Status |
|---|---|---|---|---|---|---|---|
| O-001 | `zgz-brain` live daemon | Medium | Implemented, not run on OpenWrt | Opt-in procd service `zirgozar-brain` and `daemon` loop added; only host syntax/`daemon --once` tests ran | Untested under real procd | Enable on an x86_64/QEMU OpenWrt image with `brain.enabled=1` and watch a cycle | Open (runtime unverified) |
| O-002 | Real OpenWrt/QEMU run | High | Not checked | No QEMU/OpenWrt device in this environment; `test/test-package.sh` only checks staging/parsing | Runtime behaviour on 64 MB/128 MB devices unverified | Boot x86_64 and armsr QEMU images, install the IPK/APK, run `zgz-brain status/probe` | Open |
| O-003 | Musl cross-builds for ARM/RISC-V/MIPS/loongarch | Medium | Not checked | Only `x86_64-unknown-linux-musl` built; mips/loongarch have no stable Rust std; build script skips them loudly | Optional binary absent on those targets (package still works) | Evaluate nightly `-Zbuild-std` in a separate, non-default pipeline and record per-target evidence | Open (documented) |
| O-004 | TLS/QUIC/DNS probe depth | Medium | Partly implemented, verified by running on loopback only | TLS probe sends ClientHello and classifies first flight; UDP adds a 1200-byte QUIC Version Negotiation probe; DNS validates source/question, compares UDP vs TCP and an optional trusted resolver, and geo files support optional SHA-256 verification with LKG fallback (`zgz-geo verify`) | No DoH/DoT client (the crate is zero-dependency with no TLS stack), no full QUIC Initial/TLS handshake, no signed remote geo manifest | Add bounded DoH/DoT only with a small audited TLS path or an explicit decision; test real QUIC endpoints | Open (documented) |
| O-005 | Classifier/bandit simulation assumptions | Medium | Simulated only | 249/250 phases recovered on a 10-round realised-success window; 1 binomial miss (seed 13, ActiveProbing, best-arm share 0.55) | Not a real ISP measurement; recovery definition depends on window length | Re-measure with real probes on multiple ASNs before trusting priors | Open (documented) |
| O-006 | UI not visually checked | Medium | Not checked | `node --check` and package/i18n tests pass; page not opened in a browser | Layout/runtime JS issues possible in LuCI | Open the page on a real LuCI instance and click each button | Open |
| O-007 | `tachyon`/`tachyon-core` license conflict | High (legal gate) | Not checked | Repositories were not fetched in this run; no code copied from them | Cannot assume license compatibility | Fetch pinned commits, inspect LICENSE/license headers, record ADR before any reuse; keep clean-room | Open (blocked on verification) |
| O-008 | Signed release artifacts/SBOM/Release provenance for new Rust crate | Medium | Partly verified locally | `build/make-sbom.py` writes a deterministic SPDX 2.3 JSON SBOM for the release directory (verified on a temp dir); release job generates it before attestation and the build matrix now builds `zgz-brain` | Full release workflow was not run locally | Run a release workflow dry-run and confirm attestation includes `sbom.spdx.json` | Open (CI run pending) |

No Critical or High finding remains open **inside the tested scope**; O-001,
O-002 and O-007 are open outside the tested scope and block a claim of
"directive complete".

## 3. Capability preservation

`compat/feature-inventory.json` captures UCI configs (3 files, including the
new `brain.brain` section), 35 rpcd methods, 21 LuCI views, 42 CLI scripts,
6 init scripts, contrib rotation scripts, 14 workflows and translation counts
(Persian 2178, Chinese 2296, Russian 2296). The inventory check reports no
missing item. New UCI keys default to disabled/off, and no existing key, route,
view, translation or package behaviour was removed or renamed.
