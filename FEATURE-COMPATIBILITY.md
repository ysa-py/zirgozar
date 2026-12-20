# Feature Compatibility — unified branch

Method: source inspection of both PRs/master plus the repository checks in `test/test-package.sh`, `test/test-i18n.js`, `test/test-brain-recover-init.sh`, `test/test-lkg.sh`, Rust/Go/Node suites, and git diff inspection.

## Preserved from master and PR #22
- Existing cores/protocols/adapters and UCI/routing/DNS/firewall settings: preserved; no tracked feature/config key was deleted by this branch.
- Existing LuCI views: all existing views remain in navigation, menu, ACL and packaged assets (`test-package.sh` confirms every view file is reachable and staged).
- GitHub Tunnel runner/rotation/control-plane: `contrib/github-tunnel-proxy/agent`, `rotate`, `test` preserved; package Node suite is **122 pass / 0 fail**.
- Go provisioning engine: Device Flow, `authorization_pending`/`slow_down`/`expired_token`/`access_denied` handling, per-account locks, durable jobs, secret preservation, request-ID correlation, dry-run workflow verification, legacy PAT mode retained.
- Shell recovery/doctor/LKG: existing `zgz-lkg`, `zgz-doctor`, `zgz-probe` interfaces retained; `test/test-lkg.sh` and `test/test-brain-recover-init.sh` pass.
- LuCI translations: Persian, Russian and Chinese catalogs kept complete; `node test/test-i18n.js` passes; 24 Brain keys added to RU/ZH/FA source.
- Existing RPC/ACL names: `doctor` remains; `brain` (`read`) and `brain_action` (`write`) added for the Brain page.

## Promoted from PR #21
- Complete modular Rust Brain at `zgz-brain/`: classifier, context, Discounted-UCB bandit, change point, regime, bounded probes (TCP/TLS/HTTP/UDP/DNS), gated tuner/apply, safety, LKG, state, explain, privacy, core adapter, simulator, daemon, CLI, doctor, quick-fix, snapshots/restore, support bundle.
- PR #21 Brain init scripts `zirgozar-brain`, `zirgozar-brain-recover`, init recovery test and Brain LuCI view.
- Compatibility adapter: `zgz-brain analyze`, `zgz-brain lkg mark|observe|status`, and legacy `doctor [--json] <dir>` accepted by the complete Brain; shell LKG tests exercise the Rust binary directly.

## New in the unified branch
- `gt_capture` timely watchdog (fixes wedged helper waiting a fixed grace period; single deadline sleep and fast grace polling).
- Managed workflow dispatch safety: default-branch deployment and exact content verification, user-owned workflow refusal (`workflow_owned_by_user`), explicit `workflow_default_branch_missing`, all-job completion verification, per-job visibility persistence and no conversion of existing repositories.
- Refresh journal: interrupted single-use refresh rotation forces reauthorization without replaying the old refresh token.
- Bootstrap script (`scripts/bootstrap-dev-env.sh`) and unified integration/evidence documents.

## Known boundaries / not claimed
- GitHub-hosted runners are not used as a user-traffic tunnel; there is no supported router tunnel data path in this bundle (`contrib/github-tunnel-proxy/README.md`, `docs/POLICY_RISK.md`). `LOCAL_TUNNEL_VERIFIED` is **NOT_TESTED / BLOCKED** at the data-plane level.
- Real GitHub App registration/consent/provisioning and real workflow dispatch were not executed (no credentials/account approval in this environment); provisioning is **MOCK_GITHUB_VERIFIED** only.
- OpenWrt SDK/IPK builds, ARM cross-builds, QEMU and physical router tests are not available in this container; see `TEST-REPORT.md`.


## PR #21 provisioning parity addendum (2026-12-19)

The feature matrix in docs/PR21-PR23-FEATURE-PARITY.md is the authoritative source-level reconciliation. The original PR #21 path manager has been ported into tools/gtcrypto/connectivity.go and is used by the GitHub REST/OAuth client: up to eight direct/proxy/VPN/interface paths, independent probes, per-path scores, cooldown, hysteresis, recovery and bounded safe-read failover. Real router interface binding and network failover remain NOT_TESTED.

The follow-up migrates only explicitly marked GitHub App Device Flow .pair records, preserves the source pair, stores the original public client ID, and requires reauthorization for legacy OAuth App pairs. Legacy UCI repository/branch/visibility/auto-provision/state settings are bridged into the current worker. The package now installs a constrained zgz-gt-provision compatibility shim for provision, device-start, device-poll, account-scoped App refresh and connectivity. Device client ID, repository, token directory, visibility, branch and rotation choices are persisted with jobs for worker recovery. Remote App authorization revocation remains missing; legacy Actions-secret refresh is intentionally retired.

Do not interpret the existing Brain parity or Go mock provisioning results as complete PR #21 provisioning parity. The supported router-side tunnel data plane remains missing.


## Multi-path transport implementation update — 2026-12-19

The former statement that github_paths_json is rejected fail-closed has been superseded. The current tools/gtcrypto implementation restores the source-level path manager from PR #21 and binds it to GitHub API and OAuth requests. It supports up to eight direct/proxy/VPN/interface candidates, per-path probing and health, scored selection, cooldown, hysteresis and recovery. It also exposes zgz-gt-crypto github connectivity.

Only GET/HEAD API calls use bounded cross-path retries. Writes and OAuth/refresh POST operations are not blindly retried. Remote cleartext HTTP proxies are rejected except loopback; proxy credentials are sanitized. Interface/VPN binding uses Linux SO_BINDTODEVICE and fails closed if unavailable. Final-head CI is still pending; real router/network behavior has not been tested.

Remaining known gaps: remote GitHub App authorization revoke, intentionally retired legacy Actions-secret refresh behavior and the router-side VPN data plane.


## 2026-12-19 compatibility update

The direct legacy executable name is now packaged as an argv[0]-selected shim over zgz-gt-crypto. Regression tests were added for queue handoff, source-token retention, overwrite refusal, account-scoped App refresh and explicit refusal of legacy OAuth conversion and Actions-secret sync. Current-final-head CI was queued at source snapshot e33433d6d63af7de86143c8ca5ee48aaea8797bd; these new tests are not classified as passed until that run completes.
