# PR #21 → PR #23 feature parity audit

Date: 2026-12-19 UTC  
Repository: ysa-py/zirgozar  
Compared heads (live source/evidence snapshot):
- PR #21: 28ef3343c1b00d970782229181a1633b6d1ef92d
- PR #22: 287f6abeffbc3828ce2617a9e65dbac4dac91d28
- PR #23 source snapshot: 1526297479dc5e2e9b287f9b4a6ecabbb3087f6a
- Follow-up engineering branch: fix/zirgozar-pr22-production-completion
- Current source implementation HEAD: d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7
- Evidence/documentation snapshot used for current ancestry and CI: 81b25308e14edf5682692ba89df22d5ccb5a357e

## Method and ancestry

The audit compares source implementations, not filenames alone: Go commands and structs, token-pair format, OAuth operations, connectivity path manager, UCI options, LuCI backend, procd worker environment, workflow ownership and tests.

Live GitHub comparison at evidence snapshot 81b25308e14edf5682692ba89df22d5ccb5a357e showed PR #23 preserved PR #22 ancestry (92 commits ahead, zero behind; PR #22 HEAD is the merge base). PR #21 has a separate history: the merge base with PR #23 is master (`dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`), and PR #23 does not contain PR #21 commits as ancestors. At this snapshot PR #23 was 98 commits ahead of PR #21 and 30 behind it. The compatibility-shim commits are descendants of the same PR #23 branch; no PR was merged or closed.

## Classification legend

- PRESERVED — same behavior remains available.
- REIMPLEMENTED — behavior is implemented in the current architecture.
- REPLACED — a different supported contract supersedes it.
- INTENTIONALLY_RETIRED — intentionally removed for a documented security or provider-policy reason.
- MISSING — no equivalent implementation exists.
- NEEDS_INVESTIGATION — source evidence is incomplete or behavior remains uncertain.

## Feature matrix

