# Zirgozar / GitHub Tunnel — forensic audit

Date: 2026-12-16 UTC. Branch: `arena/49ca3e6a-zirgozar`. Baseline: `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a` (clean on entry). This is an evidence ledger, not a release certification. “Source-verified” means inspected; “tested” means an actual command completed. Baseline file line numbers below are retained to make findings reproducible; line numbers may change after fixes.

## Executive result

The feature inventory, GitHub provisioning helper and LuCI/RPC, optional Rust brain, last-known-good shell fallback, doctor diagnostics, package/release gates, and standalone installer were implemented and tested locally. The full shell and npm suites passed. No push, PR modification, remote CI run, live GitHub consent/provisioning, physical device or ISP test occurred. The new GitHub Actions workflow verifies only the managed dry-run job and named step: it neither verifies an App user token nor demonstrates an actual tunnel. Rust is an optional separate package, disabled by default; shell fallback remains available.

## Baseline and preservation

| Area | Evidence | Remaining boundary |
|---|---|---|
| Git identity | `gh repo view ysa-py/zirgozar`: fork of `dreamboxone/zirgozar`; both report AGPL-3.0. Local HEAD and remote master at baseline `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`; upstream master at `3cbfa9f53ce6dab002e98e6ff7471a059e3c7b62` when inspected. GitHub compare: fork ahead 168, behind 161, merge base `2c97b303259cf0332a67805ca11684a4f2f4c8f8`. | The checkout started shallow (one commit); the reviewed warning-policy Git object was fetched explicitly. No unreviewed upstream import. PR #20 belongs to different head `arena/4a7a403c-zirgozar`, SHA `7d042176ca9d0fa328fe056b284688211c177237`; it was not modified. |
| Feature inventory | `python3 compat/inventory.py --check` exit 0. Manifest records 595 tracked paths, 26 public RPC methods, 22 backend/client handlers, 22 LuCI routes, 20 view files, 196 main UCI names, 28 rotation UCI names, 43 package helper paths, 32 Tunnel scripts, 11 workflows. The current commit has no removed tracked paths/interfaces. | Static evidence, not semantic proof of every core/protocol/translation or every external package dependency. |
| License / provenance | Local `LICENSE` SHA-256 `0d96a4ff68ad6d4b6f1f30f713b18d5184912ba8dd389f86aa7710db079abcb0`. No Tachyon source or binary was copied, bundled, patched, decompiled or run. `Dushnilin/tachyon` `1cf719846797581ced59be32075c5b3ded6c4a1b`: GPL-2.0-only license SHA-256 `8177f97513213526df2cf6184d8ff986c675afb514d4e68a404010521b880643`; `Dushnilin/tachyon-core` `382168ec067ff2c57f245a65da9db0c3ac64e0ca`: proprietary binary terms SHA-256 `44e09d6a751026f346a3593ec4512ceba227bcc373ca638fe16633a744850db1`; v0.1.2 GPL-3.0 SHA-256 `3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986`, v0.1.3 binary terms same as current. | The optional Rust helper does not import Tachyon. Go `x/crypto` v0.33.0 and `x/sys` v0.30.0 are vendored (BSD-3-Clause); licenses are shipped in the main package. Source provenance for third-party fixture/test data has not been independently re-audited. |
| Existing PR / CI | `gh pr checks 20`, `gh run view 49569925346` and jobs `49830341220`/`49830341320`: older PR failed LuCI coverage, release empty config choices and source-security warnings; runner/CodeQL/fuzz/Go were reported passing. The historical job log archive could not be fetched. | No current-branch GitHub CI run, release signing or publication; PR #20 remains untouched. |

## Findings and disposition

IDs are stable. Severity applies to the code paths examined, not a deployed router. Owner: Arena / Zirgozar maintainers.

