# Psiphon/Tor topologies — Profile A and Profile B

Two of the three profiles nest Tor and Psiphon inside a single Aether process.
They differ only in which of the two is the outer carrier. This file records
the contract both must keep, what this branch changed about it, and exactly
what has and has not been proven. The full profile/worker/route reference is
`docs/profiles.md`; the findings referenced here are in `AUDIT.md`.

## The two topologies

| | Profile A (Tor outside) | Profile B (Psiphon outside) |
|---|---|---|
| UCI | `aether_profile='a'` | `aether_profile='b'` |
| `zgz-profile plan` row | `a`  `a`  `reverse`  `chain` | `b`  `b`  `chain`  `reverse` |
| Outer carrier (reverse) | Tor — `--tor-reverse --tor-bind` | Psiphon — `--psiphon-reverse --psiphon-bind` |
| Inside Aether (chain) | Psiphon — `--psiphon --psiphon-bind` | Tor — `--tor --tor-bind` |
| Route Xray dials | `PROFILE_A_OUT` → the Psiphon chain listener | `PROFILE_B_OUT` → the Tor chain listener |
| Route kind / carrier fields | `psiphon-chain-exit` / `tor-reverse` | `tor-chain-exit` / `psiphon-reverse` |

Profile C is the two-worker form: `dual-chain` runs both chains in one process,
`dual-reverse` runs one reverse carrier per worker. Neither is A or B, and
neither is described as such here.

## The contract both keep