| Area | PR #21 behavior | PR #23 / follow-up behavior | Classification | Evidence / remaining work |
|---|---|---|---|---|
| PR #22 ancestry | Separate branch | PR #23 is 71 commits ahead, zero behind PR #22 | PRESERVED | Live compare endpoint at evidence snapshot 0c8a5ec; PR #22 branch unchanged. |
| GitHub App Device Flow | App Device Flow | Current Go implementation has device code, polling, slow_down, expiry, denial and refresh handling | REIMPLEMENTED | Go fake-server tests; real owner consent is BLOCKED. |
| legacy_oauth_app | Explicit old OAuth App provider | Not accepted as a GitHub App. Legacy OAuth App pair requires a fresh explicit authorization | INTENTIONALLY_RETIRED | Prevents silently transferring a different OAuth application's grant. Legacy source pair is retained. |
| Stable account identity | Account ID/login validation | Numeric GitHub user ID, login consistency and duplicate-ID detection | REIMPLEMENTED | Mock GitHub tests; live account verification not run. |
| Account labels | Per-label token and state | Per-label Account/ProvisionJob files and locks | REIMPLEMENTED | Existing account labels retained. |
| Multi-account isolation | Per-account state/token/locks | Per-account persistent state, jobs and locks | REIMPLEMENTED | Unit/mock coverage; multi-owner live tests not run. |
| Duplicate-account detection | Identity-aware checks | Duplicate numeric account ID rejected across labels | REIMPLEMENTED | Source and mock tests. |
| Token refresh | Refresh token, expiry metadata and journal | GitHub App refresh with persistent state and interrupted-refresh journal | REIMPLEMENTED | Current Go tests. Old App token-pair migration added in follow-up. |
| Token-pair import | Versioned .pair plus legacy mirrors | Only version-1 pairs explicitly marked github_app_device_flow are imported; client ID is retained; source pair is not deleted | REIMPLEMENTED | New regression tests cover successful import and source preservation. |
| Pending Device Flow migration | Private oauth-LABEL.secret.json plus public oauth-LABEL.json | `device-poll` imports only valid, unexpired version-1 pending state explicitly marked github_app_device_flow into a durable current job, verifies the persisted job, then removes only the old private device-code file while retaining public status | REIMPLEMENTED (constrained) | Regression tests cover successful migration, legacy OAuth refusal, custom-workflow refusal and expired-state preservation; final CI pending. |
| Legacy OAuth pair | Supported under legacy OAuth App | Not converted to PAT or GitHub App; reauthorization is required | INTENTIONALLY_RETIRED | New regression test proves no legacy OAuth token is mirrored as PAT. |
| Local disconnect | Legacy command/state cleanup | Current local account disconnect and token removal | REPLACED | Does not revoke authorization at GitHub. Remote revocation remains MISSING. |
| Remote token revocation | Provider-specific revoke workflow / local cleanup | No verified remote GitHub App authorization revocation implementation | MISSING | User must revoke the App authorization through GitHub account settings. |
| Direct GitHub path | One direct path among multiple path choices | Direct HTTPS is a selectable path candidate in the restored path manager | REIMPLEMENTED | Independent HTTPS probe, health score and per-path transport; final-head CI is pending. |
| Proxy path | Per-path trusted HTTP CONNECT proxy | Per-path HTTPS proxy; HTTP is allowed only for loopback; optional proxy credentials are redacted | REIMPLEMENTED | Independent TLS probe and proxy transport; remote cleartext HTTP proxies are rejected. |
| VPN path | Explicit path type in path manager | VPN paths require an explicit Linux interface and SO_BINDTODEVICE; unsupported platforms fail closed | REIMPLEMENTED | Interface binding is source-reviewed; real router/kernel behavior remains NOT_TESTED. |
| Interface-bound path | Per-path interface/family and SO_BINDTODEVICE | Each configured path can bind its own interface and IP family | REIMPLEMENTED | Linux SO_BINDTODEVICE; no silent direct-WAN fallback when binding fails. |
| GT_PATHS_JSON / github_paths_json | JSON list of direct/proxy/VPN/interface paths | Parsed by current Go path manager; up to eight explicit candidates; current proxy/interface can be added as preferred candidate | REIMPLEMENTED | Invalid JSON, duplicate keys, unsafe proxy URLs and excessive path counts are rejected. |
| Independent path health | Per-path probes and classification | Per-path state, TLS probe results, latency and failure classification | REIMPLEMENTED | ProbeAll and independent status; current final-head CI pending. |
| DNS/TCP/TLS/HTTP failure separation | Distinct diagnostic classes | Restored path manager separates DNS, dial/TCP, TLS, timeout and HTTP/API outcomes | REIMPLEMENTED | Probe code and error classification are in tools/gtcrypto/connectivity.go. |
| Path cooldown | Per-path failure cooldown | Per-path failure threshold and cooldown/recovery transition restored | REIMPLEMENTED | Deterministic cooldown/recovery tests were ported; final CI pending. |
| Hysteresis / anti-flap | Score margin and stable active-path selection | Scored path selection keeps current path within a configured hysteresis margin | REIMPLEMENTED | Deterministic no-flapping tests ported. |
| Path recovery | Probe after cooldown and recover state | Failed paths transition through cooldown/recovering and can become available after successful probes | REIMPLEMENTED | Probe and recovery tests ported; real network behavior NOT_TESTED. |
| GT_TOKENS_JSON secret | Optional refresh command could update repository secret | GitHub App flow does not need this secret; existing PAT secret is not overwritten and may be explicitly acknowledged | REPLACED | Remote secret refresh from PR #21 is not present in the App path. |
| Legacy refresh --update-secret | Opt-in synchronization after refresh | No equivalent command/flag | INTENTIONALLY_RETIRED | App credentials remain local; do not copy refreshed tokens into Actions secrets without a separate justified contract. |
| Repository provisioning | Private/public repo, target branch, content deploy, workflow validation | Go API provisioner, owner ID checks, visibility checks, two managed allowlisted files, content SHA checks | REIMPLEMENTED | Fake GitHub tests only; real repository provisioning BLOCKED pending consent. |
| Workflow run correlation | Dry-run verification | Request ID, expected branch/event and run/job/step validation | REIMPLEMENTED | Mock GitHub tests; live workflow not triggered. |
| Legacy CLI compatibility | PR #21 zgz-gt-provision provision, device-start, device-poll, refresh, connectivity, version | The package installs zgz-gt-provision as an argv[0]-selected shim over the same hardened zgz-gt-crypto binary. Supported commands route to the current persistent queue or account-scoped local refresh. | REIMPLEMENTED (constrained) | Regression tests cover Device Flow queueing, PAT import/source preservation, token collision refusal, App refresh, OAuth refusal and Actions-secret sync refusal. Custom workflow/rotator/state/API overrides, blocking --max-wait, forced refresh and secret synchronization are deliberately rejected. Final-head CI pending. |
| Legacy CLI refresh | zgz-gt-provision refresh | Constrained alias `zgz-gt-provision refresh LABEL` to account-scoped GitHub App local refresh | REIMPLEMENTED (constrained) | Uses current refresh journal; PAT refresh, forced early refresh and Actions-secret sync are rejected. Regression test added; latest CI queued. |
| Legacy CLI connectivity | zgz-gt-provision connectivity | zgz-gt-crypto github connectivity probes all configured paths and reports active path and sanitized status | REIMPLEMENTED | Command implemented; final CI pending. |
| UCI provision_repo | Existing configurable repo name | Bridged to GT_PROVISION_REPO when current github_repo is absent | REIMPLEMENTED | Follow-up backend/init mapping. |
| UCI provision_branch | Empty meant follow repository default | Current github_branch maps to GT_PROVISION_BRANCH; current implementation uses configured/default branch rules | REPLACED | Verify actual repository default branch during live API run. |
| UCI provision_visibility | private/public | Legacy value passed through as GT_PROVISION_VISIBILITY when current github_private is not configured | REIMPLEMENTED | Existing visibility is never silently converted. |
| UCI auto_provision / enable_rotation | Explicit opt-in settings | Bridged to current github_auto_provision/github_rotate settings | REIMPLEMENTED | New UCI fixture/static bridge regression test. |
| UCI provision_state_dir | Persistent old queue/device state | Bridged to GT_PROVISION_ROOT | REIMPLEMENTED | Existing directory permissions still validated by Go store. |
| UCI github_app_client_id | Public GitHub App client ID | Used as fallback only when old provider is github_app_device_flow | REIMPLEMENTED | Old legacy OAuth App client ID is not reused. |
| Persian provisioning guide | Detailed Persian user guide | Recreated and updated for the current Device Flow and migration contract | REIMPLEMENTED | New docs/fa/github-tunnel-provision.md. |
| GitHub-hosted persistent user-traffic tunnel | Experimental runner | Removed / prohibited by policy boundary; Actions retained only for project CI | INTENTIONALLY_RETIRED | See docs/POLICY_RISK.md and current GitHub terms. |
| Actual router-side tunnel data plane | PR #21 did not supply a supported router traffic client for this control plane | No supported authenticated router-side session-fetch client or end-to-end forwarding integration exists | MISSING | Production blocker; crypto envelope helpers are not a tunnel. |

