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
