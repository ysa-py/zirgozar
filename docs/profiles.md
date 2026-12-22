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
route_restart_cooldown 1800   route_egress_secs 900   route_score_latency_ref 400
route_bootstrap_grace_secs 600
```

`route_restart_cooldown` (60-86400 s): once `route_restart_max` restarts are
spent the budget is re-armed after this long without a restart, so a route left
alone overnight still recovers. The restarts stay rate limited by the same
exponential backoff; re-arming alone kills nothing.
`route_egress_secs` (1-86400 s): how often a route's public exit address is
measured again. `route_score_latency_ref` (50-60000 ms): the latency that starts
costing score points. `route_bootstrap_grace_secs` (0-86400 s, 0 disables):
how long a never-yet-verified route's worker may bootstrap before failing
probes count as failure - see "Bootstrap is not failure" below.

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
backoff and a budget; procd respawn for workers is bounded to 8. A spent budget is
re-armed after `route_restart_cooldown` without a restart (on a clock, never a
burst).

Each route also carries a **score** (0-100) from what was measured on it - loss,
latency and jitter against `route_score_latency_ref`, and consecutive failed
probes - shown by `status`, `status json` and `health`, and written into the
event line when its state changes. The score is reported, never acted on:
quarantine happens because of the thresholds above, so a naturally slow route is
not demoted by a number.

The **exit address** is measured at admission and again every `route_egress_secs`;
a change is kept (`egress_prev`, `egress_changed_at`) and written to the event
log rather than silently overwriting what the page showed. Two routes may well
report the same address - that is measured, not assumed to differ.

## Bootstrap is not failure, and `zgz-profile doctor`

A chain route's listener is bound almost immediately, while what it waits for
takes minutes: the reverse carrier first, then the Aether tunnel over it, then
Tor's or Psiphon's own bootstrap through that tunnel. Profile B is the sharp
case - Aether binds its Tor listener before its Psiphon carrier has even
started, so the route's probes fail from the first tick. Judging those probes
as `FAILED` killed the worker, procd respawned it, and the bootstrap started
over: a route that could never come up, while Profile A (whose carrier is
standing before its Psiphon chain starts) was unaffected.

So until a route has answered once (`ever_verified` in its state file), a live
worker with a bound listener inside `route_bootstrap_grace_secs` (default 600)
is `PROBE_PENDING`: out of balancing, but neither quarantined nor restarted.
A dead process or a missing listener is still `FAILED` at once, and after the
grace the normal judgement applies. The monitor records the stage that owns a
failure as a stable code in the event log, e.g.
`quarantined: process, listener or probe failure [E_CHAIN_HANDSHAKE]`.

Three companions from the same investigation:

- **Profile B's carrier is no longer forced to Psiphon CDN.** The CDN default
  now applies to Profile A only, where Psiphon is the chain *exit*. On a
  reverse *carrier*, CDN-only protocols meant Aether's chained-protocol list
  (TCP fronted-meek only, tactics disabled) for the one hop that has to
  bootstrap from the direct side - a degraded fronting path took the whole
  route down. An explicit `profile_psiphon_mode` still wins for every profile.
- **Remote DNS follows the effective exit.** Tor's SOCKS5 has no UDP associate,
  so a UDP `dns-remote` sent through a Tor chain exit is refused: name
  resolution dies while `socks5h` probes still pass. The generated config now
  applies the TCP rewrite using the *effective* modes from the profile plan
  (the selected node's own record normally says nothing about Tor/Psiphon),
  so Profile B gets `tcp://` remote DNS and dual-reverse keeps UDP.
