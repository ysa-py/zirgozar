# Test Report — unified branch

Date: 2026-12-18 UTC. Workspace: Ubuntu 24.04-based gVisor container, x86_64, 2 vCPU, 4 GB RAM, non-root.
Base and branches (live GitHub API verified this session):
- `master` = `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`
- PR #21 open/unmerged, head `28ef3343c1b00d970782229181a1633b6d1ef92d`
- PR #22 open/unmerged, head `287f6abeffbc3828ce2617a9e65dbac4dac91d28`
- follow-up branch: `fix/zirgozar-pr22-production-completion` (stacked on PR #22 branch)

## Toolchain self-bootstrap
| Tool | Version / location | Evidence |
|---|---|---|
| OS / host | Ubuntu 24.04 gVisor, x86_64, non-root | inspected |
| Node / npm | v24.22.1 / 11.19.1 (preinstalled, repo requires Node >=22) | `node --version`, `npm --version` |
| Go | go1.22.10 at `.test-tools/go/bin/go` (official Go tarball bootstrapped earlier; `scripts/bootstrap-dev-env.sh` verifies official JSON sha256) | `go version`, `go test -race` |
| Rust | rustc/cargo 1.100.1 stable at `$HOME/.cargo/bin`; rustfmt + clippy; target `x86_64-unknown-linux-musl` | `cargo --version` |
| actionlint | 1.7.12, downloaded from GitHub release with API SHA-256 digest verified | `actionlint -version` |
| gitleaks | 8.30.1, downloaded from GitHub release with API SHA-256 digest verified | `gitleaks version` |
| shellcheck | **NOT USED / BLOCKED**: v0.10.0 tarball downloaded but no published SHA-256 digest from GitHub API, so it was not executed or installed | honest limitation |
| ziglang / QEMU / OpenWrt SDK / Docker | absent; no root and no safe verified install attempted for this run | `command -v` checks |

## Commands and results
| Area | Command | Result | Evidence class |
|---|---|---|---|
| Rust format | `cd zgz-brain && cargo fmt --all -- --check` | PASS (exit 0) | UNIT_TESTED / CI-equivalent local |
| Rust lint | `cargo clippy --locked --offline --all-targets -- -D warnings` and `cargo +1.85.1 clippy --offline --all-targets -- -D warnings` | PASS on both (after GT-136 compatibility fix) | UNIT_TESTED |
| Rust tests | `cargo test --locked --offline` and `cargo +1.85.1 test --offline` | **169 pass** on both toolchains (154 library + 15 CLI; 0 fail) | UNIT_TESTED |
| Rust release static build | `cargo build --release --offline --locked --target x86_64-unknown-linux-musl` | PASS; 825 KiB stripped static-pie ELF | INTEGRATION_TESTED |
| Go format/vet | `gofmt -l .`, `go vet ./...` in `tools/gtcrypto` | PASS (no output) | UNIT_TESTED |
| Go race tests | `go test -race -count=1 ./...` | PASS; `ok zirgozar/gtcrypto 7.409s` | UNIT_TESTED / MOCK_GITHUB_VERIFIED |
| JS syntax | `cd contrib/github-tunnel-proxy && npm run check` | PASS | UNIT_TESTED |
| JS full suite | `npm test` | **122 pass / 0 fail** (127,311 ms) | INTEGRATION_TESTED (simulated/fixture backend) |
| Timestamp boundary repeat | 100 consecutive runs of `node --test --test-name-pattern='becomes unknown when stale' test/backend-luci.test.mjs` | **100 pass / 0 fail** (`/tmp/ts100.log`) | UNIT_TESTED deterministic repeat |
| Capture regression | focused `capture terminates...` repeated 3x after final fix; full suite includes it | 3/3 pass (3.67–4.20 s), full suite pass | INTEGRATION_TESTED |
| LKG shell + Rust | `sh test/test-lkg.sh` (plain and earlier with `ZGZ_BRAIN_BIN=$PWD/zgz-brain/target/debug/zgz-brain`) | PASS both | INTEGRATION_TESTED |
| Brain boot recovery | `sh test/test-brain-recover-init.sh` | PASS, all 27 checks (`brain recover init: all checks passed`) | INTEGRATION_TESTED |
| i18n | `node test/test-i18n.js` | PASS (Chinese/Russian catalogs, formatting, language switching, LuCI controls, Persian direction) | UNIT_TESTED |
| Package consistency | `sh test/test-package.sh` (included in `test/run.sh` log) | PASS (views reachable, package paths, settings defaults, translations placeholders) | UNIT_TESTED |
| Workflow lint | `actionlint .github/workflows/rust-brain.yml .github/workflows/gt-rotate-dispatch.yml` | PASS (exit 0) | SOURCE_REVIEWED / STATIC |
| Secret scan | `gitleaks dir ... --redact` report | All 33 findings were under `.test-tools/go/src/...` (downloaded Go stdlib test fixtures), **none in project paths**; re-scan of final commit diff required | SOURCE_REVIEWED |
| ShellCheck | not executed (see toolchain table) | BLOCKED | — |

### Full shell suite `sh test/run.sh`
Run in background (`/tmp/run-bg.log`); it ended with `######## something failed`. The log contains **39 FAIL lines**, dominated by this gVisor container's inability to load nftables netlink (`mnl.c:61: Unable to initialize Netlink socket: Protocol not supported`) in firewall/nft suites. The remaining failures are process/worker/backoff assertions in `test-profiles.sh` under gVisor process/PID semantics (port manifest worker state/owner PID, budget re-arm/backoff restart timing) plus one nft rule acceptance check (`nft accepts the router's own rules`). These are environment limitations of the container, not evidence for OpenWrt; the changed-area suites (`test-package.sh`, `test-lkg.sh`, `test-brain-recover-init.sh`, i18n) pass individually. Full OpenWrt validation remains **NOT_TESTED / BLOCKED**.

## Evidence classification summary
| Status | Scope |
|---|---|
| IMPLEMENTED | unified Brain, LuCI integration, gtcrypto hardening, capture fix, docs, bootstrap script |
| SOURCE_REVIEWED | workflows/package paths, integration matrix, existing runner policy boundary |
| UNIT_TESTED | Rust 169, Go suite incl. race, Node 122, i18n, LKG/recovery, package consistency |
| INTEGRATION_TESTED | shell LKG with Rust binary, full Node backend simulation, static musl Brain smoke/resource run |
| CI_VERIFIED | **NOT_TESTED for this new commit** until pushed and workflows observed |
| MOCK_GITHUB_VERIFIED | Go provisioning tests use local fake GitHub server (OAuth/repo/workflow/jobs) |
| REAL_GITHUB_VERIFIED | **BLOCKED**: no GitHub App credentials/consent/network account action in this environment |
| LOCAL_TUNNEL_VERIFIED | **NOT_TESTED / BLOCKED at data plane**: this policy-gated bundle has no supported router-side tunnel client/data path; runner crypto/command/control-plane tests passed only |
| OPENWRT_QEMU_USERMODE_VERIFIED | **NOT_TESTED / BLOCKED**: no QEMU binary/toolchain here |
| OPENWRT_SYSTEM_QEMU_VERIFIED | **NOT_TESTED / BLOCKED**: no OpenWrt image/QEMU system emulation here |
| PHYSICAL_ROUTER_VERIFIED | **NOT_TESTED**: no physical device/network |
| REAL_NETWORK_MEASURED | **NOT_TESTED**: no ISP/router network measurement; only container CPU/RSS/runtime measured |
| OpenWrt package/IPK builds | **NOT_TESTED / BLOCKED**: no OpenWrt SDK or package manager tooling |
| ARM/aarch64 cross-builds | **NOT_TESTED / BLOCKED**: ziglang unavailable |

## Bugs repaired and tested
1. **gt_capture wedged-helper timeout** (`package/zirgozar/files/luci.zirgozar`): fixed wait logic; regression `backend-luci.test.mjs:740` passes; full Node 122/122.
2. **Provisioning default-branch workflow and ownership** (`tools/gtcrypto/provision.go`): deploy + verify workflow/helper on default and target branches; wrong/missing default workflow returns `workflow_default_branch_missing`; user-owned workflow returns `workflow_owned_by_user`; tests added.
3. **Workflow job verification** (`tools/gtcrypto/provision.go`): all jobs must be `completed` with `success`/`skipped`; regression added.
4. **Visibility persistence/no conversion** (`store.go`, `provision.go`): `Visibility` stored in job state, `private` request rejects existing public repo, existing private repo never recreated/converted; test added.
5. **Interrupted single-use refresh** (`store.go`, `provision.go`): private refresh journal; crash leaves account requiring reauthorization without replaying old refresh token; test added.
6. **CI Rust 1.85 compatibility** (first pushed run `50373209516`, https://github.com/ysa-py/zirgozar/actions/runs/50373209516): Brain failed on all 3 matrix jobs in `Format, lint and test` because PR #21 code used library features unavailable in the CI-pinned Rust 1.85.1 (`unsigned_is_multiple_of`, `slice_as_chunks`), plus clippy 1.85 lints. Replaced with portable `%`/`chunks_exact` implementations and iterator-based loops; both 1.85.1 and local 1.100.1 fmt/clippy/test pass.
7. **Timing-sensitive Brain tests** (`probe/mod.rs`, `probe/throughput.rs`, `tests/cli.rs`, `state.rs`): fixed-window loopback sleeps could expire before a loaded CI process observed the stall; replaced with stop-flag-held sockets, longer slow-half/migration margins and 10 s apply-marker wait. Follow-up commit `de54b8d` fixed the armv7 CI job observed at step 4 on run `50375065410` (public logs unavailable; source-level timing race fixed and 5 consecutive 1.85.1 full runs passed locally).

## CI verification — actual GitHub Actions results
- **First pushed commit `84d8afe`** run https://github.com/ysa-py/zirgozar/actions/runs/50373209516: Brain matrix failed (GT-136); fixed in `daf7d5f`.
- **`daf7d5f`** Brain run https://github.com/ysa-py/zirgozar/actions/runs/50375065410: x86_64 and aarch64 jobs succeeded; arm_cortex-a7 failed at Format/lint/test (GT-137); fixed in `de54b8d`.
- **`de54b8d`** (code commit; docs-only follow-up may have its own run):
  - Optional Rust brain gates: **completed success**, all 3 matrix jobs passed (1.85.1 fmt/clippy/test, zig musl builds, QEMU user-mode doctor for ARM, native LKG integration on x86_64): https://github.com/ysa-py/zirgozar/actions/runs/50377692210
  - Build and release packages: **completed success**, 34 jobs passed with zero failures: `test` (full CI test job incl. Go gates, feature inventory, LKG shell, package/build tests), `security / source-security` (ShellCheck/BusyBox, Go static analysis, JS/Python checks, gitleaks, dependency vuln scan), `live-smoke`, all 27 architecture package builds plus `release-gate`: https://github.com/ysa-py/zirgozar/actions/runs/50377692373
  - Check-runs API for `de54b8d`: 39 total, all completed, 0 failed. This is real `CI_VERIFIED` evidence for the code commit (including OpenWrt package builds in CI for the 27-architecture matrix, though not QEMU system boot).

## Bothered/unavailable items to complete outside this container
- GitHub App registration/consent and live provisioning/workflow run; requires account owner and GitHub authorization.
- Real tunnel data path: needs a policy-compliant client/execution host not present in this bundle.
- QEMU user/system validation, OpenWrt SDK/IPK build, ARM cross-builds and physical router/ISP tests.
- New-branch CI after push.


## PR #23 migration and UCI follow-up — 2026-12-19

### Code changes and regression coverage added

The follow-up branch adds:
- Account.ClientID persistence and use of the stored client ID during refresh.
- Safe import of old version-1 token pairs only when auth_provider is github_app_device_flow; source .pair is kept for rollback.
- Explicit reauthorization for legacy_oauth_app pairs; they are not converted into PAT files.
- A fail-closed error when old GT_PATHS_JSON is configured, preventing the current single-path client from silently ignoring a prior route policy.
- Local status and disconnect remain available while network operations are blocked by old multipath settings.
- Mapping of old UCI repo, branch, visibility, auto-provision, enable-rotation, state-dir and GitHub App client ID settings into both the LuCI command environment and persistent procd worker.
- Regression tests for App pair migration, legacy OAuth refusal, multipath fail-closed behavior and UCI wiring.

### New validation status

These code changes were pushed as separate commits; see docs/RELEASE-EVIDENCE.md. At the time this report was edited, GitHub had created fresh push and pull-request workflows for the branch. Some jobs were queued or in progress; no such job is classified as passed until the final branch HEAD has completed all relevant checks.

No local shell/Go/Rust runtime was available through the GitHub connector in this session. Therefore no claim is made that the newly added tests were executed locally. Historical Go/Node/Rust test counts and CI runs above apply to their recorded earlier commit only.

### New findings not closed by this follow-up

- PR #21 multi-path manager behavior remains missing; current helper is single-path and deliberately fails closed on legacy JSON.
- Remote GitHub App grant revocation and direct legacy CLI aliases remain missing.
- The router-side authenticated session client and end-to-end VPN data plane remain missing.


## Multi-path GitHub transport port — 2026-12-19

### Implementation changes
- Ported PR #21 path selection, health, score, failure threshold, cooldown, hysteresis and recovery into tools/gtcrypto/connectivity.go.
- Added Linux SO_BINDTODEVICE helper and a non-Linux fail-closed implementation.
- Connected per-path transport selection to both GitHub API and OAuth.
- Added safe bounded cross-path retry only for idempotent GET/HEAD API operations. Mutating API requests and OAuth/refresh POSTs are not replayed automatically.
- Added zgz-gt-crypto github connectivity.
- Restricted remote proxy URLs to HTTPS, permitting HTTP only on loopback; sanitize proxy credentials in public status/diagnostics.
- Added regression coverage for TLS probes, proxy credentials, scoring/hysteresis/cooldown/recovery, path failover, API/OAuth transport and malformed path config.

### CI failures observed and corrections
- Migration-test CI initially failed the Go formatting gate; corrected in bad3878a779cf03b139d8a65ac48530c2c57cca7.
- Go compile gate then found a missing os import in an interim guard; fixed in 7abd7f3b24e5b9b0f2ab589ac430d77e831959bf.
- First multipath CI run failed Go parsing at connectivity.go because the safeProxy declaration was omitted during source insertion. The exact source location was fixed in 984fb674d577516e3945154a129dc6ccd19861b4.
- At last check for 984fb674..., its Go and all other current commit workflows were queued. No final-head Go pass is claimed.

### Classification
- Multi-path source: IMPLEMENTED.
- Multi-path regression suite: IMPLEMENTED / NOT_TESTED ON FINAL HEAD.
- Multi-path CI: BLOCKED pending queued Go helper gate.
- Router-side data plane: MISSING.
- Real network and physical OpenWrt validation: NOT_TESTED.


## Final multipath Go formatting follow-up — 2026-12-19

Go helper gates on the earlier port reported gofmt differences in connectivity.go, connectivity_test.go, github.go and github_test.go. The current head 89a5483ffde6c38991583c1dc622ab330471b85d applies those exact formatting-only changes without changing tests or assertions. On that exact head, Go helper run 50399240430 remains queued, so it is not counted as passed. The test families are committed but final execution is pending.


## Compatibility shim and current CI status — 2026-12-19

### Added implementation and tests

- Added `zgz-gt-provision` as a packaged argv[0]-selected alias of the same `zgz-gt-crypto` executable; no second legacy implementation or GitHub-hosted data plane was restored.
- Added account-scoped `github poll LABEL` and `github refresh LABEL`. The refresh command uses the GitHub App local refresh journal and does not upload tokens to Actions secrets.
- The compatibility shim supports `device-start`, `device-poll`, `refresh`, `provision`, `connectivity` and `version`; queued options survive worker restarts (repository, token directory, branch intent, visibility, rotation choice and public App client ID).
- PAT migration accepts an absolute source path to a private regular file, retains the source and refuses to overwrite a different destination token. Custom workflow/rotator/API/state paths, legacy OAuth App conversion, blocking max-wait, forced early refresh and `--update-secret` are rejected.
- Added `tools/gtcrypto/legacy_cli_test.go` coverage for Device Flow job queueing, explicit legacy OAuth refusal, private PAT import/source preservation, overwrite collision refusal, local App refresh, Actions-secret sync refusal, absolute source validation and persisted worker options.

### CI evidence for latest recorded branch head

Evidence snapshot: `81b25308e14edf5682692ba89df22d5ccb5a357e`; latest source implementation snapshot: `d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7`. All latest-head jobs were queued at the time checked, not passed:
- Go helper gates: run `50405859571` (both helper jobs queued).
- Test coverage: run `50405859531` (coverage job queued).
- Build and release packages: run `50405859595` (PR build/security queued); push run `50405851117` (push build/security queued).
- Runner tests: run `50405859416` (runner-tests job queued).
- Rust Brain matrix: run `50405859534` (ARMv7, AArch64 and x86_64 jobs queued).
- Parser fuzzing: run `50405859404` (fuzz job queued).
- CodeQL: run `50405859641` (Python, Actions and JavaScript/TypeScript jobs queued).

Do not classify the new Go compatibility tests as passed until the latest Go gate completes. Prior successful CI at commit `1526297479dc5e2e9b287f9b4a6ecabbb3087f6a` included package build/security tests and an ARM Cortex-A7 package build, but predates the compatibility-shim source changes. It is historical CI evidence only, not current-head CI and not physical hardware validation.

### Outstanding verification

- Real GitHub App owner consent, real repository provisioning and workflow execution: `BLOCKED`.
- Real policy-permitted endpoint, router-side session acquisition, replay-safe command integration and traffic forwarding: `NOT_TESTED / MISSING`.
- OpenWrt system-QEMU boot, real package lifecycle and physical Gale/IPQ4019 router test: `NOT_TESTED`.
- Real network, DNS, IPv4/IPv6 leak and transport failover tests: `NOT_TESTED`.

This addendum supersedes earlier statements in this report that direct `zgz-gt-provision` command aliases were absent, and it supersedes the earlier single-path/fail-closed-only description of `GT_PATHS_JSON`. The current release decision remains `NOT_PRODUCTION_READY`.


## Pending legacy Device Flow migration regression tests — 2026-12-19

The compatibility layer now includes a narrowly scoped migration path for an existing PR #21 in-progress GitHub App Device Flow. Regression tests were added for successful durable-job import (including source-file removal only after read-back verification), refusal/preservation of `legacy_oauth_app` state, refusal/preservation of custom workflow state, and refusal/preservation of expired device codes. Device client ID, device code, user code, expiration, polling interval, repository settings and per-job auto-provision choice are retained. The test code is present in `tools/gtcrypto/legacy_cli_test.go`; the latest Go/coverage/CodeQL/package/Rust/fuzz/runner jobs must complete before these tests are classified `UNIT_TESTED` or `CI_VERIFIED`.


The current source test additions also cover migration of a still-pending PR #21 Device Flow. They validate successful migration and read-back, legacy OAuth App refusal/source retention, custom workflow refusal/source retention, and expired-code refusal/source retention. The source and test commit is `d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7`; status remains `IMPLEMENTED`, not `UNIT_TESTED` or `CI_VERIFIED` until the latest Go gate completes.

## PR #23 production-gate repair — 2026-12-19

### Reproduced failures and corrections

1. At source head `30108e30e61632d84e87a47657418d1c7962e857`, Go helper run `50406090679` and package test job `155540489475` both stopped at the formatting gate because `tools/gtcrypto/legacy_cli.go:283` contained an unmatched `)`. Later Go vet/test steps were skipped. Commit `60ef471b16789e0810b1e36df502110a6c50d674` removes that token and applies the required gofmt normalization; no assertion was removed or skipped.
2. With parsing repaired, local `go test -race -count=1 ./...` exposed `TestProvisionKeepsRepositoryDefaultBranchPerJob`: a retry could replace the selected repository branch with the process-wide fallback when GitHub omitted `default_branch`. The same commit resolves explicit per-job branch, repository default, configured fallback, then `main`, and snapshots new-job configuration while holding the account queue lock. `TestProvisionExplicitJobBranchOverridesRepositoryDefault` protects explicit feature-branch behavior.
3. At `60ef471b...`, optional Rust Brain job `155700593195` failed `core_adapter::tests::warp_without_validator_is_unsupported` because the test coupled a missing-validator assertion to a real shell version probe and hid the earlier diagnostic. Commit `30c3b2dd0cd4866f36f484b9fceb7cba4caaa76f` uses deterministic version output, retains every original assertion, also checks the apply error, and fails if a shell hook is unexpectedly executed. Production adapter behavior was not changed.

### Exact local execution evidence

| Command | Result | Classification |
|---|---|---|
| `cd tools/gtcrypto && gofmt -l .` | PASS, no unformatted files | UNIT_TESTED |
| `cd tools/gtcrypto && go vet ./...` | PASS | UNIT_TESTED |
| `cd tools/gtcrypto && go test -race -count=1 ./...` | PASS (`ok zirgozar/gtcrypto 1.568s`) | UNIT_TESTED / MOCK_GITHUB_VERIFIED |
| `sh test/run.sh` | PASS, exit 0; 2,401-line preserved log ends `no suite returned failure`; environment-dependent skips remain listed below | INTEGRATION_TESTED for executed mock/host cases only |
| `cd contrib/github-tunnel-proxy && npm run check && npm test` | PASS; repeat summary 123 tests, 123 pass, 0 fail/skip/todo | INTEGRATION_TESTED (fixture/simulated backend) |
| `cd zgz-brain && cargo +1.85.1 fmt --check` | PASS | UNIT_TESTED |
| `cargo +1.85.1 clippy --offline --all-targets -- -D warnings` | PASS | UNIT_TESTED |
| `cargo +1.85.1 test --offline core_adapter::tests::warp_without_validator_is_unsupported -- --exact` | PASS, 1 test | UNIT_TESTED |
| `cargo +1.85.1 test --offline` | PASS, 154 library + 15 CLI tests | UNIT_TESTED |
| `CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7 go build -mod=vendor -trimpath .` | PASS | cross-compilation only, not hardware validation |
| Same build with `GOARCH=arm64` and `GOARCH=amd64` | PASS | cross-compilation only |

Go 1.27.5 was bootstrapped from the official Go JSON release metadata and its archive SHA-256 was verified. Rust 1.85.1 was installed through the official rustup binary after checking the published rustup SHA-256; rustup verified its toolchain downloads. An initial Python extraction flag and a custom rustup filename caused two bootstrap-only errors before any corresponding project gate ran; both were corrected without changing product tests.

Cross-build artifact SHA-256 values (temporary `/tmp/zirgozar-cross` outputs, not release artifacts):

- ARMv7: `1d834727e89a686cab0eb3b9e71a7fe68a9b2fc277e805e7215ff3c8c26eb3d5`
- AArch64: `f0fee52f1f8d1fabc82f062c3eda872ad8ac1080568c3958b0fae1389b4474f4`
- x86_64: `1dfeaed58d0075f0adc4de7c4db5527202aa85e9906b764af3dc289fb624ef08`

The shell suite's `Killed` line is the intentional hung-recovery child termination between passing recovery assertions, not a failed suite. Its 37 skip-matching lines include negative tests that mention skips as well as genuinely unexecuted ucode, nft/netlink, dnsmasq, OpenWrt UCI/jshn, RIG_APK/RIG_PACKAGE_DIST and optional-core checks. These are not silently counted as target-router verification.

### CI evidence after repair

For exact commit `60ef471b16789e0810b1e36df502110a6c50d674`, both push and pull-request `go-gates (tools/gtcrypto)` jobs completed successfully (`50461080922` and `50461084548`), both runner-test jobs completed successfully, CodeQL completed successfully, and ARMv7 plus x86_64 Brain jobs completed successfully. The AArch64 Brain failure above is retained in this report rather than hidden. The final commit `30c3b2dd0cd4866f36f484b9fceb7cba4caaa76f` requires its own completed checks before receiving a final `CI_VERIFIED` classification.

Real GitHub App owner authorization, real repository provisioning, a permitted tunnel endpoint, actual forwarding/leak tests, OpenWrt system-QEMU lifecycle and physical Gale/IPQ4019 validation remain `BLOCKED` or `NOT_TESTED`. Cross-builds and mock APIs are not substitutes for those gates. Release decision remains `NOT_PRODUCTION_READY`.

## Authoritative current-head CI update — 2026-12-19

This section supersedes earlier statements in this report that checks for the compatibility and gate-repair follow-up were still queued. Live GitHub Actions was re-read for exact source/evidence commit `a187e4626436b6eb47cf19febd17ea2e1c136b73` on branch `fix/zirgozar-pr22-production-completion`.

| Workflow | Run | Job summary | Conclusion |
|---|---:|---|---|
| CodeQL | [50461998200](https://github.com/ysa-py/zirgozar/actions/runs/50461998200) | 3 analysis jobs | SUCCESS |
| Optional Rust brain gates | [50461998334](https://github.com/ysa-py/zirgozar/actions/runs/50461998334) | ARMv7, AArch64, x86_64 | SUCCESS |
| Go helper gates | [50461998327](https://github.com/ysa-py/zirgozar/actions/runs/50461998327) | 2 helper jobs | SUCCESS |
| Parser fuzzing | [50461998229](https://github.com/ysa-py/zirgozar/actions/runs/50461998229) | 1 fuzz job | SUCCESS |
| Test coverage | [50461998198](https://github.com/ysa-py/zirgozar/actions/runs/50461998198) | 1 coverage job | SUCCESS |
| GitHub Tunnel runner tests | [50461998245](https://github.com/ysa-py/zirgozar/actions/runs/50461998245) | 1 runner-test job | SUCCESS |
| Build and release packages | [50461998403](https://github.com/ysa-py/zirgozar/actions/runs/50461998403) | 30 jobs: test, security, CI smoke job, 27 architecture builds | SUCCESS |

Run details were fetched from the GitHub Actions API. Every listed run has `event=pull_request`, `head_branch=fix/zirgozar-pr22-production-completion`, `head_sha=a187e4626436b6eb47cf19febd17ea2e1c136b73`, `status=completed` and `conclusion=success`. The package run has 30 successful jobs, including 27 architecture builds; the Rust matrix has three successful jobs (ARMv7, AArch64 and x86_64); Go helper gates have two successful jobs. The CodeQL, fuzz, coverage and runner-test workflows each have their expected job completed successfully.

**Interpretation boundary:** the job named `live-smoke` in the package workflow is still a CI job, not a real external provider check. CI success does not establish a real GitHub App authorization, actual session acquisition, VPN traffic forwarding, DNS/leak protection, OpenWrt system-QEMU boot, package lifecycle on a router, or physical Gale/IPQ4019 acceptance.

### Local and cross-build evidence retained

The latest recorded local follow-up results in this report include Go formatting/vet/race tests, Rust 1.85.1 formatting/Clippy/tests (154 library + 15 CLI tests), shell suite, and GitHub Tunnel Node tests (123/123). Linux Go cross-compilation is recorded for ARMv7, AArch64 and x86_64. These are local unit/integration/cross-build evidence, not live GitHub, provider, network or hardware evidence. The earlier gVisor nft/netlink and process-semantics failures remain in the historical record; environment-specific unexecuted tests are not reclassified as passed.

### Current evidence classifications

- Current PR CI: `CI_VERIFIED` on `a187e4626436b6eb47cf19febd17ea2e1c136b73` for the seven linked workflows above.
- Go fake-server provisioning: `MOCK_GITHUB_VERIFIED`; live owner-authorized GitHub App flow: `BLOCKED`.
- Session-envelope code: `UNIT_TESTED`; router network client/provider adapter: `MISSING`.
- Real tunnel and real traffic forwarding: `NOT_TESTED`.
- OpenWrt system-QEMU installation/lifecycle: `NOT_TESTED`.
- Physical router and real WAN: `NOT_TESTED`.

Release decision remains **NOT_PRODUCTION_READY**. The principal engineering blocker is the absent permitted router-side data plane, not a failing CI check.

---

## Latest autonomous follow-up — 2026-12-19

Latest branch head at this evidence snapshot: `ab74f960d32e52e00288a068ef3722c075ddc581`. The following changes were made after the earlier `a187e462...` green CI snapshot:

- `cd588622cf82d350598ab2ed9e2a2894b10c3115` and subsequent fixture corrections: hardened the standalone workstation propagator. Git without working `GIT_CONFIG_COUNT` now stops before clone/push rather than placing an Authorization header in Git argv. Staging is limited to exact managed workflow/helper files. Symlinked directories and non-identical existing target files are refused.
- `2902958485f65ffeb6172cec9bd877972ba24424` through `31d78808d5ef35bf408dc97c0f3f96e7aec7d4a5`: added explicit GitHub App grant revocation. The App secret is read from a private file, never UCI/LuCI/argv/Actions; the request is one-shot and non-redirecting; local credentials are removed only after HTTP 204. Duplicate local labels for the same App/account identity are blocked. PATs are not sent to the App grant endpoint.
- `34b82dfff80cd15e42d2dd3bf2b491cb02387f75`: surfaced separate local disconnect and remote revoke controls in LuCI, with an explicit browser confirmation and no client-secret field in the UI/RPC.
- `445b96c8bd4c7fce8c84944b3b8ecbe2696f37cc`: corrected Go formatting identified by the Go helper workflow.
- `b1e3c5d4f83a570eb7718c606be807634b68e56b` and `abf039934a8eb0e0662f1cd824a8dff4f535cf2d`: fixed fake-Git tests to return the value from `git config --get`, create clone destinations, and match the actual fail-closed error.
- `ab74f960d32e52e00288a068ef3722c075ddc581`: disconnect/revoke now also preflight and remove the interrupted refresh journal; a network-response-loss test verifies the local account/token is retained and the revocation request is not replayed.

### Current exact-head CI

The following PR workflows are linked to `ab74f960d32e52e00288a068ef3722c075ddc581`; all were queued at the evidence check. Their results are **PENDING**, not pass:

| Workflow | Run | Result |
|---|---:|---|
| Go helper gates | [50479421816](https://github.com/ysa-py/zirgozar/actions/runs/50479421816) | QUEUED |
| GitHub Tunnel runner tests | [50479421810](https://github.com/ysa-py/zirgozar/actions/runs/50479421810) | QUEUED |
| Build and release packages | [50479421923](https://github.com/ysa-py/zirgozar/actions/runs/50479421923) | QUEUED |
| CodeQL | [50479421832](https://github.com/ysa-py/zirgozar/actions/runs/50479421832) | QUEUED |
| Optional Rust brain gates | [50479421893](https://github.com/ysa-py/zirgozar/actions/runs/50479421893) | QUEUED |
| Parser fuzzing | [50479421792](https://github.com/ysa-py/zirgozar/actions/runs/50479421792) | QUEUED |
| Test coverage | [50479421914](https://github.com/ysa-py/zirgozar/actions/runs/50479421914) | QUEUED |

### Observed earlier failure and correction history

On `445b96c...`, the Go helper gates completed successfully. The Runner workflow on that commit completed with 121 passed / 4 failed of 125 tests. The four failures were in new fake-Git tests: the fixtures did not return `ok` for `git config --get`, did not emulate clone-directory creation, and one regex did not match the actual sanitized error text. The fixtures and regex were corrected in later commits listed above. The corresponding latest Runner run is queued and has not yet verified those corrections. The Go formatting failure on `34b82d...` was fixed by `445b96c...`; the exact latest Go run is queued because `ab74f960...` subsequently changed Go cleanup behavior.

No failure was hidden, downgraded or reclassified as passed. No test assertion was removed to force a green result.

### Current evidence classifications

- Latest full PR CI: `PENDING` on `ab74f960d32e52e00288a068ef3722c075ddc581`.
- Go implementation of App revocation: mock/unit tests added; prior Go gate on `445b96c...` passed, but the latest Go change remains pending validation.
- Live owner-authorized GitHub App provisioning/revocation: `BLOCKED` pending owner consent and the private App client-secret file.
- Router-side session acquisition/provider adapter/traffic forwarding: `MISSING`.
- Real tunnel, independent egress, IPv4/IPv6 leak and real-network failover: `NOT_TESTED`.
- OpenWrt system-QEMU installation/lifecycle and physical Gale/IPQ4019 acceptance: `NOT_TESTED`.

Release decision remains **NOT_PRODUCTION_READY**.

---

## Latest authoritative engineering snapshot — 2026-12-19 (HEAD 6363c478)

Exact HEAD under test: `6363c478fa905f9b04dc62a8679629a7da0a3dd5`.
Current exact-head CI:
- Go helper gates: SUCCESS [50486284828](https://github.com/ysa-py/zirgozar/actions/runs/50486284828).
- GitHub Tunnel runner tests (including standalone installer/UCI permission regression): SUCCESS [50486284779](https://github.com/ysa-py/zirgozar/actions/runs/50486284779).
- CodeQL (Actions, JavaScript/TypeScript, Python): SUCCESS [50486284773](https://github.com/ysa-py/zirgozar/actions/runs/50486284773).
- Parser fuzzing: IN_PROGRESS [50486284765](https://github.com/ysa-py/zirgozar/actions/runs/50486284765).
- Coverage: IN_PROGRESS [50486284749](https://github.com/ysa-py/zirgozar/actions/runs/50486284749).
- Package validation/build: PR run QUEUED [50486284764](https://github.com/ysa-py/zirgozar/actions/runs/50486284764); push run IN_PROGRESS [50486281095](https://github.com/ysa-py/zirgozar/actions/runs/50486281095).
- Rust matrix: PR run QUEUED [50486284739](https://github.com/ysa-py/zirgozar/actions/runs/50486284739); push run IN_PROGRESS [50486281143](https://github.com/ysa-py/zirgozar/actions/runs/50486281143).

The new regression test deliberately makes the simulated UCI commit create a world-readable mode-0644 config file; the standalone installer must change it to mode 0600 on both first and repeated install. The fake `/etc/config/zirgozar_gt_rotate` path is redirected into the test's temporary directory. The package staging test also checks the same private mode.

The System-QEMU test has not completed on this head. OpenWrt system boot/install, real GitHub owner authorization, real data-plane traffic, IPv4/IPv6/DNS leak checks and physical Gale/IPQ4019 tests remain NOT_TESTED or BLOCKED. Release remains NOT_PRODUCTION_READY.


## Authoritative live verification — 2026-12-20

Exact PR #23 source HEAD: `65ae338f821754dd7f24826b2c0873ac71dee8c9`  
Branch: `fix/zirgozar-pr22-production-completion`; PR #23 is OPEN / unmerged.

### PR ancestry (live GitHub comparison)

- PR #22 head `287f6abeffbc3828ce2617a9e65dbac4dac91d28` → PR #23: **157 ahead / 0 behind**; merge base is the PR #22 head.
- PR #21 head `28ef3343c1b00d970782229181a1633b6d1ef92d` → PR #23: **163 ahead / 30 behind**; merge base is `master` at `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`.
- PR #21 and PR #22 remain open/unmerged. PR #21 semantic feature parity remains a separate, partial audit; ancestry is not treated as feature parity.

### Exact-head pull-request CI

All seven pull-request workflows were retrieved for exact commit `65ae338f821754dd7f24826b2c0873ac71dee8c9`; each is completed with conclusion SUCCESS:

| Workflow | Run | Result |
|---|---:|---|
| Build and release packages | [50531336778](https://github.com/ysa-py/zirgozar/actions/runs/50531336778) | SUCCESS |
| GitHub Tunnel runner tests | [50531336757](https://github.com/ysa-py/zirgozar/actions/runs/50531336757) | SUCCESS |
| Go helper gates | [50531336790](https://github.com/ysa-py/zirgozar/actions/runs/50531336790) | SUCCESS |
| Parser fuzzing | [50531336719](https://github.com/ysa-py/zirgozar/actions/runs/50531336719) | SUCCESS |
| Optional Rust brain gates | [50531336713](https://github.com/ysa-py/zirgozar/actions/runs/50531336713) | SUCCESS |
| CodeQL | [50531336763](https://github.com/ysa-py/zirgozar/actions/runs/50531336763) | SUCCESS |
| Test coverage | [50531336690](https://github.com/ysa-py/zirgozar/actions/runs/50531336690) | SUCCESS |

The exact-head package workflow contains 30 successful jobs. Its `build (x86_64, x86_64)` job (job ID `155921849592`) completed successfully and its step `Boot OpenWrt 25.12.6 in System QEMU and install the x86_64 APK` is SUCCESS, not skipped. The guest log reports: official OpenWrt boot, deterministic guest network, APK download, official APK index refresh, real APK/dependency installation, package/init/UCI/Go-helper checks, rpcd registration and ubus health response; then `OPENWRT_SYSTEM_QEMU_ACCEPTANCE=PASS` and `QEMU_SMOKE_DONE=0`.

### Reproduced QEMU failure and correction

On parent commit `bc8f5b3dc75ddd011a06ac1cfcee1dcb7fc424c2`, PR workflow [50529237102](https://github.com/ysa-py/zirgozar/actions/runs/50529237102) failed only in the x86_64 System-QEMU step (job ID `155915444311`). The guest had already installed Zirgozar `5.9.19-r2`, resolved dependencies, validated package/init files and called the ubus health method. Its JSON output was formatted with whitespace:

```json
{
  "ok": true,
  "version": "5.9.19-r2"
}
```

The previous smoke script then used the literal-text check `grep -q '"ok":true' /tmp/zirgozar-ubus-health.json`, which rejected valid pretty-printed JSON and caused `QEMU_SMOKE_DONE=1`. The final Actions exit-code line was only the wrapper symptom; package installation was not the failing operation.

Commit `65ae338f821754dd7f24826b2c0873ac71dee8c9` replaces that grep with ucode JSON parsing and requires both `ok == true` and the installed version to equal `/etc/zirgozar/version`. The exact-head QEMU rerun above passed. Regression source assertion was added to `test/test-package.sh`.

### Evidence boundaries and release decision

- CI workflows at `65ae338f821754dd7f24826b2c0873ac71dee8c9`: `CI_VERIFIED`.
- OpenWrt 25.12.6 x86_64 system boot + package install + rpcd/ubus health in QEMU at `65ae338f821754dd7f24826b2c0873ac71dee8c9`: `OPENWRT_QEMU_VERIFIED`.
- Live owner-authorized GitHub App consent/provision/revoke: `BLOCKED`; mock/API tests do not substitute for owner authorization.
- Router-side permitted tunnel provider/session client and real TCP/UDP traffic-forwarding data plane: `MISSING`.
- Real-network egress, IPv4/IPv6 forwarding, DNS leak prevention, failover and packet-path verification: `NOT_TESTED`.
- Physical Google WiFi AC-1304 / Gale / IPQ4019 validation: `NOT_TESTED`.
- OpenWrt upgrade/rollback lifecycle and physical router resource measurements: `NOT_TESTED`.

The x86_64 QEMU result is not hardware evidence and does not prove a functioning VPN data plane. Release decision remains **`NOT_PRODUCTION_READY`**.

PR #21, #22 and #23 remain open/unmerged. No PR was merged or closed; no branch was deleted; no force-push or direct `master` change was performed.

## Log redaction and route admission — 2026-12-23

### What was run

| Command | Result | Label |
|---|---|---|
| `sh test/run.sh` (ucode available, `RIG_UCODE_MODULE_DIR` unset) | **2266 assertions passed, 0 failed, 17 skip lines, 61 summary blocks, exit 0** — `.arena-artifacts/run-after.log` | VERIFIED-LOCAL |
| same command, before these changes | 2194 passed, 0 failed, 17 skips, 59 summaries — `.arena-artifacts/run-ucode.log` | VERIFIED-LOCAL (baseline) |
| `sh test/run.sh` without ucode, earlier in the same session | 2045 passed, 0 failed, 19 skips, 55 summaries — `.arena-artifacts/run-before.log` | VERIFIED-LOCAL (baseline) |
| `sh test/test-log-redaction.sh` | **29 passed, 0 failed** | VERIFIED-LOCAL |
| `sh test/test-profile-admission.sh` | **39 passed, 0 failed** | VERIFIED-LOCAL |
| `sh test/test-profiles.sh` | **105 passed, 0 failed** (was 103; +2 for Profile B) | VERIFIED-LOCAL |
| `shellcheck --severity=error` on every touched script | clean | VERIFIED-LOCAL |
| `python3 build/check-shell-warnings.py <base> …` (POSIX) | 0 new, 1 retained | VERIFIED-LOCAL |
| same, `--busybox-shellcheck` | 0 new, 4 retained | VERIFIED-LOCAL |
| `python3 test/test-warning-policy.py` | passed | VERIFIED-LOCAL |
| `sudo sh build/build-ipk.sh` | both IPKs built; payload unpacked and both fixes verified present inside | VERIFIED-LOCAL |
| `sh build/build-apk.sh` | not run — OpenWrt SDK host unreachable | BLOCKED |

The 17 skips are all environment-gated and unchanged from the baseline:
`RIG_XRAY` (7), nft/kernel (4), `RIG_APK`/`RIG_PACKAGE_DIST` (1), uci+jshn (1),
openvpn (1), dnsmasq (1), `RIG_UCODE_MODULE_DIR` digest module (1),
TLS live DNS (1).

### The two new suites are regressions, not decorations

| Suite | Against the fixed sources | Against the pre-fix sources |
|---|---|---|
| `test/test-log-redaction.sh` | 29 passed, 0 failed | **3 passed, 26 failed** — including `the subscription token reached the log: … reading http://127.0.0.1:31987/sub/s3cr3t-token-value-9f8e?sig=anothersecret` |
| `test/test-profile-admission.sh` | 39 passed, 0 failed | **22 passed, 12 failed** — gate `open` where it must be `closed`, `eligible` 1 where it must be 0, no `re-entered balancing` event, no refusal event, `route-enter` exiting 0 on a refusal |

