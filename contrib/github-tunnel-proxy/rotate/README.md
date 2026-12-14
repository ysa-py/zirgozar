# Multi-account GitHub Tunnel rotation (OpenWrt + GitHub Actions)

One-account-at-a-time round-robin for GitHub Tunnel sessions, with anti-ban
rules, a persisted cursor, a zero-downtime hand-off and an offline fallback.
Nothing in this directory stores or transmits a GitHub token.

| File | Installed as | Role |
| --- | --- | --- |
| `gt-rotate-agent.sh` | `/usr/libexec/zirgozar/gt-rotate-agent.sh` | claims the next lease, resolves the token locally, stages the session, warms it up, switches atomically, reports the outcome |
| `gt-rotate-watchdog.sh` | `/usr/libexec/zirgozar/gt-rotate-watchdog.sh` | real reachability probing, fast switch request, hard restart with a 6-per-10-minutes budget |
| `gt-rotate-local-rr.sh` | `/usr/libexec/zirgozar/gt-rotate-local-rr.sh` | offline persisted round-robin fallback when the control plane is unreachable |
| `zirgozar-gt-rotate.init` | `/etc/init.d/zirgozar-gt-rotate` | procd service supervising both instances |
| `zirgozar_gt_rotate.config` | `/etc/config/zirgozar_gt_rotate` | UCI defaults |
| `install-gt-rotate.sh` | run on the router | idempotent installer |
| `gh-account-rotator.mjs` | `.github/` workflow helper | Actions side: one account per run, masked token |
| `propagate-github-tunnel.sh` | workstation | installs the workflow in a repository owned by every account |
| `../../.github/workflows/gt-rotate-dispatch.yml` | workflow | the dispatch/schedule entry point |
| `../../../package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/github_tunnel.js` | LuCI page | **Zirgozar -> GitHub Tunnel**: lease, ring cursor, accounts, tokens, anti-ban plan, adaptive watchdog |
| `../../../package/zirgozar/files/luci.zirgozar` | `/usr/libexec/rpcd/luci.zirgozar` | `gtrotate` (read) and `gtrotate_action` (write) ubus methods behind that page |

## Rotation contract

The agent talks to a small control plane (any HTTP service that implements
these three endpoints) and never sends a credential to it:

```
POST /api/rotation/claim      {owner, ttlSeconds, idempotencyKey, runId}
     -> 200 {leaseId, expiresAt, account:{label, tokenEnv}, standby:{...}}
     -> 429 {retryAfterMs}  when every account is cooling down or capped
POST /api/rotation/report     {leaseId, outcome: success|failure|aborted, error}
POST /api/rotation/heartbeat  {leaseId, ttlSeconds}
```

Anti-ban rules, enforced on both sides (agent and dispatcher):

* exactly one account per session; the same account is never selected twice in a row
* strict round-robin over the ring; after the last account the first one is selected again
* minimum gap between two uses of the same account plus deterministic jitter
* hourly and daily caps per account; a capped account is skipped, never retried
* exponential cooldown after a failure; three consecutive failures park the account
* state (cursor, uses, cooldowns) is persisted, so restarts and reboots do not
  reset the rotation and do not burn an extra account

## Zero-downtime hand-off

1. the agent claims the next lease while the current session still serves traffic
2. the token is written to `<session_dir>/sessions/<label>-<lease>/token` (mode 0600)
3. the `current` symlink is replaced atomically (`mv -Tf`, or `ln -sfn` on BusyBox without `-T`)
4. the switch hook (`/etc/init.d/zirgozar reload`) reloads the tunnel
5. the new session must pass `warm_checks` probes within `overlap_ms`; then the
   previous lease is released as `success`, otherwise the previous link is
   restored (rollback) and the new lease is reported as `failure`

## Adaptive probe engine (GT-105)

The watchdog does not probe on a fixed clock. `sh gt-rotate-watchdog.sh selftest`
runs the engine against fixed inputs and is part of `npm test`:

* every probe is timed from `/proc/uptime` in centiseconds (wrapped hourly, so a
  32-bit shell cannot overflow after 248 days of uptime);
* successful probes feed an EWMA (alpha 0.3). One slow answer does not move the
  baseline, a sustained drift does; a failure raises the failure counter and
  leaves the latency baseline alone;
* the interval starts at `interval` and moves by 5 s per step: down per
  consecutive failure (bounded by `interval - interval_min`), down when the
  baseline is slower than `high_latency_cs`, up when the link is healthy - then
  clamped into `[interval_min, interval_max]`;
* a sub-500 ms baseline lets one missed probe count, because a miss there is a
  break and not congestion;
* the learned state (`<ewma_cs> <failures>`) is persisted in
  `<state_dir>/adaptive.state`, so a watchdog respawn continues with what it
  learned instead of starting blind.

`option adaptive '0'` in the `watchdog` section pins the interval and the
threshold to the configured values again. The interval is never allowed below
one second: a nonsense range must not turn into a busy loop.

## Web interface (LuCI)

