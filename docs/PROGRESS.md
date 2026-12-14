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

## Current branch continuation — 2026-12-13

- Current checkout at turn start: `arena/bc4b017d-zirgozar`, HEAD `abeeed8cd12af2fbc476bd6654863dd64afa8190`, clean worktree. The checkout is the merged runner-foundation baseline, not the earlier feature branch recorded in historical progress entries.
- Input check: the user-provided DocSend page responded with an email access gate. No email was entered. `vip-cloud-tunnel-main.tar.gz` and the two named MP4s were not found locally, so those exact items could not be freshly inspected. No claim is made about their contents beyond the prior repository records.
- Implemented strict Node reference session opener at `contrib/github-tunnel-proxy/agent/open-seal.mjs`; it validates the v2 envelope, key material, tag, session ID and expiry; added a fixed deterministic vector and failure tests; included the module in syntax checking; documented the router/replay limitations.
- Validation: `cd contrib/github-tunnel-proxy && npm run check && npm test` passed; **26 tests passed, zero failed**.
- A direct `./test/run.sh` invocation returned permission denied because this repository's documented command is `sh test/run.sh` and the script is mode 0644. This was a command invocation mistake, not a project defect; next run the documented command.
- Still blocked/open: full router/client and LuCI feature, real production session and repository provisioning, persistent replay store, policy-compliant external runtime, end-to-end profile tests, blackout fault harness, device acceptance and current-turn input review. Do not represent this patch as full acceptance.
- Broader validation attempt: `sh test/run.sh` exceeded the 180-second command limit (partial output only; suite completion unknown). The output showed missing `ucode` (`ucode: not found`) and downstream dependent failures. Re-running `sh test/test-aether.sh` separately completed with 66 passed / 5 failed; failures include the Aether scan subprocess returning null and generated-config assertions after `ucode` is absent. This is an environment/dependency blocker in this sandbox; no fixes were guessed or test failures suppressed. The complete repository suite is **not green/verified**.
- Updated full-suite result (supersedes the earlier 180-second timeout): the documented command completed in 353 seconds with exit 1. Captured in `/tmp/zirgozar-test-run.log` (temporary, not a repository artifact). The runner-specific suite remains 26/26 green. Repository suite output included failures in `test-core-check.sh` (2; missing `ucode`), `test-backup.sh` (4 restore assertions), `test-health.sh` (7 route-replacement assertions with absent generated files), `test-dns.sh` (5 split-resolver artifacts absent), `test-aether.sh` (5, including unavailable `ucode`), and `test-wan-isp.sh` (4 provider-data assertions). These are not silently marked as passing and were not changed in this tunnel-focused patch. Follow-up needs isolation/reproduction per suite and target/toolchain requirements; full repository suite status is **FAILED in this sandbox**, not green.
- Delivery checkpoint: commit `f87b226` was pushed to the required current branch `arena/bc4b017d-zirgozar`; Draft PR #14 targets `master` at `https://github.com/ysa-py/zirgozar/pull/14`. GitHub checks were still pending/in progress at last query; no remote CI success is claimed in this note. The repository test workflow had reported success in the first PR status response, but the subsequent `gh pr checks` query showed pending runs, so treat CI as pending until a stable completed result is observed.

## PR check failure follow-up — 2026-12-13

- Reviewed the user screenshot against live PR #14 checks. `security / source-security` failed at its Gitleaks step; `ci-summary` then failed because security did not pass and the 30-architecture matrix did not run. The GitHub annotations were generic and Actions logs could not be downloaded (log host returned EOF).
- Reproduced the failure with Gitleaks 8.30.1 on the current tree: the history scan was clean, while the whole-tree scan reported eight known generic-api-key matches in three public Psiphon client keys and five intentionally invalid config-test placeholders. Added narrowly scoped exact fingerprints for only those eight reviewed file/rule/line findings to `.gitleaksignore` and a regression guard in `test/policy.test.mjs`. Gitleaks 8.30.1 history and tree scans now both report no leaks locally. Also removed the encoded deterministic test private scalar literal by deriving it at runtime.
- Local Tunnel syntax/tests remain 26/26 passing. The PR run after this change is needed to confirm the remote security check and matrix now pass.

