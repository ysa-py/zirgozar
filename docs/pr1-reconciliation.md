# PR #1 reconciliation: what the evidence says

Written from the repository, the GitHub API and test runs on 2026-12-10. Where a
statement is a measurement it says what was measured and where.

## Discrepancies

| # | Claim | Evidence | Verdict |
|---|---|---|---|
| 1 | "No ARM package was built" (old `docs/profiles.md`) | Run 48522896138 (head `9468f8f`) is `success` and publishes artifacts `zirgozar-arm_cortex-a7_neon-vfpv4` and 28 other architectures (GitHub artifacts API). | The documentation was **wrong**; corrected. The artifact is a build, not a hardware validation. |
| 2 | Target is OpenWrt 25.12.6; CI used 25.12.5 | `env.OPENWRT_RELEASE: '25.12.5'` in the workflow; `downloads.openwrt.org/releases/25.12.6/targets/ipq40xx/generic/` exists (HTTP 200). | **Fixed**: workflow now uses `25.12.6`. The SDK is only used for the host `apk` tool; packages are assembled by `build/build-apk.sh` / `build-ipk.sh`, they are not compiled by the SDK. |
| 3 | Zirgozar 5.8.12-r2 in the package vs 5.9.18-r2 in the target spec | Source: `build/packages.inc.sh` `VERSION=5.8.12 RELEASE=2`, both Makefiles, `ui.js`, asserted equal by `test/test-package.sh`. `dreamboxone/zirgozar` (upstream, not this fork) has a *latest release* `v5.9.18-r2`. `ysa-py/zirgozar` has no releases. | The branch is based on an older upstream snapshot (5.8.12-r2). **5.9.18-r2 is upstream's newer release, not this branch.** The version was **not** changed to match; reaching 5.9.18 means rebasing onto upstream, which was not requested or authorised. |
| 4 | "103 profile tests, 14 route tests" but absent from CI logs | `grep profile .github/workflows/release.yml` had no match before this change: the workflow never ran `test/test-profiles.sh` or `test/test-profile-routes.sh`. Run locally with real Xray 26.11.9: 103 passed / 0 failed, 14 passed / 0 failed. | The numbers are real, the CI claim was not. **Fixed**: a CI step runs them (plus the new suites) and fails unless each prints `N passed, 0 failed` with N at least the expected count and no `skip`. |
| 5 | Documented existing failures vs a green CI | In this sandbox the baseline commit (`9468f8f`) fails 15 suites identically with and without this work (see below). CI is green because its runner installs what they need (`ucode` built from source, `sing-box`, `nftables`, `dnsmasq`, the Aether sources, root). | Environment-dependent, not product defects; CI is the authority for them. |

## Local test results (sandbox, x86-64, uid 1001, Xray 26.11.9, no root)

Baseline `9468f8f` vs this branch, every `test/test-*.{sh,js,py}` except the four
that need live internet services:

* Identical failures on both (environment: no `ucode`, no `sing-box`, no root/nft,
  Aether sources not supplied, scripts that take required arguments):
  `test-aether.sh`, `test-backup.sh`, `test-dns.sh`, `test-aether.js`,
  `test-aether-scan.js`, `test-aether-v240.js`, `test-config-modes.js`,
  `test-delta.py`, `test-dns-firewall.py`, `test-ikev2-ca.py`,
  `test-ipv6-transport.py`, `test-lx-config.py`, `test-unified-packages.py`.
  Classification: **environment-dependent**; not run here, not claimed passing.
* Skipped inside otherwise passing suites (`skip` lines): `test-config.sh` (3),
  `test-dns.sh` (2), `test-encrypted-dns.sh`, `test-probe.sh`, `test-rules.sh`.
* Not run at all (live internet needed): `test-ech-live.py`,
  `test-encrypted-dns-live.py`, `test-dns-live.py`, `test-lx-releases.py`,
  `test-openvpn-live.sh`.
* **Introduced by this change and fixed before commit:** `test-package.sh` failed
  on the first run (`profiles.js` was not in the Makefile / `packages.inc.sh`
  file lists, so the new page would have been left out of the package, and the
  Persian dictionary lacked its strings). Both fixed; now 264 passed, 0 failed.
* One real defect found by the new validation and fixed in the same change: a
  first draft of the listener-range check refused the *default* range because it
  contains the API port; the allocator already steps over reserved ports, so
  the check now counts free ports instead.

New suites (all pass locally): `test-profile-settings.sh` 51, `test-profile-dns.sh`
10, `test-update-reach.sh` 20, `test-profiles-ui.js` (29 controls).

## Acceptance checklist

Statuses: PASS verified, PARTIAL implemented but incompletely verified, FAIL,
NOT IMPLEMENTED, BLOCKED (needs hardware / external access).

See the final section, updated after the CI run on the pushed commit.

## CI failure on head `14daaab` - root cause and repair

Both `test (pull_request)` and `test (push)` failed in the step
"Test profiles, routes, settings, DNS and update reachability" with
`rm: cannot remove '/tmp/zgz-rig/lib/...': Permission denied`,
`cp: cannot create regular file ...` and
`test/test-profiles.sh: 28: cannot create /tmp/zgz-rig/uci.conf: Permission denied`.