| ID | Baseline location | Severity / root cause | Impact | Implemented fix and evidence | Status |
|---|---|---|---|---|---|
| GT-001 | `contrib/github-tunnel-proxy/test/backend-luci.test.mjs:633-635` | Medium: exact post-process timestamp compared to stored second | CI flake on second boundary | `Date.now()` bounds before/after; reproduced mismatch `1797346810` vs `1797346811`, then 100 patched iterations passed; full npm passed. | Closed locally; no remote rerun |
| GT-002 | `package/zirgozar/files/luci.zirgozar:2234-2270` | High: local token save disconnected from GitHub provisioning | Stored token previously looked connected | Go GitHub App device flow, queue, detached procd worker, RPC/UI `github-*` methods, explicit identity, file/secret/variable/workflow/run verification. Node and Go mocked end-to-end tests. | Closed for mocked flows; real consent/API untested |
| GT-003 | `contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh:296-349`; regression tests in `contrib/github-tunnel-proxy/test/rotate-hardening.test.mjs` | High: legacy credential exposure through `git -c http.extraheader` on older Git | Git argv/process-list exposure | Git must successfully support `GIT_CONFIG_COUNT`; older Git fails before clone/push. Authorization is supplied only through temporary Git environment config. | FIXED IN SOURCE; latest Runner CI pending. No unsafe `-c` fallback remains. |
| GT-004 | `contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh`; regression tests in `contrib/github-tunnel-proxy/test/rotate-hardening.test.mjs` | High: broad staging and blind overwrite of user-owned repository files | Unrelated files could be staged or managed paths could overwrite user work | Exact two-file allowlist, safe directory/symlink checks, non-identical existing target refusal, and only two explicit Git add paths. | FIXED IN SOURCE; latest Runner CI pending. |
| GT-005 | `package/zirgozar/files/luci.zirgozar:2254-2266` | Medium: token presence represented success | Revoked/wrong-owner credentials could appear usable | Separate account and job states: stored, identity-verified, reauthorization, provisioned, run-verified; App revocation marks reauthorization; UI keeps statuses separate and explicitly states workflow verification is not tunnel health. Mocked invalid/revoked/expiry/duplicate-label tests. | Closed locally; live GitHub untested |
| GT-006 | `package/zirgozar/files/luci.zirgozar:1571-1593` | Medium: immediate-PID-only timeout and predictable capture temp | RPC could wait on descendants or expose a race | Private `mktemp -d`, process-group `setsid` or `/proc` descendant fallback, TERM/KILL, exit 124, exit propagation and cleanup. Tests cover process descendants, no `setsid`, capture exit and doctor validation. | Closed locally; interrupt race untested |
| GT-007 | `contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh:330-367` | High: no workflow postconditions | CLI exit misrepresented end-to-end health | Go checks managed workflow registration, secret existence, rotation variable when enabled, dispatch, run/job status and named managed step; handles 404-pending, failure and retry. Workflow explicitly uses built-in token, dry-run, no App-token validation or tunnel claim. | Closed for managed verification; live empty-repo behavior and actual tunnel not verified |
| GT-008 | `.github/workflows/test-github-tunnel-runner.yml:3-10` | Medium: path filters omitted router/UI/package | Relevant changes could bypass targeted CI | Paths now include backend, ACL/UI, package, Go and managed workflow; Rust workflow includes shell/package integration paths; native `actionlint` passes. | Closed locally; CI not run |
| GT-009 | `tools/gtcrypto/provision.go` (current-branch review) | High: authorized connect job could restart OAuth after provisioning failure | Repeated device codes and lost continuation | Durable identity flag, stage preservation on retry, pending OAuth token persistence across identity failure, token mirroring recovery, and reconnect handling for App jobs. Mocked tests verify no second device code and safe redaction. | Closed locally; live OAuth untested |
| GT-010 | `tools/gtcrypto/provision.go` (current-branch review) | High: failed dispatch persisted a timestamp before POST and retries only listed runs | Failed POST could be misattributed to an unrelated manual run or never resent | Public request ID in managed `run-name`; exact title/branch/event correlation, explicit 4xx resend, ambiguous network/5xx lookup then resend after 30 seconds, accepted dispatch never resent while indexing, and per-job default branch. Mocked unrelated/429/503 tests. | Closed locally; live Actions untested |
| GT-011 | `tools/gtcrypto/provision.go`, `store.go`, LuCI GitHub view (current-branch review) | Medium: existing PAT secret returned a permanent failure | Safe preservation had no acknowledgment/retry path | Explicit administrator retry acknowledges an existing secret without overwrite; UI explains that GitHub cannot reveal contents; forced label/mode dry-run detects a missing PAT label even when cooling or absent from an implicit ring. Own-property lookups prevent `constructor`-like labels from appearing to have a token or failure streak they do not own. | Closed locally; real secret untested |
| GT-012 | `tools/gtcrypto/cli.go`, `package/zirgozar/files/luci.zirgozar` (current-branch review) | Medium: removal could silently ignore helper failure; refresh could clobber reconnect | Account state or token could remain inconsistent | Go prevalidates private removal paths; RPC reports disconnect failure before deleting the token; refresh preserves active OAuth and restores missing mirrors. Mocked tests. | Closed locally; device untested |

