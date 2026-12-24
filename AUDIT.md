# Audit of Zirgozar 1.0.0

What was found wrong before this version was released, how each thing was
confirmed, and what was done about it.

Everything below was measured on a real router — an OpenWrt 25.12.5 build on
`ipq40xx`, `arm_cortex-a7_neon-vfpv4`, with another proxy program installed alongside — in
front of a real Xray 26.3.27, a real nftables, real servers and a real browser
on the network. Nothing here was arrived at by reading the code and reasoning
about it. Where I suspected something and turned out to be wrong, that is
written down too: a fix for a problem that does not exist is its own kind of
bug, and the list of things that turned out to be fine is the more useful half
of an audit.

---

## 1. The Iran split made the tunnel impossible to start

**Severity: the tunnel never came up at all.**

Switch on *Send Iranian traffic direct*, and the service failed with:

```
no xray on this router can run the generated configuration
```

on a router carrying twenty-five megabytes of correct, current routing data in
`/etc/zirgozar/geo`.

A core reads `geoip.dat` and `geosite.dat` from its own asset directory —
`XRAY_LOCATION_ASSET`, defaulting to `/usr/share/xray` and the directory the
binary sits in. Ours are in `/etc/zirgozar/geo`. `find_xray` offers each candidate
core the generated configuration and keeps the first that accepts it, which is
the right way to choose a core — but it offered that configuration **without
telling any of them where to look**. So each core went to its default asset
directory, found either nothing or another front-end's file, and refused the
whole configuration. Every candidate refused it for the same reason, the list
of candidates ran out, and the service gave up.

Reproduced exactly, with the router's own settings and its own files:

```
failed to parse domain rule: geosite:ir > failed to load geosite: IR
  > code not found in geosite.dat: IR
```

The `geosite.dat` it had found was another program's, which carries different
categories. The right file was thirty centimetres away in `/etc/zirgozar/geo` and
nothing had told the core about it.

It only bit with the split switched on, because that is the only thing that
puts a geo category into the configuration. With it off, the same router
connected perfectly — which is what made this look like a problem with the
split rather than with where the core had been told to look.

**Fixed** in `find_xray`: the configuration is now offered to each core exactly
as the service will run it, asset directory included. Confirmed on the router —
the same configuration that every core refused is now accepted by the first.

**And a second layer**, because a geo file found on a router is not necessarily
the pair this expects: when every core still refuses a configuration that names
a geo category, the tunnel is brought up once more without the split, and the
page says that is what happened and why. Connected without the split beats a
page reading *could not connect*.

---

## 2. Refusing QUIC refused nothing

**Severity: a setting that did nothing, silently, in the one case it exists
for.**

`block_quic` writes a rule refusing UDP 443 so that browsers fall back to TCP.
It sat on the `forward` hook. A packet that the `prerouting` chain has handed
to the local transparent-proxy socket never reaches `forward` at all, so the
rule was never consulted.

Measured rather than reasoned about. With the setting **on**, a Chromium on the
network still fetched twenty-two of YouTube's files over `h3` — which is QUIC,
which is the thing the setting says it refuses:

| | resources over h3 | UDP 443 packets dropped |
|---|---|---|
| rule on the forward hook | 22 | 0 |
| rule in prerouting, ahead of tproxy | falls to reused sessions only | 72 |

The comment above the rule explained why it was on `forward`: nftables has no
`reject` in `prerouting`, and an earlier attempt to `reject` there made the
whole ruleset fail to load. Both halves of that are true. The conclusion was
wrong. `drop` is available in `prerouting`, and is what this needs — a browser
races QUIC against TCP on a first connection, so a dropped attempt costs the
race rather than the page.

**Fixed** in both firewall backends: the rule moves into `prerouting`, after
the reserved-address returns — so QUIC between two machines on the network is
left alone — and ahead of the tproxy rules, which is the only position where it
does anything.

**And a test that would have caught it.** Every combination of settings was
already generated and put in front of a real `nft`, and this rule passed every
one of those checks the entire time it was doing nothing: it was valid, and
unreachable. The suite now asserts *where* the rule is, not only that the
ruleset loads.

---

## 3. A warning about the one thing the reader had already done

Stopping PassWall2 leaves its `inet passwall2` table behind, empty. The check
for a second transparent proxy asked whether that table existed, so on a router
where the other program had been switched off — exactly what the page was asking for —
the front page still said:

> PassWall is also redirecting traffic on this router. Two transparent proxies
> will fight over the same packets.

Confirmed both ways on the router: the table is present with the other program stopped,
and the rules inside it are only there when it is running. The check now asks
whether anything in that table is still taking traffic — a `tproxy`, a
`redirect` or a `dnat` — rather than whether the table exists.

---

## 4. The front page reported the wrong failure

On a router that connects perfectly through a server added by hand, the page
said, before anything had been pressed:

> No subscription could be read, and there is no saved list to fall back on

Reading a subscription and being able to connect are different facts. Opening
the page starts a measurement, the measurement reads the sources, a source
failed, and the failure went straight to the front page — past the fact that
the router had a perfectly good server of its own and was about to connect
through it.

Which source failed and why belongs beside that source, on the Servers page,
and was already there. The front page now speaks once, when there is genuinely
nothing left to connect through, and names the way out of it.

---

## 5. The list's own address is blocked by the thing the list exists to fix

The default server list is published on `raw.githubusercontent.com`, which is
among the first things to disappear on the connection this program exists to
repair. The circle is real: the list cannot be read until the tunnel is up, and
the tunnel cannot come up without a server.

A fetch that fails outright is now retried through two public mirrors of the
same GitHub path — for the server list and for the routing data both. They
serve the identical file out of the identical public repository. Only
`raw.githubusercontent.com` addresses have mirrors; a subscription hosted
anywhere else is fetched exactly as it was written and nowhere else.

This does not remove the need for the cached list on disk, and does not replace
adding one server by hand, which is still the reliable way out of a cold start.

---

## 6. Smaller things, all confirmed

**`xhttp` links carry an `extra` object and it was being dropped.** Padding,
`xmux`, the separate download connection — all of it travels in the link as one
JSON object, and none of it was reaching the core, which means connecting on
terms the server was never told about. Passed through as JSON now. Measured
against a real server it changes nothing today; that is the good outcome and
not a reason to keep guessing.

**Several links pasted into one box were split on every space.** A link ending
`#سرور خانه` became `#سرور` plus a stray word that parsed as nothing, and the
name was quietly cut in half. They are split where a new link begins instead.

**Names were trimmed to 48 bytes with no regard for where a character ended.**
The parser runs in the C locale — deliberately, because a UTF-8 locale would
re-encode every byte above 127 while decoding base64 and corrupt every
non-English name. But that makes `length()` count bytes, and Persian is two
bytes a character, so the trim landed mid-character about as often as not. Half
a character is not a shorter name; it is a byte sequence that is no longer
UTF-8, and it travelled all the way to the web interface as a broken one. It
walks back to a character boundary now.

**A link's own name is used when none was typed.** Practically every share link
ends in `#something`. Someone who pastes one and leaves the name box empty
meant that name, in percent-encoded UTF-8, or inside the base64 of a `vmess`
link.

**A test that could not fail.** `geo_dir` deliberately falls back to
`/usr/share/xray` and `/usr/share/v2ray`, because twenty-five megabytes already
on the router is not worth downloading twice. That made the test for *no
routing data present* measure another front-end's files on any router that had
them. The search path is a variable now and the test empties it, which is the
only way for that test to mean what it says.

---

## Things I suspected and was wrong about

Recorded because each of these was a plausible cause of "it connects but
YouTube will not open", and each was measured and found innocent. Three of the
four would have been shipped as fixes if I had trusted the reasoning.