## Autonomous continuation — command protocol hardening — 2026-12-13

- Retrieved `vip-cloud-tunnel-main.zip` from the connected Dropbox workspace after the previous local search failed. ZIP size is 28,566 bytes; SHA-256 `ad689f61b0ce2a0fdb1c7ac62fd83363aa8dcdd3b0084bd409da0a6a2599aadd`. Confirmed the archive contains the long-lived GitHub Actions tunnel workflow; did not execute it because the policy review prohibits using GitHub-hosted Actions as a user-traffic tunnel. Dropbox searches found no MP4 recording files; the two recordings remain unreviewed.
- Implemented `agent/command-auth.mjs`: strict HMAC authentication over method, exact route, request ID, expiry and exact request body digest; strict key/signature format; 60-second maximum command lifetime; bounded, mode-0600 crash-persistent replay journal in a mode-0700 directory; atomic replacement/fsync; fail-closed handling for malformed, loose-permission, or non-regular state.
- Integrated the authenticated protocol into the runner and removed the bearer-token command contract. Extracted a testable HTTP command handler in `agent/command-server.mjs`; `/x` and `/x/stop` now require signed POST commands, have body/rate limits, reserve request IDs durably before execution, and return cached responses on retries. No bearer fallback exists.
- Added cryptographic unit tests and real loopback HTTP integration tests covering valid signing, method/path/body tampering, wrong key, expiration, replay after handler restart, cached idempotency, malformed journal and unsafe permissions.
- Validation: `cd contrib/github-tunnel-proxy && npm run check && npm test` passed **34/34**; `git diff --check` and LuCI menu/ACL JSON parsing passed. This tests a local Node HTTP endpoint; it is not OpenWrt/client interoperability or a live data-plane test.
- Explicit residual blockers: no router-side X25519/HMAC client or durable client nonce store; no LuCI/RPC/ACL/UCI/procd/node-profile integration; session replay across router restart remains unimplemented; request and status payloads are still visible to an intermediary terminating outer TLS; default `/tmp/gt` journal is ephemeral across host replacement; no compliant external runtime was provisioned; no hardware/ISP E2E test. Hosted GitHub user-traffic tunneling remains prohibited. Overall acceptance remains **NOT COMPLETE**.

## Full-suite diagnostics and independently fixed regressions — 2026-12-13

- Re-ran `sh test/run.sh` after aligning this checkout with the pushed PR head and applying the two fixes below. It completed in 353 seconds with exit 1. Remaining failures: `test-core-check.sh` 2, `test-dns.sh` 5, `test-aether.sh` 5, and `test-wan-isp.sh` 4. The missing `ucode` runtime is directly reported by the failing core/Aether tests and is required for the DNS/WAN-ISP JSON processing paths. No `test-backup.sh` or `test-health.sh` failures remain. Full log: `/tmp/zirgozar-test-run-final.log` (temporary, not a repository artifact).
- Isolated two environment-independent issues and fixed them: `free_bytes()` used AWK's default formatting, which produced scientific notation on a large host filesystem and broke shell arithmetic in restore. It now prints an integer decimal, with a regression check using a 3,000,000,000-KiB fake filesystem. `test/test-health.sh` did not create the client-core executable required by `zgz-connect`, so its route-replacement assertions exited before exercising selection; added an executable test stand-in.
- After these fixes, `sh test/test-backup.sh` passed **29/29**, `sh test/test-health.sh` passed **25/25**. Those suites also pass in the final full-suite rerun.
- Tunnel runner checks after these changes: `npm run check && npm test` passed **34/34**, including live loopback HTTP HMAC, rate-limit and replay/idempotency tests. Full feature acceptance remains incomplete.

## Continuation — durable replay reservation verification — 2026-12-13

