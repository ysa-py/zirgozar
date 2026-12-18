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

PR #21's GT_PATHS_JSON manager supports multiple direct/proxy/VPN/interface paths with individual probing, score, cooldown, hysteresis and recovery. That manager is not present in the current Go GitHub client. The current client supports one configured proxy or interface only.

To prevent a dangerous silent bypass, a nonempty legacy GT_PATHS_JSON causes network operations to fail with a migration error. Local status and local disconnect remain available. Administrators must deliberately choose one trusted github_proxy or github_interface until a complete multi-path manager is implemented. Do not delete the legacy JSON before recording its intended route policy.

## CLI migration

The old standalone zgz-gt-provision commands device-start, device-poll, refresh and connectivity do not have direct binary aliases in the current package. The current entry point is zgz-gt-crypto github with connect, provision, status, diagnose, retry, disconnect, once and worker operations. Any local scripts that invoke the previous executable must be updated before removing it.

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
