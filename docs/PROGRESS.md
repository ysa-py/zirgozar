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

## Continuation — bounded signer input and branch synchronization — 2026-12-13

- Merged the current PR #14 remote head into the active branch before publishing. Kept its newer release build path (`build/build-amnezia.sh` builds both Go helpers) and removed the redundant standalone helper-build wrapper/calls; the packaging manifest still stages the X25519 helper.
- Fixed a new audit finding: `zgz-gt-auth` previously called `stdin.read('all')` and only then checked the 4 KiB body limit. It now reads at most 4097 bytes, rejecting the extra sentinel byte. The host Ucode integration test includes a 4 MiB input case.
- Fresh pinned-local-Ucode + digest module test: independent HMAC vector and **11 fail-closed cases passed**. Fresh full local suite before documentation-only updates: `sh test/run.sh` exited 0 with **58 summary blocks, 2,131 assertions passed, 0 failed**. It skipped package migration without supplied APK/dist inputs; UCI/jshn; real nft/netlink/kernel validation; dnsmasq; Xray/OpenVPN live checks; and root/network-namespace checks. The split-policy generator used a test-only `nft list tables` stub where kernel validation was unavailable.
- Fresh standalone checks: Node runner **47/47**, package checks **333/333**, kill-switch failure-injection **21/21**, Python compilation, shell parsing and `git diff --check` passed. Go tooling is absent locally. Remote CI for commit `6f36ab9` completed successfully: workflow run [49271808907](https://github.com/ysa-py/zirgozar/actions/runs/49271808907) passed all 30 jobs, including Go race/vet/gofmt, security, live smoke, package migration and all 27 architecture builds; CodeQL, runner tests, coverage and fuzzing also passed. Release was skipped because PR #14 is Draft. No target OpenWrt device, live provider, egress country/IP, DNS/WebRTC end-to-end or client session lifecycle was tested.


## 2026-12-17 follow-up

Implemented and locally verified: provisioning state machine and strict
verification (no false success), duplicate identity refusal, expired token and
refresh-token pair storage, persistent provisioning state directory, stale
lock PID-reuse detection, pending device-code resume, zgz-brain real staged
apply with LKG/rollback, daemon arm selection, complete AmneziaWG preset list,
persistent brain state default. Second audit pass fixed GT-178..GT-184:
persistent worker state flag, per-account duplicate lock, exact workflow run
matching, strict expiry metadata, canonical apply protection, candidate
validation, corrupt-LKG rollback handling, CLI apply gating and lock races.
Remaining gaps from that pass: real GitHub, OpenWrt/QEMU or hardware
verification, per-core adapters, multi-path connectivity manager and
cross-process apply locking (O-107).

## 2026-12-17 post-11ba202 follow-up

Implemented and locally verified: OAuth App device flow with `offline_access`
and real refresh-token rotation (crash journal, both expiries, reauth on
invalid grant, periodic supervised refresh updating `GT_TOKENS_JSON`); strict
workflow verification with unique `operation_id` and pre-dispatch run snapshot;
explicit multi-path GitHub transport with direct/trusted-proxy/VPN/interface and
IPv4/IPv6 paths, scoring/hysteresis/cooldown and failover tests; zgz-brain
staged candidate validation, genuine timed confirmation window with repeated
health checks, persistent pending journal and recovery, parent-permission
preservation, symlink-parent rejection and cross-process `flock` (closes
O-107). Core adapters remain O-102 (not implemented; binaries unavailable), real
GitHub remains O-101, router/QEMU/hardware remains O-104, live paths remain
O-103 partial.

## 2026-12-18 post-b55be7a follow-up

GT-202..GT-207 fixed and locally tested: least-privilege permission preflight;
fail-closed durable provisioning state with fault injection and symlink
rejection; custom branch initialization/reconciliation; visibility policy with
no automatic conversion; observable bounded boot recovery status; legacy brain
state migration (O-108 closed). Multi-account isolation test proves one
repository secret contains only its own account label and token. Real GitHub,
OpenWrt/QEMU/procd/router, live paths, core adapters and security scanners
remain blocked/open exactly as listed in `docs/BUG_LEDGER.md`.

## 2026-12-18 post-fa8615d follow-up

Implemented and locally tested: GitHub App device-flow provider with
`offline_access` only and explicit legacy OAuth compatibility; unified path
transport for device-start/poll and refresh; real Linux `SO_BINDTODEVICE`
interface binding with fail-closed behavior; refresh anti-replay; secret-sync
generation marker with missing-secret repair; permission preflight; two-phase
LKG commit with independent previous baseline; committed/rollback-verified
journal finalization; tampered journal commands rejected; independent recovery
CLI and boot init service; daemon recovery before enabled gates. New finding:
secret update read the public provisioning state with a private-file helper and
always failed; fixed and tested. Core adapters O-102, real GitHub O-101,
OpenWrt/QEMU/hardware O-104/O-112, live paths O-103, secondary provider O-111
and App installation tokens O-109 remain open/partial as recorded in
`docs/BUG_LEDGER.md`.

## 2026-12-18 Version 6.0 pass

Fixed GT-208 (workflow default-branch requirement, managed ownership, all-job
checks, idempotent resume), GT-209 (visibility through Device Flow pending
state), GT-210 (hard recovery timeout via SIGTERM+grace+SIGKILL), GT-211 (real
`zgz-brain` core adapter contract; mock-executable host tests only) and GT-212
(three-identity multi-account harness). No real GitHub, core binary, QEMU,
OpenWrt or router runtime was available; those remain open as listed in
`docs/BUG_LEDGER.md`.