The pre-fix runs were done by restoring `git show HEAD:<file>` over the working
copy and re-running, then restoring the fixed file. No test was weakened to
make either run pass.

### Evidence boundaries

- The admission suite drives a **stand-in** core (a shell script honouring
  `api lso|ado|rmo`), stand-in SOCKS workers and real `curl` probes. It is not
  Xray, not Tor, not Psiphon and not Aether.
- The redaction suite's live fetch runs against a **local** HTTP server holding
  a synthetic token. No external subscription was read.
- No real Aether binary, no real network, no router and no AC-1304 hardware
  were involved in any of the above.
- AETH-001 (Profile B, *Psiphon reverse + Tor chain produces no usable sites*)
  is **not** closed by this work: see `docs/psiphon-tor-topology.md`.

Release decision remains **`NOT_PRODUCTION_READY`**.

---

## BLOCK-001 — version-aware blocking, verified with real packets — 2026-12-23

Branch `arena/65187c9a-zirgozar`, base `ac10fbd6e671df6e66381fed6beeafcd80c8b890`.

### The measurement that decided the design

Three cores, each built from its own tag, each given the same scenario: a local
TCP server, a SOCKS5 client, a connection counter on the server, and one
destination routed to the outbound under test.

| Schema | official v26.12.22 | official v26.11.9 | patterniha v26.11.20 |
|---|---|---|---|
| `freedom` + `firewall:[{action:block}]` | blocks, no notice | **reaches — 200, server sees it** | **reaches — 200, server sees it** |
| `blackhole` | blocks, **deprecation notice** | blocks, clean | blocks, clean |
| `freedom` + `finalRules:[{action:block}]` | blocks, **deprecation notice** | blocks, clean | blocks, clean |
| `freedom` (harness control) | reaches | reaches | — |