## Follow-up code changes

The canonical branch now includes:
- Safe import of PR #21 App Device Flow token-pairs without deleting the source pair.
- Explicit reauthorization for legacy OAuth App pairs.
- Persistence of each account's original public App client ID for refresh.
- Restoration of the PR #21 path manager in tools/gtcrypto/connectivity.go, including direct/proxy/VPN/interface candidates, bounded probes, per-path health, scoring, cooldown, hysteresis and recovery.
- GitHub API and OAuth calls use the selected path; only idempotent GET/HEAD API requests may retry across paths, while write and OAuth POST operations are not automatically replayed.
- zgz-gt-crypto github connectivity exposes per-path health and current selection.
- Local status and disconnect remain available without constructing a network client.
- LuCI backend and procd worker bridge legacy UCI settings to the current Go worker.
- A current github_branch option and regression coverage for the UCI bridge.

The multipath transport and connectivity CLI are now implemented in the follow-up. Remaining PR #21 gaps include remote App authorization revocation, direct aliases for some old CLI commands, and the old optional Actions-secret refresh workflow. The router-side tunnel data plane remains missing.

## Release conclusion

PR #21 feature parity is PARTIAL, not complete. PR #22 ancestry is preserved and the multi-path transport is now REIMPLEMENTED. Remote App authorization revocation, some legacy CLI aliases, and the old optional Actions-secret refresh behavior remain unreconciled; the real router-side tunnel data plane remains missing. Do not mark the project production-ready on the basis of control-plane mocks or package CI.


## Legacy CLI compatibility shim — 2026-12-19

The current package now installs `zgz-gt-provision` as a second executable name for the existing `zgz-gt-crypto` binary. `main()` selects the compatibility command by `argv[0]`; no duplicate legacy provisioning engine or runner is bundled.

Supported translations:
- `device-start` queues the current GitHub App Device Flow `connect` job.
- `device-poll` processes one named account job through the persistent store; a label is mandatory to preserve account isolation.
- `provision` securely imports a caller-supplied mode-0600 PAT file into the current private token directory without deleting the source or overwriting a different destination, then queues the current managed provisioner.
- `refresh` runs the account-scoped GitHub App Device Flow refresh path and keeps credentials local.
- `connectivity` and `version` remain available.