- **`--bind` is passed exactly once.** The legacy single-instance nested
  layout (one chain beside the other's reverse carrier) passed the main port
  first and Aether's own port after the carrier flags, relying on Aether
  2.4's last-flag-wins parser - which also put two listeners on the main
  port until it did. The wrapper now settles the layout before validation
  and binds Aether's own port once.

`zgz-profile doctor [json]` answers, per route and per stage, what the
monitor's single probe cannot: is the worker alive and ours
(`E_WORKER_DEAD`), is the listener bound and ours (`E_BIND`), does the core
outbound recorded for the route dial the manifest port with the bypass mark
(`E_MARK_ROUTE`), does the carrier answer (`E_CARRIER_DOWN`), does the Aether
output answer (`E_TUNNEL_DOWN`), does the chain exit answer
(`E_CHAIN_HANDSHAKE`), does DNS through the route answer (`E_DNS_LOOP`), did
HTTPS negotiate an ALPN (`E_TLS_ALPN`, a warning), is the monitor reporting a
stall (`E_BACKPRESSURE_DEADLOCK`), and is a released manifest port still bound
by somebody (`E_TEARDOWN_LEAK`, global). Every stage is a real request
through its own listener; a stage below a broken one reads `blocked`, not
`failed`. Exit status is 1 when any stage failed or a port leaked.

`scripts/diag_psiphon_tor.sh [--json FILE] [--bench N] [--quick]` wraps
doctor with two independent audits (listener present on the manifest port;
core outbound port/mark agree) and a TTFB differential - repeated real
requests through each route listener, median reported - so Profile A and
Profile B can be compared like for like. It changes no configuration and
starts or stops nothing.

## Listeners

`zgz-profile ports` is the manifest: port, purpose, worker, owning pid and start
identity. A listener is released when its worker leaves the configuration, its
owner is gone **and** nothing is listening on the port; until all three hold the
number stays reserved, so a worker that is still shutting down can never have its
listener handed to a replacement. This is what makes a profile switch possible
inside a small `profile_port_min`/`profile_port_max`: before, the ports of the
previous profile were kept for ever and the next worker could not start.

## Verify on the router

```
uci set zirgozar.config.aether_profile='c'
uci set zirgozar.config.profile_c_mode='dual-reverse'   # or leave dual-chain
uci commit zirgozar
zgz-profile validate && zgz-profile plan && /etc/init.d/zirgozar restart
zgz-profile ports            # listener, worker, owner pid + start identity
zgz-profile status           # per-route state, latency, jitter, loss, score, exit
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

## LuCI: Services -> Zirgozar -> Profiles

`view/zirgozar/profiles.js` is a `form.Map('zirgozar')`: every control reads and
writes the real UCI option of the same name, and `test/test-profiles-ui.js`
fails if a control names an option no backend script reads, if its range
differs from the one `zgz-profile check-settings` enforces, or if any string is
missing in Persian, Chinese or Russian. It has: profile enablement (A/B/C),
Profile C Dual Chain / Dual Reverse, independent C-TOR and C-PSIPHON switches,
the Psiphon connection mode, balancing mode, failover preference, manual
pinning, per-route weights, worker limit, listener range, probe interval and
timeout, fail/recover thresholds, quarantine cooldown, latency limit, stall
and restart limits, egress measurement - and a live table (state, latency,
jitter, loss, observed egress, per-route DNS result, reason), the recent
events and the listener owners.

Saving: the page saves, then the backend (`check-settings`, through the
`profile` rpcd method) judges what was saved; if it refuses, the previous
values of every option on the page are restored and the reason is shown. A
configuration that is valid but not yet runnable (for example no Aether node
selected) is saved and the page says why profiles cannot start yet.

## DNS: what was found (ports 1053 / 1054)

1053 is Xray's `dns-in`; 1054 is dnsmasq's own listener, which forwards to 1053.
Reproduced against real Xray 26.11.9 with the configuration `zgz-mkconfig`
generates for Profile C (`test/test-profile-dns.sh`, and an interactive
variant run while investigating):

* The resolver's upstream (`dns-remote`) leaves through `proxy`, a loopback
  into the route balancer. While no route is verified (start-up before the
  first observatory round, or every route quarantined) the balancer's
  fallback is `block`. The lookup is then sent to the blackhole, which closes
  the pipe: `app/dns: failed to read response length > io: read/write on
  closed pipe`. That is the fail-closed design working, not a leak - the same
  run asserts that no resolver lookup ever left through `direct`.
* What makes it look like a fault is what Xray does next: for a transport
  error (as opposed to an RCODE) `proxy/dns` logs `ip query > ... record not
  found` and sends the client **nothing** (`handleIPQuery` returns without
  writing). The client waits out its own timeout (observed: 6.0 s for UDP and
  TCP), dnsmasq then retries - hence "resolver timeouts" and the repeated
  `closed pipe` lines while a route is down. The observatory prints the same
  words (`read/write on closed pipe`) for a dead outbound; that line is the
  probe's own failure, not a DNS fault.
* AAAA: the protected resolver is IPv4-only by policy (`UseIPv4`); an AAAA
  query is answered immediately with an empty NOERROR, never from a direct
  resolver.
* With both routes healthy: UDP and TCP on the local resolver port are answered
  through a route; when C-TOR dies every lookup is answered by C-PSIPHON only;
  when C-TOR returns it re-enters by itself; the core stays up throughout.

Not changed, and why: Xray (not this project) decides to drop the query on a
transport error, so the delay cannot be removed from the configuration; making
the resolver answer SERVFAIL fast would need a different resolver in front of
Xray, which is a design change and was not made without being asked.
`zgz-profile dns-verify` now gives the independent check the report asked for:
for each route, an IPv4 and an IPv6 lookup made through **that route's own
listener** (DNS-over-HTTPS, resolver name resolved at the far end). Only such an
answer is reported as `protected`; a dead listener is `fail` and is never
retried another way; the router's own resolver is never consulted for it, so
an answer from the ISP cannot be reported as protected success.

## Updates ("GitHub could not be reached")

Reproduced facts: the updater asked `dreamboxone/zirgozar` regardless of which
repository the installed copy came from, tried each request once with a fixed
timeout, and reported the single sentence "GitHub could not be reached." for a
failed name lookup, a refused connection, a TLS failure and an HTTP error
alike. `ysa-py/zirgozar` currently has **no releases at all** (the releases
API answers 404), so an installation built from this fork can only ever update
from the upstream project's releases.

Changed (`zgz-cores`, tests in `test/test-update-reach.sh`): requests go through
`gh_curl`: three bounded tries with doubling pauses, an optional second route
through `update_proxy` (`socks5h://`, `socks5://`, `http://` only), a reason
for each failure in the log and in `/var/run/zirgozar/update-diag`, and
`update_repo` (validated `owner/name`) for a fork that does publish releases.
The user-facing sentence is unchanged, so existing translations still match.
Checksums were already verified before install and a failed update was already
never reported as success; both remain covered by `test/test-unified-update.py`.

### Update failures are now told apart by HTTP status (`gh_curl`)

curl's `--fail` reports every HTTP error as exit status 22, so the earlier
retry loop could not tell a 404 from an outage. `gh_curl` now dumps the response
headers (`-D`) and decides from the real status
(`test/test-update-http.sh`, real curl against a local HTTP server, 68 checks):

| Answer | Behaviour |
|---|---|
| 404, 410 | asked once; not retried; not sent through `update_proxy`; reported as "not found" |
| 401, other 403, 451, 501, TLS/certificate errors | asked once (the proxy, if any, once) |
| 429; 403 with `x-ratelimit-remaining: 0` | retried, at most three rounds; `Retry-After` honoured only while it is 30 s or less |
| 500, 502, 503, 504, DNS, refused, reset, timeout, body cut short (curl 18) | retried, at most three rounds, 2 s then 4 s |

Both the direct and the proxied failure are recorded in
`/var/run/zirgozar/update-diag`; the returned status is the last attempt's, and
the final HTTP status (when there was one) is in `update-status`. Proxy
credentials never reach the log or the diagnostics and a proxy with a password
is passed by environment, not on the command line. `install_self` says
"No published release was found in <repo> (HTTP 404)" for a repository that has
published nothing, and **refuses to install a release older than the installed
version** unless `update_allow_downgrade` is `1`. Release downloads
(`download_checked`) record the status and may use `update_proxy` for
`github.com` addresses (never after a 404).

## IPv4 / IPv6 reporting in `dns-verify`

Each route reports `ipv4` (`protected|empty|failed`), `ipv6`
(`protected|empty|failed`), `ipv6_protected` and `overall`
(`dual-stack-protected`, `ipv4-protected-ipv6-unverified`,
`ipv4-protected-ipv6-failed`, `failed`). IPv6 is `protected` only when a real
AAAA record came back through that route's own listener; an empty AAAA proves
nothing and a failed one is never masked by a working A. `protected` keeps its
earlier meaning (IPv4) and carries `protected_scope: "ipv4"`. This is a
DNS-resolution check; it does not test IPv6 forwarding or the IPv6 firewall on a
router (not done, see below).

## Not done / not verified (honest list)

* **Version.** This branch now carries upstream `v5.9.18-r2` (merged, not
  relabelled; see `docs/pr1-reconciliation.md`, Round 4). Upstream has a newer
  tag, `v5.9.19-r1`, that is **not** merged. The downgrade refusal in
  `install_self` still applies.
* **DNS failure response.** In `dns_mode dnsmasq` a lookup with no verified route
  is answered **REFUSED** at once (not SERVFAIL; see the DNS section), and the
  opt-in `dns_direct_front` gives `dns_mode direct` the same answer by putting
  the same resolver in front of the core (see "The direct-mode front" below).
  With that option off - the default, and what `direct` has always meant - there
  is no resolver in front of the core, the client wait is not fixed, and
  `dns-gate` reports `unavailable` rather than pretending.
* **IPv6 data plane.** While a profile runs, `ipv6 off` is enforced as `block`
  (see "IPv6 while a profile runs"). Verified with real nft and real IPv6
  TCP/UDP through a router namespace. IPv6 through the profile routes
  (`ipv6 proxy`) has the DNS-level check only; no IPv6 traffic was carried by a
  real Tor/Psiphon/Aether route.
* **Health layers** exist (`zgz-profile health`, see below). Verified with
  stand-in SOCKS listeners and real curl, not with real Tor, Psiphon or Aether.
  Standalone WARP and Aether-native WARP have no listener or state of their own
  and are reported `unobservable`, never `ok`.

* **`roundRobin` and observatory**: see the measurement above. No outbound the
  observatory has not reported healthy is ever chosen, so a balancer built on it
  is not a weighting mechanism; `random` over copies is.
* **A broken pipe in CI itself.** The release workflow ran
  `"$RIG_XRAY" version | head -1` under `set -o pipefail`: `head` exits after the
  first line, the core is left with SIGPIPE, and the whole step dies with exit
  141 - which happened once, on a push run whose identical pull-request twin
  passed, so it looked like a mystery flake. Three other
  `<producer> | head -1` pipelines in the same file had the same shape. All four
  now write to a file and read it back, which is what the suite guard in this
  repository already demanded of its tests.
* **Lint.** `shellcheck -i SC2010` is clean for the profile scripts: the
  per-worker file-descriptor count in `zgz-profile health` used
  `ls ... | grep -c .` and now counts a glob, which is also one fewer process
  per worker on a router.
* **Local test command.** Until Round 8 `sh test/run.sh` did not run six of the
  profile suites that CI runs (`test-profile-settings`, `-dns`, `-dnsgate`,
  `-weighted`, `-pipes`, `-ipv6`), so "all suites passed" locally was a weaker
  statement than the same words from CI. They are in `run.sh` now. The suites
  that need a core, dnsmasq or root print `skip` there and still count as
  passing locally; the check-count floors exist only in CI.
* **One flake, not reproducible.** In a full local run under load, one of the
  eight concurrent allocators in `test/test-profile-ports.sh` failed once (3
  checks). It then passed 24/24 four more times under deliberate CPU load and
  in CI, and the lock is a bounded wait of 50 one-second attempts, so a lock
  timeout does not explain it. The suite now prints the allocators' stderr when
  any of them fails instead of only counting it, so the next occurrence comes
  with its own reason. Lock semantics were not changed on a single observation.
* **This sandbox has no `ucode`**, so `test-dns.sh`, `test-wan-isp.sh`,
  `test-aether.sh`, `test-connectivity.sh` and `test-core-check.sh` fail here
  with the same checks failing at the parent commit `3d698c8` (verified with a
  worktree). CI installs `ucode` and is green there; nothing in this round
  changed those scripts.
* **No hardware was available.** Nothing here was run on a Google WiFi AC-1304
  or any router. No Tor, Psiphon or WARP traffic was exercised, so no public
  egress, failover-time, CPU, memory, throughput, latency or jitter figure for
  the target is claimed. See `docs/pr1-reconciliation.md` for the checklist.
* Tests run on x86-64 against the real scripts, a real Xray 26.11.9 and
  stand-in SOCKS routes.
* **Per-client session affinity is not implemented, and cannot be with this Xray.**
  Measured with Xray 26.11.9 (`xray run -test`): balancer strategies `random` and
  `roundRobin` load; `leastPing` and `leastLoad` need an observatory; `hash`,
  `sticky` and `consistentHash` are rejected (`unknown balancing strategy`). Xray
  keeps each *connection* on the outbound it was given; no packet-level multipath
  or bandwidth aggregation exists. The safest alternative that is available:
  `route_pin` (one route or nothing) or `failover` with `route_primary` for a
  predictable path. Static per-client routing rules (`source` CIDR) would work
  but need a client list this package does not keep, so no control was invented.
* `weighted` is a uniform `random` balancer over weight *copies* of each route (weights reduced by their gcd, at most 24 copies in total). Xray has no native weights; the share is statistical and is measured by `test/test-profile-weighted.sh` (3:1 gave 77.0% of 400 real connections; a second, independent run of the same configuration gave 74.8% of 400, and 75% is what the copies ask for). It is per connection, not per packet or per byte. `roundRobin` cannot be used instead: see "Why the weights are copies" below.


## DNS when no route is verified: fast refusal (`route_dns_failfast`)

**The defect (measured, not assumed).** With every route out of the balancer the
central balancer's fallback is `block`. The core then never answers a lookup,
and the isolated resolver in front of it (dnsmasq on `dnsmasq_port`, 1054),
whose only upstream is the core (`dns_port`, 1053), leaves the client waiting:
a real Xray 26.11.9 plus real dnsmasq 2.90 gave **no reply at all within 12-20 s**
(`test/test-profile-dnsgate.sh` asserts this "before" state, so the fix is
always measured against a real problem). Xray cannot be told to answer a
generic upstream failure with an rcode (its `dns` outbound replies only to
rcode errors; `rcode://` is not an accepted server address in 26.11.9), so the
fix is in the resolver in front of it.

**The repair.** The resolver's single upstream moved into a `servers-file`
(`/var/run/zirgozar/resolver.servers`), which dnsmasq re-reads on SIGHUP without
a restart. `zgz-profile`'s monitor follows its own registry: while at least one
route (the pinned route, when there is a pin) is admitted the file holds
`server=127.0.0.1#<dns_port>`; while none is, it holds no server and dnsmasq
answers **REFUSED immediately** - measured 0.00 s for A and AAAA, over UDP and
TCP. When a route is admitted again the upstream is written back and lookups
flow through the route. Properties, each asserted by the test:

* The only upstream ever written is the core. No direct, ISP or public
  resolver is added; the tests also check dnsmasq's and Xray's logs for any
  other destination.
* Ports 1053 and 1054, DHCP and the system dnsmasq are untouched. The resolver
  process is not restarted or replaced (same PID before and after).
* A healthy route is undisturbed: the gate only closes when the registry has
  no admitted route, and one admitted route keeps it open.
* The answer is REFUSED (rcode 5), not SERVFAIL: dnsmasq's own reply for "no
  upstream". It is prompt and is not a cacheable name error (NXDOMAIN would be
  wrong - clients would remember it after recovery).
