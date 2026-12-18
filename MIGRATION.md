# Migration notes — PR #21 / PR #22 / PR #23

## Scope and compatibility statement

This branch is additive relative to the PR #22 ancestry, but it is **not fully backward-compatible with every PR #21 provisioning command or path-selection feature**. Do not remove old files manually before identifying callers. The exact status is in docs/PR21-PR23-FEATURE-PARITY.md.

PR #23 preserves PR #22 ancestry. PR #21 is a separate history and several of its behaviors have been ported into the current architecture, while others are explicitly missing or retired.

## From PR #22

1. The optional Brain crate moved from tools/zgz-brain to zgz-brain. The binary still installs as /usr/libexec/zirgozar/zgz-brain through package/zgz-brain.
2. Existing top-level brain_enabled remains honored by zgz_brain_enabled(); the shipped configuration uses the brain section with enabled=0 by default.
3. Shell Brain commands such as analyze, lkg mark/observe/status, and legacy doctor positional arguments remain supported by the compatibility adapter.
4. Existing github_tunnel and doctor RPC/ACL remain; brain and brain_action are added.
5. The Brain remains optional; the shell LKG/doctor fallback is retained.

## From PR #21: token/account state

- A version-1 token pair marked auth_provider=github_app_device_flow can be imported into the current Account store. The old .pair file is retained; the current account stores the App public client ID for future refresh.
- A pair marked legacy_oauth_app is not relabelled as a GitHub App or PAT. It requires a fresh explicit GitHub App Device Flow authorization.
- The migration does not delete the old source pair or old mirrors. Verify the new account status and retain a backup before manually cleaning old files.
- Per-account identity is validated using the numeric GitHub user ID. Reusing the same GitHub account under another label is rejected.
- Local Disconnect removes local state; it does not remotely revoke the GitHub App authorization. Revoke the application from the GitHub account's authorized applications/security settings when required.

## From PR #21: UCI configuration

Current settings take precedence. When a current value is not supplied, the LuCI backend and procd worker bridge the relevant legacy options:
- provision_repo to github_repo / GT_PROVISION_REPO.
- provision_branch to github_branch / GT_PROVISION_BRANCH.
- provision_visibility to GT_PROVISION_VISIBILITY.
- auto_provision to github_auto_provision / GT_PROVISION_AUTO.
- provision_enable_rotation to github_rotate / GT_PROVISION_ROTATE.
- provision_state_dir to GT_PROVISION_ROOT.
- github_app_client_id to github_client_id only when oauth_provider is github_app_device_flow.
- github_paths_json to GT_PATHS_JSON for explicit detection.

Legacy OAuth client IDs are deliberately not reused for GitHub App authentication.

### Important: multi-path configuration

PR #21's GT_PATHS_JSON manager has now been ported into the current Go GitHub client. Up to eight explicit direct/proxy/VPN/interface paths are supported with independent probing, per-path diagnostics, scoring, cooldown, hysteresis and recovery. The current github_proxy or github_interface option is retained as a preferred additional path when configured alongside legacy JSON. A remote proxy must use HTTPS; HTTP is accepted only for loopback. VPN/interface paths require an explicit Linux interface binding and fail closed if SO_BINDTODEVICE is unavailable. Invalid JSON, duplicate keys and configurations exceeding limits are rejected.

GitHub API GET/HEAD operations can retry across paths with a bounded attempt count. Writes and OAuth/refresh POST operations are not automatically replayed after ambiguous network failures. The new zgz-gt-crypto github connectivity command runs probes and reports path state. The prior temporary fail-closed-only guard was superseded by the full path-manager port; do not remove github_paths_json from upgraded installations before verifying the effective path list.

## CLI migration

The package now installs zgz-gt-provision as a compatibility alias to the same zgz-gt-crypto binary. It supports provision, device-start, device-poll (account label required), refresh (GitHub App Device Flow only), connectivity and version. Device Flow and provisioning operations are stored in the durable account queue; the procd worker resumes them. The current native entry point remains zgz-gt-crypto github with connect, provision, status, diagnose, connectivity, retry, disconnect, poll, refresh, once and worker operations. The shim rejects legacy_oauth_app conversion, custom workflow/rotator/API/state-file overrides, blocking max-wait, forced early refresh and Actions-secret synchronization. PAT import requires a private mode-0600 source file, retains the source and refuses to overwrite a different destination.

The old optional refresh --update-secret behavior is not carried into the App Device Flow. App refresh credentials remain local; they are not automatically copied to GT_TOKENS_JSON. Existing PAT-mode repository secrets are preserved, not overwritten.

## Provisioning behavior

- Managed workflow content is written and verified on the repository default branch first, then on a distinct configured target branch.
- A differing user-owned workflow without the managed markers is refused with workflow_owned_by_user.
- Only allowlisted managed files are written. Unrelated repository files are preserved.
- Existing repository visibility is never converted. A private request rejects an existing public repository.
- The durable job retains visibility and request identity across retries.
- A request ID correlates the dispatched workflow run; dispatch acceptance alone is not considered completion.

## Rollback and recovery

The follow-up branch is additive. Revert its individual commits or the complete follow-up branch to return to the PR #22 baseline; do not rewrite shared history. For token migration, the old .pair source remains in place. If the new account state fails verification, stop the provisioning worker, preserve both copies securely, and recover using the retained source or an explicit new authorization. Never print tokens during troubleshooting.


## Compatibility shim and durable queue — 2026-12-19

Legacy CLI options are copied into the durable job record where they affect later worker execution: repository name, token directory, requested visibility, branch intent, rotation choice and the public GitHub App client ID. This prevents a process exit, router reboot or later UCI edit from silently changing the meaning of an already queued legacy job. An empty legacy target branch means follow the repository default branch. The client ID is public application metadata, not a credential; device codes and access/refresh tokens remain private and are redacted from status output.

The old optional Actions-secret refresh contract is intentionally retired. New GitHub App refresh tokens are stored locally through the current refresh journal and are not copied into GitHub Actions secrets.


## Migration of an in-progress PR #21 Device Flow

`zgz-gt-provision device-poll --label LABEL` now checks for an old `oauth-LABEL.secret.json` / `oauth-LABEL.json` pair when no current job exists. It migrates only a version-1 pending authorization whose private file is mode-restricted and explicitly marked `github_app_device_flow`, whose public status says `pending` for the same label, whose user code and canonical verification URL are valid, whose device code has not expired, and whose device/token/API endpoints are the official GitHub endpoints. The legacy state directory must match the requested directory, and custom workflow/rotator files or disabled workflow verification are rejected.

The device code, public App client ID, user code, expiry and interval are transferred into the current durable account job together with repository, token directory, branch, visibility, rotation and an explicit per-job auto-provision choice. The new job is atomically saved and read back before the old private device-code file is removed; the public status file is retained. Any malformed, expired, custom-endpoint or legacy OAuth App state is rejected without deleting its source files. A fresh owner-authorized GitHub App Device Flow is required for legacy OAuth App state.