The shim intentionally rejects `legacy_oauth_app` conversion, custom GitHub API/token endpoints, user-supplied workflow/rotator files, legacy state-file overrides, `--verify-run=false`, custom verification timeouts, blocking `device-poll --max-wait`, forced early refresh and `refresh --update-secret`. The current managed provisioner owns its allowlisted workflow files, and refreshed App credentials are never uploaded to Actions secrets.

Evidence: source and package wiring are present through source HEAD `e33433d6d63af7de86143c8ca5ee48aaea8797bd`. The Go regression tests have been added; PR checks for evidence HEAD `81b25308e14edf5682692ba89df22d5ccb5a357e` were queued when last checked. Do not classify these tests as passed until GitHub Actions completes.

This compatibility shim does not add a router-side tunnel data plane and does not change the `NOT_PRODUCTION_READY` release decision.


## Current final-head note

At evidence snapshot `0c8a5ecf7eaadead48fa8f78916d6dcd1ef0a197`, the branch ancestry was 71 ahead / 0 behind PR #22 and 77 ahead / 30 behind PR #21. Source implementation through `d95f08c7ff7f12e2590e4335ef64ccd4fa777ed7` includes durable option persistence, pending PR #21 Device Flow migration, App client-ID recovery, per-job auto-provision policy, branch-default behavior, constrained CLI alias, local refresh and terminal cleanup. Final CI jobs were queued, so all source changes added after the earlier green CI remain not yet CI-verified. No remote App revoke, actual session client, permitted endpoint adapter or real tunnel forwarding is implemented.


The compatibility layer also migrates a still-pending PR #21 GitHub App Device Flow from the paired private/public OAuth state files. It validates provider identity, label, canonical endpoints, user-code format, expiry and private file permissions; persists the new job and confirms its read-back before removing the old private device-code file. Unsupported or expired source state is retained without conversion. Per-job auto-provision policy is persisted to avoid configuration drift after queueing.


The pending Device Flow state-file migration and per-job auto-provision persistence are also included in the constrained legacy compatibility implementation. Migration only accepts the exact GitHub App Device Flow provider and canonical GitHub endpoints; unsupported/expired source state is retained unchanged. A persisted current job is verified before removing the legacy private device-code file.

## Authoritative current-head reconciliation — 2026-12-19

The earlier snapshots and pending-CI notes above are historical records. The current live source/evidence commit checked for this reconciliation is `a187e4626436b6eb47cf19febd17ea2e1c136b73` on `fix/zirgozar-pr22-production-completion`.

### Updated ancestry

- PR #22 head `287f6abeffbc3828ce2617a9e65dbac4dac91d28` is an ancestor of PR #23: 103 commits ahead, 0 behind; merge base is the PR #22 head.
- PR #21 head `28ef3343c1b00d970782229181a1633b6d1ef92d` remains on divergent history: compare reports PR #23 109 ahead / 30 behind; merge base is `master` `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`.
- The CLI compatibility shim, pending Device Flow migration, per-job configuration persistence and multi-path manager are source-present. The Go, runner, Rust, fuzz, coverage, CodeQL and package CI workflows for `a187e4626436b6eb47cf19febd17ea2e1c136b73` all completed successfully (run IDs: 50461998327, 50461998245, 50461998334, 50461998229, 50461998198, 50461998200, 50461998403 respectively).

### Final classifications

| Feature | Classification | Remaining qualification |
|---|---|---|
| PR #22 behavior/history | PRESERVED | Ancestry compare confirms 103 ahead / 0 behind. |
| PR #21 multi-path path manager | REIMPLEMENTED | CI verifies code tests; actual router interface binding and live network behavior remain untested. |
| PR #21 constrained legacy CLI aliases | REIMPLEMENTED (constrained) | Unsupported overrides, blocking polling, forced refresh and Actions Secret synchronization remain deliberately rejected. |
| PR #21 valid pending GitHub App Device Flow migration | REIMPLEMENTED (constrained) | CI now passes on the current evidence commit; legacy OAuth/custom/expired states are intentionally not migrated. |
| Legacy OAuth App grant conversion | INTENTIONALLY_RETIRED | Requires explicit owner reauthorization; credentials are not relabeled as GitHub App or PAT tokens. |
| Local disconnect | REPLACED | Local credential cleanup is available; it does not remotely revoke the GitHub App grant. |
| Remote GitHub App grant revocation | MISSING | Must be implemented with a properly secured App credential contract or documented as owner-mediated; do not claim local disconnect is revocation. |
| Legacy Actions-secret token sync | INTENTIONALLY_RETIRED | Refreshed App credentials remain local; do not upload them to Actions Secrets without a justified contract. |
| Router-side session client and data plane | MISSING | No permitted provider adapter, authenticated session fetch, client replay journal integration or complete traffic forwarding. |