* **Cause (introduced by this PR's CI step, reproducible):** earlier steps run
  `sudo -E ... sh test/test-package.sh` and `... test-probe.sh` with the
  default rig directory `/tmp/zgz-rig`, leaving a root-owned tree. The new
  profile step runs as the unprivileged runner user against the same default
  path, so `rig_setup` could neither delete nor recreate it.
* **Repair:** `test/rig.sh` now defaults to a per-user directory
  (`zgz-rig-<uid>`), and if a stale tree it cannot write is found it takes a
  fresh `mktemp -d` directory and aborts loudly (exit 2) rather than limping on.
  The workflow gives every profile suite its own `RIG_ROOT` under
  `$RUNNER_TEMP`.
* **Verified locally** with real Xray 26.11.9: `test-profiles` 103/0,
  `test-profile-routes` 14/0, `test-profile-settings` 51/0,
  `test-profile-dns` 10/0, `test-update-reach` 20/0, `test-profiles-ui.js`,
  `test-i18n.js` and `test-unified-update.py` pass; the suite also passes with
  an unwritable stale `/tmp/zgz-rig-<uid>` present. Not run locally: ARM build,
  OpenWrt packaging, on-router and live-network tests (no hardware or SDK here).

## Round 3 (head after `8b455f6`): defects fixed, version reconciliation, what stays open

### `printf: printf: I/O error` - reproduced, root cause, repair

* CI log of run 48562996864 shows `zgz-profile: 84/85: printf: printf: I/O
  error` 15 times, not two (lines 84-85 are the two `printf` rows of the
  `dual-reverse` plan).
* **Root cause:** `port_of()` read `plan()` with `awk '... { print $2; exit }'`,
  and `route_tag_known()` used `grep -q` on `route_defs()`. A consumer that
  leaves early closes the pipe; the producer's next `printf` gets EPIPE. With
  SIGPIPE at its default the producer is killed silently (and truncated); with
  SIGPIPE ignored - a CI runner, procd/rpcd - dash prints the error. **busybox
  awk (the one OpenWrt ships) exits at `exit` at once; mawk drains its input
  first**, which is why it did not show on every machine.
* **Reproduced** with `trap '' PIPE` and busybox awk in front of the path: 9
  errors in 3 runs of `zgz-profile routes` (a mawk-only run printed none).
* **Repair:** every consumer reads to the end (`!d { ...; d = 1 }`,
  `grep ... >/dev/null`), including the `xray api` and DNS-over-HTTPS probes.
  No message is filtered. `test/test-profile-pipes.sh` (76 checks) runs the real
  script under SIGPIPE-ignored + busybox awk for every profile combination, pin
  and primary, requires empty stderr as well as the exit code, and checks that
  an unknown pin is still refused with exactly one line. Against the old script
  it fails 8 checks; now 0. CI also fails if any suite output contains
  `I/O error`.

### Update path

See "Update failures are now told apart by HTTP status" in `docs/profiles.md`.
The real-curl suite found one more defect while being written (a 200 response
with a cut-short body was labelled "the server refused the request"); fixed.
`test-package.sh` caught that the new `update_allow_downgrade` option had no
shipped default; added.

### IPv4 / IPv6

`dns-verify` reports the two families separately (see `docs/profiles.md`);
`test-profile-settings.sh` 59 checks (8 new).

### Version reconciliation: 5.8.12-r2 (this branch) vs 5.9.18-r2 - BLOCKED

Evidence (fetched from `dreamboxone/zirgozar`, the upstream):

* `ysa-py/zirgozar` is a fork; its `master` and `upstream/master` are both
  **5.8.12-r2**. Upstream's `master` was never advanced; the later versions live
  on **tags** only: `v5.9.18-r2` (commit `95d3302`, `PKG_VERSION 5.9.18`,
  `PKG_RELEASE 2`) and a newer `v5.9.19-r1` (`966c3e8`) published later the same
  day-range. So the target `5.9.18-r2` is real, but it is not the newest.
* `v5.9.18-r2` is 95 commits and 275 files (+15915/-1967) away from the merge
  base `c959367`.
* A trial `git merge v5.9.18-r2` (aborted, nothing committed, nothing pushed)
  conflicts in 15 files / 19 hunks, among them the files this PR changes most:
  `zgz-aether` (1), `zgz-common.sh` (1), `zgz-cores` (1), `zgz-mkconfig` (2),
  `Makefile`, `build/packages.inc.sh` (2), the menu and ACL JSON, the three
  language catalogues, `test/run.sh`, `release.yml`.
* **Decision:** not merged. The conflicts are in the code that generates the
  routing configuration and starts Aether; resolving them correctly needs
  upstream's own suites (15 of which cannot run in the available sandbox -
  no `ucode`, `sing-box`, root/nft) and a real device, so a merge here would be
  unverified. A version string was not changed. A device already on 5.9.18-r2
  is protected from this branch's older packages by the new downgrade refusal
  in `install_self` (and the OpenWrt package managers refuse a lower version).
* Recommended path: merge `v5.9.19-r1` (or `v5.9.18-r2`) into a separate
  branch, resolve the 19 hunks keeping both sides, run the full CI plus
  `test-profile*.sh`, then fast-forward this PR.

### Status of the original requirements after this round

| # | Requirement | Status |
|---|---|---|
| 3 | Version reconciliation | BLOCKED (analysis and trial merge only; see above) |
| 4 | printf I/O error | PASS (reproduced, fixed, regression test, CI guard) |
| 5 | Update repair | PASS for the bounded-retry/status/proxy/downgrade logic (real curl, local server); NOT verified against github.com failures live |
| 6 | DNS fast SERVFAIL | NOT IMPLEMENTED (fail-closed already; delay remains) |
| 7 | IPv4/IPv6 reporting | PARTIAL (DNS resolution per family PASS; IPv6 firewall / forwarding untested) |
| 8 | Independent carrier/Aether/WARP diagnostics | NOT IMPLEMENTED beyond the existing route monitor |
| 9 | Exact weighted balancing, client affinity | NOT IMPLEMENTED (documented limits unchanged) |
| 10 | LuCI on a real rpcd | PARTIAL (Node stand-in, 29 controls; no router) |
| 11 | Hardware / resource validation | BLOCKED (no device) |
| 12 | Real Tor / Psiphon / Aether end-to-end | BLOCKED (no device, no credentials/network authorisation) |
| 13 | Regression tests | PASS for the new defects; environment-dependent suites still not run here |
| 14 | CI / artifacts / docs | see the CI result recorded in the PR after the push |


## Round 4 (this commit): fast DNS refusal, test wiring, status

Re-inspected first: the branch was five commits past `37997d5`; run 48574308372 /
48574325584 (head `08e5618`) were green, so the earlier rounds' work was kept.

### DNS: no verified route => prompt refusal - FIXED, measured

