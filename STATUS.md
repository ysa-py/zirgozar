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
| Rust unit tests | `cargo test --locked` (lib) | 86 passed, 0 failed |
| Rust CLI integration tests | `cargo test --locked` (`tests/cli.rs`) | 9 passed, 0 failed |
| Static musl release build | `cargo build --release --locked --target x86_64-unknown-linux-musl` | pass, 660,144 bytes, gzip 337,169 bytes |
| New commands smoke test (musl binary) | `doctor --json`, `daemon --once --json`, `snapshot --out`, `restore --from`, `support-bundle --json` against a temporary config | pass, no traffic without targets |
| New init script syntax | `sh -n package/zirgozar/files/zirgozar-brain.init` | pass (not run under procd) |
| Deterministic simulation, 50 seeds | `zgz-brain simulate --seeds 50` | 249/250 phases recovered (max N = 50), whitelist safe 50/50, management selectable 50/50, 1 reported binomial miss |
| Package staging, view strings, translations, ACL/menu | `sh test/test-package.sh` | 344 passed, 0 failed |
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
| Rust builds for arm/aarch64/riscv64/mips/loongarch | Only x86_64 musl built; mips/loongarch lack stable Rust std | Build arm/aarch64/riscv64 in CI; decide nightly build-std for mips after review |
| Procd daemon service run on OpenWrt | Init script added and syntax-checked only; no OpenWrt/procd environment | Enable `/etc/init.d/zirgozar-brain` on an x86_64/QEMU image with `brain.enabled=1`, watch a probe cycle |
| LuCI page visual/browser check | Not opened in a browser | Open `/cgi-bin/luci/admin/services/zirgozar/brain` on a router, click each action |
| DoH/DoT DNS integrity, QUIC handshake, signed geo-data refresh, Telegram/MCP (remaining directive scope) | Out of this increment | Implement additively in following increments, test-first. (Doctor/quick-fix, snapshot/restore, support bundle and opt-in daemon are now added.) |
| `dreamboxone/zirgozar`, `Dushnilin/tachyon`, `Dushnilin/tachyon-core` provenance/license verification | Not fetched in this run | Fetch pinned commits, inspect LICENSE files, record ADR; use clean-room only until resolved |
| CodeQL/SBOM/signed release for `zgz-brain` | Not wired into release.yml yet | Add to release pipeline and verify with a dry-run package build |
