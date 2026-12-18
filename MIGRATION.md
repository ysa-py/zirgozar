# Migration notes

## Backward compatibility contract

- No existing UCI config file, section, option, list, LuCI view, route, rpcd
  method, CLI script, init service or translation was removed or renamed.
  `compat/feature-inventory.json` is the machine-readable contract and CI fails
  when a previously listed item disappears.
- The `zirgozar` config gains one additive, inactive section:

```
config brain 'brain'
	option enabled '0'
	option explore '0'
	option gamma '0.95'
	option probe_interval '300'
	option safe_mode '0'
```

Existing installations keep `/etc/config/zirgozar`; on upgrade the new section
has no effect until the administrator sets `enabled=1`. If the section is
missing entirely, `zgz-brain` uses the same safe defaults.

- The LuCI page `/cgi-bin/luci/admin/services/zirgozar/brain` is additive. It
  reports "not installed" when the optional binary is absent; all other pages
  are unchanged.
- rpcd methods `brain` and `brain_action` are additive; existing methods keep
  their names, parameters and replies.

## Optional binary and package behaviour

- `prebuilt/<arch>/zgz-brain` is installed only when the build produced it
  (`build/build-zgz-brain.sh <arch>`). On targets without a stable Rust musl
  target the binary is omitted and the package, UI and backend keep working.
- Uninstall/upgrade does not touch user data outside the package; persistent
  LKG/safety state lives in `/etc/zirgozar/brain-state` by default
  (`brain.state_dir` overrides it). Pending apply journals and the cross-process
  apply lock also live there. On upgrade, valid legacy
  `/var/run/zirgozar-brain/state.json` and `apply-pending.json` are migrated
  idempotently to `/etc/zirgozar/brain-state` when that is the configured
  default state directory: symlinks are rejected, the legacy snapshot checksum
  and journal JSON are validated, a newer valid current snapshot is kept (never
  overwritten), any replaced current file is backed up as
  `state.json.pre-migration`, writes are atomic and verified, the legacy files
  stay untouched, and a sanitized `migration-v1.json` marker records the
  outcome. The runtime `apply.lock` is not copied. `zgz-brain status` reports
  `migration` and `recovery` records. A snapshot saved with `snapshot --out`
  can still be restored explicitly.

## Migrating a future/legacy state file

- Snapshot format is versioned (`ZGZBRAIN-SNAPSHOT v1 <sha256>`). A snapshot
  with a newer version, wrong checksum or malformed JSON is rejected, kept on
  disk, and the engine falls back to safe defaults (no adaptive changes, no
  probes unless explicitly invoked).
- `zgz-brain reset` clears learned state (classifier, bandit, tuner, change
  detector) while preserving safe mode and LKG/rollback history.
- `brain.apply_enabled=1` uses a separate staged candidate (`<config>.candidate`),
  a persistent pending journal in the state directory, a genuine timed
  confirmation window (`lkg_window_secs`, default 180) with repeated health
  checks, and a cross-process `flock` (`.apply.lock`). The transaction keeps an
  independent `<lkg>.prev` previous baseline until a durable `COMMITTED`
  journal state exists; a failed confirmation can still roll back. Startup
  finalizes durable `COMMITTED`/`ROLLBACK_VERIFIED` journals without undoing a
  committed config, and rejects journal commands that differ from the current
  trusted configuration. `zgz-brain recover` and the boot-time
  `/etc/init.d/zirgozar-brain-recover` service run recovery regardless of
  `brain.enabled` or `apply_enabled`.
- `zgz-brain export` produces a redacted JSON document; it cannot be imported
  into `export` yet (import is a future additive feature).

## Rollback

- Disable the engine: `uci set zirgozar.brain.enabled=0 && uci commit zirgozar`
  (or `safe_mode=1` to stop adaptive changes only).
- Remove the UCI section, the LuCI view and the optional binary for a full
  rollback; no other Zirgozar component depends on them.

## Version 6.0 additive changes (post-`e843826`)

- Pending OAuth device files gain `visibility` (`private` default; older files
  without the field stay private). No existing state file is rewritten.
- Provisioning state gains `default_branch`, `workflow_default_branch_verified`
  and `helper_deployed`. Existing repositories may receive the managed workflow
  and rotator helper on their default branch; a differing user-owned workflow
  is refused (`workflow_owned_by_user`) and never overwritten.
- The managed repository workflow adds a `# managed-by: zirgozar-github-tunnel`
  comment line used for ownership checks.
- `zirgozar-brain-recover` accepts optional test overrides
  `ZGZ_BRAIN_RECOVER_TIMEOUT`/`ZGZ_BRAIN_RECOVER_GRACE`; production defaults are
  90 s and 5 s. No UCI option or existing section changed.
- `zgz-brain` status/support-bundle JSON adds `core_adapters`; old fields are
  unchanged.