**The server.** Both of the user's own servers were put behind a throwaway
SOCKS inbound and asked for real pages. Both carried YouTube's front page —
877 KB of it — plus `i.ytimg.com` and `googlevideo.com`, at about 1.6 MB/s.
Neither server was the problem, and swapping servers would have "fixed" it for
exactly as long as the first server happened to be slow.

**`h3` in the ALPN list.** One of the links advertises `h2,http/1.1,h3` on a
TCP transport, which is nonsense — `h3` is HTTP/3, which is QUIC, which is not
TCP — and stripping it looked like an obvious correctness fix. Measured with
and without: no difference at all. A server that is not broken does not select
it. Left alone; the link says what it says.

**The missing `extra`.** Fixed on principle (§6) and measured before and after:
no difference on this server today. Worth passing through, not worth claiming
as a cure.

**QUIC being unusable through the tunnel.** The strongest hypothesis, and the
one the reporter's symptom fits best — YouTube is the most QUIC-heavy site
there is, and most free servers carry UDP badly. Wrong here: twenty-two of
YouTube's resources loaded over `h3` through this server, with everything
working. `block_quic` therefore stays **off** by default. It is a remedy for a
server that carries UDP badly, and it now works when it is switched on, which
is more than it did before.

**The DNS path.** Suspected because a poisoned or lost lookup looks exactly
like "the tunnel works but that one site does not". Ran the whole generated
configuration on spare ports and queried its own resolver: `www.youtube.com`,
`googlevideo.com` and `digikala.ir` all resolved, and the Iranian name came
back with Iranian addresses, which is the split working. Nothing wrong with it.

---

## What is still not covered by a test

Said plainly, because the value of the suite is in knowing where it ends.

**The transparent proxy path, end to end, in CI.** The rules are generated for
every combination of settings and loaded into a real `nft`, the positions that
matter are asserted, and the whole path was driven by hand on the router for
this release — the other program stopped, tunnel up, a browser on the network fetching
real pages, counters read back. None of that runs on a build machine, because
it needs a second machine on a LAN behind the router.

**The iptables backend against a real firewall3 router.** Written, and checked
for the shape of what it emits. Never run on a router that actually uses it —
every machine to hand runs nftables.

**hysteria2 and tuic carrying real traffic.** The bridge is exercised as far as
"the helper starts and offers a SOCKS port". Whether a real hysteria2 server
carries a real page through it is untested.

**The mirrors.** They only run when the primary address fails, which on a
working connection it does not. The rewriting is unit-tested; the mirrors
themselves being up is somebody else's uptime.

**dnsmasq on a router with several instances.** Another program may run more, and
the drop-in is written into the directory the generated configuration names. It
was correct on the router tested. A router with a different arrangement of
instances has not been tried.


---

## PR #23 current-head audit — 2026-12-20

Audited branch: `fix/zirgozar-pr22-production-completion`  
Audited HEAD before this audit commit: `6e284f8fc259f5707f620514d5bc2e083f994206`  
PR #23 remains OPEN / unmerged. This section is a source review; it does not claim a fresh runtime or hardware test.

| ID | Severity | File:line / evidence | Root cause | Planned correction | Regression proof |
|---|---|---|---|---|---|
| CI-001 | Medium | `.github/workflows/release.yml`: two `actions/setup-go` steps use `go-version: stable`; Go modules declare `go 1.22` | Floating toolchain makes CI non-reproducible and can silently change compiler/vet behavior between runs | Pin both setup-go steps to the same exact supported Go patch release; add a guard that rejects floating Go selectors | Release toolchain pin test plus exact-head workflow |
| CI-002 | High | `.github/workflows/release.yml`: geo data fetched from `FDeghy/Iran-v2ray-rules/release` without immutable commit/tag or SHA-256 verification | A moving branch can change build/test inputs without a source revision; fetched bytes are not authenticated | Pin immutable release/tag or commit and verify independently recorded SHA-256 values before use | Download-integrity test with corrupted/mismatched fixture and release workflow |
| CI-003 | High | `.github/workflows/release.yml`: Xray, sing-box, sing-box-lx and patterniha archives are downloaded and extracted without consistently verifying pinned SHA-256 digests | HTTPS authenticates transport but not the expected release artifact; upstream asset replacement or compromised release can alter CI inputs | Add immutable version references and verified digests for every downloaded executable/archive before extraction or execution | Integrity-check regression test plus exact-head workflow |
| CI-004 | Medium | `.github/workflows/release.yml`: push triggers every branch and pull_request trigger is broad; current PR event and push event can both execute the expensive matrix | Duplicate event execution wastes runner capacity and makes evidence harder to correlate | Narrow triggers and add concurrency keyed to workflow/ref/SHA while preserving manual dispatch and release tags | Workflow policy test and GitHub Actions run evidence |
| GT-001 | Critical | `tools/gtcrypto/README.md` explicitly states the helper does not fetch envelopes, maintain a tunnel, dispatch authenticated commands, configure Xray or establish a data path | Crypto envelope opening and GitHub provisioning are control-plane primitives, not a router-side traffic transport | Do not label GitHub Actions as a user-traffic host; design a provider adapter for an independently authorized endpoint and keep data plane blocked until real transport and egress tests exist | Authenticated session, replay, forwarding, DNS, leak and renewal end-to-end tests; currently NOT RUN |
| OWRT-001 | High | `test/openwrt-system-qemu.sh` exercises the x86_64 APK path; no evidence in this workflow establishes 24.10.x opkg/IPK lifecycle or physical ARMv7 Gale behavior | Current QEMU acceptance is narrower than the required OpenWrt/version/architecture matrix | Add distinct 24.10.x IPK/opkg and architecture smoke scenarios without treating x86_64 as ARM hardware evidence | OpenWrt 24.10 QEMU result and hardware-test.sh output; currently NOT RUN / HARDWARE-PENDING |

### Verified repository state at audit time

- PR #21: OPEN, head `28ef3343c1b00d970782229181a1633b6d1ef92d`.
- PR #22: OPEN, head `287f6abeffbc3828ce2617a9e65dbac4dac91d28`.
- PR #23: OPEN, head `6e284f8fc259f5707f620514d5bc2e083f994206`.
- PR #22 is an ancestor of PR #23: compare reports 158 ahead / 0 behind, merge base is PR #22 HEAD.
- PR #23 is 164 commits ahead of master / 0 behind.
- PR #21 has independent history; this does not prove or disprove feature parity.
- Exact-head PR workflows observed: Build and release packages, GitHub Tunnel runner tests, Go helper gates, Parser fuzzing, Optional Rust brain gates, CodeQL, Test coverage — all completed SUCCESS on the observed head.
- The exact-head package workflow's artifact contents have not yet been independently extracted in this audit; workflow success alone is not evidence of both OpenWrt versions or hardware.
- The current release workflow still contains floating Go selectors and unpinned external test downloads. Those are source findings, not claims that a particular run failed.

No product code was changed before this audit section was committed.


## Authoritative PR #23 audit — 2026-12-20 (source HEAD `23e1f6507cb2673eaaea9bc2808ab476e813650e`)

This section supersedes earlier live-state snapshots in this file. Historical audit entries are retained as history; their old SHAs and workflow outcomes are not current evidence.

### Verified repository state

- PR #21: OPEN / unmerged; head `28ef3343c1b00d970782229181a1633b6d1ef92d`.
- PR #22: OPEN / unmerged; head `287f6abeffbc3828ce2617a9e65dbac4dac91d28`.
- PR #23: OPEN / unmerged; branch `fix/zirgozar-pr22-production-completion`; head `23e1f6507cb2673eaaea9bc2808ab476e813650e`; base `master`.
- PR #22 → PR #23: 162 ahead / 0 behind; merge base is the PR #22 head.
- PR #21 → PR #23: 168 ahead / 30 behind; merge base is `master`. This is separate history, not a feature-parity verdict.
- No merge, close, force-push, branch deletion or direct `master` update was performed during this audit.

### Findings (read-only audit; no product code changed in this commit)