**Services -> Zirgozar -> GitHub Tunnel** (`zirgozar/github_tunnel`) is the
router-side control panel. It reads everything through `luci.zirgozar.gtrotate`
and changes everything through `luci.zirgozar.gtrotate_action`, so the page
works with the ACL that already exists for the rest of the application:

* lease, active account, ring cursor, tunnel reachability, watchdog state;
* the account list (label + whether a credential is stored) with add/remove.
  A token is written to `<token_dir>/<label>` with mode 0600 and is never sent
  back to the browser, to the control plane, or to a log;
* the anti-ban plan (control plane URL, router label, planned rotation, lease
  TTL, health interval and fail limit, warm-up probes, overlap, offline
  fallback, optional shared secret);
* the adaptive watchdog bounds and the live EWMA readout;
* start / stop / restart, **Switch account now** (fast switch), and **Forget
  learned state** (cooldowns, cursor, adaptive baseline - tokens untouched).

The packaged service installs disabled-by-configuration rather than
auto-started: `zirgozar-gt-rotate` is enabled when the first token is stored
and the service is started from that page. The init script refuses to start an
empty rotation (`rotation_has_token`), so a router with no accounts never fills
its log with "no account available".

## Watchdog contract

`gt-rotate-watchdog.sh` runs as the second procd instance and treats the tunnel
as dead when either signal says so:

* `<state_dir>/heartbeat` - the epoch timestamp the agent writes **atomically on
  startup and on every loop iteration** - is missing or older than
  `stale_after` (default 90s). The HTTP lease heartbeat is not a substitute: it
  is skipped for local/offline leases and only sent after a healthy probe;
* `gt-rotate-agent.sh health` fails `fail_limit` times in a row: the watchdog
  requests a fast account switch (`SIGUSR1` to the agent) and, when reachability
  does not come back within `grace` seconds, restarts the service.

Hard restarts are capped at 6 per 10 minutes, so a broken uplink cannot turn
into a restart storm.

The UCI section **names** in `zirgozar_gt_rotate.config` must stay equal to the
section types (`rotation`, `watchdog`), because the agent, the watchdog, the
init script and the installer address options as
`zirgozar_gt_rotate.rotation.<option>` / `zirgozar_gt_rotate.watchdog.<option>`
and the installer creates them with `uci set zirgozar_gt_rotate.rotation=rotation`.
`test/rotate.test.mjs` asserts the match.

## Router installation

```sh
scp contrib/github-tunnel-proxy/rotate/* root@192.168.1.1:/tmp/gt-rotate/
ssh root@192.168.1.1 'sh /tmp/gt-rotate/install-gt-rotate.sh /tmp/gt-rotate http://<control-plane>:3000'

# one token per account, mode 0600; the file name is the account label
ssh root@192.168.1.1 'umask 077; printf %s "<token>" > /etc/zirgozar/gt-tokens/gt-alpha'

# shared secret (only needed when the control plane requires x-gt-key)
ssh root@192.168.1.1 'uci set zirgozar_gt_rotate.rotation.agent_key=<secret> && uci commit zirgozar_gt_rotate && /etc/init.d/zirgozar-gt-rotate restart'

# observe
ssh root@192.168.1.1 'logread -f -e gt-rotate'
ssh root@192.168.1.1 'sh /usr/libexec/zirgozar/gt-rotate-agent.sh status'
```

All shell is BusyBox `ash` compatible: no bashisms, no arrays, no `pipefail`,
no `flock` (an atomic `mkdir` lock is used instead), and every script is
ShellCheck-clean at warning severity.

## GitHub Actions side

`gh-account-rotator.mjs` keeps `{cursor, uses, cooldowns}` in
`.gt-rotate/state.json` (restored from and saved to the Actions cache by the
workflow). Every run selects exactly one account, masks its token with
`::add-mask::`, reports the outcome and exits with a documented status code:

| exit | meaning |
| --- | --- |
| 0 | an account was selected |
| 4 | no eligible account now (`eligible=false`, `retry_after_ms` in the outputs) |
| 5 | the selected account has no token in `GT_TOKENS_JSON` |

Configure the pool with the repository secret `GT_TOKENS_JSON`
(`{"alpha":"<token>","bravo":"<token>"}`) and optionally the variable
`GT_ACCOUNTS` with per-account limits. Without the secret the workflow reports a
notice and exits successfully, so a fork with no pool never produces red runs.

To install the workflow in a repository owned by each account:

```sh
export GT_TOKENS_JSON='{"alpha":"<token>","bravo":"<token>"}'
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh --dry-run
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh --repo gh-tunnel --private
```

## Tests

`contrib/github-tunnel-proxy/test/rotate.test.mjs` runs in the existing
"GitHub Tunnel runner tests" workflow (`npm test`). It asserts the round-robin
order and wrap-around, that an account is never selected twice in a row, cursor
persistence, token masking, the hourly cap refusal, the cooldown skip and the
offline fallback journal, and that every shell helper passes `sh -n`.
