# Zirgozar forensic audit report

## 2026-12-18 Version 6.0 pass (starting `e843826`)

Findings GT-208..GT-212 are in `docs/BUG_LEDGER.md`. Locally implemented and
tested: workflow + rotator deployment and verification on both the repository
default branch and the selected custom execution branch with user-owned workflow
protection, hash verification before dispatch and all-job result checks
(GT-208); Device Flow visibility propagation through pending OAuth state and
restart recovery (GT-209); a real BusyBox-compatible hard recovery deadline with
SIGTERM, grace and SIGKILL (GT-210); real `zgz-brain` core adapter contract with
host mock-executable tests for seven cores (GT-211); and a three-identity
multi-account isolation harness (GT-212).

Evidence on this runner: Go `gofmt`/`go vet`/`go test -race -count=1 ./...`
pass; Rust `cargo fmt --check`, `cargo clippy --locked --offline --all-targets
-- -D warnings`, `cargo test --locked --offline` pass (149 library + 15 CLI);
`sh test/test-brain-recover-init.sh` 27/27 pass; `npm run check` pass;
`node --test test/rotate.test.mjs` 12/12 pass; full `npm test` 115/115 pass
(exit 0); `sh test/test-package.sh` 346/346 pass; the known flaky Node test
`agent status: health is reported from the cached probe...` passed 100/100
repetitions; feature inventory `--check` reports 11 additive changes and 0
missing; BusyBox ShellCheck 0.11.0 policy reports 0 new warnings and 23
retained. CI results on the pushed commits are recorded in the PR final
report; only completed commands are counted.

Still open and never claimed verified: real GitHub App/account provisioning and
dispatched run (O-101), real core binaries/validators (O-102; adapter logic is
mock-executable tested only), real OpenWrt/QEMU/procd/physical router
(O-104/O-110/O-112), live router paths/ISP (O-103/O-105), local security
scanners not installed (O-106), App installation tokens (O-109 partial) and an
optional secondary provider (O-111).


## 2026-12-18 post-b55be7a pass

New findings GT-202..GT-207 are in `docs/BUG_LEDGER.md`. Locally tested fixes:
least-privilege repository permission preflight with accepted alternative and
separate Metadata read; fail-closed provisioning state writes with fault
injection and symlink rejection; verified custom branch initialization and
interrupted-run reconciliation; configurable private/public visibility policy
that never mutates an existing repository; observable bounded boot recovery
status in the init script and `zgz-brain status`; and idempotent legacy
`/var/run/zirgozar-brain` to `/etc/zirgozar/brain-state` migration with
validation, backup and marker (closes O-108). Remaining items are unchanged and
not claimed complete: real GitHub App provisioning (O-101), per-core adapters
(O-102), OpenWrt/QEMU/procd/router runs (O-104/O-110/O-112), live paths/ISP
(O-103/O-105), scanners (O-106), App installation tokens (O-109 partial), and
secondary remote provider (O-111).

## 2026-12-18 pass (starting commit `fa8615d`)

New findings GT-192..GT-200 and open items O-101..O-112 are in
`docs/BUG_LEDGER.md`. Fixed and locally tested: GitHub App vs OAuth App device
flow and legacy compatibility; unified OAuth/refresh path transport with
fail-closed invalid paths; Linux `SO_BINDTODEVICE` interface binding; refresh
anti-replay; secret-sync generation marker and public-state read fix; permission
preflight; two-phase LKG commit with independent previous baseline; durable
committed/rollback journal finalization; independent recovery CLI and boot init
service. Still open and not represented as complete: real GitHub App
registration/provisioning (O-101), per-core adapters O-102 NOT IMPLEMENTED,
live router paths O-103 partial, OpenWrt/QEMU/physical/router verification
O-104/O-112 blocked, live ISP probes O-105 blocked, scanners O-106 not run,
legacy state migration O-108 not implemented, App installation-token
architecture O-109 partial, secondary remote provider O-111 not implemented.

