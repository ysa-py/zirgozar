# PR #21 → PR #23 feature parity audit

Date: 2026-12-19 UTC  
Repository: ysa-py/zirgozar  
Compared heads:
- PR #21: 28ef3343c1b00d970782229181a1633b6d1ef92d
- PR #22: 287f6abeffbc3828ce2617a9e65dbac4dac91d28
- PR #23 starting head: 9fff9e78840d03a5f26ece9242b038abd487ae65
- Follow-up engineering branch: fix/zirgozar-pr22-production-completion

## Method and ancestry

The audit compares source implementations, not filenames alone: Go commands and structs, token-pair format, OAuth operations, connectivity path manager, UCI options, LuCI backend, procd worker environment, workflow ownership and tests.

Live GitHub comparison showed PR #23 was six commits ahead of PR #22 and zero commits behind it; PR #22 head is its merge base. PR #21 has a separate history: its merge base with PR #23 is master, and PR #23 does not contain PR #21 commits as ancestors. PR #21 therefore requires explicit semantic reconciliation. No PR was merged or closed.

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
| PR #22 ancestry | Separate branch | PR #23 is six commits ahead, zero behind PR #22 | PRESERVED | Live compare endpoint; PR #22 branch unchanged. |
| GitHub App Device Flow | App Device Flow | Current Go implementation has device code, polling, slow_down, expiry, denial and refresh handling | REIMPLEMENTED | Go fake-server tests; real owner consent is BLOCKED. |
| legacy_oauth_app | Explicit old OAuth App provider | Not accepted as a GitHub App. Legacy OAuth App pair requires a fresh explicit authorization | INTENTIONALLY_RETIRED | Prevents silently transferring a different OAuth application's grant. Legacy source pair is retained. |
| Stable account identity | Account ID/login validation | Numeric GitHub user ID, login consistency and duplicate-ID detection | REIMPLEMENTED | Mock GitHub tests; live account verification not run. |
| Account labels | Per-label token and state | Per-label Account/ProvisionJob files and locks | REIMPLEMENTED | Existing account labels retained. |
| Multi-account isolation | Per-account state/token/locks | Per-account persistent state, jobs and locks | REIMPLEMENTED | Unit/mock coverage; multi-owner live tests not run. |
| Duplicate-account detection | Identity-aware checks | Duplicate numeric account ID rejected across labels | REIMPLEMENTED | Source and mock tests. |
| Token refresh | Refresh token, expiry metadata and journal | GitHub App refresh with persistent state and interrupted-refresh journal | REIMPLEMENTED | Current Go tests. Old App token-pair migration added in follow-up. |
| Token-pair import | Versioned .pair plus legacy mirrors | Only version-1 pairs explicitly marked github_app_device_flow are imported; client ID is retained; source pair is not deleted | REIMPLEMENTED | New regression tests cover successful import and source preservation. |
| Legacy OAuth pair | Supported under legacy OAuth App | Not converted to PAT or GitHub App; reauthorization is required | INTENTIONALLY_RETIRED | New regression test proves no legacy OAuth token is mirrored as PAT. |
| Local disconnect | Legacy command/state cleanup | Current local account disconnect and token removal | REPLACED | Does not revoke authorization at GitHub. Remote revocation remains MISSING. |
| Remote token revocation | Provider-specific revoke workflow / local cleanup | No verified remote GitHub App authorization revocation implementation | MISSING | User must revoke the App authorization through GitHub account settings. |
| Direct GitHub path | One direct path among multiple path choices | Default direct HTTPS client | REPLACED | Current client supports a single configured path, not old path scoring. |
| Proxy path | Per-path trusted HTTP CONNECT proxy | One configured trusted proxy | REPLACED | Single proxy settings remain supported; no independent health pool. |
| VPN path | Explicit path type in path manager | No distinct VPN path manager in current Go helper | MISSING | Can potentially be represented through an explicitly bound interface, but equivalence is not proven. |
| Interface-bound path | Per-path interface/family and SO_BINDTODEVICE | One configured interface binding | REPLACED | Only one path; no per-path choice or scoring. |
| GT_PATHS_JSON / github_paths_json | JSON list of direct/proxy/VPN/interface paths | Follow-up transports legacy setting to the helper and rejects network operations with an explicit migration error; does not parse or execute the path list | MISSING | Fail-closed guard added so old policies are not silently ignored. Admin must migrate to one trusted proxy or interface until multi-path implementation exists. |
| Independent path health | Per-path probes and classification | No multiple path health records | MISSING | Needs multi-path manager and tests. |
| DNS/TCP/TLS/HTTP failure separation | Distinct diagnostic classes | Current single-path API classifies transport/API failures but not a per-path score/health portfolio | REPLACED | Does not provide parity with path manager. |
| Path cooldown | Per-path failure cooldown | No per-path cooldown | MISSING | Must be implemented before claiming old behavior is restored. |
| Hysteresis / anti-flap | Score margin and stable active-path selection | No multi-path selector | MISSING | Must be implemented with deterministic simulations. |
| Path recovery | Probe after cooldown and recover state | No per-path recovery state machine | MISSING | Current HTTP retries are not path recovery. |
| GT_TOKENS_JSON secret | Optional refresh command could update repository secret | GitHub App flow does not need this secret; existing PAT secret is not overwritten and may be explicitly acknowledged | REPLACED | Remote secret refresh from PR #21 is not present in the App path. |
| Legacy refresh --update-secret | Opt-in synchronization after refresh | No equivalent command/flag | INTENTIONALLY_RETIRED | App credentials remain local; do not copy refreshed tokens into Actions secrets without a separate justified contract. |
| Repository provisioning | Private/public repo, target branch, content deploy, workflow validation | Go API provisioner, owner ID checks, visibility checks, two managed allowlisted files, content SHA checks | REIMPLEMENTED | Fake GitHub tests only; real repository provisioning BLOCKED pending consent. |
| Workflow run correlation | Dry-run verification | Request ID, expected branch/event and run/job/step validation | REIMPLEMENTED | Mock GitHub tests; live workflow not triggered. |
| Legacy CLI device-start/device-poll | zgz-gt-provision commands | Replaced by zgz-gt-crypto github connect/provision/status/worker commands | REPLACED | Direct legacy binary/command aliases do not exist; callers must migrate. |
| Legacy CLI refresh | zgz-gt-provision refresh | Worker-managed GitHub App refresh | REPLACED | No standalone refresh alias. |
| Legacy CLI connectivity | zgz-gt-provision connectivity | Single configured API transport; status/diagnose do not reproduce the old path inventory | MISSING | No multi-path connectivity report. |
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
- Fail-closed behavior when old GT_PATHS_JSON is present, rather than silently bypassing its routing policy.
- status and local disconnect remain available during that migration.
- LuCI backend and procd worker bridge legacy UCI settings to the current Go worker.
- A current github_branch option and regression coverage for the UCI bridge.

The changes above do not implement the missing multi-path manager, remote revocation, old standalone CLI aliases, or data plane.

## Release conclusion

PR #21 feature parity is PARTIAL, not complete. PR #22 ancestry is preserved. The missing multi-path transport, remote revocation, legacy CLI aliases and real tunnel data plane remain explicit gaps. Do not mark the project production-ready on the basis of control-plane mocks or package CI.
