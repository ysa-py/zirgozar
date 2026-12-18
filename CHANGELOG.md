# Changelog / یادداشت‌های انتشار

## 2026-12-18 Version 6.0 repair

- fix(gt-provision): deploy and verify the managed workflow and rotator helper on both the repository default branch and the custom execution branch; verify the default-branch workflow before `workflow_dispatch`; read and check every job conclusion; preserve user-owned workflows; keep retries and interrupted deployments idempotent (GT-208).
- fix(gt-provision): propagate and persist `provision_visibility` through the GitHub App Device Flow (`device-start` flag, private pending OAuth state, reboot recovery, `device-poll` -> `runProvision`); legacy pending files default to private (GT-209).
- fix(zirgozar-brain-recover): enforce the recovery deadline with SIGTERM, grace interval and SIGKILL using BusyBox-compatible shell; classify 137/143 as timeout (GT-210).
- feat(zgz-brain): add real core adapter contract and implementations for Xray, sing-box, sing-box-lx, Mihomo, WireGuard, AmneziaWG and WARP with mount/validation/staging/activation/health/connectivity/rollback guards, manifest in status/support bundle, and mock-executable tests (GT-211; real-runtime validation still open O-102).
- test(gt-provision): add three-identity multi-account isolation harness (GT-212).


