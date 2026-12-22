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
| `../../../zgz-brain/src/gt_plan.rs` (`zgz-brain gt-plan`) | `/usr/libexec/zirgozar/zgz-brain` (optional package) | local Rust spacing advisor over the ring JSON; shell fallback when absent |
| `../../../package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/github_tunnel.js` | LuCI page | **Zirgozar -> GitHub Tunnel**: lease, ring cursor, accounts, tokens, anti-ban plan, adaptive watchdog |
| `../../../package/zirgozar/files/luci.zirgozar` | `/usr/libexec/rpcd/luci.zirgozar` | `gtrotate` (read) and `gtrotate_action` (write) ubus methods behind that page |

## Rotation contract

The agent talks to a control plane implementing these three endpoints. The URL must use HTTPS for any non-loopback host; clear-text HTTP is accepted only for localhost/127.0.0.1. TLS certificate and hostname validation remain enabled. The shared `agent_key` is read from private UCI configuration and is passed to curl through stdin, never through process arguments. Authenticated calls require curl; unsafe wget/uclient-fetch argv fallbacks are refused:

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
  (fifteen-minute window by default, widened after failures, one-hour cap)
* hourly and daily caps per account; a capped account is skipped, never retried
* exponential cooldown after a failure: every consecutive failure doubles the wait (up to
  six hours) and a reported `success` resets the streak; a failed previous-lease report is
  queued durably and retried instead of being lost
* state (cursor, uses, cooldowns) is persisted, so restarts and reboots do not
  reset the rotation and do not burn an extra account

## Same-dispatch failover, automatic dependencies and the local brain

Three behaviours keep the ring self-healing without any server of your own:

* **Fail over inside one dispatch.** Account 2 failing verification no longer
  ends the run: it is reported (exponential cooldown), and the workflow asks
  the dispatcher for the next eligible account — account 3, then back to
  account 1 after the last — verifying and reporting each attempt, at most
  five extra attempts per dispatch. Caps, cooldowns, min-gap+jitter and the
  anti-repeat rule apply to every attempt, and each attempt still verifies
  exactly one account, so a broken pool cannot turn one dispatch into a
  burst against every credential. This is bounded control-plane work, not
  unlimited runner time: see `docs/POLICY_RISK.md` for why the workflow must
  never become a tunnel host or a way to multiply allowances.
* **Dependencies install themselves on OpenWrt.** `zgz-deps install gt`
  installs only the rotation prerequisites (`curl ca-bundle jshn flock ucode
  ucode-mod-digest`); the LuCI page's **Install dependencies automatically**
  button runs it as a background job and the page then shows the missing
  list clearing. The standalone `install-gt-rotate.sh` does the same thing
  before copying any file (`GT_SKIP_DEPS=1` opts out) and refuses to report
  success while a required package is still missing.
* **Local Rust brain (optional).** `zgz-brain gt-plan` reads the ring as one
  JSON document on stdin (`gt-rotate-local-rr.sh plan-json`) and returns the
  next account in strict ring order plus dynamic spacing advice: a
  deterministic jitter inside a window that widens after failures
  (15 minutes by default, one-hour cap) and the exponential cooldown. It is
  a small deterministic scorer — offline, stateless, no token ever enters
  it. When the binary is absent, `gt-rotate-local-rr.sh plan` falls back to
  the shell ring planner, so nothing depends on it. The LuCI
  **Local brain recommendation** row and **Ask the local brain** button show
  its current advice.

  All three planners — the JS dispatcher (`gh-account-rotator.mjs`), the
  shell fallback (`gt-rotate-local-rr.sh`) and the Rust advisor
  (`zgz-brain gt-plan`) — implement the same spacing **contract**: strict
  ring order with the anti-repeat rule; a jitter window that starts at the
  configured value (900s by default), widens by one extra window per
  consecutive failure (at most three) and never exceeds one hour; and an
  exponential failure cooldown (`×2^(streak-1)`, at most four doublings,
  capped at six hours). Enforcement differs at the edges: the JS
  dispatcher's config validation *rejects* `jitterSeconds` above the cap,
  while the shell and Rust planners *clamp* defensively. The deterministic
  mixes themselves differ per implementation, so the numeric jitter the
  shell fallback or the brain advises need not be bit-identical to the JS
  dispatcher's — the pick and cooldown decisions agree, the exact jitter
  seconds are per-planner advice computed from the same inputs.