## Earlier scope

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
| B-015 | `zgz-brain/src/main.rs` `probe`, `package/zirgozar/files/luci.zirgozar` `method_brain_action` | High | Safety gate bypass | `probe` ran `run_round` and trained/saved state regardless of `brain.enabled=0` or `safe_mode`; the LuCI `probe` action also called it without checking the master switch | Disabled by default but an explicit probe (CLI or web button) would still send traffic and persist adaptive changes in safe mode | `probe` refuses with `probed=false` and no traffic/state when `enabled=0` or when the engine is in safe mode (including stored safety state and the global `--safe-mode` flag); rpcd rejects the `probe` action when disabled or in safe mode | `cli::probe_refuses_when_disabled_or_in_safe_mode_and_sends_nothing` (non-blocking loopback listener proves no connection, no state file); musl smoke test of disabled/safe-mode probe | Fixed, verified by running |
| B-017 | `zgz-brain/src/probe/mod.rs` `run_round`, `src/config.rs` | Medium | Probe target mismatch | `probe_http_target` now gives the plain-HTTP throughput-collapse probe its own endpoint; previously it always sent plain HTTP to the first TLS target port, so normal HTTPS endpoints could not produce a throughput measurement | No separate HTTP endpoint existed; TLS targets on 443 received plaintext HTTP | Optional `probe_http_target` (`host:port`, empty default) is used when set and counts as a configured target; empty preserves the old TLS-target fallback, and doctor/support-bundle target counts include it | `config::tests::http_probe_target_is_optional_and_validated`, `probe::tests::explicit_http_probe_target_is_used_without_tls_target`, `probe::tests::throughput_falls_back_to_tls_target_when_http_target_unset` | Fixed, verified by running |
| B-016 | `zgz-brain/src/engine.rs` `Engine::from_json`, `src/safety.rs` `Safety::from_json`, `src/daemon.rs` `run_cycle` | High | Safety gate bypass | A saved snapshot with `safe_mode=false` overwrote a newer UCI `safe_mode=1` or `--safe-mode` when state loaded, so `zgz-brain probe` and `status` ignored the current safe-mode request; a `rollback_failed` snapshot also loaded without safe mode active | Admin enables safe mode in UCI but an older snapshot still lets explicit probes send traffic and report `safe_mode:false` | Safe mode is sticky on load: current config or `--safe-mode` can never be cleared by a snapshot, snapshot `safe_mode=true` stays on, `rollback_failed` always implies safe mode, and `run_cycle` also checks the passed config `safe_mode` | `engine::tests::snapshot_cannot_clear_current_safe_mode`, `safety::tests::rollback_failed_snapshot_always_implies_safe_mode`, `daemon::tests::config_safe_mode_blocks_probe_even_if_engine_not_marked`, `cli::snapshot_cannot_clear_newer_safe_mode_for_probe` (loopback listener proves no connection, state file unchanged) | Fixed, verified by running |
| B-018 | `zgz-brain/src/engine.rs` `Engine::from_json`, `src/safety.rs` `to_json`/`from_json`, `src/bandit.rs` `to_json`/`from_json` | Medium | State persistence gap | A restored engine ignored the current UCI `min_confidence`, `lkg_window_secs` and `circuit_k` (snapshot defaults won), dropped the persisted `suppressed_probe_rounds`, and lost the safety change-rate-limit timestamp and per-arm circuit failure streak across a restart | Restarting the daemon reset safety rate limits and failure streaks, discarded admin thresholds, and disabled the whitelist recovery cooldown count | Current config wins for thresholds on load; `suppressed_probe_rounds`, `last_change_at` and each arm's `consecutive_failures` are serialized and restored with validation (optional for older snapshots) | `engine::tests::snapshot_keeps_current_config_thresholds_and_suppressed_rounds`, `safety::tests::change_rate_limit_and_failure_state_survive_snapshot_round_trip`, extended `bandit::tests::json_round_trip` | Fixed, verified by running |
| B-019 | `zgz-brain/src/state.rs` `StateStore::load`/`write_atomic_inner`, `src/config.rs` `probe_dns_expected`, `src/doctor.rs` `fix`, `src/probe/mod.rs` `ProbeEvidence::from_json`, `package/zirgozar/files/luci.zirgozar` `method_brain_action` | Medium | State durability and input-validation gaps | `StateStore::load` read the whole file before the size cap; `write_atomic_inner` ignored directory open/sync errors after rename; `probe_dns_expected` accepted non-IP text; `doctor --fix` could chmod a regular file placed at `state_dir` instead of refusing; probe evidence JSON accepted negative/oversized `samples` and negative `timestamp` by saturating casts; rpcd `safe-mode` reported success even when the UCI set/commit failed | Oversized snapshot could consume memory on a small router; a state write could be reported durable when the directory entry sync failed; invalid expected answers guaranteed a false DNS mismatch; invalid evidence could be loaded as zero; failed safe-mode save looked successful | Size is checked from metadata before reading; directory open/sync errors propagate; expected IPs are validated and deduplicated with a warning; `fix` refuses a non-directory `state_dir` and keeps the file; evidence counts are range-checked; rpcd reports a UCI commit failure | `state::tests::store_load_rejects_oversized_file`, `config::tests::dns_expected_rejects_non_ip_entries`, `doctor::tests::fix_refuses_state_dir_that_is_a_file`, `probe::tests::evidence_json_rejects_negative_or_oversized_counts`, `cargo test --locked --offline` (111 lib + 12 CLI), `sh -n` on `luci.zirgozar` | Fixed, verified by running |
| B-021 | `zgz-brain/src/probe/udp_quic.rs` `probe`/`probe_quic`, `src/probe/dns.rs` `parse_answers`, `src/probe/throughput.rs` `probe_addr` | Medium | Probe validation and timing errors | UDP and QUIC probes accepted any reply packet regardless of source address (a spoofer or wrong peer could satisfy the probe), QUIC returned no-response on a non-VN or wrong-source packet instead of waiting for the real reply, DNS accepted truncated (TC=1) answers as valid answers, and the throughput probe started the second-half timer only when the first second-half read returned, so a pause before that read was hidden and a slow second half could report no collapse | Spoofed UDP/QUIC replies could produce false reachability; a truncated DNS reply could pass the answer comparison; a real throughput collapse could be missed | UDP/QUIC compare the reply source with the probed address and keep reading until the deadline; QUIC skips non-VN/wrong-source packets; DNS rejects TC=1 with `truncated response`; the second-half clock starts when the first half completes and non-OK reads measure from that start | `probe::udp_quic::tests::udp_probe_ignores_spoofed_source`, `probe::udp_quic::tests::quic_probe_skips_spoofed_and_non_vn_packets`, extended `probe::dns::tests::parses_a_records_and_rejects_garbage`, `probe::throughput::tests::detects_slow_second_half_without_full_stall`; `cargo test --locked --offline` (115 lib + 12 CLI) | Fixed, verified by running |
| B-022 | `zgz-brain/src/tuner.rs` `record`/`from_json`, `src/classifier.rs` `from_json` | Low | Context and validation errors | `Tuner::record` updated the global `known_good` baseline from any context, so a good measurement in one context could hide a worse baseline in another; tuner JSON accepted negative/NaN/fractional evaluation values; classifier JSON accepted a fractional `features` count | New contexts inherited another context's baseline; malformed snapshots loaded invalid scores | `known_good` is tracked per context key, the new baseline is `None`, global `best` updates only on global improvement, and tuner/classifier JSON validate finite non-negative integer values with old snapshots still accepted | `tuner::tests::known_good_is_tracked_per_context`, extended tuner bad-evaluations assertion and `classifier::tests` bad-features assertion; `cargo test --locked --offline` (115 lib + 12 CLI) | Fixed, verified by running |
| B-023 | `tools/amnezia/main.go` `saveAccount` | Low | State durability | The saved Amnezia account/private-key file was written via temp file + chmod 0600 + rename, but the file was not fsynced before close and the directory was not fsynced after rename, so a crash/power loss could leave a damaged or missing account file | A stored private key could be lost or read back corrupt ("Stored Amnezia account is damaged.") after power loss despite a successful save | `saveAccount` calls `f.Sync()` before close and opens/syncs/closes the parent directory after rename, returning sync errors | `TestSaveAccountPrivateAndDurable` (mode 0600, no leftover temp file, JSON round trip, atomic replacement) plus `gofmt -l`, `go vet`, `go test -race -count=1 ./...` in `tools/amnezia` | Fixed, verified by running |
| B-024 | `package/zirgozar/files/zgz-common.sh` `write_if_changed`, `zgz-stats` `cmd_sample`/`cmd_flush` | Medium | State durability | `write_if_changed` (used for `usage.db`, `bridge.json`, `best.meta`, subscription keeps, kill-switch lists) copied over the destination in place with `cp -f`, and `zgz-stats` rewrote `stats.state` by truncating it with `cat >` and updated the flush time with `sed -i` plus append. A power cut or full disk during either write could leave an empty or half-written file, losing the day's traffic totals or the selected-node metadata that the tunnel reads at boot | Replacement now writes to a temporary file beside the destination and renames it into place, so the old file stays whole until the new one is complete; `zgz-stats` writes its state through the same temp+rename sequence and cleans up on error | New checks in `test/test-stats.sh`: state and flush replace by rename (inode changes, no leftover temp, totals kept), hard-linked old destination keeps old content and gets new content after `write_if_changed`, unchanged file is not rewritten; `sh test/test-stats.sh` = 31 passed, 0 failed; `sh -n` and BusyBox ShellCheck pass | Fixed, verified by running |
| B-020 | `build/make-sbom.py` `rust_crate` | Low | SBOM metadata error | A table-form dependency (`[dependencies.NAME]`) was not recognised, so the SBOM would report "no external crates (std only)" for a crate that has one | Misleading release SBOM dependency statement | Any `[dependencies]` or `[dependencies.NAME]` table marks dependencies as present; package version is still read from `[package]` | Temp-dir runs: current crate reports `versionInfo 0.1.0` and std-only; a synthetic `[dependencies.serde]` table reports the crate as having external crates (`python3 -m py_compile build/make-sbom.py` passes) | Fixed, verified by running |
| B-014 | `build/build-zgz-brain.sh`, `.github/workflows/release.yml` | High | Release build failure / missing binary | With only `rustup target add`, aarch64 and armv7 musl linking failed (`ld: unrecognized option '--fix-cortex-a53-843419'`); riscv64 musl has no self-contained libc; the release build job never invoked the brain build at all | Release matrix would fail or omit the optional binary silently | aarch64/armv7 use `-C linker=rust-lld`; riscv64 requires a cross C toolchain or is skipped loudly (exit 0, binary omitted); release build job now calls the script per arch | `sh build/build-zgz-brain.sh aarch64_cortex-a53` and `x86_64` built locally; armv7 built with the same `RUSTFLAGS`; riscv64 printed the skip message | Fixed, verified by running locally (not the full release job) |

