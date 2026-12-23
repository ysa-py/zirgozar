# Assumptions — every one of them is load-bearing

Reviewed: 2026-12-23. Each row says what is assumed, why the work depends on
it, and what happens if it turns out to be false.

| # | Assumption | Why it matters | If false |
|---|---|---|---|
| A1 | `releases/latest` for `XTLS/Xray-core` resolves to a release whose `freedom` config declares `json:"firewall"` (26.12.22 and later do) | the generated block outbound for the current official core is `freedom` + `firewall` | `xray_block_outbound` probes the binary's struct tags rather than a version string, so it still picks correctly; only the *reason* changes |
| A2 | An Xray core that does **not** declare `json:"firewall"` enforces `blackhole` and `finalRules` | those are the two schemas used for older cores | measured directly on v26.11.9 and patterniha 26.11.20 (`test/test-block-enforcement.sh`); a future core removing `blackhole` would fail the suite loudly |
| A3 | Xray ignores unknown JSON keys silently | this is exactly why `xray run -test` cannot detect the BLOCK-001 fail-open | if a future core *warns* on unknown keys, the fail-open becomes visible but the refusal in `find_xray` is still the correct behaviour |
| A4 | A shell-script test stand-in for a core is not an Xray, and must not be judged by struct-tag probes | `find_xray`'s refusal deliberately falls through to the `-test` check for files with neither `json:"finalRules"` nor `json:"firewall"` | a stand-in that mimics an old Xray would be refused — which is the desired outcome |
| A5 | GitHub-hosted Ubuntu runners have `::1` and the suites in `release.yml` step 63 never skip | `run_suite` fails on any `^  skip` line | the block-enforcement suite would go red with an explicit reason; that is preferred to a hidden skip |
| A6 | `RIG_XRAY` names a real Xray binary when set | the block-schema probe reads it | probing fails → `blackhole` → still blocks, but a 26.12.x core would print a notice and the profile suites would fail visibly |
| A7 | The rig wrapper `$RIG/core/xray` is a `#!/bin/sh` trampoline, not the core | struct-tag probes on it return false; the probe therefore reads `ZGZ_XRAY_BIN`/`RIG_XRAY`/`xray_preferred` first | if a rig ever inlines the real binary, the probe still works (it is the real binary) |
| A8 | `blackhole` is never *removed* in a core this project supports | it is the fail-closed default when nothing can be probed | `test/test-block-enforcement.sh` fails on that core, and `find_xray` refuses the configuration |
| A9 | A balancer without `fallbackTag` answers from the default outbound | measured on 26.12.22; it is why `zgz-mkconfig` always writes `fallbackTag` | the static assertion in the new suite would need to change with the generator, not with the assumption |
| A10 | No test in this repository may be deleted, skipped-to-green, or have an assertion removed | standing instruction; every fix here changed the product instead | — |
| A11 | The OpenWrt SDK host and the AC-1304 hardware are unavailable in this environment | APK build and hardware acceptance are reported BLOCKED / HARDWARE-PENDING, never as PASS | — |

Anything not listed here is either measured in the run that produced it or
labelled `BLOCKED`, `NOT RUN` or `HARDWARE-PENDING` in `TEST-REPORT.md`.