- Re-reviewed the supplied recordings using sampled frames already extracted locally. The samples show session setup, a "Session ready — not connected" screen, country selection and subsequent IP-check pages; one screen labels traffic "Unprotected". This is only a partial visual sample and is not proof of an operational tunnel or complete review of either recording. No login, OAuth consent, or service provisioning was performed.
- Found a durability gap in the runner command replay journal: directory `fsync` errors were swallowed after atomic rename, allowing a command to be acknowledged even though the reservation's directory entry might not survive a crash. Changed persistence to propagate directory-open/fsync failures, failing closed. Added a regression that injects directory `fsync` EIO and verifies the reservation is not acknowledged and any visible reservation remains spent on reload.
- Validation: `npm run check && npm test` passed; full runner suite **35/35**. The focused auth/HTTP endpoint subset passed **8/8**; `git diff --check` passed. The full repository suite has not been rerun for this change; its previous run remains failed as documented. The code and documentation changes from this continuation are committed and pushed to the existing branch (no branch change).
- The previous local full repository run remains failed (exit 1) for missing `ucode`-dependent core, DNS, Aether and WAN ISP checks. In contrast, GitHub Actions for implementation commit `7e8cad0c32640213ec412fb6bcf65811a8f2a530` completed successfully: runner tests, full repository test job, security/source scan, coverage, fuzzing, live Xray smoke, and all 27 architecture builds passed; release was skipped. This is CI evidence, not router or production tunnel acceptance.
- PR #14 remains open and Draft. Overall feature remains **NOT COMPLETE**: the client-side integration, LuCI/RPC/ACL/UCI/procd packaging, privacy/confidentiality design, provider-compliant deployment, and OpenWrt/hardware E2E acceptance are still open.

## Continuation — HMAC protocol interoperability contract — 2026-12-13

- Added a deterministic command-MAC test vector using a 32-byte test key constructed at runtime, fixed request bytes, ID and expiry. The expected MAC was calculated independently with Python's standard-library HMAC/SHA-256; the test checks exact signature bytes and successful verification.
- Documented canonical signed bytes and request headers in the runner README to support an eventual independent router implementation. This is protocol-contract hardening, not an OpenWrt client or real tunnel implementation.
- Validation: `cd contrib/github-tunnel-proxy && npm run check && npm test` passed **36/36**.
- The supplied workspace initially had the cumulative patch as uncommitted files at the declared base. I byte-compared all 561 tracked files against remote branch `200db5f` (no missing files; only the README and these additive test/ledger edits differed), then fast-forwarded the current branch reference and index without changing working-tree contents. No branch switch, force-push, or destructive file operation occurred; Dropbox assets remain untracked and preserved.
- Overall acceptance is still **NOT COMPLETE**; missing router-side implementation, supported runtime, external policy gate, and hardware/device validation cannot be manufactured from local tests.
- Re-ran the complete local `sh test/run.sh` after adding the vector. It again exited 1 after about 320 seconds; `ucode` is not installed in this sandbox, and the remaining cascaded failures include core-check and Aether scan/config assertions. GitHub's full repository test workflow passed for the preceding remote implementation head; this local failure is not presented as a passing run.

## Continuation — OpenWrt HMAC signer primitive — 2026-12-13

- Implemented `package/zirgozar/files/zgz-gt-auth`, a Ucode command-signing helper that reads a canonical 32-byte base64url key from a protected file, accepts an exact request body on stdin, validates method route/request ID/expiry/body limits, computes HMAC-SHA256 using the standard ipad/opad construction and outputs only request ID, expiry and signature. It rejects symlink key files, group/world-readable key files, and group/world-writable containing directories.
- Added the `ucode-mod-digest` package dependency and included the helper in both package script manifests. The helper relies on core base64 functions rather than adding a `struct` package dependency. Added a Python/ucode integration test using an independently computed HMAC vector plus eight fail-closed cases. The main CI now installs `libmd-dev`, builds the pinned Ucode digest module, and executes the test.
- Checks: runner syntax/tests **36/36** passed; package-install tests **17/17** passed; rpcd packaging checks passed; `test/test-package.sh` **331/331** passed; Python compile, script-list parity, and `git diff --check` passed. Local runtime remains unavailable because this sandbox lacks `ucode`. GitHub Actions on commit `2590017` successfully compiled the shipped Ucode and ran the independent Python HMAC signer vector (including fail-closed cases). This verifies the pinned CI Ucode build, not an actual OpenWrt router/device.
- CI exposed and fixed a related test regression: the shell syntax loop tried `sh -n` on the newly shipped Ucode helper. Added `zgz-gt-auth` to that test's Ucode exclusion; package test passed locally (**331/331**) and the final full GitHub Actions run `49144332725` passed test, security, coverage, fuzz, live-smoke, CI summary and all architecture package builds. Release was correctly skipped for the draft PR.
- Remaining incomplete: this is only a signer primitive. No caller persists/dispatches router requests, no X25519/AES-GCM router opener or durable session manager exists, and the helper does not establish network connectivity. External persistent service provisioning remains blocked by provider policy; device/hardware acceptance is unavailable.

