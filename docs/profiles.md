# Zirgozar profiles, workers and route balancing

Three primary profiles. Nothing changes until `aether_profile` names one:
an empty value is the single-instance behaviour every installation already has.

| Profile | Carrier (outer) | Inside Aether | Application exit Xray dials |
|---|---|---|---|
| `a` | Tor reverse | Psiphon chain | the Psiphon listener (`--psiphon-bind`), tag `PROFILE_A_OUT` |
| `b` | Psiphon reverse | Tor chain | the Tor listener (`--tor-bind`), tag `PROFILE_B_OUT` |
| `c`, `dual-chain` (default) | none | Tor chain **and** Psiphon chain, one process | `C_CHAIN_TOR_OUT` -> Tor listener, `C_CHAIN_PSIPHON_OUT` -> Psiphon listener |
| `c`, `dual-reverse` | Tor reverse / Psiphon reverse, one worker each | Aether MASQUE/HTTP2 | `C_TOR_REVERSE_OUT` -> C-TOR `--bind`, `C_PSIPHON_REVERSE_OUT` -> C-PSIPHON `--bind` |

A reverse carrier is an outer transport. The output of a dual-reverse worker is
Aether's own and is reported as `aether-output-via-...-reverse-carrier`; it is
never called a Tor or Psiphon exit. Public egress addresses are measured per
route (`zgz-profile status json`), never assumed to differ.

## What was verified in Aether v2.4.0 (commit d58f9d56)

* `AETHER_TOR` / `AETHER_PSIPHON` accept any string; unknown values mean *chain*.
  The wrapper therefore validates them (`aether_modes_validate`, `zgz-common.sh`).
* An *only* mode returns before anything else starts, so `tor only + psiphon chain`
  silently runs Tor alone. Refused before launch.
* `reverse + reverse` is refused by Aether, but only after it has bound its
  listeners. Refused before launch, with the instruction to use two workers.
* chain+chain, reverse+chain, chain+reverse are separate tasks with their own
  `--tor-bind` / `--psiphon-bind`; accepted when every listener differs.
* Reverse carriers are TCP only: MASQUE over HTTP/2 (`masque`, `wg-over-masque`, `mim`).
  `wg` and classic `gool` are refused for reverse.
* Defaults (`:1820`, `:1821`) are shared by every process, so the wrapper always
  passes explicit binds. Tor/Psiphon state defaults to `<config>-tor` /
  `<config>-psiphon`, so a separate `--config` per worker separates state.
* `--upstream` is the *initial* dialer: Aether replaces its effective upstream
  with the carrier's local SOCKS endpoint once a reverse carrier is up. Each
  worker's initial upstream is its own Xray inbound (`aether-via-<worker>`),
  so a standalone WARP exit-node configured on the node is preserved and not
  shared through a mutable global.

## Files

* `zgz-profile` - plan, port allocator + manifest, worker prepare/run, monitor.
* `zgz-aether` - understands `ZGZ_WORKER_DIR` (a worker's own `bridge.json`
  snapshot, `override`, and `state/`), accepts every valid Tor/Psiphon
  combination, validates the rest before launch.
* `zgz-mkconfig` - per-route outbounds, per-worker upstream inbounds, one
  balancer behind `proxy`, `block` as the fallback (never `direct`).
* `zgz-probe` - Aether nodes are tested by `zgz-aether test` (isolated ports and
  state, one real request) and never put in a native Xray batch.

## UCI

```
aether_profile      ''            # '', or any of: a b c
profile_c_mode      dual-chain    # dual-chain | dual-reverse
route_mode          auto          # auto | failover | active-active | weighted | least-latency
route_pin           ''            # e.g. C_TOR_REVERSE_OUT: that route or nothing
route_primary       ''            # failover: preferred route
route_weight_<TAG>  1             # weighted
profile_max_workers 2             # hard limit; nothing is dropped silently
profile_port_min/max 10820/10899
route_fail_threshold 3   route_recover_threshold 2   route_quarantine_secs 300
route_max_latency_ms 0   (0 = no latency quarantine)   route_min_samples 5
route_stall_secs 120     route_restart_max 5          route_health_interval 30
```

Existing installations are not migrated: no new option changes behaviour while
`aether_profile` is empty, and Profile C defaults to `dual-chain`.

## Health model

A route is `TRAFFIC_VERIFIED` only after a real request through its own listener
(DNS resolved remotely, TLS, an HTTP answer) from either of two independent
probe URLs. Process or port existence alone is never enough. States:
`PROBE_PENDING`, `DEGRADED`, `FAILED`, `ACTIVE_WITHOUT_EXPECTED_PROGRESS`,
`QUARANTINED`, `RECOVERING`, `TRAFFIC_VERIFIED`; usage is reported separately
(`HEALTHY_BUT_UNUSED`). A route that carries nothing is not restarted. A stall
needs open connections, no bytes for `route_stall_secs` **and** a failing probe.
Quarantine removes only that route's outbound from the running Xray (`xray api rmo`);
re-entry needs the cooldown plus `route_recover_threshold` consecutive verified
probes, then `xray api ado`. Restart is limited to a hung worker, with exponential
backoff and a budget; procd respawn for workers is bounded to 8.

## Verify on the router

```
uci set zirgozar.config.aether_profile='c'
uci set zirgozar.config.profile_c_mode='dual-reverse'   # or leave dual-chain
uci commit zirgozar
zgz-profile validate && zgz-profile plan && /etc/init.d/zirgozar restart
zgz-profile ports            # listener, worker, owner pid + start identity
zgz-profile status           # per-route state, latency, jitter, loss
zgz-profile status json      # incl. observed egress IP per route
zgz-profile events           # why each route was admitted / quarantined
xray api lso -s 127.0.0.1:10853 | grep '"tag"'
curl --socks5-hostname 127.0.0.1:<port from zgz-profile routes> https://api.ipify.org
```

## Roll back

```
uci set zirgozar.config.aether_profile=''
uci commit zirgozar && /etc/init.d/zirgozar restart
```
Identities copied for workers live in `/etc/zirgozar/workers/`; the originals in
`/etc/zirgozar/aether/<id>/` are never modified.

## Not done / not verified (honest list)

* LuCI controls for the profiles: **not implemented** (UCI + `zgz-profile` only).
* No ARM package was built, and nothing was run on a router. Tests ran on x86
  against the real scripts, a **real Xray 26.11.9** (configuration acceptance,
  balancer, live `rmo`/`ado`) and a stub Aether. No real Tor/Psiphon/WARP
  traffic was exercised, so no public-egress, failover-time or benchmark figure
  is claimed.
* Per-client session affinity is not implemented. Xray keeps each *connection*
  on the outbound it was given; two connections from one client may use
  different routes. No packet-level multipath or bandwidth aggregation exists.
* `weighted` uses Xray `leastLoad` cost bias, not exact proportional shares.
* A route is out of the balancer only once the monitor has probed it (first
  tick on start); until then the balancer's own observatory decides and the
  fallback is `block`.
* DNS ports 1053/1054 and the `app/dns ... closed pipe` / resolver-timeout
  reports were **not** root-caused or changed; IPv6 route policy was not changed.
* The update/installer path ("GitHub could not be reached") was not changed.
* Several existing suites fail identically with and without these changes in
  the build sandbox (package module check, backup restore, dns split, two
  Aether UI checks); they were not touched.