Labels: **VERIFIED-REAL-CORE**. The harness itself is proven by the last row —
if it could not detect a pass-through, every "blocked" above would be worthless.

### What shipped

| Command | Result | Label |
|---|---|---|
| `RIG_XRAY=/tmp/xbuild/xray122 sh test/test-block-enforcement.sh` | **77 passed, 0 failed** | VERIFIED-REAL-CORE |
| `RIG_XRAY=/tmp/xbuild/xray119 sh test/test-block-enforcement.sh` | **77 passed, 0 failed** | VERIFIED-REAL-CORE |
| `RIG_XRAY=/tmp/xbuild/patterniha sh test/test-block-enforcement.sh` | **77 passed, 0 failed** | VERIFIED-REAL-CORE |
| `sh test/test-block-enforcement.sh` (no core) | `skip - no xray binary`, exit 0 | NOT RUN |
| `RIG_XRAY=… sh test/run.sh` (full suite) | **40 suites, 2410 passed, 0 failed, 12 skip, exit 0** — `.arena-artifacts/run-p2.log` | VERIFIED-LOCAL |
| `test-profile-routes.sh` / `weighted` / `dns` | 14/0, 13/0, 10/0 | VERIFIED-REAL-CORE |
| `test-aether.sh` (with ucode) | 71/0 | VERIFIED-LOCAL |
| `test-config.sh` | 274/0 | VERIFIED-LOCAL |
| `test-encrypted-dns.sh` | 33/0 | VERIFIED-LOCAL |
| `test-transport.sh` (patterniha) | 17/0 | VERIFIED-REAL-CORE |
| `test-profile-admission.sh` / `test-log-redaction.sh` | 39/0, 29/0 | VERIFIED-LOCAL |
| `shellcheck --severity=error`, `sh -n`, `node --check`, `py_compile` | clean | VERIFIED-LOCAL |
| `test/test-warning-policy.py`, `build/check-shell-warnings.py <base>` | passed, 0 new warnings | VERIFIED-LOCAL |
| `ruff check test/ build/` | 45 findings — **identical to the base commit `ac10fbd`** (line-number drift only) | VERIFIED-LOCAL |
| `sh build/build-apk.sh` | not run — OpenWrt SDK host unreachable | BLOCKED |
| Physical Google WiFi AC-1304 | not run | HARDWARE-PENDING |