## Continuation — OpenWrt v2 envelope crypto primitive — 2026-12-13

- Added a Go standard-library-only helper under `tools/gtcrypto`: `keygen` persists a fresh X25519 private key in a protected file and prints only the public key; `open` validates the v2 envelope (canonical encodings, exact version/algorithm/session binding, X25519/HKDF-SHA256/AES-256-GCM tag, expiry and command key), writes the payload without `commandKey` and the separate command key to atomic mode-0600 files, and emits only nonsecret metadata.
- Added a fixed envelope vector generated independently with Node.js `crypto`, plus Go tests for tampering, wrong session, expiry, shape, canonical encoding and safe file permissions. Updated cross-build/package staging for the existing supported OpenWrt architecture matrix and added package assertions that the opener is installed/executable. Added `ucode-mod-digest` to the standalone release dependency manifest to match the SDK package dependency.
- Local Go remains unavailable, so final verification was delegated to GitHub Actions: run `49159787689` passed Go race tests, `go vet`, package migration checks, and APK/IPK builds for the supported OpenWrt architecture matrix; source-security, runner tests, fuzzing, coverage, live smoke and CI summary also passed. The release job was skipped because the PR is draft. No network fetcher, durable replay manager, command dispatcher, OAuth/account integration or Xray/data-plane client is part of this primitive.
- Provider policy remains a hard deployment gate: GitHub-hosted Actions must not be used as a persistent user-traffic tunnel. No alternative approved runtime, account authorization, billing approval or router hardware is available here, so production E2E cannot be honestly completed in this environment.

## Continuation — ZIP protocol audit and parser hardening — 2026-12-13

- Current branch is `arena/bc4b017d-zirgozar`, at baseline HEAD `295c679005e61fdc08e1c829c5d0c418d2b027c0`; PR #14 remains open/Draft. The user's `dropbox/` files are preserved and remain untracked.
- Re-enumerated and SHA-256 checked `dropbox/vip-cloud-tunnel-main.zip` in place: 28,566 bytes, archive digest `ad689f61b0ce2a0fdb1c7ac62fd83363aa8dcdd3b0084bd409da0a6a2599aadd`. Confirmed seven source files and no licence/manifest/tests/router client. Reviewed the archived workflow's `contents: write`, `ubuntu-latest`, manual dispatch, `node agent/gt-agent.mjs`, 345-minute timeout, 335-minute keep-alive and repository slot secrets. It was not dispatched.
- Hardened Go and Node reference openers to reject duplicate JSON keys recursively and cap nesting, avoiding differing last-key-wins interpretation of authenticated payloads. Added Go and Node regression cases. Updated provider-risk docs to remove a stale bearer-token warning superseded by the HMAC protocol, and updated the source audit/bug ledger/decisions.
- Local validation: `cd contrib/github-tunnel-proxy && npm run check && npm test` passed **36/36**; `git diff --check` passed. Go is not installed locally; GitHub Actions run `49166498998` passed Go formatting, Go race tests/vet, repository tests, security, coverage, fuzzing, live smoke, and all 27 architecture builds. Release was skipped because PR #14 is Draft. No live session, network test, account operation, OpenWrt hardware test or end-to-end claim was made.
- Multi-account auto-round-robin was not implemented: policy forbids using account rotation to extend compute, evade quota/rate limits/enforcement, or keep this disallowed hosted tunnel running. Safe usage must stop on limits and follow reset/provider terms; no scheduler should fail over to another account to defeat a limit.
- Current feature remains **NOT COMPLETE**: no integrated router client/session lifecycle, account/OAuth management, private repo provisioning, LuCI/RPC/UCI/procd adapter, compliant host, or device end-to-end test. See GT-101..GT-114 and new GT-136.
- Follow-up boundary audit found and fixed a Go/Node off-by-one in permitted JSON container depth. Both now allow the same maximum of 64 nested containers and reject escaped duplicate-key aliases (for example `a` versus `\u0061`); added exact-boundary tests. Local Node suite remains 36/36; latest Go CI is still required for this follow-up.
- A focused OpenWrt audit found that the legacy iptables kill-switch called best-effort `ipt6()` which discarded failures; required IPv6 block/DNS rules could be absent while setup returned success, and status checked only the IPv4 chain. Changed required IPv6 operations to checked calls, fail before tearing down existing rules if `ip6tables` is missing, clean partial IPv6 rules while retaining the IPv4 guard, require IPv6 chain/jumps for a protected status, and preserve the prior firewall backend until replacement succeeds. The standalone firewall failure-injection test passed 6/6, `sh test/test-package.sh` passed 332/332, and warning-policy checks passed. Full nft ruleset test skipped locally because nft is not installed; remote CI is required.