## Implemented product changes

- GitHub: Go helper with device OAuth and refresh, durable per-label queue/account/job state, explicit opt-in for auto-provision and rotation, managed file allowlist/conditional SHA, Actions secret/variable/workflow/run verification, detached procd worker, LuCI status/actions/settings, and manual-token compatibility. GitHub App registration and its repository permissions still require owner setup; no private key or client secret is stored in LuCI. Public client ID is not a credential.
- Offline diagnostics/LKG: bounded shell `zgz-lkg` snapshots `best.json`, `best.meta` and `bridge.json`, checks 180-second failure threshold and one-shot restore, refuses symlink/writable/wrong-owner state paths, and is enabled only for Auto mode by `zgz-refresh`; `zgz-probe` records bounded private history and marks successful Auto selections. `zgz-doctor` outputs allowlisted offline facts, never full configs or secrets. Optional Rust helper provides deterministic bounded statistics and LKG/doctor operations, with shell fallback. The `brain_enabled` UCI flag defaults to off. A separate `zgz-brain` package never pulls the binary into the main package.
- Packaging: `build/build-ipk.sh`, `build/build-apk.sh`, `build/packages.inc.sh`, both OpenWrt Makefiles and release workflow stage/validate optional brain, executable permissions and license; main package includes Go dependency licenses. Standalone installer copies optional helper, managed workflow, rotator and service when present and securely prepares state/token directories. New and modified UI strings have English/Russian/Chinese/Persian entries.

## Verification performed