### Scenario coverage inside the 77 checks

positive control · negative control · server-side zero egress · harness
pass-through control · dispatcher selection · destination with no rule ·
dangling outbound tag (runtime fail-closed, because Xray accepts it at parse
time) · balancer with no member, with and without `fallbackTag` · failed
primary falling back to block · DNS query on the gated path · UDP permitted and
blocked · IPv6 permitted and blocked · core restart · schema chosen by
`zgz-mkconfig` · every generated balancer names a fallback.

### Not covered by this work

- Real Tor, Psiphon or Aether traffic (AETH-001 remains BLOCKED).
- Router, nftables, dnsmasq-on-device, AC-1304 hardware.
- `sh build/build-apk.sh` (SDK host unreachable); IPK built earlier in the session.

Release decision remains **`NOT_PRODUCTION_READY`**.

---

## §5 — Weighted-route admission, verified removal, and a DNS Gate that asks the core

**Labels: VERIFIED-LOCAL + VERIFIED-REAL-CORE (state machine and `api lso` path);
NOT RUN (the dnsmasq-backed suite — no `dnsmasq` on this host, it runs in CI).**

### What the product now does

| Piece | Behaviour |
|---|---|
| `route_tags` | the tags a route is made of (primary plus every `_W<n>` replica), from the stored outbound |
| `route_held_tags` | the tags the core holds for that route: the expected set **plus any `<route>` / `<route>_W<n>` replica the core still carries that is no longer in the stored outbound**. Exit status: `0` asked, `1` the API would not answer, `2` there is no core binary |
| `route_core_state` | `ADMITTED` (every tag present), `NOT_ADMITTED` (asked and something is missing), `UNKNOWN` (the API would not answer), `NOT_APPLICABLE` (no core binary, hence no balancer to hold it) |
| `route_leave` | removes **every** tag of the route including stale replicas, asks again afterwards, and returns 1 if anything remains or the API would not answer; returns 0 only when nothing is left — or when there is no core, because there is no balancer to leave |
| `route_enter` | admits the **full set** after `ado`, not just the primary tag, and returns 1 when the set is not confirmed |
| `dns_gate_follow` | asks `route_core_state` for every registry row that is verified and pin-eligible, and keeps three distinct closed reasons: `no verified route is admitted`, `no core is installed to hold an admitted route`, `the core could not be asked whether it holds the route` |