See "DNS when no route is verified" in `docs/profiles.md`. Reproduced with real
Xray 26.11.9: a lookup through the resolver front end got **no reply in 12 s**
(dnsmasq) and none in 20 s (Xray's own port). Root cause: Xray's `dns` outbound
answers only rcode errors, a blackholed upstream is a plain error, so nothing is
sent back. Repair: `servers-file` + monitor-driven gate (`zgz-profile dns-gate`),
REFUSED in 0.00 s measured over UDP/TCP and A/AAAA. New suite
`test/test-profile-dnsgate.sh` (32 checks, real Xray + real dnsmasq + the real
`zgz-profile` and `zgz-dns-local`); `test/test-dns.sh` updated for the servers-file
layout (its three UID failures are environmental, identical before and after).

One more defect found while writing it: a shell runs a trap only after the
foreground command ends, so a monitor stopped by procd mid-`sleep` would have
ended (SIGKILL) with the gate closed. The monitor now sleeps in the background
and waits; the suite checks that SIGTERM ends it in under 3 s with the gate open.

### Status of the original requirements after this round

| # | Requirement | Status |
|---|---|---|
| 3 | Version reconciliation to 5.9.18-r2 | BLOCKED (unchanged: 19 conflicting hunks in 15 files, no way to run upstream's 15 environment-dependent suites here; no downgrade over a newer install - see above) |
| 4 | printf I/O error | PASS (unchanged) |
| 5 | Update repair | PASS against a local HTTP server and real curl; NOT verified against github.com failures live |
| 6 | DNS fast failure | PASS for DNS mode `dnsmasq` (REFUSED 0.00 s, measured, real dnsmasq/Xray); other DNS modes have no front end: unavailable, reported as such |
| 7 | IPv4/IPv6 | PARTIAL: DNS reported per family (PASS); closed gate refuses A and AAAA alike (PASS); IPv6 firewall and forwarding not exercised (no nft/root here) |
| 8 | Carrier / Aether / WARP independent diagnostics, dependency-aware recovery | NOT IMPLEMENTED beyond the existing monitor (listener ownership, complete-route probe, bounded restart). Not attempted blind: it cannot be validated without real Tor/Psiphon workers |
| 9 | Exact weighted balancing, client affinity | NOT IMPLEMENTED (unchanged; `weighted` is leastLoad cost bias, documented as an approximation) |
| 10 | LuCI on a real rpcd | PARTIAL (Node stand-in; now 30 controls - `route_dns_failfast` added with 4 languages) |
| 11 | Hardware / resource validation | BLOCKED (no device) |
| 12 | Real Tor / Psiphon / Aether end-to-end | BLOCKED (no device, no network authorisation); stand-in SOCKS routes are not reported as real |
| 13 | Regression tests | PASS for the defects above; environment-dependent suites still not run here |
| 14 | CI / artifacts / docs | see the CI result recorded in the PR for the pushed commit |


## Round 4: version reconciled on `integration/v5.9.18-r2`, IPv6 and health added

### Version decision (evidence, not a relabel)

* `integration/v5.9.18-r2` was created by merging upstream `v5.9.18-r2`
  (`ab0131b`) into this branch, fixing the one real incompatibility
  (`d93baa7`: Xray 26.11.9 deprecates `freedom.domainStrategy`, kept in
  `sockopt`), and building on that. `PKG_VERSION 5.9.18`, `PKG_RELEASE 2`.
* The conflict hunks of the earlier trial merge were resolved keeping both
  sides; the first integration push failed CI and was repaired (`d93baa7`); the
  runs on `d93baa7` and on `918651d` are green (those runners have `ucode`,
  `sing-box`, nftables, root: the environment-dependent suites run there).
* Upstream has a newer tag, `v5.9.19-r1`, which is **not** merged. 5.9.18-r2 is
  what was requested.
* Downgrade protection is unchanged and still tested (`test-update-http.sh`).

### Defect fixed: IPv6 went around the profile routes

Root cause, reproduction and measurement: `docs/profiles.md`, "IPv6 while a
profile runs". New suite `test/test-profile-ipv6.sh` (24 checks; real nft, veth
namespaces, real IPv6 TCP and UDP; fails 5 of them without the fix).

### Added: `zgz-profile health`

See `docs/profiles.md`. New suite `test/test-profile-health.sh` (29 checks), also
run with busybox awk and SIGPIPE ignored (no `I/O error`).

### Measured, not assumed: affinity

Xray 26.11.9 has no hashing or sticky balancer strategy (`hash`, `sticky`,
`consistentHash` are rejected by `xray run -test`). Affinity is therefore not
implemented; no control was added.

### Local results, this sandbox (x86-64, Xray 26.11.9, dnsmasq 2.90, nft, no real VPN services)

| Suite | Result |
|---|---|
| test-profiles | 103 passed, 0 failed |
| test-profile-routes | 14 / 0 |
| test-profile-settings | 59 / 0 |
| test-profile-dns | 10 / 0 |
| test-profile-dnsgate | 32 / 0 |
| test-profile-weighted | 13 / 0 |
| test-profile-nodes | 8 / 0 |
| test-profile-pipes | 76 / 0 |
| test-profile-ipv6 (new, needs root) | 24 / 0 |
| test-profile-health (new) | 29 / 0 |
| test-update-reach | 20 / 0 |
| test-update-http | 69 / 0 |
| test-package | 314 / 0 |
| test-profiles-ui.js (30 controls), test-i18n.js, test-unified-update.py | pass |

Not run / environmental: `test-rules.sh` as root here: 85 passed, 15 failed, all
because this kernel lacks the `nft_tproxy` module (`Could not process rule`),
identical without these changes; CI loads them. `ucode`, `sing-box`-dependent
suites run only in CI.

### Requirement status after this round

| # | Requirement | Status |
|---|---|---|
| Version 5.9.18-r2 | merged and built on the integration branch, CI green; PR branch fast-forwarded to it | PASS (CI); device version check BLOCKED (no device) |
| DNS reliability | REFUSED (not SERVFAIL) in `dnsmasq` mode, measured; other modes unavailable | PARTIAL |
| IPv4/IPv6 | IPv6 direct leak fixed and measured with real nft/IPv6 traffic; IPv6 *through* a real route not tested | PARTIAL |
| Independent health | implemented, tested with stand-ins; real Tor/Psiphon/Aether not exercised; WARP unobservable | PARTIAL |
| Weighted routing | random balancer over weight copies, measured 77.0% for 3:1 | PASS (statistical, per connection) |
| Client affinity | not supported by Xray 26.11.9 (measured) | NOT IMPLEMENTED (documented limit) |
| Real LuCI/rpcd runtime | Node stand-in only | PARTIAL |
| Hardware and resources | no device | BLOCKED |
| Real end-to-end VPN | no device, credentials or authorisation; success rate **unknown** (0 real attempts) | BLOCKED |

## Round 5: verification of head `3d74e21` (evidence, no new feature claims)

This round re-inspected the remote state and re-ran the suites; no source defect
was reproduced, so no source change was made. Only this section was added.

### State of the remote (read from the GitHub API, not from memory)

- `feature/unified-three-profile-orchestration` and `integration/v5.9.18-r2`
  both point at `3d74e21`. PR #1 and PR #2 are open, `mergeable: true`
  (`mergeable_state: unstable` only while non-required checks were running).
  Neither was merged by this work.
- Package version in both Makefiles: `5.9.18-r2` (the earlier `5.8.12-r2` statements
  in rounds 1-3 are historical; round 4 reconciled the version by a real upstream merge).
- CI for `3d74e21`: push run 48599195087 and pull_request run 48599216041, both
  `success`; job `test` success; all 29 `build (<arch>)` jobs success, including
  `arm_cortex-a7_neon-vfpv4`. Skipped steps (not passed): the per-arch
  "Fetch Xray for the live smoke test" and "Start it for real" run only on x86_64;
  "Stop superseded builds" and the release-notes check are master/release only.

### Suites re-run in a clean clone (sandbox, no root, no Xray/dnsmasq/nft)

| Suite | Result |
|---|---|
| test-profiles.sh | 103 passed, 0 failed |
| test-profile-settings.sh | 59 passed, 0 failed |
| test-profile-pipes.sh | 76 passed, 0 failed |
| test-profile-health.sh | 29 passed, 0 failed |
| test-profiles-ui.js (30 controls) | pass |
| test-i18n.js | pass |
| test-unified-update.py | pass |
| test-profile-routes.sh | **skipped** (no Xray binary here); passed in CI |

Suites needing Xray, dnsmasq, nft or root (`routes`, `dns`, `dnsgate`, `weighted`,
`nodes`, `ipv6`) were not run in this round's sandbox; their last results are the
round-4 table above plus the CI `test` job for `3d74e21`.

### Artifact for the target (CI run 48599195087, code commit `3d74e21`)

Artifact `zirgozar-arm_cortex-a7_neon-vfpv4`, downloaded and inspected:

| File | sha256 |
|---|---|
| zirgozar_5.9.18-r2_arm_cortex-a7_neon-vfpv4.ipk | `bd579f9dafa0aa063a7e773c773c29c1c69c5e9a766961b9b06a965228270952` |
| zirgozar-5.9.18-r2.apk | `e9d9080803683e01f945293db1d8e17ae390484904426e205a0e3122effff75d` |
| luci-app-zirgozar_5.9.18-r2_all.ipk | `648d63aa9f5363abce6c1c5d4d5eec8ddceae8c0942b2292ea7d02d8c243dc6b` |
| luci-app-zirgozar-5.9.18-r2.apk | `8edad13f2520c0c8a5fd57dad4ecec2fa68c5c6f65fe5e9f9c95a92c26cf3335` |

Verified from the ipk control/data: `Version: 5.9.18-r2`, `Architecture:
arm_cortex-a7_neon-vfpv4`, `Replaces: luci-app-zirgozar`; ships
`/usr/libexec/zgz-profile`, `/usr/libexec/zgz-xray-profile` and
`/www/luci-static/resources/view/zirgozar/profiles.js`; the bundled Go binary
`zgz-amnezia` is ELF ARM. **The Xray binary is not inside the package** (it is
fetched on the device), so "embedded Xray architecture/version" could not be
verified from the package and is not claimed. These checksums belong to the build
of `3d74e21`; later commits on this branch are documentation-only and a rebuild
may produce different bytes.

### Status of the original requirements (unchanged by this round)

PASS (CI/local): version 5.9.18-r2, weighted routing (statistical), IPv6 direct-leak
fix, profile suites, updater retry/downgrade protection, 30-control UI.
PARTIAL: DNS reliability (REFUSED in dnsmasq mode only, not SERVFAIL; other modes
have no gate), IPv6 through a real route, independent health with real services,
real LuCI/rpcd runtime. NOT IMPLEMENTED: client affinity (unsupported by Xray
26.11.9, measured). BLOCKED: device version check, hardware/resource
measurements, real Tor/Psiphon/Aether end-to-end (success rate **unknown**, 0 real
attempts). Not production-ready: the required runtime evidence does not exist.

## Round 6 - the 133 of 400 live subscription rejections (investigated, fixed)

Reproduced locally, against the same list the CI step reads
(`patterniha/Free-Configs/main/configs.txt`, parsed by the shipped
`zgz-parse` into 400 VLESS records) and the official Xray-core 26.11.9 binary:

| Measurement | Result |
|---|---|
| Entries parsed | 400 (all `vless`) |
| Rejected by official Xray 26.11.9 `run -test` | **133** (reproduces the CI figure) |
| Distinct error among the 133 | exactly one: `failed to build mask with type merge > unknown config id: merge` |
| Common shape of the 133 | all `ws` + `tls`, all carry `finalmask.tcp = [{"type":"merge", ...}]` |
| The same 133 against Xray-patterniha 26.11.20 | **133 accepted, 0 rejected** |
| Earliest Xray-patterniha accepting `merge` (bisected on published binaries) | **26.10.27** (26.10.22 and older refuse it) |

**Origin.** The `merge` mask is in the external source itself
(`fm={"tcp":[{"type":"merge","settings":{"times":100,"delayMs":30,"maxBytes":16384}}]}`
in the published link). It is not invented or corrupted by `zgz-parse`, which
copies a well-formed `fm` object as written. It is **not** invalid data and
**not** a parser or Mask-handling defect: it is a mask type only the patterniha
fork implements. Entries are therefore *unsupported by the official core*, not
*malformed*. They were neither dropped nor labelled working.

**Project defect found and fixed.** `find_xray` raised the core requirement to
Xray-patterniha for other fork-only features by pattern, but not for `merge`.
On a router using the official core such a node was offered only to cores that
cannot run it and ended in the generic "no xray can run the generated
configuration". Now a configuration containing a `"type":"merge"` mask has a
floor of Xray-patterniha **26.10.27**; the patterniha core is selected when
installed and recent enough, otherwise the user is told which core and version
is required. Any later, higher requirement in the same configuration still
wins. Regression test: `test/test-xray-merge-mask.sh` (8 checks; 3 of them fail
on the pre-fix source). The CI live-list step now reports how many rejections
are the `merge` kind and how many have another cause.

**Not verified.** Whether any of these 133 servers actually carries traffic.
Only configuration acceptance by the core was tested; there were 0 real
connection attempts through them.

**Sandbox limits of this round.** `ucode`, `nft`, `dnsmasq` and root were not
available, so suites that need them (for example the legacy-flatten check in
`test-core-check.sh`, 4 checks in `test-aether.sh`) fail identically with and
without this change (baselines compared: 38/1 and 67/4). They run in CI.
Nothing else in this directive (DNS modes, IPv6 through real routes, component
health with real Tor/Psiphon/Aether, rpcd runtime, hardware) was changed or
newly verified in this round; those items keep the status given above.

## Round 7 - allocator reservations, exit drift, route score, restart re-arm

Branch `feature/unified-three-profile-orchestration`, two commits on top of
`a85e0ef` (`4637405`, `b805eb8`). Everything below was run in this sandbox
against the shipped scripts; the environment has no root, no `nft`, no `dnsmasq`
and no `ucode`, so the suites that need them are unchanged and are executed in
CI only (see the limits at the end of this section).

### Defect found and fixed: the listener allocator never released anything

Every allocator run inherited the rows of the workers of the *previous*
configuration and kept them for ever: nothing called `release`. With a
`profile_port_min`/`profile_port_max` set by hand the range therefore filled up
with listeners that no longer existed, and the next worker could not start:

```
$ uci set zirgozar.config.profile_port_min=10840; ... profile_port_max=10845
(profile a prepared, then switched to b)
No free port left in 10840-10845 for PROFILE_B_TOR_CHAIN
```

Reproduced exactly as above; the same configuration starts with the fix. A row
is now dropped only when all three hold: the worker is not in the current plan,
its recorded owner is gone, and nothing is listening on the port. A row whose
owner is alive keeps its port even after its worker left the plan, so a worker
that is being stopped can never have its listener handed to a replacement.
Numbering inside an unchanged configuration is untouched.

`test/test-profile-ports.sh` - 24 checks, **6 of them fail on the previous
source** (the a->b switch itself, both "released" checks, "holds its own four
listeners", "inside the range" and "once that process is gone"), verified by
reverting only the one-line call.

### Added: exit-address drift, route score, restart budget re-arm

| Item | Before | Now |
|---|---|---|
| Public exit address | measured once, at admission | re-measured every `route_egress_secs` (900 s); `egress_prev`/`egress_changed_at` kept; change goes to the event log |
| Route quality | latency, jitter, loss shown separately | plus a 0-100 `score` in `status`, `status json`, `health` and the event line |
| Spent restart budget | route abandoned until somebody logged in | re-armed after `route_restart_cooldown` (1800 s) without a restart, still bounded by the same backoff and budget |

The score is **reported, never acted on** - quarantine still happens only
through the user's thresholds, so a naturally slow route is not demoted by a
number. Re-arming alone kills nothing; the backoff still applies (both asserted).

`test/test-profile-monitor.sh` - 29 checks, real stand-in workers (each owning
its own listener, which the monitor verifies), real curl, a local HTTP server
whose answer the test changes. **6 checks fail on the previous source** (the
whole exit-drift group), verified by disabling only the periodic re-measure.
The suite also pins the rule that has to keep holding: an idle route is
`HEALTHY_BUT_UNUSED`, is never quarantined, never restarted, and the healthy
sibling of a failing route is left alone.

### Honesty fixes in the same output

* `dns-gate status` and `status json` reported an empty `dns_gate` state before
  the monitor had decided anything; that is `unknown` now, and a state change is
  announced once, after the new state file is written.
* The new score column is placed **before** the reason column: `IFS=$TAB` is
  whitespace, so an empty field in the middle (a verified route has no reason)
  collapses and shifts every field after it. Hit and fixed during this round.

### Measured: the DNS wait outside `dnsmasq` mode cannot be fixed inside Xray

The remaining DNS limitation was "the gate exists only in `dnsmasq` mode; in
`direct` mode the LAN talks to the core on 1053, so a client waits for its own
timeout". Before leaving that as an assumption it was measured against the real
Xray 26.11.9 binary, with a dokodemo-door resolver inbound and a probe client
that reports rcode, answers and elapsed time:

| Configuration | Result |
|---|---|
| DNS path to the balancer's `block` fallback (today, no verified route) | UDP A and AAAA: **no reply at all** (client timed out at 12 s) |
| Same, over **TCP** | connection **reset in 0.01 s** - a TCP resolver client already fails promptly |
| Upstream a dead loopback UDP port (127.0.0.1:6553) reached through a normal `freedom` outbound, i.e. "fail fast instead of block" | UDP A and AAAA: **still no reply** within 12 s |

So the core does not answer SERVFAIL when its upstream fails: it retries
internally and, when every attempt has failed, says nothing to the client. The
prompt answer can only come from a front-end resolver, which is exactly what the
`dnsmasq`-mode gate is. For `direct` mode there are two honest options - add a
front end to that mode as well (a topology change to an existing mode), or
measure and document. This round documents; it does not silently change a mode
somebody is running. Nothing in the DNS path was changed in this round.

### Results in this sandbox (all re-run after the last change)

| Suite | Checks | Result |
|---|---|---|
| `test/test-profiles.sh` | 103 | 103 passed |
| `test/test-profile-routes.sh` | 14 | 14 passed (real Xray 26.11.9) |
| `test/test-profile-settings.sh` | 59 | 59 passed |
| `test/test-profile-pipes.sh` | 76 | 76 passed |
| `test/test-profile-health.sh` | 29 | 29 passed |
| `test/test-profile-weighted.sh` | 13 | 13 passed (real Xray, 400 real connections) |
| `test/test-profile-dns.sh` | 10 | 10 passed |
| `test/test-profile-ports.sh` | 24 | 24 passed (new) |
| `test/test-profile-monitor.sh` | 29 | 29 passed (new) |
| `test/test-package.sh` | 317 | 317 passed |
| `test/test-config-modes.sh`, `test/test-profile-nodes.sh`, `test/test-backup.sh` | 17 / 8 / 25 | passed |
| `node test/test-profiles-ui.js` | - | 33 controls, all read by the backend |
| `node test/test-i18n.js` | - | Persian/Chinese/Russian complete |
| `python3 test/test-unified-update.py`, `test/test-update-reach.sh`, `test/test-update-http.sh` | 20 / 69 | passed |
| `shellcheck -S warning` on `zgz-profile` | - | no errors (one pre-existing SC2010) |

Both new suites are registered in `test/run.sh` and in the CI step, with a
minimum check count, and the "no suite may print `I/O error`" guard covers them.

### What this round did **not** change

Nothing new is claimed about: DNS beyond the REFUSED gate (still `dnsmasq` mode
only, still not SERVFAIL), IPv6 through a real profile route (only the
direct-leak block is tested), component health against real Tor/Psiphon/Aether
(the stand-ins are stand-ins), LuCI/rpcd runtime on a real OpenWrt, client
affinity (measured as unsupported by Xray 26.11.9), hardware and resource
measurements, and real end-to-end connectivity - **0 real connection attempts,
so the success rate remains unknown**. The package version stays 5.9.18-r2; the
ARM APK/IPK are built by CI from this commit, not here.

### Sandbox limits of this round

No root, no `nft`, no `dnsmasq`, no `ucode`. `test-profile-dnsgate.sh`,
`test-profile-ipv6.sh` and the legacy suites that need them were not run here;
they print `skip` or fail for the same reason with and without these commits and
are executed in CI. Nothing that needs the target router (Google WiFi AC-1304,
IPQ4019, OpenWrt 25.12.6) was executed.

## Round 8 — the state of PR #1 and of the work after it (2026-12-10)

PR #1 is **merged**, not open. It was merged into `master` at
`2026-12-10T19:40:33Z` (merge commit `2e6489aa5429be134928e416fc78a0b63b6506c1`,
which contains the audited head `3d698c8d8e353f0de1f3b8e341fe06f3a0db51d9`).
Branch `feature/unified-three-profile-orchestration` still exists and still
points at `3d698c8`; PR #2 (`integration/v5.9.18-r2`, `592bb78`) stays closed.
The earlier statement in this file that PR #1 and PR #2 shared a head is out of
date and is withdrawn: they never shared one after Round 4, and PR #1 no longer
has an open head at all.

Further work therefore goes on a new branch and a new pull request, since a
merged PR cannot be reopened and nothing is force-pushed:

* branch `profile-start-honesty`, four commits on top of `master` @ `2e6489a`
* head `45aba129e` (`45aba12…`; the three code commits are `2d865ad`,
  `8d3af48`, `4019656` and the fourth is this documentation)
* PR **#3**, open against `master`

### What changed after the merge

1. `2d865ad` — **profile start**: `profile_wait_ready` distinguishes an
   allocator refusal (`zgz-profile routes` printing its reason on stderr and
   nothing on stdout) from a worker that never bound, reports the allocator's
   own sentence at once instead of after four minutes, and honours the main
   switch during the wait so a cancelled start ends `idle`, not `failed`.
   `test/test-profile-start.sh`, 23 checks.
2. `8d3af48` — **SC2010** in `zgz-profile health` (per-worker fd count is a
   glob now: no fork per worker, no `ls | grep`), and
   `test/test-profile-ports.sh` prints the eight concurrent allocators' stderr
   when one of them fails instead of only counting it.
3. `4019656` — **`zgz-profile events`**: no argument still the last fifty
   lines; a number, a word (route tag, worker, `quarantine`), and `json` on
   request. `test/test-profile-events.sh`, 21 checks.

`test/run.sh` also runs the six profile suites that only CI ran before, so a
local runner includes those suites. This does **not** make local skips passes:
CI additionally enforces minimum check counts. The runner now says no suite
returned failure and explicitly directs readers to its skip lines.

### Verification of this head

| suite | checks |
| --- | --- |
| `test-profiles.sh` | 103 |
| `test-profile-pipes.sh` | 76 |
| `test-profile-settings.sh` | 59 |
| `test-profile-health.sh` | 29 |
| `test-profile-monitor.sh` | 29 |
| `test-profile-ports.sh` | 24 |
| `test-profile-start.sh` | 23 (new) |
| `test-profile-events.sh` | 21 (new) |
| `test-profile-routes.sh` | 14 |
| `test-profile-weighted.sh` | 13 |
| `test-profile-dns.sh` | 10 |
| **total, run locally on this head** | **401 passed, 0 failed** |

`test-profiles-ui.js`: 33 controls, all read by the backend, limits match,
rollback, four languages, menu/ACL/rpcd — passed. `test-i18n.js`: complete
Chinese and Russian catalogs, Persian direction — passed.
`test-unified-update.py`: all unified/legacy updater cases — passed.
`test-profile-dnsgate.sh` (32) and `test-profile-ipv6.sh` (24+ under root) were
not run here — no dnsmasq in this sandbox and no root nft; CI ran both and the
workflow fails on a skip or a short count.

CI: at `4019656`, push run `48636399553` **success** and pull-request run
`48636414035` **success**; at `45aba12`, push run `48641855732` **success**
(29 architecture builds each, the target `arm_cortex-a7_neon-vfpv4` among them,
with the package step's own checks on both formats).

### Packages built from this head

Artifact `zirgozar-arm_cortex-a7_neon-vfpv4`, id `16452874974`, from run
`48641855732` at head `45aba12` (8 048 327 bytes):

| file | SHA-256 |
| --- | --- |
| `zirgozar-5.9.18-r2.apk` | `e7816f012676f0a0877e89b2fa8c603cb3f1ce2b29dacd3795ee5c28b7450670` |
| `zirgozar_5.9.18-r2_arm_cortex-a7_neon-vfpv4.ipk` | `87ce03bc58f16349e10c89c3818fe46e6ab4bafa30d53433468f11d4dfae466a` |
| `luci-app-zirgozar-5.9.18-r2.apk` | `5b2c221f005dd8075e3f5134a1081a2c4f97bd9041e40d93f34deb65ea9985fb` |
| `luci-app-zirgozar_5.9.18-r2_all.ipk` | `01d1562d87c15041ee66a848e95e0741101abff2a007ff1323b8940b0efcc899` |

These are the numbers to quote. Two builds of the same tree are **not**
bit-identical: the artifact from head `4019656` (`16452228233`) carried the same
162 files, the same `Architecture: arm_cortex-a7_neon-vfpv4`, the same
`Version: 5.9.18-r2` and the same `Installed-Size: 10535817`, and different
bytes (timestamps inside the archives), so a checksum identifies a build and not
a tree.

The IPK was unpacked here: `Architecture: arm_cortex-a7_neon-vfpv4`,
`Version: 5.9.18-r2`, `Installed-Size: 10535817`, and it carries
`/usr/libexec/rpcd/luci.zirgozar`, `/usr/libexec/rpcd/luci.zirgozar_clients`,
`/usr/share/rpcd/acl.d/luci-app-zirgozar.json`, `/usr/libexec/zgz-profile` and
`/etc/init.d/zirgozar-clients`. The APK starts with the v3 signature block
(`AD`), which this sandbox cannot unpack; CI verifies it with real apk tooling.

### Re-measured on this head

* Live subscription (2026-12-10): 400 records parsed, each one handed to real
  Xray 26.11.9 → **133 rejected, all 133 `unknown config id: merge`, 0 for any
  other reason**.
* Weighted 3:1 over 400 real connections: 74.8% (a second run; 77.0% earlier).
  `roundRobin` with an unmatched observatory selector chose no outbound at all,
  so copies + `random` remain the mechanism.

### Still not verified (unchanged by this round)

No hardware: no Google WiFi AC-1304, no real Tor/Psiphon/Aether/WARP traffic, so
no real connection success rate, no failover time, no CPU/RAM/throughput/jitter
figure on the target. `dns_mode direct` still cannot answer `REFUSED` at once
(see `docs/profiles.md`). IPv6 through a real composite route is still unproven
(the enforcement side is tested with real nft and namespaces in CI). LuCI was
tested against the same rig the backend uses, not against a live rpcd on a
router.

## Round 9 — the direct-mode front, health reporting, and a CI trap (2026-12-10)

Head at the start of this round was `3fcd3d2`; PR #3 open, PR #1 merged.
Four commits were added on branch `profile-start-honesty`:

| commit | what |
| --- | --- |
| `526ec1a` | `dns_direct_front`: an opt-in front resolver for `dns_mode direct`, `zgz-dns plan`, tests |
| `0eb70d1` | `zgz-profile health`: `dns.mode`, `dns.front`, `dns.client_port` (29 → 33 checks) |
| `90a0fe9` | tests: no `\| grep -q` / `\| head` on the script (CI's own broken-pipe guard caught mine) |
| `b6c80d9` | CI: the workflow's own `\| head -1` pipelines, exit 141 under `pipefail` |

### The DNS gap this closes, and what it does not

`dns_mode direct` puts the core itself in front of the LAN, so while no route is
verified there is nothing that can refuse a lookup: the client waits. That is
the mode, not a fault in the gate. `option dns_direct_front '1'` now sends the
LAN to the isolated resolver instead — the same resolver, same renderer, same
single upstream (the core) — which already carries the gate's servers-file, so
the refusal is immediate. Off by default, with a control on the DNS tab and
strings in all four languages, so no existing installation changes behaviour.

Verified: `zgz-dns`'s real guard renderer produces `redirect to :1053` and no
resolver by default, `:1054` and the resolver with the front on, `plan` reports
both, and a front on the core's own port is refused before anything is written
(`test-dns.sh`, 100 checks pass; the four failures are this sandbox's missing
`ucode` and are present at the parent commit). The refusal itself is proven end
to end by `test-profile-dnsgate.sh` (32 checks, real dnsmasq, real Xray). **Not
run**: both halves in one command on a router. Status: PARTIAL.

### A CI failure that was not the code

The push run for `0eb70d1` failed while its pull-request twin passed. The cause
was the harness: `"$RIG_XRAY" version | head -1` under `set -o pipefail` — `head`
exits, the core takes SIGPIPE, exit 141. Three more `| head -1` pipelines in the
workflow had the same shape. All four now write to a file and read back. The
health suite also grew the same bug in its own new check (`health | grep -q`),
which the step's "no suite may print I/O error" guard caught; it reads a file
now too.

### Verification of the final code head `b6c80d9`

* push run `48663552049` **success**, pull-request run `48663561409` **success**
* suites, with CI floors: profiles 103, routes 14, settings 59, start 23,
  events 21, dns 10, dnsgate 32, weighted 13, health **33**, ports 24,
  monitor 29, update-reach 20, update-http 69, pipes 76, ipv6 ≥ 24
* local: `test-dns.sh` 100 passed / 4 failed (no `ucode` here, same at the
  parent commit), health 33/0, events 22/0, start 23/0
* packages from `b6c80d9`, artifact **`16463693328`** (8 059 319 bytes):

| file | SHA-256 |
| --- | --- |
| `zirgozar-5.9.18-r2.apk` | `c2ba5afe15762a634a863aa6e725de06e65226deb12d9c9f74925bfbae8e4aff` |
| `zirgozar_5.9.18-r2_arm_cortex-a7_neon-vfpv4.ipk` | `a023d765cd6f5a932ab2ae2ccd5c487dd3278cb74a74dd3e3538ce30e47175ef` |
| `luci-app-zirgozar-5.9.18-r2.apk` | `9fbcc3306ae21bc0f8105b2d4b6ae81fa488a345430998ac92bca81887a5d2f2` |
| `luci-app-zirgozar_5.9.18-r2_all.ipk` | `36c114fb1dfa352a7ff9b2808dc112c5c58a834ab6d0426a35186205b27574dc` |

The IPK unpacks to `Architecture: arm_cortex-a7_neon-vfpv4`,
`Version: 5.9.18-r2`, `Installed-Size: 10542592` and 162 files — the last
number unchanged, the size larger by the two scripts that grew this round,
which is the expected shape.

### Still not verified

No hardware: no real Tor/Psiphon/Aether/WARP connection, so no success rate,
failover time or CPU/RAM figure. IPv6 is enforced under real nft but has never
carried a packet through a composite route. LuCI was tested against the same rig
the backend uses, not against a live rpcd on a router. `dns_direct_front` was
not exercised end to end on a LAN.

## Round 10 — a missing core must not delete someone's servers (2026-12-11)

Head at the start: `ad83376`. One code commit, `b77a487`, on PR #3.

### The defect

`prune_batch` in `zgz-probe` runs when a batch configuration is refused: it
offers each server on its own and writes every one that fails into
`$ZGZ_RUN/rejected`, which is kept for the life of a boot and subtracted from
every later ordering. Nothing separated *this core refuses this configuration*
from *there is no core on this router at all* — and the second is the ordinary
state of a package that does not bundle Xray. So on a fresh install without the
core, one test run wrote the user's whole server list down as "no core on this
router can use it" and blamed the servers.

`core_present()` now asks the question about the router (`find_xray ""`, or a
usable sing-box). `prune_batch` asks it once per batch and, when the answer is
no, keeps every server and logs `keeping HOST:PORT - no core is installed to
test it with`. `run_batch` says the same in one sentence — *"no core is
installed: these servers were not tested and are kept. Install Xray on the App
Update page."* — instead of walking the list first.

`test/test-probe-coreless.sh` (12 checks, in `run.sh` and CI with that floor)
drives all three states: a core that refuses, a core that accepts, and a router
with no core.

### `dns_direct_front`, now exercised with a real resolver

A dnsmasq 2.90 was built from source in this sandbox so the gate suite could be
run here rather than only in CI. `test-profile-dnsgate.sh` now also covers
`dns_mode direct` with `dns_direct_front=1`: the real `zgz-dns` decision sends
the LAN to the isolated resolver, that resolver's servers-file holds exactly one
upstream and it is the core (`server=127.0.0.1#21053`), the gate's servers-file
is present so a refusal is possible, and switching the option off changes the
decision and nothing else — the rendered resolver configuration is byte-identical
either way. 32 → 41 checks; the CI floor moved with it.

### Verification

* local, on `b77a487`: profiles 103, profile-routes 14, settings 59, ports 24,
  monitor 29, health 33, events 22, start 23, pipes 76, weighted 13,
  profile-dns 10, **dnsgate 41**, ipv6 13, **probe-coreless 12** — 472 passed,
  0 failed
* `test-dns.sh` 100 passed / 4 failed (no `ucode` in this sandbox; the same four
  fail at `3d698c8`)
* CI: push run `48697102453` **success**, pull-request run `48697107913`
  **success**
* packages from `b77a487`, artifact **`16480511143`** (8 053 420 bytes):

| file | SHA-256 |
| --- | --- |
| `zirgozar-5.9.18-r2.apk` | `8cf48fa0b04f23ce265507ffff017fb48cdba5f76726173eed873e5edb64ac02` |
| `zirgozar_5.9.18-r2_arm_cortex-a7_neon-vfpv4.ipk` | `983f7ed7c823e54572b67605addc6f74cc202fe6137668f647bc94ee361bd6e7` |
| `luci-app-zirgozar-5.9.18-r2.apk` | `1b2406699a43ec526060df1bee271550c6364d3734f7c58fb13e1707f3d50fb9` |
| `luci-app-zirgozar_5.9.18-r2_all.ipk` | `dfc0a18cc69969901de127f574248b539ec990478dfe3f0219b30f5fe5408c9d` |

The IPK still carries `Architecture: arm_cortex-a7_neon-vfpv4`,
`Version: 5.9.18-r2`, the same 15 dependencies and 162 files.

### Warnings examined and left alone

`shellcheck -S warning` reports `SC2195` on the kmods-feed guard
`case "$release/$target/$dir" in *[!A-Za-z0-9._~/-]*|'')`. It is a false
positive: the pattern was executed under dash and bash with a space, a semicolon
and a tab in the value, and all three are rejected while `a-1.2_3~/x` is
accepted, which is exactly the intent (a `/-` "range" is read as literal
characters because `-` ends the bracket). `SC2046` on `$(core_run_args ...)` is
word splitting that is wanted, and the two `SC1010`s are `done` inside a printf
string. None of the three is a defect, and none was "fixed" by adding noise.

### Still not verified

No hardware and no authorised egress: zero real Tor/Psiphon/Aether/WARP
connections, so the success rate is unknown. IPv6 is enforced under real nft but
has never carried a packet through a composite route. LuCI is tested against the
backend's rig, not a live rpcd on a router. The direct-mode front is now covered
with a real resolver and a real core on the loopback path, but not with a real
LAN client on a router.

## Round 11 — what a value that is not a number did to the monitor

Two defects of the same family, both reproduced before anything was changed,
both of which took a working route out of service because of the *text* of a
setting or a state file rather than anything measured.

### A setting that is not a number disarmed the protection it belonged to

`tick_route` read ten numeric options and compared them with `-gt`, `-ge`,
`-le`. The page validates them on save (`check_settings` → `num_in`), but UCI
can hold a value that never went through the page: an older configuration, a
restored backup, a hand edit, another tool. In ash `[ 400ms -gt 0 ]` is an
*error*, not a false answer, so the `if` was false and the guard built on it
silently switched itself off — and every tick wrote `Illegal number` into the
log. Reproduced with `route_max_latency_ms=400ms`:

```
zgz-profile: 692: [: Illegal number: 400ms]
zgz-profile: 677: [: Illegal number: 400ms]
```

with the latency limit, the stall detector and their quarantine paths inactive
while `status` went on reporting the route as healthy.

The fix is one reader, `cfg_num`, used by every numeric option the monitor
touches (fail and recover thresholds, quarantine, latency limit, minimum
samples, stall, restart budget and cooldown, egress period, score reference,
probe timeout, probe interval): a value that is not a whole number becomes the
documented default *and is reported*. A whole number is still used exactly as
written, in range or out of it — it cannot break the shell, and a value edited
into UCI on purpose should mean what it says.

Reporting, in three places, because a protection that is quietly not in force
is worse than one that is off:

* `zgz-profile status` — `ignored setting: route_max_latency_ms=400ms is not a
  usable number - using 0`
* `zgz-profile status json` — `"settings_ignored":[{"option":…,"value":…,"using":…}]`
* the Profiles page — the same as a warning above the table, from the same
  JSON, so the page cannot claim a setting that the monitor is not applying

The event log gets one line per option when it first goes bad, not one per
tick.

### A word in a state file quarantined a healthy route

The per-route state file outlives an upgrade, a restored backup and a power
cut. A `quarantined_until` holding a word was read and compared:

```
zgz-profile: 737: [: Illegal number: soon]
```

and the route was quarantined, reported `QUARANTINED`, taken out of balancing
(`eligible=0`) — while its probe was answering in 3 ms. `fails` and `restarts`
holding a word broke the counters the same way.

`num_or` (in `zgz-common.sh`) is the one reader: a value fit to compare with a
number, or the fallback. `cnum` applies it to `fails`, `oks` and
`quarantined_until`, and repairs junk in the file so it neither decides nor
lingers; an *absent* counter is still left absent rather than materialised as
zero, which is what the report already promised. The sample window, the byte
counters, `progress_at` and the egress clock are read the same way: a
measurement that cannot be a number is not a measurement.

### Reasons where the report had none

`DEGRADED` (a probe failure below the threshold) and `PROBE_PENDING` (not
probed yet) took a route out of balancing with an empty `reason`. They now
carry one — `probe failed 1 of 3; out of balancing until it answers`,
`not probed yet (process 1, listener 1); out of balancing` — so
`status`, `status json` and the page answer "why is this route carrying
nothing?" without reading the log.

### A verification now says how old it is

The per-route DNS column on the Profiles page is the result of a check
somebody asked for, and the file stays on disk. The page now dates it —
`DNS through each route was verified 5m ago` — and says plainly when nothing
has been verified yet. An answer from three days ago no longer reads like one
from a minute ago.

### Verification

* `test-profile-monitor.sh` 29 → **59** checks: all eight malformed options
  (each proven silent on stderr and to change nothing about how routes are
  judged), the report in `status` and in `status json`, the one-line event,
  the fixed-value path, the `DEGRADED` reason with its count, and a live
  route's state file filled with words (silent tick, keeps its place and its
  score, junk counters replaced by the measurement, no quarantine invented,
  quiet on the next tick).
* `test-profiles-ui.js` +9 assertions: the ignored setting appears as a
  warning and disappears when it is fixed, the DNS age reads `5m` and `3d`,
  and the four new strings exist in Persian, Chinese and Russian.
* `.test-tools/` is ignored: the 35 MB Xray downloaded to run the suites here
  is not part of the package.
* Full local run of `test/run.sh`: **1952 checks pass**, 37 suite summaries,
  14 failures that are **identical at `53ce2bb`** — this sandbox has no
  `ucode`, no `sing-box` and no geo files. `test-rules.sh`, `test-config-modes`
  in its nft part and the namespace test skip for the same reason.
* `busybox sh -n` parses every shipped shell script; `shellcheck -S warning`
  finds nothing new in `zgz-profile` (SC3043 `local` is pre-existing and
  wanted under busybox ash).

| file | bytes | SHA-256 |
| --- | --- | --- |
| artifact `zirgozar-arm_cortex-a7_neon-vfpv4` | 8 062 975 (zip) | — |
| `zirgozar-5.9.18-r2.apk` | 3 999 400 | `9a0129c5a7d01df40ceb832ddad128a4f814e551e65aaee51158ff6ccd297c93` |
| `zirgozar_5.9.18-r2_arm_cortex-a7_neon-vfpv4.ipk` | 4 038 612 | `c931cdf54ed7947868dcb4198bf7af412b1035ddb99e8c604ef73407ac3c9855` |
| `luci-app-zirgozar-5.9.18-r2.apk` | 12 603 | `2b4ff4e23c86b9e54daab92b315fec06fc31ef85958772602ad2462586bfe834` |
| `luci-app-zirgozar_5.9.18-r2_all.ipk` | 12 863 | `bada9a64fb3d4e3330d98a1048345a492549545186ef2277329d31d53b5b25a9` |

Artifact **`16484672321`**, built from `08871e4` (`push` run **`48707459467`**,
success; `pull_request` run **`48707467577`**, success; the round's first commit
`ec97f0d` passed in `48706185913` / `48706192568`). The IPK carries
`Version: 5.9.18-r2`, `Architecture: arm_cortex-a7_neon-vfpv4`,
`Installed-Size: 10550272`, the same 15 dependencies and 162 files — and the
package itself was opened to check the fix is in it, not only in the tree:
`usr/libexec/zgz-profile` holds `cfg_num`, `settings_ignored_list` and the
`settings_ignored` array in the status JSON, `usr/libexec/zgz-common.sh` holds
`num_or`, and the page in `www/luci-static/resources/view/zirgozar/profiles.js`
holds the warning and the DNS age with all three translation files beside it.

### Still not verified in this round

No hardware, no authorised egress, zero real Tor/Psiphon/Aether connections, so
a real success rate is **unknown** and stays unknown. The package is built and
its contents are inspected; it has not been installed on a router, and the
`arm_cortex-a7` binary has not been executed on that CPU. Everything above is
software evidence from this sandbox and from CI.

The documentation commit `68e92cc` — this file — was built too, because a green
CI run has to belong to the head it describes: artifact
**`16485805782`** (8 063 019 bytes, from `push` run `48709343852`, success;
`pull_request` run `48709351156`, success).

| file | bytes | SHA-256 |
| --- | --- | --- |
| `zirgozar-5.9.18-r2.apk` | 3 999 394 | `5ceeea11b647a0d8d2d8b9d39131c2b49e1b38991c89f7bd89a9b74b9dbc5f7f` |
| `zirgozar_5.9.18-r2_arm_cortex-a7_neon-vfpv4.ipk` | 4 038 649 | `7d7dcde5d966e6fd55afd9cb1ad578bb7e7f242944616dfd58b143f2aa469014` |
| `luci-app-zirgozar-5.9.18-r2.apk` | 12 606 | `e9fd9561e78f0c1b614c6bdea270156ac560d07dce3db5a9940281873f68ebe3` |
| `luci-app-zirgozar_5.9.18-r2_all.ipk` | 12 865 | `b83b8ac78b658bf2fd38e4b10e2ddea7f6076f0fa1636a5c0477ca13b2b67a25` |

The bytes differ from the artifact above, the contents do not: builds are not
reproducible (archive timestamps), so a checksum identifies a build rather than
a tree. Both archives were opened, and both carry `cfg_num` (13 uses),
`num_or`, `settings_ignored` and the page with its three translation files.