1. **Four distinct listeners per worker.** `--bind` (Aether's own output),
   `--upstream` (this worker's inbound in the core), `--tor-bind` and
   `--psiphon-bind`. `zgz-aether` refuses to start rather than let two of them
   share a port: *"Aether listeners collide on port …; every listener of one
   process needs its own port."*
2. **The route dials the chain listener, never the carrier.** `zgz-profile
   routes` prints the port, and `zgz-mkconfig` writes exactly that port into
   the route's outbound. `test/test-profiles.sh` asserts the two agree for
   both profiles, and that all three of `--tor-bind`, `--psiphon-bind` and
   `--bind` are different for both.
3. **A chain exit is the exit; a carrier is not.** Profile A's route is a
   Psiphon exit reached through a Tor carrier; Profile B's is a Tor exit
   reached through a Psiphon carrier. A reverse worker's own output is
   Aether's, reported as `aether-output-via-…-reverse-carrier`, and is never
   called a Tor or Psiphon exit (`docs/profiles.md`).
4. **Reverse is refused unless it can work.** `aether_modes_validate`
   rejects a reverse carrier over HTTP/3, over plain WireGuard and over
   classic gool, and rejects `reverse + reverse` in one process — all before
   anything is launched, with the instruction to use two workers (Profile C
   `dual-reverse`).
5. **`--upstream` is the initial dialer.** Aether replaces its effective
   upstream with the carrier's local SOCKS endpoint once a reverse carrier is
   up. Each worker's initial upstream is its own inbound (`aether-via-<worker>`),
   which is routed to the node's own chain outbound — not to `proxy`, so a
   worker's upstream can never be handed back to the route balancer and loop.

## What this branch changed

**Admission gates both topologies (AUDIT R2).** A route's `eligible` column
used to follow the probe alone, so a worker that passed its probes was
reported as carrying traffic even when the core had never accepted the
outbound — and the DNS gate opened on that same column. Now:

* `route_enter` returns 1 when the stored outbound is missing or the core
  refuses the add; `route_leave` returns 1 when the core refuses a removal.
  Neither ever reports success it did not observe. With no core binary at
  all both return 0, because there is no balancer to ask (a machine without
  a core must not read as "the core rejected this route").
* `tick_route` records an admission flag (`_adm`) only from a successful
  `route_enter`, and `eligible` now requires *both* `TRAFFIC_VERIFIED` and
  `_adm = 1`. Quarantine recovery is likewise gated on the core taking the
  route back; a passing probe while the core refuses is `RECOVERING`, not
  recovered.
* A refusal is reported as an event (`the core did not admit the route`,
  `the core refused removal`) instead of being swallowed.
* `dns_gate_follow` opens only when an admitted route exists **and** a core
  binary is installed, with a distinct reason for each refusal, so a stale
  registry row plus a running resolver can no longer open client DNS on a
  machine that has nothing to hold the route.

Because the gate is read by every profile, this is a change to A and B
together: neither topology can be repaired by weakening the other's
admission.

**Coverage parity (this branch).** Profile A already asserted that its
carrier, exit and Aether output are three different listeners and that its
`--upstream` is its own inbound; Profile B asserted neither. Both assertions
are now made for Profile B as well, so a port-mapping regression in either
topology fails the same test.

## Evidence

| Claim | Evidence | Label |
|---|---|---|
| Both topologies plan, validate and allocate four distinct listeners | `sh test/test-profiles.sh` — **105 passed, 0 failed** | VERIFIED-LOCAL |
| The route dials the chain listener, not the carrier, in both | same suite, `Profile A/B: Xray dials the … listener` checks | VERIFIED-LOCAL |
| A refused add/remove is not reported as admission | `sh test/test-profile-admission.sh` — **39 passed, 0 failed**; the same run against the pre-fix `zgz-profile` fails 12 of them | VERIFIED-LOCAL (regression demonstrated both ways) |
| Client DNS follows admission and needs a core | same suite: gate `open`/`closed` and `resolver.servers` assertions, plus the refusal reason | VERIFIED-LOCAL |
| Full repository suite after all of the above | `sh test/run.sh` — see `TEST-REPORT.md` for the exact counts | VERIFIED-LOCAL |

The admission suite drives a stand-in core (a shell script honouring
`api lso|ado|rmo`), stand-in SOCKS workers and real `curl` probes. It is not
Tor, not Psiphon and not Aether.

## What is not proven — AETH-001

`AUDIT.md` carries **AETH-001**: a user-reported failure in which *Psiphon
reverse + Tor chain produces no usable sites*, i.e. exactly Profile B. What
this branch established, by reading the source and by dumping the argv both
profiles actually launch with:

* Profile A and Profile B produce **symmetric** command lines — the same four
  ports, the same upstream, only the two mode flags and which listener the
  route dials are exchanged. No port-mapping asymmetry was found.
* The historical *"No free port left in 10840-10845 for PROFILE_B_TOR_CHAIN"*
  allocator leak is already fixed by `manifest_prune` and is covered by the
  port suites.
* The worker path (which is what Profiles A and B use) is structurally
  checked; the single-process `chain:reverse` / `reverse:chain` layout is
  checked separately in `test/test-aether.sh`.

What is **not** established is the runtime fault itself. The real Aether
2.4.0 binary cannot be obtained in this sandbox (release-asset downloads are
blocked), so no reproduction against a real carrier, and therefore no
behavioural repair, has been made. `AUDIT.md` already says the correction is
to reproduce both pair orders against the real binary and then change the
smallest proven faulty layer, and explicitly **not to change port mapping by
guess**. That instruction is followed: **the port mapping is unchanged.**

AETH-001 stays **OPEN / BLOCKED (real Aether binary unavailable; real network
and AC-1304 hardware evidence absent)**. Nothing in this file should be read
as Topology B being proven on a data path.

## What the topology matrix adds — 2026-12-24

`test/test-aether-topology.sh` (**27 passed, 0 failed**, floor 25 in CI)
runs both pair orders through the real `zgz-aether` wrapper in worker mode
against a stand-in Aether that honours the wrapper's argv contract and
speaks real SOCKS5 with the nesting this file documents: chain and main
dial the reverse carrier's local endpoint once a reverse is up, the carrier
and the worker's upstream exit directly, and every hop forwards the request
unresolved - only the exit resolves, so a hop that resolved `exit.only`
locally could not reach the site and would fail the matrix.

Per order it asserts: all four listeners bound on their own ports, the
order's role flags and `--upstream` in the argv, the `zgz-aether` launch
diagnostics naming the same listeners and roles, real TCP through carrier,
chain, main and upstream each via `socks5h`, UDP ASSOCIATE refused with a
protocol code instead of a hang, five sequential chain connections, a
closed carrier failing the chain promptly (fault injection), and SIGTERM
releasing every listener. Shared: `reverse + reverse`, reverse over HTTP/3
and reverse over plain WireGuard refused before launch, and an occupied
main port failing with a structured `E_BIND_COLLISION` stage record. The
redacted launch trail it cross-checks is `zgz-aether`'s own
`aether-diag.ndjson` (landed the same day).

| Claim | Evidence | Label |
|---|---|---|
| Both pair orders launch with the documented listeners, roles and upstream | `sh test/test-aether-topology.sh` — **27 passed, 0 failed** | VERIFIED-LOCAL |
| Both pair orders carry real TCP end to end, with resolution only at the exit | same suite, four independent `socks5h` probes per order | VERIFIED-LOCAL (stand-in Aether) |
| Failures are bounded and structured (dead carrier, occupied port) | same suite, fault-injection and collision checks | VERIFIED-LOCAL |
| Launch diagnostics match the listeners actually bound | same suite, cross-check against `aether-diag.ndjson` | VERIFIED-LOCAL |

This does **not** change AETH-001's status: the stand-in proves our layer's
half of the contract - wrapper, argv, ports, chain composition, teardown -
while the runtime fault under the real Aether 2.4.0 binary, real Tor and
real Psiphon remains exactly where the section above left it: **OPEN /
BLOCKED**, port mapping unchanged, no behavioural repair claimed.