The distinction the model exists for: **"asked and absent" is a decision, "could
not ask" is a question.** A registry written before a core restart, a replica
the core has since dropped, an API that now refuses, or a pin whose route is no
longer held must all end as *closed* rather than as a resolver pointed at a core
that no longer carries the route.

### Proven against a real core (v26.12.22)

| Observation | Result |
|---|---|
| `route-enter C_TOR_REVERSE_OUT` with the core holding it | rc 0 — `ADMITTED` |
| `route-enter C_PSIPHON_REVERSE_OUT` with the core holding it | rc 0 — `ADMITTED` |
| core process stopped, binary present | rc 1 — `UNKNOWN` (never "admitted", never "no core") |
| core binary absent | rc 0 — `NOT_APPLICABLE` |
| `api lso` answer | lists `C_TOR_REVERSE_OUT` / `C_PSIPHON_REVERSE_OUT` by tag, on `api_port` as configured |

The harness for that run rebuilt the DNS Gate suite's exact configuration
(Profile C dual-reverse, `api-in` bound where the suite binds it) with
`dnsmasq` as the only missing piece.

### `test/test-profile-dnsgate.sh` — fixture repaired, suite NOT RUN here

The suite rewrites `api-in` to **21853** in the generated JSON while UCI
`api_port` stayed at its default 10853. Nothing read UCI before, so the
mismatch was invisible; the gate now asks the live core over `xray_api()`
(`127.0.0.1:<api_port>`) and would have found a dead port, an honest `UNKNOWN`,
and a closed gate — a regression the fixture itself caused. The suite now sets
`api_port 21853` **before** `zgz-mkconfig`, so the configuration is generated
bound to the port the harness binds (the JSON rewrite becomes a no-op) and
`xray_api()` points at the core that is actually running.

