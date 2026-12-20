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

## Live source audit addendum — 2026-12-20

Audit base: PR #23 exact HEAD `6e284f8fc259f5707f620514d5bc2e083f994206`.  
Audit branch: `feat/zirgozar-pr23-production-audit-20261220`, created directly from that SHA.  
This addendum records source/CI evidence inspected during this session. It does not silently re-certify the historical router measurements written above: I did not have access to the named physical router, raw packet captures, or its original test bundle in this session. Those earlier claims remain historical assertions, not evidence for the current HEAD.

### Findings

| ID | Severity | File:line | Evidence observed at audit base | Root cause | Planned correction | Regression proof |
|---|---|---|---|---|---|---|
| CI-001 | HIGH | `.github/workflows/release.yml:45,1026-1033`; `test/openwrt-system-qemu.sh:20-22,50-53,92-96` | System-QEMU version is fixed to 25.12.6; guest asserts only that version and installs only the APK. No 24.10 system image or opkg install path is invoked. | The acceptance script and workflow encode one release/package manager instead of taking a version and package-format contract. | Parameterize the existing script; add a pinned OpenWrt 24.10.8 x86_64 image and install the matching IPK with opkg. Keep the existing 25.12.6 APK path. Do not add a parallel workflow. | Both guest runs must produce `RESULT: PASS`; QEMU artifacts named `openwrt-test-25.12.6` and `openwrt-test-24.10.8`; the latter must contain a PASS line for real `opkg install`. |
| CI-002 | MEDIUM | `.github/workflows/release.yml:116,790` | Both setup-go steps use `go-version: stable`. | A moving alias means the toolchain changes without a repository diff and can invalidate reproducibility. | Pin both to the current upstream patch release `1.27.5` (released 2026-12-08) and keep the module minimum at Go 1.22 unless source requires otherwise. | Workflow log reports exactly Go 1.27.5; Go vet/race/unit gates pass on that exact workflow run. |
| CI-003 | HIGH | `build/build-core.sh:79,112-114` | Xray and sing-box archives are downloaded over HTTPS and unpacked, but the downloaded archive bytes are not checked against committed SHA-256 values before extraction. | Version-pinned URLs do not authenticate the bytes downloaded from a release host/CDN. | Pin trusted upstream asset digests (or signed upstream checksum manifests with pinned signing identity) and verify before extraction; do not invent hashes. | A valid archive passes; a one-byte-corrupted archive fails before extraction; checksum fixtures are independent test data. |
| CI-004 | HIGH | `.github/workflows/release.yml:299-301` | Geo data URL uses the mutable `FDeghy/Iran-v2ray-rules/release` branch and writes both files without digest verification. | A branch ref can change after the workflow definition was reviewed; content identity is not bound to the build. | Pin a release/tag or immutable commit and committed digest for each data file; reject mismatch before tests/package assembly. | Moving content cannot be consumed; exact pinned blobs pass; tampered data fails. |
| CI-005 | MEDIUM | `.github/workflows/release.yml:831-855` | Every architecture build job downloads and extracts an OpenWrt SDK solely to obtain `staging_dir/host/bin/apk`. | The host APK utility is job-local rather than a single shared build output, multiplying large SDK downloads across the architecture matrix. | Build/extract the host tool once in a dedicated prerequisite job, upload a small verified artifact, and consume that artifact in matrix jobs. Preserve the same APK version and package results. | CI verifies the tool version/hash once, matrix jobs download the same artifact digest, and package verification remains unchanged. |
| CI-006 | HIGH | `test/openwrt-system-qemu.sh:46-50,92-96,149-150`; `.github/workflows/release.yml:1026-1033` | QEMU test writes human-readable serial/guest logs and an acceptance marker, but does not produce the required `summary.txt` contract or upload an `openwrt-test-<version>` artifact. The exact-head run's artifact list contains package/warning artifacts, not either QEMU evidence artifact. | The guest test result is not persisted as a machine-readable artifact tied to the exact run/version. | Emit deterministic PASS/WARN/FAIL lines ending in `RESULT: PASS|FAIL`; preserve serial/guest logs; upload one version-named artifact from the existing package job. | Download each artifact from the exact run and verify the literal summary, ending line, source SHA and version. |
| CI-007 | HIGH | `test/openwrt-system-qemu.sh:92-96` | The APK guest path has only `apk add --allow-untrusted`; there is no trusted-key installation path without that flag. | The test checks baseline installation but does not test the trusted-signature acceptance path. | Retain the current baseline install scenario and add a fresh-state test with the matching public key installed and package installation performed without `--allow-untrusted`. | Guest summary contains a distinct PASS line for signed APK installation without the bypass option. |
| CI-008 | HIGH | `.github/scripts/ci_audit.py:1-132` | The audit script validates workflow jobs/steps/skips but has no scan of non-test source paths or produced binaries for mock/stub/fake flags, `todo!`, `unimplemented!`, or hardcoded success paths. | There is no repository-wide static gate for unfinished production code; unit-test fakes are not distinguished from shipped paths by a dedicated scanner. | Add a deterministic source/binary scan with explicit test-only exclusions and documented allowlisted false-positive handling; do not weaken existing test gates. | Inject each prohibited pattern in a temporary non-test fixture and binary fixture and assert the gate fails; confirm test-only fixtures are excluded. |
| AETH-001 | HIGH | `test/test-aether.sh:18-30,120-130`; `package/zirgozar/files/zgz-aether:300-334,389-397` | The order-pair test invokes a locally created Aether stand-in that only records argv, then asserts listener strings. Both `chain:reverse` and `reverse:chain` are represented in that test; neither sends traffic through the actual Aether v2.4.0 binary, Tor/Psiphon processes, Xray routing, or external egress. | The regression harness verifies command construction and port layout, not the reported connectivity symptom. | Add a separate integration test using the real pinned Aether binary and controlled Tor/Psiphon test endpoints where lawful and available; assert carrier readiness, final egress and DNS route. Until then, do not claim the reported reverse+chain bug is fixed or reproduced. | Exact pair-specific traffic probes and independent egress/DNS observations; CI-only argument tests remain explicitly unit/simulated. |
| AETH-002 | MEDIUM | `package/zirgozar/files/zgz-aether:24-25,24`; `package/zirgozar/files/zgz-aether:26-27` | When `jsonfilter` exists, `get()` suppresses every non-zero result with `|| true`; malformed input and a valid-but-absent key become indistinguishable to the caller. | The parser exit status is discarded rather than separating JSON parse failure from missing optional field. | Validate the bridge JSON once before field reads; treat a missing optional field as empty only after the document is known valid; surface parse errors. | Valid document with absent optional key returns empty; malformed/truncated JSON is rejected before Aether starts. |
| AETH-003 | MEDIUM | `package/zirgozar/files/zgz-aether:34-40` | Session-key construction appends the selected exit node ID, then ignores `chain_outbound` failure with `|| true`. | A failure to resolve the selected exit-node record does not invalidate construction of the session fingerprint. | Fail session-key construction when a configured exit-node cannot be resolved; ensure health checks never accept a session based on an incomplete key. | Change the selected exit node's record while retaining the ID; assert the old process/session is not considered active. |
| GT-001 | BLOCKER | `tools/gtcrypto`; `docs/PRODUCTION-ACCEPTANCE.md`; `docs/RELEASE-EVIDENCE.md` | Existing Go code implements crypto/API/control-plane helpers and path selection. The acceptance docs explicitly state that no permitted router-side traffic client, authenticated transport, forwarding data plane or traffic egress test exists. | No permitted external execution provider/endpoint and no complete router runtime contract are present. GitHub Actions must not be repurposed as an unrestricted persistent user-traffic relay. | Keep the missing data plane explicitly NOT DONE until a separately authorized provider permits this traffic and supplies endpoint/session contracts. Do not restore the removed persistent GitHub-hosted tunnel or use account rotation to evade provider limits. | A real provider-backed QEMU integration, replay/expiry/renewal tests, TCP forwarding, DNS routing, independent egress and leak tests; absent the provider, classify NOT RUN. |
| HW-001 | BLOCKER | `hardware-test.sh` (not present at audit base); project acceptance docs | There is no owner-supplied hashed acceptance report from Google WiFi AC-1304/IPQ4019. x86_64 QEMU and cross-compilation are not that device. | Physical device and owner-authorized network access are not attached to this session. | Add a safe, read-only hardware acceptance script and document owner execution; do not label it passed before the hashed result exists. | Hardware report hash, model/target identity, install/upgrade, RAM/CPU/flash, reboot, WAN loss/recovery, traffic and leak results. Until then HARDWARE-PENDING. |