* Ending the monitor, however (SIGTERM, switch off), leaves the gate open; the
  sleep is interruptible so procd's stop is honoured at once. Starting the
  resolver always writes the file open.
* `dns-gate status` reports `open`, `closed` or `unavailable` (no isolated
  resolver in this DNS mode - nothing is claimed). `route_dns_failfast 0`
  (LuCI: *Profiles -> Health*) keeps the old behaviour.
* Not covered: DNS modes with no isolated resolver (`dns_mode` other than
  `dnsmasq`), where clients talk to the core directly; there the delay
  remains and `dns-gate` reports `unavailable`.


## IPv6 while a profile runs (`profile_ipv6_direct`)

**The defect (reproduced).** `ipv6 off` means "leave IPv6 alone": forwarded IPv6
is not touched by the firewall and leaves the router directly, whatever the
profile routes do; a working A path says nothing about it. With a real server in
a "WAN" namespace and `nft` in a router namespace, a client's IPv6 TCP and UDP
reached the server directly with a profile active
(`test/test-profile-ipv6.sh` fails 5 checks against the old behaviour).

**The repair.** `ipv6_effective()` (zgz-common.sh) returns `block` when the
configured value is `off`, a profile is running (`aether_profile` set and an
Aether node) and `profile_ipv6_direct` is not `1`. `block` and `proxy` are
honoured as written. The firewall, the node-name resolver strategy and the
iptables kill switch all use it. Without a profile nothing changes; existing
installs keep `off` exactly as before. `profile_ipv6_direct 1` restores the old
behaviour on purpose (UCI only; it is deliberately not a LuCI control, so the
page keeps its 30 controls). `check-settings` refuses any other value.