**No `dnsmasq` on this host → the suite self-skips locally and is proven only
in CI.** Label: `NOT RUN` (local), CI is the authority for this one.

### Results

| Suite | Result |
|---|---|
| `test-profile-pipes.sh` (no pipeline may end in `grep -q`) | **82 passed, 0 failed** |
| `test-profile-admission.sh` | **39 passed, 0 failed** |
| `test-profile-monitor.sh` | **64 passed, 0 failed** |
| `test-profile-routes.sh` | **14 passed, 0 failed** |
| `test-profiles.sh` | **105 passed, 0 failed** |
| `test-profile-dns.sh` | **10 passed, 0 failed** |
| `test-profile-weighted.sh` | **13 passed, 0 failed** |
| `test-block-enforcement.sh` | **77 passed, 0 failed** |
| **full `sh test/run.sh`** | **40 suites / 2410 ok / 0 FAIL / 12 skip / exit 0** (`.arena-artifacts/run-p4.log`) |

`sh -n` clean; `shellcheck --severity=error` clean; `check-shell-warnings.py`
reports **0 new findings** against `ac10fbd`; `test-warning-policy.py` passes.

### Not covered here

The dnsmasq-backed assertions of `test-profile-dnsgate.sh` (REFUSED within a
second, no second upstream, resolver not restarted) — `NOT RUN` locally, CI.