## 2. Open findings and risks (not hidden)

| ID | Area | Severity | Class | Evidence | Risk | Next action | Status |
|---|---|---|---|---|---|---|---|
| O-001 | `zgz-brain` live daemon | Medium | Implemented, not run on OpenWrt | Opt-in procd service `zirgozar-brain` and `daemon` loop added; only host syntax/`daemon --once` tests ran | Untested under real procd | Enable on an x86_64/QEMU OpenWrt image with `brain.enabled=1` and watch a cycle | Open (runtime unverified) |
| O-002 | Real OpenWrt/QEMU run | High | Not checked | No QEMU/OpenWrt device in this environment; `test/test-package.sh` only checks staging/parsing | Runtime behaviour on 64 MB/128 MB devices unverified | Boot x86_64 and armsr QEMU images, install the IPK/APK, run `zgz-brain status/probe` | Open |
| O-003 | Musl cross-builds for ARM/RISC-V/MIPS/loongarch | Medium | Not checked | Only `x86_64-unknown-linux-musl` built; mips/loongarch have no stable Rust std; build script skips them loudly | Optional binary absent on those targets (package still works) | Evaluate nightly `-Zbuild-std` in a separate, non-default pipeline and record per-target evidence | Open (documented) |
| O-004 | TLS/QUIC/DNS probe depth | Medium | Partly implemented, verified by running on loopback only | TLS probe sends ClientHello and classifies first flight; UDP adds a 1200-byte QUIC Version Negotiation probe; DNS validates source/question, compares UDP vs TCP and an optional trusted resolver; geo files support optional SHA-256 verification and optional detached OpenWrt `usign` signatures (`geo_sign_key`, `geoip_sig_url`, `geosite_sig_url`) with LKG fallback and `zgz-geo verify` | No DoH/DoT client (the crate is zero-dependency with no TLS stack), no full QUIC Initial/TLS handshake; signature verification was exercised with a locally built `openwrt/usign` and stub download, not against the real upstream geo server | Add bounded DoH/DoT only with a small audited TLS path or an explicit decision; test real QUIC endpoints | Open (documented) |
| O-005 | Classifier/bandit simulation assumptions | Medium | Simulated only | 249/250 phases recovered on a 10-round realised-success window; 1 binomial miss (seed 13, ActiveProbing, best-arm share 0.55) | Not a real ISP measurement; recovery definition depends on window length | Re-measure with real probes on multiple ASNs before trusting priors | Open (documented) |
| O-006 | UI not visually checked | Medium | Not checked | `node --check` and package/i18n tests pass; page not opened in a browser | Layout/runtime JS issues possible in LuCI | Open the page on a real LuCI instance and click each button | Open |
| O-007 | `tachyon`/`tachyon-core` license conflict | High (legal gate) | Verified by reading (GitHub API, 2026-12-17) | `Dushnilin/tachyon` is GPL-2.0 (LICENSE blob `d159169d...`, head `460e563af...`); `Dushnilin/tachyon-core` is a proprietary "Tachyon Core Binary License 1.1" (all rights reserved, LICENSE blob `4d05bb19...`, head `50f11c5a...`); `ysa-py/zirgozar` is a fork of `dreamboxone/zirgozar`, both AGPL-3.0 (same LICENSE blob) | Copying tachyon code into AGPL-3.0-or-later would conflict; tachyon-core cannot be reused or bundled at all | No reuse; clean-room boundary recorded in `docs/ADR-001-base-provenance-and-tachyon-core.md`; no Tachyon source or binary is in the tree | Closed for reuse decision (no code reused; clean-room only) |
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
view, translation or package behaviour was removed or renamed. Later additive
keys `geo_sign_key`, `geoip_sig_url` and `geosite_sig_url` (all empty by
default) were added to the inventory; existing items remain unchanged.