| Command / target | Result |
|---|---|
| `sh test/run.sh` | Exit 0, about 359 seconds; suite printed “no suite returned failure; inspect skip lines for unexecuted checks.” Skips include Xray, `ucode`, `nft`, OpenVPN and network namespaces. Full log: `.test-tools/final-full.log` (ignored). |
| `cd contrib/github-tunnel-proxy && npm run check && npm test` | 122/122, 0 skipped, 86.7 seconds, including standalone installer, 16 backend/RPC tests and forced-label/implicit-ring/prototype-name regressions. Full log: `.test-tools/final-npm.log` (ignored). |
| `cd tools/gtcrypto && GOPROXY=off GOSUMDB=off ../../.test-tools/venv/bin/go test -mod=vendor -race -count=1 ./... && GOPROXY=off GOSUMDB=off ../../.test-tools/venv/bin/go vet -mod=vendor ./...` | Passed repeatedly; includes fake GitHub API/OAuth/queue, 403/404/409/422 handling, SHA/idempotence, wrong owner, disabled auto-provision, refresh/revocation, private ancestor and per-job default-branch preservation tests. Offline vendor (87 files) plus `go.mod`/`go.sum`/`vendor/modules.txt` are present in the working tree; direct module sums were computed from pinned GitHub archives and x/sys matches the upstream crypto `go.sum`. |
| `cargo fmt --check`; `cargo clippy --offline --all-targets -- -D warnings`; `cargo test --offline` in `tools/zgz-brain` | Passed; 4 Rust tests. The release Rust target `1.85.1` is explicit. Cross builds x86_64, ARMv7 and AArch64 MUSL passed. Native shell-to-Rust integration passed; QEMU not available locally. |
| `sh test/test-lkg.sh` and `ZGZ_BRAIN_BIN="$PWD/prebuilt/x86_64/zgz-brain" sh test/test-lkg.sh` | Passed shell snapshot, 180-second boundary, one-shot restore, 0600/0700, doctor JSON, symlink/writable/wrong-owner refusal; optional Rust state and doctor integration passed. |
| `sh test/test-package.sh`; `python3 compat/inventory.py --check`; `node test/test-ui.js`; LuCI V8 coverage script | Package: 352 passed/0 failed. Inventory: 595 unchanged interfaces/paths. UI/i18n and V8 coverage passed; report `.test-tools/coverage-current/luci.json` covers observed functions, not all of LuCI. |
| `python3 build/check-shell-warnings.py dbe4b51b052d44e7571cf0cecf862f0f5d6af60a .test-tools/warnings-current.json` and BusyBox counterpart | Portability: 137 scripts, 0 new, 233 retained. BusyBox: 43 scripts, 0 new, 22 retained. Explicit BusyBox ShellCheck passed for package scripts, standalone installer/services and build/test scripts. |
| Language warning ratchet and inventory Ruff | Policy fixture passed after fetching reviewed base `934c798169f5a2db3ab25535858df34311fb4b12` explicitly: 106 files, 0 new, 197 reviewed/retained, 0 unreviewed. `ruff check --isolated --no-cache --ignore-noqa --select F,E9,B compat/inventory.py` passed. |
| Native actionlint 1.17.1, `git diff --check`, native Gitleaks 8.30.1 | Passed. Actionlint all workflows; `git diff --check` no whitespace issues. Gitleaks scanned Git-listed tracked/untracked nonignored regular files, 6.20 MB, report `[]`, no leaks. |
| `sh build/build-ipk.sh x86_64` | Built `zirgozar_5.9.19-r2_x86_64.ipk`, `zgz-brain_5.9.19-r2_x86_64.ipk`, and `luci-app-zirgozar_5.9.19-r2_all.ipk`. Extracted the latest archives and verified executable optional helper, separation from main, Go helper byte equality, managed workflow/rotator byte equality, service and doctor/LKG executable bits, root AGPL and vendored Go dependency license copies, native Rust doctor output and packaged Go `github status` (empty offline state). Latest Go binaries also cross-built for ARMv7 (ELF 40) and AArch64 (ELF 183); x86_64 is ELF 62. Build log: `.test-tools/ipk-current.log`. |

## Not checked / release boundaries

- No live GitHub App authorization/consent, real account provisioning, real Actions run, real empty-repo 409 behavior, remote CI or publication. The built-in managed workflow token does not validate the user App credential and the dry-run cannot verify a working tunnel. No real user PAT is used by any fixture.
- No QEMU (download EOF), real Iranian ISP/ASN or OONI measurement, 64/128 MB hardware, physical Google WiFi AC-1304, APK host tool, APK creation, release signing or publication. ARM/AArch64 static ELF machine types were inspected; these are not execution or memory tests. No ISP success percent or “unfilterable” claim is supported.
- General protocol/core combinations and all upstream third-party fixture provenance are only partially covered. The legacy workstation propagator still has optional Git < 2.31 `-c` credential fallback and broad staging behavior; it is not used by the new Go RPC path. The shell process-group fallback for capture has not been interrupt-race tested.

## Commands / source provenance

