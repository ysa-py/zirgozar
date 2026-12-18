# Threat model (zgz-brain and its integration)

## Version 6.0 control-plane and core-adapter notes

- Workflow deployment now places the managed workflow on the default branch
  (GitHub's `workflow_dispatch` prerequisite) and on the execution branch, and
  verifies exact content on both before dispatch. A differing workflow without
  the managed marker (and without prior owned state) is user-owned and is
  refused rather than overwritten.
- Visibility from UCI/LuCI is persisted in the private pending OAuth state
  (mode 0600) so a reboot cannot reset the administrator's policy to a weaker
  value; legacy pending files default to private. Existing repositories are
  never converted.
- Core adapters run only operator-configured validators/commands, reject
  protected management paths, refuse to activate without a prior baseline,
  refuse when brain is disabled or in safe mode, hold a cross-process lock,
  and restore + health-verify the baseline on any activation failure.
- The recovery init kills a hung recovery process after the grace interval, so
  a stuck child cannot block boot indefinitely; status/logging failures still
  never stop boot.


## Post-b55be7a control-plane hardening

- Permission preflight asks for Repository creation write first and treats
  Administration write as an explicit alternative, avoiding unnecessary broad
  repository administration.
- Provisioning state writes fail closed; symlinked state files or state
  directories are refused; shell queued/failed records use private noclobber
  temp files, fsync and atomic replacement. A write failure cannot report a
  successful phase.
- Existing repository visibility is checked against policy and never changed
  automatically; mismatch fails before file deployment.
- Boot recovery writes only fixed, sanitized fields (timestamp, recovery id,
  exit code, classified result/detail) to a private status file and system log;
  it never stores command output, tokens or configuration.
- Legacy state migration validates checksums, rejects symlinks, never
  overwrites a newer valid current snapshot, keeps a pre-migration backup and
  leaves the legacy directory untouched.

## Assets

- Router configuration, LAN/SSH/LuCI management path, tunnel credentials and
  private subscription URLs.
- User traffic metadata (destinations, usage) — not collected by `zgz-brain`.
- Package/release integrity and the router's flash lifetime.

## Trust boundaries

- **Browser (admin) → LuCI** — authenticated LuCI session; calls rpcd methods.
- **rpcd → `luci.zirgozar` shell backend** — root helper, bounded commands.
- **rpcd backend → `zgz-brain` CLI** — same host, fixed path
  `/usr/libexec/zirgozar/zgz-brain`, environment inherited from rpcd.
- **`zgz-brain` → network** — only when the administrator configures probe
  targets and triggers `probe` (CLI, LuCI button) or a future daemon.
- **Router → GitHub** (GitHub Tunnel helper, earlier increment) — OAuth device
  flow; token files 0600.

## Attacker capabilities and abuse cases

| Abuse case | Mitigation |
|---|---|
| Unauthenticated local or remote caller reads brain status | No new network listener. Status is exposed only through authenticated rpcd `luci.zirgozar.brain` (ACL read) and `brain_action` (ACL write). |
| Command injection via UCI values or action names | Action is matched against a fixed whitelist (`probe`, `safe-mode`, `reset`). Probe targets are validated (`host:port`, no scheme/userinfo/path, bounded length) and passed via UCI, never through a shell string built from request JSON. |
| Secret leakage through status/export/logs | Status/export never include tokens, keys, subscription URLs or raw ASN. Context is anonymized with SHA-256. `privacy::redact_*` masks credential-like keys, URLs with userinfo/query, private-key blocks, and token prefixes before display/logging. Snapshot files are 0600 in a 0700 directory. |
| SSRF / scanning via probes | Probes only use explicitly configured targets; default target lists are empty (no traffic). No redirects, no URL fetching, DNS resolution limited to 2 addresses, timeouts, retry cap 1, per-run rate limiter, bounded byte volume. |
| Hostile/corrupt snapshot crashes the CLI or corrupts state | Snapshot size cap, depth-capped JSON parser, SHA-256 checksum, version gate; corrupt/future snapshots are rejected, preserved untouched, and the engine starts from safe defaults. |
| Adaptive change locks out management or flaps | Protected-management selection never explores or switches; only-working-arm protection without validated fallback; warm-up, hysteresis, cooldowns, circuit breaker, 180 s LKG confirmation window, verified rollback, safe mode, minimum change interval. Management selection remains available in whitelist and safe mode. |
| Whitelist regime causes probe storm / core restart storm | After 2 confirming probe rounds the engine returns no arm and suppresses probes, allowing one controlled recovery pass per 600 s; no arm is trialed after confirmation in the tested simulation. |
| Tampering with release binary | Static musl build is reproducible from a zero-dependency crate with `Cargo.lock`; release signing/SBOM integration is still open (see `STATUS.md`). |

## Residual risks and assumptions

- The rpcd backend relies on LuCI authentication/ACL; a root shell attacker can
  modify the binary or state directly.
- The classifier can be trained only from confident rule-derived labels
  (≥ 0.8) produced by the engine itself; in a novel environment the priors may
  be wrong and the engine abstains (`Unknown`) instead of guessing.
- Probes measure symptoms (timeouts, resets, first-flight behaviour) and do not
  prove attribution to any censor or middlebox.
- No telemetry, but local state files contain anonymized strategy context and
  probe summaries that an attacker with root access could read.
- `tachyon-core` binaries are neither bundled nor invoked.