## Follow-up audit — 2026-12-17 (post-11ba202)

Findings GT-185..GT-191 are added in `docs/BUG_LEDGER.md` (GT-167..GT-184
from the earlier pass remain). New locally verified work: real OAuth App
device-flow refresh and expiry handling, strict workflow run correlation with
`operation_id`, explicit multi-path GitHub transport, genuinely staged and
timed 180 s LKG apply with persistent journal/recovery, parent-permission and
symlink safety, and cross-process apply locking (O-107 closed). Verification
levels:

- Verified by local execution on the host: Go race tests (mock GitHub and
  loopback TLS/CONNECT paths), Rust unit + CLI tests including two real
  `zgz-brain apply` processes, Node syntax/runner/LuCI tests.
- Verified by source inspection: procd periodic refresh loop (syntax checked),
  documentation/implementation consistency.
- Blocked / not checked: real GitHub OAuth App/account/run (O-101), real router
  interfaces/VPN/live GitHub paths (O-103 partial), OpenWrt/QEMU or physical
  hardware (O-104), live ISP/DPI measurement (O-105), per-core adapters
  (O-102 still not implemented), security scanners not installed (O-106), old
  tmpfs state migration (O-108), GitHub App installation-token architecture
  (O-109).

## Earlier follow-up audit — 2026-12-17

Findings GT-167..GT-184 and open items O-101..O-107 are recorded in
`docs/BUG_LEDGER.md`. Summary of verification levels:

- Verified by local execution: Go provisioning tests (mock GitHub),
  Rust zgz-brain tests, Node runner/LuCI backend tests, shell syntax and host
  `test/run.sh`.
- Verified by source inspection: stale-lock recycled-PID logic, retained
  compatibility of existing UCI/CLI/API surfaces.
- Blocked / not checked: real GitHub provisioning and workflow run, OpenWrt
  QEMU or physical device, live ISP/DPI measurement, per-core adapters for
  Xray/Sing-Box/Mihomo/WARP/AmneziaWG/WireGuard, multi-path connectivity
  manager, security scanners not installed locally.