### Router-only setup (no other computer needed)

1. Install the Zirgozar package on the OpenWrt router (the release `.apk`/
   `.ipk` already declares the rotation dependencies; anything still missing
   is one click on **Install dependencies automatically** in LuCI).
2. Open **Services -> Zirgozar -> GitHub Tunnel**, set the public GitHub App
   client ID, and use **Connect with GitHub** once per account (device code
   on the phone browser is enough). With *Automatically provision after
   approval* on, the router itself creates the private `gh-tunnel` control
   repository per account, installs the dispatch workflow there and stores
   that account's secret — no workstation step.
3. Add further accounts the same way (or store a legacy PAT per label). The
   router keeps the ring order from the labels you connect; the Actions
   cursor then walks 1 -> 2 -> 3 -> 1 ..., skipping capped/cooling accounts
   and failing over inside a dispatch when a credential dies.
4. Press **Start**. Tokens stay on the router (mode 0600 per label) and are
   refreshed automatically in GitHub App mode.

## Zero-downtime hand-off

1. the agent claims the next lease while the current session still serves traffic
2. the token is written to `<session_dir>/sessions/<label>-<lease>/token` (mode 0600)
3. the `current` symlink is replaced atomically (`mv -Tf`, or `ln -sfn` on BusyBox without `-T`)
4. the switch hook (`/etc/init.d/zirgozar reload`) reloads the tunnel
5. the new session must pass `warm_checks` probes within `overlap_ms`; only after
   the state is persisted is the previous lease retired with outcome `success`.
   A failed release is written to `<session_dir>/pending-reports/` and retried, so
   an old lease cannot silently stay active beside the new one;
6. a missing token, a failing file write, a non-zero switch hook or a failed
   warm-up of a later session restores the previous link, runs the hook again,
   re-checks the old session and reports the new lease as `failure`. The previous
   lease is never released as success in that case;
7. the FIRST lease of a run has no healthy session to fall back to, and a cold
   start can take longer than the short overlap window. When its warm-up has not
   passed yet it is adopted tentatively (persisted, no failure reported) and kept
   under health watch. Health failures on a lease that has never been healthy are
   not charged to the account: the lease is kept, the offline ring is not cooled
   down and no rotation is attempted for it. Once the tunnel has been healthy on
   that lease, later health failures are reported as `failure` and the lease is
   released so the next claim moves to another account. A local tunnel that is
   down therefore shows the held lease, the honest "unreachable" state and the
   page's Last attempt diagnostic instead of burning through accounts in cooldown.

The agent owns an atomic `mkdir` lock (`<state_dir>/agent.lock`) with stale-lock
recovery, so a procd respawn overlapping a dying predecessor cannot run two
agents. The local round-robin uses the same locking discipline for its journal.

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
* anti-ban telemetry from the local round-robin journal: each account row shows
  its current state (`eligible`, `cooldown`, `gap`, `hourly_cap`, `daily_cap` or
  `anti_repeat`) and, when cooling or gated, the minutes until the next allowed
  slot. The ring is built from the token files in the token directory;
  `accounts.list` only tunes limits for labels that have a token, and a tuning
  label without a token file is ignored. The same data is available as
  `ring.<label>` in the `gtrotate` ubus reply (`state`, `retry_seconds`, `next`,
  `hour`, `day`, `cooldown_seconds`, `streak`) and as `ring ...` lines from
  `gt-rotate-local-rr.sh status`. `next_account` is the account the ring would
  use next (the cursor account is skipped for anti-repeat while more than one
  exists; when none is eligible now the soonest-to-recover account is named), and
  the **Last attempt** row prints the agent's last claim/adoption outcome
  (`last_mode`, `last_result`, `last_attempt_age`) with its reason (`last_error`),
  so a missing lease explains itself. `health` is the agent's cached probe result
  (`reachable` / `unreachable` / `unknown`); with no lease the Tunnel row shows
  `—` instead of an unreachable tunnel that was never started.

