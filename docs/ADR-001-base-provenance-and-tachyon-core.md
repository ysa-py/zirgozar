# ADR-001: Base repository, provenance and tachyon-core

Status: evidence collected; clean-room boundary confirmed (no reuse permitted).

## Context

The directive names `dreamboxone/zirgozar` as proposed upstream base,
`ysa-py/zirgozar` as fork/derivative, and `Dushnilin/tachyon` /
`Dushnilin/tachyon-core` as design/reference subjects. Earlier notes recorded
conflicting license statements for Tachyon and uncertainty about the
`ysa-py/zirgozar` lineage. The repository metadata and LICENSE files were
fetched on 2026-12-17 through the GitHub REST API and raw content endpoints
(read only; no repository was cloned or modified).

## Decision

1. Work stays in the repository the operator authorized:
   `https://github.com/ysa-py/zirgozar` (branch
   `freebuff/b8e12996595447d31dfc1ea7`). No other repository was modified,
   fetched or pushed.
2. No source code, tests, comments, binaries or assets from `tachyon` or
   `tachyon-core` were copied, linked or bundled. All resilience features
   (`zgz-brain`, probes, tuning, safety) are clean-room implementations from
   the functional requirements in the directive.
3. `tachyon-core` is **not** used at all. Its LICENSE is a proprietary,
   all-rights-reserved binary license; bundling, patching, reverse
   engineering or redistributing it is incompatible with this repository's
   AGPL-3.0-or-later license and is out of scope.
4. `tachyon` is licensed GPL-2.0-only. Copying its code into this
   AGPL-3.0-or-later work would create a license conflict; only clean-room
   implementation from documented functional needs continues.
5. `zgz-brain` is written from scratch in Rust with zero external crates
   (only `std`), license AGPL-3.0-or-later matching the repository LICENSE.

## Evidence collected on 2026-12-17 (GitHub API, read-only)

| Repository | Relationship / head SHA | License (API) | LICENSE blob SHA | LICENSE path |
|---|---|---|---|---|
| `ysa-py/zirgozar` | fork = true, default `master`, head `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a` | AGPL-3.0 | `be3f7b28e564e7dd05eaf59d64adba1a4065ac0e` | `LICENSE` |
| `dreamboxone/zirgozar` | fork = false, default `master`, head `18b7275ac2e3c81c4d6d9b47d9e7b12f1e0e2a13` | AGPL-3.0 | `be3f7b28e564e7dd05eaf59d64adba1a4065ac0e` | `LICENSE` |
| `Dushnilin/tachyon` | fork = false, default `main`, head `460e563af5b526f10a890658dbdbed773cb57b29` | GPL-2.0 | `d159169d1050894d3ea3b98e1c965c4058208fe1` | `LICENSE` (GNU GPL Version 2, June 1991) |
| `Dushnilin/tachyon-core` | fork = false, default `main`, head `50f11c5a4b66d83accbfe0679b6118f8b7b4b50e` | NOASSERTION ("Other") | `4d05bb1984fa1e1aef4f6555dce5bc109c911062` | `LICENSE` (proprietary "Tachyon Core Binary License Version 1.1, December 2026", "All rights reserved") |

- `ysa-py/zirgozar` reports `fork: true` and shares the same AGPL-3.0 LICENSE
  blob as `dreamboxone/zirgozar`; `UPSTREAM_SYNC.md` in this repository states
  it is a fork of `dreamboxone/zirgozar` with its own features.
- `tachyon-core` LICENSE text begins: "TACHYON CORE BINARY LICENSE Version 1.1
  ... Copyright (c) 2026 Dushnilin. All rights reserved. ... licensed, not
  sold." This is not an open-source license and grants no redistribution
  right.
- `tachyon` LICENSE is the unmodified GNU GPL v2 text.
- No source file from either Tachyon repository was fetched or inspected for
  implementation; only repository metadata, head SHAs and LICENSE files were
  read for this ADR.

## Remaining boundary

- The provenance of the seven files in the user-supplied
  `vip-cloud-tunnel-main.zip` (experimental tunnel runner) is separate from
  ADR-001 and remains recorded as GT-114 in `docs/BUG_LEDGER.md`.
- Any future reuse of `tachyon` code requires a renewed ADR with a pinned
  commit SHA and a GPL-2.0 / AGPL-3.0 compatibility analysis; `tachyon-core`
  binaries must not be reused.

## Consequences

- No license risk is introduced by this increment.
- Clean-room implementation continues; no Tachyon source or binary is part
  of Zirgozar.