| ID | Severity | File:line | Evidence | Root cause | Planned correction | Regression proof |
|---|---|---|---|---|---|---|
| CI-001 | High | `.github/workflows/release.yml:832-861` | Every architecture-matrix build job lists the SDK directory, downloads a large SDK archive, extracts it, and sets `APK_BIN` locally. The current matrix has 27 architecture builds. | Host `apk` bootstrap is inside the per-architecture job rather than a single prerequisite job. | Add one pinned, integrity-checked `apk-tool` job; publish the verified host tool as a workflow artifact; consume it in each architecture job without downloading the SDK again. | Extend `test/test-release-toolchain-pins.py` to assert one SDK download job, artifact handoff, and no SDK download inside `build (…)`; exact-head Build/Release run. NOT RUN. |
| CI-002 | High | `.github/workflows/release.yml:299-302`; `package/zirgozar/files/zirgozar.config:56-57,558` | CI downloads `geoip.dat` and `geosite.dat` from `FDeghy/Iran-v2ray-rules/release`; shipped defaults also reference that moving branch. | Mutable branch content is part of the build/runtime input without a pinned immutable revision and independently checked digest. | Select a reviewed immutable upstream release/commit, record both file digests, verify before use, and update runtime URLs/metadata consistently without breaking existing configs. | Extend the release integrity test with valid and corrupted geo fixtures; assert no moving geo ref remains in new defaults. NOT RUN. |
| CI-003 | High | `.github/workflows/release.yml:223,260,301-302,325-339` | Xray, sing-box, geo data, multiple sing-box-lx archives and Patterniha are downloaded before extraction/use; the inspected steps do not verify a reviewed SHA-256 manifest for each downloaded payload. | HTTPS protects the transport but does not bind CI to an expected upstream artifact digest. | Maintain an immutable version+SHA-256 lock for every executable/archive/data asset; verify the bytes before extraction or execution; update locks only through reviewed changes. | Integrity regression test for each asset class, including byte-tampering fixtures, plus Build/Release run. NOT RUN. |
| CI-004 | Medium | `.github/workflows/release.yml:16-21` | Push accepts every branch and pull_request is broad. At this exact PR head, Build/Release was queued for both push run 50576568310 and pull_request run 50576571407. | Same source change can start both an expensive push and PR pipeline; concurrency includes event/ref identity, so the duplicate events do not cancel each other. | Define deliberate PR/branch/tag/manual triggers and a concurrency strategy that avoids duplicate matrix work while preserving required checks and release semantics. | Extend `test/test-release-toolchain-pins.py` or add a workflow-policy test for trigger/concurrency contract; exact-head Actions evidence. NOT RUN. |
| OWRT-001 | High | `test/openwrt-system-qemu.sh:20-22,92-96`; `.github/workflows/release.yml:1027-1034` | The system test hardcodes official OpenWrt 25.12.6 x86/64, refreshes APK indexes, and installs an APK with `apk add --allow-untrusted`. The workflow invokes it only for the x86_64 matrix build. | The only booted system acceptance path is 25.12/APK; no 24.10.x x86_64 boot/install path exercises the IPK with opkg. | Parameterize image/version/package-manager handling and add the 24.10.x IPK/opkg path inside the existing `release.yml` workflow (no second pipeline). Preserve the baseline unsigned APK scenario and add a separate signature-verified install scenario. | Per-version guest acceptance with explicit PASS/FAIL lines; artifact `openwrt-test-<version>`; 24.10 IPK/opkg and signed-path scenarios. NOT RUN. |
| OWRT-002 | Medium | `test/openwrt-system-qemu.sh:145-155,257-284` | Guest checks write PASS/error text to the serial log and end with `OPENWRT_SYSTEM_QEMU_ACCEPTANCE=PASS`; the workflow uploads architecture packages but no per-version `summary.txt` evidence artifact. | System acceptance is not emitted through a durable machine-readable summary contract and retained artifact. | Write `summary.txt` with PASS/WARN/FAIL rows and final `RESULT: PASS|FAIL`; upload console/guest logs and summary as `openwrt-test-<version>` from the existing package workflow with `if: always()`. | Parse summary contract; fail on missing/failing result; verify artifact contents for each OpenWrt version. NOT RUN. |
| GT-001 | Critical | `tools/gtcrypto/README.md:3,21-24`; `tools/gtcrypto/connectivity.go:338-380,518-590` | README says the helper does not start/maintain a tunnel and that the caller must fetch the envelope, enforce durable replay, schedule expiry and clean old state. `connectivity.go` selects HTTP clients for GitHub API/OAuth traffic only. | The current implementation is a GitHub control-plane/path manager plus envelope primitive, not a router-side session transport or traffic data plane. | Keep GitHub Actions out of the persistent user-traffic path. Add a provider abstraction for an independently authorized endpoint, then implement authenticated session retrieval, durable replay/expiry state, Xray integration, route/DNS/firewall gating and TCP/UDP capabilities only where the provider supports them. | Test-only local endpoint integration, replay/expiry/renewal, traffic forwarding, DNS and leak tests; live provider and real network remain separately gated. NOT RUN. |
| GT-002 | High | `contrib/github-tunnel-proxy/agent/gt-agent.mjs:95-104`; `contrib/github-tunnel-proxy/test/policy.test.mjs:18-39,138-159` | Runner sets `endToEndVerified = false` unconditionally; WebSocket 101 is documented as transport reachability only. Policy regression prevents GitHub-hosted Actions from launching the persistent user-traffic runner. | Runner bundle is experimental and hosted runtime is intentionally disabled; an edge handshake is not evidence of client authentication or forwarded traffic. | Preserve the provider-policy guard. Do not copy the persistent workflow into managed account repos. Any future endpoint must be explicitly permitted and independently authorized; keep readiness states distinct. | Keep policy regression; add provider-independent endpoint tests only when a permitted provider exists. NOT RUN. |
| AETH-001 | High | `package/zirgozar/files/zgz-aether:217-220,300-334,394-396`; `test/test-aether.sh:120-130` | User-reported failure: Psiphon reverse + Tor chain produces no usable sites. The wrapper has a special `chain:reverse` port layout (sets Psiphon bind to port 0); current regression coverage checks argv/port shape for both pair orders, not real Aether carrier establishment and independent destination traffic. | The exact runtime fault is not established by this source-only review. Candidate boundary is the reverse carrier listener/upstream binding and how Aether 2.4.0 combines `--psiphon-reverse` with `--tor`; current unit/rig assertion cannot prove the path. | Reproduce both pair orders against the real Aether 2.4.0 binary, capture sanitized startup logs and listener ownership, probe Aether upstream and final SOCKS separately, then change the smallest proven faulty layer. Do not change port mapping by guess. | Add a regression to `test/test-aether.sh` that runs both directions and checks independent TCP/HTTPS egress through the final SOCKS; require exact destination success and no direct bypass. Landed 2026-12-24 as `test/test-aether-topology.sh` (**27/0**, floor 25 in CI): both pair orders through the real wrapper against a stand-in Aether, four independent `socks5h` probes per order (carrier/chain/main/upstream), DNS-passthrough guard (only the exit resolves), UDP ASSOCIATE refusal, dead-carrier fault injection, SIGTERM teardown and the structured `E_BIND_COLLISION` record, cross-checked against `zgz-aether`'s redacted `aether-diag.ndjson` launch trail. Real-Aether-binary, real-carrier and real-network legs: NOT RUN (blocked). |
| SEC-001 | Medium | `.github/scripts/ci_audit.py:24-132`; package verification in `.github/workflows/release.yml:909-1011` | The release audit validates skipped jobs/steps and architecture build counts; package verification compares expected paths/permissions but there is no dedicated gate scanning non-test production source and built package binaries for forbidden mock/stub markers or unconditional success paths. | The no-mocks-in-shipped-code policy is not implemented as an explicit build/release invariant. | Add a deterministic source/package scanner with test-only fixtures, carefully scoped production paths and an allowlist only for reviewed literal false positives; scan package contents and executable strings without weakening other tests. | Scanner unit tests for each forbidden marker and a built-package negative fixture; release workflow gate. NOT RUN. |

