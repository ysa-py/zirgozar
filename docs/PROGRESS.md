# GitHub Tunnel Proxy implementation progress

Review date: 2026-12-13  
PR: [#10 — Add experimental GitHub tunnel runner foundation](https://github.com/ysa-py/zirgozar/pull/10)  
Working branch at review start: `feat/github-tunnel-proxy-runner-foundation-20261212`

## Current gate

**Phase 1: targeted input/PR inventory — completed for the supplied archive and PR-related paths.**  
**Policy gate: persistent GitHub-hosted tunnel runtime — blocked and removed.**  
**Overall feature acceptance: NOT COMPLETE.**

## Completed in this review

- Read the current PR metadata, changed-file inventory, latest branch head and relevant runner/test/documentation files.
- Inspected all seven actual source files in the supplied `vip-cloud-tunnel-main.zip`; computed SHA-256 for each. The archive has no embedded checksum/manifest file.
- Inspected representative frames from both supplied recordings. The authorization screen shows broad requested scopes; the recording is not proof of a live end-to-end OpenWrt data path.
- Rechecked the current GitHub Actions Additional Product Terms, billing/usage tables, account limits, and Cloudflare Quick Tunnel documentation.
- Verified that the previous `ZERO_BILLING_ENFORCED` string was only an owner attestation, not an automated quota meter.
- Removed the long-lived GitHub-hosted session workflow and added a test that prevents its reintroduction in the public repository's workflow directories.
- Updated the Cloudflare binary pin to the official 2026.12.0 linux-amd64 release asset and its published SHA-256 digest.
- Added policy, dependency, bug-ledger, manual-step, and progress documents.

## CI evidence observed before this review's new commit

At PR head `a8c9051bdf29e48fc55e05fd3655d3f31539fde8`, the latest observed PR workflows had completed successfully:
- runner syntax and unit/regression tests;
- repository test job;
- source-security scan;
- Xray live smoke test;
- CodeQL jobs;
- parser fuzzing;
- coverage;
- all 29 package architecture build jobs.

These results apply to the prior head only. The new policy test and pin update require their own post-commit CI result. The Xray smoke test does not prove a real GitHub runner session, router data path, or composite Tor/Psiphon/Aether route.

## Deliberately not claimed

- No full line-by-line audit of every tracked Zirgozar file has been completed in this pass.
- No OAuth application, account, private Tunnel repository, secret, or workflow run was created.
- No GitHub-hosted tunnel session was dispatched.
- No router-side Device Flow, private-repository provisioning, sealed-payload opener, renewal client, node adapter, LuCI/RPC/ACL, UCI/procd integration, or offline recovery plane has been implemented by this PR.
- No hardware measurements or Iranian ISP measurements were performed.
- No 24/7 service, zero downtime, free usage guarantee, nationwide reachability, anonymity, or error-free runtime is claimed.

## Continued review — runner review findings

Addressed six concrete PR review findings on the current feature branch:
- Re-advertise a tunnel that recovers after its initial outside-in health probe.
- Retry unannotated GitHub API 403 secondary-rate-limit responses on both publication GET and PUT with a bounded delay of at least one minute.
- Clean up generation-tagged provider handles even when an exit start fails after cancellation.
- Make stale exit-provider teardown generation-aware.
- Place CAP_NET_RAW only on a dedicated exit-Xray copy, not the main network-facing Xray binary.
- Force OpenVPN daemon verbosity to level 3 to reduce unbounded packet-level log growth.
- Add a checked-out-tree Gitleaks scan alongside history scanning to catch merge-resolution-only secret content.
- Added regression guards in test/policy.test.mjs for these source and workflow changes.
- Latest observed runner, build, coverage, CodeQL, and parser-fuzz workflows for head 5558b33ebada61645de5ea7ea999939741dc5872 were queued, not completed. No passing CI claim is made for this head.

## Next gate

Do not resume feature implementation on GitHub-hosted Actions as a long-lived user-traffic proxy. Any future execution design must first be reviewed against the applicable host/provider terms, cost, data handling, and real network dependencies. The PR should remain Draft while the open items in `docs/BUG_LEDGER.md` remain unresolved.

- Investigated a Node 20 deprecation warning in the retained Actions workflow and upgraded both Actions to reviewed Node 24-compatible commits; the policy test now checks the exact reviewed SHAs.


## Continued review — 2026-12-13

- Re-opened the live PR #10 metadata and source diff; confirmed it remains open, unmerged, and should stay Draft. The latest reviewed head before this continuation was `0dba4c409c04699a65191173fd3d2e257a33ac57`.
- Investigated GT-106: the main Xray config had `domainStrategy: 'AsIs'`, leaving hostname-to-private/metadata IP handling insufficiently specified. Changed it to `IPIfNonMatch` so unmatched hostnames are resolved before IP rules, and added a config-level regression assertion that the private/metadata block is present.
- Updated `docs/BUG_LEDGER.md` to record the mitigation without claiming it is fully validated. A test using the exact pinned Xray binary and controlled hostnames resolving to private/metadata IPs is still required.
- New commits: `1eaa48f22233ea780978684c217393644a449032` (Xray routing mitigation), `8143d899e7cb15b4824ed151a274d014958d253b` (regression assertion), `78dd4285444f1e1665eff464e433737444d75ff` (bug ledger status).
- Queried GitHub Actions for the latest commit; no workflow runs were returned yet. No post-change CI pass is claimed.

## Continued implementation — 2026-12-13 (latest verified head)

- Latest PR head: `d23594a08b96e25f19b69fe982e947c5144ca06d`; PR #10 remains open and Draft. The public `master` branch was not changed.
- Pushed commit `322f6ac9ec201377aa9a10be45f01c458a4a0aff`: attached a terminal rejection handler to late path publication and added a regression guard plus GT-121 ledger entry.
- Pushed commit `d23594a08b96e25f19b69fe982e947c5144ca06d`: separated transport reachability from authenticated end-to-end readiness; a WebSocket 101 no longer means `ready`, and the local named-tunnel connector metric cannot qualify as a client-reachable path. Added two regression guards, README semantics and GT-122.
- Source fetches at the latest head confirmed both changes, their tests and ledger entries are present.
- CI for the latest head was created but remained **queued** when queried: runner tests, package build, coverage, CodeQL, parser fuzzing and source-security checks. No result or pass is claimed until GitHub reports a completed conclusion.
- Additional security review found GT-123: the Bearer command token is carried on the VLESS/WS stream without VLESS encryption. A relay terminating the outer TLS can observe it. This is documented as an open protocol issue; no incompatible runner-only protocol change was made because the router-side status client is absent.
- Main-branch inventory: 573 Git tree entries, 536 blobs; the existing LuCI integration is under `package/luci-app-zirgozar`, RPC backend `package/zirgozar/files/luci.zirgozar`, ACL `package/luci-app-zirgozar/root/usr/share/rpcd/acl.d/luci-app-zirgozar.json`, with explicit frontend/package staging in `package/zirgozar/Makefile`.
- Full repo-wide line-by-line audit, router integration, package build, OpenWrt hardware test, Iranian ISP measurement, and end-to-end profile validation are **not complete**. See GT-101 through GT-114 and GT-123.

## Next gate

- Wait for actual CI conclusions on the latest head and repair any reproducible failure.
- Finish the permitted, source-level audit of existing LuCI/RPC/package integration without introducing a second RPC architecture or restoring the policy-blocked hosted tunnel workflow.
- Keep the PR Draft and do not claim production readiness while the router-side, end-to-end, offline recovery and hardware acceptance blockers remain open.

## Baseline and Profile B audit — 2026-12-13

- Verified the main repository's package version from both `package/zirgozar/Makefile` and `build/packages.inc.sh`: **5.9.19-r2**. This differs from the directive's stated 5.9.18-r2. No package version was changed.
- Verified `build/xray-version.sh` resolves GitHub's latest Xray release dynamically unless `XRAY_VERSION` is explicitly set. Therefore Xray 26.11.9 is not the main package's hard-coded default. The runner's pinned Xray map must not be assumed to mirror the package builder's dynamic version.
- Verified that `test/test-aether-v240.js` validates Aether 2.4 option forwarding, not the installed binary's provenance/version digest.
- Audited Profile B source: plan is `tor=chain, psiphon=reverse`; route `PROFILE_B_OUT` identifies the Tor chain exit and its carrier is `psiphon-reverse`. The current profile manager rejects reverse mode unless the Aether transport is MASQUE/H2.
- Existing profile tests do not establish the reported real-world connectivity problem. Added a targeted contract regression to `test/test-profile-pipes.sh`, which is already included by `test/run.sh`. GT-124 remains open pending an actual pinned-Aether application-path test.

## Latest checkpoint — 2026-12-13

- Latest verified PR head: `8c134da17058178273ac223829478d7c0c0958b1`. PR #10 remains open and Draft; `master` is unchanged.
- The latest commit adds the Profile B structural contract test and records the actual package-version/Xray-baseline differences. A follow-up review corrected the test assertions to compare tab-separated fields through `cut`, avoiding ambiguity in awk escape handling.
- CI workflows for the 8c134da head were created (runner tests, package build, coverage, CodeQL, parser fuzzing). At the last query they were **queued**, with no conclusions. No CI pass is claimed.
- The Profile B connectivity symptom remains an OPEN end-to-end defect; this checkpoint adds a regression for the source-defined contract, not a proof of real application traffic.

## Test assertion refinement — 2026-12-13

- Refined the Profile B structural test to parse tab-delimited records using the same explicit IFS convention as the production shell scripts and emit pipe-delimited assertions. This avoids dependence on non-POSIX escape handling in `tr` or awk.

## Current PR head and verification gate — 2026-12-13

- Latest verified branch head: `c9821a242ff175ef0b0257c9ad9f6b14794cd30d`.
- Profile B structural test now parses the tab-delimited plan and route records with POSIX shell `read` and an explicit tab IFS. This is committed but not yet verified by a completed CI run.
- GitHub Actions generated runner tests, package build, CodeQL, coverage, parser fuzzing, and source-security checks for this head. Latest status observed: **queued**; no check has a success or failure conclusion yet.
- `docs/SAFETY.md` is bilingual in one file (English and Persian sections). The independent digital-security support links are present.
- The dependency matrix and manual-steps document are present; the latter explicitly says no production setup is supported and prohibits restoring the removed hosted tunnel runtime.
- Overall acceptance remains **NOT COMPLETE**. The production tunnel feature, router client, integration, OpenWrt package acceptance, blackout harness, hardware tests and real network measurements remain blocked/open as listed in the bug ledger.


## Autonomous continuation — 2026-12-13 (relay callback error handling)

- Re-inspected the uploaded `vip-cloud-tunnel-main.zip`: it contains the expected workflow, README and five agent modules (11 ZIP entries including directories); no embedded checksum manifest. Computed SHA-256 for each of the seven source files. Ran `node --check` against all five `.mjs` modules from the archive: **5/5 passed**. This is syntax validation of the supplied archive only, not a functional tunnel test.
- Found GT-125 in the current PR runner: `agent/relays.mjs` called an asynchronous `onChange()` publisher inside a synchronous try/catch and silently swallowed synchronous exceptions; Promise rejections could escape as unhandled. Changed it to schedule the callback through a Promise chain, catch async/sync failures and log a bounded diagnostic. Added a source regression test and ledger entry.
- Commits: `eaeda1bd1df16455c7e7be26dcf52028463667f7` (runner fix), `946a8f93a2b0823cc2a03a596943237e7755d6d8` (regression test), `969fb2f0abd2c0b820d93ae800651b08202ec0f1` (bug ledger).
- GitHub Actions for the preceding head `8b7970f5365993f54a373f379ac1286a54a2a77f` were still queued when checked (runner tests, package build, coverage, CodeQL, parser fuzzing). New commits require fresh CI; **no CI pass is claimed**. Direct Git clone from this environment failed due DNS/network access, so the complete repository test suite was not run locally.
- PR #10 remains open/Draft. No change to `master`, no force-push, no history rewrite. The provider-policy block on persistent GitHub-hosted user-traffic tunneling remains. Production router/LuCI/device/E2E/offline/hardware acceptance remains incomplete.


## Post-merge continuation checkpoint — 2026-12-13

- Verified PR #10 is **merged**, not open: merge commit `abeeed8cd12af2fbc476bd6654863dd64afa8190`; master remains public.
- Corrected earlier progress text that described PR #10 as open/Draft. Those statements were accurate at the time they were written but are now historical.
- The latest queried Actions runs for merge head `3c08803770d0b87d9a5479f2295dbf14792badc5` (runner tests, package build, coverage, CodeQL and parser fuzzing) were still **queued**. Their conclusions are unknown; no passing CI claim is made.
- The supplied ZIP was independently re-opened and audited. It is an older source snapshot than the merged `contrib/github-tunnel-proxy/` code; its five JavaScript modules pass syntax parsing (5/5), but the workflow and runner contain the archive-specific issues listed in `docs/INPUT_ARCHIVE_AUDIT.md`.
- Both supplied recordings were inspected. The first visibly requests broad repository and personal-user-data authorization and later displays “Session ready — not connected”; neither recording proves end-to-end application traffic, renewal, or offline recovery.
- The ZIP's missing companion files and absent router-side client are recorded in `docs/INPUT_ARCHIVE_AUDIT.md`. The current repository already contains a more hardened experimental runner and policy gate; do not overwrite it with the older archive.
- Current package baseline verified from `package/zirgozar/Makefile`: **5.9.19-r2**, not the user-stated 5.9.18-r2. No version downgrade or version substitution was made.
- The GitHub-hosted persistent user-traffic tunnel remains blocked by the current provider-policy review. This is not a technical failure that can safely be fixed by changing workflow permissions or rotating accounts.
- Full router-side implementation, full repository line-by-line audit, hardware acceptance, real ISP measurements and full offline fault-injection remain incomplete. The scope and open items remain in `docs/BUG_LEDGER.md`.

## PR #11 continuation — source-level crypto and wrapper audit (2026-12-13)

- Current review target: PR [#11](https://github.com/ysa-py/zirgozar/pull/11), branch `audit/github-tunnel-inputs-20261213`, latest reviewed head `5ef2691b355c7653263a9a83e81f5dce7515b31e`. PR remains open and Draft; `master` has not been changed by this branch.
- Re-opened the user's archived source bundle text in the Library. It identifies the original `vip-cloud-tunnel-main.zip` as a CRC-verified seven-file archive (28,566 bytes; 74,254 uncompressed text bytes) with a per-file SHA-256 manifest. The archive has no router decryptor, workflow-template/provisioner, test suite, or client transport; those were not treated as supplied.
- The experimental OpenWrt Go companion now includes an X25519/HKDF-SHA256/AES-256-GCM opener, Ed25519 pinned-publisher signature verification, exact-body HMAC request signing, strict JSON/session expiry checks, and a static ARMv7 build path. The original KDF info, salt order, AAD and AES-GCM construction were retained; Ed25519 adds a required envelope signature field and is not wire-compatible with the unsigned original envelope.
- The local wrapper now has `trust-publisher` for idempotent, replacement-resistant pinning. Audit found and fixed its literal `$` temp filename and double-escaped newline. Added `test/test-gt-session-wrapper.sh`; it verifies key write/newline, idempotent re-run, refusal to replace, and invalid-length rejection.
- Audit also found and fixed a literal backslash-n accidentally inserted into the `release.yml` shell command. The wrapper test is now invoked by the tunnel runner test workflow and the repository release test job.
- CI evidence: runner tests on commit `8b28a184884432f2f157c8aaa4d71b875b281f35` passed, including Node (29/29), wrapper syntax + runtime regression, Go tests/vet, and static Linux ARMv7 cross-compile. The subsequent trust-anchor no-clobber change, concurrent regression, ledger refresh and dependency-matrix refresh are included in current head `5ef2691b355c7653263a9a83e81f5dce7515b31e`. Latest current-head Actions (runner tests, package build/security, CodeQL, coverage and parser fuzz) were queued at the last query; no current-head pass is claimed. The previous `8b28a184` runner run passed the earlier serial wrapper test, but it does not validate the newest concurrent-pin regression.
- The earlier commit `74b3b487` had a successful package workflow with all architecture build jobs, including `arm_cortex-a7_neon-vfpv4`; that result predates the later Ed25519 and wrapper changes and is not a package-acceptance result for the current head.
- Current policy boundary remains: no persistent GitHub-hosted Actions session to carry general user traffic. The long-lived `vip-tunnel-v2.yml` was removed; retained Actions are repository CI only. No account login, private repository creation, workflow dispatch, or hosted session was performed.
- Overall acceptance remains **NOT COMPLETE**. Still absent: Device Flow and scoped account client; per-account private-repository provisioning; real HTTP status/polling transport; controlled successor dispatch/renewal; Zirgozar node/profile/load-balancer adapter; LuCI view/RPC/ACL/UCI/procd integration; offline queue/recovery bundle; full namespace/netem fault harness; current package artifact verification; and AC-1304/ISP end-to-end testing.
- A further audit found a TOCTOU race in simultaneous first-time publisher pins. Replaced the `mv -f` trust-anchor write with same-filesystem `ln` no-clobber semantics: only one competing key can win, and a concurrent same-key request is idempotent. Extended `test/test-gt-session-wrapper.sh` to race two different first-time keys and verify exactly one immutable winner. Source patch is in commit `d81c231ce4bb453c0c556ea49a2ee48a28c1d0b4`; concurrent regression is in `fbf648f49313d5ca0412303b834849999052c9ef`. CI for these follow-up commits is not yet confirmed.
