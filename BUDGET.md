# Budget — resources this tree is allowed to spend

Reviewed: 2026-12-23. A budget here is a *contract with the target device*, not
a measurement of this sandbox. Where a number has not been measured on real
hardware it is marked `UNMEASURED`; nothing in this file is presented as a
hardware result.

## Target

Google WiFi AC-1304 ("Gale"): Qualcomm IPQ4019, 512 MB RAM, ~4 GB eMMC,
ARM Cortex-A7 NEON, OpenWrt `ipq40xx/chromium`, package arch
`arm_cortex-a7_neon-vfpv4`. No NSS/hardware-offload assumption is made.

## Hard limits

| Resource | Budget | Enforced by |
|---|---|---|
| Resident memory, idle service | ≤ 12 MB above baseline | `zgz-profile` worker count is fixed per profile; no per-connection process |
| Resident memory, peak (profile + core + resolver) | ≤ 96 MB | `test/benchmark-throughput.py`, QEMU smoke |
| File descriptors per worker | ≤ 256 | Xray `policy.system` buffer/level settings written by `zgz-mkconfig` |
| Concurrent worker processes | bounded by the profile definition; never unbounded per route | allocator in `zgz-profile`, `test/test-profile-ports.sh` |
| Log file | rotated, bounded (`/tmp/log/zirgozar.log`) | `log_line` rotation; `GT-008` |
| Restart attempts | bounded budget with cooldown, re-armed only after sustained health | `zgz-profile` `_rmax`/`_rcool` |
| Actions sessions | ≤ 1 selected account at a time, ≤ 1 selection per account per day, jitter ≤ 15 min | `contrib/github-tunnel-proxy/rotate/` |
| Flash writes | configuration replaced atomically, previous version kept until validated | update path, `test/test-backup.sh` |

## Known costs that are accepted

* The block-outbound schema probe reads a few kilobytes of a ~47 MB binary at
  configuration-generation time only — not per connection, not per probe.
* `find_xray` runs `xray run -test` per candidate core; that is pre-existing
  behaviour and is the only way to ask a core the same question the run will.
* Geo rules are written only when the geo files are present; a missing file
  refuses to start rather than degrading to send-everywhere.

## Not measured

| Item | Status |
|---|---|
| Peak RAM / CPU / startup / package size on the AC-1304 | **HARDWARE-PENDING** (`hardware-test.sh` has not run on the device) |
| 64 MB and 128 MB memory-class runs | **NOT RUN** in this session |
| Cross-architecture runtime (mipsel_24kc, mips_24kc, armv7) | cross-**build** is covered by CI; runtime is **NOT RUN** |
| Session memory and connection count under load | **UNMEASURED** |

`hardware-test.sh` is the instrument that turns every `HARDWARE-PENDING` row
above into a number. Until it has run on a physical AC-1304, no row may be
reported as met.
