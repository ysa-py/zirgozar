# ADR-001: Base repository, provenance and tachyon-core

Status: provisional, partially verified.

## Context

The directive names `dreamboxone/zirgozar` as proposed upstream base,
`ysa-py/zirgozar` as fork/derivative, and `Dushnilin/tachyon` /
`Dushnilin/tachyon-core` as design/reference subjects. The directive itself
notes conflicting license statements for Tachyon (GPL-2.0-only vs GPL-3.0-only
vs later builds-only releases) and uncertainty about the `ysa-py/zirgozar`
lineage.

## Decision

1. Work stays in the repository the operator authorized:
   `https://github.com/ysa-py/zirgozar` (branch
   `freebuff/b8e12996595447d31dfc1ea7`). No other repository was modified,
   fetched or pushed.
2. No source code, tests, comments or assets from `tachyon` or `tachyon-core`
   were copied. The resilience features in this increment are clean-room
   implementations from the functional requirements in the directive.
3. `tachyon-core` binaries are not bundled, patched, redistributed or
   reverse-engineered. No integration was attempted.
4. `zgz-brain` is written from scratch in Rust with zero external crates
   (only `std`), license AGPL-3.0-or-later matching the repository LICENSE.

## Evidence collected in this run

- Local Git remote: `origin = https://github.com/ysa-py/zirgozar.git`.
- `UPSTREAM_SYNC.md` in the repository states `ysa-py/zirgozar` is a fork of
  `dreamboxone/zirgozar` with its own features; the repository contains OpenWrt
  package files, LuCI views, rpcd backend, build scripts and tests (verified by
  reading the tree, not just metadata).
- Repository `LICENSE` exists at the root; no Tachyon source is present in this
  tree.

## Not verified yet (blocking any reuse decision)

- Exact LICENSE files, headers, tags and commit SHAs of
  `dreamboxone/zirgozar`, `Dushnilin/tachyon` and `Dushnilin/tachyon-core` were
  not fetched in this run.
- Therefore the GPL-2.0-only vs GPL-3.0-only vs proprietary question for
  Tachyon and the exact ancestry between the two Zirgozar repositories remain
  unresolved. Until resolved, only clean-room implementation continues.

## Consequences

- No license risk is introduced by this increment.
- Any future reuse of Tachyon/tachyon-core requires a renewed ADR with pinned
  commit SHAs, LICENSE hashes and a compatibility analysis.