---

## §6 — The restart circuit breaker runs on monotonic time

**Labels: VERIFIED-LOCAL.**

### What changed

| Piece | Before | Now |
|---|---|---|
| Clock | `now()` — `date +%s`, the wall clock | the breaker reads `mono_now()` — `cut -d. -f1 /proc/uptime` |
| Injection | none: every window was slept through | `ZGZ_MONO_NOW` overrides it, following the `ZGZ_LKG_NOW` pattern the repo already uses |
| Re-arm on health | **one** healthy tick set `restarts=0`, so a route that flapped could restart forever with a budget refilled faster than it is spent | the budget returns only after `route_restart_cooldown` seconds of **continuous** health, tracked in `healthy_since`, and the streak is broken the moment the route is not healthy again |
| Reboot | n/a (the wall clock continued across reboots) | a monotonic clock only moves backwards across a reboot; `last_restart > now` is recognised as a previous boot and the budget is cleared, so a count carried over can never trip the breaker on a machine that has not restarted anything |
| Bounded restarts | `route_restart_max` + exponential backoff | unchanged — it was already correct |

Only the **breaker** moved to monotonic time. Progress, quarantine and the
egress interval are all compared against stamps written with `now()`, and
mixing the two clocks would have made a 900-second egress interval fire on the
first tick — an earlier draft of this change did exactly that and the egress
tests caught it. `_t` stays wall-clock; `_mt` is the breaker's own clock.

