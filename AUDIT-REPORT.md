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
| B-009 | `.github/workflows/brain.yml`, `tools/feature-inventory` | Medium | Release/feature-loss gate | `gen_inventory.py --check` passes with 0 missing | No machine-readable interface list existed for this scope | Silent deletion of UCI keys, rpcd methods, views, scripts could go unnoticed | Inventory manifest `compat/feature-inventory.json` + CI check | `python3 tools/feature-inventory/gen_inventory.py --check compat/feature-inventory.json`, `test/test-package.sh` 344/344 | Fixed, verified by running |

## 2. Open findings and risks (not hidden)

| ID | Area | Severity | Class | Evidence | Risk | Next action | Status |
|---|---|---|---|---|---|---|---|
| O-001 | `zgz-brain` live daemon | High (for directive scope) | Not checked | No daemon loop implemented; CLI runs on demand | No periodic probing/adaptation without an external trigger | Add procd-supervised loop with `enabled=1` opt-in after real-router validation | Open |
| O-002 | Real OpenWrt/QEMU run | High | Not checked | No QEMU/OpenWrt device in this environment; `test/test-package.sh` only checks staging/parsing | Runtime behaviour on 64 MB/128 MB devices unverified | Boot x86_64 and armsr QEMU images, install the IPK/APK, run `zgz-brain status/probe` | Open |
| O-003 | Musl cross-builds for ARM/RISC-V/MIPS/loongarch | Medium | Not checked | Only `x86_64-unknown-linux-musl` built; mips/loongarch have no stable Rust std; build script skips them loudly | Optional binary absent on those targets (package still works) | Evaluate nightly `-Zbuild-std` in a separate, non-default pipeline and record per-target evidence | Open (documented) |
| O-004 | TLS/QUIC/DNS probe depth | Medium | Verified by reading only | TLS probe sends ClientHello and classifies first flight; UDP probe is a single datagram; DNS comparison uses plain resolver + configured expected answers | No DoH/DoT integrity comparison, no QUIC Initial parsing, no signed geo-data refresh | Add bounded DoH/DoT client and signed geo refresh only with verified sources | Open (documented) |
| O-005 | Classifier/bandit simulation assumptions | Medium | Simulated only | 249/250 phases recovered on a 10-round realised-success window; 1 binomial miss (seed 13, ActiveProbing, best-arm share 0.55) | Not a real ISP measurement; recovery definition depends on window length | Re-measure with real probes on multiple ASNs before trusting priors | Open (documented) |
| O-006 | UI not visually checked | Medium | Not checked | `node --check` and package/i18n tests pass; page not opened in a browser | Layout/runtime JS issues possible in LuCI | Open the page on a real LuCI instance and click each button | Open |
| O-007 | `tachyon`/`tachyon-core` license conflict | High (legal gate) | Not checked | Repositories were not fetched in this run; no code copied from them | Cannot assume license compatibility | Fetch pinned commits, inspect LICENSE/license headers, record ADR before any reuse; keep clean-room | Open (blocked on verification) |
| O-008 | Signed release artifacts/SBOM/CodeQL triage for new Rust crate | Medium | Not checked | Existing repo workflows cover Go/CodeQL/signing; new crate not yet in release.yml signing/SBOM flow | Release provenance incomplete for `zgz-brain` | Add SBOM entry + release signing hook after release-pipeline integration | Open |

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
