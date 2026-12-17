# Zirgozar status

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
| Rust unit tests | `cargo test --locked --offline` (lib) | 99 passed, 0 failed |
| Rust CLI integration tests | `cargo test --locked --offline` (`tests/cli.rs`) | 10 passed, 0 failed |
| Static musl release build (x86_64) | `sh build/build-zgz-brain.sh x86_64` | pass, 676,528 bytes, gzip 345,438 bytes |
| Cross builds (aarch64 / armv7 musl) | `sh build/build-zgz-brain.sh aarch64_cortex-a53` (RUSTFLAGS `-C linker=rust-lld`); armv7 built directly with `cargo build --release --locked --target armv7-unknown-linux-musleabihf` and the same RUSTFLAGS | pass, 597,624 / 576,484 bytes |
| Riscv64 cross build | `sh build/build-zgz-brain.sh riscv64_riscv64` | skipped with a clear message (no cross C toolchain; optional binary omitted) |
| New commands smoke test (musl binary) | `doctor --json` (16 check ids present), `daemon --once --json`, `snapshot --out`, `restore --from`, `support-bundle --json` against a temporary config | pass, no traffic without targets |
| Geo checksum and LKG fallback | new section in `sh test/test-package.sh` | pass (matching checksum verifies; mismatch refuses update and keeps old file; match installs new file) |
| SBOM generator | `python3 build/make-sbom.py <dir> <out>` on a temp dir with `SOURCE_DATE_EPOCH` | pass, SPDX-2.3 JSON with file SHA-256 and `zgz-brain` package |
| New init script syntax | `sh -n package/zirgozar/files/zirgozar-brain.init` | pass (not run under procd) |
| Deterministic simulation, 50 seeds | `zgz-brain simulate --seeds 50` | 249/250 phases recovered (max N = 50), whitelist safe 50/50, management selectable 50/50, 1 reported binomial miss |
| Package staging, view strings, translations, ACL/menu | `sh test/test-package.sh` | 345 passed, 0 failed |
| Shell syntax / BusyBox warnings for changed scripts | `sh -n` and ShellCheck 0.11 `--shell=busybox --severity=warning` on `zgz-geo`, `build-zgz-brain.sh`, `test-package.sh` | pass (rc 0) |
| i18n catalog completeness/format | `node test/test-i18n.js` | pass |
| UI unit checks | `node test/test-navigation.js`, `test-ui.js`, `test-status-ui.js`, `test-profiles-ui.js` | pass |
| npm i18n test source | `node test/test-i18n.js` | pass |
| Compatibility inventory | `python3 tools/feature-inventory/gen_inventory.py --check compat/feature-inventory.json` | pass, 0 missing |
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
| DoH/DoT DNS integrity (TLS-based), full QUIC handshake/Initial parsing, signed remote geo manifest, Telegram/MCP (remaining directive scope) | Crate has zero external dependencies and no TLS stack; DNS now compares UDP vs TCP and an optional trusted resolver, QUIC Version Negotiation is probed, and geo files support optional SHA-256 checks with LKG fallback and `zgz-geo verify` | Decide on a small audited DoH/DoT path or keep plain UDP/TCP/trusted comparison; test against a real DoH/DoT endpoint only with verified tooling |
| `dreamboxone/zirgozar`, `Dushnilin/tachyon`, `Dushnilin/tachyon-core` provenance/license verification | Not fetched in this run | Fetch pinned commits, inspect LICENSE files, record ADR; use clean-room only until resolved |
| Release workflow dry-run with the new `zgz-brain` build step and SBOM | Not run locally (workflow run in CI pending); attestation covers `release/*` after SBOM is written | Run the release workflow in test-only mode and confirm `sbom.spdx.json` is attested |