Zirgozar publishes human-readable Persian and English release notes for users in [GitHub Releases](https://github.com/dreamboxone/zirgozar/releases). Version-specific source notes are maintained in [the release notes directory](.github/release-notes/README.md). The release workflow checks both languages before publishing.

زیرگذر تغییرات هر نسخه را به فارسی و انگلیسی در بخش Releases منتشر می‌کند. فهرست زیر به یادداشت رسمی نسخه‌ها ارجاع می‌دهد؛ متن اصلی در همان صفحه انتشار نگهداری می‌شود.

## Recent published releases

- [v5.9.19-r2](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.19-r2) — 2026-12-10
- [v5.9.19-r1](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.19-r1) — 2026-12-10
- [v5.9.18-r2](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.18-r2) — 2026-12-09
- [v5.9.18-r1](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.18-r1) — 2026-12-09
- [v5.9.17-r5](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.17-r5) — 2026-12-08
- [v5.9.17-r4](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.17-r4) — 2026-12-08
- [v5.9.17-r2](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.17-r2) — 2026-12-08
- [v5.9.17-r1](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.17-r1) — 2026-12-08
- [v5.9.15-r1](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.15-r1) — 2026-12-06
- [v5.9.12-r10](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.12-r10) — 2026-12-03

See the [complete release archive](https://github.com/dreamboxone/zirgozar/releases) for older versions and upgrade guidance. Security reporting: [SECURITY.md](SECURITY.md).



### Unreleased follow-up — least-privilege permissions, durable provisioning state, visibility and legacy migration (2026-12-18, post-b55be7a)

- Repository creation preflight now prefers `Repository creation: write`, names `Administration: write` only as the accepted alternative, and lists `Metadata: read` separately (GT-202).
- Provisioning state transitions now fail closed on persistence errors (`STATE_PERSISTENCE_FAILED`), check every phase write, reject symlinked state files/directories, and shell state writers use atomic fsynced temp files. A failed write never reports success; retry reconciles existing GitHub state (GT-203).
- New repositories with a custom branch now create that branch from the verified default-branch commit, verify the ref and reconcile an already-created branch without force-updates; ordinary existing repositories with a missing branch still fail (GT-204).
- Added `provision_visibility` (default `private`, explicit `public` opt-in) with CLI/UCI/LuCI validation and status fields. Existing repository visibility is never changed automatically; mismatch fails with `visibility_mismatch` (GT-205).
- Boot recovery is bounded without requiring a `timeout` applet, records a private sanitized `recovery-status.json` plus system log entry, and exposes it in `zgz-brain status` and support bundle (GT-206).
- Legacy `/var/run/zirgozar-brain` snapshot and pending journal migrate safely and idempotently to the persistent state directory, with checksum validation, symlink rejection, backup, no overwrite of newer current state and a sanitized marker (GT-207, O-108 closed).
- Multi-account architecture is documented and tested for isolation: each provisioned repository receives only its own `{label: token}` secret; local lease/round-robin selects among local accounts and refresh tokens never enter repository secrets.

### Unreleased follow-up — true GitHub App flow, unified transport, secret sync marker and two-phase LKG (2026-12-18, post-fa8615d)

- GitHub App device flow is now a separate authentication model (`github_app_device_flow`, default) that requests only `offline_access`; legacy OAuth App (`legacy_oauth_app`) remains explicitly selectable and stored per credential. UCI exposes `oauth_provider` and `github_app_client_id`; existing OAuth tokens without a provider stay legacy and are never relabeled.
- Device-start, device-poll and refresh now use the same explicit multi-path transport as REST provisioning. Invalid `GT_PATHS_JSON` fails closed before any OAuth/refresh request. Linux interface paths use real `SO_BINDTODEVICE` and fail closed when binding is unavailable.
- Token refresh no longer replays an ambiguous transport failure. Secret synchronization uses a non-secret generation marker, avoids unchanged `GT_TOKENS_JSON` PUTs, repairs a missing secret, and keeps failed syncs pending. Fixed reading the public provisioning state file for secret updates.
- `zgz-brain apply` now uses a two-phase transaction with an independent previous LKG baseline kept until durable commit. A failed `safety.confirm()` can roll back. Journal states distinguish commit-intent, committed and rollback-verified; cleanup failure never hides a durable committed journal, and startup finalizes committed/rollback-verified states without rolling back committed config. Unknown journal commands/paths fail closed.
- Recovery is independent of `brain.enabled` and `apply_enabled`: `run_cycle` recovers first, CLI `recover` exists, and the package installs/enables the boot-time `zirgozar-brain-recover` service.
- Permission failures now report endpoint-specific required permissions, corrective action and safe-retry guidance. Added tests for the new provider, transport, binding, refresh, secret marker, journal, recovery and CLI paths.

### Unreleased follow-up — token refresh, strict run correlation, connectivity and timed LKG (2026-12-17, post-11ba202)

- feat(gtprovision): OAuth App device flow now requests `repo workflow offline_access`
  and stores an atomic versioned access/refresh token generation plus both expiry
  timestamps. New `refresh` command performs the official device-flow refresh
  grant (client ID + refresh token, no client secret) under a per-account lock,
  uses a pre-exchange crash journal, rotates the refresh token, records the new
  lifetime and reports `reauth_required` for expired/revoked/replayed grants.
  `provision` refreshes an expired stored token; `refresh-worker`, boot `resume`
  and a supervised periodic `refresh-loop` update `GT_TOKENS_JSON` with fresh
  access tokens (refresh tokens never enter repository secrets).
- fix(gtprovision): workflow verification now rejects empty/wrong events, pins
  the exact branch and commit, ignores runs that existed before dispatch and
  requires a unique `operation_id` embedded in the run title from the updated
  workflow (`run-name`).
- feat(gtprovision): optional explicit multi-path GitHub transport
  (`github_paths_json` / `GT_PATHS_JSON`) for direct HTTPS, trusted HTTP(S)
  proxy, VPN/interface and IPv4/IPv6 paths, with bounded scoring, cooldown and
  hysteresis, DNS/TCP/TLS/HTTP/auth/rate-limit classification, credential
  redaction and failover; no automatic public proxy and no TLS verification
  bypass. New `connectivity` command prints path status.
- fix(zgz-brain): candidate config is staged in `<config>.candidate` and
  validated there while live config stays unchanged (validator gets the staged
  path as argv[1] and `ZGZ_CANDIDATE`); activation is atomic. Apply now runs a
  genuine timed confirmation window (`lkg_window_secs`, default 180 s) with
  repeated independent health checks, a persistent pending journal with
  startup/crash recovery, verified new-LKG durability before commit, refusal
  of a missing baseline, and safe mode on unverified rollback.
- fix(zgz-brain): atomic writes preserve existing parent-directory permissions,
  reject symlinked parents/destinations, and no longer chmod arbitrary core
  config directories. Added cross-process `flock` apply lock (closes O-107)
  with a two-process CLI regression test.
- docs: corrected `MIGRATION.md` to the persistent
  `/etc/zirgozar/brain-state` default and documented the new apply, refresh,
  verification and connectivity behavior.

### Unreleased follow-up — provisioning verification and brain apply loop (2026-12-17)

- fix(gtprovision): provisioning no longer reports success when the workflow is
  missing or disabled, or when the dry-run verification run failed, was
  cancelled, skipped, timed out or never finished. An explicit state field
  records every phase (`QUEUED` … `VERIFICATION_PASSED`, `PROVISIONED_UNVERIFIED`,
  and distinct failure states); verification disabled reports
  `PROVISIONED_UNVERIFIED`, timeout keeps the run ID, and duplicate numeric
  GitHub identities are refused.
- fix(gtprovision): expired stored tokens are detected (`token_expired`,
  `REAUTHORIZATION_REQUIRED`); device-flow refresh token and expiry metadata
  are stored atomically under a per-label lock with mode 0600; `invalid_grant`
  is terminal.
- fix(github-tunnel-provision): provisioning job/OAuth state defaults to
  persistent `/etc/zirgozar/gt-provision` instead of tmpfs `/var/run`; locks
  stay in `/var/run/zirgozar-gt`, stale locks with a recycled PID are treated
  as stale, and a still-valid pending device authorization is resumed instead
  of minting a new code.
- feat(zgz-brain): daemon cycle now selects an arm and can run a real staged
  apply (`brain.apply_enabled=1`, off by default) with LKG backup, independent
  health verification, verified rollback and safe mode on failed rollback.
  Protected management paths are refused; commands run without a shell and with
  bounded timeouts. New CLI command `apply`.
- feat(zgz-brain): AmneziaWG I2/I3/I4 presets added to the arm inventory; brain
  state default changed to persistent `/etc/zirgozar/brain-state`.
- fix(gtprovision): the LuCI provisioning worker now gives the helper the
  persistent `provision_state_dir`, not `/var/run`, so queued jobs are replaced
  by the real result and boot resume does not loop. Duplicate numeric GitHub
  identities are serialized with a per-account `flock` and checked across
  unverified, running and failed records. Empty workflow state, unrelated
  commit SHA/event and unreadable run timestamps are rejected. Malformed or
  symlinked token expiry metadata requires reauthorization. Stale-lock
  acquisition fails closed and a fresh lock without a pid is treated as busy.
- fix(zgz-brain): apply path protection now canonicalizes paths (so repeated
  slashes and `.` segments cannot bypass `/etc/config/` protection), protects
  additional management files such as `/etc/resolv.conf`, hosts and crontabs,
  stages the candidate before validation, refuses to treat a missing or
  corrupted LKG as verified rollback, and requires `apply_enabled=1` for the
  explicit `apply` command. Remaining: no cross-process apply lock (O-107).

## Unreleased — adaptive engine (zgz-brain)

- fix(stats/common): `write_if_changed` and the traffic state/flush writes in
  `zgz-stats` now write a temporary file beside the destination and rename it
  into place, so a power cut or full disk leaves the previous file whole
  instead of an empty or half-written one (state, selected-node metadata,
  subscription keeps, kill-switch range lists).
- fix(zgz-brain): UDP and QUIC probes now ignore replies from a wrong source
  address and keep reading until the deadline (QUIC skips non-VN and
  wrong-source packets instead of reporting no response); the DNS parser
  rejects truncated (TC=1) responses; the throughput probe now starts the
  second-half clock when the first half completes, so a pause before the
  first second-half read is counted and a slow second half is detected.
- fix(zgz-brain): `Tuner::record` tracks `known_good` per context key (a new
  context starts with no baseline) and updates the global `best` only on a
  global improvement. Tuner and classifier JSON now reject negative/NaN/
  fractional counts (old snapshots still load).
- fix(amnezia): `saveAccount` now fsyncs the account file before close and the
  parent directory after rename and returns sync errors, so a saved private
  key is durable and not reported saved when the sync fails.
- fix(zgz-brain): `StateStore::load` now checks the snapshot size from file
  metadata before reading it, so an oversized file cannot be loaded into
  memory on a small router. Atomic snapshot writes now return directory
  open/sync errors instead of ignoring them, so a write is not reported
  durable when the rename was not synced. `probe_dns_expected` validates and
  deduplicates IP addresses (invalid entries are ignored with a warning),
  `doctor --fix` refuses a `state_dir` path that is a regular file without
  changing it, and probe evidence JSON rejects negative/oversized `samples`
  and negative `timestamp`. The rpcd `safe-mode` action now reports an error
  when the UCI set/commit fails. Older snapshots remain valid.
- fix(build): `build/make-sbom.py` now recognises table-form dependencies
  (`[dependencies.NAME]`) instead of describing such a crate as std-only, and
  reads the package version only from `[package]`.
- test(gt-auth): the Ucode HMAC signer test now rejects an expiry of +120s
  instead of exactly +60s. The signer's one-second clock can tick between
  the Python clock read and the signer check, turning +60s into a valid 59s
  window; that clock race made CI fail intermittently at step 29.
- test(profiles): the live-worker manifest assertions now poll with a bounded
  timeout instead of fixed sleeps, so a loaded host does not fail the test
  before the worker publishes its manifest row.
- test(route-monitor): the restart-budget test now advances an optional
  test-only clock file (`ZGZ_NOW_FILE`; production keeps real `date +%s`), so
  cooldown and backoff checks do not depend on slow-host tick duration.
- fix(zgz-brain): snapshot restore keeps the current UCI `min_confidence`,
  `lkg_window_secs` and `circuit_k` instead of snapshot defaults, restores
  `suppressed_probe_rounds`, and persists the safety change-rate-limit
  timestamp and each bandit arm's consecutive-failure streak. Older snapshots
  still load. `zgz-gt-provision` now reports directory fsync failures when it
  saves state, so a state write is not called durable when the sync failed.
- feat(zgz-brain): optional `probe_http_target` UCI key gives the throughput
  collapse probe its own plain-HTTP `host:port` endpoint. When it is empty the
  old first-TLS-target fallback is unchanged. With only `probe_http_target`
  set, the round counts as configured and runs without a TLS target. Loopback
  regressions cover the explicit target and the old fallback.
- fix(zgz-brain): safe mode is now sticky when a saved snapshot loads. A
  snapshot with `safe_mode=false` can no longer clear a newer UCI
  `safe_mode=1` or `--safe-mode`, a `rollback_failed` snapshot always implies
  safe mode, and the daemon cycle also checks the config `safe_mode`. Added
  unit and CLI regressions that prove no probe traffic and no state write.
- fix(zgz-brain): `probe` (CLI and the LuCI rpcd `probe` action) now refuses to
  send traffic or train/save state when `brain.enabled=0` or safe mode is
  active (including stored safety state and `--safe-mode`); regression test
  proves no connection and no state file.
- docs(adr): ADR-001 now records the verified 2026-12-17 provenance/license
  evidence: `tachyon` is GPL-2.0, `tachyon-core` is a proprietary binary
  license (all rights reserved), and `ysa-py/zirgozar` is an AGPL-3.0 fork of
  `dreamboxone/zirgozar`; clean-room boundary confirmed, no reuse allowed.
- feat(geo): optional detached OpenWrt `usign` signature verification for
  `geoip.dat`/`geosite.dat` via `geo_sign_key` + `geoip_sig_url` /
  `geosite_sig_url`. When a key is configured, update requires an HTTPS
  signature that verifies before replacing either file, and keeps the last
  good data+signature pair on any failure; `zgz-geo verify` checks both.
  Tested with a real `openwrt/usign` binary (346/346 with usign, 345/345 and
  one explicit skip without it).
- test: firewall ruleset suites now skip only the `nft --check` assertions when
  the container has no kernel netlink socket (shape assertions still run);
  route-monitor restart-budget test has a wider cooldown margin so slow hosts
  do not false-fail.

- fix(zgz-brain): DNS probe now rejects responses from a wrong source address,
  validates transaction id and question echo, compares UDP vs TCP answers and an
  optional trusted resolver (`probe_dns_trusted_server`). UDP timeouts are no
  longer reported as reachable; `external_all_failed` is derived from two
  definitive TCP+TLS failures so real probes can confirm a whitelist-like
  regime; an incomplete DNS pair no longer creates an empty probe round.
- feat(zgz-brain): bounded QUIC Version Negotiation probe (1200-byte greased
  long-header packet, version list parsing, informational `quic_vn` field),
  strategy context options `context_asn` / `context_access` (raw ASN never
  stored or shown) with UTC 6-hour bucket, and a 16-check `doctor` catalogue
  (permissions, writability, DNS pair, parameter ranges, context, clock);
  `quick-fix` also tightens a loose snapshot mode to 0600.
- feat(geo): optional `geoip_sha256` / `geosite_sha256` checksum verification for
  downloaded geo files with last-known-good fallback, and `zgz-geo verify`.
- build(zgz-brain): aarch64/armv7 musl builds use `rust-lld`; riscv64 musl is
  skipped unless a cross C toolchain exists; the release build matrix now
  builds the optional binary per arch and the release job generates a
  deterministic SPDX 2.3 SBOM (`build/make-sbom.py`) before attestation; CI
  adds aarch64/armv7 cross-build gates.

- feat(zgz-brain): new zero-dependency Rust crate with bounded probes (TCP,
  TLS first-flight, SNI target/decoy, UDP datagram, plain DNS, HTTP throughput
  collapse, conservative RST indicator), bounded online regime classifier with
  abstain, deterministic discounted-UCB selector with management and
  only-working-arm protection, CUSUM/ADWIN-lite change detection, 180 s LKG
  confirmation gate with verified rollback and circuit breaker, bounded desync
  tuner, checksummed atomic snapshots and redaction. Disabled by default
  (`brain.enabled=0`), no daemon loop yet, CLI + authenticated rpcd methods
  (`brain`, `brain_action`) + LuCI page "Adaptive Engine".
- Packaging: optional `prebuilt/<arch>/zgz-brain` (static musl for x86_64,
  aarch64, armv7, riscv64 via `build/build-zgz-brain.sh`; other targets skip
  cleanly), UCI `brain` section, ACL/menu/navigation entries, Persian/Chinese/
  Russian translations.
- feat(zgz-brain): opt-in procd service `/etc/init.d/zirgozar-brain`
  (not enabled by default; exits unless binary present and `brain.enabled=1`),
  `daemon` loop command (`--once` for one cycle), `doctor` / `quick-fix`
  safe local repairs (state dir 0700, stale temp files, quarantine invalid
  snapshot as `.corrupt` mode 0600), checksummed `snapshot --out` /
  `restore --from`, redacted `support-bundle`, and rpcd actions `doctor` /
  `quick-fix`. Inventory check now treats counts as monotonic.
- Compatibility: `compat/feature-inventory.json` + `tools/feature-inventory`
  gate in `.github/workflows/brain.yml`; reports `AUDIT-REPORT.md`, `STATUS.md`,
  `THREAT-MODEL.md`, `MIGRATION.md`, `BENCHMARKS.md`,
  `docs/ADR-001-base-provenance-and-tachyon-core.md`, `docs/fa/brain.md`.
- به فارسی: موتور تطبیقی محلی (zgz-brain) با موتور ایمنی و بازگردانی، صفحه وب
  «موتور تطبیقی»، بخش تنظیمات `brain` (پیش‌فرض خاموش) و فهرست سازگاری اضافه شد.
  کاوش‌ها فقط روی هدف‌های تنظیم‌شده اجرا می‌شوند و هیچ کاوش یا سرویس پس‌زمینه‌ای
  به طور پیش‌فرض فعال نیست. این تغییرها روی روتر واقعی آزمایش نشده‌اند.