### Current evidence limits

- The exact-head PR workflows observed at audit time were still queued/in progress; no current-head workflow is claimed as passed.
- Previous run 50531336778 has a successful x86_64 OpenWrt 25.12.6 System-QEMU step (job 155921849592), but its artifacts are architecture package bundles, not the required per-version `summary.txt`; it does not prove OpenWrt 24.10.x or physical hardware.
- The release workflow's Go versions are already exact literals (`1.26.12` and `1.22.10`); the older audit note about `stable` is stale and is not carried forward as a current finding.
- Action references inspected in the release workflow are full commit SHAs; the requested action pinning issue is not re-reported as a present defect.
- No fresh on-router Aether reproduction, live GitHub App consent/provisioning, independently permitted data-plane provider, real traffic/leak test or physical Gale/IPQ4019 test was available during this review.

---

## PR #23 exact-head CI failure audit — 2026-12-20 (HEAD `1432ab7399010eec7480f76e7aa2a65506ba1aba`)

The screenshots supplied with this review correspond to Build and release packages run
[50577494193](https://github.com/ysa-py/zirgozar/actions/runs/50577494193), job
`test` (job ID `156063047323`). This is a package-test failure, not a package
installation or QEMU boot failure.

| ID | Severity | File:line | Evidence | Root cause | Planned correction | Regression proof |
|---|---|---|---|---|---|---|
| CI-005 | Medium | `test/test-package.sh:173-202`; `test/openwrt-system-qemu.sh:123,174-195` | Exact job log: `== the x86_64 package build includes a real OpenWrt System-QEMU install gate` followed by `FAIL - the System-QEMU boot/install/permission gate is incomplete`; package test ends `365 passed, 1 failed`. The current QEMU script chooses `PACKAGE_NAME="zirgozar.$PACKAGE_FORMAT"`, then downloads `"/tmp/$PACKAGE_NAME"` using the runtime `$HTTP_PORT`, and installs with `apk add ... "/tmp/$PACKAGE_NAME"`. The static test still requires the former literal `/tmp/zirgozar.apk` and `__HTTP_PORT__` command strings and the retired `UCI_CONFIG_PERMS` assignment. | The System-QEMU harness was parameterized for APK/IPK and dynamic host ports, but its package-contract test was not updated with the same interface. It therefore fails before the dependent package-install/QEMU jobs can run. | Keep every existing behavioral assertion; rewrite only the stale source-string assertions to verify the current dynamic package-name/download/install templates and actual UCI mode extraction. Do not remove the x86_64 job guard, image checksum, baseline `--allow-untrusted` install, health check, or forbidden-rpcd-reload check. | `sh test/test-package.sh` in the release workflow, followed by the actual QEMU step. Exact-head run must show Test package PASS and QEMU guest acceptance PASS. |
| OWRT-003 | Medium | `test/openwrt-system-qemu.sh:198-204` | The runtime mode check computes `UCI_PERMS` and `UCI_MODE`, then fails via a bare `[ "$UCI_MODE" = "-rw-------" ]`. The package contract already requires a specific diagnostic, `unexpected GitHub rotation UCI mode:`, which is absent from the runtime script. The network-interface failure guard `neither br-lan nor eth0 appeared` is present and is not a finding. | A permissions regression aborts under `set -e` without identifying the observed mode or expected mode in the guest log. | Preserve the exact mode assertion and add a fail-closed diagnostic showing the observed permission string and expected `-rw-------`. Do not print file contents or secrets. | QEMU package test asserts both the exact mode check and its diagnostic; guest run verifies the installed config remains mode 0600. |

### Exact evidence boundary

- Current PR #23 head at audit time: `1432ab7399010eec7480f76e7aa2a65506ba1aba`; PR #23 remains OPEN / unmerged.
- Run [50577494193](https://github.com/ysa-py/zirgozar/actions/runs/50577494193), job `test` / `156063047323`: FAILED at the `Test package` step. All preceding test steps in that job succeeded; the package test emitted 365 passed and 1 failed.
- The failing assertion is the static System-QEMU source-contract check described in CI-005. Steps `Test package installation`, and the downstream build/release gates were skipped as a consequence. This run does **not** establish a QEMU installation attempt or QEMU result.
- The other six PR workflows for this same head completed SUCCESS: runner `50577494227`, Go `50577494209`, parser fuzzing `50577494175`, CodeQL `50577494208`, Rust Brain `50577494414`, and coverage `50577494207`.
- PR #22 remains an ancestor of PR #23 (164 ahead / 0 behind); PR #21 remains divergent (170 ahead / 30 behind). No product code was changed as part of this audit entry.
- Existing QEMU source already contains the missing-network-interface guard. It is not to be added again or represented as a new fix.

---

## OpenWrt dual-package acceptance gap — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Planned correction | Regression proof |
|---|---|---|---|---|---|---|
| OWRT-004 | High | `.github/workflows/release.yml:1027-1043`; `test/openwrt-system-qemu.sh:10-28,183-250` | The QEMU script already supports `25.12.6:apk` and `24.10.8:ipk`; the latter image SHA-256 `23872c64fdb66d0765e0d17f71453a66e7a91e9ecb10606d5f738e6d166e14ae` matches the official OpenWrt 24.10.8 x86/64 image index. The workflow currently invokes only the 25.12.6 APK path and uploads only the general architecture package bundle. It does not invoke the signed-APK subpath or upload per-version QEMU `summary.txt` artifacts. | The test harness gained APK/IPK parameterization and summary generation, but the release workflow was not wired to invoke every supported acceptance path or preserve its results. | In the existing `release.yml` build job, run 25.12.6 APK baseline plus signed reinstall using the generated matching public key; run 24.10.8 IPK/opkg against the package built in the same job; upload separate `openwrt-test-25.12.6` and `openwrt-test-24.10.8` artifacts containing each `summary.txt` and logs. Do not add a second workflow. | Extend `test/test-package.sh` to assert both version-specific steps, signed install mode and artifact names; exact-head Build/Release run must show each guest test `RESULT: PASS` and both artifacts present. Current runs are queued; this new gate is NOT RUN until Actions completes. |

---

## CI-004 exact-head duplicate matrix evidence and correction — 2026-12-20

At exact PR #23 head `370d6cd39e88da75aded9c8c2ebe3fc99cdfcf53`, the release workflow created two heavy package matrix runs for the same source commit:
- pull_request run [50578769531](https://github.com/ysa-py/zirgozar/actions/runs/50578769531), event `pull_request`;
- push run [50578767472](https://github.com/ysa-py/zirgozar/actions/runs/50578767472), event `push`.

Both had the same `head_sha` and were observed queued. This confirms CI-004 is not merely theoretical. The release workflow currently uses `push.branches: ['**']` plus an unrestricted `pull_request`; its concurrency key includes event/ref, so the duplicate jobs do not supersede each other.

Root cause: feature-branch pushes that already have a PR to `master` invoke the expensive package workflow twice. Correction: limit `push.branches` to `master`, retain version tags `v*`, restrict `pull_request.branches` to `master`, and preserve `workflow_dispatch`. Add a regression test in the existing release CI-control test step. This intentionally means a feature branch without a PR uses manual dispatch for this heavyweight package workflow; it does not silently launch duplicate builds. No product routing/package behavior changes.

---

## Static warning inventory and parser lint findings — 2026-12-20

The exact PR merge-test run `50577494193` used synthetic merge commit `5b10d46faa4cd38f9686b3304fed845b64f9167a` (PR head `1432ab7...` merged into master `dbe4b51...`). Its source-security job completed SUCCESS.

| ID | Severity | File:line | Evidence | Root cause / classification | Planned fix / disposition | Regression proof |
|---|---|---|---|---|---|---|
| WARN-001 | Low | `package/zirgozar/files/zgz-parse:179-190,1894-1901`; `build/check-native-languages.py` | Native diagnostic artifact has 2 occurrences of gawk `reference to uninitialized argument 'form'` at `qs()` line 185 and 2 occurrences of `substr: source string is zero length` at `jraw()` line 1896 for the fixed fixture. | `qs()` exposes a third optional argument but many normal calls omit it; AWK treats the absent argument as empty/false, but gawk correctly reports the implicit default. `jraw()` calls `substr()` when its input is empty, which is an unnecessary empty-input path. | Split the API into a two-argument default wrapper and an explicit three-argument mode helper; pass the mode only at existing form-decoding call sites. Return early for empty JSON text. Make the native diagnostic gate reject these two exact regression warnings without suppressing the rest of `--lint`. | Run fixed parser fixture under `gawk --lint`; assert those two warnings are absent, all standalone ucode compiles return 0, and existing parser fixture/fuzz suites pass. |
| WARN-002 | Informational / justified | `package/zirgozar/files/zgz-parse` function parameters | Same artifact contains 158 `parameter shadows global variable` diagnostics. Examples include local loop/index parameters `i`, `n`, and `p` in helper functions. | In AWK, names listed after the extra whitespace in a function signature are function-local parameters/locals. The warnings identify intentional lexical shadowing of top-level scratch variables; they do not prove a global write or runtime defect. Renaming hundreds of public/internal function locals in one sweep risks parser regressions. | Preserve exact lint output; inventory and document the intentional local scope. Do not blanket-suppress the category. Refactor individual functions only with behavioral tests if a real cross-scope defect is found. | Parser fixtures and fuzz tests; warning inventory review. |
| WARN-003 | Informational / justified pending expanded fixtures | `package/zirgozar/files/zgz-parse:BEGIN/END and optional mode rules` | Remaining gawk diagnostics include references to unset `-v` mode flags such as `CHECK_DIAL_MODE`, `LABEL_DECODE`, `DECODE`, `XCONFIG`, `STORED_OUTBOUND`, `WARPCONF`, `OVPNCONF`, and related parser-mode variables. They are evaluated as empty/false when the option is not supplied. | The lint fixture intentionally exercises ordinary VLESS input and a rejected line, not every mutually exclusive command-line mode. Gawk reports the absent optional mode variables even though AWK's default empty value is the designed false state. | Keep these diagnostics visible and add mode-specific fixtures over time; do not initialise all flags by overwriting values supplied via `-v`, and do not suppress gawk lint globally. | Dedicated tests for each mode and parser fuzzing. |

### Warning artifacts from run 50577494193

- ShellCheck POSIX/Bash portability: 145 scripts scanned; 0 new findings; 239 retained baseline findings.
- BusyBox profile: 47 scripts scanned; 0 new findings; 22 retained baseline findings.
- ESLint/Python warning inventory: 109 files; 0 new findings; 197 retained ESLint `no-unused-vars` findings, all 197 reviewed and 0 unreviewed.
- All standalone ucode compile checks in the native artifact returned 0 (8 scripts).
- The AWK log is an inventory for the fixed fixture; its `gawk --lint` process returned 0, but its 211 diagnostic lines are not proof that every parser mode is warning-free.
- The security job itself completed SUCCESS. These are merge-ref findings for `5b10d46...`, not a fresh scan of later commits. The zero-new-finding result must not be presented as removal of the retained baseline warnings.

---

## CI-006 stale-run concurrency isolation — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Planned fix | Regression proof |
|---|---|---|---|---|---|---|
| CI-006 | Medium | `.github/workflows/release.yml:concurrency` | The current group contains `${{ github.sha }}`; every new commit to one PR ref gets a distinct group even with `cancel-in-progress: true`. The branch has accumulated multiple older queued Build/Release runs while the latest run is also queued. | Commit SHA prevents newer commits on the same PR/master/tag ref from coalescing/cancelling superseded pending runs. The separate `workflow_dispatch` run-ID suffix already provides the necessary isolation for manual runs. | Remove `github.sha` from the group while retaining workflow name, ref, and a unique `github.run_id` suffix for manual dispatch. This lets a newer PR revision supersede older work on that same PR ref, while manual runs remain independent. | Extend `test/test-release-toolchain-pins.py` to assert the group excludes commit SHA and preserves manual run isolation. Confirm current PR run is not duplicated and future same-PR revisions share one group. |

---

## DNS-001 — Sing-box encrypted DNS returns a prohibited answer — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Planned fix | Regression proof |
|---|---|---|---|---|---|---|
| DNS-001 | High | `test/test-encrypted-dns-live.py:155-170, 291-302`; `test/test-encrypted-dns.sh:140-162`; `package/zirgozar/files/zgz-sbconfig:1181-1188, 1279-1297`; `package/zirgozar/files/zgz-mkconfig:1453-1457` | Run [50579482250](https://github.com/ysa-py/zirgozar/actions/runs/50579482250), job `156074658815`, step `Test encrypted-dns`: exact failure `AssertionError: poisoned.encrypted.example.net: DNS returned a poisoned address`; summary `46 passed, 1 failed`. Official Sing-box binary in the same job reports version `1.14.8`. TLS transport succeeds for the preceding valid query. | Not yet conclusively isolated. Source currently intends to translate Xray `unexpectedIPs` to Sing-box DNS response rules: `evaluate(dns-remote)`, `match_response:true + ip_cidr`, `predefined SERVFAIL`, then `respond`. The current static test checks only that an `ip_cidr` entry exists; it does not assert the selected version path or the complete rule sequence. The live test does not print the generated DNS rule set or raw answer when it fails. | First add source-contract assertions for the exact generated rule order and version 1.14.8 path, and fail diagnostics that capture only fixture DNS metadata (RCODE, answer-section A/AAAA addresses, observed test-query names and generated DNS rules). Keep the poison-address rejection assertion unchanged. Use the resulting next Actions run to distinguish incorrect translation from core response-matching behavior before changing product DNS routing. | `test/test-encrypted-dns.sh` must assert the complete modern rule sequence and the no-legacy branch for 1.14.8; `test/test-encrypted-dns-live.py` must prove: clean answer passes, poisoned answer is rejected, mixed poisoned/clean answer is rejected for native sing-box, wrong certificate fails closed, and no plain-DNS fallback occurs. Exact-head CI must pass. |

## DNS-001 diagnostic/test coverage update — 2026-12-20

The follow-up regression harness now explicitly asserts that the 1.14+ generated DNS configuration has the ordered `evaluate → match_response/ip_cidr → predefined SERVFAIL → respond` chain and that the resolver remains `dns.final`. The live fixture prints DNS rule JSON and (on failure) DNS response metadata plus the core debug-log tail. The original poisoned-address assertion remains unchanged. This is diagnostic work to identify the production cause; it is not evidence that DNS-001 is resolved.

### DNS-001 differential diagnostic extension — 2026-12-20

A minimal reference Sing-box DNS configuration now runs before the Zirgozar-generated configuration, with the same local TLS DNS transport and proxy but only the three required response-filter rules. Both reference and generated poisoned/mixed queries must return an actual DNS SERVFAIL (RCODE 2); timeouts are not accepted as passing evidence. This separates core behavior from translation/order/other-rule interference.

### Sing-box version comparison — 2026-12-20

The failing job used Sing-box 1.14.8. The official upstream release list shows 1.14.10 released on 2026-12-18; a source compare of upstream tags `v1.14.8...v1.14.10` contains 62 commits. The only modified DNS-path file in the compare is `dns/client.go`, where RCODE error inspection changes from `errors.As` to `errors.AsType`; `dns/router.go` and `route/rule/rule_dns.go` are unchanged in this comparison. The failure contains a successful NOERROR answer from the TLS fixture, not an upstream RCODE error, so a blind core-version bump is not yet a justified fix. Keep the existing pin until the differential reference test identifies the failing layer.

---

## QEMU-001 — System-QEMU smoke path never reaches guest acceptance — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Fix | Regression proof |
|---|---|---|---|---|---|---|
| QEMU-001 | High | `test/openwrt-system-qemu.sh:279-343` | Run [50584424654 / x86_64 build job 156090015480](https://github.com/ysa-py/zirgozar/actions/runs/50584424654/job/156090015480?pr=23). The 25.12.6 artifact's `console.log` ends at `QEMU_CLOCK_READY=$?`; no `QEMU_NETWORK_READY` or `QEMU_SMOKE_DONE` markers appear. Its `summary.txt` reports exit status 1 after the 600-second Expect wait. The 24.10.8 artifact has no `console.log`; `gzip` prints `decompression OK, trailing garbage ignored` and the script exits 2 before `qemu-img info`. Both archives passed their configured SHA-256 checks; both host HTTP logs show the local preflight request (not proof that guest installation ran). | The Expect/Tcl double-escaping in the clock/network/smoke send strings transmits shell status variables incorrectly; the clock matcher expects a numeric sentinel but the guest prints literal `$?`. Separately, GNU gzip returns exit code 2 for the known trailing-junk warning despite successfully producing the complete image. The test treats that documented warning as fatal. | Replace shell-status expansion with explicit `if/then` sentinels and Tcl braced command blocks; accept only the exact gzip trailing-garbage warning after the pinned archive checksum has passed, then require a non-empty image and successful `qemu-img info -f raw`. Hide transient host HTTP readiness-probe errors and fail with the server log if the process exits. | A dedicated host-side regression test exercises normal gzip, the exact trailing-garbage case, and corrupt input using a stub `qemu-img`; source guards ensure the QEMU Expect block emits numeric clock/network/smoke markers. Exact-head QEMU must boot both images and install the real APK/IPK before PASS. |

## CI-007 — CI summary misclassifies expected non-x86_64 QEMU skips — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Fix | Regression proof |
|---|---|---|---|---|---|---|
| CI-007 | Medium | `.github/scripts/ci_audit.py:20-39`; `test/test-ci-audit.py` | In run [50584424654 / ci-summary job 156093433519](https://github.com/ysa-py/zirgozar/actions/runs/50584424654/job/156093433519?pr=23), the summary marked expected skips across non-x86_64 matrix jobs as unexplained. The current allow-list recognizes only the 25.12.6 QEMU boot step, not the 24.10.8 boot step or the two x86_64-only evidence-upload steps. All four steps are explicitly guarded by `matrix.openwrt_arch == 'x86_64'`. | The CI audit allow-list is incomplete relative to the workflow's actual conditional steps. This creates false errors on 29 non-x86_64 build jobs even when those steps are correctly skipped. | Classify all four x86_64-only QEMU/evidence steps as NOT APPLICABLE on non-x86_64 jobs; leave them unexpected on the x86_64 job, so skipping the required acceptance run still fails. | Extend `test/test-ci-audit.py` to model all four steps: non-x86_64 skips pass with an explicit reason, while an x86_64 QEMU skip or failure still makes the build gate fail. |

---

## QEMU-002 — OpenWrt BusyBox smoke invokes a missing GNU utility — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Fix | Regression proof |
|---|---|---|---|---|---|---|
| QEMU-002 | High | `test/openwrt-system-qemu.sh:244-254` | Run [50588246866 / x86_64 build job 156099084286](https://github.com/ysa-py/zirgozar/actions/runs/50588246866/job/156099084286?pr=23), artifact `openwrt-test-25.12.6` (17350289033): official 25.12.6 boots; QEMU clock/network/DNS markers pass; the real APK downloads and installs; package files, init scripts, UCI permissions and rpcd health pass. The signed-APK stage then exits 127 at `install -m 0644 ...` with `install: not found`. | The guest acceptance script calls the GNU `install` utility, which the official minimal OpenWrt BusyBox image does not provide. This is a test portability defect after the initial package install, not an APK/core failure. | Create the target directory, copy the public signing key with BusyBox `cp`, and set the exact mode with BusyBox `chmod 0644`. Do not add a package dependency solely to satisfy the test. | A source regression test forbids the GNU `install -m` command and requires the `mkdir/cp/chmod` sequence. Exact-head QEMU must complete both the baseline APK install and the signed APK reinstall, then upload full console and summary evidence. |

## IPK-001 — Stock OpenWrt 24.10 cannot install the IPK because dnsmasq-full conflicts with the preinstalled dnsmasq — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Fix | Regression proof |
|---|---|---|---|---|---|---|
| IPK-001 | High | `package/zirgozar/Makefile:26`; `build/packages.inc.sh:37`; `package/zirgozar/files/zgz-deps:95,205-248`; `package/zirgozar/files/zgz-common.sh:2733-2769` | The same x86_64 build job, artifact `openwrt-test-24.10.8` (17351336301): official 24.10.8 boots; QEMU clock/network/DNS, IPK download, feed refresh and signature verification succeed. `opkg install zirgozar.ipk` then fails while installing dependency `dnsmasq-full`: it clashes with the stock installed `dnsmasq` over `/etc/init.d/dnsmasq`, `/usr/sbin/dnsmasq`, DHCP scripts and other shared files. The IPK control metadata currently makes `dnsmasq-full` a hard dependency, so opkg attempts the conflicting replacement before Zirgozar's own dependency helper can run. | The repository already has a transactional `install_dnsmasq_full opkg` path that downloads the replacement and rollback IPK before removing the old package, restores the user's DHCP/dnsmasq files, installs `dnsmasq-full`, and reapplies DNS state. Reuse it after the Zirgozar package has been unpacked: declare the existing virtual provider `dnsmasq` as the package-manager prerequisite, ship and enable an early-boot dependency bootstrap ahead of the main service, and refuse to start the tunnel if `dnsmasq-full` is still absent. The bootstrap must run after network availability and outside the opkg transaction. | The package-control regression test requires `dnsmasq` (not a hard `dnsmasq-full` dependency); package staging tests require the new enabled init service in both builders. The live QEMU 24.10.8 test must install the real IPK on the untouched stock image, run the bootstrap, prove `dnsmasq-full` is installed and the conflicting base package is removed, and then verify the package/runtime. On 25.12.6, the same service must be safe and idempotent. |

---

## CI-009 — Current package revision has no matching Persian/English release notes — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Planned fix | Regression proof |
|---|---|---|---|---|---|---|
| CI-009 | Medium | `build/packages.inc.sh:13-14`; `build/release-notes.sh:5-24`; `.github/scripts/ci_control.sh:110-123, 140-180`; `test/test-ci-control.sh:22-36, 44-65` | On PR HEAD `f3449901c2e1a6c3e611362950a04cd7c73ae088`, the release job's `Test the CI control plane` reported `21 passed, 3 failed`: `notes validation`, `decide allowed`, and `decide overwrite`. The tree declares `VERSION=5.9.19`, `RELEASE=3`; release notes exist through `v5.9.19-r2.fa.md` and `v5.9.19-r2.en.md`, but neither the r3 pair nor shared `v5.9.19.fa.md/.en.md` exists. `build/release-notes.sh v5.9.19-r3` therefore has no valid pair. The two decision assertions fail for the same missing-notes blocker. | Package revision was advanced to r3 without writing its required Persian and English release notes. The CI control script correctly blocks publication, and the test correctly exposes the incomplete release metadata. | Add accurate `v5.9.19-r3.fa.md` and `v5.9.19-r3.en.md` covering the dnsmasq bootstrap and BusyBox/package-install fixes. Keep release validation and publication gate unchanged. | Run `sh build/release-notes.sh v5.9.19-r3`; then `sh test/test-ci-control.sh` must pass all cases, including real notes validation, allowed decision with all valid gates, and explicit overwrite when duplicate tag is allowed. |

## BUSYBOX-001 — New rc.common init metadata reported as unused by BusyBox ShellCheck — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Planned fix | Regression proof |
|---|---|---|---|---|---|---|
| BUSYBOX-001 | Low | `package/zirgozar/files/zirgozar-deps.init:11-12` | Security artifact `zirgozar-busybox-warnings` from run [50591152360](https://github.com/ysa-py/zirgozar/actions/runs/50591152360) reports exactly two new findings: SC2034 for `START=94` and `STOP=11`; 48 files checked, 2 new, 22 retained. | These are OpenWrt `/etc/rc.common` init metadata, consumed by the external rc.common launcher rather than referenced within the script body. The generic BusyBox ShellCheck pass cannot see that external consumer. | Mark the two metadata assignments as externally consumed in the narrowest justified way (without changing init order or weakening global warning policy); retain the warning gate and add a contract test for the S94/S11 values. | BusyBox warning scanner must report zero new findings; the init-order/package test must still verify S94 dependency bootstrap runs before S95 main service. |

## RUST-001 — AArch64 core-adapter test hides an executable spawn failure — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Planned fix | Regression proof |
|---|---|---|---|---|---|---|
| RUST-001 | Medium | `zgz-brain/src/core_adapter.rs:115-122, 448-456, 849-857, 1023-1035` | Optional Rust brain run [50591152380 / aarch64 job 156105177439](https://github.com/ysa-py/zirgozar/actions/runs/50591152380/job/156105177439) failed one test: `core_adapter::tests::every_adapter_validates_stages_and_activates_with_mock_executables`; 153 passed, 1 failed. Panic says `sing-box-lx: Unsupported("binary could not be started")`. The failing branch discards the original `Command::spawn` error, so errno/error kind is not present in the CI log. | Not yet proven. The test creates executable shell fixtures and starts them through `SystemRunner`; on aarch64, one launch returns an error. Possible resource/concurrency pressure or an executable/interpreter issue must be distinguished by preserving the actual spawn error before choosing a behavioural fix. | Preserve the bounded, sanitized OS error kind in the unsupported detail; add a regression for an executable file whose interpreter cannot be found, and inspect the next aarch64 run's exact error. If it is transient process pressure, serialize only the process-spawning test section or otherwise bound concurrent subprocesses without skipping adapter coverage. | Native AArch64 Rust suite must pass all existing tests; the new failure-path test must prove spawn errors remain classified Unsupported and retain a bounded diagnostic without exposing secrets or arbitrary command output. |

### CI-summary disposition — 2026-12-20

The failing `ci-summary` in run `50591152360` is a downstream consequence, not a fourth source defect: it correctly reports test failure, security failure, skipped live-smoke, and zero of 30 architecture builds run because `test` and `security` are mandatory prerequisites. Do not weaken or alter this gate.

---

## CI-010 — Unified-package migration test asserts a new file before upgrading the old package — 2026-12-20

| ID | Severity | File:line | Evidence | Root cause | Planned fix | Regression proof |
|---|---|---|---|---|---|---|
| CI-010 | Medium | `test/test-unified-packages.py:91-112`; package payload builders `build/packages.inc.sh:96-124`, `build/build-apk.sh:168-170`, `build/build-ipk.sh:124-127` | On HEAD `7570e8263e3a2f00d017861bbaaa5b763442d9d5`, run [50592584359](https://github.com/ysa-py/zirgozar/actions/runs/50592584359) fails at the same assertion in 10 architecture jobs, e.g. [arm_cortex-a7 job 156112671407](https://github.com/ysa-py/zirgozar/actions/runs/50592584359/job/156112671407). Exact traceback: line 106, `AssertionError: APK omits the automatic dependency bootstrap`. The test first installs `old_package('zirgozar', 'apk')`; that fixture intentionally contains only the legacy `/etc/config/zirgozar` conffile. It immediately asserts the new `etc/init.d/zirgozar-deps` exists, but does not install `main_apk` until line 109. The current package builders' shared `stage_zgz` already installs the bootstrap init script; the OpenWrt Makefile and standalone builder both include it, and the IPK archive assertion checks the path. | The test checks the post-upgrade package invariant while the temporary root is still in the pre-upgrade state. The same incorrect ordering fails every architecture before the migration test can reach the new package. | Keep the old fixture unchanged. Move the bootstrap-file assertion to immediately after `apk add --upgrade main_apk`; also assert that the installed file is executable. Retain the IPK archive payload assertion and add an APK installed-root assertion after the actual upgrade. Do not remove the check or modify shipped package contents merely to satisfy the fixture. | The unified migration test must prove: old fixture installs without the new init; main APK upgrade adds executable `/etc/init.d/zirgozar-deps` and preserves the user's config; IPK payload contains the same executable file; full 30-architecture matrix must pass this gate. |

---

## LOG-001 — A subscription's credential is written to the runtime log verbatim — 2026-12-23

| ID | Severity | File:line | Evidence | Root cause | Fix | Regression proof |
|---|---|---|---|---|---|---|
| LOG-001 | High | `package/zirgozar/files/zgz-nodes:269,298`; `zgz-common.sh:1644,1658,1666,2775,2794`; `zgz-cores:639`; `zgz-geo:131` | `zgz-profile monitor` / `zirgozar log` read `/tmp/log/zirgozar.log`, and `log_line` appends `$*` verbatim. `zgz-nodes` logged `subscription '<name': reading <url> [auto]` with the URL intact. A subscription URL carries its credential in the userinfo, the path or the query, so the log recorded a usable token for anyone who can read the log or a support bundle of it. Reproduced by running `zgz-nodes fetch` against a local HTTP server: the token `s3cr3t-token-value-9f8e` and the signature `anothersecret` both appeared in the rig log. | There was no URL-handling helper anywhere in the shipped scripts. Every log site interpolated the raw address it happened to have in scope. | Added `url_authority`, `url_safe` and `url_redact` to `zgz-common.sh` (next to `warn`) and used them at every site that logs an address. `url_safe` keeps `scheme://authority/path` and drops userinfo, query and fragment; `url_redact` additionally reduces the path to `/...` whenever anything was withheld, so a withheld path is never silently presented as the whole address. Both leave a plain non-URL string untouched. **Scope is secrets only.** The alleged `203.0.113.77 → 203.x.x.77` IP masking does not exist in this repository and was **not** added: it would be a behaviour change, and `test/test-profile-monitor.sh` asserts a real egress address in the log. | `test/test-log-redaction.sh` (new, **29 passed, 0 failed**): the helper matrix (9 URL shapes, run under `dash`), a live `zgz-nodes fetch` against a local token-bearing subscription that must leave no token in the log, and a source guard asserting that no `log`/`warn` call site in the four touched files still interpolates a raw address. Against the pre-fix sources the same suite reports **3 passed, 26 failed**, including the token appearing in the log line itself. Wired into `test/run.sh` and into `release.yml` with a 29-check floor. |

## ADM-001 — A route is reported eligible while the core does not hold it, and client DNS opens on that report — 2026-12-23

| ID | Severity | File:line | Evidence | Root cause | Fix | Regression proof |
|---|---|---|---|---|---|---|
| ADM-001 | High | `package/zirgozar/files/zgz-profile:668-710` (`route_leave`/`route_enter`), `:792-867` (`tick_route`), `dns_gate_follow` | `route_enter` had no failure path: a missing or empty `outbound.json` and a failed `api ado` both returned 0. `route_leave` always returned 0 even when the core refused `api rmo`. Callers therefore emitted `verified: … admitted …` unconditionally, `eligible` (registry column 5) followed `TRAFFIC_VERIFIED` alone, and `dns_gate_follow` opened the LAN resolver from `awk '$5 == 1'`. A worker whose probes pass but whose outbound the core never accepted was reported as carrying traffic, and client DNS was pointed at a core holding no route for it. | Admission was inferred from the probe rather than observed from the core, and the two refusals (no stored outbound; core says no) had no way to reach the caller. | `route_enter` returns 1 when the stored outbound is missing or the add is refused, and 0 — not 1 — when no core binary exists, because there is no balancer to ask. `route_leave` returns 1 when any tag it asked to remove is still listed. `tick_route` records `_adm` only from a successful `route_enter`, gates quarantine recovery on it (`RECOVERING`, not recovered, when probes pass but the core refuses), reports both refusals as events, and computes `eligible` as `TRAFFIC_VERIFIED && _adm = 1`. `dns_gate_follow` additionally requires `[ -x "$(xray_bin)" ]`, with distinct reasons (`no verified route is admitted` / `no core is installed to hold an admitted route`); the deliberate "fast failure is switched off" branch is untouched. **No call site's behaviour changes when there is no core**, which is what `test/test-profile-monitor.sh` (no core, `eligible == 1`) depends on. | `test/test-profile-admission.sh` (new, **39 passed, 0 failed**): a stand-in core honouring `api lso\|ado\|rmo` over a tag file with an `accept`/`reject` mode, stand-in SOCKS workers probed by real `curl`, a stand-in resolver, and a hand-written `port-manifest`. It asserts the no-core case, accept, reject, re-accept, a refused removal, a missing `outbound.json`, a two-tag route entering and leaving as one, and the gate's state and reason in each case. Against the pre-fix `zgz-profile` the same suite reports **22 passed, 12 failed**. Wired into `test/run.sh` and into `release.yml` with a 39-check floor. |

## BLOCK-001 — The blocking outbound does not block on the core that parses it — 2026-12-23

| ID | Severity | File:line | Evidence | Root cause | Fix | Regression proof |
|---|---|---|---|---|---|---|
| BLOCK-001 | **P0 — fail-open** | `package/zirgozar/files/zgz-mkconfig` (block outbound), `zgz-common.sh` `xray_block_outbound`/`find_xray` | The generated `block` outbound was `{ "protocol": "freedom", "settings": { "firewall": [ { "action": "block" } ] } }`. Measured with **real traffic** — a local TCP server, a SOCKS5 client, and a connection counter on the server itself — against three cores built from their own tags: official **v26.11.9** (`676eaf6`), official **v26.12.22** (`cb0b20e`) and Xray-patterniha **v26.11.20** (`6027c91`). On v26.12.22 the blocked destination fails and the server accepts **0** connections. On v26.11.9 **and** on patterniha the same config returns `HTTP/1.1 200 OK` and the blocked server accepts the connection — the block outbound was a plain freedom dial. `xray run -test` printed `Configuration OK.` on all three, so no configuration check could see it. `infra/conf/freedom.go` declares `firewall` only in 26.12.22; 26.11.9 and patterniha declare `finalRules` only, and Xray ignores unknown JSON keys without a word. | Configuration acceptance was being treated as proof of enforcement. There was one schema for every core, and nothing anywhere asked whether the core in front of it could carry the rule it was given. | The schema is now chosen per core by `xray_block_outbound()`, which reads the binary's own struct tags: a core declaring `json:"firewall"` gets freedom + a blocking rule (the replacement Xray itself names), every older core gets `blackhole`, which blocks on all of them without a notice. Unprobeable → `blackhole`, so an unknown core can degrade to a deprecation notice, never to unrestricted traffic. `find_xray` now **refuses** a candidate that is identifiable as an older Xray when the configuration carries `firewall`, so a config generated elsewhere cannot be run unenforced. | `test/test-block-enforcement.sh` (new, **77 passed, 0 failed on each of the three cores**): takes the block outbound straight out of `zgz-mkconfig` and drives real sockets — positive control, negative control, server-side zero egress, a control that runs plain freedom and **requires it to reach** (so the harness can tell a pass-through from a block), dispatcher selection, a destination with no rule, a dangling outbound tag, a balancer with no usable member, a failed primary, a DNS query on the gated path, UDP positive/negative, IPv6 positive/negative, and a restart. Wired into `test/run.sh` and `release.yml` with a 70-check floor. |

Two consequences of the same measurement are worth recording separately, because they bound what the fix can claim:

* **No single schema is safe and quiet on all three cores.** `blackhole` and `finalRules` block everywhere but make 26.12.22 print a deprecation notice (which `test-profile-routes.sh` and `test-profile-weighted.sh` treat as a failure); `firewall` is silent everywhere but blocks only on 26.12.22. Version-aware selection is therefore required, not merely nicer.
* **A balancer with no `fallbackTag` is a fail-open in Xray itself.** A balancer whose selector matches nothing was measured to answer from the default outbound — `reached=True, server_saw=1` — while the same balancer with `fallbackTag: "block"` blocks and the same with `fallbackTag: "direct"` reaches. `zgz-mkconfig` already writes `fallbackTag` on every balancer it generates; the new suite asserts that statically and then proves at runtime that the fallback is what decides the outcome.

## Dispositions of the other audit items — 2026-12-23

| Item | Disposition | Basis |
|---|---|---|
| D1 — full log redaction | **Reproduced and fixed as LOG-001.** The defect is subscription-credential leakage, not IP masking. | `test/test-log-redaction.sh` fails 26/29 against the pre-fix sources. |
| D2 — circuit-breaker backoff accounting | **Not a defect as stated.** `tick_route`'s `_back=$((10 * (1 << _e)))` yields 10/20/40/80/160/320 s with `_rmax = 5` and a 1800 s re-arm; the claimed "20→40→80→160→320→600" sequence does not exist. `route_classify` returns `TRAFFIC_VERIFIED` on the first passing probe by design; quarantine recovery, which is rate-bounded, is what requires `_oks >= _okmax`. Design note, no change made. | Source read of `zgz-profile` restart/backoff block and `zgz-common.sh:3031`. |
| D3 — structural JSON parsing | **Alleged functions do not exist.** `xray_at_least`, `socks_state`, `probe_code`, `breaker_wait`, `sibling_serves`, `flight_recorder`, `cmd_doctor` are all absent. The real line-oriented sites are `route_tags()` and `xray_has()`, whose `"tag": "…"` format is asserted by `test/test-profile-routes.sh:57` and is a repository CI contract. No change made. | Repository-wide search; format asserted by an existing test. |
| D4 — real Aether `--upstream` semantics | **Rejected.** `zgz-parse` `aether_args()`/`from_aether_command()` rejects duplicate flags outright (`if (key in opts) return`), `substr(opts["--upstream"], 20)` correctly strips the `socks5://127.0.0.1:` prefix, and `[\r\n]` and `` [;$`|&<>] `` are refused. No change made. | Source read of `zgz-parse:2768-2831`. |
| D5 — duplicate `BUG_LEDGER.md` IDs | **False.** 55 `GT-###` rows, no duplicate first column (the only repeated `| ID |` is the markdown header of each table). No change made to the ledger's IDs. | `docs/BUG_LEDGER.md` first-column scan. |
| AETH-001 — Profile B / Psiphon reverse + Tor chain produces no usable sites | **Still OPEN, now explicitly BLOCKED.** Profiles A and B were dumped and are symmetric (same four listeners, same upstream, only the mode flags and which listener the route dials are exchanged); the worker path, the route-port agreement and listener uniqueness are now asserted for *both* profiles. No port-mapping change was made — `AUDIT.md` already forbids guessing one. Reproduction needs the real Aether 2.4.0 binary, whose release assets cannot be downloaded here. See `docs/psiphon-tor-topology.md`. | `test/test-profiles.sh` (105/0) plus argv dumps for both profiles, and since 2026-12-24 `test/test-aether-topology.sh` (27/0) carrying both orders end to end over real sockets against a stand-in Aether (four independent probes per order, resolution only at the exit, fault and teardown checks) - our layer's contract is now regression-guarded in both directions; the real-binary data path is still unproven. Aether binary unavailable. |