- `git status --short --branch`; `git rev-parse HEAD`; `git rev-parse --is-shallow-repository`; `git ls-files`; `git log -6 --format='%h %H %s'` (initial checkout depth 1).
- `gh repo view dreamboxone/zirgozar --json ...`; `gh repo view ysa-py/zirgozar --json ...`; `gh api repos/ysa-py/zirgozar/compare/dreamboxone:master...ysa-py:master`.
- `gh pr view 20 --repo ysa-py/zirgozar --json ...`; `gh pr checks 20 --repo ysa-py/zirgozar`; `gh run view 49569925346 --repo ysa-py/zirgozar --json status,conclusion,jobs,url`.
- GitHub official device-flow docs: `github/docs` `8daeb6d0c790a2a2a62b86495c778be22fbf3cd0`, path `content/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-user-access-token-for-a-github-app.md` (API blob `32a0caf716d98a539deb1c7dc6089e516741e8af`). Device flow must be enabled, `offline_access` gives expiring access/refresh tokens, default 8 hours/6 months, 15-minute device validity, 5-second initial poll and `slow_down` adds 5 seconds. No source copied from that documentation into product code.
- Rust 1.85.1 and cross std installed from npm `@rustbin`; native actionlint 1.17.1 from npm `@kjanat-actionlint/actionlint-linux-x64`; ShellCheck 0.11.0, Gitleaks 8.30.1 and Ruff 0.15.7 from PyPI; ESLint 9.39.5 from npm. Tool artifacts are ignored under `.test-tools/`.


## v2 unified follow-up — 2026-12-18 UTC
Starting state revalidated from live GitHub API: PR #21 open at `28ef3343c1b00d970782229181a1633b6d1ef92d`, PR #22 open at `287f6abeffbc3828ce2617a9e65dbac4dac91d28`, `master=dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`. Follow-up branch `fix/zirgozar-pr22-production-completion` is stacked on PR #22; original branches were not rewritten.

Implemented: PR #21 complete modular Rust Brain imported at `zgz-brain/` with backward-compatible `analyze`, `lkg` and legacy `doctor` commands; PR #21 Brain init scripts, boot recovery test, LuCI Brain view/menu/ACL/i18n merged; package/build/workflow paths updated; `tools/zgz-brain` removed. Go provisioning hardened in canonical `tools/gtcrypto` with default-branch + target-branch managed workflow deployment/exact verification, user-owned workflow refusal, all-job completion checks, job-persisted visibility without repository conversion, and single-use refresh journal. `gt_capture` fixed for timely process-group termination. Docs and bootstrap script added.

Evidence: `TEST-REPORT.md` (Rust 169 tests, Go race suite, Node 122/122, timestamp 100/100, LKG/recovery/i18n/package checks, actionlint); `BENCHMARKS.md` (825 KiB static musl binary, 52.5 ms cold status, 20.55 MiB peak RSS in container). Open boundaries: no real GitHub consent/provisioning, no CI for the new commit before push, no QEMU/OpenWrt SDK/ARM builds, no physical router/network, and no local tunnel data path exists in this policy-gated bundle. See `THREAT-MODEL.md`, `INTEGRATION-MATRIX.md`, `ADR-001-unified-integration.md`, `FEATURE-COMPATIBILITY.md`, `docs/BUG_LEDGER.md`.


## PR #23 follow-up source audit — 2026-12-19 UTC

The live GitHub API was re-queried for PR #21, #22 and #23. All three remained open/unmerged. PR #23 was six commits ahead of PR #22 and zero behind it; PR #22 head is the merge base. PR #21 is a divergent branch with master as the merge base. No PR was merged or closed, master was not modified, no branch was deleted, and no force-push was performed.

### Newly discovered compatibility gaps

- PR #21's tools/gtprovision/connectivity.go contains a complete multi-path pathManager with explicit direct/proxy/VPN/interface configurations, probe classification, scoring, cooldown, hysteresis and recovery. The current tools/gtcrypto GitHubClient only accepts one trusted proxy and one bound interface. This is a material missing feature, not documentation drift.
- PR #21's old UCI github_paths_json and provisioning fields were not previously mapped into the current persistent procd worker environment. The follow-up bridges legacy repository, branch, visibility, auto-provision, enable-rotation, state-directory and GitHub App client-ID settings. It also forwards GT_PATHS_JSON, and the current client now refuses network operations with an explicit error rather than silently reverting to direct WAN. Local status and local disconnect remain usable.
- PR #21's per-account token-pair format carried auth_provider and client_id metadata. The follow-up imports only explicit github_app_device_flow pair records, keeps the source file for rollback and persists ClientID with the new Account. legacy_oauth_app is intentionally not converted; it requires new authorization.
- PR #21's optional refresh --update-secret path does not exist in the current GitHub App architecture; App refresh credentials remain local. The current implementation does not upload refreshed App credentials into GT_TOKENS_JSON.
- Legacy direct CLI aliases device-start, device-poll, refresh and connectivity have not been restored. Current CLI uses zgz-gt-crypto github operations.
- Local Disconnect is not a remote OAuth/App grant revocation.