## Continuation — command boundary and status audit — 2026-12-13

- Refetched PR #14's live head `04d2fd2ce5308b9dd209d11faf4e3618b9803e66`; confirmed open/Draft. The workspace initially lacked five PR-head build integration changes for `zgz-gt-crypto`; restored those exact versions from the fetched PR tree and compared all **568** PR-head files against the worktree (zero content mismatches). Fast-forwarded the existing branch pointer to that PR head without switching branches; Dropbox assets were excluded and preserved.
- Fixed a verified command-boundary gap: the POST handler previously used replacement-decoding UTF-8 and permissive `JSON.parse`. Added strict UTF-8, duplicate/escaped-key rejection, scalar-surrogate validation, a 64-container depth limit, and closed schemas. Authenticated replays and malformed signed attempts now count against the 20/minute limit.
- Fixed a replay-journal uncertainty flaw: after rename succeeded but directory fsync failed, the same process could discard its reservation and accept the request ID again. The guard now poisons itself on uncertain persistence. Added a private exclusive lifetime lock with dead-PID recovery to prevent stale-snapshot overwrites by concurrent guard instances on one local filesystem; network-filesystem locking semantics are not claimed.
- Fixed kill-switch status checks: iptables now verifies per-LAN jumps, terminal drops for active proxy/block modes, and strict-DNS port drops on both families. Follow-up inspection found nft status still accepted an empty hooked chain; it now requires the forward hook, configured LAN interface guard(s), applicable terminal drop, and strict-DNS port rules. The expanded failure-injection test is 21/21 and covers fallback to a surviving iptables guard during an incomplete nft replacement; real nftables/netlink validation remains blocked by sandbox permissions.
- Local verification after these edits: runner `npm run check && npm test` **44/44** (includes real child-process lock contention, lock-write cleanup, close-fsync failure, and parent-symlink tests); `sh test/test-killswitch-iptables.sh` **21/21**; `sh test/test-package.sh` **332/332**; CI audit **10/10**; warning policy passed; shell syntax checks and `git diff --check` passed. `test/test-rules.sh` with `/usr/sbin` added to PATH reached nft but **74 passed / 27 failed** because the sandbox denies netlink initialization (`Operation not permitted`); these are not counted as ruleset validation. A further full `sh test/run.sh` attempt exited **1** after 356 seconds. Confirmed failure buckets: `test/test-core-check.sh` 48/50, `test/test-dns.sh` 101/106, `test/test-aether.sh` 66/71, and `test/test-wan-isp.sh` 2/6; missing `ucode` is explicit in the log and affects tests that invoke Ucode parsing, but the suite did not isolate every failure to that cause. Many hardware/live tests were skipped for missing Xray, dnsmasq, root/network namespaces, or OpenWrt tools. Go and ucode binaries are absent locally. Full-run log is `/tmp/zirgozar-audit-test-run.log` (temporary, not a deliverable).
- These changes are uncommitted and have no fresh remote CI result yet. The earlier successful workflow applies only to PR head `04d2fd2`, before these local edits. The user-owned `dropbox/` directory was later populated by the prior continuation; it is left untouched in this continuation. Remaining blockers: no OpenWrt tunnel client/session lifecycle/LuCI/RPC/procd integration; request bodies are authenticated but not encrypted end-to-end for a TLS-terminating relay; no router/hardware/Iran-ISP E2E evidence; no hosted Actions account rotation or persistent user-traffic tunnel will be implemented under Decision #32 / provider policy.

