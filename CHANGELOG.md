# Changelog / یادداشت‌های انتشار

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

## Unreleased — adaptive engine (zgz-brain)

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
