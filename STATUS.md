# Zirgozar status

## 2026-12-18 Version 6.0 pass (post-`e843826`)

Starting commit for this pass: `e843826b1b2f8b88393c228894672fce27568507` (verified as the PR #21 head on `freebuff/b8e12996595447d31dfc1ea7` before edits; PR open, base `master`, 86 check-runs = 84 success, 2 skipped, 0 failed).

Implemented on this pass:
- **GT-208 (workflow default-branch prerequisite):** provisioning now deploys the managed workflow and rotator helper to the verified default branch **and** the selected execution branch, verifies both files by exact content hash on each branch, refuses user-owned workflows without the managed marker, verifies the default-branch workflow before dispatch, verifies all jobs of the exact verification run, and keeps resumption idempotent. The repository workflow carries `# managed-by: zirgozar-github-tunnel`.
- **GT-209 (Device Flow visibility propagation):** `-visibility` is accepted by `device-start`, validated there, stored in the private pending OAuth state, recovered after reboot (missing field defaults to `private`), and passed into `runProvision`. The shell worker already forwarded `-visibility`, but `device-start` rejected the unknown flag and the value was not persisted across poll.
- **GT-210 (hard recovery deadline):** the boot recovery init now enforces its deadline with a BusyBox-safe watchdog: SIGTERM at the deadline, a documented grace interval, then SIGKILL, full reap; 137/143 are classified as `recovery_timeout`. Production default is 90 s + 5 s; tests override the values.
- **GT-211 (real core adapters):** `zgz-brain` has a new `core_adapter` module with `CoreKind`/`SupportState` states (`INVENTORIED`, `AVAILABLE`, `VALIDATED`, `ACTIVE`, `HEALTHY`, `UNSUPPORTED`), a `BinaryCoreAdapter` for Xray, sing-box, sing-box-lx, Mihomo, WireGuard, AmneziaWG and WARP using each core's real version/validator contract, atomic staging, activation with reload/health/connectivity checks, verified rollback, baseline requirement, protected-path refusal, brain-disabled/safe-mode refusal and cross-process lock. WARP without an explicit validator is reported `UNSUPPORTED`. `status --json` and the support bundle include the live manifest.
- **GT-212 (multi-account harness):** a deterministic three-identity mock GitHub integration test proves distinct numeric IDs, per-account state/repository/secret, no refresh material in Actions secrets, restart reconciliation without new repositories, duplicate-identity rejection and outage preservation of local registry/token files.

Verification on this runner (local, mock/CI-style checks only):
- Go `tools/gtprovision`: `gofmt` clean, `go vet ./...` pass, `go test -race -count=1 ./...` pass (includes new branch/visibility/jobs/multi-account tests).
- Rust `zgz-brain`: `cargo fmt --check`, `cargo clippy --locked --offline --all-targets -- -D warnings`, `cargo test --locked --offline` pass: **149 library + 15 CLI tests** (mock executables for core adapters).
- `sh test/test-brain-recover-init.sh`: **27/27** checks pass.
- Node `contrib/github-tunnel-proxy`: `npm run check` pass; `node --test test/rotate.test.mjs` 12/12 pass; full `npm test` 115/115 pass (exit 0). Known flaky Node test `agent status: health is reported from the cached probe...` passed 100/100 repetitions.
- `sh test/test-package.sh`: 346/346 pass. Feature inventory `--check`: 11 additive changes, 0 missing. BusyBox ShellCheck 0.11.0 policy: 0 new warnings, 23 retained.
- Not verified: real GitHub App/account provisioning (O-101), real core runtime validation (no core binaries on this host; adapters are host mock-executable tested only, O-102 open for real-runtime verification), OpenWrt/QEMU/procd/physical router (O-104/O-112), live network/ISP (O-105), scanners (O-106), secondary provider (O-111). These are **NOT** claimed complete.


Branch: `freebuff/b8e12996595447d31dfc1ea7`
Starting commit for the post-b55be7a pass: `b55be7a0703772de14bb5ff4edb2463ac7d27614`.

## 2026-12-18 post-b55be7a pass

- Fixed repository permission preflight (GT-202): `Repository creation: write` is preferred for `POST /user/repos`; `Administration: write` is an explicit accepted alternative; Metadata read is reported separately. No broad Administration requirement remains.
- Made provisioning state writes fail closed (GT-203): every phase checks `persistState`, injectable state-write faults return `STATE_PERSISTENCE_FAILED`, symlinked state paths are rejected, and shell queued/error state writers use private noclobber temp files, fsync and atomic rename.
- Added verified custom branch initialization from the default-branch commit (GT-204), private/public visibility policy with mismatch refusal and no automatic conversion (GT-205), observable bounded boot recovery status (GT-206), and idempotent legacy brain-state migration with backup and marker (GT-207/O-108 closed).
- Local evidence on this runner: Go `tools/gtprovision` `gofmt` clean, `go vet` pass, `go test -race -count=1 ./...` pass (includes new permission, state-fault, branch, visibility and secret-isolation tests). Rust `zgz-brain` `cargo fmt`, `cargo clippy --locked --offline --all-targets -- -D warnings`, `cargo test --locked --offline` pass: **136 library + 15 CLI tests**. `test/test-brain-recover-init.sh` 13/13 checks pass; `test/test-package.sh` 346/346 pass; `test/test-i18n.js` pass; focused Node rotate/backend/policy suite 67/67 pass; full `contrib/github-tunnel-proxy` `npm test` 115/115 pass (exit 0); full repository `sh test/run.sh` **EXIT=0** in 18:26 on this runner; inventory `--check` pass (11 additive changes, 0 missing).
- Remaining external blockers: no real GitHub App/account authorization (O-101), no OpenWrt/QEMU/procd runtime or physical router (O-104/O-112), no live network/ISP measurements (O-105), per-core runtime adapters not implemented (O-102), secondary remote provider not implemented (O-111), security scanners not installed (O-106). These are not reported as verified.

## Earlier pass

Branch: `freebuff/b8e12996595447d31dfc1ea7`
Starting commit for the previous pass: `fa8615d38e8878b5adb0b8b87a9988799ea869dc`.

## 2026-12-18 pass

- Implemented GitHub App device-flow provider (`github_app_device_flow`, only `offline_access`), explicit legacy OAuth compatibility, unified OAuth/refresh path transport, `SO_BINDTODEVICE` interface binding, refresh anti-replay, secret-sync generation marker, permission preflight, two-phase LKG commit with independent previous baseline, committed/rollback journal finalization, independent CLI/boot recovery and package init service.
- Local checks on this runner: `tools/gtprovision`: `gofmt -l .` clean, `go vet ./...`, `go test -race -count=1 ./...` pass (37 tests). `zgz-brain`: `cargo fmt`, `cargo clippy --locked --offline --all-targets -- -D warnings`, `cargo test --locked --offline` pass (133 library + 15 CLI tests). Node focused suite: `npm run check` and 67/67 tests in rotate, rotate-hardening, backend-luci and policy pass.
- Full `contrib/github-tunnel-proxy` `npm test`: **115/115 passed, exit 0**. Full repository `sh test/run.sh`: **EXIT=0** (all suites; about 27 min on this runner; skipped only checks that require unavailable Xray/ucode/root/network-namespace/OpenWrt tools). No real GitHub App registration/approval, OpenWrt/QEMU/procd boot, live router interfaces or physical router were available. Core adapters remain O-102 NOT IMPLEMENTED; secondary remote provider remains O-111 NOT IMPLEMENTED.

## Earlier verification notes

Branch: `freebuff/b8e12996595447d31dfc1ea7`
Last verified local commit before this change set: `d685df5`.

## Verified on real hardware

| Item | Evidence | Date |
|---|---|---|
| Earlier Zirgozar 1.0.0 audit findings | `AUDIT.md` (router measured by the project author, not re-run in this session) | 2026-12 |
| **No new hardware measurement was done in this session.** | — | — |

## Verified in QEMU / OpenWrt integration

| Item | Evidence |
|---|---|
| **Not run in this session.** No OpenWrt/QEMU image or device was available. Package staging is checked only by `test/test-package.sh` on the host. | — |

## Verified by running (x86_64 Linux host, Rust 1.100.1, Go/Node as noted)

| Check | Command | Result |
|---|---|---|
| Rust formatting | `cd zgz-brain && cargo fmt --check` | pass |
| Rust lints | `cargo clippy --locked --all-targets -- -D warnings` | pass |
| Rust unit tests | `cargo test --locked --offline` (lib) | 115 passed, 0 failed |
| Probe validation and throughput timing | `probe::udp_quic::tests::udp_probe_ignores_spoofed_source`, `quic_probe_skips_spoofed_and_non_vn_packets`, `probe::dns::tests::parses_a_records_and_rejects_garbage`, `probe::throughput::tests::detects_slow_second_half_without_full_stall` | pass: spoofed-source UDP/QUIC replies ignored, TC=1 DNS rejected, slow second half detected without a full stall |
| Tuner/classifier snapshot validation | `tuner::tests::known_good_is_tracked_per_context` and bad-evaluation/bad-features assertions | pass: per-context baseline, invalid counts rejected, old snapshots still load |
| Snapshot load/durability and validation | `state::tests::store_load_rejects_oversized_file`, `config::tests::dns_expected_rejects_non_ip_entries`, `doctor::tests::fix_refuses_state_dir_that_is_a_file`, `probe::tests::evidence_json_rejects_negative_or_oversized_counts` | pass: oversized snapshot rejected from metadata before read; directory fsync errors returned; invalid DNS expected entries ignored with warning; non-directory `state_dir` kept untouched; bad evidence counts rejected |
| Snapshot persistence | `engine::tests::snapshot_keeps_current_config_thresholds_and_suppressed_rounds`, `safety::tests::change_rate_limit_and_failure_state_survive_snapshot_round_trip`, `bandit::tests::json_round_trip` | pass: current UCI thresholds win on load; suppressed rounds, change rate limit and failure streak survive snapshot round trip; old snapshots without new fields still load |
| HTTP throughput probe target | `probe::tests::explicit_http_probe_target_is_used_without_tls_target`, `throughput_falls_back_to_tls_target_when_http_target_unset` (loopback fast-then-stalled server) | pass: explicit `probe_http_target` works without a TLS target; empty setting keeps the old TLS-target fallback |
| Rust CLI integration tests | `cargo test --locked --offline` (`tests/cli.rs`) | 12 passed, 0 failed |
| Safe-mode load precedence | `cli::snapshot_cannot_clear_newer_safe_mode_for_probe` plus engine/safety/daemon unit tests | pass: UCI `safe_mode=1` and `--safe-mode` win over an old `safe_mode=false` snapshot; no connection, state unchanged |
| Static musl release build (x86_64) | `sh build/build-zgz-brain.sh x86_64` | pass, 676,528 bytes, gzip 345,618 bytes |
| Cross builds (aarch64 / armv7 musl) | `sh build/build-zgz-brain.sh aarch64_cortex-a53` (RUSTFLAGS `-C linker=rust-lld`); armv7 built directly with `cargo build --release --locked --target armv7-unknown-linux-musleabihf` and the same RUSTFLAGS | pass, 597,624 / 576,484 bytes |
| Riscv64 cross build | `sh build/build-zgz-brain.sh riscv64_riscv64` | skipped with a clear message (no cross C toolchain; optional binary omitted) |
| New commands smoke test (musl binary) | `doctor --json` (16 check ids present), `daemon --once --json`, `snapshot --out`, `restore --from`, `support-bundle --json` against a temporary config | pass, no traffic without targets |
| Geo checksum and LKG fallback | new section in `sh test/test-package.sh` | pass (matching checksum verifies; mismatch refuses update and keeps old file; match installs new file) |
| Geo usign signature and LKG fallback | `sh test/test-package.sh` with a locally built OpenWrt `usign` (`openwrt/usign` commit `c4c72b1`): verify stored `.sig` passes; tampered file fails verify; old signature with new data is refused and the old pair stays; an empty signature URL with a key configured fails closed; a valid signature installs data and `.sig` together | pass, 346 passed / 0 failed. Without `usign` on PATH the same suite prints `skip - no usign binary on this machine` and passes 345 / 0 |
| SBOM generator | `python3 build/make-sbom.py <dir> <out>` on a temp dir with `SOURCE_DATE_EPOCH`; current crate and a synthetic `[dependencies.serde]` crate | pass, SPDX-2.3 JSON with file SHA-256, `zgz-brain` version 0.1.0, and table-form dependencies reported as external |
| Go helpers (Go 1.27.5) | `gofmt -l .`, `go vet ./...`, `go test -race -count=1 ./...` in `tools/gtprovision`, `tools/gtcrypto`, `tools/amnezia` (GOPATH/GOCACHE under /tmp) | all pass (gofmt clean; race tests pass; `TestSaveAccountPrivateAndDurable` covers 0600 mode, fsync path and atomic replacement) |
| Tunnel runner Node suite | `cd contrib/github-tunnel-proxy && npm run check && npm test` (Node 24) | pass, 115 tests, 0 failed |
| Workflow lint | `actionlint` v1.7.12 on `.github/workflows/*.yml` | pass, no findings |
| Secret scans | `gitleaks` v8.30.1 `git` and `dir` scans on the working tree | pass, no leaks |
| BusyBox ShellCheck (changed scripts) | ShellCheck 0.11 `--shell=busybox --severity=warning` on `test-acl.sh`, `test-rules.sh`, `test-profile-monitor.sh`, `luci.zirgozar` | rc 0 (only pre-existing line-510 SC2034 baseline in `luci.zirgozar`) |
| Probe safety gate smoke (musl binary) | `probe --json` with `enabled=1, safe_mode=1` and with `enabled=0` | `probed:false`, no state directory created |
| New init script syntax | `sh -n package/zirgozar/files/zirgozar-brain.init` | pass (not run under procd) |
| Deterministic simulation, 50 seeds | `zgz-brain simulate --seeds 50` | 249/250 phases recovered (max N = 50), whitelist safe 50/50, management selectable 50/50, 1 reported binomial miss |
| Route-monitor test determinism | `sh test/test-profile-monitor.sh` | 64 passed, 0 failed; uses the optional test-only `ZGZ_NOW_FILE` clock so restart cooldown/backoff assertions do not depend on tick duration |
| Profile live-worker test determinism | `sh test/test-profiles.sh` | 103 passed, 0 failed; manifest running/released checks poll with a bounded timeout instead of fixed sleeps (a loaded full-suite run had failed 3 assertions on the old 2 s wait) |
| Ucode HMAC signer vector and fail-closed cases | `python3 test/test-gt-auth-ucode.py` against a locally built pinned ucode `20eb2ca` with `DIGEST_SUPPORT=ON` (same flags as CI) | pass, 100 consecutive runs after replacing the racy +60s expiry case with +120s; deterministic HMAC vector and 11 fail-closed cases |
| Traffic state and shared replace durability | `sh test/test-stats.sh` (31 passed, 0 failed) | pass: `stats.state` and the flush update are replaced by rename (inode changes, no leftover temp, totals kept); `write_if_changed` writes a hard-linked old destination's new content without changing the old link's content, and leaves an unchanged file alone |
| Full host test suite | `sh test/run.sh` | exit 0, 1,991 assertions passed, 0 failed, 37 suites, 0 failures (re-run after the atomic state/replace durability fixes; explicit skips remain for missing ucode, xray/openvpn/busybox-awk, kernel netlink for nft, package manager/jshn and usign) |
| Package staging, view strings, translations, ACL/menu | `sh test/test-package.sh` | 345 passed, 0 failed without usign (346 with usign); 1 explicit usign skip |
| Shell syntax / BusyBox warnings for changed scripts | `sh -n` and ShellCheck 0.11 `--shell=busybox --severity=warning` on `zgz-geo`, `build-zgz-brain.sh`, `test-package.sh`, `test-acl.sh`, `test-rules.sh`, `test-profile-monitor.sh`, `luci.zirgozar` | pass (rc 0; `luci.zirgozar` has only the pre-existing line-510 SC2034 baseline) |
| i18n catalog completeness/format | `node test/test-i18n.js` | pass |
| UI unit checks | `node test/test-navigation.js`, `test-ui.js`, `test-status-ui.js`, `test-profiles-ui.js` | pass |
| npm i18n test source | `node test/test-i18n.js` | pass |
| Compatibility inventory | `python3 tools/feature-inventory/gen_inventory.py --check compat/feature-inventory.json` | pass, 0 missing |
| GitHub Actions CI for `65fd881` | CodeQL, Adaptive engine (zgz-brain) and inventory, Go helper gates, GitHub Tunnel runner tests, Parser fuzzing, Test coverage, Build and release packages (including the architecture matrix) | all completed `success` |
| GitHub Actions CI for `ab9e607` | CodeQL, Adaptive engine (zgz-brain) and inventory, Go helper gates, GitHub Tunnel runner tests, Parser fuzzing, Test coverage, Build and release packages | all completed `success` |
| Earlier GitHub Tunnel backend/Go/package suite (commit `d685df5`) | `npm run check && npm test` (115 tests), `go test -race ./...` (7 tests), CI run `49976352028` etc. | all green in CI |

## Verified by static/source review only

| Item | Path |
|---|---|
| rpcd `brain`/`brain_action` methods (bounded `gt_capture`, no secrets returned) | `package/zirgozar/files/luci.zirgozar` |
| LuCI page markup/strings | `package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/brain.js` |
| UCI defaults (brain disabled) | `package/zirgozar/files/zirgozar.config` |
| Packaging hooks (optional binary) | `package/zirgozar/Makefile`, `build/packages.inc.sh`, `build/build-apk.sh`, `build/build-ipk.sh` |

## Simulated only

| Item | Result |
|---|---|
| Regime-shift simulation (Normal → SniTlsBlocking → UdpThrottlingOrBlocking → ActiveProbingAndIpReputation → WhitelistMode → Normal), 50 seeds, 10-round realised-success recovery window | 249/250 phases recovered within N ≤ 50; 1 miss (seed 13, ActiveProbing, best-arm share 0.55); whitelist "no viable external path" in 50/50 seeds with 0 arm trials after confirmation; management selection available in all 50 seeds; WAN-down window absorbed without training |
| Probes in simulation are synthetic evidence derived from documented probability assumptions, **not real network measurements**. | — |

## Not tested / remaining / blocked

| Item | Reason | Next safe action |
|---|---|---|
| Real GitHub provisioning against a real OAuth App/token | No credentials in environment | Owner runs device flow with a real OAuth App client ID on a router |
| OpenWrt 23.05/24.10/25.12 QEMU install, firewall, LKG rollback, 64/128 MB memory profiles | No QEMU/OpenWrt environment | Boot x86_64 and armsr images, install package, run `zgz-brain status/probe/simulate`, record logs |
| Physical router (mipsel/arm/aarch64) and real Iranian ISP measurements | No hardware/network | Measure per-ASN with explicit probe targets; update priors only from measured outcomes |
| Rust builds for mips/loongarch and riscv64 musl | mips/loongarch lack stable Rust std; riscv64 musl needs an external cross C toolchain | CI cross-build job now builds aarch64 and armv7 musl; decide nightly build-std for mips and a riscv cross toolchain separately |
| Procd daemon service run on OpenWrt | Init script added and syntax-checked only; no OpenWrt/procd environment | Enable `/etc/init.d/zirgozar-brain` on an x86_64/QEMU image with `brain.enabled=1`, watch a probe cycle |
| LuCI page visual/browser check | Not opened in a browser | Open `/cgi-bin/luci/admin/services/zirgozar/brain` on a router, click each action |
| `nft --check` kernel validation locally | `test-rules.sh` / `test-acl.sh` need a kernel netlink socket; this container returns `mnl.c:61: Unable to initialize Netlink socket: Protocol not supported`, so those checks now print an explicit skip and only run the shape assertions | Run on a host/CI with working nftables kernel support |
| `ucode` runtime locally | Not installed in this sandbox; Ucode-dependent tests skip (CI compiles pinned ucode and runs the independent HMAC vector) | Covered by GitHub Actions, not by this local sandbox |
| DoH/DoT DNS integrity (TLS-based), full QUIC handshake/Initial parsing, Telegram/MCP (remaining directive scope) | Crate has zero external dependencies and no TLS stack; DNS now compares UDP vs TCP and an optional trusted resolver, QUIC Version Negotiation is probed; geo files support optional SHA-256 checks and optional OpenWrt `usign` detached signatures with LKG fallback and `zgz-geo verify` | Decide on a small audited DoH/DoT path or keep plain UDP/TCP/trusted comparison; test against a real DoH/DoT endpoint only with verified tooling |
| Real upstream geo `usign` signature test | The default upstream `FDeghy/Iran-v2ray-rules` `release` directory (checked 2026-12-17 via GitHub API) publishes `.sha256sum` files but no `.sig` files, so `geo_sign_key` signature verification can only be tested with a signed mirror/stub; usign itself was tested with the real `openwrt/usign` binary | Configure `geo_sign_key` + `geoip_sig_url`/`geosite_sig_url` only when a real signed mirror exists |
| `dreamboxone/zirgozar`, `Dushnilin/tachyon`, `Dushnilin/tachyon-core` provenance/license verification | Verified 2026-12-17 via GitHub API (see ADR-001): `ysa-py/zirgozar` is an AGPL-3.0 fork of `dreamboxone/zirgozar`; `tachyon` is GPL-2.0; `tachyon-core` is a proprietary all-rights-reserved binary license | Clean-room only; `tachyon-core` must never be reused or bundled; any `tachyon` reuse needs a new ADR |
| Release workflow dry-run with the new `zgz-brain` build step and SBOM | Not run locally (workflow run in CI pending); attestation covers `release/*` after SBOM is written | Run the release workflow in test-only mode and confirm `sbom.spdx.json` is attested |


## Follow-up verification — 2026-12-17 (commit based on 864bb66)

- Base/PR head at start of session: `864bb66d0a087c68c7629e32442c797995be4066`
  (PR #21 head matched the local branch; `git fetch origin pull/21/head`).
- `zgz-brain`: `cargo fmt --check` pass, `cargo clippy --locked --all-targets
  --offline -- -D warnings` pass, `cargo test --locked --offline` pass
  (124 library tests + 12 CLI tests). New: `apply` module (LKG/rollback/safe
  mode), daemon selection + gated apply, AmneziaWG I2/I3/I4 inventory,
  persistent state default.
- `tools/gtprovision`: `gofmt -l .` clean, `go vet ./...` pass,
  `go test -race -count=1 ./...` pass; new tests for every false-success path,
  duplicate identity, expired token, token pair storage and invalid_grant.
- `contrib/github-tunnel-proxy`: `npm run check` pass, `npm test` pass
  (all 13 test files incl. backend-luci 12/12 and 103 other tests).
- Shell: `sh -n` pass on changed LuCI backend, `gt-provision.sh` and init
  script; `sh test/run.sh` run on host.
- Follow-up pass fixed GT-178..GT-184: persistent worker state flag, per-account
  duplicate lock and broader duplicate detection, exact workflow/commit/event
  verification, strict expiry metadata, canonical apply path protection,
  candidate validation, corrupt-LKG rollback failure and CLI apply gating,
  and stale-lock races. Re-ran Go race tests (19s), Rust fmt/clippy/tests
  (125 lib + 13 CLI), Node syntax + backend-luci 12/12 and `sh -n`.
- Host `sh test/run.sh` completed with `EXIT=0` on the pre-follow-up tree.
- Not run: OpenWrt/QEMU, physical router, live GitHub OAuth or provisioning,
  live ISP probes, `cargo audit`/`cargo deny`, `actionlint`, `gitleaks`,
  `shellcheck` (tools not installed). See `docs/BUG_LEDGER.md` open items
  O-101..O-110.

## Post-11ba202 verification — 2026-12-17

- `zgz-brain`: `cargo fmt --check`, `cargo clippy --locked --offline
  --all-targets -- -D warnings`, `cargo test --locked --offline` pass: **129
  library tests + 14 CLI tests**, including staged validation, timed 180 s
  confirmation with fake clock, journal crash recovery, LKG write failure,
  parent-permission preservation, symlink rejection and a two-real-process
  cross-process lock test.
- `tools/gtprovision`: `gofmt -l .` clean, `go vet ./...`, `go test -race
  -count=1 ./...` pass, including real refresh rotation/replay rejection,
  refresh crash journal/expiry/symlink cases, strict workflow event and
  pre-existing-run rejection with unique `operation_id`, loopback TLS/CONNECT
  proxy path tests, hysteresis/cooldown and API-client failover. Temporary
  refresh network/5xx failures stay retryable and do not force reauth.
- `contrib/github-tunnel-proxy`: `npm run check` pass; full `npm test`
  **115/115** pass. A focused rerun after the final installer/refresh-loop edit
  (`rotate.test.mjs`, `rotate-hardening.test.mjs`, `policy.test.mjs`) passed
  **55/55**. Full repository `sh test/run.sh` passed with **EXIT=0** (all
  suites; 19 min 12 s on this runner). No real OAuth App/account/run,
  OpenWrt/QEMU/procd, live router interfaces or hardware were available. Core
  adapters remain O-102 NOT IMPLEMENTED; GitHub App installation-token
  architecture remains O-109.