## Corrected recording review and latest local checks — 2026-12-13

- Correction to the earlier note that the two MP4 recordings were unavailable/unreviewed: both files and extracted sample frames are now present under `dropbox/`. This continuation reviewed a limited set of sampled frames, not complete playback or complete frame-by-frame analysis. The `dropbox/` directory is left untouched now; no cleanup, renaming, or other file operation was made in it.
- In one recording, a sampled browser page (NordVPN IP-check page) displays `23.98.140.80`, United States — Texas, San Antonio, ISP Microsoft Azure; the phone status bar shows a VPN icon. In the other, sampled app frames show the selected exit as Sweden via VPN Gate, a cloud session server in United States — San Antonio, and a session screen showing 251 ms delay while “Clean IPs” is `—`. Because these are separate recordings and are not synchronized/correlated, this is a **possible egress-country mismatch**, not proof of a defect or success. The captures do not establish a clean pre-tunnel baseline, exact route, DNS/WebRTC behavior, or that the displayed browser query shares the same session. Added GT-142 to track the evidence and required validation.
- The archive's optional Cloudflare Worker setting is shown as not configured in one sampled frame; the UI describes it as optional. This screenshot alone does not establish whether relays were ready, and no setup or account action was taken.
- Fresh local checks against the current uncommitted worktree: `cd contrib/github-tunnel-proxy && npm run check && npm test` **44/44 passed**; `sh test/test-killswitch-iptables.sh` **21/21 passed**; `sh test/test-package.sh` **332/332 passed**; `git diff --check` passed; the LuCI ACL JSON parsed successfully. These are local tests only. The nft/kernel ruleset test has not been validated on a privileged target, and no new remote CI result was obtained.
- Re-ran the full `sh test/run.sh` suite against this exact worktree: **exit 1 after 360.7 seconds**. Failure buckets observed: `test/test-dns.sh` **101 passed / 5 failed** (split-resolver artifacts were empty because the `ucode` translator/runtime is unavailable); `test/test-aether.sh` **66/5** (Aether scan subprocess returned null, then generated config/timeout assertions failed); `test/test-wan-isp.sh` **2/4** (provider fixtures/parsing outputs did not match expectations). The log also explicitly reports `ucode: not found`; these failures are not reclassified as passes, nor is every individual assertion attributed solely to missing `ucode` without further isolation. The complete temporary log is `/tmp/zirgozar-current-test-run.log`. Other observed local suite sections passed or skipped; this does not make the repository suite green.
- GitHub state was queried without triggering or modifying a workflow: PR #14 remains open and Draft at remote head `04d2fd2ce5308b9dd209d11faf4e3618b9803e66`. The latest listed remote runs for that committed head (runner tests, package build/release workflow, CodeQL, parser fuzzing, coverage) report success; they predate these uncommitted worktree changes and do not validate them.
- Worktree changes remain uncommitted. Overall project acceptance remains **NOT COMPLETE**; router/client integration, privacy boundary, provider-compliant runtime, actual exit-country verification, and device acceptance are unresolved.

## Full local suite recovery — 2026-12-13