### Current-head CI snapshot (not a release acceptance)

At exact source HEAD `6e284f8fc259f5707f620514d5bc2e083f994206`, GitHub returned seven PR workflow runs as completed/success:

- Build and release packages: [50537650343](https://github.com/ysa-py/zirgozar/actions/runs/50537650343)
- GitHub Tunnel runner tests: [50537650357](https://github.com/ysa-py/zirgozar/actions/runs/50537650357)
- Go helper gates: [50537650280](https://github.com/ysa-py/zirgozar/actions/runs/50537650280)
- Parser fuzzing: [50537650286](https://github.com/ysa-py/zirgozar/actions/runs/50537650286)
- Optional Rust brain gates: [50537650267](https://github.com/ysa-py/zirgozar/actions/runs/50537650267)
- CodeQL: [50537650271](https://github.com/ysa-py/zirgozar/actions/runs/50537650271)
- Test coverage: [50537650274](https://github.com/ysa-py/zirgozar/actions/runs/50537650274)

The package run has successful test/security/live-smoke and architecture-build jobs and publishes package artifacts. The artifact listing for this run does not contain `openwrt-test-25.12.6`, `openwrt-test-24.10.8`, or a `summary.txt`. A successful workflow conclusion is therefore not evidence that the required two-version QEMU acceptance contract was met. The x86_64 QEMU step on the preceding exact source snapshot `65ae338f821754dd7f24826b2c0873ac71dee8c9` had a recorded PASS in run [50531336778](https://github.com/ysa-py/zirgozar/actions/runs/50531336778); that evidence is historical and is not relabeled as a test of this HEAD.

### Scope and honesty

- This is a source/CI audit, not a physical router audit.
- No real GitHub App consent, repository provisioning, remote revoke, or owner secret was exercised.
- No traffic data plane, real egress, replay, renewal, IPv4/IPv6 leak, or Iranian DPI test was performed.
- No physical Gale/IPQ4019 test was performed.
- The reported Psiphon-reverse + Tor-chain symptom is **NOT REPRODUCED** in this environment; the exact product root cause remains **UNCONFIRMED**.