### Current release conclusion

PR #21 feature parity remains **PARTIAL**. PR #22 ancestry is preserved. Seven current-head CI workflows pass, but CI does not establish live GitHub owner authorization, remote revocation, a functioning tunnel, OpenWrt system-QEMU installation or physical-router operation. The release remains **NOT_PRODUCTION_READY**.

---

## Authoritative reconciliation at latest HEAD — 2026-12-19

Latest PR #23 source HEAD: `da9116653673f673642e1b10cf7406987ee596da`.

### Live ancestry

| Comparison | Ahead | Behind | Merge base |
|---|---:|---:|---|
| PR #22 → PR #23 | 117 | 0 | PR #22 head `287f6abeffbc3828ce2617a9e65dbac4dac91d28` |
| PR #21 → PR #23 | 123 | 30 | `master` `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a` |
| `master` → PR #23 | 123 | 0 | `master` |

### Updated parity classifications

| Feature | Classification | Evidence / remaining qualification |
|---|---|---|
| PR #22 behavior/history | PRESERVED | Live ancestry compare confirms 117 ahead / 0 behind. |
| PR #21 multi-path manager | REIMPLEMENTED | Source and regression tests exist; real router interface binding remains untested. |
| PR #21 constrained legacy aliases | REIMPLEMENTED (CONSTRAINED) | Unsupported overrides, blocking polling, forced refresh and Actions Secret synchronization remain intentionally rejected. |
| GitHub App pending Device Flow migration | REIMPLEMENTED (CONSTRAINED) | Only validated pending App Device Flow states are migrated; legacy OAuth/custom/expired states are not relabeled. |
| Local disconnect | IMPLEMENTED | Removes local credential state; explicitly reports `remote_revoked=false`. |
| Remote GitHub App grant revocation | IMPLEMENTED / MOCK-TESTED | `github revoke LABEL` reads App secret from private file, validates App/account identity, blocks duplicate local labels, makes one non-redirecting request and deletes local credentials only after HTTP 204. LuCI has a separate confirmation action. Latest CI is pending; live owner-authorized revoke is blocked until the owner provisions the secret. |
| Legacy workstation Git credential exposure (GT-003) | FIXED IN SOURCE | No `git -c http.extraheader` fallback; unsupported Git fails closed before repository mutation. Latest runner CI pending. |
| Legacy workstation broad staging/overwrite (GT-004) | FIXED IN SOURCE | Exact two-file staging allowlist, symlink checks, refusal to overwrite a different existing file. Latest runner CI pending. |
| Legacy Actions-secret token sync | INTENTIONALLY RETIRED | Refreshed App credentials remain local; no App tokens are copied to Actions secrets. |
| Router-side session client/data plane | MISSING | No permitted provider adapter, authenticated session fetch, client replay integration or complete traffic forwarding. |

### Latest-head CI

All seven PR workflows for `da9116653673f673642e1b10cf7406987ee596da` were queued at the evidence check and are not counted as passed:

| Workflow | Run | Result |
|---|---:|---|
| Go helper gates | [50479421816](https://github.com/ysa-py/zirgozar/actions/runs/50479421816) | QUEUED |
| GitHub Tunnel runner tests | [50479421810](https://github.com/ysa-py/zirgozar/actions/runs/50479421810) | QUEUED |
| Build and release packages | [50479421923](https://github.com/ysa-py/zirgozar/actions/runs/50479421923) | QUEUED |
| CodeQL | [50479421832](https://github.com/ysa-py/zirgozar/actions/runs/50479421832) | QUEUED |
| Optional Rust brain gates | [50479421893](https://github.com/ysa-py/zirgozar/actions/runs/50479421893) | QUEUED |
| Parser fuzzing | [50479421792](https://github.com/ysa-py/zirgozar/actions/runs/50479421792) | QUEUED |
| Test coverage | [50479421914](https://github.com/ysa-py/zirgozar/actions/runs/50479421914) | QUEUED |

The Runner suite had 4 fixture/assertion failures on `445b96c...`; fake-Git behavior and error matching were corrected in later commits, but the latest rerun is still pending. The Go formatting failure on `34b82d...` was corrected in `445b96c...`; the latest Go source includes a later refresh-journal cleanup change and is pending its own run.

### Conclusion

PR #21 parity remains **PARTIAL**, not complete. PR #22 ancestry is preserved. Remote App grant revocation is implemented in code and covered by mock tests, but latest CI and live owner-authorized verification are pending. The permitted router-side data plane and real OpenWrt/network/hardware acceptance remain missing or untested. Release remains **NOT_PRODUCTION_READY**.

---

## Latest authoritative engineering snapshot — 2026-12-19 (HEAD 6363c478)

Live branch/PR evidence:
- PR #23 HEAD `6363c478fa905f9b04dc62a8679629a7da0a3dd5`, OPEN / unmerged.
- PR #22 → #23: 133 ahead / 0 behind; merge base is PR #22 HEAD.
- PR #21 → #23: 139 ahead / 30 behind; merge base is `master`.
- `master` → PR #23: 139 ahead / 0 behind.

Current semantic classifications:
| Feature | Classification | Qualification |
|---|---|---|
| PR #22 ancestry and implementation history | PRESERVED | Exact live compare: 133 ahead / 0 behind. |
| PR #21 multi-path GitHub API transport | REIMPLEMENTED | Direct/proxy/VPN/interface candidates, bounded probes, health/scoring/cooldown/hysteresis/recovery live in `tools/gtcrypto/connectivity.go`; real OpenWrt binding is NOT_TESTED. |
| PR #21 legacy provisioning CLI | REIMPLEMENTED (constrained) | argv[0] alias routes supported commands to the durable Go control plane; unsafe custom paths, blocking polling, forced refresh and Actions Secret sync are rejected. |
| PR #21 pending GitHub App Device Flow migration | REIMPLEMENTED (constrained) | Only validated pending App Device Flow state is migrated; unsupported OAuth/custom/expired state is preserved. |
| GitHub App grant revocation | IMPLEMENTED / MOCK-TESTED | CLI + LuCI confirmation path; private client-secret file, one non-redirecting API request, local credentials removed only after confirmed HTTP 204. Live owner-authorized revoke is BLOCKED. |
| Legacy Actions Secret refresh | INTENTIONALLY_RETIRED | Refreshed App credentials remain local; no automatic secret upload. |
| Rotation UCI file protection | IMPLEMENTED / REGRESSION-TESTED | Package builder and standalone installer enforce mode 0600; current-head Go/Runner gates are green. |
| Release-builder provisioning assets | IMPLEMENTED / REGRESSION-TESTED | Builder and SDK Makefile parity checked; current package matrix is still running/queued. |
| System-QEMU OpenWrt install gate | IMPLEMENTED / CI-PENDING | QEMU test is in x86_64 build job; no successful system boot/install result yet. |
| Router-side authenticated session client/data plane | MISSING | No permitted endpoint adapter, durable session/replay client integration or real TCP/UDP/DNS forwarding. |

Exact-head CI at `6363c478fa905f9b04dc62a8679629a7da0a3dd5`: Go [50486284828](https://github.com/ysa-py/zirgozar/actions/runs/50486284828), Runner [50486284779](https://github.com/ysa-py/zirgozar/actions/runs/50486284779) and CodeQL [50486284773](https://github.com/ysa-py/zirgozar/actions/runs/50486284773) are SUCCESS; fuzz [50486284765](https://github.com/ysa-py/zirgozar/actions/runs/50486284765) and coverage [50486284749](https://github.com/ysa-py/zirgozar/actions/runs/50486284749) are IN_PROGRESS; package PR run [50486284764](https://github.com/ysa-py/zirgozar/actions/runs/50486284764) is QUEUED and package push run [50486281095](https://github.com/ysa-py/zirgozar/actions/runs/50486281095) is IN_PROGRESS; Rust PR run [50486284739](https://github.com/ysa-py/zirgozar/actions/runs/50486284739) is QUEUED and push run [50486281143](https://github.com/ysa-py/zirgozar/actions/runs/50486281143) is IN_PROGRESS.

PR #21 parity remains PARTIAL. The API multi-path capability is restored, but the permitted router-side traffic data plane is absent. Live GitHub consent, System-QEMU boot/install and physical-router/network validation are still blocked or untested. Release remains NOT_PRODUCTION_READY.