- Followed the previous suite failure to its environmental causes instead of treating the initial failures as product defects. Built the repository CI-pinned Ucode source revision `20eb2ca94a87ffdcc1515aa9b3a974d349addc6a` under `/tmp` (using json-c 0.18); the local build intentionally omitted the optional Ucode digest module. Nothing from these temporary tool builds was added to the repository.
- Aether and WAN ISP tests then passed individually: `test/test-aether.sh` **70/70**, `test/test-wan-isp.sh` **6/6**. The DNS split-policy failures had a separate test-harness cause: when nft was absent from PATH or its `list tables` call failed under sandbox netlink restrictions, the firewall selector returned `none`, so split DNS was not rendered. Added a scoped `nft` test stub that reports `list tables` only for selecting the generated-rules path, fails other commands, and explicitly skips real nft parsing/netlink checks. It is not treated as a firewall implementation or real-kernel test. `test/test-dns.sh` now passes **106/106** with the pinned Ucode runtime and these real-vs-stub skips clearly printed.
- Re-ran `sh test/run.sh` with that temporary pinned Ucode runtime after refining the nft capability stub and fixing a real release-manifest mismatch: **explicit exit 0, no suite failure**, after about 411 seconds. Latest full log: `/tmp/zirgozar-final-suite-confirm.log` (temporary). The run still skipped checks requiring OpenWrt `uci`/`jshn`, a usable nft/kernel path, privileged network namespaces, dnsmasq, Xray, OpenVPN, package migration artifacts, and live network/kernel behavior. Therefore this is a green repository test harness run, **not** complete device, firewall-kernel, live-network, or tunnel acceptance.
- Built the CI-pinned Ucode revision plus a host-only digest plugin from the required upstream libmd SHA sources at commit `d4296223222fb7f58dbcb05c3616c461f166a46b` under `/tmp`; this was not a full OpenWrt libmd package build. Then reran the full suite after hardening signer path validation. `sh test/run.sh` with `RIG_UCODE_MODULE_DIR` set returned **exit 0**, terminal marker `no suite returned failure`, **2,131 passed assertions / 0 failed** across 58 summary blocks. The integrated `zgz-gt-auth` HMAC vector plus **10 fail-closed cases** (including ancestor symlink and `..` path rejection) passed. Latest logs: `/tmp/zirgozar-final-suite-hardened.log` and captured exit `/tmp/zirgozar-final-suite-hardened.exit`. Remaining skips were explicit: Xray/OpenVPN/dnsmasq, OpenWrt package-manager artifacts, and usable privileged nft/network-namespace support. This is a green local harness, not device or live-firewall acceptance.
- A subsequent standalone `test/test-dns.sh` on the latest files returned **exit 0, 106/106**; `sh test/test-package.sh` returned **exit 0, 332/332**; static checks passed. The direct privileged firewall packet harness returned **77** with the explicit local skip because the namespace lacks the dummy link capability.
- Fresh companion checks on the same worktree: runner syntax/tests **44/44**, kill-switch failure injection **21/21**, package tests **332/332**, ACL JSON parse, shell/Python syntax for the revised DNS harness, and `git diff --check` all passed. A genuine packaging mismatch was found and fixed: `package/zirgozar/Makefile` included `zgz-gt-auth`, but `build/packages.inc.sh` did not; the release manifest now includes it, and the full package suite verifies parity.
- As root, `nft list tables` worked, but `nft --check` failed with kernel `Operation not supported`; the isolated packet harness could not create its dummy link (`Unknown device type`). The DNS test now probes for usable nft/netlink support first and uses its explicit test-only selection stub when unsupported. Local integration setup failures for `Operation not permitted`/`Operation not supported`/missing dummy driver become skips; CI remains strict. Directly invoking the packet harness with the generated ruleset returned the expected local skip code **77**, rather than claiming a live-firewall pass.
- Built the CI-pinned Ucode revision with a host-only digest plugin from upstream libmd sources under `/tmp` and ran `test/test-gt-auth-ucode.py` against that real Ucode interpreter/module. The independent MAC vector plus **10 fail-closed cases passed**, including ancestor-symlink and path-traversal rejection. `test/run.sh` now invokes this integration check whenever `RIG_UCODE_MODULE_DIR` is provided (and fails if that variable is set without `ucode`); the release workflow's existing direct vector step remains unchanged. This validates the signer on the local host build, not on an OpenWrt device.
- No remote workflow was dispatched; PR #14's existing successful remote checks still apply only to committed head `04d2fd2`, not these local changes.
- Overall acceptance remains **NOT COMPLETE**. No integrated router session client, supported external host for real user traffic, live selected-country verification, real nft/netlink validation, or target-device test was produced. `dropbox/` was not touched in this continuation.

## Follow-up audit and packaging correction — 2026-12-13