### Follow-up commits

See docs/RELEASE-EVIDENCE.md for the exact ten commit identifiers. Source changes are accompanied by mock regression tests for safe App pair import, refusal to convert legacy OAuth pairs, fail-closed old path configuration, and legacy UCI worker wiring. These tests are triggered by the branch CI; do not mark them passed until the latest head checks complete.

### Updated release decision

NOT_PRODUCTION_READY. In addition to real GitHub and physical router validations not being available, current PR #21 multipath behavior is missing and a complete policy-compliant router-side tunnel data plane does not exist in the branch.


## Multi-path parity restoration update — 2026-12-19 UTC

The initial fail-closed guard for legacy GT_PATHS_JSON has been superseded by a full source-level port of PR #21's path manager into tools/gtcrypto/connectivity.go. It is used by GitHub REST API and OAuth requests. The client supports up to eight explicitly configured direct/proxy/VPN/interface paths, per-path health probes, scoring, cooldown, hysteresis, recovery and a connectivity CLI. Safe GET/HEAD API calls can move across paths with bounded retries; write and OAuth/refresh POST calls are not automatically replayed. Proxy restrictions and credential redaction are included.

The first multipath CI attempt found a syntax error where the safeProxy helper declaration was accidentally omitted; this was repaired in commit 984fb674d577516e3945154a129dc6ccd19861b4. The latest HEAD CI was queued when this addendum was written; this repair is not yet CI-verified.

PR #21 feature parity is now improved but remains partial because remote GitHub App grant revocation, some direct legacy CLI aliases and the older optional Actions-secret refresh contract remain incomplete. The router-side authenticated session client and actual end-to-end traffic data plane are still missing. Release decision remains NOT_PRODUCTION_READY.


## Source audit supersession — 2026-12-19 (latest implementation snapshot d95f08c)

The earlier paragraphs in this report that describe the current GitHub client as single-path, or state that PR #21's multi-path manager and direct legacy CLI aliases are missing, are superseded by later implementation commits on `fix/zirgozar-pr22-production-completion`.

### Current source findings

- PR #23 preserves PR #22 ancestry: at evidence snapshot `0c8a5ecf7eaadead48fa8f78916d6dcd1ef0a197`, the branch is 71 commits ahead of PR #22 and zero behind; the PR #22 HEAD is the merge base.
- PR #21 remains a divergent history: 77 commits ahead / 30 behind at the same snapshot, with `master` as merge base. Its capabilities are reconciled semantically, not inherited through commit ancestry.
- `tools/gtcrypto/connectivity.go` contains the restored bounded multi-path manager and is used by the GitHub API/OAuth client. Up to eight direct/proxy/VPN/interface candidates have independent probes, scoring, cooldown, hysteresis and recovery. GET/HEAD safe reads may fail over; mutating writes and OAuth/refresh POSTs are not blindly replayed.
- The package installs `zgz-gt-provision` as an argv[0]-selected alias to the same `zgz-gt-crypto` binary. The shim routes Device Flow start, account-scoped poll, PAT provisioning, local App refresh and connectivity to the current durable store/worker. It rejects legacy OAuth conversion, custom workflow/rotator files, unsafe paths, forced refresh and Actions-secret refresh.
- Compatibility options (repository, token directory, target branch intent, visibility, rotation setting and public App client ID) are persisted in the job so the worker can resume after process restart or reboot. Secrets and one-time device codes are removed from status and cleared on terminal OAuth failures/disconnect.
- Remote GitHub App grant revocation remains unavailable in the current helper. Local disconnect removes local state only; it is not remote revoke. The former Actions-secret refresh contract is intentionally retired; GitHub App refresh credentials stay local.
- The router-side session fetcher, provider adapter for a policy-permitted endpoint, replay-state integration and real TCP/UDP/DNS forwarding still do not exist. This is a product implementation gap, not an external-only validation gap.