**Measured** (real nft, real veth namespaces, real TCP/UDP): refused at once
(ICMPv6 reject), the server received 0 TCP and 0 UDP, the reject rule's own
counter showed the hits; `profile_ipv6_direct=1` lets it through; private (ULA,
`fc00::/7`) destinations stay exempt, as in the rest of the firewall. A kernel
without `nft_tproxy` (this sandbox) cannot load the tproxy lines, so the test
removes only those lines; CI's own runner decides whether the full ruleset loads.

## `zgz-profile health [json]`

Read-only diagnostics. For each route, in dependency order: **worker** (process
and listener owned), **carrier** (the Tor/Psiphon reverse carrier's own listener,
a real HTTPS request), **aether** (the Aether output listener; for a reverse
worker, whose route listener *is* Aether's output, that listener), **app_exit**
(the Tor/Psiphon chain exit through the route listener; chain routes only - a
reverse output is not called an exit). Values: `ok`, `failed`, `blocked` (a layer
before it failed, so it was not at fault), `not_applicable`. The verdict names the
first failed layer (`carrier_failure`, `aether_failure`, `app_exit_failure`,
`worker_failure`). Global: Xray (`api lso`; `unknown` with no core to ask),
DNS gate/resolver/core listener, the DNS mode and whether a front resolver sits
in front of the core at all (`dns.mode`, `dns.front`, and `dns.client_port` - the
port a LAN query actually lands on: 1054 through the resolver in `dnsmasq` mode
or with `dns_direct_front`, 1053 straight at the core otherwise), firewall table,
IPv6 enforcement (is a reject or tproxy rule really present), foreign listener
owners, memory/load/worker processes/fds/connections. `overall` is `healthy`, `degraded`,
`fail_closed_no_route` or `core_failure`. It never admits, removes, restarts or
kills anything (the monitor does that, with its thresholds, cooldowns and restart
budget), so a healthy idle route is never touched by it. Layers are probed in
parallel. Verified by `test/test-profile-health.sh` (33 checks): one layer broken
at a time yields that layer's verdict only, siblings stay healthy and their
processes alive, no state file changes, all-broken is fail-closed. Not in LuCI.

## Public subscription compatibility (measured)

Of 400 VLESS records parsed from the public list the CI reads, the official
Xray-core 26.11.9 rejected 133. All 133 had the same single cause, a FinalMask
of type `merge`, which only Xray-patterniha implements (first in 26.10.27; the
same 133 were all accepted by patterniha 26.11.20). They are valid for the fork,
unsupported by the official core. A configuration containing a `merge` mask now
requires Xray-patterniha 26.10.27 or newer, and Zirgozar says so instead of
failing generically. This was a configuration-acceptance test only; it says
nothing about whether those servers work.

## The end of a profile start: four outcomes, not two (Round 8)

`service_started` waits for the first route listener before it reports `ready`.
That wait had two faults that no log showed.

**A spent port range looked like a slow worker.** `zgz-profile routes` refuses
when it cannot write the manifest or when the range has no free port, and then
prints nothing on stdout. The wait read the empty answer as "no listener yet",
slept the full four minutes, and told the user that no profile worker had
started - advice that sends them to look at processes that were never the
problem, and only after four minutes. It now asks once, notices the empty
answer, and reports the allocator's own sentence, at once, in the log.

**A cancelled start ran its full course.** Every other branch of that wait
checked the main switch and abandoned; this one did not. Turning the tunnel off
during those four minutes therefore ended in `failed` and an error message for
a start the user had already stopped. The switch is now checked each interval.

`profile_wait_ready` returns what actually happened - `0` a listener is up, `1`
the limit expired, `2` nothing could be allocated, `3` the switch went off -
and the caller has a branch and its own message for each; "within four minutes"
is said only where a worker really was the thing that did not come up.
`test/test-profile-start.sh` (23 checks, and CI fails the step below that floor)
drives all four with a stand-in allocator and a `ZGZ_PROC_NET` fixture, and
counts wait intervals to prove that a refusal sleeps zero times and that a
cancellation stops at the next interval.

## Why the weights are copies, and why not `roundRobin` (measured, Round 8)

Two strategies were measured on a real Xray 26.11.9 with two identical local
exits behind one balancer and 400 connections through it:

| strategy | configuration | outcome |
| --- | --- | --- |
| `random` | route A listed three times, B once | 74.8% of connections reached A (both exits reached; the earlier run of the same shape gave 77.0%) |
| `roundRobin` | `observatory.subjectSelector` matching no outbound | neither exit saw a single connection: without observatory-healthy outbounds the balancer chooses nothing |

So `roundRobin` cannot carry a weight at all, and Xray's balancers have no
weight parameter of their own. Copies plus `random` remain the method, and the
75% in the table is the reduction of 3:1, not a tuned constant.

One configuration detail, learned the hard way: `balancers` must be nested
inside `routing`. A top-level `balancers` key is accepted by the parser and then
rejected at startup with `failed to create server > app/router: balancer bal not
found`, which is easy to misread as a routing-rule problem.

## DNS refusal in `direct` mode: why it is still a timeout (Round 8)

The fast `REFUSED` that `route_dns_failfast` provides exists because the
isolated resolver sits in front of the core, and a resolver that is told to stop
can refuse at once. In `dns_mode direct` the LAN redirect points straight at the
core's own listener (`dns_port`, 1053), so there is no such place to refuse:
the client waits for the core, and the core has nothing to answer with.

Giving `direct` mode the same fast refusal would mean putting the isolated
resolver in front of the core for that mode as well - which is the definition of
`dnsmasq` mode. That is a behaviour change to a documented mode (a new daemon in
the path, a new way for DNS to be down) taken on the strength of reasoning
rather than a test on a router, and no router was available. It was therefore
not done. `zgz-profile dns-gate` continues to report `unavailable` in that mode
instead of implying that a gate exists, and the honest position is the one in
the list above: in `dns_mode direct` the client wait on a fail-closed lookup is
not fixed.

## Route event history: `zgz-profile events` (Round 8)

The monitor already wrote one line per thing it did — a route leaving the
balancer, a quarantine, a restart, a re-arm — and `events` printed the last
fifty of them and nothing else. That reads well while everything is happening
now and answers nothing about this morning.

    zgz-profile events            # the last fifty lines, exactly as before
    zgz-profile events 20         # the last twenty
    zgz-profile events p-main     # only the lines that mention p-main
    zgz-profile events quarantine 5
    zgz-profile events json       # the same selection as JSON

The JSON form is three fields per event (`time`, `kind`, `message`) with quotes,
backslashes and tabs escaped, an empty or missing log is `[]`, and the count is
clamped to what the rotated log can hold. `test/test-profile-events.sh`
(21 checks) seeds the log through the monitor's own writer and parses the JSON
with Python rather than matching strings, so a malformed field fails the suite.
It is read-only and adds no daemon: the file was already there.

## The direct-mode front: the same fast refusal, opt-in (`dns_direct_front`)

`dns_mode direct` means the core answers the LAN itself: the redirect points at
`dns_port`, there is no resolver in the path, and therefore nothing that can
refuse a lookup. While no route is verified the core blocks, and the client
waits for an answer that cannot come. That is not a bug in the gate; it is what
the mode is.

`option dns_direct_front '1'` changes only where the LAN's queries are sent: to
the isolated resolver on `dnsmasq_port`, the same resolver, rendered by the same
`zgz-dns-local` and with the same single upstream — the core — that `dnsmasq`
mode uses. Because that resolver already carries the gate's servers-file, a
lookup with no verified route is refused at once exactly as it is in `dnsmasq`
mode. Nothing else moves: no direct or ISP resolver is ever added, the firewall
guard is unchanged, DHCP is untouched, and switching the option back off returns
the router to the old path on the next apply.

It is **off by default** on purpose. `direct` documented itself as "no second
daemon in the path"; making that true-by-default would be a silent behaviour
change for everyone who chose it, so it is a setting with a visible control on
the DNS tab rather than a quiet fix.

`zgz-dns plan` reports the decision without touching anything — which mode, which
port the LAN is sent to, whether a front is used, whether the resolver it would
need is installed, and the core port:

    mode=direct
    target=1054
    front=yes
    resolver=present
    core=1053

### What is verified, and what is not

* `test/test-dns.sh` drives the real `zgz-dns` through its real guard renderer
  and asserts the LAN port for each case: the default still renders
  `redirect to :1053` and starts no resolver; the front renders
  `redirect to :1054` and starts the resolver; `plan` reports both; a front
  whose port equals the core's port is refused before anything is written.
* The refusal itself is proven end to end — real dnsmasq, real Xray, real
  `zgz-profile dns-gate`, UDP and TCP, A and AAAA, no second upstream — by
  `test/test-profile-dnsgate.sh`, which is the same resolver and the same
  servers-file the front uses.
* **Not run**: the two halves have not been exercised in one command on a
  router, i.e. `dns_mode direct` + front + a real client on a real LAN. The
  composition is argued from two tested halves, and it is a setting a user has
  to turn on, so nothing about an existing installation changed. That is the
  honest status: PARTIAL, not PASS.


## Continuation: decimal state and bounded settings

The numeric guard in the previous round accepted digit-only values without
checking whether shell arithmetic could use them. `0008` passes that check but
is invalid octal in ash/dash arithmetic; a decimal string larger than a signed
64-bit integer also passes it but cannot be compared safely. `num_or` now strips
leading zero padding and checks the signed 64-bit boundary in smaller pieces.
Valid large byte counters remain supported, including 19-digit signed values.
Malformed or overflowing persisted state uses the existing fallback/repair path.

Monitor UCI durations, thresholds and score factors additionally have a signed
32-bit ceiling (2147483647), before multiplication. This is an arithmetic safety
boundary, not a change to the UI ranges; every UI-supported value still fits.
Unusable hand edits use their documented default and the existing
`settings_ignored` diagnostic instead of silently disabling a protection.
No existing configuration is deleted or rewritten by this reader.

Regression coverage: `test-profile-numbers.sh` (20 checks), including zero
padding, signed limits, oversized strings and reporting; `test-profile-monitor.sh`
now has 64 checks, including a healthy worker with padded counters and an
oversized quarantine timestamp. Its sibling remains independently supervised.
These are local stand-in workers, not live Tor/Psiphon/Aether connections.

## Atomic package publication

Both builders write a private temporary archive beside the destination, require
a successful producer and nonempty output, then rename it into place. A failed,
empty or interrupted build leaves the previous package intact and removes its
temporary output. APK uses the real tool's `--stdout` mode, also avoiding an
observed SDK `--output` failure on the workspace filesystem (the same SDK could
write to `/tmp`). `test-package-publish.sh` exercises failure, interruption,
permissions, cleanup and successful replacement (17 checks); CI runs it too.
This is atomic publication per file, not a transaction across all four packages.
Package authenticity continues to depend on the established checksum/signing
policy; a successful producer alone is not an authenticity guarantee.

The offline APK ownership/migration test explicitly permits non-repository
packages in its disposable roots: apk-tools 3.0.5 otherwise rejects the fixture
because those roots have no persistent repository/cache. Production updater
policy is unchanged; package scripts are disabled in this host-only migration
test. Host installation does not establish router compatibility.

Local execution:

```sh
RIG_XRAY=/path/to/xray sh test/run.sh
# Optional, once packages exist and a compatible apk tool is available:
RIG_APK=/path/to/apk RIG_PACKAGE_DIST=/path/to/packages \
  RIG_PACKAGE_ARCH=arm_cortex-a7_neon-vfpv4 sh test/run.sh
```

The local runner now also executes the profile UI and translation checks and
never describes skipped checks as passed. Full hardware acceptance, LAN DNS,
composite-route IPv6, live rpcd, and real VPN success rates still require the
actual authorized router and network. No such hardware result is introduced by
this continuation. Historical CI/package references above describe their own
commits, not newly built artifacts.

## Allocator race reproduced in continuation CI

Push run `48718935234` at `99765d7` failed its existing eight-way allocator
regression: one allocator lost `workers/lock/pid`, and contenders did not all
observe the same routes. This is a real race, not a reason to retry CI until it
passes. The directory lock published PID before start identity; a contender
could read a live PID with no identity, declare it stale and remove the live
lock. Concurrent stale-directory reapers also lack an atomic compare/delete.

The allocator now uses an exclusive kernel `flock` on a permanent inode,
released explicitly when done and by the kernel when its last descriptor
closes. It never unlinks that inode or reaps another owner's mutable files.
A still-running pre-upgrade directory-lock owner is allowed to finish first;
a dead legacy owner does not block new commands. `flock` is now a declared
package dependency in both packaging paths and the prerequisite installer.
A manual scripts-only deployment without it fails closed with an installation
diagnostic; it never allocates without a lock. The target OpenWrt 25.12.6 base
feed publishes `flock-2.41.5-r1.apk` for this architecture.

`test-profile-lock.sh` delays identity publication to reproduce the original
window deterministically (six of eight old contenders overlapped locally).
Its eight checks cover concurrent exclusion, SIGKILL recovery and live/dead
legacy-owner migration. The existing 24-check port regression remains unchanged;
no floor is lowered, and CI adds an eight-check floor for the new lock suite.