The packaged service is not enabled at package-install time. Storing the first
token while `rotation.enabled` is `1` enables the boot symlink and starts the
service; `Stop` writes `enabled=0`, so adding another token later does not
restart it behind the administrator's back. The init script refuses to start an
empty rotation (`rotation_has_token`), and the LuCI `start`/`restart` actions
verify that a token exists and that the agent is actually running before they
return `ok`. Storing or removing a token is an atomic temp-file/rename with mode
`0600`; token contents are never returned by `gtrotate`.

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
ssh root@192.168.1.1 'sh /tmp/gt-rotate/install-gt-rotate.sh /tmp/gt-rotate https://<control-plane>:3000'

# one token per account, mode 0600; the file name is the account label
ssh root@192.168.1.1 'umask 077; printf %s "<token>" > /etc/zirgozar/gt-tokens/gt-alpha'

# Set the shared key using a hidden prompt. It is sent through uci batch stdin,
# not included in the ssh command line or any uci process argument.
ssh -t root@192.168.1.1 'printf "Shared key (hidden): " >&2; IFS= read -r -s GT_AGENT_KEY; printf "\\n"; case "$GT_AGENT_KEY" in ""|*[!A-Za-z0-9_-]*) echo "use a non-empty alphanumeric/_/- key" >&2; exit 1 ;; esac; printf "set zirgozar_gt_rotate.rotation.agent_key=%s\\ncommit zirgozar_gt_rotate\\n" "$GT_AGENT_KEY" | uci batch; unset GT_AGENT_KEY; chmod 0600 /etc/config/zirgozar_gt_rotate; /etc/init.d/zirgozar-gt-rotate restart'