### Current CI and residual status

At evidence snapshot `81b25308e14edf5682692ba89df22d5ccb5a357e` (source through `d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7`), Go run `50405859571`, runner run `50405859416`, package/security run `50405859595`, package push run `50405851117`, Rust run `50405859534`, fuzz run `50405859404`, coverage run `50405859531` and CodeQL run `50405859641` were queued. No current-head CI pass is claimed. Historical green package/security/matrix CI at `1526297479dc5e2e9b287f9b4a6ecabbb3087f6a` predates the new CLI compatibility source code.

The standalone workstation propagator and its old Git credential behavior remain a separate opt-in legacy tool and are not fixed merely by the router-side Go changes. They remain a residual risk requiring a separate hardening/deprecation review. Remote App revocation and target-device filesystem/race behavior also remain unverified. Release decision: `NOT_PRODUCTION_READY`.


The source audit now also covers migration of in-progress Device Flow: only the version-1 private/public state pair explicitly marked as GitHub App Device Flow is eligible; canonical endpoints, pending status, identity/label match, user-code syntax, expiry and private file permissions are checked. The new job is read back before the old private device-code file is removed. OAuth App, custom endpoint/workflow, malformed and expired source states are preserved without conversion. Per-job auto-provision intent is stored alongside other queue options.

---

## Latest implementation audit — 2026-12-19

Audited source head: `da9116653673f673642e1b10cf7406987ee596da`.

| Finding | Current disposition | Evidence / limit |
|---|---|---|
| GT-003 legacy Git credential fallback | FIXED IN SOURCE | Requires `GIT_CONFIG_COUNT`; no credential-bearing Git argv fallback. Latest Runner CI pending. |
| GT-004 broad staging and user-file overwrite | FIXED IN SOURCE | Two-file path allowlist, symlinked ancestor refusal, and refusal to overwrite a different existing managed target. Latest Runner CI pending. |
| Remote GitHub App grant revocation | IMPLEMENTED / MOCK-TESTED | CLI + LuCI action; App client secret is read from private file, never browser/RPC/UCI/argv; single non-redirecting request; confirmed HTTP 204 required before local cleanup; duplicate App/account labels block revoke. Latest Go/Runner CI pending; live owner consent/secret not present. |
| Refresh journal left behind by disconnect | FIXED IN SOURCE | Preflights and removes the account's `.refresh-pending` journal as part of the same locked disconnect cleanup. Regression tests cover confirmed revoke removal and rejected revoke preservation. Latest Go CI pending. |
| Ambiguous remote revoke outcome | FAIL-CLOSED | A dropped response is `revocation_outcome_unknown`; no automatic replay and local credentials remain for reconciliation. Regression test added. Latest Go CI pending. |
| Router-side tunnel data plane | MISSING | No complete permitted endpoint adapter, session fetcher, replay-safe client integration or TCP/UDP/DNS traffic forwarder. |

### Latest source-head CI

PR #23 latest head is `da9116653673f673642e1b10cf7406987ee596da`. The seven current-head workflows (Go, runner tests, package/build, CodeQL, Rust, fuzz and coverage) were queued when checked. No current-head CI pass is claimed.

### Known failure/correction history

- Go formatting gate failed at `34b82d...`; the four Go files were formatted in `445b96c...`.
- Go gates then completed successfully on `445b96c...`.
- Runner tests on `445b96c...` completed 121/125 with four newly added fake-Git test fixture/assertion failures. The tests now emulate the secure Git config probe and clone destination; the expected error regex was corrected in `abf0399...`. Latest Runner CI is pending.
- These historical failures remain visible. No failing assertion was deleted or skipped to manufacture a pass.

The final release status is **NOT_PRODUCTION_READY**.