### Tests

`test/test-profile-monitor.sh`:

- `a spent restart budget is re-armed on a clock, never in a burst` — the two
  `sleep 7` / `sleep 11` are gone. The clock is set to the machine's real
  uptime and then moved by 7 and 18 seconds, so the window is crossed by
  arithmetic rather than by waiting. **The assertions are byte-for-byte the
  same ones.**
- `the budget returns only after sustained health, not after one good probe`
  (new) — a budget seeded with three restarts spent, on a route already
  proven `TRAFFIC_VERIFIED`: one healthy tick does **not** refill it and
  starts a streak instead; half the window does not refill it; moving past
  the window does, and the event says `restart budget re-armed after 60s of
  continuous health`.

| Suite | Result |
|---|---|
| `test-profile-monitor.sh` | **69 passed, 0 failed** (was 64) |
| `test-profile-settings.sh` | 59 passed, 0 failed |
| `test-profiles.sh` | 105 passed, 0 failed |
| `test-profile-admission.sh` | 39 passed, 0 failed |
| `test-profile-pipes.sh` | 82 passed, 0 failed |
| `test-block-enforcement.sh` | 77 passed, 0 failed |
| **full `sh test/run.sh`** | **40 suites / 2415 ok / 0 FAIL / 12 skip / exit 0** (`.arena-artifacts/run-p5.log`) |

`sh -n`, `shellcheck --severity=error`, `test-warning-policy.py` and
`check-shell-warnings.py` (0 new findings) all pass.