# observe
ssh root@192.168.1.1 'logread -f -e gt-rotate'
ssh root@192.168.1.1 'sh /usr/libexec/zirgozar/gt-rotate-agent.sh status'
```

All shell is BusyBox `ash` compatible: no bashisms, no arrays, no `pipefail`,
no `flock` (an atomic `mkdir` lock is used instead), and every script is
ShellCheck-clean at warning severity.

## GitHub Actions side

`gh-account-rotator.mjs` keeps `{version, cursor, accounts, uses, cooldowns,
failureStreak, lastError}` in `.gt-rotate/state.json` (restored from and saved
to the Actions cache by the workflow). State and lock handling are production
code, not conventions:

* every mutation runs under an atomic `mkdir` lock (`state.json.lock`); a lock
  whose owning pid is gone or which is older than its stale interval is
  recovered automatically, while a live owner makes the caller wait up to a
  bounded timeout;
* state is written to a private temp file, `fsync`ed, renamed and the directory
  `fsync`ed, so a killed runner leaves either the old or the new state, never a
  half-written JSON document;
* a corrupt state file fails closed with exit 1 and is left untouched for
  inspection. `GT_ACCOUNTS` replaces the persisted ring on every run, so removing
  an account from the pool takes effect immediately; duplicate labels, invalid
  types and non-numeric limits are rejected with exit 2;
* the same account is never selected twice in a row while more than one
  account exists. `GT_FORCED_ACCOUNT` only overrides the starting point: it
  still respects enabled, cooldown, min gap, hourly/daily caps, anti-repeat and
  token availability. A forced pick that is not eligible exits 4 unchanged;
* `minGapSeconds + deterministic jitter` is enforced between uses. The jitter
  window defaults to 900 seconds (fifteen minutes), can be tuned per account
  between 0 and one hour, and widens by one extra window per consecutive
  failure (at most three, still capped at one hour), so a just-failed account
  re-enters slowly while a healthy pool keeps a predictable rhythm. Caps use the
  exact timestamp at which enough old uses have rolled out of the window, and a
  failure doubles the cooldown until it reaches the six-hour cap. Success
  resets the streak, so one old failure does not make every later cooldown
  unbounded;
* a use whose token is missing is not recorded as a use and does not put the
  account on cooldown. The cursor still moves past that entry so the remaining
  ring can be served; the same dispatch immediately picks the following
  account instead of failing on the misconfigured entry;
* `next` masks the token with `::add-mask::` before anything else, writes the
  token only to `GITHUB_OUTPUT`, prints `token=***` in human-readable output and
  redacts token-shaped values in stored/logged errors. Even a short token is
  masked. `used_last_hour` / `used_last_day` include the new selection.

Every run selects exactly one account and exits with a documented status code:

| exit | meaning |
| --- | --- |
| 0 | an account was selected (or a report/status/reset succeeded) |
| 1 | lock timeout, corrupt state, write failure or another runtime error |
| 2 | usage error or invalid configuration (labels, types, limits, forced account) |
| 4 | no eligible account now (`eligible=false`, `retry_after_ms` and `reason` in the outputs) |
| 5 | the selected account has no token in `GT_TOKENS_JSON` (`eligible=false`, `reason=missing_token`) |

`gh-account-rotator.mjs peek` is the dry-run entry point: it runs the same
selection and prints `eligible`, `dry_run=true`, the would-be label/login and
counters, but writes no state, consumes no use, masks no token and emits no
token. Use it for previews instead of calling `next` and discarding the result.

Configure the pool with the repository secret `GT_TOKENS_JSON`
(`{"alpha":"<token>","bravo":"<token>"}`) and optionally the variable
`GT_ACCOUNTS` with per-account limits. Without the secret the workflow reports a
notice and exits successfully, so a fork with no pool never produces red runs.

**This workflow is a control-plane credential check only.** It selects and
verifies one account credential per run, records the outcome and persists the
cursor; it does not start a tunnel or carry user traffic. Repository policy
(`docs/POLICY_RISK.md` and `contrib/github-tunnel-proxy/README.md`) and the
GitHub Actions terms do not allow GitHub-hosted runners to host general user
traffic. `dry_run=true` uses `peek`: it never consumes a use and never reports a
real success/failure outcome. Exit 4 is reported as a notice, not a failed job.
Exit 5 on the first pick now loops to the next account in the same dispatch
(bounded at five picks). The "Verify the selected account credential" step is
exactly that: `gh api user` plus a check that the output contained
`credential_ok=true`. When that verification fails, the step no longer fails
the job on its own: the outcome is reported (cooldown for the failed
account), the "Fail over to the next eligible account" step selects the next
account through the same dispatcher, verifies it once and reports its real
outcome, up to five attempts, until one verifies or the dispatcher answers
exit 4. A final gate step fails the job only when no account could be
verified in the run. Forcing one account with the `account` input disables
failover, so a forced pick is never silently replaced.

The rotation state lives in a branch-scoped Actions cache: a run restores the
most recent `gt-rotate-state-*` cache and saves under a key that includes both
the run id and the run attempt, so a re-run of the same run can persist the state
it just advanced. A manual dispatch from a branch other than the default branch
is refused with a notice before anything is rotated: it would keep an independent
cursor in its own branch cache, which is exactly how the same account could end
up picked twice in a row when the two cursors drift apart.

The workflow is also guarded for newly provisioned repositories. GitHub starts
scheduled runs as soon as the workflow file exists, so the `rotate` job is
skipped as a whole unless the repository has opted in with the repository
variable `GT_ROTATE_ENABLED=true` (set by `propagate-github-tunnel.sh
--enable-rotation`). A manual dispatch may preview (`dry_run=true`) without that
variable; a real manual run without it requires the dispatch input
`confirm=rotate`. A repository without the opt-in produces only skipped runs:
nothing is checked out, no token is read and no API call is made.

To install the control-plane workflow in a repository owned by each selected account:

```sh
export GT_TOKENS_JSON='{"alpha":"<token>","bravo":"<token>"}'
# Preview only (the default): nothing is cloned, created, pushed or stored.
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh --only alpha --apply
# Opt the provisioned repositories into scheduled runs as well:
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh --apply --enable-rotation
```

The script is preview-only unless `--apply` is given; `--dry-run` is still
accepted and means the same. `--only <label[,label]>` restricts provisioning to
those pool labels, so adding a token to the pool never clones or creates anything
for that account until it is named explicitly (or the whole pool is applied
without `--only`). New repositories are opted into scheduled rotation only with
`--enable-rotation`.

New repositories are private by default (`--public` is an explicit opt-in) and
the script pushes a real `origin`, which the previous revision forgot for newly
created repositories. Each repository secret is keyed by the explicit pool label
that was verified for it (`{"<label>":"<token>"}`): the label is passed straight
through to the secret writer and is never recovered by searching the pool for a
token value, which would pick the wrong key when two labels share a credential.
Such duplicate credentials are reported as a warning (two labels holding one
token are one GitHub account). `push_files` runs in a subshell per account, so
its `set -eu` and its temporary-work-tree cleanup trap cannot leak into the loop.
`--share-pool` stores every token in every repository; that makes cross-account
selection possible in each repository but any one repository compromise would
expose the whole pool, so it is opt-in and warned about. Authentication uses an
ephemeral `http.extraheader` for one git command; where git supports
`GIT_CONFIG_COUNT` the header travels through the environment instead of argv.
Secrets go to `gh` through stdin, never through a temporary file or a remote URL.


## GitHub token permissions for provisioning

`propagate-github-tunnel.sh` uses the GitHub REST API and pushes commits, so
each token in `GT_TOKENS_JSON` needs, on the account that owns it:

| Token type | Required permissions |
| --- | --- |
| Classic PAT | scopes `repo` (create repositories, push code, write repository secrets) and `workflow` (add or update files under `.github/workflows/`) |
| Fine-grained PAT | repository permissions **Administration: read/write** (create and administer repositories), **Contents: read/write** (push), **Workflows: read/write** (push workflow files), **Secrets: read/write** (repository secrets); **Metadata: read** is implied |
| GitHub App installation token | the same repository permissions as the fine-grained row, granted to the app on the target account or organization |

Classic tokens publish their scopes in the `X-OAuth-Scopes` response header; the
script reads that header in a preflight and skips a token missing `repo` or
`workflow` with an explicit reason before it creates or pushes anything.
Fine-grained and GitHub App tokens do not send that header; GitHub enforces
their permissions when the repository, push or secret call is made, and the
failure is reported per account. Tokens do not need any organisation or SSO
grant unless the target repositories belong to an organization. A token with
only read access can still be used by `gh-account-rotator.mjs` to verify an
identity, but it cannot be provisioned by this script.

## Tests

`contrib/github-tunnel-proxy/test/rotate.test.mjs` and
`rotate-hardening.test.mjs` run in the existing "GitHub Tunnel runner tests"
workflow (`npm test`). They cover the pure accounting rules (jitter, min gap,
hourly/daily caps and rollover, bounded exponential backoff, anti-repeat for
multi-account rings versus allowed single-account repetition), prune, dry-run
`peek`, missing tokens, forced overrides, corrupt state, concurrent locking and
stale-lock recovery, the local fallback's journal/lock/exponential cooldown,
the LuCI/ubus/ACL/menu packaging contract, the workflow's dry-run contract, and
propagation. The real agent is started against a local HTTP control plane that
honours `idempotencyKey` like the production contract: the integration tests
drive a round-robin hand-off with a lease id containing quotes and a backslash
(JSON escaping and path sanitisation), a lease id containing whitespace (it must
be refused before any state is touched), a switch hook that fails once (rollback,
failure reporting, and the old lease is never retired as success), and a fast
switch requested in the middle of a 30-second probe interval (the idle sleep is
interruptible, so the switch does not wait for it). A fake `gh`/`git` pair proves
each repository secret is keyed by the explicit label, never by a reverse token
lookup, a classic token lacking `workflow` is skipped before any repository
call, and the local fallback's `status` reports the per-account anti-ban ring
state. Newer tests cover the execution guard (job-level opt-in condition and the
confirm input), propagation's preview default plus `--only` and
`--enable-rotation`, the token-driven offline ring (stale tuning labels ignored,
private temporary list removed), a single stored token becoming a local lease
with matching status and last-attempt diagnostics, a first lease held during
warm-up without an account penalty, and an account only being charged after its
lease was healthy. `sh -n` and `node --check` cover the remaining helpers.

Go formatting/vet/tests for `tools/amnezia` and `tools/gtcrypto` are enforced by
`.github/workflows/go-checks.yml` (and again in `release.yml`); see
`.github/workflows/test-github-tunnel-runner.yml` for the Node suite.