- Continued line-by-line review of the new Go envelope helper and its package path. Found that the package Makefile expected `prebuilt/<arch>/zgz-gt-crypto`, but the APK/IPK builder scripts and architecture CI never created or staged this binary. Added `build/build-gtcrypto.sh` with the existing OpenWrt architecture mapping; both package builders and release architecture CI now cross-compile it, and `stage_zgz` installs it executable. Added `ucode-mod-digest` to release package dependencies, matching the OpenWrt Makefile because `zgz-gt-auth` imports the digest module.
- Fixed a protocol parser mismatch found in Go's JSON behavior: `encoding/json` accepts lone escaped UTF-16 surrogates by converting them to U+FFFD, unlike the strict JavaScript parser. The Go helper now validates Unicode scalar escapes before tokenization; test cases cover lone high/low surrogates, malformed pairs, and a valid pair.
- Fresh checks: `cd contrib/github-tunnel-proxy && npm run check && npm test` **44/44 passed**; `sh test/test-package.sh` **333/333 passed**; shell syntax for package/build scripts, Python test syntax, and `git diff --check` passed.
- **UNVERIFIED:** this sandbox has no `go` or `gofmt`; therefore the new Go parser/tests and actual Go package build/cross-compilation were not run locally. No fresh CI was dispatched. The long full repository suite was not rerun in this follow-up; its previously recorded local result predates these latest build-script/parser edits. No OpenWrt device, real provider path, router lifecycle, or end-to-end session was tested. Changes remain uncommitted pending Go CI/verification; overall acceptance remains **NOT COMPLETE**.

## Concurrency and HTTP boundary follow-up — 2026-12-13

- A further exit-broker audit found stale-generation races: stop/re-request could overlap provider startup, especially parallel VPN Gate lanes, and the supervisor could restart a slot based on pre-stop health results. Captured generations now flow through provider setup; VPN Gate lane resources are registered before blocking startup commands; stop marks the slot as stopping, drains the in-flight operation, tears down pending resources and only then frees the slot. Supervisor results are discarded if the slot changed while probes were in flight. Added mocked deterministic regressions for cancel during pinned-binary fetch and cancel during held OpenVPN startup; neither is a live VPN test.
- The command handler had a bounded body size but no per-request body deadline. Added a 15-second default deadline, 408 and connection close on slow bodies, close behavior for oversized requests, and explicit headers/request/keep-alive/socket limits on the loopback status server. A real loopback HTTP test verifies the slow-body deadline.
- Fresh runner checks: `cd contrib/github-tunnel-proxy && npm run check && npm test` **47/47 passed**. Previous fresh packaging test was **333/333**; it was not rerun after these runner-only changes. `git diff --check` is still required at final verification.
- These runner tests use local fake providers and local HTTP sockets only. Go tests/build remain UNVERIFIED (no Go toolchain). No live provider, target OpenWrt, Xray data plane, router client/session lifecycle, relay confidentiality, or selected-country/DNS/WebRTC E2E acceptance is established. The Actions user-traffic deployment remains blocked by documented policy; no quota/rate-limit evasion is added.
- Fixed another audit finding: `zgz-gt-auth` previously used `stdin.read('all')` and checked the 4 KiB limit only afterward. It now reads at most 4097 bytes before rejecting; the host Ucode regression includes a 4 MiB input. Fresh pinned-local-Ucode + digest-module vector run passed the independent MAC vector and **11 fail-closed cases**.
- Fresh final `sh test/run.sh` against the then-current worktree: **exit 0**, **58 summary blocks, 2,132 assertions passed, 0 failed**. It explicitly skipped package-manager migration (APK/dist tools not supplied), UCI/jshn routing persistence, real nft/netlink/kernel validation, dnsmasq resolver tests, and Xray/OpenVPN-dependent integration. The nft split-policy path used the already documented test-only selection stub because kernel/netlink validation is unavailable here. Full log: `/tmp/zirgozar-20261213-final-suite.log` (temporary). The run preceded only documentation edits; source changes, including bounded signer stdin, were in the tested snapshot.
- Fresh standalone runs after the race/HTTP changes: runner **47/47**, package checks **333/333**, kill-switch failure injection **21/21**, shell/Python syntax and `git diff --check` passed. Actual package construction remains unverified because Go is unavailable locally. These local tests do not upgrade project acceptance; no fresh remote CI or target-device/E2E result exists.
